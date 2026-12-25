namespace VideoArchive;

public sealed class RemoteShares
{
    public Guid Session { get; } = Guid.NewGuid();
    private readonly string[] roots;
    public IReadOnlyList<string> Folders => roots;

    public RemoteShares(IEnumerable<string> paths)
    {
        roots = paths.Select(ArchiveFiles.Normalize).Distinct(ArchiveFiles.PathComparer).ToArray();
        if (roots.Length == 0 || roots.Any(path => !Directory.Exists(path)))
            throw new IOException("請選擇可讀取的共享資料夾或磁碟。");
        foreach (var path in roots) ArchiveFiles.RequireLocalTree(path);
    }

    public static string DisplayName(string path)
    {
        var folder = new DirectoryInfo(path);
        if (folder.Parent is not null || !OperatingSystem.IsWindows()) return folder.Name;
        var drive = folder.FullName.TrimEnd('\\');
        if (drive.Length != 2 || drive[1] != ':') return folder.Name;
        try
        {
            var label = new DriveInfo(folder.FullName).VolumeLabel.Trim();
            if (label.Length > 0) return $"{label} ({drive})";
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException) { }
        return folder.Name;
    }

    public string? RootFor(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path)) return null;
        var full = ArchiveFiles.Normalize(path);
        var root = roots.FirstOrDefault(candidate => ArchiveFiles.Inside(candidate, full));
        if (root is null || !Directory.Exists(full)) return null;
        try { ArchiveFiles.RequireLocalTree(full); }
        catch (IOException) { return null; }
        return root;
    }

    public RemoteDirectory Browse(string? path, int page)
    {
        if (path is null)
        {
            var folders = roots.Where(root => RootFor(root) != null).Select(root => new DirectoryInfo(root)).ToArray();
            return new(null, null, folders.Skip(page * 100).Take(100)
                .Select(entry => new RemoteFile(entry.FullName, DisplayName(entry.FullName), true, Volume: entry.Parent is null)).ToArray(),
                folders.Length > (page + 1) * 100);
        }
        var rootPath = RootFor(path) ?? throw new IOException("此資料夾不在共享範圍內。");
        var folder = new DirectoryInfo(path);
        var entries = folder.EnumerateFileSystemInfos()
            .Where(file => (file.Attributes & (FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint)) == 0)
            .OrderBy(file => file.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
        return new(folder.FullName, ArchiveFiles.PathComparer.Equals(ArchiveFiles.Normalize(path), rootPath) ? null : folder.Parent?.FullName, entries.Skip(page * 100).Take(100)
            .Select(file => new RemoteFile(file.FullName, file.Name, file is DirectoryInfo,
                file is FileInfo item ? item.Length : null, new DateTimeOffset(file.LastWriteTimeUtc).ToUnixTimeSeconds())).ToArray(),
            entries.Length > (page + 1) * 100, rootPath, DisplayName(rootPath));
    }

}
