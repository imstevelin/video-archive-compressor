[CmdletBinding()]
param([string]$DnglabExecutable, [string]$RuntimeDirectory)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$cache = Join-Path $repository 'dist\raw-tools-windows'
if (-not $RuntimeDirectory) { $RuntimeDirectory = Join-Path $cache 'runtime' }
[IO.Directory]::CreateDirectory($cache) | Out-Null
[IO.Directory]::CreateDirectory($RuntimeDirectory) | Out-Null
$licenses = Join-Path $RuntimeDirectory 'RAW-Licenses'
[IO.Directory]::CreateDirectory($licenses) | Out-Null
$revision = 'e3f7cded75f550efe4432ec99080464952d5bb16'
if (-not $DnglabExecutable) {
    $source = Join-Path $cache 'dnglab-source'
    if (-not (Test-Path (Join-Path $source '.git'))) {
        & git clone 'https://github.com/dnglab/dnglab.git' $source
        if ($LASTEXITCODE -ne 0) { throw 'DNGLab source download failed.' }
    }
    & git -C $source checkout --detach $revision
    if ($LASTEXITCODE -ne 0) { throw 'Cannot select the pinned DNGLab revision.' }
    & cargo build --release --locked --manifest-path (Join-Path $source 'Cargo.toml') -p dnglab
    if ($LASTEXITCODE -ne 0) { throw 'DNGLab compilation failed. Install Rust and its Windows linker toolchain.' }
    $target = if ($env:CARGO_BUILD_TARGET) { "target\$env:CARGO_BUILD_TARGET\release\dnglab.exe" } else { 'target\release\dnglab.exe' }
    $DnglabExecutable = Join-Path $source $target
    Copy-Item -LiteralPath (Join-Path $source 'LICENSE') -Destination (Join-Path $licenses 'LICENSE.dnglab') -Force
} else {
    Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/dnglab/dnglab/$revision/LICENSE" -OutFile (Join-Path $licenses 'LICENSE.dnglab')
}
Copy-Item -LiteralPath $DnglabExecutable -Destination (Join-Path $RuntimeDirectory 'dnglab.exe') -Force

function Download-Checked([string]$url, [string]$file, [string]$hash) {
    if (-not (Test-Path $file)) { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file }
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $hash) { throw "RAW runtime checksum mismatch: $file" }
}
$jxl = Join-Path $cache 'jxl-0.11.1-x64.zip'
Download-Checked 'https://github.com/libjxl/libjxl/releases/download/v0.11.1/jxl-x64-windows.zip' $jxl 'DD0D84493B890A4D9C4F35E004F97197D58B1BE6B7BD8CB7C4EA13E0150CBF34'
$jxlExtracted = Join-Path $cache 'jpeg-xl'
Expand-Archive -LiteralPath $jxl -DestinationPath $jxlExtracted -Force
$jxlStatic = Join-Path $cache 'jxl-0.11.1-x64-static.zip'
Download-Checked 'https://github.com/libjxl/libjxl/releases/download/v0.11.1/jxl-x64-windows-static.zip' $jxlStatic '8F53EBCE91820C30C9FC9294F06380213C1E2E66B361718880580246B2BE008E'
$jxlStaticExtracted = Join-Path $cache 'jpeg-xl-static'
Expand-Archive -LiteralPath $jxlStatic -DestinationPath $jxlStaticExtracted -Force
foreach ($name in @('cjxl.exe', 'djxl.exe')) { Copy-Item -LiteralPath (Join-Path $jxlStaticExtracted $name) -Destination $RuntimeDirectory -Force }
Get-ChildItem -LiteralPath $jxlStaticExtracted -Filter 'LICENSE*' | Copy-Item -Destination $licenses -Force
Get-ChildItem -LiteralPath $jxlExtracted -Filter '*.dll' | Copy-Item -Destination $RuntimeDirectory -Force
Get-ChildItem -LiteralPath $jxlExtracted -Filter 'LICENSE*' | Copy-Item -Destination $licenses -Force
$exif = Join-Path $cache 'exiftool-13.64_64.zip'
Download-Checked 'https://downloads.sourceforge.net/project/exiftool/exiftool-13.64_64.zip' $exif '72C29C44D1E860EEBCAEFA71692D979AF9858FE9A6D7D791A5E7F1DAC77804AF'
$exifExtracted = Join-Path $cache 'exiftool'
Expand-Archive -LiteralPath $exif -DestinationPath $exifExtracted -Force
$launcher = Get-ChildItem -LiteralPath $exifExtracted -Recurse -Filter 'exiftool(-k).exe' | Select-Object -First 1
if (-not $launcher) { throw 'ExifTool launcher not found.' }
Copy-Item -LiteralPath $launcher.FullName -Destination (Join-Path $RuntimeDirectory 'exiftool.exe') -Force
Copy-Item -LiteralPath (Join-Path $launcher.DirectoryName 'exiftool_files') -Destination $RuntimeDirectory -Recurse -Force
Copy-Item -LiteralPath (Join-Path $repository 'RAW-RUNTIME.json') -Destination $licenses -Force
$env:RAWLER_LIBJXL = Join-Path $RuntimeDirectory 'jxl.dll'
foreach ($name in @('cjxl', 'djxl', 'dnglab')) {
    & (Join-Path $RuntimeDirectory "$name.exe") --version
    if ($LASTEXITCODE -ne 0) { throw "RAW runtime cannot launch: $name" }
}
$version = & (Join-Path $RuntimeDirectory 'exiftool.exe') -ver
if ($LASTEXITCODE -ne 0 -or $version -ne '13.64') { throw 'ExifTool version check failed.' }
$help = & (Join-Path $RuntimeDirectory 'dnglab.exe') convert --help | Out-String
if ($help -notmatch 'jxl-distance') { throw 'DNGLab lacks the required JPEG XL DNG support.' }
Write-Output "RAW runtime ready: $RuntimeDirectory"
