using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace VideoArchive;

public static class ArchiveFiles
{
    public static readonly StringComparison PathComparison =
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
    public static readonly StringComparer PathComparer =
        OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    public static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));

    public static bool Inside(string parent, string child)
    {
        parent = Normalize(parent);
        child = Normalize(child);
        return child.Equals(parent, PathComparison) ||
            child.StartsWith(Path.EndsInDirectorySeparator(parent) ? parent : parent + Path.DirectorySeparatorChar, PathComparison);
    }

    public static string Resolve(string root, string relative)
    {
        if (Path.IsPathRooted(relative))
            throw new IOException("檔案相對路徑無效");
        var path = Normalize(Path.Combine(root, relative));
        if (path.Equals(Normalize(root), PathComparison) || !Inside(root, path))
            throw new IOException("檔案位於專案資料夾之外");
        return path;
    }

    public static void RequireLocalTree(string path)
    {
        for (string? current = path; current is not null; current = Path.GetDirectoryName(current))
        {
            try
            {
                if (File.GetAttributes(current).HasFlag(FileAttributes.ReparsePoint))
                    throw new IOException($"路徑包含連結或接合點：{current}");
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
        }
    }

    public static IEnumerable<string> Enumerate(string root, CancellationToken token)
    {
        RequireLocalTree(root);
        var options = new EnumerationOptions
        {
            RecurseSubdirectories = true, IgnoreInaccessible = false,
            AttributesToSkip = FileAttributes.ReparsePoint
        };
        foreach (var path in Directory.EnumerateFiles(root, "*", options))
        {
            token.ThrowIfCancellationRequested();
            if (!Path.GetFileName(path).Equals(".DS_Store", StringComparison.OrdinalIgnoreCase))
                yield return path;
        }
    }

    public static bool IsNetwork(string path)
    {
        if (!OperatingSystem.IsWindows()) return false;
        var root = Path.GetPathRoot(path);
        return root is not null &&
            (root.StartsWith(@"\\", StringComparison.Ordinal) || new DriveInfo(root).DriveType == DriveType.Network);
    }

    public static void RequireFreeSpace(string directory, long bytes)
    {
        // GetDiskFreeSpaceEx accepts UNC shares and accounts for user quotas.
        if (OperatingSystem.IsWindows() && GetDiskFreeSpaceEx(directory, out var available, out _, out _) &&
            available < (ulong)Math.Max(bytes, 0))
            throw new IOException($"剩餘空間不足：{directory}");
    }

    [DllImport("kernel32.dll", EntryPoint = "GetDiskFreeSpaceExW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool GetDiskFreeSpaceEx(string directory, out ulong available, out ulong total, out ulong free);

    public static async Task<string> Hash(string path, CancellationToken token, RunControl? control = null)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        await using var file = File.OpenRead(path);
        var buffer = new byte[1024 * 1024];
        while (true)
        {
            if (control is not null) await control.Wait(token);
            var read = await file.ReadAsync(buffer, token);
            if (read == 0) return Convert.ToHexString(hash.GetHashAndReset());
            hash.AppendData(buffer, 0, read);
        }
    }
}

public sealed class ArchiveStore(string directory)
{
    public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        WriteIndented = true, Converters = { new JsonStringEnumConverter() },
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public string DirectoryPath { get; } = directory;
    private string StateFile => Path.Combine(DirectoryPath, "workspace.json");
    private readonly object gate = new();

    public Archive Load()
    {
        if (!File.Exists(StateFile)) return new();
        return JsonSerializer.Deserialize<Archive>(File.ReadAllText(StateFile), Json)
            ?? throw new IOException("工作階段檔案為空");
    }

    public void Save(Archive archive)
    {
        lock (gate)
        {
            Directory.CreateDirectory(DirectoryPath);
            WriteJson(StateFile, archive);
        }
    }

    public static void WriteJson<T>(string path, T value, bool overwrite = true)
    {
        var partial = Path.Combine(Path.GetDirectoryName(path)!, $".video-archive-{Guid.NewGuid():N}.json.tmp");
        try
        {
            using (var stream = new FileStream(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, value, Json);
                stream.Flush(flushToDisk: true);
            }
            File.Move(partial, path, overwrite);
        }
        finally { File.Delete(partial); }
    }
}
