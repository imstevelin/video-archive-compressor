using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace VideoArchive;

internal static class ImageArchive
{
    private const string CopyReason = "保留原圖與中繼資料";

    public static EncodingPlan Plan(Job job, Settings settings)
    {
        var rule = ArchiveFormats.Rule(job, settings);
        if (RawImageArchive.Supports(job.Relative)) return RawImageArchive.Plan(settings.Recipe, rule?.RawDistance, rule?.RawEffort);
        var extension = Path.GetExtension(job.Relative).TrimStart('.').ToLowerInvariant();
        var quality = rule?.ImageQuality?.ToString(System.Globalization.CultureInfo.InvariantCulture) ??
            (settings.Recipe switch { Recipe.Quality => "2", Recipe.Small => "5", _ => "3" });
        var args = new List<string> { "-map", "0:v:0", "-frames:v", "1", "-an" };
        switch (extension)
        {
            case "png":
                args.AddRange(["-c:v", "png", "-compression_level", (rule?.ImageEffort ?? 9).ToString(System.Globalization.CultureInfo.InvariantCulture), "-pred", "mixed", "-f", "image2", "-update", "1"]);
                return new("PNG 無損壓縮", extension, "png", [.. args], StillImage: true);
            case "jpg" or "jpeg" or "jpe" or "jfif":
                args.AddRange(["-c:v", "mjpeg", "-q:v", quality, "-f", "image2", "-update", "1"]);
                return new("JPEG 原格式壓縮", extension, "mjpeg", [.. args], StillImage: true);
            case "webp":
                args.AddRange(["-c:v", "libwebp", "-lossless", "1", "-compression_level", (rule?.ImageEffort ?? 6).ToString(System.Globalization.CultureInfo.InvariantCulture), "-f", "webp"]);
                return new("WebP 無損壓縮", extension, "webp", [.. args], StillImage: true);
            default:
                return new(CopyReason, "", null, []);
        }
    }

    public static async Task Validate(MediaTools tools, string original, string output, CancellationToken token, RunControl control)
    {
        var extension = Path.GetExtension(original).ToLowerInvariant();
        if (extension is ".jpg" or ".jpeg" or ".jpe" or ".jfif")
        {
            var before = ReadJpeg(original);
            var after = ReadJpeg(output);
            if (!before.Frame.AsSpan().SequenceEqual(after.Frame) ||
                !before.Metadata.Select(Convert.ToHexString).SequenceEqual(after.Metadata.Select(Convert.ToHexString)))
                throw new MediaToolException("JPEG 色彩取樣、位深或中繼資料不同");
            var image = await tools.Probe(output, token, control);
            if (image.Width <= 0 || image.Height <= 0) throw new MediaToolException("JPEG 無法解碼");
            return;
        }

        var sourceChunks = ReadChunks(original, extension == ".png");
        var outputChunks = ReadChunks(output, extension == ".png");
        if (!sourceChunks.SequenceEqual(outputChunks))
            throw new MediaToolException("圖片格式、透明度、位深或中繼資料不同");
        var pixelFormat = extension == ".png" ? "rgba64le" : "rgba";
        async Task<string> Pixels(string path) => (await tools.Analyze(
            ["-v", "error", "-xerror", "-nostdin", "-i", path, "-map", "0:v:0", "-frames:v", "1",
                "-c:v", "rawvideo", "-threads", "1", "-pix_fmt", pixelFormat, "-f", "hash", "-"], token, control)).Trim();
        if (await Pixels(original) != await Pixels(output))
            throw new MediaToolException("圖片解碼後的像素不同");
    }

    public static void CheckSource(string path, string codec)
    {
        if (codec == "mjpeg") _ = ReadJpeg(path);
        else _ = ReadChunks(path, codec == "png");
    }

    public static void PreserveJpegMetadata(string source, string output)
    {
        var before = ReadJpeg(source);
        var after = ReadJpeg(output);
        if (before.Metadata.Select(Convert.ToHexString).SequenceEqual(after.Metadata.Select(Convert.ToHexString))) return;
        if (new FileInfo(output).Length > 64 * 1024 * 1024)
            throw new MediaToolException("JPEG 超出中繼資料驗證上限");
        var encoded = File.ReadAllBytes(output);
        using var file = new FileStream(output, FileMode.Truncate, FileAccess.Write, FileShare.None);
        file.Write([0xff, 0xd8]);
        foreach (var marker in before.Metadata) file.Write(marker);
        foreach (var (offset, size) in after.PixelSegments) file.Write(encoded, offset, size);
        file.Write(encoded.AsSpan(after.ScanOffset));
        file.Flush(flushToDisk: true);
    }

    private sealed record JpegHeader(List<byte[]> Metadata, List<(int Offset, int Size)> PixelSegments, byte[] Frame, int ScanOffset);

    private static JpegHeader ReadJpeg(string path)
    {
        using var file = File.OpenRead(path);
        if (file.ReadByte() != 0xff || file.ReadByte() != 0xd8)
            throw new MediaToolException("JPEG 標頭無效");
        var metadata = new List<byte[]>();
        var segments = new List<(int, int)>();
        byte[]? frame = null;
        Span<byte> length = stackalloc byte[2];
        while (file.Position < Math.Min(16 * 1024 * 1024, file.Length))
        {
            var offset = checked((int)file.Position);
            if (file.ReadByte() != 0xff) throw new MediaToolException("JPEG 標記無效");
            int marker;
            do { marker = file.ReadByte(); } while (marker == 0xff);
            if (marker is 0xd9 or 0xda)
            {
                if (marker != 0xda || frame is null || file.Length < 2) break;
                file.Position = file.Length - 2;
                if (file.ReadByte() != 0xff || file.ReadByte() != 0xd9) break;
                return new(metadata, segments, frame, offset);
            }
            file.ReadExactly(length);
            var size = BinaryPrimitives.ReadUInt16BigEndian(length);
            if (size < 2) break;
            var payload = new byte[size - 2];
            file.ReadExactly(payload);
            if (marker is >= 0xe0 and <= 0xef or 0xfe)
            {
                if (marker == 0xe2 && payload.AsSpan().StartsWith("MPF\0"u8))
                    throw new MediaToolException("多圖 JPEG 以原圖封存");
                if (marker == 0xee && payload.AsSpan().StartsWith("Adobe"u8) &&
                    (payload.Length < 12 || payload[11] != 1))
                    throw new MediaToolException("保留非 YCbCr 的 Adobe JPEG 原圖");
                byte[] segment = [0xff, (byte)marker, .. length, .. payload];
                metadata.Add(segment);
            }
            else
            {
                segments.Add((offset, checked((int)file.Position - offset)));
                if (marker is 0xc0 or 0xc1 or 0xc2)
                {
                    if (payload.Length < 6 || payload[0] != 8) break;
                    frame = payload;
                }
            }
        }
        throw new MediaToolException("JPEG 標頭或多圖資訊無法驗證");
    }

    private static List<string> ReadChunks(string path, bool png)
    {
        using var file = File.OpenRead(path);
        Span<byte> signature = stackalloc byte[12];
        file.ReadExactly(signature[..(png ? 8 : 12)]);
        if (png ? !signature[..8].SequenceEqual(new byte[] {137, 80, 78, 71, 13, 10, 26, 10}) :
            !signature[..4].SequenceEqual("RIFF"u8) || !signature[8..].SequenceEqual("WEBP"u8) ||
                BinaryPrimitives.ReadUInt32LittleEndian(signature[4..]) + 8L != file.Length)
            throw new MediaToolException("圖片標頭無效");

        var identity = new List<string>();
        Span<byte> header = stackalloc byte[8];
        while (file.Position < file.Length)
        {
            file.ReadExactly(header);
            var kind = Encoding.ASCII.GetString(png ? header[4..] : header[..4]);
            var size = png ? BinaryPrimitives.ReadUInt32BigEndian(header) : BinaryPrimitives.ReadUInt32LittleEndian(header[4..]);
            var tail = png ? 4 : (size & 1);
            if (file.Position + size + tail > file.Length) throw new MediaToolException("圖片資料區段不完整");
            if (kind is "acTL" or "fcTL" or "fdAT" or "ANIM" or "ANMF")
                throw new MediaToolException("動畫以原圖封存");
            if (kind is "IDAT" or "VP8 " or "VP8L" or "ALPH")
                file.Seek(size, SeekOrigin.Current);
            else
            {
                if (size > 16 * 1024 * 1024 || identity.Count > 10000)
                    throw new MediaToolException("圖片中繼資料超出驗證上限");
                byte[] data = new byte[size];
                file.ReadExactly(data);
                identity.Add($"{kind}:{Convert.ToHexString(SHA256.HashData(data))}");
            }
            file.Seek(tail, SeekOrigin.Current);
        }
        return identity;
    }
}
