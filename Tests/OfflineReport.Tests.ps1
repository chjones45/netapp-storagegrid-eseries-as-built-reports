# ChangeLog:
# 2026.12.02.1 - Added empty admin-group and management-permission rendering, populated permission filtering, empty-region warnings and N/A tables, and live/offline empty-object regression coverage.
# 2026.11.30.1 - Added offline JSON validation and report regression tests for both platforms, input preservation, live collector reuse, and SANtricity report callback compatibility.
$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.Common.psm1') -Force

function New-TestCollection {
    param([string]$Platform, [string]$Path, [object[]]$Failures = @(), [hashtable]$StorageGridFacts = @{})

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
        foreach ($key in $StorageGridFacts.Keys) {
            $collection.storagegrid_facts[$key] = $StorageGridFacts[$key]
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

    It 'renders StorageGRID admin groups with <Label>' -TestCases @(
        @{ Label = 'no groups'; GroupsJson = '[]'; ExpectedRow = '| N/A | N/A | N/A | N/A |' },
        @{ Label = 'an empty groups object'; GroupsJson = '{}'; ExpectedRow = '| N/A | N/A | N/A | N/A |' },
        @{ Label = 'empty management permissions'; GroupsJson = '[{"displayName":"test-group","policies":{"management":{}}}]'; ExpectedRow = '| test-group | N/A | N/A | N/A |' },
        @{ Label = 'mixed management permissions'; GroupsJson = '[{"displayName":"test-group","policies":{"management":{"enabledPermission":true,"disabledPermission":false}}}]'; ExpectedRow = '| test-group | N/A | N/A | enabledPermission |' }
    ) {
        param($Label, $GroupsJson, $ExpectedRow)
        $inputPath = Join-Path $TestDrive 'groups.json'
        $outputDir = Join-Path $TestDrive ("groups-" + $Label)
        New-TestCollection -Platform StorageGRID -Path $inputPath -StorageGridFacts @{
            sg_grid_groups = (ConvertFrom-Json -InputObject ('{"items":' + $GroupsJson + '}')).items
            sg_grid_regions = @('us-east-1')
        }
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.StorageGrid.psm1') -Force
        $warnings = @()

        Invoke-StorageGridAsBuilt -JsonInputPath $inputPath -OutputDir $outputDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs -WarningVariable warnings

        $warnings.Count | Should Be 0
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.docx').Count | Should Be 1
        $markdown = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $outputDir -Filter '*.md').FullName -Raw
        $groupsSection = [regex]::Match($markdown, '(?s)## Admin Groups\r?\n(.*?)\r?\n## Admin Users').Groups[1].Value
        $groupsSection | Should Match ([regex]::Escape($ExpectedRow))
        $groupsSection | Should Not Match 'disabledPermission'
        $markdown | Should Match '\| Region \|\r?\n\| --- \|\r?\n\| us-east-1 \|'
    }

    It 'warns and renders N/A for StorageGRID regions represented by <RegionsJson>' -TestCases @(
        @{ Label = 'empty-object'; RegionsJson = '{}' },
        @{ Label = 'empty-array'; RegionsJson = '[]' },
        @{ Label = 'null'; RegionsJson = 'null' }
    ) {
        param($Label, $RegionsJson)
        $inputPath = Join-Path $TestDrive 'regions.json'
        $outputDir = Join-Path $TestDrive ("regions-" + $Label)
        New-TestCollection -Platform StorageGRID -Path $inputPath -StorageGridFacts @{
            sg_grid_regions = (ConvertFrom-Json -InputObject ('{"items":' + $RegionsJson + '}')).items
        }
        Import-Module (Join-Path $repoRoot 'Modules\AsBuilt.StorageGrid.psm1') -Force
        $warnings = @()

        Invoke-StorageGridAsBuilt -JsonInputPath $inputPath -OutputDir $outputDir -WorkspaceRoot $repoRoot -KeepIntermediateOutputs -WarningVariable warnings

        $warnings.Count | Should Be 1
        [string]$warnings[0] | Should Match 'No StorageGRID regions.*sg_grid_regions.*/grid/regions'
        @(Get-ChildItem -LiteralPath $outputDir -Filter '*.docx').Count | Should Be 1
        $markdown = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $outputDir -Filter '*.md').FullName -Raw
        $markdown | Should Match '\| Region \|\r?\n\| --- \|\r?\n\| N/A \|'
        $markdown | Should Match 'Warning: No StorageGRID regions'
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
            if ($Uri -match '/grid/regions$') {
                return [pscustomobject]@{ apiVersion = '4'; data = [pscustomobject]@{} }
            }
            if ($Uri -match '/grid/groups$') {
                return [pscustomobject]@{ apiVersion = '4'; data = @(
                    [pscustomobject]@{ displayName = 'test-group'; policies = [pscustomobject]@{ management = [pscustomobject]@{} } }
                ) }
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
