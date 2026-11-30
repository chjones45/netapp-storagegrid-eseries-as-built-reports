# ChangeLog:
# 2026.11.30.2 - Added regression coverage for an upgraded common module with stale cached exports and repeated StorageGRID runs in one session.
# 2026.11.30.1 - Added isolated ZIP collection and offline report tests for both platforms, packaging exclusions, failure metadata, appliance failover, credential maps, and partial results.
$repoRoot = Split-Path -Parent $PSScriptRoot

function New-TestCollectorPackage {
    param([string]$Directory)
    $zip = Join-Path $Directory 'collector.zip'
    & (Join-Path $repoRoot 'build_collector_package.ps1') -DestinationPath $zip
    $extracted = Join-Path $Directory 'extracted'
    Expand-Archive -LiteralPath $zip -DestinationPath $extracted
    return (Join-Path $extracted 'Collector')
}

Describe 'E-Series collector distribution' {
    AfterEach {
        Get-Module -Name AsBuilt.Collector.ESeries | Remove-Module -Force
    }

    It 'collects only JSON from an isolated package and renders it offline' {
        $package = New-TestCollectorPackage -Directory $TestDrive
        $module = Join-Path $package 'Modules\AsBuilt.Collector.ESeries.psm1'
        Import-Module $module -Force
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.ESeries {
            if ($Uri -match '/storage-systems$') {
                return [pscustomobject]@{ id = 'test-ssid'; name = 'test-array' }
            }
            if ($Uri -match '/volumes$') { throw 'simulated failure' }
            return @()
        }
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.ESeries -ParameterFilter { $Uri -like '*no-id.invalid*' } {
            return [pscustomobject]@{ name = 'no-id' }
        }
        $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'credential-secret-marker' -AsPlainText -Force))
        $message = ''
        try {
            Invoke-ESeriesCollection -Target 'https://no-id.invalid:8443' -Credential $credential -NonInteractive
        }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'Could not auto-detect an E-Series SSID'

        $output = Join-Path $TestDrive 'collection-output'
        & (Join-Path $package 'collect_eseries.ps1') -Target 'https://example.invalid:8443' -Credential $credential -NonInteractive -OutputDir $output

        $files = @(Get-ChildItem -LiteralPath $output -File)
        $files.Count | Should Be 1
        $files[0].Extension | Should Be '.json'
        $json = Get-Content -LiteralPath $files[0].FullName -Raw
        $json | Should Not Match 'credential-secret-marker'
        $data = $json | ConvertFrom-Json
        $data.collection_metadata.platform | Should Be 'ESeries'
        $data.collection_metadata.ssid | Should Be 'test-ssid'
        @($data.collection_metadata.rest_query_failures).Count | Should Be 1
        $data.collection_metadata.rest_query_failures[0].msg | Should Match 'simulated failure'

        $reportDir = Join-Path $TestDrive 'report-output'
        $powerShell = (Get-Process -Id $PID).Path
        & $powerShell -NoProfile -File (Join-Path $repoRoot 'collect_asbuilt.ps1') -Platform ESeries -JsonInputPath $files[0].FullName -OutputDir $reportDir
        $LASTEXITCODE | Should Be 0
        @(Get-ChildItem -LiteralPath $reportDir -Filter '*.docx').Count | Should Be 1
    }

    It 'contains no report-generation code, templates, or libraries' {
        $zip = Join-Path $TestDrive 'distribution.zip'
        & (Join-Path $repoRoot 'build_collector_package.ps1') -DestinationPath $zip
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $names = @($archive.Entries | ForEach-Object { $_.FullName })
            ($names | Sort-Object) -join ',' | Should Be ((@(
                'Collector/collect_eseries.ps1', 'Collector/collect_storagegrid.ps1', 'Collector/README.md',
                'Collector/Modules/AsBuilt.Collector.Common.psm1',
                'Collector/Modules/AsBuilt.Collector.ESeries.psm1',
                'Collector/Modules/AsBuilt.Collector.StorageGrid.psm1'
            ) | Sort-Object) -join ',')
            foreach ($entry in $archive.Entries) {
                if ($entry.FullName -notmatch '\.ps(m)?1$') { continue }
                $reader = New-Object IO.StreamReader($entry.Open())
                try {
                    $content = $reader.ReadToEnd()
                    $content | Should Not Match '(?i)Convert-AsBuiltMarkdownToDocx|Write-(Eseries|StorageGrid)Markdown|DocumentFormat\.OpenXml|Invoke-(ESeries|StorageGrid)AsBuilt'
                }
                finally { $reader.Dispose() }
            }
        }
        finally { $archive.Dispose() }
    }

}

Describe 'StorageGRID cached-module compatibility' {
    AfterEach {
        Get-Module -Name AsBuilt.Collector.StorageGrid, AsBuilt.Collector.ESeries, AsBuilt.Collector.Common | Remove-Module -Force
    }

    It 'refreshes a cached common module that predates the shared JSON writer' {
        $packageDirectory = Join-Path $TestDrive 'cached-module-package'
        New-Item -ItemType Directory -Path $packageDirectory | Out-Null
        $package = New-TestCollectorPackage -Directory $packageDirectory
        $commonPath = Join-Path $package 'Modules\AsBuilt.Collector.Common.psm1'
        $currentCommon = Get-Content -LiteralPath $commonPath -Raw
        try {
            $currentCommon.Replace(", 'Write-AsBuiltCollectionJson'", '') | Set-Content -LiteralPath $commonPath -Encoding UTF8
            $cachedCommon = Import-Module $commonPath -Force -PassThru
            $cachedCommon.ExportedFunctions.ContainsKey('Write-AsBuiltCollectionJson') | Should Be $false
        }
        finally {
            $currentCommon | Set-Content -LiteralPath $commonPath -Encoding UTF8
        }
        Import-Module (Join-Path $package 'Modules\AsBuilt.Collector.StorageGrid.psm1') -Force
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.StorageGrid {
            if ($Uri -match '/authorize$') { return [pscustomobject]@{ data = 'test-token' } }
            if ($Uri -match '/grid/license$') {
                return [pscustomobject]@{ apiVersion = '4'; data = [pscustomobject]@{ systemName = 'cached-module-grid' } }
            }
            return [pscustomobject]@{ apiVersion = '4'; data = @() }
        }
        $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-password' -AsPlainText -Force))
        foreach ($run in 1..2) {
            $output = Join-Path $TestDrive "cached-module-output-$run"
            & (Join-Path $package 'collect_storagegrid.ps1') -Target 'https://example.invalid:8443' -Credential $credential -NonInteractive -CollectSantricityAppliances:$false -OutputDir $output
            $files = @(Get-ChildItem -LiteralPath $output -Filter '*.json')
            $files.Count | Should Be 1
            $data = Get-Content -LiteralPath $files[0].FullName -Raw | ConvertFrom-Json
            $data.collection_metadata.platform | Should Be 'StorageGRID'
            $data.storagegrid_facts.sg_grid_license.systemName | Should Be 'cached-module-grid'
        }
    }

}

Describe 'StorageGRID collector distribution' {
    AfterEach {
        Get-Module -Name AsBuilt.Collector.StorageGrid, AsBuilt.Collector.ESeries, AsBuilt.Collector.Common | Remove-Module -Force
    }

    It 'collects StorageGRID and appliance JSON with complete failures and generates offline reports' {
        $package = New-TestCollectorPackage -Directory $TestDrive
        Import-Module (Join-Path $package 'Modules\AsBuilt.Collector.StorageGrid.psm1') -Force
        Import-Module (Join-Path $package 'Modules\AsBuilt.Collector.ESeries.psm1') -Force
        Mock Read-Host -ModuleName AsBuilt.Collector.StorageGrid { throw 'Unexpected interactive prompt' }
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.StorageGrid {
            if ($Uri -match '/authorize$') {
                if ($Uri -like '*bad-auth.invalid*') { throw 'authentication denied' }
                return [pscustomobject]@{ data = 'token-secret-marker' }
            }
            $payload = @()
            switch -Regex ($Uri) {
                '/grid/license$' { $payload = [pscustomobject]@{ systemName = 'test-grid'; displayName = 'Test Grid' }; break }
                '/product-version$' { $payload = [pscustomobject]@{ productVersion = '12.1.0' }; break }
                '/grid/node-health$' {
                    $payload = @(1..3 | ForEach-Object {
                        [pscustomobject]@{ id = "node-$_"; name = "appliance-$_"; siteId = 'site-1'; siteName = 'Site One' }
                    })
                    break
                }
                '/grid/service-ids$' {
                    $payload = [pscustomobject]@{
                        'node-1' = @{ services = @(@{ name = 'SSM'; id = 'ssm-1' }) }
                        'node-2' = @{ services = @(@{ name = 'SSM'; id = 'ssm-2' }) }
                        'node-3' = @{ services = @(@{ name = 'SSM'; id = 'ssm-3' }) }
                    }
                    break
                }
                '/private/network-topology$' {
                    $payload = [pscustomobject]@{ gridNodes = @(1..3 | ForEach-Object {
                        [pscustomobject]@{ nodeConfig = @{ platform = 'SGA'; nodeId = "node-$_"; hostname = "appliance-$_"; nodeType = 'storage'; hasEseries = $true } }
                    }) }
                    break
                }
                '/private/attributes/.*/node/ssm-3$' { throw 'attribute lookup denied' }
                '/private/attributes/.*/node/ssm-[12]$' {
                    $ip = if ($Uri -match 'ssm-1$') { '192.0.2.1' } else { '192.0.2.3' }
                    $payload = @(
                        [pscustomobject]@{ code = 'SAMD'; value = 'SG6060' },
                        [pscustomobject]@{ code = 'SAIP'; value = $ip }
                    )
                    if ($Uri -match 'ssm-1$') { $payload += [pscustomobject]@{ code = 'SAIQ'; value = '192.0.2.2' } }
                    break
                }
                '/grid/accounts$' { $payload = @([pscustomobject]@{ id = 'account-1' }); break }
                '/grid/accounts/account-1/usage' { throw 'account usage denied' }
                '/grid/traffic-classes/policies$' { $payload = @([pscustomobject]@{ id = 'policy-1' }); break }
                '/grid/traffic-classes/policies/policy-1$' { throw 'traffic details denied' }
                '/private/gateway-configs$' { $payload = @([pscustomobject]@{ id = 'endpoint-1' }); break }
                '/private/gateway-configs/endpoint-1/server-config$' { throw 'server config denied' }
                '/grid/metric-query\?' {
                    $query = [uri]::UnescapeDataString(([uri]$Uri).Query.Substring('?query='.Length))
                    if ($query -eq 'sum(storagegrid_storage_utilization_total_space_bytes)') { throw 'metric lookup denied' }
                    $value = if ($query -match 'available_space') { '6000' }
                        elseif ($query -match 'usable_space') { '7000' }
                        elseif ($query -match 'data_bytes') { '3000' }
                        elseif ($query -match 'metadata_allowed') { '1000' }
                        elseif ($query -match 'metadata_bytes') { '100' }
                        else { '10000' }
                    $payload = [pscustomobject]@{ result = @(
                        [pscustomobject]@{
                            metric = [pscustomobject]@{ instance = 'node-1'; site_name = 'Site One'; BundleDisplayVersion = '11.90'; CFW = '08.90' }
                            value = @(1, $value)
                        }
                    ) }
                    break
                }
            }
            return [pscustomobject]@{ apiVersion = '4'; data = $payload }
        }
        Mock Invoke-RestMethod -ModuleName AsBuilt.Collector.ESeries {
            if ($Uri -like '*192.0.2.1*') { throw 'controller A unavailable' }
            if ($Uri -like '*192.0.2.3*') { throw 'appliance unavailable' }
            if ($Credential.UserName -ne 'mapped-user') { throw 'credential map was not used' }
            if ($Uri -match '/storage-systems$') {
                return [pscustomobject]@{ id = 'appliance-ssid'; name = 'embedded-array' }
            }
            return @()
        }
        $credential = [pscredential]::new('grid-user', (ConvertTo-SecureString 'grid-secret-marker' -AsPlainText -Force))
        $santricityCredential = [pscredential]::new('shared-user', (ConvertTo-SecureString 'santricity-secret-marker' -AsPlainText -Force))
        $map = @{ 'appliance-1' = [pscredential]::new('mapped-user', (ConvertTo-SecureString 'mapped-secret-marker' -AsPlainText -Force)) }
        $mapPath = Join-Path $TestDrive 'auth-map.clixml'
        $map | Export-Clixml -LiteralPath $mapPath
        $script = Join-Path $package 'collect_storagegrid.ps1'
        $output = Join-Path $TestDrive 'storagegrid-output'
        & $script -Target 'https://example.invalid:443/api/v4' -Credential $credential -OutputDir $output -CollectSantricityAppliances -SantricityCredential $santricityCredential -SantricityAuthMapPath $mapPath -NonInteractive

        $gridJson = (Get-ChildItem -LiteralPath $output -Filter '*.json').FullName
        $grid = Get-Content -LiteralPath $gridJson -Raw | ConvertFrom-Json
        $grid.collection_metadata.platform | Should Be 'StorageGRID'
        $grid.collection_metadata.api_url | Should Be 'https://example.invalid'
        $grid.collection_metadata.santricity_collection_status | Should Be 'Partial'
        @($grid.collection_metadata.rest_query_failures).Count | Should Be 5
        ($grid.collection_metadata.rest_query_failures.msg -join ',') | Should Match 'metric lookup denied'
        ($grid.collection_metadata.rest_query_failures.msg -join ',') | Should Match 'attribute lookup denied'
        @($grid.storagegrid_facts.sg_santricity_appliance_candidates).Count | Should Be 2
        $grid.storagegrid_facts.sg_capacity_metrics.grid.objectTotalBytes | Should Be 10000
        $grid.storagegrid_facts.sg_capacity_metrics.nodes[0].objectTotalBytes | Should Be 10000
        $results = @($grid.storagegrid_facts.sg_santricity_appliance_collection)
        $results.Count | Should Be 2
        $results[0].Status | Should Be 'Succeeded'
        $results[0].SuccessfulIp | Should Be '192.0.2.2'
        $results[0].CredentialKey | Should Be 'appliance-1'
        $results[1].Status | Should Be 'Failed'
        $applianceDir = (Get-ChildItem -LiteralPath $output -Directory).FullName
        $applianceJson = Join-Path $applianceDir $results[0].JsonFile
        (Test-Path -LiteralPath $applianceJson) | Should Be $true
        $summary = Get-Content -LiteralPath (Join-Path $applianceDir 'santricity-collection-summary.json') -Raw | ConvertFrom-Json
        @($summary.Results).Count | Should Be 2
        @(Get-ChildItem -LiteralPath $output -Recurse -File | Where-Object Extension -ne '.json').Count | Should Be 0
        foreach ($file in (Get-ChildItem -LiteralPath $output -Recurse -File)) {
            (Get-Content -LiteralPath $file.FullName -Raw) | Should Not Match 'grid-secret-marker|santricity-secret-marker|mapped-secret-marker|token-secret-marker'
        }

        $before = (Get-FileHash -LiteralPath $gridJson).Hash
        $powerShell = (Get-Process -Id $PID).Path
        $reportDir = Join-Path $TestDrive 'grid-report'
        & $powerShell -NoProfile -File (Join-Path $repoRoot 'collect_asbuilt.ps1') -Platform StorageGRID -JsonInputPath $gridJson -OutputDir $reportDir -KeepIntermediateOutputs
        $LASTEXITCODE | Should Be 0
        (Get-FileHash -LiteralPath $gridJson).Hash | Should Be $before
        @(Get-ChildItem -LiteralPath $reportDir -Filter '*.docx').Count | Should Be 1
        $markdown = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $reportDir -Filter '*.md').FullName -Raw
        $markdown | Should Match 'metric lookup denied'
        $markdown | Should Match '11.90'
        & $powerShell -NoProfile -File (Join-Path $repoRoot 'collect_asbuilt.ps1') -Platform ESeries -JsonInputPath $applianceJson -OutputDir (Join-Path $TestDrive 'appliance-report')
        $LASTEXITCODE | Should Be 0

        $skippedDir = Join-Path $TestDrive 'skipped'
        & $script -Target 'example.invalid:443' -Credential $credential -OutputDir $skippedDir -NonInteractive
        $skipped = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $skippedDir -Filter '*.json').FullName -Raw | ConvertFrom-Json
        $skipped.collection_metadata.santricity_collection_status | Should Be 'Skipped'
        @($skipped.storagegrid_facts.sg_santricity_appliance_collection).Count | Should Be 0

        $disabledDir = Join-Path $TestDrive 'disabled'
        & $script -Target 'example.invalid:443' -Credential $credential -OutputDir $disabledDir -CollectSantricityAppliances:$false -NonInteractive
        $disabled = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $disabledDir -Filter '*.json').FullName -Raw | ConvertFrom-Json
        $disabled.collection_metadata.santricity_collection_status | Should Be 'Disabled'
        @($disabled.storagegrid_facts.sg_santricity_appliance_candidates).Count | Should Be 0
        @($disabled.collection_metadata.rest_query_failures).Count | Should Be 4

        $missingDir = Join-Path $TestDrive 'missing-credentials'
        $message = ''
        try { & $script -Target 'example.invalid:443' -Credential $credential -OutputDir $missingDir -CollectSantricityAppliances -NonInteractive }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'SANtricity collection was requested but no credentials are available'
        @(Get-ChildItem -LiteralPath $missingDir -Filter '*.json').Count | Should Be 1

        $message = ''
        try { Invoke-StorageGridCollection -Target 'https://bad-auth.invalid:443' -Credential $credential -NonInteractive }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'StorageGRID authentication failed'
        Assert-MockCalled Read-Host -ModuleName AsBuilt.Collector.StorageGrid -Times 0 -Exactly
    }
}
