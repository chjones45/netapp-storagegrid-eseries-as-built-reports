# ChangeLog:
# 2026.11.30.1 - Added six-file allowlisted customer ZIP packaging, excluding reports, libraries, credentials, and collected output; support PowerShell 5.1 and refuse overwrites.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$DestinationPath)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($DestinationPath) -or [IO.Path]::GetExtension($DestinationPath) -ine '.zip') {
    throw 'DestinationPath must name a ZIP file.'
}
$destination = [IO.Path]::GetFullPath($DestinationPath)
if (Test-Path -LiteralPath $destination) { throw "Destination already exists: $destination" }
$files = @(
    'collect_eseries.ps1',
    'collect_storagegrid.ps1',
    'README.md',
    'Modules\AsBuilt.Collector.Common.psm1',
    'Modules\AsBuilt.Collector.ESeries.psm1',
    'Modules\AsBuilt.Collector.StorageGrid.psm1'
)
$collectorRoot = Join-Path $PSScriptRoot 'Collector'
foreach ($relative in $files) {
    $source = Join-Path $collectorRoot $relative
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Required collector file not found: $source" }
}
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::Open($destination, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($relative in $files) {
        $source = Join-Path $collectorRoot $relative
        $entryName = 'Collector/' + $relative.Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $source, $entryName)
    }
}
catch {
    $archive.Dispose()
    Remove-Item -LiteralPath $destination -Force
    throw
}
finally {
    $archive.Dispose()
}
Write-Host "Collector-only package created at: $destination"
