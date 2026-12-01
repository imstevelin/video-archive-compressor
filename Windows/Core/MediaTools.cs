using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace VideoArchive;

public sealed class RunControl
{
    private readonly object gate = new();
    private readonly HashSet<Process> active = [];
    private readonly HashSet<Process> suspended = [];
    private TaskCompletionSource? resumed;

    public bool IsPaused { get { lock (gate) return resumed is not null; } }

    public void Pause()
    {
        lock (gate)
        {
            if (resumed is not null) return;
            resumed = new(TaskCreationOptions.RunContinuationsAsynchronously);
            try
            {
                foreach (var process in active) Suspend(process);
            }
            catch
            {
                Resume();
                throw;
            }
        }
    }

    public void Resume()
    {
        lock (gate)
        {
            foreach (var process in suspended.ToArray())
            {
                if (!process.HasExited && NtResumeProcess(process.Handle) != 0)
                    throw new IOException("無法繼續編碼程序，請安全停止此批次");
                suspended.Remove(process);
            }
            resumed?.TrySetResult();
            resumed = null;
        }
    }

    internal void Start(Process process, CancellationToken token)
    {
        lock (gate)
        {
            token.ThrowIfCancellationRequested();
            process.Start();
            active.Add(process);
            if (resumed is not null) Suspend(process);
        }
    }

    internal void Forget(Process process)
    {
        lock (gate)
        {
            active.Remove(process);
            suspended.Remove(process);
        }
    }

    public Task Wait(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        lock (gate) return resumed?.Task.WaitAsync(token) ?? Task.CompletedTask;
    }

    private void Suspend(Process process)
    {
        if (!OperatingSystem.IsWindows() || process.HasExited) return;
        if (NtSuspendProcess(process.Handle) == 0) suspended.Add(process);
        else if (!process.HasExited) throw new IOException("無法暫停編碼程序");
    }

    [DllImport("ntdll.dll")] private static extern int NtSuspendProcess(IntPtr handle);
    [DllImport("ntdll.dll")] private static extern int NtResumeProcess(IntPtr handle);
}

public sealed class MediaToolException(string message) : IOException(message);

public sealed class MediaTools(string? ffmpeg = null, string? ffprobe = null)
{
    private readonly string encoder = ffmpeg ?? ToolPath("ffmpeg");
    private readonly string probe = ffprobe ?? ToolPath("ffprobe");

    private static string ToolPath(string name)
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "tools", name + (OperatingSystem.IsWindows() ? ".exe" : ""));
        return File.Exists(bundled) ? bundled : Path.GetFileName(bundled);
    }

    public Task<string> RunHelper(string name, IEnumerable<string> arguments, CancellationToken token, RunControl control)
    {
        var folder = Environment.GetEnvironmentVariable("RAW_TOOLS_DIRECTORY");
        var bundled = Path.Combine(AppContext.BaseDirectory, "tools");
        var directory = folder ?? bundled;
        var executable = Path.Combine(directory, name + (OperatingSystem.IsWindows() ? ".exe" : ""));
        var environment = new Dictionary<string, string>();
        var library = Path.Combine(directory, OperatingSystem.IsWindows() ? "jxl.dll" : "lib/libjxl.0.11.dylib");
        if (File.Exists(library)) environment["RAWLER_LIBJXL"] = library;
        if (name == "exiftool" && OperatingSystem.IsWindows())
        {
            // Perl's Windows argv uses the active code page. Feed UTF-8 arguments over stdin instead.
            var entries = arguments.ToArray();
            if (entries.Any(x => x.Contains('\n') || x.Contains('\r')))
                throw new MediaToolException("中繼資料工具參數包含無效換行。");
            return Run(executable, ["-charset", "filename=UTF8", "-@", "-"], token, control,
                environment: environment, standardInput: string.Join("\n", entries) + "\n");
        }
        return Run(executable, arguments, token, control, environment: environment);
    }

    public async Task<string> EncoderList(CancellationToken token) =>
        await Run(encoder, ["-hide_banner", "-encoders"], token);

    public async Task<MediaInfo> Probe(string path, CancellationToken token, RunControl? control = null)
    {
        var json = await Run(probe, ["-v", "error", "-show_format", "-show_streams", "-of", "json", "-i", path], token, control);
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var streams = root.TryGetProperty("streams", out var array) ? array.EnumerateArray().ToArray() : [];
        var video = streams.FirstOrDefault(x => Text(x, "codec_type") == "video" && Int(Child(x, "disposition"), "attached_pic") != 1);
        var audio = streams.FirstOrDefault(x => Text(x, "codec_type") == "audio");
        var format = Child(root, "format");
        var duration = new[] { Double(format, "duration"), Double(video, "duration"), Double(audio, "duration") }.Max();
        var fps = Rational(Text(video, "avg_frame_rate"));
        if (fps == 0) fps = Rational(Text(video, "r_frame_rate"));
        var pixelFormat = Text(video, "pix_fmt");
        var rotation = 0;
        var sideData = Child(video, "side_data_list");
        if (sideData.ValueKind == JsonValueKind.Array)
            foreach (var item in sideData.EnumerateArray())
                if (Text(item, "rotation") is not null) rotation = Int(item, "rotation");
        return new()
        {
            VideoCodec = Text(video, "codec_name"), AudioCodec = Text(audio, "codec_name"),
            Width = Int(video, "width"), Height = Int(video, "height"), Duration = duration, Fps = fps,
            SampleRate = Int(audio, "sample_rate"), Channels = Int(audio, "channels"),
            AudioTracks = streams.Count(x => Text(x, "codec_type") == "audio"),
            SubtitleTracks = streams.Count(x => Text(x, "codec_type") == "subtitle"),
            DataTracks = streams.Count(x => Text(x, "codec_type") == "data"),
            BitDepth = Math.Max(Int(video, "bits_per_raw_sample"), InferDepth(pixelFormat)),
            PixelFormat = pixelFormat, ColorRange = Text(video, "color_range"),
            Primaries = Text(video, "color_primaries"), Transfer = Text(video, "color_transfer"),
            Matrix = Text(video, "color_space"), Format = Text(format, "format_name"),
            Brand = Text(Child(format, "tags"), "major_brand"), Rotation = rotation,
            Interlaced = Text(video, "field_order") is "tt" or "tb" or "bb" or "bt"
        };
    }

    public Task Encode(IEnumerable<string> arguments, double duration, Action<double>? progress, CancellationToken token,
        RunControl? control, bool lowPriority = false)
    {
        return Run(encoder, arguments, token, control, lowPriority, line =>
        {
            const string prefix = "out_time_us=";
            if (duration > 0 && line.StartsWith(prefix, StringComparison.Ordinal) &&
                long.TryParse(line.AsSpan(prefix.Length), CultureInfo.InvariantCulture, out var microseconds))
                progress?.Invoke(Math.Clamp(microseconds / (duration * 1_000_000), 0, 1));
        });
    }

    public Task<string> Analyze(IEnumerable<string> arguments, CancellationToken token, RunControl? control = null) =>
        Run(encoder, arguments, token, control);

    private static async Task<string> Run(string executable, IEnumerable<string> arguments, CancellationToken token,
        RunControl? control = null, bool lowPriority = false, Action<string>? lineReceived = null, Dictionary<string, string>? environment = null, string? standardInput = null)
    {
        token.ThrowIfCancellationRequested();
        if (control is not null) await control.Wait(token);
        using var process = new Process
        {
            StartInfo = new(executable)
            {
                CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true,
                RedirectStandardError = true, RedirectStandardInput = standardInput is not null,
                StandardInputEncoding = standardInput is not null ? new UTF8Encoding(false) : null, StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            }
        };
        foreach (var argument in arguments) process.StartInfo.ArgumentList.Add(argument);
        if (environment is not null)
            foreach (var (key, value) in environment) process.StartInfo.Environment[key] = value;
        bool started = false;
        try
        {
            if (control is null) process.Start(); else control.Start(process, token);
            started = true;
            using var cancel = token.Register(() => Kill(process));
            if (lowPriority && OperatingSystem.IsWindows())
            {
                try { process.PriorityClass = ProcessPriorityClass.BelowNormal; }
                catch (Exception error) when (error is InvalidOperationException or Win32Exception) { }
            }

            var stderr = ReadBounded(process.StandardError, 16_384);
            var stdout = lineReceived is null
                ? ReadBounded(process.StandardOutput, 8 * 1024 * 1024)
                : ReadProgress(process.StandardOutput, lineReceived);
            if (standardInput is not null)
            {
                await process.StandardInput.WriteAsync(standardInput.AsMemory(), token);
                process.StandardInput.Close();
            }
            await process.WaitForExitAsync(CancellationToken.None);
            var output = await stdout;
            var errorOutput = await stderr;
            token.ThrowIfCancellationRequested();
            if (process.ExitCode != 0)
                throw new MediaToolException(string.IsNullOrWhiteSpace(errorOutput)
                    ? $"媒體工具結束碼：{process.ExitCode}" : errorOutput.Trim());
            return output;
        }
        catch (Win32Exception error) { throw new IOException($"無法啟動 {Path.GetFileName(executable)}", error); }
        finally
        {
            if (started || control is not null) Kill(process);
            control?.Forget(process);
        }
    }

    private static void Kill(Process process)
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
        catch (Exception error) when (error is InvalidOperationException or Win32Exception) { }
    }

    private static async Task<string> ReadBounded(StreamReader reader, int limit)
    {
        var result = new StringBuilder();
        var buffer = new char[4096];
        int read;
        while ((read = await reader.ReadAsync(buffer)) > 0)
        {
            var remaining = limit - result.Length;
            if (remaining > 0) result.Append(buffer, 0, Math.Min(remaining, read));
        }
        return result.ToString();
    }

    private static async Task<string> ReadProgress(StreamReader reader, Action<string> received)
    {
        while (await reader.ReadLineAsync() is { } line) received(line);
        return "";
    }

    private static JsonElement Child(JsonElement parent, string name) =>
        parent.ValueKind == JsonValueKind.Object && parent.TryGetProperty(name, out var value) ? value : default;

    private static string? Text(JsonElement parent, string name)
    {
        var value = Child(parent, name);
        return value.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null ? null : value.ToString();
    }

    private static int Int(JsonElement parent, string name) =>
        int.TryParse(Text(parent, name), CultureInfo.InvariantCulture, out var number) ? number : 0;

    private static double Double(JsonElement parent, string name) =>
        double.TryParse(Text(parent, name), CultureInfo.InvariantCulture, out var number) && double.IsFinite(number) ? number : 0;

    private static double Rational(string? value)
    {
        var parts = value?.Split('/');
        return parts is { Length: 2 } && double.TryParse(parts[0], CultureInfo.InvariantCulture, out var numerator) &&
            double.TryParse(parts[1], CultureInfo.InvariantCulture, out var denominator) && denominator > 0
            ? numerator / denominator : 0;
    }

    private static int InferDepth(string? format)
    {
        if (format is null) return 0;
        if (System.Text.RegularExpressions.Regex.Match(format, @"(9|10|12|14|16)(le|be)$") is { Success: true } match)
            return int.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture);
        if (format.StartsWith("p010", StringComparison.Ordinal) || format.StartsWith("p210", StringComparison.Ordinal)) return 10;
        return 8;
    }
}
