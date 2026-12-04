namespace VideoArchive;

public enum FormatKind { Video, Audio, Photo, Raw, Copy }
public enum FormatAction { Standard, Copy, Encode }
public enum StandaloneCodec { WavPack, Opus }

public sealed record FormatRule
{
    public FormatAction Action { get; init; }
    public Settings? Video { get; init; }
    public StandaloneCodec? Audio { get; init; }
    public int? OpusBitrate { get; init; }
    public bool? AudioMetadata { get; init; }
    public int? ImageQuality { get; init; }
    public int? ImageEffort { get; init; }
    public double? RawDistance { get; init; }
    public int? RawEffort { get; init; }
}

public static class ArchiveFormats
{
    public static string ForPath(string path) => Path.GetExtension(path).TrimStart('.').ToLowerInvariant();

    public static bool IsMasterAudioExtension(string extension) => Scanner.Master.Contains(extension);

    public static string[] Extensions(FormatKind kind) => kind switch
    {
        FormatKind.Video => Scanner.Video.Order().ToArray(),
        FormatKind.Audio => Scanner.Master.Concat(Scanner.Audio).Order().ToArray(),
        FormatKind.Photo => Scanner.Images.Except(RawImageArchive.Extensions).Order().ToArray(),
        FormatKind.Raw => RawImageArchive.Extensions.Order().ToArray(),
        _ => [.. Scanner.Sidecars.Order(), ""]
    };

    public static FormatRule? Rule(Job job, Settings settings) =>
        settings.FormatProfiles?.GetValueOrDefault(settings.Recipe)?.GetValueOrDefault(ForPath(job.Relative));

    public static bool IsVideo(Job job) => job.Role is Role.Camera or Role.Finished or Role.Video;

    public static Settings VideoSettings(Job job, Settings settings) =>
        Rule(job, settings)?.Video is { } video ? video with { Recipe = settings.Recipe } : settings;
}
