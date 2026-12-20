using System.Text.Json.Serialization;

namespace VideoArchive;

public enum Recipe { Quality, Balanced, Small, Custom }
public enum Encoder { X265, X264, Av1, Nvenc, Qsv, Amf }
public enum Role { Camera, Finished, Video, AudioMaster, CompressedAudio, Image, Attachment, Sidecar }
public enum JobState { Waiting, Completed, Failed, Canceled }
public enum BatchResult { Finished, Canceled }
public enum ArchiveState { Working, Paused, Failed, Completed, Canceled }

public sealed record Settings
{
    public Recipe Recipe { get; init; } = Recipe.Balanced;
    public Dictionary<Recipe, Dictionary<string, FormatRule>>? FormatProfiles { get; init; }
    public Encoder Encoder { get; init; }
    public string? Destination { get; init; }
    public string Container { get; init; } = "mp4";
    public bool Metadata { get; init; } = true;
    public bool Chapters { get; init; } = true;
    public bool Subtitles { get; init; } = true;
    public bool FastStart { get; init; }
    public bool LowPriority { get; init; }
    public bool StageNetwork { get; init; }
    public bool DeleteOriginals { get; init; }
    public bool Deinterlace { get; init; }
    public string FrameRate { get; init; } = "";
    public string? Preset { get; init; }
    public int? Crf { get; init; }
    public int? LongEdge { get; init; }
    public int? ShortEdge { get; init; }
    public int? AverageBitrate { get; init; }
    public int? PeakBitrate { get; init; }
    public string PixelFormat { get; init; } = "";
    public string AudioCodec { get; init; } = "aac";
    public int? AudioBitrate { get; init; }
    public int HardwareConcurrency { get; init; } = 1;
    public FrameEffects Effects { get; init; } = new();
}

public sealed record FrameEffects
{
    public bool Enabled { get; init; }
    public double Exposure { get; init; }
    public double Contrast { get; init; } = 1;
    public double Saturation { get; init; } = 1;
    public double Blur { get; init; }
    public double Sharpen { get; init; }
}

public sealed class Archive
{
    public Settings Settings { get; set; } = new();
    public List<string> DraftSources { get; set; } = [];
    public BatchResult? Result { get; set; }
    public string? OfflineSource { get; set; }
    public List<Project> Projects { get; set; } = [];
    public List<Project> History { get; set; } = [];
}

public sealed class Project
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public required string Source { get; set; }
    public required string Name { get; init; }
    public string? Output { get; set; }
    public string? MovingTo { get; set; }
    public string? Report { get; set; }
    public string? OutputParent { get; set; }
    public Settings? RunSettings { get; set; }
    public DateTimeOffset? Updated { get; set; }
    public DateTimeOffset? HiddenHistoryRevision { get; set; }
    public List<Job> Jobs { get; init; } = [];
}

public sealed class Job
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public required string Relative { get; init; }
    public long Bytes { get; init; }
    public DateTime SourceWriteTimeUtc { get; set; }
    public MediaInfo Media { get; init; } = new();
    public Role Role { get; init; }
    public string Reason { get; init; } = "";
    public bool Enabled { get; set; } = true;
    public JobState State { get; set; }
    public string? Result { get; set; }
    public string? Specification { get; set; }
    public Receipt? Receipt { get; set; }
    public bool OriginalDeleted { get; set; }
    [JsonIgnore] public bool CanRun => Enabled && State is JobState.Waiting or JobState.Failed;
    [JsonIgnore] public double Progress { get; set; }
}

public sealed record Receipt(string Relative, long Bytes, string Sha256, bool Compressed, bool Published = false);

public sealed record MediaInfo
{
    public string? VideoCodec { get; init; }
    public string? AudioCodec { get; init; }
    public int AudioTracks { get; init; }
    public int SubtitleTracks { get; init; }
    public int DataTracks { get; init; }
    public int Width { get; init; }
    public int Height { get; init; }
    public int SampleRate { get; init; }
    public int Channels { get; init; }
    public double Duration { get; init; }
    public double Fps { get; init; }
    public int BitDepth { get; init; }
    public string? PixelFormat { get; init; }
    public string? ColorRange { get; init; }
    public string? Primaries { get; init; }
    public string? Transfer { get; init; }
    public string? Matrix { get; init; }
    public string? Format { get; init; }
    public string? Brand { get; init; }
    public bool Interlaced { get; init; }
    public int Rotation { get; init; }
}

public static class Labels
{
    public static string For(Role role) => role switch
    {
        Role.Camera => "相機母檔／可能 Log", Role.Finished => "完成影片", Role.Video => "一般影片",
        Role.AudioMaster => "原始音訊母檔", Role.CompressedAudio => "已壓縮音訊",
        Role.Image => "圖片", Role.Sidecar => "相機側錄／LUT", _ => "專案附件"
    };

    public static string For(JobState state) => state switch
    {
        JobState.Waiting => "等待", JobState.Completed => "完成", JobState.Failed => "失敗",
        _ => "已取消"
    };
}
