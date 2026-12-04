using System.Globalization;

namespace VideoArchive;

public sealed record EncodingPlan(string Name, string Extension, string? Codec, string[] Options,
    int LongEdge = 0, int ShortEdge = 0, int BitDepth = 0, bool Lossless = false, bool StillImage = false, bool RawImage = false,
    int? StandaloneBitrate = null, double? RawDistance = null, int? RawEffort = null)
{
    public bool Transcodes => Codec is not null;
    public string Specification => Name;

    public string[] Arguments(string input, string output) =>
    [
        "-hide_banner", "-loglevel", "error", "-nostdin", "-n", .. (StillImage ? new[] { "-noautorotate" } : []),
        "-i", input, .. Options, "-progress", "pipe:1", "-nostats", output
    ];

    public static readonly string[] EncoderNames = ["libx265", "libx264", "libsvtav1", "hevc_nvenc", "hevc_qsv", "hevc_amf"];

    public static EncodingPlan For(Job job, Settings settings)
    {
        var rule = ArchiveFormats.Rule(job, settings);
        if (rule?.Action == FormatAction.Copy) return new("原檔複製", "", null, []);
        if (job.Role == Role.Image) return ImageArchive.Plan(job, settings);
        if (job.Role == Role.AudioMaster || (job.Role == Role.CompressedAudio && rule?.Action == FormatAction.Encode))
        {
            var lossless = rule?.Audio is { } selected ? selected == StandaloneCodec.WavPack : settings.Recipe == Recipe.Quality;
            var codec = lossless ? "wavpack" : "opus";
            var bitrate = rule?.OpusBitrate ?? (settings.Recipe == Recipe.Small ? 64 : 96);
            var args = new List<string> { "-map", "0:a:0", "-vn", "-map_metadata", (rule?.AudioMetadata ?? settings.Metadata) ? "0" : "-1" };
            if (lossless) args.AddRange(["-c:a", "wavpack"]);
            else
            {
                args.AddRange(["-c:a", "libopus", "-b:a", bitrate + "k", "-vbr", "on", "-application", "audio"]);
                if (job.Media.Channels > 2) args.AddRange(["-mapping_family", "1"]);
            }
            return new(lossless ? "WavPack 無損" : $"Opus {bitrate} kbps", lossless ? "wv" : "opus", codec, [.. args], Lossless: lossless, StandaloneBitrate: lossless ? null : bitrate);
        }

        if (!ArchiveFormats.IsVideo(job))
            return new("原檔複製", "", null, []);

        settings = ArchiveFormats.VideoSettings(job, settings);
        var camera = job.Role == Role.Camera;
        var quality = settings.Recipe == Recipe.Quality;
        var small = settings.Recipe == Recipe.Small;
        var hardware = IsHardware(settings.Encoder);
        var encoder = EncoderNames[(int)settings.Encoder];
        var codecName = settings.Encoder switch { Encoder.X264 => "h264", Encoder.Av1 => "av1", _ => "hevc" };
        var crf = settings.Crf ?? (settings.Encoder switch
        {
            Encoder.X264 => quality ? 18 : small ? (camera ? 23 : 24) : (camera ? 20 : 21),
            Encoder.Av1 => quality ? 25 : small ? (camera ? 33 : 35) : (camera ? 28 : 30),
            _ => quality ? 18 : small ? (camera ? 24 : 26) : (camera ? 20 : 22)
        });
        var longEdge = settings.LongEdge ?? (quality ? 0 : 1920);
        var shortEdge = settings.ShortEdge ?? (quality ? 0 : 1080);
        var source = job.Media;
        var highBit = source.BitDepth > 8 || source.Transfer is "smpte2084" or "arib-std-b67";
        var pixelFormat = settings.PixelFormat.Length > 0 ? settings.PixelFormat :
            highBit ? (source.PixelFormat?.StartsWith("yuv422", StringComparison.Ordinal) == true &&
                settings.Encoder is Encoder.X265 or Encoder.X264 ? "yuv422p10le" : hardware ? "p010le" : "yuv420p10le")
                : hardware ? "nv12" : "yuv420p";
        if (hardware && pixelFormat == "yuv420p10le") pixelFormat = "p010le";
        if (hardware && pixelFormat == "yuv420p") pixelFormat = "nv12";
        var bitDepth = pixelFormat.Contains("10", StringComparison.Ordinal) ? 10 : 8;

        var output = new List<string> { "-map", "0:V:0", "-map", "0:a?" };
        if (settings.Container == "mkv" && settings.Subtitles) output.AddRange(["-map", "0:s?", "-c:s", "copy"]);
        output.AddRange(["-map_metadata", settings.Metadata ? "0" : "-1", "-map_chapters", settings.Chapters ? "0" : "-1"]);

        var filters = new List<string>();
        if (settings.Deinterlace || source.Interlaced) filters.Add("bwdif=mode=send_frame:parity=auto:deint=all");
        if (longEdge > 0 && shortEdge > 0)
        {
            filters.Add($"scale=w='if(gte(iw,ih),min({longEdge},iw),min({shortEdge},iw))':" +
                $"h='if(gte(iw,ih),min({shortEdge},ih),min({longEdge},ih))':" +
                "force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos+accurate_rnd+full_chroma_int");
        }
        else if ((source.Width & 1) == 1 || (source.Height & 1) == 1)
        {
            filters.Add("pad=ceil(iw/2)*2:ceil(ih/2)*2");
        }
        if (settings.Effects.Enabled) filters.AddRange(EffectFilters(settings.Effects, source, bitDepth, pixelFormat));
        if (settings.FrameRate.Length > 0) filters.Add("fps=" + settings.FrameRate);
        if (filters.Count > 0) output.AddRange(["-vf", string.Join(',', filters)]);
        output.AddRange(["-c:v", encoder]);
        var preset = settings.Preset ?? "medium";
        if (settings.Encoder is Encoder.X265 or Encoder.X264) output.AddRange(["-preset", preset]);
        if (settings.Encoder == Encoder.X265 && camera && quality) output.AddRange(["-tune", "grain"]);
        if (settings.Encoder == Encoder.Av1)
        {
            var av1Preset = preset switch { "slow" => "4", "fast" => "8", "veryfast" => "10", _ => "6" };
            output.AddRange(["-preset", av1Preset, "-svtav1-params", "tune=0"]);
        }

        if (settings.AverageBitrate is int average)
        {
            var peak = Math.Max(average, settings.PeakBitrate ?? average);
            output.AddRange(["-b:v", $"{average}k", "-maxrate", $"{peak}k", "-bufsize", $"{peak * 2}k"]);
        }
        else switch (settings.Encoder)
        {
            case Encoder.Nvenc: output.AddRange(["-preset", "p5", "-rc", "vbr", "-cq", $"{crf}", "-b:v", "0"]); break;
            case Encoder.Qsv: output.AddRange(["-preset", "medium", "-global_quality", $"{Math.Max(1, crf)}"]); break;
            case Encoder.Amf: output.AddRange(["-quality", "balanced", "-rc", "cqp", "-qp_i", $"{crf}", "-qp_p", $"{crf}"]); break;
            default: output.AddRange(["-crf", crf.ToString(CultureInfo.InvariantCulture)]); break;
        }
        if (hardware) output.AddRange(["-profile:v", bitDepth > 8 ? "main10" : "main"]);
        output.AddRange(["-pix_fmt", pixelFormat, "-fps_mode", "passthrough"]);
        foreach (var (option, value) in new[]
        {
            ("-color_range", source.ColorRange), ("-color_primaries", source.Primaries),
            ("-color_trc", source.Transfer), ("-colorspace", source.Matrix)
        })
            if (KnownColor(value)) output.AddRange([option, value!]);

        if (settings.Container != "mkv")
        {
            if (codecName == "hevc") output.AddRange(["-tag:v", "hvc1"]);
            if (settings.FastStart) output.AddRange(["-movflags", "+faststart"]);
        }
        output.AddRange(["-c:a", settings.AudioCodec]);
        if (settings.AudioCodec != "copy")
            output.AddRange(["-b:a", $"{settings.AudioBitrate ?? (quality ? 256 : small ? 128 : 192)}k"]);
        var rate = settings.AverageBitrate is int bits ? $"{bits:N0} kbps" : $"{(hardware ? "品質" : "CRF")} {crf}";
        var size = longEdge > 0 ? $"{longEdge}×{shortEdge} 內" : "原解析度";
        return new($"{encoder} · {rate} · {size} · {bitDepth}-bit · {settings.Container.ToUpperInvariant()}",
            settings.Container, codecName, [.. output], longEdge, shortEdge, bitDepth);
    }

    private static IEnumerable<string> EffectFilters(FrameEffects effects, MediaInfo source, int bitDepth, string pixelFormat)
    {
        static string Number(double number) => number.ToString("0.######", CultureInfo.InvariantCulture);
        if (effects.Exposure != 0 || effects.Contrast != 1 || effects.Saturation != 1)
        {
            yield return "format=" + (pixelFormat is "p010le" ? "yuv420p10le" : pixelFormat is "nv12" ? "yuv420p" : pixelFormat);
            var scale = 1 << (bitDepth - 8);
            var maximum = (1 << bitDepth) - 1;
            var black = (source.ColorRange == "pc" ? 0 : 16) * scale;
            var midpoint = Number((source.ColorRange == "pc" ? 127.5 : 125.5) * scale);
            var neutral = 128 * scale;
            var exposure = Number(Math.Pow(2, effects.Exposure));
            var contrast = Number(effects.Contrast);
            var saturation = Number(effects.Saturation);
            string Chroma(string component) => $"clip(({component}(X,Y)-{neutral})*{saturation}+{neutral},0,{maximum})";
            yield return $"geq=lum='clip(((lum(X,Y)-{black})*{exposure}+{black}-{midpoint})*{contrast}+{midpoint},0,{maximum})':" +
                $"cb='{Chroma("cb")}':cr='{Chroma("cr")}'";
        }
        if (effects.Blur > 0) yield return "gblur=sigma=" + Number(effects.Blur);
        if (effects.Sharpen > 0) yield return $"unsharp=luma_amount={Number(effects.Sharpen)}:chroma_amount=0";
    }

    public static bool IsHardware(Encoder encoder) => encoder is Encoder.Nvenc or Encoder.Qsv or Encoder.Amf;

    public static bool KnownColor(string? value) => !string.IsNullOrEmpty(value) && value is not ("unknown" or "unspecified" or "reserved");

    public double Work(Job job, Settings settings, bool network)
    {
        var io = job.Bytes / (network ? 55_000_000.0 : 180_000_000.0);
        if (!Transcodes || job.Media.Duration <= 0) return Math.Max(.12, io + (job.Role == Role.Image ? .4 : 0));
        if (job.Role is Role.AudioMaster or Role.CompressedAudio) return Math.Max(.15, io + job.Media.Duration / 55);
        settings = ArchiveFormats.VideoSettings(job, settings);
        var inputPixels = Math.Max(0.1, (double)job.Media.Width * job.Media.Height / (1920 * 1080));
        var pixels = LongEdge == 0 ? inputPixels : Math.Min(inputPixels, (double)LongEdge * ShortEdge / (1920 * 1080));
        var fps = job.Media.Fps > 0 ? job.Media.Fps : 30;
        var speed = settings.Preset switch { "slow" => 0.65, "fast" => 1.6, "veryfast" => 2.3, _ => 1 };
        var throughput = IsHardware(settings.Encoder) ? 150 : settings.Encoder == Encoder.X264 ? 95 : settings.Encoder == Encoder.Av1 ? 23 : 37;
        return Math.Max(.2, io + job.Media.Duration * fps * Math.Pow(pixels, .8) / (throughput * speed));
    }

    public long EstimatedBytes(Job job, Settings settings)
    {
        if (job.State == JobState.Completed && job.Receipt is { Published: true } actual) return actual.Bytes;
        if (RawImage) return RawDistance is null ? RawImageArchive.EstimatedBytes(job.Bytes, settings.Recipe) : job.Bytes;
        if (!Transcodes || job.Media.Duration <= 0) return job.Bytes;
        if (job.Role is Role.AudioMaster or Role.CompressedAudio)
            return Lossless ? (long)(job.Bytes * .64) : Math.Min(job.Bytes, (long)(job.Media.Duration * (StandaloneBitrate ?? 96) * 125));
        settings = ArchiveFormats.VideoSettings(job, settings);
        if (settings.AverageBitrate is int kbps)
            return Math.Min(job.Bytes, (long)(job.Media.Duration * (kbps + (settings.AudioBitrate ?? 192)) * 125));
        var mbps = settings.Recipe switch
        {
            Recipe.Quality => job.Role == Role.Camera ? 22.38 : 4.43,
            Recipe.Small => job.Role == Role.Camera ? .99 : 1.38,
            _ => job.Role == Role.Camera ? 1.78 : 2.49
        };
        return Math.Min(job.Bytes, (long)(job.Media.Duration * (mbps + .192) * 125_000));
    }

    public async Task Validate(MediaTools tools, Job job, Settings settings, string original, string output,
        CancellationToken token, RunControl control)
    {
        if (new FileInfo(output).Length <= 0) throw new MediaToolException("輸出是空檔");
        if (RawImage) return; // RAW pipeline validates sensor data, decoding and metadata before returning.
        if (job.Role == Role.Image)
        {
            await ImageArchive.Validate(tools, original, output, token, control);
            return;
        }
        var after = await tools.Probe(output, token, control);
        var before = job.Media;
        var isAudio = job.Role is Role.AudioMaster or Role.CompressedAudio;
        if (before.Duration > 0 && (after.Duration <= 0 || Math.Abs(before.Duration - after.Duration) >
            Math.Max(isAudio ? .12 : .25, before.Duration * .01)))
            throw new MediaToolException("時長驗證失敗");
        if (isAudio)
        {
            if (after.AudioCodec != Codec || after.AudioTracks != 1 || before.Channels != after.Channels ||
                (Lossless && before.SampleRate != after.SampleRate))
                throw new MediaToolException("音訊編碼／聲道／取樣率驗證失敗");
            if (Lossless) await ValidatePcm(tools, original, output, before.AudioCodec, token, control);
            return;
        }

        settings = ArchiveFormats.VideoSettings(job, settings);
        if (after.VideoCodec != Codec || after.Width <= 0 || after.Height <= 0 ||
            after.AudioTracks != before.AudioTracks || (settings.Container == "mkv" && settings.Subtitles &&
                after.SubtitleTracks != before.SubtitleTracks))
            throw new MediaToolException("影片編碼／解析度／軌道驗證失敗");
        var outputLong = Math.Max(after.Width, after.Height);
        var outputShort = Math.Min(after.Width, after.Height);
        var inputLong = Math.Max(before.Width, before.Height);
        var inputShort = Math.Min(before.Width, before.Height);
        if (LongEdge > 0 && (outputLong > Math.Min(LongEdge, inputLong) || outputShort > Math.Min(ShortEdge, inputShort)))
            throw new MediaToolException("輸出解析度超過上限");
        if (LongEdge == 0 && (outputLong != (inputLong + 1) / 2 * 2 || outputShort != (inputShort + 1) / 2 * 2))
            throw new MediaToolException("輸出未保留原解析度");
        if (after.BitDepth < BitDepth || (settings.PixelFormat.Length == 0 && after.BitDepth < before.BitDepth))
            throw new MediaToolException("輸出未保留所需位深");
        foreach (var (source, result) in new[] { (before.ColorRange, after.ColorRange), (before.Transfer, after.Transfer),
            (before.Primaries, after.Primaries), (before.Matrix, after.Matrix) })
            if (KnownColor(source) && source != result) throw new MediaToolException($"輸出未保留色彩標記 {source}");
    }

    private static async Task ValidatePcm(MediaTools tools, string original, string output, string? codec,
        CancellationToken token, RunControl control)
    {
        // 64-bit float PCM cannot be proven lossless with WavPack's 32-bit float path.
        if (codec?.Contains("f64", StringComparison.Ordinal) == true || codec?.Contains("s64", StringComparison.Ordinal) == true)
            throw new MediaToolException("原始 64-bit 音訊以原檔封存");
        var sampleType = codec?.Contains("f32", StringComparison.Ordinal) == true ? "pcm_f32le" : "pcm_s32le";
        async Task<string> Hash(string path) => (await tools.Analyze(
            ["-v", "error", "-nostdin", "-i", path, "-map", "0:a:0", "-c:a", sampleType, "-f", "hash", "-"], token, control)).Trim();
        if (await Hash(original) != await Hash(output))
            throw new MediaToolException("WavPack 解碼後的 PCM 與原檔不相同");
    }
}
