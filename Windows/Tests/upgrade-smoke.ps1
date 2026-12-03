[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PreviousInstaller,
    [Parameter(Mandatory)][string]$Installer,
    [Parameter(Mandatory)][string]$EvidenceDirectory
)
$ErrorActionPreference = 'Stop'
# This test owns the whole disposable runner account, never a daily installation.
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Run upgrade smoke only in a disposable GitHub Actions account.' }
$installRoot = Join-Path $env:LOCALAPPDATA 'VideoArchiveCompressorApp'
$dataRoot = Join-Path $env:LOCALAPPDATA 'VideoArchiveCompressor'
$programs = [Environment]::GetFolderPath('Programs')
$oldName = '智慧影音封存壓縮器'
$newName = '媒體專案壓縮工具'
$oldLink = Join-Path $programs "$oldName.lnk"
$newLink = Join-Path $programs "$newName.lnk"
$keys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall')
function Registrations {
    Get-ItemProperty -Path ($keys | ForEach-Object { "$_\*" }) -ErrorAction SilentlyContinue |
        Where-Object { $_.Publisher -eq 'VideoArchiveCompressor' -and $_.WindowsInstaller -eq 1 }
}
if ((Registrations) -or (Test-Path $installRoot) -or (Test-Path $dataRoot) -or (Test-Path $oldLink) -or (Test-Path $newLink)) {
    throw 'Upgrade test requires a clean account with no existing application or data.'
}
$PreviousInstaller = (Resolve-Path -LiteralPath $PreviousInstaller).Path
$Installer = (Resolve-Path -LiteralPath $Installer).Path
[IO.Directory]::CreateDirectory($EvidenceDirectory) | Out-Null
function Install([string]$package, [string]$operation, [string]$log) {
    $p = Start-Process "$env:SystemRoot\System32\msiexec.exe" -Wait -PassThru -ArgumentList "$operation `"$package`" /qn /norestart /l*v `"$log`""
    if ($p.ExitCode -ne 0) { throw "Installer $operation failed: $($p.ExitCode); see $log" }
}
try {
    Install $PreviousInstaller '/i' (Join-Path $EvidenceDirectory 'old-install.log')
    $old = @(Registrations)
    if ($old.Count -ne 1 -or $old[0].DisplayName -ne $oldName -or -not (Test-Path $oldLink)) { throw 'Old release installation or shortcut missing.' }
    [IO.Directory]::CreateDirectory($dataRoot) | Out-Null
    # Valid persisted settings and workspace, plus a history sentinel outside MSI ownership.
    $files = @{
        'workspace.json' = '{"settings":{"recipe":"Quality"},"draftSources":[],"projects":[],"history":[]}'
        'updates.json' = '{"Automatic":false}'
        '歷史紀錄 保留.txt' = 'Synthetic upgrade data, owned by this test'
    }
    foreach ($name in $files.Keys) { [IO.File]::WriteAllText((Join-Path $dataRoot $name), $files[$name]) }
    Install $Installer '/i' (Join-Path $EvidenceDirectory 'upgrade.log')
    $current = @(Registrations)
    $version = (Get-Item (Join-Path $installRoot 'VideoArchiveCompressor.exe')).VersionInfo
    if ($current.Count -ne 1 -or $current[0].DisplayName -ne $newName -or $current[0].PSChildName -eq $old[0].PSChildName -or
        $version.ProductName -ne $newName -or $current[0].DisplayVersion -ne (Get-Content (Join-Path $PSScriptRoot '../../VERSION') -Raw).Trim()) {
        throw 'Upgrade did not replace the old registration and executable.'
    }
    if ((Test-Path $oldLink) -or -not (Test-Path $newLink)) { throw 'Upgrade did not replace the old Start menu shortcut.' }
    foreach ($name in $files.Keys) {
        if ([IO.File]::ReadAllText((Join-Path $dataRoot $name)) -cne $files[$name]) { throw "Upgrade modified persisted data: $name" }
    }
    & (Join-Path $PSScriptRoot 'desktop-smoke.ps1') -AppDirectory $installRoot -ScreenshotDirectory (Join-Path $EvidenceDirectory 'desktop')
    Write-Output 'PASS: old release MSI upgrade, product name/version, registration replacement, old/new shortcuts, persisted data and upgraded desktop.'
}
finally {
    foreach ($registration in @(Registrations)) {
        Install $registration.PSChildName '/x' (Join-Path $EvidenceDirectory 'uninstall.log')
    }
}
foreach ($name in $files.Keys) {
    if ([IO.File]::ReadAllText((Join-Path $dataRoot $name)) -cne $files[$name]) { throw "Uninstall modified persisted data: $name" }
}
Write-Output 'PASS: upgraded uninstall preserves synthetic user data.'
