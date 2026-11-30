# ChangeLog:
# 2026.11.30.1 - Added offline JSON validation and report regression tests for both platforms, input preservation, live collector reuse, and SANtricity report callback compatibility.
$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.Common.psm1') -Force

function New-TestCollection {
    param([string]$Platform, [string]$Path, [object[]]$Failures = @())

    $metadata = [ordered]@{
        schema_version = 1
        platform = $Platform
        collector_version = 'test-collector'
        collected_at_utc = '2026-01-02T03:04:05Z'
        api_url = 'https://example.invalid:443'
        rest_query_failures = $Failures
    }
    if ($Platform -eq 'ESeries') {
        $metadata['ssid'] = 'test-ssid'
        $collection = @{
            collection_metadata = $metadata
            storage_array_facts = @{ netapp_storage_systems_details = @(@{ name = 'test-array' }) }
        }
    }
    else {
        $collection = @{
            collection_metadata = $metadata
            storagegrid_facts = @{ sg_grid_license = @{ systemName = 'test-grid' } }
        }
    }
    $collection | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding UTF8
}

Describe 'Offline as-built reports' {
    It 'generates an E-Series report with collection context and leaves the input unchanged' {
        $inputPath = Join-Path $TestDrive 'eseries.json'
        $outputDir = Join-Path $TestDrive 'eseries-output'
        New-TestCollection -Platform ESeries -Path $inputPath -Failures @(
            @{ endpoint = '/test-failure'; status = 403; msg = 'test failure' }
        )
        $before = (Get-FileHash -LiteralPath $inputPath).Hash

        & (Join-Path $repoRoot 'collect_asbuilt.ps1') -Platform ESeries -JsonInputPath $inputPath -OutputDir $outputDir -KeepIntermediateOutputs

        (Get-FileHash -LiteralPath $inputPath).Hash | Should Be $before
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.docx').Count | Should Be 1
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.json').Count | Should Be 0
        $markdown = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $outputDir -Filter '*.md').FullName -Raw
        $markdown | Should Match 'test-ssid'
        $markdown | Should Match 'test-collector'
        $markdown | Should Match '2026-01-02'
        $markdown | Should Match '/test-failure'
    }

    It 'generates a StorageGRID report from JSON with an empty failure list' {
        $inputPath = Join-Path $TestDrive 'storagegrid.json'
        $outputDir = Join-Path $TestDrive 'storagegrid-output'
        New-TestCollection -Platform StorageGRID -Path $inputPath
        $before = (Get-FileHash -LiteralPath $inputPath).Hash

        & (Join-Path $repoRoot 'collect_asbuilt.ps1') -Platform StorageGRID -JsonInputPath $inputPath -OutputDir $outputDir -KeepIntermediateOutputs

        (Get-FileHash -LiteralPath $inputPath).Hash | Should Be $before
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.docx').Count | Should Be 1
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.json').Count | Should Be 0
        $markdown = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $outputDir -Filter '*.md').FullName -Raw
        $markdown | Should Match 'test-grid'
        $markdown | Should Match 'test-collector'
        $markdown | Should Match '2026-01-02'
    }

    It 'rejects a collection for the wrong platform' {
        $inputPath = Join-Path $TestDrive 'wrong-platform.json'
        New-TestCollection -Platform StorageGRID -Path $inputPath
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.Common.psm1') -Global -Force
        $message = ''
        try { Read-AsBuiltCollection -Path $inputPath -Platform ESeries } catch { $message = $_.Exception.Message }
        $message | Should Match 'missing required ESeries'
    }

    It 'rejects an unsupported schema and malformed JSON' {
        $inputPath = Join-Path $TestDrive 'invalid.json'
        '{"collection_metadata":{"schema_version":2}}' | Set-Content -LiteralPath $inputPath
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.Common.psm1') -Global -Force
        $message = ''
        try { Read-AsBuiltCollection -Path $inputPath -Platform ESeries } catch { $message = $_.Exception.Message }
        $message | Should Match 'schema version 1'
        '{' | Set-Content -LiteralPath $inputPath
        $message = ''
        try { Read-AsBuiltCollection -Path $inputPath -Platform ESeries } catch { $message = $_.Exception.Message }
        $message | Should Match 'Failed to read collection JSON'
    }

    It 'rejects StorageGRID targets containing embedded credentials' {
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.StorageGrid.psm1') -Force
        $credential = [pscredential]::new('test', (ConvertTo-SecureString 'test' -AsPlainText -Force))
        $message = ''
        try {
            Invoke-StorageGridAsBuilt -Target 'https://user:password@example.invalid:443' -Credential $credential -WorkspaceRoot $repoRoot
        }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'without embedded credentials'
    }

    It 'replays an E-Series collection with the same report contents and failure details' {
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.ESeries.psm1') -Force
        Import-Module (Join-Path $repoRoot 'Collector\Modules\AsBuilt.Collector.ESeries.psm1')
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.ESeries {
            if ($Uri -match '/storage-systems$') {
                return [pscustomobject]@{ id = 'test-ssid'; name = 'test-array' }
            }
            if ($Uri -match '/volumes$') { throw 'simulated endpoint failure' }
            return @()
        }
        $credential = [pscredential]::new('test', (ConvertTo-SecureString 'test' -AsPlainText -Force))
        $liveDir = Join-Path $TestDrive 'eseries-live'
        $offlineDir = Join-Path $TestDrive 'eseries-replay'
        Invoke-ESeriesAsBuilt -Target 'https://example.invalid:8443' -Credential $credential -OutputDir $liveDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs
        $inputPath = (Get-ChildItem -LiteralPath $liveDir -Filter '*.json').FullName
        Invoke-ESeriesAsBuilt -JsonInputPath $inputPath -OutputDir $offlineDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs
        $live = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $liveDir -Filter '*.md').FullName -Raw
        $offline = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $offlineDir -Filter '*.md').FullName -Raw
        $offline | Should Be $live
        $offline | Should Match 'simulated endpoint failure'

        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.StorageGrid.psm1') -Force
        $candidate = [pscustomobject]@{ NodeName = 'appliance-1'; CandidateIps = @('192.0.2.1') }
        $applianceDir = Join-Path $TestDrive 'appliance-report'
        $collector = {
            param($Target, $Credential, $OutputDir, $ReportPrefix, $WorkspaceRoot, $ValidateCerts, $KeepIntermediateOutputs)
            Invoke-ESeriesAsBuilt @PSBoundParameters
        }
        $results = & (Get-Module AsBuilt.StorageGrid) {
            param($candidate, $directory, $root, $credential, $collector)
            Invoke-StorageGridSantricityApplianceCollection -Candidates @($candidate) -OutputDirectory $directory -WorkspaceRoot $root -SharedCredential $credential -ValidateCerts -KeepIntermediateOutputs -CollectorCommand $collector
        } $candidate $applianceDir $repoRoot $credential $collector
        @($results).Count | Should Be 1
        $results[0].Status | Should Be 'Succeeded'
        @(Get-ChildItem -LiteralPath $applianceDir -Filter '*.docx').Count | Should Be 1
    }

    It 'replays a StorageGRID collection with the same report contents' {
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.StorageGrid.psm1') -Force
        Import-Module (Join-Path $repoRoot 'Collector\Modules\AsBuilt.Collector.StorageGrid.psm1')
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.StorageGrid {
            if ($Uri -match '/authorize$') { return [pscustomobject]@{ data = 'test-token' } }
            if ($Uri -match '/grid/license$') {
                return [pscustomobject]@{ apiVersion = '4'; data = [pscustomobject]@{ systemName = 'test-grid' } }
            }
            return [pscustomobject]@{ apiVersion = '4'; data = @() }
        }
        $credential = [pscredential]::new('test', (ConvertTo-SecureString 'test' -AsPlainText -Force))
        $liveDir = Join-Path $TestDrive 'storagegrid-live'
        $offlineDir = Join-Path $TestDrive 'storagegrid-replay'
        Invoke-StorageGridAsBuilt -Target 'https://example.invalid:443' -Credential $credential -OutputDir $liveDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs -CollectSantricityAppliances:$false
        $inputPath = (Get-ChildItem -LiteralPath $liveDir -Filter '*.json').FullName
        Invoke-StorageGridAsBuilt -JsonInputPath $inputPath -OutputDir $offlineDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs
        $live = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $liveDir -Filter '*.md').FullName -Raw
        $offline = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $offlineDir -Filter '*.md').FullName -Raw
        $offline | Should Be $live
    }
}
