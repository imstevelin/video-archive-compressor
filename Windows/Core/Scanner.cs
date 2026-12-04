using System.Collections.Concurrent;
using System.Xml;

namespace VideoArchive;

public sealed class Scanner(MediaTools tools)
{
    internal static readonly HashSet<string> Video = Set("mov mp4 m4v mkv avi mts m2ts mpg mpeg wmv webm flv 3gp crm braw r3d mxf");
    internal static readonly HashSet<string> Master = Set("wav wave aif aiff caf w64");
    internal static readonly HashSet<string> Audio = Set("mp3 m4a aac opus flac wv");
    internal static readonly HashSet<string> Images = Set("jpeg jpg jpe jfif png heic heif tif tiff bmp gif webp avif dng cr2 cr3 nef arw raf raw svg psd psb icns ico");
    internal static readonly HashSet<string> Sidecars = Set("xml xmp bim cube");
    private static readonly HashSet<string> Delivered = Set("輸出 成品 完成 output outputs export exports deliverable final");
    private static readonly HashSet<string> Camera = Set("畫面 素材 原始 footage camera original originals clips dcim");

    public async Task<Project> Scan(string folder, Action<int>? progress, CancellationToken token)
    {
        folder = ArchiveFiles.Normalize(folder);
        var jobs = new ConcurrentBag<Job>();
        var count = 0;
        await Parallel.ForEachAsync(ArchiveFiles.Enumerate(folder, token),
            new ParallelOptions { MaxDegreeOfParallelism = 4, CancellationToken = token }, async (path, cancellation) =>
        {
            var file = new FileInfo(path);
            var relative = Path.GetRelativePath(folder, path);
            var ext = file.Extension.TrimStart('.');
            var metadata = new MediaInfo();
            string? probeError = null;
            if (Video.Contains(ext) || Master.Contains(ext) || Audio.Contains(ext))
            {
                try { metadata = await tools.Probe(path, cancellation); }
                catch (MediaToolException error) { probeError = Abbreviate(error.Message); }
            }
            var (role, reason) = Classify(path, relative, ext, metadata);
            jobs.Add(new Job
            {
                Relative = relative, Bytes = file.Length, SourceWriteTimeUtc = file.LastWriteTimeUtc,
                Media = metadata, Role = role, Reason = probeError is null ? reason : $"{reason}。探測：{probeError}"
            });
            progress?.Invoke(Interlocked.Increment(ref count));
        });
        var name = Path.GetFileName(folder);
        return new Project
        {
            Source = folder, Name = string.IsNullOrWhiteSpace(name) ? "媒體專案" : name,
            Jobs = jobs.OrderBy(job => job.Relative, ArchiveFiles.PathComparer).ToList()
        };
    }

    private static (Role, string) Classify(string path, string relative, string extension, MediaInfo media)
    {
        if (Sidecars.Contains(extension)) return (Role.Sidecar, "保留相機側錄或 LUT");
        if (Images.Contains(extension) || RawImageArchive.Supports(path)) return (Role.Image, "優先保留原格式、尺寸、透明度與中繼資料");
        if (Master.Contains(extension) || (Audio.Contains(extension) && media.AudioCodec?.StartsWith("pcm_", StringComparison.Ordinal) == true))
            return (Role.AudioMaster, "WAV／AIFF／PCM 音訊母檔");
        if (Audio.Contains(extension)) return (Role.CompressedAudio, "保留已封裝的音訊");
        if (!Video.Contains(extension)) return (Role.Attachment, "保留專案檔案與原有路徑");

        var folders = relative.Split(Path.DirectorySeparatorChar).SkipLast(1).ToArray();
        var sony = SonyLog(path);
        if (sony is not null) return (Role.Camera, $"側錄確認 {sony}");
        if (folders.Any(Delivered.Contains)) return (Role.Finished, "專案路徑顯示為輸出或交付影片");
        var score = 0;
        var hints = new List<string>();
        void Add(bool present, int points, string hint)
        {
            if (!present) return;
            score += points;
            hints.Add(hint);
        }
        Add(folders.Any(Camera.Contains), 3, "相機素材路徑");
        Add(media.Brand?.Contains("xavc", StringComparison.OrdinalIgnoreCase) == true ||
            media.Format?.Contains("mxf", StringComparison.OrdinalIgnoreCase) == true, 4, "相機封裝");
        Add(media.DataTracks > 0, 2, "輔助資料軌");
        Add(media.BitDepth > 8, 1, "10-bit 以上");
        Add(media.ColorRange == "pc", 1, "全範圍");
        Add(media.AudioCodec?.StartsWith("pcm_", StringComparison.Ordinal) == true, 1, "內嵌 PCM");
        Add((long)media.Width * media.Height >= 3840 * 2160, 1, "4K");
        return score >= 4 ? (Role.Camera, string.Join("、", hints)) : (Role.Video, "依一般影片封存");
    }

    private static string? SonyLog(string path)
    {
        var name = Path.GetFileNameWithoutExtension(path);
        var folder = Path.GetDirectoryName(path)!;
        foreach (var candidate in Directory.EnumerateFiles(folder, "*.xml",
            new EnumerationOptions { MatchCasing = MatchCasing.CaseInsensitive, AttributesToSkip = FileAttributes.ReparsePoint }))
        {
            var filename = Path.GetFileNameWithoutExtension(candidate);
            if (!filename.Equals(name, StringComparison.OrdinalIgnoreCase) &&
                !filename.Equals(name + "M01", StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                using var xml = XmlReader.Create(candidate, new XmlReaderSettings
                {
                    DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null, MaxCharactersInDocument = 4 * 1024 * 1024
                });
                string? gamma = null, gamut = null;
                while (xml.Read())
                {
                    if (xml.NodeType != XmlNodeType.Element) continue;
                    switch (xml.GetAttribute("name")?.ToLowerInvariant())
                    {
                        case "capturegammaequation": gamma = xml.GetAttribute("value"); break;
                        case "capturecolorprimaries": gamut = xml.GetAttribute("value"); break;
                    }
                }
                if (gamma?.Contains("log", StringComparison.OrdinalIgnoreCase) == true)
                    return string.IsNullOrWhiteSpace(gamut) ? gamma : $"{gamma}／{gamut}";
            }
            catch (Exception error) when (error is XmlException or IOException or UnauthorizedAccessException) { }
        }
        return null;
    }

    public static string Abbreviate(string message) => message.Length > 1800 ? message[..1800] + "…" : message;
    private static HashSet<string> Set(string words) => new(words.Split(' '), StringComparer.OrdinalIgnoreCase);
}
