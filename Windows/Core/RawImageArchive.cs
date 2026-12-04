using System.Text.Json;

namespace VideoArchive;

public static class RawImageArchive
{
    internal static readonly HashSet<string> Extensions = new(
        "raw dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw erf 3fr fff iiq mos mef mrw kdc dcr dcs rwl".Split(' '),
        StringComparer.OrdinalIgnoreCase);
    private static readonly string[] MetadataTags = ["EXIF:Make", "EXIF:Model", "EXIF:LensModel", "EXIF:ExposureTime",
        "EXIF:FNumber", "EXIF:ISO", "EXIF:DateTimeOriginal", "EXIF:CreateDate", "EXIF:OffsetTimeOriginal",
        "EXIF:FocalLength", "EXIF:Artist", "EXIF:Copyright", "EXIF:Orientation", "GPS:all", "XMP:all"];

    public static bool Supports(string path) => Extensions.Contains(Path.GetExtension(path).TrimStart('.'));
    public static string Distance(Recipe recipe, double? distance = null) =>
        distance?.ToString(System.Globalization.CultureInfo.InvariantCulture) ?? (recipe switch
    {
        Recipe.Quality => "0.2", Recipe.Small => "1.0", _ => "0.5"
    });
    public static bool MeetsSavings(long inputBytes, long outputBytes)
    {
        if (inputBytes <= 0 || outputBytes <= 0) return false;
        var required = inputBytes / 20 + (inputBytes % 20 == 0 ? 0 : 1);
        return outputBytes <= inputBytes - required;
    }
    // Calibrated conservatively against real Sony ARW samples, with scene-complexity headroom; this is a size
    // forecast, not a promise or a scratch-disk space budget.
    public static long EstimatedBytes(long originalBytes, Recipe recipe)
    {
        if (originalBytes <= 0) return 0;
        var percent = recipe switch { Recipe.Quality => 55L, Recipe.Small => 18L, _ => 35L };
        var scaled = originalBytes / 100 * percent + originalBytes % 100 * percent / 100;
        var estimate = Math.Max(160 * 1024, scaled);
        return MeetsSavings(originalBytes, estimate) ? estimate : originalBytes;
    }
    public static string Summary(Recipe recipe, double? distance = null) =>
        $"RAW → 有損 DNG 1.7.1（JPEG XL distance {Distance(recipe, distance)}；原解析度、保留 RAW 調整能力；至少縮小 5%）";

    public static EncodingPlan Plan(Recipe recipe, double? distance = null, int? effort = null) =>
        new(Summary(recipe, distance), "dng", "raw-dng-d" + Distance(recipe, distance), [], StillImage: true, RawImage: true,
            RawDistance: distance, RawEffort: effort);

    public static async Task Compress(MediaTools tools, string input, string output, Recipe recipe,
        CancellationToken token, RunControl control, double? distance = null, int? effort = null)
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
            var transfer = MetadataTags.Select(x => x == "XMP:all" ? "-XMP" : "-" + x);
            await Run("dnglab", "convert", "--compression", "jxl", "--jxl-distance", Distance(recipe, distance), "--jxl-effort", (effort ?? 7).ToString(System.Globalization.CultureInfo.InvariantCulture),
                "--embed-raw", "false", "--dng-preview", "false", "--dng-thumbnail", "false", input, output);
            await tools.RunHelper("exiftool", ["-n", "-overwrite_original", "-TagsFromFile", input, .. transfer, output], token, control);
            var checksum = (await Run("dnglab", "analyze", "--raw-checksum", output)).Trim();
            if (checksum.Length != 32 || !checksum.All(Uri.IsHexDigit)) throw new MediaToolException("DNG 感光資料解碼失敗");
            using var format = JsonDocument.Parse(await Run("exiftool", "-j", "-n", "-DNGVersion", "-Compression", output));
            var info = format.RootElement[0];
            if (info.GetProperty("DNGVersion").GetString() != "1 7 1 0" || info.GetProperty("Compression").GetInt32() != 52546)
                throw new MediaToolException("DNG 1.7.1／JPEG XL 格式驗證失敗");
            await ValidateSensor(tools, input, output, token, control);
            var afterMetadata = await Metadata(output);
            foreach (var (key, value) in beforeMetadata)
            {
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

    private static async Task ValidateSensor(MediaTools tools, string original, string output, CancellationToken token, RunControl control)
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
    }
}
