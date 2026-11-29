[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AppDirectory,
    [Parameter(Mandatory)][string]$WorkingDirectory,
    [Parameter(Mandatory)][string]$OutputFile
)

$ErrorActionPreference = 'Stop'
$AppDirectory = [IO.Path]::GetFullPath($AppDirectory)
$exe = Join-Path $AppDirectory 'VideoArchiveCompressor.exe'
$versionInfo = (Get-Item -LiteralPath $exe).VersionInfo
$version = '{0}.{1}.{2}' -f $versionInfo.FileMajorPart, $versionInfo.FileMinorPart, $versionInfo.FileBuildPart
# Per-user MSI resources use HKCU key paths. Only the published application tree
# is harvested, so the workspace, history and user archives are outside MSI ownership.
$payloadFile = Join-Path $WorkingDirectory 'Payload.wxs'
$writerSettings = [Xml.XmlWriterSettings]::new()
$writerSettings.Indent = $true
$xml = [Xml.XmlWriter]::Create($payloadFile, $writerSettings)
$ns = 'http://wixtoolset.org/schemas/v4/wxs'
$identities = [Security.Cryptography.SHA256]::Create()
$components = [Collections.Generic.List[string]]::new()

function Start-Element([string]$name, [hashtable]$attributes) {
    $xml.WriteStartElement($name, $ns)
    foreach ($entry in $attributes.GetEnumerator()) { $xml.WriteAttributeString($entry.Key, [string]$entry.Value) }
}

function Write-Leaf([string]$name, [hashtable]$attributes) {
    Start-Element $name $attributes
    $xml.WriteEndElement()
}

function Get-Identity([string]$relative) {
    $hash = $identities.ComputeHash([Text.Encoding]::UTF8.GetBytes($relative.ToUpperInvariant()))
    [BitConverter]::ToString($hash, 0, 16).Replace('-', '')
}

function Write-DirectoryPayload([string]$folder, [string]$relative) {
    $id = Get-Identity $relative
    $files = @(Get-ChildItem -LiteralPath $folder -File -Force | Sort-Object Name)
    if ($files.Count -gt 0 -or $relative) {
        $component = "Folder_$id"
        $components.Add($component)
        $componentGuid = [Guid]::ParseExact((Get-Identity "VideoArchiveCompressor.Windows.MSI:$relative"), 'N').ToString('D')
        Start-Element 'Component' @{ Id = $component; Guid = $componentGuid }
        foreach ($file in $files) {
            $fileIdentity = if ($file.FullName -eq $exe) { 'ArchiveExecutable' }
                            else { 'File_' + (Get-Identity ($relative + '/' + $file.Name)) }
            Write-Leaf 'File' @{ Id = $fileIdentity; Source = $file.FullName }
            if ($fileIdentity -eq 'ArchiveExecutable') {
                Write-Leaf 'Shortcut' @{
                    Id = 'ArchiveStartMenuLink'; Name = '智慧影音封存壓縮器'; Directory = 'ProgramMenuFolder'
                    Target = '[#ArchiveExecutable]'; WorkingDirectory = 'INSTALLFOLDER'; Icon = 'ArchiveIcon'
                }
            }
        }
        Write-Leaf 'RegistryValue' @{
            Root = 'HKCU'; Key = 'Software\VideoArchiveCompressor\Installer\Payload'
            Name = $id; Type = 'integer'; Value = '1'; KeyPath = 'yes'
        }
        Write-Leaf 'RemoveFolder' @{ Id = "Remove_$id"; On = 'uninstall' }
        $xml.WriteEndElement()
    }
    foreach ($directory in (Get-ChildItem -LiteralPath $folder -Directory -Force | Sort-Object Name)) {
        $child = $relative + '/' + $directory.Name
        Start-Element 'Directory' @{ Id = 'Dir_' + (Get-Identity $child); Name = $directory.Name }
        Write-DirectoryPayload $directory.FullName $child
        $xml.WriteEndElement()
    }
}

try {
    Start-Element 'Wix' @{}
    Start-Element 'Fragment' @{}
    Start-Element 'DirectoryRef' @{ Id = 'INSTALLFOLDER' }
    Write-DirectoryPayload $AppDirectory ''
    $xml.WriteEndElement()
    Start-Element 'ComponentGroup' @{ Id = 'ApplicationPayload' }
    foreach ($component in $components) { Write-Leaf 'ComponentRef' @{ Id = $component } }
    $xml.WriteEndElement()
    $xml.WriteEndElement()
    $xml.WriteEndElement()
}
finally {
    $xml.Dispose()
    $identities.Dispose()
}

& dotnet build (Join-Path $PSScriptRoot 'Installer.wixproj') -c Release `
    "-p:OutputPath=$([IO.Path]::GetDirectoryName($OutputFile))" `
    "-p:ArchiveProductVersion=$version" "-p:ArchivePayloadDirectory=$AppDirectory" `
    "-p:ArchiveHarvestedSource=$payloadFile"
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $OutputFile)) { throw 'Windows Installer package build failed.' }
