# ChangeLog:
# 2026.11.30.2 - Force-reload common helpers so package upgrades in an existing PowerShell session expose the shared JSON writer.
# 2026.11.30.1 - Added the customer E-Series JSON-only entry point with secure credentials, non-interactive collection, and shared output naming.
[CmdletBinding()]
param(
    [string]$Target,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$ValidateCerts = $true,
    [string]$OutputDir = '.\asbuilt_output_eseries',
    [string]$ReportPrefix,
    [switch]$NonInteractive
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Modules\AsBuilt.Collector.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Modules\AsBuilt.Collector.ESeries.psm1')

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    throw 'OutputDir must not be empty.'
}
$collection = Invoke-ESeriesCollection -Target $Target -Credential $Credential -ValidateCerts:$ValidateCerts -NonInteractive:$NonInteractive
$jsonPath = Write-AsBuiltCollectionJson -Collection $collection -SystemName (Get-ESeriesCollectionSystemName -Export $collection) -OutputDir $OutputDir -BasePath $PSScriptRoot -ReportPrefix $ReportPrefix
Write-Host "E-Series collection JSON generated at: $jsonPath"
