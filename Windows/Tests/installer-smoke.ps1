[CmdletBinding()]
param([Parameter(Mandatory)][string]$Installer, [string]$ScreenshotDirectory)

$ErrorActionPreference = 'Stop'
$Installer = (Resolve-Path -LiteralPath $Installer).Path
$installDirectory = Join-Path $env:LOCALAPPDATA 'VideoArchiveCompressorApp'
$uninstallKeys = @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
)
$product = '媒體專案壓縮工具'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) "$product.lnk"

function Find-Installation {
    Get-ItemProperty -Path ($uninstallKeys | ForEach-Object { "$_\*" }) -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -eq $product -and $_.Publisher -eq 'VideoArchiveCompressor' -and $_.WindowsInstaller -eq 1 }
}

if ((Find-Installation) -or (Test-Path -LiteralPath $installDirectory) -or (Test-Path -LiteralPath $shortcut)) {
    throw 'The installer smoke test requires a user account with no existing MSI installation.'
}

$msi = New-Object -ComObject WindowsInstaller.Installer
$database = $msi.OpenDatabase($Installer, 0)
$view = $database.OpenView('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductCode''')
$view.Execute()
$record = $view.Fetch()
$productCode = if ($record) { $record.StringData(1) } else { '' }
$view.Close()
[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($database)
[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($msi)
if ($productCode -notmatch '^\{[a-fA-F0-9-]{36}\}$') { throw 'Invalid MSI product code.' }

function Find-TestRegistration {
    Find-Installation | Where-Object { $_.PSChildName -eq $productCode }
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('video-archive-msi-test-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
$marker = Join-Path $temp 'workspace-marker.txt'
[IO.File]::WriteAllText($marker, 'Test workspace data outside installer ownership')

function Invoke-Installer([string]$operation, [string]$target, [string]$log) {
    $run = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -Wait -PassThru -ArgumentList (
        "$operation `"$target`" /qn /norestart /l*v `"$log`""
    )
    if ($run.ExitCode -ne 0) {
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 35 | Write-Host }
        throw "Windows Installer $operation exited with $($run.ExitCode)."
    }
}

try {
    Invoke-Installer '/i' $Installer (Join-Path $temp 'install.log')
    $registration = @(Find-TestRegistration)
    $expectedVersion = (Get-Item -LiteralPath (Join-Path $installDirectory 'VideoArchiveCompressor.exe')).VersionInfo
    if ($registration.Count -ne 1 -or $registration[0].UninstallString -notmatch 'msiexec' -or
        $registration[0].DisplayVersion -ne ('{0}.{1}.{2}' -f $expectedVersion.FileMajorPart, $expectedVersion.FileMinorPart, $expectedVersion.FileBuildPart)) {
        throw 'The application was not registered correctly in Windows Installed apps.'
    }
    if (-not (Test-Path -LiteralPath $shortcut)) { throw 'The Start menu shortcut is missing.' }
    if (-not (Test-Path -LiteralPath (Join-Path $installDirectory 'archive_pairing.dll'))) {
        throw 'The installed remote pairing library is missing.'
    }
    $shell = New-Object -ComObject WScript.Shell
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class InstallerLongPath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint GetLongPathName(string shortPath, StringBuilder longPath, uint size);
}
'@
    function Expand-LongPath([string]$path) {
        $buffer = [Text.StringBuilder]::new(32768)
        if ([InstallerLongPath]::GetLongPathName($path, $buffer, 32768) -eq 0) { throw "Cannot resolve shortcut target: $path" }
        $buffer.ToString()
    }
    $link = $shell.CreateShortcut($shortcut)
    $actualTarget = $link.TargetPath
    $expectedTarget = Join-Path $installDirectory 'VideoArchiveCompressor.exe'
    Write-Output "Shortcut target: $actualTarget ; expected: $expectedTarget"
    if ($actualTarget -and (Expand-LongPath $actualTarget) -ne (Expand-LongPath $expectedTarget)) {
        throw "The Start menu shortcut points to a different executable: $actualTarget"
    }
    # Shell activation is authoritative even when WScript cannot expose an advertised link target.
    $previousWorkspace = [Environment]::GetEnvironmentVariable('VIDEO_ARCHIVE_DATA_DIR')
    $linkWorkspace = Join-Path $temp 'shortcut-workspace'
    [IO.Directory]::CreateDirectory($linkWorkspace) | Out-Null
    [IO.File]::WriteAllText((Join-Path $linkWorkspace 'updates.json'), '{"Automatic":false}')
    $launched = $null
    try {
        $env:VIDEO_ARCHIVE_DATA_DIR = $linkWorkspace
        Start-Process -FilePath $shortcut -WorkingDirectory $installDirectory
        $deadline = (Get-Date).AddSeconds(30)
        do {
            $launched = Get-Process -Name VideoArchiveCompressor -ErrorAction SilentlyContinue | Where-Object {
                try { (Expand-LongPath $_.MainModule.FileName) -eq (Expand-LongPath $expectedTarget) -and $_.MainWindowHandle -ne [IntPtr]::Zero } catch { $false }
            } | Select-Object -First 1
            if (-not $launched) { Start-Sleep -Milliseconds 250 }
        } while (-not $launched -and (Get-Date) -lt $deadline)
        if (-not $launched) { throw 'The Start menu shortcut did not launch the installed executable.' }
        Write-Output "PASS: Start menu shortcut launches $($launched.MainModule.FileName)"
    }
    finally {
        if ($launched -and -not $launched.HasExited) {
            [void]$launched.CloseMainWindow()
            if (-not $launched.WaitForExit(20000)) { $launched.Kill(); $launched.WaitForExit() }
        }
        [Environment]::SetEnvironmentVariable('VIDEO_ARCHIVE_DATA_DIR', $previousWorkspace)
    }
    Write-Output 'PASS: native MSI registration, installed executable and Start menu shortcut.'
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $fixture = Join-Path $PSScriptRoot 'bin\Release\net10.0\Tests.exe'
        if (-not (Test-Path -LiteralPath $fixture)) {
            $pairingLibrary = Join-Path $installDirectory 'archive_pairing.dll'
            & dotnet build (Join-Path $PSScriptRoot 'Tests.csproj') -c Release "-p:PairingLibrary=$pairingLibrary"
            if ($LASTEXITCODE -ne 0) { throw 'Could not build the loopback desktop test fixture.' }
        }
    }
    & (Join-Path $PSScriptRoot 'desktop-smoke.ps1') -AppDirectory $installDirectory -ScreenshotDirectory $ScreenshotDirectory
}
finally {
    if (Find-TestRegistration) {
        Invoke-Installer '/x' $productCode (Join-Path $temp 'uninstall.log')
    }
}
if ((Find-Installation) -or (Test-Path -LiteralPath $installDirectory) -or (Test-Path -LiteralPath $shortcut) -or
    [IO.File]::ReadAllText($marker) -ne 'Test workspace data outside installer ownership') {
    throw 'Native uninstall did not remove the application cleanly or touched data outside its installed files.'
}
Remove-Item -LiteralPath $temp -Recurse -Force
Write-Output 'PASS: native product-code uninstall removes the Installed apps entry, shortcut and installed files.'
