[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [string]$MediaArchive,
    [string]$MediaToolsDirectory,
    [string]$RawRuntimeDirectory,
    [switch]$Test,
    [switch]$DesktopSmoke,
    [switch]$InstallerSmoke,
    [string]$ScreenshotDirectory
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'Build on Windows with the .NET 10 SDK.'
}
$version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\VERSION') -Raw).Trim()
if (-not $OutputDirectory) {
    $OutputDirectory = Join-Path $PSScriptRoot "..\dist\Windows-$version"
}
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
[IO.Directory]::CreateDirectory($OutputDirectory) | Out-Null
$work = Join-Path ([IO.Path]::GetTempPath()) ('video-archive-build-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($work) | Out-Null

try {
    $label = 'VideoArchiveCompressor-Windows-x64'
    $app = Join-Path $work $label
    $tools = Join-Path $app 'tools'
    if (-not $MediaToolsDirectory) {
    if (-not $MediaArchive) {
        $MediaArchive = Join-Path $work 'ffmpeg-9.1-full_build.7z'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/GyanD/codexffmpeg/releases/download/9.1/ffmpeg-9.1-full_build.7z' -OutFile $MediaArchive
    }
    $sha = (Get-FileHash -LiteralPath $MediaArchive -Algorithm SHA256).Hash
    if ($sha -ne '1A86F2C8B51B4990AE9A0B0F8BD4F345F5C79389D293AC3FDA128A58EC507B16') {
        throw "The FFmpeg archive SHA-256 is incorrect: $sha"
    }

    }

    & dotnet publish (Join-Path $PSScriptRoot 'App\App.csproj') -c Release -r win-x64 --self-contained -o $app
    if ($LASTEXITCODE -ne 0) { throw 'WinUI 3 publishing failed.' }
    if (-not (Test-Path (Join-Path $app 'Microsoft.UI.Xaml.Controls.pri'))) {
        throw 'The WinUI resources are missing from the published app.'
    }
    $pairingSource = Join-Path $PSScriptRoot '..\Shared\RemotePairing'
    $pairingBuild = Join-Path $work 'pairing-build'
    $pairingTarget = 'x86_64-pc-windows-msvc'
    & cargo build --locked --release --target $pairingTarget --target-dir $pairingBuild --manifest-path (Join-Path $pairingSource 'Cargo.toml')
    if ($LASTEXITCODE -ne 0) { throw 'Remote pairing library compilation failed.' }
    Copy-Item -LiteralPath (Join-Path $pairingBuild "$pairingTarget\release\archive_pairing.dll") -Destination $app
    & python (Join-Path $pairingSource 'copy-licenses.py') (Join-Path $app 'licenses\RemotePairing') $pairingTarget
    if ($LASTEXITCODE -ne 0) { throw 'Remote pairing license collection failed.' }

    [IO.Directory]::CreateDirectory($tools) | Out-Null
    if ($MediaToolsDirectory) {
        foreach ($file in @('ffmpeg.exe', 'ffprobe.exe', 'LICENSE', 'README.txt')) {
            Copy-Item -LiteralPath (Join-Path $MediaToolsDirectory $file) -Destination $tools
        }
    } else {
    $ffmpegRoot = 'ffmpeg-9.1-full_build'
    $archiveEntries = @("$ffmpegRoot/bin/ffmpeg.exe", "$ffmpegRoot/bin/ffprobe.exe", "$ffmpegRoot/LICENSE", "$ffmpegRoot/README.txt")
    & tar.exe -xf $MediaArchive -C $work @archiveEntries
    if ($LASTEXITCODE -ne 0) { throw 'FFmpeg extraction failed.' }
    foreach ($file in @('ffmpeg.exe', 'ffprobe.exe')) {
        Copy-Item -LiteralPath (Join-Path $work "$ffmpegRoot\bin\$file") -Destination $tools
    }
    foreach ($file in @('LICENSE', 'README.txt')) {
        Copy-Item -LiteralPath (Join-Path $work "$ffmpegRoot\$file") -Destination $tools
    }
    }
    if (-not $RawRuntimeDirectory) {
        & (Join-Path $PSScriptRoot 'prepare-raw-runtime.ps1')
        $RawRuntimeDirectory = Join-Path $PSScriptRoot '..\dist\raw-tools-windows\runtime'
    }
    foreach ($name in @('dnglab.exe', 'cjxl.exe', 'djxl.exe', 'exiftool.exe', 'jxl.dll')) {
        if (-not (Test-Path -LiteralPath (Join-Path $RawRuntimeDirectory $name))) { throw "RAW runtime is missing $name" }
    }
    Copy-Item -Path (Join-Path $RawRuntimeDirectory '*') -Destination $tools -Recurse -Force
    $env:RAW_TOOLS_DIRECTORY = $tools
    $env:RAWLER_LIBJXL = Join-Path $tools 'jxl.dll'
    $rawHelp = & (Join-Path $tools 'dnglab.exe') convert --help | Out-String
    if ($LASTEXITCODE -ne 0 -or $rawHelp -notmatch 'jxl-distance') { throw 'Bundled RAW runtime cannot encode JPEG XL DNG.' }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'README.md') -Destination $app
    $ffmpeg = Join-Path $tools 'ffmpeg.exe'
    $ffprobe = Join-Path $tools 'ffprobe.exe'
    $encoders = (& $ffmpeg -hide_banner -encoders | Out-String)
    if ($LASTEXITCODE -ne 0) { throw 'The bundled FFmpeg cannot run.' }
    foreach ($codec in @('libx265', 'libx264', 'libsvtav1', 'libopus', 'wavpack', 'libwebp', 'hevc_nvenc', 'hevc_qsv', 'hevc_amf')) {
        if ($encoders -notmatch "(?m)\s$codec\s") { throw "Bundled encoder is missing: $codec" }
    }
    $probeVersion = & $ffprobe -version
    if ($LASTEXITCODE -ne 0) { throw 'The bundled ffprobe cannot run.' }
    $probeVersion | Select-Object -First 1

    if ($Test) {
        $env:RUN_RAW_TESTS = '1'
        $pairingLibrary = Join-Path $app 'archive_pairing.dll'
        & dotnet run --project (Join-Path $PSScriptRoot 'Tests\Tests.csproj') -c Release "-p:PairingLibrary=$pairingLibrary" -- $ffmpeg $ffprobe --remote-pairing
        if ($LASTEXITCODE -ne 0) { throw 'Archive integration tests failed.' }
    }
    if ($DesktopSmoke) {
        & (Join-Path $PSScriptRoot 'Tests\desktop-smoke.ps1') -AppDirectory $app -ScreenshotDirectory $ScreenshotDirectory
    }

    $msi = Join-Path $work "$label.msi"
    & (Join-Path $PSScriptRoot 'Installer\build-msi.ps1') -AppDirectory $app -WorkingDirectory $work -OutputFile $msi

    $zip = Join-Path $work "$label.zip"
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zipStream = [IO.File]::Open($zip, [IO.FileMode]::CreateNew)
    try {
        $zipWriter = [IO.Compression.ZipArchive]::new($zipStream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($file in (Get-ChildItem -LiteralPath $app -File -Recurse)) {
                $relative = $file.FullName.Substring($app.Length + 1).Replace('\', '/')
                [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                    $zipWriter, $file.FullName, "$label/$relative", [IO.Compression.CompressionLevel]::Optimal) | Out-Null
            }
        }
        finally { $zipWriter.Dispose() }
    }
    finally { $zipStream.Dispose() }
    if ($Test) {
        & dotnet run --project (Join-Path $PSScriptRoot 'UpdaterTests\UpdaterTests.csproj') -c Release -- $zip $msi $version
        if ($LASTEXITCODE -ne 0) { throw 'Native updater installer tests failed.' }
    }
    $target = Join-Path $OutputDirectory "$label.zip"
    Copy-Item -LiteralPath $zip -Destination $target -Force
    $installerTarget = Join-Path $OutputDirectory "$label.msi"
    Copy-Item -LiteralPath $msi -Destination $installerTarget -Force
    if ($InstallerSmoke) {
        & (Join-Path $PSScriptRoot 'Tests\installer-smoke.ps1') -Installer $msi -ScreenshotDirectory $ScreenshotDirectory
    }
    Get-FileHash -LiteralPath $target, $installerTarget -Algorithm SHA256
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
