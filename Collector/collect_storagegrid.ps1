# ChangeLog:
# 2026.11.30.2 - Force-reload common helpers to fix a missing JSON writer after package upgrades in an existing PowerShell session.
# 2026.11.30.1 - Added customer StorageGRID JSON collection with optional embedded SANtricity collection, credential maps, controller failover, and retained partial results.
[CmdletBinding()]
param(
    [string]$Target,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$ValidateCerts = $true,
    [string]$OutputDir = '.\asbuilt_output_storagegrid',
    [string]$ReportPrefix,
    [switch]$CollectSantricityAppliances,
    [System.Management.Automation.PSCredential]$SantricityCredential,
    [string]$SantricityAuthMapPath,
    [switch]$NonInteractive
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\AsBuilt.Collector.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Modules\AsBuilt.Collector.StorageGrid.psm1')

if ([string]::IsNullOrWhiteSpace($OutputDir)) { throw 'OutputDir must not be empty.' }
$collectionMode = Get-StorageGridSantricityCollectionMode -CollectSantricityAppliances ([bool]$CollectSantricityAppliances) -CollectParameterSpecified ($PSBoundParameters.ContainsKey('CollectSantricityAppliances')) -NonInteractive ([bool]$NonInteractive)
$collection = Invoke-StorageGridCollection -Target $Target -Credential $Credential -ValidateCerts:$ValidateCerts -NonInteractive:$NonInteractive -DetectSantricityAppliances $collectionMode.DetectionEnabled
$gridName = Get-StorageGridCollectionSystemName -Export $collection
$candidates = @($collection.storagegrid_facts.sg_santricity_appliance_candidates)
$collection.collection_metadata['santricity_collection_status'] = if ($collectionMode.ExplicitOptOut) {
    'Disabled'
}
elseif ($candidates.Count -eq 0) {
    'NoEligibleAppliances'
}
else {
    'Skipped'
}
$jsonPath = Write-AsBuiltCollectionJson -Collection $collection -SystemName $gridName -OutputDir $OutputDir -BasePath $PSScriptRoot -ReportPrefix $ReportPrefix
Write-Host "StorageGRID collection JSON generated at: $jsonPath"

if ($candidates.Count -gt 0 -and $collectionMode.DetectionEnabled) {
    $shouldCollect = $collectionMode.ForcedCollection
    if (-not $collectionMode.ForcedCollection) {
        if ($NonInteractive) {
            Write-Warning 'SANtricity appliances were detected; collection was skipped. Use -CollectSantricityAppliances and provide SANtricity credentials to collect them without prompts.'
        }
        else {
            $answer = Read-StorageGridSantricityYesNo -Heading 'SANTRICITY APPLIANCES DETECTED' -Message @(
                ("{0} StorageGRID appliances contain embedded E-Series/SANtricity storage." -f $candidates.Count)
                'The StorageGRID JSON has been saved.'
                'Collect SANtricity JSON for all detected appliances?'
            )
            $shouldCollect = $answer -eq 'Y'
        }
    }
    if ($shouldCollect) {
        $credentialMap = $null
        if (-not [string]::IsNullOrWhiteSpace($SantricityAuthMapPath)) {
            $mapPath = if ([IO.Path]::IsPathRooted($SantricityAuthMapPath)) {
                $SantricityAuthMapPath
            }
            else {
                Join-Path $PSScriptRoot $SantricityAuthMapPath
            }
            if (-not (Test-Path -LiteralPath $mapPath -PathType Leaf)) {
                throw "SANtricity credential map not found: $mapPath. The StorageGRID JSON remains at '$jsonPath'."
            }
            $credentialMap = Import-Clixml -LiteralPath $mapPath
            if ($credentialMap -isnot [hashtable]) { throw 'The SANtricity credential map must be a CLIXML-exported hashtable.' }
            foreach ($key in $credentialMap.Keys) {
                if ($credentialMap[$key] -isnot [System.Management.Automation.PSCredential]) {
                    throw "SANtricity credential map entry '$key' must contain a PSCredential."
                }
            }
        }
        $resolved = Resolve-StorageGridSantricityCredentials -Candidates $candidates -SharedCredential $SantricityCredential -CredentialMap $credentialMap -NonInteractive:$NonInteractive
        if ($null -eq $resolved.SharedCredential -and $null -eq $resolved.CredentialMap) {
            throw "SANtricity collection was requested but no credentials are available. Supply -SantricityCredential or -SantricityAuthMapPath. The StorageGRID JSON remains at '$jsonPath'."
        }
        Import-Module (Join-Path $PSScriptRoot 'Modules\AsBuilt.Collector.ESeries.psm1')
        $applianceDir = Join-Path (Split-Path -Parent $jsonPath) ("{0}_santricity_appliances" -f [IO.Path]::GetFileNameWithoutExtension($jsonPath))
        $collectorCommand = {
            param($Target, $Credential, $ValidateCerts, $ReportPrefix, $OutputDir, $BasePath)
            $appliance = Invoke-ESeriesCollection -Target $Target -Credential $Credential -ValidateCerts:$ValidateCerts -NonInteractive
            Write-AsBuiltCollectionJson -Collection $appliance -SystemName (Get-ESeriesCollectionSystemName -Export $appliance) -OutputDir $OutputDir -BasePath $BasePath -ReportPrefix $ReportPrefix
        }
        $results = Invoke-StorageGridSantricityCandidates -Candidates $candidates -SharedCredential $resolved.SharedCredential -CredentialMap $resolved.CredentialMap -ValidateCerts:$ValidateCerts -CollectorCommand $collectorCommand -CollectorParameters @{
            OutputDir = $applianceDir
            BasePath = $PSScriptRoot
        }
        if (-not (Test-Path -LiteralPath $applianceDir -PathType Container)) {
            New-Item -ItemType Directory -Path $applianceDir -Force | Out-Null
        }
        $summaryPath = Join-Path $applianceDir 'santricity-collection-summary.json'
        [ordered]@{
            GridName = $gridName
            CollectedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
            Results = [object[]]@($results)
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $summaryPath -Encoding UTF8
        $collection.storagegrid_facts.sg_santricity_appliance_collection = [object[]]@($results)
        $failedCount = @($results | Where-Object Status -eq 'Failed').Count
        $collection.collection_metadata['santricity_collection_status'] = if ($failedCount -gt 0) { 'Partial' } else { 'Completed' }
        $collection | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
        Write-Host "SANtricity collection summary: $summaryPath"
        Write-Host ("SANtricity collection complete: {0} succeeded, {1} failed." -f @($results | Where-Object Status -eq 'Succeeded').Count, $failedCount)
        if ($failedCount -gt 0) {
            Write-Warning 'Some SANtricity appliances could not be collected. Review the summary and warnings; the StorageGRID JSON and successful appliance JSON files have been retained.'
        }
    }
}
