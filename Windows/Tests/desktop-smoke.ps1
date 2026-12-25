[CmdletBinding()]
param([Parameter(Mandatory)][string]$AppDirectory, [string]$ScreenshotDirectory)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$AppDirectory = [IO.Path]::GetFullPath($AppDirectory)
$temp = Join-Path ([IO.Path]::GetTempPath()) ('video-archive-desktop-test-' + [Guid]::NewGuid().ToString('N'))
$workspace = Join-Path $temp 'state'
$first = Join-Path $temp 'Smoke source A'
$second = Join-Path $temp 'Smoke source B'
$output = Join-Path $temp 'output'
foreach ($directory in @($workspace, $first, $second, $output)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
$previous = [Environment]::GetEnvironmentVariable('VIDEO_ARCHIVE_DATA_DIR')
$process = $null
$stateFile = Join-Path $workspace 'workspace.json'

function Fail([string]$message) {
    $log = Join-Path $workspace 'startup-error.txt'
    if (Test-Path -LiteralPath $log) { $message += "`n" + [IO.File]::ReadAllText($log) }
    throw $message
}
function Find-Element([string]$value, [switch]$Id) {
    $key = if ($Id) { [System.Windows.Automation.AutomationElement]::AutomationIdProperty }
           else { [System.Windows.Automation.AutomationElement]::NameProperty }
    $condition = [System.Windows.Automation.PropertyCondition]::new($key, $value)
    $elements = $script:rootElement.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
    foreach ($element in $elements) {
        if (-not $element.Current.IsOffscreen) { return $element }
    }
}
function Wait-For([string]$label, [scriptblock]$test) {
    $deadline = (Get-Date).AddSeconds(25)
    do {
        if ($script:process.HasExited) { Fail "WinUI process exited ($($script:process.ExitCode)) while waiting for $label." }
        try {
            $result = & $test
            if ($result) { return $result }
        }
        catch [System.Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 220
    } while ((Get-Date) -lt $deadline)
    Fail "Timed out waiting for $label."
}
function Start-App {
    $script:process = Start-Process -FilePath (Join-Path $AppDirectory 'VideoArchiveCompressor.exe') -WorkingDirectory $AppDirectory -PassThru
    $script:rootElement = Wait-For 'WinUI main window' {
        $script:process.Refresh()
        if ($script:process.MainWindowHandle -ne [IntPtr]::Zero -and
            $script:process.MainWindowTitle -eq '媒體專案壓縮工具') {
            [System.Windows.Automation.AutomationElement]::FromHandle($script:process.MainWindowHandle)
        }
    }
}
function Close-App {
    if ($script:process -and -not $script:process.HasExited) {
        $script:process.CloseMainWindow() | Out-Null
        if (-not $script:process.WaitForExit(5000)) { $script:process.Kill(); $script:process.WaitForExit() }
    }
}
function Click-Button([string]$label) {
    $button = Wait-For $label {
        $element = Find-Element $label
        if ($element -and $element.Current.IsEnabled) { $element }
    }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Go-Page([string]$id, [string]$title) {
    $item = Wait-For $id { Find-Element $id -Id }
    $pattern = $null
    if ($item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
        $pattern.Select()
    }
    else {
        $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    Assert-Heading $title
}
function Assert-Heading([string]$title) {
    $null = Wait-For $title {
        $heading = Find-Element 'PageTitle' -Id
        $heading -and $heading.Current.Name -eq $title
    }
}
function Read-State {
    $stream = [IO.FileStream]::new($stateFile, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        try { $reader.ReadToEnd() | ConvertFrom-Json }
        finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
}
if ($ScreenshotDirectory) {
    Add-Type -AssemblyName System.Drawing
    if (-not ('ArchiveDesktopCapture' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ArchiveDesktopCapture
{
    [DllImport("user32.dll")]
    public static extern bool PrintWindow(IntPtr window, IntPtr device, uint flags);
}
'@
    }
    [IO.Directory]::CreateDirectory($ScreenshotDirectory) | Out-Null
}
function Save-View([string]$name) {
    if (-not $ScreenshotDirectory) { return }
    Start-Sleep -Milliseconds 350
    $script:process.Refresh()
    $rect = $script:rootElement.Current.BoundingRectangle
    $bitmap = [Drawing.Bitmap]::new([int]$rect.Width, [int]$rect.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $device = $graphics.GetHdc()
        try { $captured = [ArchiveDesktopCapture]::PrintWindow($script:process.MainWindowHandle, $device, 2) }
        finally { $graphics.ReleaseHdc($device) }
        if ($captured) {
            $bitmap.Save((Join-Path $ScreenshotDirectory "$name.png"), [Drawing.Imaging.ImageFormat]::Png)
        }
        else { Write-Warning "The test window could not be captured for $name." }
    }
    finally { $graphics.Dispose(); $bitmap.Dispose() }
}

try {
    [IO.File]::WriteAllText((Join-Path $first 'Attachment A.txt'), 'Desktop smoke test A')
    [IO.File]::WriteAllText((Join-Path $second 'Attachment B.txt'), 'Desktop smoke test B')
    $save = @{ settings = @{ destination = $output }; draftSources = @() }
    [IO.File]::WriteAllText($stateFile, ($save | ConvertTo-Json -Depth 10))
    [IO.File]::WriteAllText((Join-Path $workspace 'updates.json'), '{"Automatic":false}')
    $env:VIDEO_ARCHIVE_DATA_DIR = $workspace
    Start-App
    Assert-Heading '準備封存'
    $null = Wait-For 'empty source panel' { Find-Element '尚未選擇來源資料夾' }
    $null = Wait-For 'unclipped setup action' {
        $action = Find-Element '檢查設定'
        $add = Find-Element '加入資料夾'
        $bounds = $script:rootElement.Current.BoundingRectangle
        $action -and $add -and $action.Current.BoundingRectangle.Right -le $bounds.Right -and
            $add.Current.BoundingRectangle.Left -ge $bounds.Left
    }
    Save-View '00-home'
    Go-Page 'RemoteNav' '遠端操控'
    Click-Button '配對裝置'
    $null = Wait-For 'PIN form' {
        (Find-Element 'RemotePairAddress' -Id) -and (Find-Element 'RemotePairPin' -Id)
    }
    if (Find-Element '主機指紋') { Fail 'The pairing form still asks for a fingerprint.' }
    Save-View '00-remote-pairing'
    Click-Button '取消'
    Close-App
    $pairedFile = Join-Path $workspace 'remote-devices.json'
    $fixtureExe = Join-Path $PSScriptRoot 'bin\Release\net10.0\Tests.exe'
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $fixture = Start-Process -FilePath $fixtureExe -ArgumentList @('--remote-desktop', ('"' + $workspace + '"')) -PassThru
        try {
            $deadline = (Get-Date).AddSeconds(15)
            while (-not (Test-Path -LiteralPath $pairedFile)) {
                if ($fixture.HasExited -or (Get-Date) -gt $deadline) { Fail 'Loopback host did not start.' }
                Start-Sleep -Milliseconds 150
            }
            Start-App
            Go-Page 'RemoteNav' '遠端操控'
            $share = Wait-For 'shared folder' { Find-Element '共享測試專案' }
            $share.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Save-View '00-remote-shares'
            Click-Button '掃描資料夾'
            $null = Wait-For 'remote estimate' {
                $estimate = Find-Element 'RemoteEstimate' -Id
                $estimate -and $estimate.Current.Name -match '101.*10.*MB.*→.*5.*MB'
            }
            if ((Find-Element '上一頁') -or (Find-Element '下一頁')) { Fail 'Remote queue still shows pagination.' }
            Save-View '00-remote-queue'
            Click-Button '開始封存'
            Click-Button '確認開始'
            $null = Wait-For 'remote total progress' { (Find-Element 'RemoteTotalProgress' -Id) -and (Find-Element '42%') -and (Find-Element '預估剩餘 3 分鐘') }
            Save-View '00-remote-progress'
            Click-Button '暫停'
            Click-Button '繼續'
            Click-Button '取消批次'
            Click-Button '保留已完成輸出'
            Click-Button '清空佇列'
            Click-Button '確認清空'
            $null = Wait-For 'automatic return to browser' { Find-Element '掃描資料夾' }
            Write-Host 'PASS: remote shares, queue estimate, start, pause, resume, cancel and clear.'
        }
        finally {
            Close-App
            if (Test-Path -LiteralPath $pairedFile) { Remove-Item -LiteralPath $pairedFile }
            if (-not $fixture.WaitForExit(3000)) { $fixture.Kill(); $fixture.WaitForExit() }
        }
    }
    $pairing = @{ Identity = $null; Peers = @(@{
        Id = [Guid]::NewGuid(); Ip = '127.0.0.2'; Name = '合成主機'
        Fingerprint = ('a' * 64); Credential = ('b' * 64)
    }); Clients = @() }
    [IO.File]::WriteAllText($pairedFile, ($pairing | ConvertTo-Json -Depth 5))
    $save.draftSources = @($first, $second)
    [IO.File]::WriteAllText($stateFile, ($save | ConvertTo-Json -Depth 10))
    Start-App
    Assert-Heading '準備封存'
    if ((Find-Element '開始封存') -or @( (Read-State).projects | Where-Object { $_ } ).Count) {
        Fail 'Drafts were scanned or queued before manual confirmation.'
    }
    Save-View '01-source-setup'
    Go-Page 'RemoteNav' '遠端操控'
    $null = Wait-For 'offline paired device' { Find-Element '離線' }
    Click-Button '裝置選項'
    Click-Button '忘記此裝置…'
    Click-Button '返回'
    Click-Button '接收連線'
    $hostName = Wait-For 'host display name' { Find-Element 'RemoteHostName' -Id }
    $hostName.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('合成工作站')
    Click-Button '儲存名稱'
    $null = Wait-For 'persisted host name' {
        (Get-Content -LiteralPath $pairedFile -Raw | ConvertFrom-Json).HostName -eq '合成工作站'
    }
    Click-Button '完成'
    Save-View '01-remote-device'
    Write-Host 'PASS: remote PIN form, offline device indication and persisted host name.'
    Go-Page 'HistoryNav' '轉碼紀錄'
    Go-Page 'SettingsNav' '封存設定'
    $null = Wait-For 'settings save button' { Find-Element '儲存設定' }
    Save-View '02-settings'
    Click-Button '編輯自訂的格式規則'
    $search = Wait-For 'format search' { Find-Element '搜尋來源副檔名' }
    $search.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('.mov')
    Click-Button '.MOV，封存結果：MP4 · HEVC · 最高 1920 × 1080'
    $null = Wait-For 'output preview' { Find-Element 'MP4 · HEVC · 最高 1920 × 1080' }
    if (Find-Element '目標畫質（CRF／硬體品質）') {
        Fail 'Advanced quality settings were visible before disclosure.'
    }
    Save-View '02-format-rule'
    Click-Button '返回自訂的格式規則'
    $null = Wait-For 'source format filter retained on return' {
        $field = Find-Element '搜尋來源副檔名'
        $field -and $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '.mov'
    }
    Click-Button '返回封存設定'
    Click-Button '選用自訂'
    if ((Read-State).settings.recipe -eq 'Custom') { Fail 'Draft recipe took effect before Save.' }
    Click-Button '儲存設定'
    $null = Wait-For 'custom recipe saved' { (Read-State).settings.recipe -eq 'Custom' }
    Click-Button '選用平衡（建議）'
    Click-Button '儲存設定'
    $null = Wait-For 'balanced recipe restored' { (Read-State).settings.recipe -eq 'Balanced' }
    Write-Host 'PASS: archive recipe selection, format search, output preview, advanced disclosure and explicit save.'
    Go-Page 'WorkspaceNav' '準備封存'
    Click-Button '開始掃描'
    Assert-Heading '工作區'
    $scanned = Read-State
    if ($scanned.projects.Count -ne 2 -or $scanned.draftSources.Count -ne 0) {
        Fail 'Scan did not commit both sources as one reviewed workspace.'
    }
    $null = Wait-For 'both projects in the same file list' {
        (Find-Element 'Attachment A.txt') -and (Find-Element 'Attachment B.txt')
    }
    Go-Page 'HistoryNav' '轉碼紀錄'
    if ((Find-Element '開始封存') -or (Find-Element '開始掃描') -or (Find-Element '管理來源')) {
        Fail 'History exposed workspace commands with a pending queue.'
    }
    Go-Page 'WorkspaceNav' '工作區'
    $null = Wait-For 'pending queue restored' { Find-Element '開始封存' }
    if ((Find-Element '管理來源') -or (Find-Element '返回檔案清單')) {
        Fail 'The queue duplicated sidebar source management.'
    }
    $null = Wait-For 'both scanned sources in the workspace sidebar' {
        (Find-Element 'Smoke source A') -and (Find-Element 'Smoke source B') -and
            (Find-Element '已掃描 · 1 個檔案') -and (Find-Element '加入資料夾')
    }
    $field = Wait-For 'workspace search' { Find-Element 'FileSearch' -Id }
    $start = Find-Element '開始封存'
    if ($field.Current.BoundingRectangle.Height -gt ($start.Current.BoundingRectangle.Height * 1.15)) {
        Fail 'Search stretched beyond the standard command height.'
    }
    Save-View '03-review'
    Click-Button '收合 Smoke source A'
    $null = Wait-For 'only the folded project hides its files' {
        -not (Find-Element 'Attachment A.txt') -and (Find-Element 'Attachment B.txt')
    }
    Click-Button '展開 Smoke source A'
    $null = Wait-For 'expanded project shows files again' { Find-Element 'Attachment A.txt' }
    Click-Button '開始封存'
    Assert-Heading '工作結果'
    $null = Wait-For 'completion summary' {
        $resultHeading = Find-Element 'CompletionTitle' -Id
        $resultHeading -and $resultHeading.Current.Name -eq '封存完成'
    }
    $finished = Read-State
    if ($finished.result -ne 'Finished') { Fail 'The completed state was not persisted.' }
    foreach ($project in $finished.projects) {
        $job = $project.jobs[0]
        if ($job.state -ne 'Completed' -or -not $project.report -or
            -not (Test-Path -LiteralPath (Join-Path $project.output $project.report))) {
            Fail 'The UI-triggered batch did not finish and write its project report.'
        }
        if ((Get-FileHash -LiteralPath (Join-Path $project.output $job.relative)).Hash -ne
            (Get-FileHash -LiteralPath (Join-Path $project.source $job.relative)).Hash) {
            Fail 'An archived attachment differs from its source.'
        }
    }
    Save-View '04-completed'
    Close-App
    Start-App
    Assert-Heading '工作結果'
    Click-Button '新工作'
    Assert-Heading '準備封存'
    $clean = Read-State
    if ($clean.projects.Count -ne 0 -or $clean.draftSources.Count -ne 0 -or
        $clean.result -or $clean.history.Count -ne 2) {
        Fail 'New work did not clear the workspace and preserve the history.'
    }
    foreach ($project in $clean.history) {
        if (-not (Test-Path -LiteralPath $project.output)) { Fail 'New work removed a prior output.' }
    }
    Go-Page 'HistoryNav' '轉碼紀錄'
    foreach ($letter in 'A', 'B') {
        $group = Wait-For "history project $letter" { Find-Element "歷史專案 Smoke source $letter" }
        $group.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        $null = Wait-For "files for project $letter" { Find-Element "Attachment $letter.txt" }
    }
    Save-View '05-history'
    Go-Page 'AboutNav' '關於'
    $null = Wait-For 'current product name' { Find-Element '媒體專案壓縮工具' }
    if (Find-Element '專案與 Release 皆公開，檢查及下載更新不需要登入或權杖。') { Fail 'Developer authentication text should not appear in About.' }
    $null = Wait-For 'author and contact' { (Find-Element '作者：林久翔') -and (Find-Element 'imstevelin@gmail.com') }
    $null = Wait-For 'project link' { Find-Element 'GitHub 專案' }
    $null = Wait-For 'manual update control' { Find-Element 'CheckUpdates' -Id }
    $automatic = Find-Element 'AutoCheckUpdates' -Id
    if (-not $automatic) { Fail 'Missing auto update preference.' }
    $toggle = $automatic.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::Off) { Fail 'Disabled auto-check preference was not loaded.' }
    Save-View '06-about'
    Close-App
    Start-App
    Go-Page 'AboutNav' '關於'
    $automatic = Wait-For 'persisted auto update preference' { Find-Element 'AutoCheckUpdates' -Id }
    if ($automatic.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne [System.Windows.Automation.ToggleState]::Off) { Fail 'Update preference changed after restart.' }
    Save-View '07-about-restarted'
    Write-Output 'PASS: native About page author, contact, project URL, manual check button and update preference persistence.'

    Write-Output 'PASS: native navigation, empty home, two draft sources awaiting explicit scan, both project groups together, sidebar sources and compact search, UI-triggered archive, completion after restart, new work, history, and verified outputs.'
}
finally {
    [Environment]::SetEnvironmentVariable('VIDEO_ARCHIVE_DATA_DIR', $previous)
    Close-App
    Remove-Item -LiteralPath $temp -Recurse -Force
}
