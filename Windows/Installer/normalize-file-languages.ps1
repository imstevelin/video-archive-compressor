[CmdletBinding()]
param([Parameter(Mandatory)][string]$Installer)

$ErrorActionPreference = 'Stop'
$path = (Resolve-Path -LiteralPath $Installer).Path
$service = New-Object -ComObject WindowsInstaller.Installer
$db = $service.OpenDatabase($path, 1)

$directoryNames = @{}
$view = $db.OpenView('SELECT `Directory`, `DefaultDir` FROM `Directory`')
$view.Execute()
while ($row = $view.Fetch()) {
    $directoryNames[$row.StringData(1)] = $row.StringData(2) -replace '^.*\|', ''
}
$view.Close()

$componentDirectories = @{}
$view = $db.OpenView('SELECT `Component`, `Directory_` FROM `Component`')
$view.Execute()
while ($row = $view.Fetch()) {
    $componentDirectories[$row.StringData(1)] = $directoryNames[$row.StringData(2)]
}
$view.Close()

# WinUI's shared DLLs advertise lists too long for MSI, and ICE03 does not
# recognize three of its locale IDs. Use neutral servicing metadata for just
# those rows. The binaries and their locale-specific directories remain intact.
$view = $db.OpenView('SELECT `File`, `FileName`, `Language`, `Component_` FROM `File`')
$view.Execute()
$keys = @(
    while ($row = $view.Fetch()) {
        $name = $row.StringData(2) -replace '^.*\|', ''
        $locale = $componentDirectories[$row.StringData(4)]
        if ($name -match '^Microsoft\.UI\.Xaml(\.Phone)?\.dll(\.mui)?$' -and
            ($row.StringData(3).Length -gt 20 -or ($name -like '*.mui' -and $locale -in @('gd-gb', 'mi-NZ', 'ug-CN')))) {
            $row.StringData(1)
        }
    }
)
$view.Close()

$update = $db.OpenView('UPDATE `File` SET `Language` = ? WHERE `File` = ?')
foreach ($key in $keys) {
    $parameters = $service.CreateRecord(2)
    $parameters.StringData(1) = '0'
    $parameters.StringData(2) = $key
    $update.Execute($parameters)
}
$update.Close()
$db.Commit()
