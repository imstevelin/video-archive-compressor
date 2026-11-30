using System.Globalization;
using System.Text.Json;

namespace VideoArchive;

public static class RawImageArchive
{
    private static readonly HashSet<string> Extensions = new(
        "raw dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw erf 3fr fff iiq mos mef mrw kdc dcr dcs rwl".Split(' '),
        StringComparer.OrdinalIgnoreCase);
    private static readonly string[] MetadataTags = ["EXIF:Make", "EXIF:Model", "EXIF:LensModel", "EXIF:ExposureTime",
        "EXIF:FNumber", "EXIF:ISO", "EXIF:DateTimeOriginal", "EXIF:CreateDate", "EXIF:OffsetTimeOriginal",
        "EXIF:FocalLength", "EXIF:Artist", "EXIF:Copyright", "EXIF:Orientation", "GPS:all", "XMP:all"];

    public static bool Supports(string path) => Extensions.Contains(Path.GetExtension(path).TrimStart('.'));
    public static string Summary(Recipe recipe) => recipe switch
    {
        Recipe.Quality => "RAW → 有損 DNG 1.7.1（JPEG XL distance 0.5；保留相機色彩資料）",
        Recipe.Small => "RAW → 有損 JPEG XL（16-bit sRGB；distance 1；不保留 RAW 調整能力）",
        _ => "RAW → 無損 DNG 1.7.1（JPEG XL distance 0；保留 RAW 調整能力）"
    };

    public static EncodingPlan Plan(Recipe recipe) => new(Summary(recipe), recipe == Recipe.Small ? "jxl" : "dng",
        recipe == Recipe.Small ? "raw-jxl" : "raw-dng", [], Lossless: recipe == Recipe.Balanced, StillImage: true, RawImage: true);

    public static async Task Compress(MediaTools tools, string input, string output, Recipe recipe,
        CancellationToken token, RunControl control)
    {
        var temporary = Path.Combine(Path.GetTempPath(), "raw-archive-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(temporary);
        try
        {
            Task<string> Run(string name, params string[] args) => tools.RunHelper(name, args, token, control);
            async Task<Dictionary<string, JsonElement>> Metadata(string path)
            {
                var json = await tools.RunHelper("exiftool", ["-j", "-n", "-G1", .. MetadataTags.Select(x => "-" + x), path], token, control);
                using var document = JsonDocument.Parse(json);
                return document.RootElement[0].EnumerateObject().Where(x => x.Name != "SourceFile")
                    .GroupBy(x => x.Name.StartsWith("XMP-", StringComparison.Ordinal) ? x.Name : x.Name.Split(':').Last()).ToDictionary(x => x.Key, x => x.First().Value.Clone());
            }
            var beforeMetadata = await Metadata(input);
            var transfer = MetadataTags.Where(x => recipe != Recipe.Small || x != "EXIF:Orientation").Select(x => x == "XMP:all" ? "-XMP" : "-" + x);
            if (recipe != Recipe.Small)
            {
                await Run("dnglab", "convert", "--compression", "jxl", "--jxl-distance", recipe == Recipe.Balanced ? "0" : "0.5", "--jxl-effort", "7",
                    "--embed-raw", "false", "--dng-preview", "false", "--dng-thumbnail", "false", input, output);
                await tools.RunHelper("exiftool", ["-n", "-overwrite_original", "-TagsFromFile", input, .. transfer, output], token, control);
                var checksum = (await Run("dnglab", "analyze", "--raw-checksum", output)).Trim();
                if (checksum.Length != 32 || !checksum.All(Uri.IsHexDigit)) throw new MediaToolException("DNG 感光資料解碼失敗");
                using var format = JsonDocument.Parse(await Run("exiftool", "-j", "-n", "-DNGVersion", "-Compression", output));
                var info = format.RootElement[0];
                if (info.GetProperty("DNGVersion").GetString() != "1 7 1 0" || info.GetProperty("Compression").GetInt32() != 52546)
                    throw new MediaToolException("DNG 1.7.1／JPEG XL 格式驗證失敗");
                var dimensions = await ValidateSensor(tools, input, output, token, control);
                if (recipe == Recipe.Balanced)
                {
                    var sampleFormat = (await Run("exiftool", "-s3", "-n", "-SampleFormat", input)).Trim();
                    if (dimensions.BitDepth > 16 || sampleFormat.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Contains("3"))
                        throw new MediaToolException("浮點 RAW 無法逐樣本核對，保留原檔封存");
                    var sourcePixels = Path.Combine(temporary, "source.pnm");
                    var resultPixels = Path.Combine(temporary, "result.pnm");
                    await Run("dnglab", "process-raw", "--skip-steps", "all", input, sourcePixels);
                    await Run("dnglab", "process-raw", "--skip-steps", "all", output, resultPixels);
                    using var stream = File.OpenRead(sourcePixels);
                    var header = new byte[2];
                    stream.ReadExactly(header);
                    var pixelFormat = header.AsSpan().SequenceEqual("P5"u8) ? "gray16le" :
                        header.AsSpan().SequenceEqual("P6"u8) ? "rgb48le" : throw new MediaToolException("無法核對 RAW 無損像素");
                    var a = await Pixels(tools, sourcePixels, token, control, dimensions.Width, dimensions.Height, pixelFormat);
                    var b = await Pixels(tools, resultPixels, token, control, dimensions.Width, dimensions.Height, pixelFormat);
                    if (a != b) throw new MediaToolException("無損 DNG 感光像素與 RAW 原檔不同");
                }
            }
            else
            {
                var rendered = Path.Combine(temporary, "rendered.ppm");
                var reference = Path.Combine(temporary, "oriented.png");
                var decoded = Path.Combine(temporary, "decoded.ppm");
                await Run("dnglab", "process-raw", "--color-space", "srgb", "--denoise-luma", "0", "--denoise-chroma", "0",
                    "--sharpen", "0", input, rendered);
                var orientationText = (await Run("exiftool", "-s3", "-n", "-IFD0:Orientation", input)).Trim();
                _ = int.TryParse(orientationText, NumberStyles.Integer, CultureInfo.InvariantCulture, out var orientation);
                var filter = orientation switch
                {
                    2 => "hflip", 3 => "hflip,vflip", 4 => "vflip", 5 => "transpose=0",
                    6 => "transpose=1", 7 => "transpose=3", 8 => "transpose=2", _ => null
                };
                await tools.Analyze(["-v", "error", "-nostdin", "-n", "-noautorotate", "-i", rendered,
                    "-map_metadata", "-1", "-frames:v", "1", "-pix_fmt", "rgb48be",
                    .. (filter is null ? Array.Empty<string>() : new[] { "-vf", filter }), reference], token, control);
                await Run("cjxl", reference, output, "--distance", "1", "--effort", "7", "--container=1");
                await tools.RunHelper("exiftool", ["-n", "-overwrite_original", "-TagsFromFile", input, .. transfer,
                    "-EXIF:Orientation#=1", "-XMP-tiff:Orientation#=1", output], token, control);
                await Run("djxl", output, decoded, "--bits_per_sample=16");
                var original = await tools.Probe(reference, token, control);
                var result = await tools.Probe(decoded, token, control);
                if (original.Width <= 0 || original.Height <= 0 || original.Width != result.Width || original.Height != result.Height)
                    throw new MediaToolException("RAW 顯影尺寸驗證失敗");
            }
            var afterMetadata = await Metadata(output);
            foreach (var (key, value) in beforeMetadata)
            {
                if (recipe == Recipe.Small && (key == "Orientation" || key.EndsWith(":Orientation", StringComparison.Ordinal))) continue;
                if (!afterMetadata.TryGetValue(key, out var after) || !JsonElement.DeepEquals(value, after))
                    throw new MediaToolException("RAW 拍攝中繼資料未保留：" + key);
            }
            if (new FileInfo(output).Length <= 0) throw new MediaToolException("RAW 壓縮輸出為空");
        }
        catch (Exception error) when (error is JsonException or KeyNotFoundException or InvalidOperationException)
        { throw new MediaToolException("RAW 中繼資料無法驗證：" + error.Message); }
        catch (IOException error) when (error is not MediaToolException)
        { throw new MediaToolException("RAW 工具／檔案無法處理：" + error.Message); }
        finally { Directory.Delete(temporary, recursive: true); }
    }

    private static Task<string> Pixels(MediaTools tools, string path, CancellationToken token, RunControl control,
        int width = 0, int height = 0, string pixelFormat = "rgb48le") =>
        tools.Analyze(["-v", "error", "-xerror", "-nostdin", "-noautorotate", "-i", path, "-map", "0:v:0", "-frames:v", "1",
            .. (width > 0 ? new[] { "-vf", $"crop={width}:{height}:0:0:exact=1" } : Array.Empty<string>()),
            "-pix_fmt", pixelFormat, "-c:v", "rawvideo", "-threads", "1", "-f", "hash", "-"], token, control);

    private static async Task<(int Width, int Height, int BitDepth)> ValidateSensor(MediaTools tools, string original, string output, CancellationToken token, RunControl control)
    {
        async Task<JsonElement> Parameters(string path)
        {
            using var document = JsonDocument.Parse(await tools.RunHelper("dnglab", ["analyze", "--meta", "--json", path], token, control));
            return document.RootElement.GetProperty("data").GetProperty("metadata").GetProperty("rawParams").Clone();
        }
        var before = await Parameters(original);
        var after = await Parameters(output);
        foreach (var key in new[] { "rawWidth", "rawHeight" })
        {
            var a = before.GetProperty(key).GetInt32();
            var b = after.GetProperty(key).GetInt32();
            if (b < a || b - a >= 256) throw new MediaToolException("DNG 感光元件尺寸不同");
        }
        foreach (var key in new[] { "cropArea", "bitDepth", "blacklevels", "whitelevels" })
            if (!JsonElement.DeepEquals(before.GetProperty(key), after.GetProperty(key)))
                throw new MediaToolException("DNG 感光元件／白平衡資料不同：" + key);
        static (int, int, int, int) ActiveArea(JsonElement parameters)
        {
            var region = parameters.GetProperty("activeArea");
            if (region.ValueKind == JsonValueKind.Null)
                return (0, 0, parameters.GetProperty("rawWidth").GetInt32(), parameters.GetProperty("rawHeight").GetInt32());
            return (region.GetProperty("p").GetProperty("x").GetInt32(), region.GetProperty("p").GetProperty("y").GetInt32(),
                region.GetProperty("d").GetProperty("w").GetInt32(), region.GetProperty("d").GetProperty("h").GetInt32());
        }
        if (ActiveArea(before) != ActiveArea(after)) throw new MediaToolException("DNG 有效感光區域不同");
        var sourceWB = before.GetProperty("wbCoeffs").EnumerateArray().ToArray();
        var resultWB = after.GetProperty("wbCoeffs").EnumerateArray().ToArray();
        if (sourceWB.Length != resultWB.Length) throw new MediaToolException("DNG 白平衡資料遺失");
        foreach (var (a, b) in sourceWB.Zip(resultWB))
        {
            if (a.ValueKind == JsonValueKind.Null && b.ValueKind == JsonValueKind.Null) continue;
            if (a.ValueKind != JsonValueKind.Number || b.ValueKind != JsonValueKind.Number ||
                !a.TryGetDouble(out var x) || !b.TryGetDouble(out var y) || Math.Abs(x - y) > Math.Max(.0001, Math.Abs(x) * .0001))
                throw new MediaToolException("DNG 白平衡資料不同");
        }
        return (before.GetProperty("rawWidth").GetInt32(), before.GetProperty("rawHeight").GetInt32(), before.GetProperty("bitDepth").GetInt32());
    }
}
