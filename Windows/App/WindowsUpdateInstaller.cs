using System.Diagnostics;
using System.IO.Compression;
using System.Text;

namespace VideoArchive.Desktop;

internal static class WindowsUpdateInstaller
{
    private static string InstalledDirectory => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "VideoArchiveCompressorApp");
    internal static bool IsMsiInstall => Path.GetFullPath(AppContext.BaseDirectory).TrimEnd(Path.DirectorySeparatorChar)
        .Equals(InstalledDirectory, StringComparison.OrdinalIgnoreCase);
    internal static string Quote(string value) => "'" + value.Replace("'", "''") + "'";

    internal static string Prepare(string file, string work, string version, string? applicationDirectory = null, bool? msiInstall = null)
    {
        var useMsi = msiInstall ?? IsMsiInstall;
        var target = Path.GetFullPath(applicationDirectory ?? AppContext.BaseDirectory).TrimEnd(Path.DirectorySeparatorChar);
        var backup = target + ".backup-" + Guid.NewGuid().ToString("N");
        var candidate = Path.Combine(work, "unpacked", "VideoArchiveCompressor-Windows-x64");
        var staged = target + ".update-" + Guid.NewGuid().ToString("N");
        if (!useMsi)
        {
            using var zip = ZipFile.OpenRead(file);
            if (zip.Entries.Count > 50_000 || zip.Entries.Sum(x => x.Length) > 4L * 1024 * 1024 * 1024)
                throw new InvalidDataException("安裝檔內容超出大小限制。");
            foreach (var entry in zip.Entries)
            {
                var name = entry.FullName.Replace('\\', '/');
                if (!name.StartsWith("VideoArchiveCompressor-Windows-x64/", StringComparison.Ordinal) ||
                    name.Split('/').Contains("..") || name.Contains(':') || ((entry.ExternalAttributes >> 16) & 0xF000) == 0xA000)
                    throw new InvalidDataException("安裝壓縮檔包含無效路徑。");
            }
            ZipFile.ExtractToDirectory(file, Path.Combine(work, "unpacked"));
            var exe = Path.Combine(candidate, "VideoArchiveCompressor.exe");
            var info = FileVersionInfo.GetVersionInfo(exe);
            if ($"{info.FileMajorPart}.{info.FileMinorPart}.{info.FileBuildPart}" != version || info.ProductName != "智慧影音封存壓縮器")
                throw new InvalidDataException("安裝檔的應用程式識別或版本不符。");
            // Stage on the destination volume so replacement is an atomic directory rename.
            File.WriteAllText(Path.Combine(work, "staged-path.txt"), staged);
            foreach (var source in Directory.EnumerateFiles(candidate, "*", SearchOption.AllDirectories))
            {
                var destination = Path.Combine(staged, Path.GetRelativePath(candidate, source));
                Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                File.Copy(source, destination);
            }
        }
        // The helper runs outside the application tree, waits for our process, then installs/reopens.
        // Windows Installer supplies rollback for MSI; portable updates retain the previous folder.
        var install = useMsi ? $$"""
            $installer = New-Object -ComObject WindowsInstaller.Installer
            $database = $installer.OpenDatabase({{Quote(file)}}, 0)
            $view = $database.OpenView('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductVersion''')
            $view.Execute()
            $record = $view.Fetch()
            if ($record.StringData(1) -ne {{Quote(version)}}) { throw 'MSI version mismatch' }
            $view = $database.OpenView('SELECT `Value` FROM `Property` WHERE `Property` = ''UpgradeCode''')
            $view.Execute()
            $record = $view.Fetch()
            if ($record.StringData(1) -ne '{A49C924D-50E5-4157-8E97-F337FEE7825A}') { throw 'MSI product mismatch' }
            [Runtime.InteropServices.Marshal]::FinalReleaseComObject($record) | Out-Null
            [Runtime.InteropServices.Marshal]::FinalReleaseComObject($view) | Out-Null
            [Runtime.InteropServices.Marshal]::FinalReleaseComObject($database) | Out-Null
            [Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer) | Out-Null
            if (-not $ValidateOnly) {
                $result = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList @('/i', ('"' + {{Quote(file)}} + '"'), '/passive', '/norestart', '/L*v', ('"' + {{Quote(Path.Combine(work, "msi.log"))}} + '"')) -Wait -PassThru
                if ($result.ExitCode -notin @(0, 3010)) { throw "MSI failed: $($result.ExitCode)" }
            }
            """ : $$"""
            if (-not $ValidateOnly) {
                Move-Item -LiteralPath $target -Destination $backup
                try { Move-Item -LiteralPath {{Quote(staged)}} -Destination $target }
                catch { Move-Item -LiteralPath $backup -Destination $target; throw }
            }
            """;
        var script = Path.Combine(work, "install.ps1");
        var content = $$"""
            param([switch]$ValidateOnly)
            $ErrorActionPreference = 'Stop'
            $target = {{Quote(target)}}
            $backup = {{Quote(backup)}}
            $exe = Join-Path $target 'VideoArchiveCompressor.exe'
            try {
                if (-not $ValidateOnly) {
                    $old = Get-Process -Id {{Environment.ProcessId}} -ErrorAction SilentlyContinue
                    if ($old -and -not $old.WaitForExit(120000)) { throw 'Application did not exit' }
                }
                {{install}}
                if (-not $ValidateOnly) {
                    Start-Process -FilePath $exe -WorkingDirectory $target
                    'SUCCESS: update installed' | Set-Content -LiteralPath {{Quote(Path.Combine(work, "result.txt"))}}
                }
                exit 0
            }
            catch {
                $failure = $_.Exception.Message
                if (-not $ValidateOnly) {
                    if (Test-Path -LiteralPath $backup) {
                        if (Test-Path -LiteralPath $target) { Move-Item -LiteralPath $target -Destination ($target + '.failed-' + [Guid]::NewGuid().ToString('N')) }
                        Move-Item -LiteralPath $backup -Destination $target
                    }
                    Start-Process -FilePath $exe -WorkingDirectory $target -ErrorAction SilentlyContinue
                }
                $failure | Set-Content -LiteralPath {{Quote(Path.Combine(work, "result.txt"))}}
                if (-not $ValidateOnly) {
                Add-Type -AssemblyName PresentationFramework
                [System.Windows.MessageBox]::Show('更新未完成，請查看記錄：' + {{Quote(work)}} + "`n" + $failure, '影片歸檔壓縮器更新') | Out-Null
                }
                exit 1
            }
            """;
        File.WriteAllText(script, content, new UTF8Encoding(true));
        // Verify the MSI identity before the running application is closed.
        if (useMsi)
        {
            using var validation = Process.Start(StartInfo(script, validateOnly: true)) ?? throw new IOException("無法驗證安裝檔。");
            if (!validation.WaitForExit(60_000)) { validation.Kill(); throw new IOException("安裝檔驗證逾時。"); }
            if (validation.ExitCode != 0) throw new InvalidDataException("MSI 身分或版本驗證失敗。");
        }
        return script;
    }
    private static ProcessStartInfo StartInfo(string script, bool validateOnly = false)
    {
        var info = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell", "v1.0", "powershell.exe"))
        { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(script)! };
        foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script }) info.ArgumentList.Add(arg);
        if (validateOnly) info.ArgumentList.Add("-ValidateOnly");
        return info;
    }
    internal static void Launch(string script)
    {
        using var process = Process.Start(StartInfo(script)) ?? throw new IOException("無法啟動更新安裝程序。");
    }
}
