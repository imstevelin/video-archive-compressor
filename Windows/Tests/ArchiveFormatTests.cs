using System.Text.Json;
using VideoArchive;

internal static class ArchiveFormatTests
{
    public static void Run()
    {
        static Job File(string path, Role role) => new() { Relative = path, Role = role, Bytes = 10_000_000 };
        static void Check(bool success, string message) { if (!success) throw new Exception(message); }

        var settings = new Settings
        {
            Recipe = Recipe.Custom,
            FormatProfiles = new()
            {
                [Recipe.Custom] = new()
                {
                    ["mov"] = new() { Video = new() { Encoder = Encoder.X264, Container = "mkv", Crf = 19 } },
                    ["mp4"] = new() { Action = FormatAction.Copy },
                    ["wav"] = new() { Audio = StandaloneCodec.Opus, OpusBitrate = 128 },
                    ["flac"] = new() { Action = FormatAction.Encode, Audio = StandaloneCodec.WavPack },
                    ["png"] = new() { ImageEffort = 3 },
                    ["dng"] = new() { RawDistance = 0.8, RawEffort = 6 }
                },
                [Recipe.Quality] = new() { ["mov"] = new() { Video = new() { Crf = 15 } } }
            }
        };
        settings = JsonSerializer.Deserialize<Settings>(JsonSerializer.Serialize(settings, ArchiveStore.Json), ArchiveStore.Json)!;
        EncodingPlan Plan(string path, Role role) => EncodingPlan.For(File(path, role), settings);
        var mov = Plan("test.MOV", Role.Video);
        Check(mov.Extension == "mkv" && mov.Codec == "h264" && mov.Options.Contains("19"), "MOV profile round trip");
        Check(!Plan("test.mp4", Role.Video).Transcodes && Plan("test.mkv", Role.Video).Extension == "mp4", "Independent video format rules");
        Check(Plan("test.wav", Role.AudioMaster).Options.Contains("128k"), "Custom Opus bitrate");
        Check(Plan("test.flac", Role.CompressedAudio).Lossless && !Plan("test.mp3", Role.CompressedAudio).Transcodes, "Opt-in audio recoding");
        Check(Plan("test.png", Role.Image).Options.Contains("3"), "Custom PNG compression");
        var raw = Plan("test.dng", Role.Image);
        Check(raw.Codec == "raw-dng-d0.8" && raw.RawEffort == 6, "Custom RAW distance and effort");
        Check(!Plan("test.xmp", Role.Sidecar).Transcodes, "Preserve sidecars");

        settings = settings with { Recipe = Recipe.Quality };
        Check(Plan("test.mov", Role.Video).Options.Contains("15") && Plan("test.mp4", Role.Video).Transcodes, "Independent recipe");
        settings = settings with { Recipe = Recipe.Custom };
        settings.FormatProfiles![Recipe.Custom].Remove("mov");
        Check(Plan("test.mov", Role.Video).Options.Contains("22") && !Plan("test.mp4", Role.Video).Transcodes, "Reset an individual format");
        settings.FormatProfiles.Remove(Recipe.Custom);
        Check(Plan("test.mp4", Role.Video).Transcodes && Plan("test.wav", Role.AudioMaster).Options.Contains("96k"), "Reset custom to balanced");
        Console.WriteLine("PASS independent format profiles, persisted settings and factory defaults");
    }
}
