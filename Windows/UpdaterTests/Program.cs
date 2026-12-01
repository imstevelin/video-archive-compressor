using System.Diagnostics;
using System.Text;
using VideoArchive.Desktop;

if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
var zip = Path.GetFullPath(args[0]);
var msi = Path.GetFullPath(args[1]);
var version = args[2];
var root = Path.Combine(Path.GetTempPath(), "Update ' 中文 " + Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(root);
var previousData = Environment.GetEnvironmentVariable("VIDEO_ARCHIVE_DATA_DIR");
var state = Path.Combine(root, "user-data");
Directory.CreateDirectory(state);
File.WriteAllText(Path.Combine(state, "updates.json"), "{\"Automatic\":false}");
File.WriteAllText(Path.Combine(state, "sentinel.txt"), "untouched");
Environment.SetEnvironmentVariable("VIDEO_ARCHIVE_DATA_DIR", state);
try
{
    foreach (var fail in new[] { false, true })
    {
        var work = Path.Combine(root, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(work);
        var target = Path.Combine(root, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(target);
        File.WriteAllText(Path.Combine(target, "old-marker.txt"), "old app");
        var script = WindowsUpdateInstaller.Prepare(zip, work, version, target, msiInstall: false);
        var text = File.ReadAllText(script).Replace("Get-Process -Id " + Environment.ProcessId, "Get-Process -Id 2147483647");
        // The fixture proves file replacement/rollback without launching an extra desktop process or modal error.
        text = string.Join(Environment.NewLine, text.Split('\n').Where(line =>
            !line.Contains("Start-Process -FilePath $exe") && !line.Contains("Add-Type -AssemblyName PresentationFramework") &&
            !line.Contains("[System.Windows.MessageBox]::Show")));
        File.WriteAllText(script, text, new UTF8Encoding(true));
        if (fail) Directory.Delete(File.ReadAllText(Path.Combine(work, "staged-path.txt")), true);
        WindowsUpdateInstaller.Launch(script);
        var result = Path.Combine(work, "result.txt");
        var deadline = DateTime.UtcNow.AddSeconds(90);
        while (!File.Exists(result) && DateTime.UtcNow < deadline) await Task.Delay(200);
        if (!File.Exists(result)) throw new Exception("Update helper did not finish");
        var success = File.ReadAllText(result).StartsWith("SUCCESS", StringComparison.Ordinal);
        if (success == fail) throw new Exception("Unexpected helper result: " + File.ReadAllText(result));
        if (fail && !File.Exists(Path.Combine(target, "old-marker.txt"))) throw new Exception("Rollback did not restore original app");
        if (!fail && (!File.Exists(Path.Combine(target, "VideoArchiveCompressor.exe")) || File.Exists(Path.Combine(target, "old-marker.txt"))))
            throw new Exception("Portable app was not replaced");
        if (File.ReadAllText(Path.Combine(state, "sentinel.txt")) != "untouched") throw new Exception("User data changed");
    }
    // The real Windows Installer COM API validates product/upgrade identity and version before app exit.
    var msiWork = Path.Combine(root, "msi-validation"); Directory.CreateDirectory(msiWork);
    _ = WindowsUpdateInstaller.Prepare(msi, msiWork, version, root, msiInstall: true);
    Console.WriteLine("PASS updates: native PowerShell portable replacement, rollback, Chinese/quote paths, user-data preservation and MSI identity/version preflight");
}
finally
{
    Environment.SetEnvironmentVariable("VIDEO_ARCHIVE_DATA_DIR", previousData);
    Directory.Delete(root, true);
}
