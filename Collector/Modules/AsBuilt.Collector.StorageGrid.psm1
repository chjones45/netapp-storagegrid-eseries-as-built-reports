# ChangeLog:
# 2026.12.02.1 - Remove unsafe property-name enumeration to preserve numeric traffic-policy limits under strict mode; normalize empty JSON objects to empty arrays.
# 2026.11.30.1 - Extracted grid configuration, metrics, attributes, and appliance discovery without report code; added target validation, complete endpoint failure metadata, and shared SANtricity credential/failover orchestration.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'AsBuilt.Collector.Common.psm1')

function Resolve-StorageGridCollectionTarget {
    [CmdletBinding()]
    param([string]$Target, [switch]$NonInteractive)

    if ([string]::IsNullOrWhiteSpace($Target)) {
        if ($NonInteractive) { throw 'Target is required in non-interactive mode.' }
        $Target = Read-Host 'Enter the StorageGRID Management API target including its port'
    }
    $Target = $Target.Trim().TrimEnd('/')
    if ($Target -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        $Target = "https://$Target"
    }
    $targetUri = $null
    if (-not [uri]::TryCreate($Target, [System.UriKind]::Absolute, [ref]$targetUri) -or
        -not [string]::IsNullOrWhiteSpace($targetUri.UserInfo)) {
        throw 'StorageGRID target must be a valid URL without embedded credentials. Supply credentials using -Credential.'
    }
    if ($targetUri.Scheme -notin @('http', 'https')) {
        throw 'StorageGRID Management API target must use HTTP or HTTPS.'
    }
    if ($targetUri.AbsolutePath -notmatch '^/(api(?:/.*)?)?$' -or
        -not [string]::IsNullOrWhiteSpace($targetUri.Query) -or
        -not [string]::IsNullOrWhiteSpace($targetUri.Fragment)) {
        throw 'StorageGRID target must be the server root or an /api URL without a query string or fragment.'
    }
    return $targetUri.GetLeftPart([System.UriPartial]::Authority)
}

function Get-StorageGridDiscoveryPropertyValue {
    param(
        [Parameter(Mandatory = $false)]$Object,
        [Parameter(Mandatory = $false)][string]$PropertyName
    )

    if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($PropertyName)) {
        return $null
    }

    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($PropertyName)) {
            return $Object[$PropertyName]
        }
        return $null
    }

    $property = $Object.PSObject.Properties[$PropertyName]
    if ($null -ne $property) {
        return $property.Value
    }

    return $null
}

function Get-StorageGridSantricityCollectionMode {
    param(
        [Parameter(Mandatory = $false)][bool]$CollectSantricityAppliances,
        [Parameter(Mandatory = $false)][bool]$CollectParameterSpecified,
        [Parameter(Mandatory = $false)][bool]$NonInteractive
    )

    $explicitOptOut = $CollectParameterSpecified -and -not $CollectSantricityAppliances
    return [pscustomobject][ordered]@{
        DetectionEnabled = -not $explicitOptOut
        ForcedCollection = $CollectParameterSpecified -and $CollectSantricityAppliances
        PromptAllowed    = -not $NonInteractive
        ExplicitOptOut   = $explicitOptOut
    }
}

function Read-StorageGridSantricityYesNo {
    param(
        [Parameter(Mandatory = $true)][string]$Heading,
        [Parameter(Mandatory = $false)][string[]]$Message = @(),
        [Parameter(Mandatory = $false)][scriptblock]$ChoicePromptCommand
    )

    while ($true) {
        Write-Host ''
        Write-Host '======================================================================' -ForegroundColor DarkCyan
        Write-Host (" {0}" -f $Heading) -ForegroundColor Yellow
        Write-Host '======================================================================' -ForegroundColor DarkCyan
        foreach ($line in @($Message)) {
            if ([string]::IsNullOrWhiteSpace([string]$line)) {
                Write-Host ''
            }
            else {
                Write-Host $line -ForegroundColor White
            }
        }
        Write-Host ''
        Write-Host '[Y] Yes' -ForegroundColor Cyan
        Write-Host '[N] No' -ForegroundColor Cyan
        Write-Host ''
        $answer = if ($null -ne $ChoicePromptCommand) {
            & $ChoicePromptCommand
        }
        else {
            Read-Host 'Enter Y or N'
        }
        $normalizedAnswer = ([string]$answer).Trim().ToUpperInvariant()
        if ($normalizedAnswer -in @('Y', 'N')) {
            Write-Host ''
            return $normalizedAnswer
        }
        Write-Warning "Please enter Y or N. The response '$answer' was not recognized."
    }
}

function Get-StorageGridSantricityApplianceCandidates {
    param(
        [Parameter(Mandatory = $false)]$NetworkTopology,
        [Parameter(Mandatory = $false)]$NodeAttributes,
        [Parameter(Mandatory = $false)]$NodeHealth,
        [Parameter(Mandatory = $false)]$ApplianceStorageMetrics
    )

    $attributeByNodeId = @{}
    $nodesPayload = Get-StorageGridDiscoveryPropertyValue -Object $NodeAttributes -PropertyName 'nodes'
    foreach ($attributeNode in @($nodesPayload)) {
        $nodeId = [string](Get-StorageGridDiscoveryPropertyValue -Object $attributeNode -PropertyName 'nodeId')
        if (-not [string]::IsNullOrWhiteSpace($nodeId)) {
            $attributeByNodeId[$nodeId] = $attributeNode
        }
    }

    $healthByNodeId = @{}
    foreach ($healthNode in @($NodeHealth)) {
        $nodeId = [string](Get-StorageGridDiscoveryPropertyValue -Object $healthNode -PropertyName 'id')
        if (-not [string]::IsNullOrWhiteSpace($nodeId)) {
            $healthByNodeId[$nodeId] = $healthNode
        }
    }

    $storageMetricsByNodeName = @{}
    $metricsPayload = Get-StorageGridDiscoveryPropertyValue -Object $ApplianceStorageMetrics -PropertyName 'nodes'
    foreach ($metricNode in @($metricsPayload)) {
        $nodeName = [string](Get-StorageGridDiscoveryPropertyValue -Object $metricNode -PropertyName 'nodeName')
        if (-not [string]::IsNullOrWhiteSpace($nodeName)) {
            $storageMetricsByNodeName[$nodeName.ToLowerInvariant()] = $metricNode
        }
    }

    $gridNodesPayload = Get-StorageGridDiscoveryPropertyValue -Object $NetworkTopology -PropertyName 'gridNodes'
    $gridNodesArray = @($gridNodesPayload)
    $candidates = @()

    foreach ($topologyNode in $gridNodesArray) {
        $nodeConfig = Get-StorageGridDiscoveryPropertyValue -Object $topologyNode -PropertyName 'nodeConfig'
        if ($null -eq $nodeConfig) { continue }
        if ([string](Get-StorageGridDiscoveryPropertyValue -Object $nodeConfig -PropertyName 'platform') -ne 'SGA') { continue }

        $nodeId = [string](Get-StorageGridDiscoveryPropertyValue -Object $nodeConfig -PropertyName 'nodeId')
        $nodeName = [string](Get-StorageGridDiscoveryPropertyValue -Object $nodeConfig -PropertyName 'hostname')
        if ([string]::IsNullOrWhiteSpace($nodeId) -or [string]::IsNullOrWhiteSpace($nodeName)) { continue }
        if (-not $attributeByNodeId.ContainsKey($nodeId)) { continue }

        $attributeNode = $attributeByNodeId[$nodeId]
        $candidateIps = @()
        foreach ($propertyName in @('controllerAIp', 'controllerBIp')) {
            $ipText = [string](Get-StorageGridDiscoveryPropertyValue -Object $attributeNode -PropertyName $propertyName)
            $parsedIp = $null
            if ([System.Net.IPAddress]::TryParse($ipText, [ref]$parsedIp) -and -not $candidateIps.Contains($ipText)) {
                $candidateIps += $ipText
            }
        }
        if ($candidateIps.Count -eq 0) { continue }

        $healthNode = if ($healthByNodeId.ContainsKey($nodeId)) { $healthByNodeId[$nodeId] } else { $null }
        $metricNode = if ($storageMetricsByNodeName.ContainsKey($nodeName.ToLowerInvariant())) { $storageMetricsByNodeName[$nodeName.ToLowerInvariant()] } else { $null }
        $siteName = [string](Get-StorageGridDiscoveryPropertyValue -Object $healthNode -PropertyName 'siteName')
        if ([string]::IsNullOrWhiteSpace($siteName)) { $siteName = [string](Get-StorageGridDiscoveryPropertyValue -Object $attributeNode -PropertyName 'siteName') }
        if ([string]::IsNullOrWhiteSpace($siteName)) { $siteName = 'N/A' }

        $santricityVersion = [string](Get-StorageGridDiscoveryPropertyValue -Object $metricNode -PropertyName 'santricityVersion')
        if ([string]::IsNullOrWhiteSpace($santricityVersion)) { $santricityVersion = 'N/A' }
        $storageSerial = [string](Get-StorageGridDiscoveryPropertyValue -Object $metricNode -PropertyName 'storageSerialNumber')
        if ([string]::IsNullOrWhiteSpace($storageSerial)) { $storageSerial = 'N/A' }

        $candidates += [pscustomobject][ordered]@{
            NodeId            = $nodeId
            NodeName          = $nodeName
            SiteName          = $siteName
            NodeType          = [string](Get-StorageGridDiscoveryPropertyValue -Object $nodeConfig -PropertyName 'nodeType')
            Platform          = 'SGA'
            HasEseries        = Get-StorageGridDiscoveryPropertyValue -Object $nodeConfig -PropertyName 'hasEseries'
            ApplianceModel    = [string](Get-StorageGridDiscoveryPropertyValue -Object $attributeNode -PropertyName 'applianceModel')
            ControllerName    = [string](Get-StorageGridDiscoveryPropertyValue -Object $attributeNode -PropertyName 'controllerName')
            CandidateIps      = [object[]]$candidateIps
            StorageSerial     = $storageSerial
            SantricityVersion = $santricityVersion
            Eligible          = $true
        }
    }

    return ,@($candidates | Sort-Object SiteName, NodeName)
}

function Invoke-StorageGridSantricityCandidates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object[]]$Candidates,
        [System.Management.Automation.PSCredential]$SharedCredential,
        [hashtable]$CredentialMap,
        [switch]$ValidateCerts = $true,
        [Parameter(Mandatory = $true)][scriptblock]$CollectorCommand,
        [hashtable]$CollectorParameters = @{}
    )

    $results = @()
    foreach ($candidate in $Candidates) {
        $credential = $SharedCredential
        $credentialKey = $null
        foreach ($key in @($candidate.NodeName) + @($candidate.CandidateIps)) {
            if ($null -ne $CredentialMap -and $CredentialMap.ContainsKey([string]$key)) {
                $credential = $CredentialMap[[string]$key]
                $credentialKey = [string]$key
                break
            }
        }

        $result = [ordered]@{
            NodeName = [string]$candidate.NodeName
            CandidateIps = [object[]]@($candidate.CandidateIps)
            SuccessfulIp = $null
            Status = 'Failed'
            Error = $null
            CredentialKey = $credentialKey
            JsonFile = $null
        }
        if ($null -eq $credential) {
            $result.Error = 'No SANtricity credential was supplied.'
            Write-Warning "SANtricity collection skipped for $($candidate.NodeName): $($result.Error)"
            $results += [pscustomobject]$result
            continue
        }
        foreach ($ip in @($candidate.CandidateIps)) {
            try {
                Write-Host "Collecting SANtricity data for $($candidate.NodeName) via $ip ..."
                $invokeParameters = @{}
                foreach ($key in $CollectorParameters.Keys) {
                    $invokeParameters[$key] = $CollectorParameters[$key]
                }
                $invokeParameters.Target = [string]$ip
                $invokeParameters.Credential = $credential
                $invokeParameters.ReportPrefix = [string]$candidate.NodeName
                $invokeParameters.ValidateCerts = $ValidateCerts.IsPresent
                $outputPath = & $CollectorCommand @invokeParameters
                if ($outputPath -is [string]) {
                    $result.JsonFile = [IO.Path]::GetFileName($outputPath)
                }
                $result.SuccessfulIp = [string]$ip
                $result.Status = 'Succeeded'
                $result.Error = $null
                break
            }
            catch {
                $result.Error = $_.Exception.Message
                Write-Warning "SANtricity collection failed for $($candidate.NodeName) via $ip`: $($result.Error)"
            }
        }
        $results += [pscustomobject]$result
    }
    return ,@($results)
}

function Resolve-StorageGridSantricityCredentials {
    param(
        [Parameter(Mandatory = $true)][object[]]$Candidates,
        [Parameter(Mandatory = $false)][System.Management.Automation.PSCredential]$SharedCredential,
        [Parameter(Mandatory = $false)][hashtable]$CredentialMap,
        [Parameter(Mandatory = $false)][switch]$NonInteractive,
        [Parameter(Mandatory = $false)][scriptblock]$ChoicePromptCommand,
        [Parameter(Mandatory = $false)][scriptblock]$CredentialPromptCommand
    )

    if ($null -ne $CredentialMap -or $null -ne $SharedCredential) {
        return [pscustomobject]@{
            SharedCredential = $SharedCredential
            CredentialMap    = $CredentialMap
        }
    }
    if ($NonInteractive) {
        return [pscustomobject]@{
            SharedCredential = $null
            CredentialMap    = $null
        }
    }

    $choice = Read-StorageGridSantricityYesNo -Heading 'SANTRICITY CREDENTIALS' -Message @(
        ("{0} appliances will be collected." -f @($Candidates).Count)
        ''
        'Use one SANtricity credential for all appliances?'
        ''
        'Y uses one shared credential; N prompts separately for each appliance.'
    ) -ChoicePromptCommand $ChoicePromptCommand
    if ($choice -eq 'Y') {
        $credential = if ($null -ne $CredentialPromptCommand) {
            & $CredentialPromptCommand 'all appliances'
        }
        else {
            Read-AsBuiltCredential -Message 'Enter shared SANtricity credentials for all detected appliances'
        }
        return [pscustomobject]@{
            SharedCredential = $credential
            CredentialMap    = $null
        }
    }

    $perApplianceMap = @{}
    $candidateIndex = 0
    $candidateCount = @($Candidates).Count
    foreach ($candidate in @($Candidates)) {
        $candidateIndex++
        Write-Host ''
        Write-Host '======================================================================' -ForegroundColor DarkCyan
        Write-Host (" SANTRICITY CREDENTIALS [{0} of {1}]" -f $candidateIndex, $candidateCount) -ForegroundColor Yellow
        Write-Host '======================================================================' -ForegroundColor DarkCyan
        Write-Host ''
        Write-Host ("Enter credentials for {0}" -f $candidate.NodeName) -ForegroundColor White
        $credential = if ($null -ne $CredentialPromptCommand) {
            & $CredentialPromptCommand ([string]$candidate.NodeName)
        }
        else {
            Read-AsBuiltCredential -Message ("Enter SANtricity credentials for {0}" -f $candidate.NodeName)
        }
        if ($null -ne $credential) {
            $perApplianceMap[[string]$candidate.NodeName] = $credential
        }
    }

    return [pscustomobject]@{
        SharedCredential = $null
        CredentialMap    = $perApplianceMap
    }
}

function Set-TlsPolicy {
    param([Parameter(Mandatory = $true)][bool]$ValidateCertificates)

    $protocols = [Net.SecurityProtocolType]::Tls12
    try {
        $protocols = $protocols -bor [Net.SecurityProtocolType]::Tls11
    }
    catch {
    }
    try {
        $protocols = $protocols -bor [Net.SecurityProtocolType]::Tls
    }
    catch {
    }

    [Net.ServicePointManager]::SecurityProtocol = $protocols
    [System.Net.ServicePointManager]::Expect100Continue = $false
    $script:UsePowerShell7SkipCertificateCheck = (
        -not $ValidateCertificates -and
        $PSVersionTable.PSVersion.Major -ge 6 -and
        (Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipCertificateCheck')
    )

    if (-not ("TrustAllCertsCallback" -as [type])) {
        Add-Type -TypeDefinition @"
using System.Net;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;

public static class TrustAllCertsCallback
{
    public static readonly RemoteCertificateValidationCallback Callback =
        delegate(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors sslPolicyErrors)
        {
            return true;
        };
}
"@
    }

    if (-not $ValidateCertificates) {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = [TrustAllCertsCallback]::Callback
    }
    else {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $null
    }
}

function Set-ProxyPolicy {
    param([Parameter(Mandatory = $true)][bool]$UseProxy)

    if (-not $UseProxy) {
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
    }
}

function Get-ExceptionMessageChain {
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)

    $messages = New-Object System.Collections.Generic.List[string]
    $cursor = $Exception
    while ($null -ne $cursor) {
        if (-not [string]::IsNullOrWhiteSpace($cursor.Message)) {
            $messages.Add($cursor.Message)
        }
        $cursor = $cursor.InnerException
    }

    if ($messages.Count -eq 0) {
        return "Unknown request failure"
    }

    return ($messages -join " | ")
}

function Get-PropertyValue {
    param(
        [Parameter(Mandatory = $false)]$Object,
        [Parameter(Mandatory = $false)][string]$PropertyName
    )

    if ($null -eq $Object) {
        return $null
    }

    # Defensive: avoid interactive prompts if a caller forgets -PropertyName.
    if ([string]::IsNullOrWhiteSpace($PropertyName)) {
        return $null
    }

    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($PropertyName)) {
            return $Object[$PropertyName]
        }

        if ($Object -is [hashtable] -and $Object.ContainsKey($PropertyName)) {
            return $Object[$PropertyName]
        }

        return $null
    }

    $prop = $Object.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        return $prop.Value
    }

    return $null
}

function ConvertTo-NormalizedApiPayload {
    param([Parameter(Mandatory = $false)]$Payload)

    if ($null -eq $Payload) {
        return @{}
    }

    # StorageGRID API v4 wraps all responses in { "data": ... , "apiVersion": ... }
    # Use PSObject.Properties directly to avoid PS5.1 unrolling empty arrays through Get-PropertyValue
    $apiVersionProp = $Payload.PSObject.Properties["apiVersion"]
    if ($null -ne $apiVersionProp) {
        $dataProp = $Payload.PSObject.Properties["data"]
        if ($null -ne $dataProp) {
            # Comma operator prevents PS5.1 from unrolling an empty array return to $null
            if ($dataProp.Value -is [array]) { return ,$dataProp.Value }
            return $dataProp.Value
        }
        return $null
    }

    $valueProperty = Get-PropertyValue -Object $Payload -PropertyName "value"
    $countProperty = Get-PropertyValue -Object $Payload -PropertyName "Count"
    if ($null -ne $valueProperty -and $null -ne $countProperty -and -not ($Payload -is [string])) {
        return $valueProperty
    }

    return $Payload
}

function Convert-ToArrayPayload {
    param([Parameter(Mandatory = $false)]$Payload)

    # Comma operator on all array returns prevents PS5.1 from producing AutomationNull for empty arrays
    if ($null -eq $Payload) {
        return ,@()
    }

    if ($Payload -is [array]) {
        return ,$Payload
    }

    if (
        $Payload -is [System.Collections.IEnumerable] -and
        -not ($Payload -is [string]) -and
        -not ($Payload -is [hashtable]) -and
        -not ($Payload -is [pscustomobject])
    ) {
        $items = @($Payload)
        return ,$items
    }

    if ($Payload -is [hashtable]) {
        if ((@($Payload.GetEnumerator())).Count -eq 0) {
            return ,@()
        }
        return ,([object[]]@($Payload))
    }

    if ($Payload -is [pscustomobject] -and @($Payload.PSObject.Properties).Count -eq 0) {
        return ,@()
    }

    return ,([object[]]@($Payload))
}

function Get-ResponseData {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Responses,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $false)][switch]$AsArray
    )

    if (-not $Responses.ContainsKey($Key) -or $null -eq $Responses[$Key]) {
        if ($AsArray) {
            return ,@()
        }
        return @{}
    }

    $data = $Responses[$Key].Data
    if ($AsArray) {
        $normalized = Convert-ToArrayPayload -Payload $data
        return ,$normalized
    }

    if ($null -eq $data) {
        return @{}
    }

    return $data
}

function Get-StorageGridToken {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential]$Credential
    )

    $plainPassword = [System.Net.NetworkCredential]::new("", $Credential.Password).Password
    $body = @{
        username    = $Credential.UserName
        password    = $plainPassword
        cookie      = $false
        csrfToken   = $false
    } | ConvertTo-Json

    $invokeParams = @{
        Uri         = "$BaseUrl/api/v4/authorize"
        Method      = "POST"
        Body        = $body
        ContentType = "application/json"
        Headers     = @{ Accept = "application/json" }
        ErrorAction = "Stop"
    }
    if ($script:UsePowerShell7SkipCertificateCheck) {
        $invokeParams.SkipCertificateCheck = $true
    }

    try {
        $response = Invoke-RestMethod @invokeParams
        $token = Get-PropertyValue -Object $response -PropertyName "data"
        if ([string]::IsNullOrWhiteSpace([string]$token)) {
            throw "Authorization response did not contain a token in the 'data' field."
        }
        return [string]$token
    }
    catch {
        $errorMessage = Get-ExceptionMessageChain -Exception $_.Exception
        if ($errorMessage -match '(?i)(certificate|trust relationship|SSL/TLS secure channel)') {
            $errorMessage += ' To bypass certificate verification for this collection, explicitly pass -ValidateCerts:$false. This disables TLS certificate validation and is not recommended outside a trusted network.'
        }
        throw "StorageGRID authentication failed: $errorMessage"
    }
}

function Get-FirstItem {
    param([Parameter(Mandatory = $false)]$Value)

    if ($null -eq $Value) {
        return $null
    }

    if ($Value -is [array]) {
        if ($Value.Count -gt 0) {
            return $Value[0]
        }
        return $null
    }

    return $Value
}

function Invoke-StorageGridApi {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$Endpoint,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $false)][string]$AcceptHeader = "application/json"
    )

    $url = "$BaseUrl/api/v4$Endpoint"
    $invokeParams = @{
        Uri         = $url
        Method      = "GET"
        Headers     = @{
            Accept        = $AcceptHeader
            Authorization = "Bearer $BearerToken"
        }
        ErrorAction = "Stop"
    }
    if ($script:UsePowerShell7SkipCertificateCheck) {
        $invokeParams.SkipCertificateCheck = $true
    }

    try {
        $response = Invoke-RestMethod @invokeParams
        $normalizedPayload = ConvertTo-NormalizedApiPayload -Payload $response
        return [pscustomobject]@{
            Endpoint = $Endpoint
            Failed   = $false
            Status   = 200
            Data     = $normalizedPayload
            Message  = ""
        }
    }
    catch {
        $status = "N/A"
        $exceptionType = $_.Exception.GetType().FullName
        try {
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $status = [int]$_.Exception.Response.StatusCode
            }
        }
        catch {
            $status = "N/A"
        }

        $failedResponse = [pscustomobject]@{
            Endpoint = $Endpoint
            Failed   = $true
            Status   = $status
            Data     = @{}
            Message  = "Type=$exceptionType; " + (Get-ExceptionMessageChain -Exception $_.Exception)
        }
        $collectionFailures.Add([pscustomobject]@{
            endpoint = $failedResponse.Endpoint
            status = $failedResponse.Status
            msg = $failedResponse.Message
        })
        return $failedResponse
    }
}

function Invoke-StorageGridMetricQuery {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $true)][string]$Query
    )

    $encodedQuery = [System.Uri]::EscapeDataString($Query)
    return Invoke-StorageGridApi -BaseUrl $BaseUrl -Endpoint "/grid/metric-query?query=$encodedQuery" -BearerToken $BearerToken
}

function Convert-StorageGridMetricSampleValue {
    param([Parameter(Mandatory = $false)]$Sample)

    $sampleParts = @($Sample)
    if ($sampleParts.Count -lt 2) {
        return $null
    }

    $parsedValue = 0.0
    $rawValue = [string]$sampleParts[1]
    if ([double]::TryParse($rawValue, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedValue)) {
        return [double]$parsedValue
    }

    if ([double]::TryParse($rawValue, [ref]$parsedValue)) {
        return [double]$parsedValue
    }

    return $null
}

function Convert-ToNullableDouble {
    param([Parameter(Mandatory = $false)]$Value)

    $candidate = Get-FirstItem -Value $Value
    if ($null -eq $candidate) {
        return $null
    }

    $parsedValue = 0.0
    $rawValue = [string]$candidate
    if ([double]::TryParse($rawValue, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedValue)) {
        return [double]$parsedValue
    }

    if ([double]::TryParse($rawValue, [ref]$parsedValue)) {
        return [double]$parsedValue
    }

    return $null
}

function Convert-ToFlatObjectArray {
    param([Parameter(Mandatory = $false)]$Value)

    if ($null -eq $Value) {
        return ,@()
    }

    $items = @($Value)
    if ($items.Count -eq 1 -and $items[0] -is [array]) {
        return ,@($items[0])
    }

    return ,$items
}

function Get-StorageGridMetricQueryRows {
    param(
        [Parameter(Mandatory = $true)]$QueryResponse,
        [Parameter(Mandatory = $false)][string]$LabelName
    )

    $rows = @()
    if ($null -eq $QueryResponse -or $QueryResponse.Failed) {
        return ,$rows
    }

    $seriesList = Convert-ToArrayPayload -Payload (Get-PropertyValue -Object $QueryResponse.Data -PropertyName "result")
    foreach ($series in @($seriesList)) {
        $value = Convert-StorageGridMetricSampleValue -Sample (Get-PropertyValue -Object $series -PropertyName "value")
        if ($null -eq $value) {
            continue
        }

        $metricData = Get-PropertyValue -Object $series -PropertyName "metric"
        $labelValue = if ([string]::IsNullOrWhiteSpace($LabelName)) {
            "grid"
        }
        else {
            [string](Get-PropertyValue -Object $metricData -PropertyName $LabelName)
        }

        if ([string]::IsNullOrWhiteSpace($labelValue)) {
            continue
        }

        $rows += [pscustomobject]@{
            Label = [string]$labelValue
            Value = [double]$value
        }
    }

    return ,$rows
}

function Get-StorageGridMetricAggregateValue {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $true)][string]$MetricName
    )

    $response = Invoke-StorageGridMetricQuery -BaseUrl $BaseUrl -BearerToken $BearerToken -Query ("sum({0})" -f $MetricName)
    $rows = Get-StorageGridMetricQueryRows -QueryResponse $response
    if (@($rows).Count -eq 0) {
        return $null
    }

    return [double]$rows[0].Value
}

function Find-StorageGridMetricGroupingLabel {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $true)][string[]]$MetricNames,
        [Parameter(Mandatory = $true)][string[]]$LabelCandidates
    )

    foreach ($labelCandidate in $LabelCandidates) {
        foreach ($metricName in $MetricNames) {
            $response = Invoke-StorageGridMetricQuery -BaseUrl $BaseUrl -BearerToken $BearerToken -Query ("sum by ({0})({1})" -f $labelCandidate, $metricName)
            $rows = Get-StorageGridMetricQueryRows -QueryResponse $response -LabelName $labelCandidate
            if (@($rows).Count -gt 0) {
                return [string]$labelCandidate
            }
        }
    }

    return $null
}

function Get-StorageGridMetricGroupedValues {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $true)][string]$MetricName,
        [Parameter(Mandatory = $true)][string]$GroupLabel
    )

    $response = Invoke-StorageGridMetricQuery -BaseUrl $BaseUrl -BearerToken $BearerToken -Query ("sum by ({0})({1})" -f $GroupLabel, $MetricName)
    return Get-StorageGridMetricQueryRows -QueryResponse $response -LabelName $GroupLabel
}

function Get-StorageGridMetricSeriesRows {
    param(
        [Parameter(Mandatory = $true)]$QueryResponse
    )

    $rows = @()
    if ($null -eq $QueryResponse -or $QueryResponse.Failed) {
        return ,$rows
    }

    $seriesList = Convert-ToArrayPayload -Payload (Get-PropertyValue -Object $QueryResponse.Data -PropertyName "result")
    foreach ($series in @($seriesList)) {
        $value = Convert-StorageGridMetricSampleValue -Sample (Get-PropertyValue -Object $series -PropertyName "value")
        if ($null -eq $value) {
            continue
        }

        $metricData = Get-PropertyValue -Object $series -PropertyName "metric"
        $labels = @{}
        if ($metricData -is [System.Collections.IDictionary]) {
            foreach ($metricKey in $metricData.Keys) {
                $labels[[string]$metricKey] = [string]$metricData[$metricKey]
            }
        }
        else {
            foreach ($prop in @($metricData.PSObject.Properties)) {
                $labels[[string]$prop.Name] = [string]$prop.Value
            }
        }

        $rows += [pscustomobject]@{
            Labels = $labels
            Value  = [double]$value
        }
    }

    return ,$rows
}

function Get-StorageGridMetricLabelText {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Labels,
        [Parameter(Mandatory = $true)][string[]]$Candidates
    )

    foreach ($candidate in $Candidates) {
        if ($Labels.ContainsKey($candidate)) {
            $text = [string]$Labels[$candidate]
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                return $text
            }
        }
    }

    return ""
}

function Get-StorageGridApplianceStorageMetrics {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $false)][object[]]$NodeHealth = @()
    )

    $metricNames = [ordered]@{
        firmware = "storagegrid_appliance_storage_controller_firmware_version"
        nvsram   = "storagegrid_appliance_storage_controller_nvsram_version"
        sensor   = "storagegrid_appliance_storage_controller_hardware_sensor"
    }

    $rowsByNode = @{}
    foreach ($metricKey in $metricNames.Keys) {
        $metricName = [string]$metricNames[$metricKey]
        $response = Invoke-StorageGridMetricQuery -BaseUrl $BaseUrl -BearerToken $BearerToken -Query $metricName
        $seriesRows = Get-StorageGridMetricSeriesRows -QueryResponse $response
        foreach ($seriesRow in @($seriesRows)) {
            $labels = [hashtable](Get-PropertyValue -Object $seriesRow -PropertyName "Labels")
            if ($null -eq $labels) { continue }

            $instanceLabel = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("instance", "node", "node_id")
            if ([string]::IsNullOrWhiteSpace($instanceLabel)) { continue }

            $nodeInfo = Resolve-StorageGridNodeMetricLabel -LabelValue $instanceLabel -NodeHealth $NodeHealth
            $rowKey = [string]$nodeInfo.NodeName
            if ([string]::IsNullOrWhiteSpace($rowKey)) {
                $rowKey = [string]$instanceLabel
            }

            if (-not $rowsByNode.ContainsKey($rowKey)) {
                $rowsByNode[$rowKey] = [ordered]@{
                    nodeName            = [string]$nodeInfo.NodeName
                    siteName            = [string]$nodeInfo.SiteName
                    metricLabel         = [string]$nodeInfo.LabelValue
                    santricityVersion   = ""
                    santricityFirmware  = ""
                    nvsramVersion       = ""
                    storageSerialNumber = ""
                    sgaModel            = ""
                }
            }

            $target = $rowsByNode[$rowKey]
            if ([string]::IsNullOrWhiteSpace([string]$target.nodeName)) {
                $target.nodeName = [string]$nodeInfo.NodeName
            }
            if ([string]::IsNullOrWhiteSpace([string]$target.siteName)) {
                $target.siteName = [string]$nodeInfo.SiteName
            }

            if ($metricKey -eq "firmware") {
                $firmwareText = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("CFW", "firmware_version", "controller_firmware_version", "firmware", "version")
                if (-not [string]::IsNullOrWhiteSpace($firmwareText)) {
                    $target.santricityFirmware = $firmwareText
                }

                $santricityText = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("BundleDisplayVersion", "santricity_version", "santricity", "os_version", "version")
                if (-not [string]::IsNullOrWhiteSpace($santricityText)) {
                    $target.santricityVersion = $santricityText
                }
            }
            elseif ($metricKey -eq "nvsram") {
                $nvsramText = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("NVSRAM", "nvsram_version", "version")
                if (-not [string]::IsNullOrWhiteSpace($nvsramText)) {
                    $target.nvsramVersion = $nvsramText
                }
            }
            elseif ($metricKey -eq "sensor") {
                $serialText = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("chassis_serial_number", "serial_number", "serial", "controller_serial_number", "model_serial")
                if (-not [string]::IsNullOrWhiteSpace($serialText)) {
                    $target.storageSerialNumber = $serialText
                }

                $modelText = Get-StorageGridMetricLabelText -Labels $labels -Candidates @("appliance_model", "model", "product", "controller_model")
                if (-not [string]::IsNullOrWhiteSpace($modelText)) {
                    $target.sgaModel = $modelText
                }
            }
        }
    }

    $rows = @()
    foreach ($nodeKey in @($rowsByNode.Keys | Sort-Object)) {
        $entry = $rowsByNode[$nodeKey]
        $rows += [pscustomobject][ordered]@{
            nodeName            = if ([string]::IsNullOrWhiteSpace([string]$entry.nodeName)) { [string]$nodeKey } else { [string]$entry.nodeName }
            siteName            = if ([string]::IsNullOrWhiteSpace([string]$entry.siteName)) { "N/A" } else { [string]$entry.siteName }
            metricLabel         = [string]$entry.metricLabel
            santricityVersion   = [string]$entry.santricityVersion
            santricityFirmware  = [string]$entry.santricityFirmware
            nvsramVersion       = [string]$entry.nvsramVersion
            storageSerialNumber = [string]$entry.storageSerialNumber
            sgaModel            = [string]$entry.sgaModel
        }
    }

    return [pscustomobject][ordered]@{
        available   = [bool]($rows.Count -gt 0)
        metricNames = [pscustomobject]$metricNames
        nodes       = [object[]]@($rows)
    }
}

function Get-StorageGridNodeAttributeDetails {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $false)]$ServiceIdsData,
        [Parameter(Mandatory = $false)]$NetworkTopologyData,
        [Parameter(Mandatory = $false)][object[]]$NodeHealth = @()
    )

    $attributeCodes = @("CNSN", "CBMC", "SAMD", "DDSZ", "DDTP", "RDMD", "SFSN", "SFID", "SANM", "SAIP", "SAIQ")
    $attributeQuery = [System.Uri]::EscapeDataString(($attributeCodes -join ","))

    # Restrict attribute lookups to appliance nodes (Platform == "SGA") when topology data is available.
    $applianceNodeIds = New-Object System.Collections.Generic.HashSet[string]
    if ($null -ne $NetworkTopologyData) {
        $gridNodesRaw = Convert-ToArrayPayload -Payload (Get-PropertyValue -Object $NetworkTopologyData -PropertyName "gridNodes")
        foreach ($gridNode in @($gridNodesRaw)) {
            $cfg = Get-PropertyValue -Object $gridNode -PropertyName "nodeConfig"
            if ($null -eq $cfg) { continue }
            if (([string](Get-PropertyValue -Object $cfg -PropertyName "platform")) -eq "SGA") {
                $cfgNodeId = [string](Get-PropertyValue -Object $cfg -PropertyName "nodeId")
                if (-not [string]::IsNullOrWhiteSpace($cfgNodeId)) {
                    [void]$applianceNodeIds.Add($cfgNodeId)
                }
            }
        }
        Write-Verbose "[NodeAttr] Found $($applianceNodeIds.Count) SGA appliance nodes in topology"
    }

    $ssmIdByNodeId = @{}
    if ($null -ne $ServiceIdsData) {
        Write-Verbose "[NodeAttr] Processing service IDs ..."
        $serviceEntries = @()
        if ($ServiceIdsData -is [System.Collections.IDictionary]) {
            foreach ($key in $ServiceIdsData.Keys) {
                $serviceEntries += [pscustomobject]@{ NodeId = [string]$key; NodeEntry = $ServiceIdsData[$key] }
            }
        }
        else {
            foreach ($prop in @($ServiceIdsData.PSObject.Properties)) {
                $serviceEntries += [pscustomobject]@{ NodeId = [string]$prop.Name; NodeEntry = $prop.Value }
            }
        }
        Write-Verbose "[NodeAttr] Found $($serviceEntries.Count) service entries total"

        foreach ($serviceEntry in $serviceEntries) {
            if ($applianceNodeIds.Count -gt 0 -and -not $applianceNodeIds.Contains($serviceEntry.NodeId)) {
                continue
            }

            $services = Convert-ToArrayPayload -Payload (Get-PropertyValue -Object $serviceEntry.NodeEntry -PropertyName "services")
            foreach ($service in @($services)) {
                if (([string](Get-PropertyValue -Object $service -PropertyName "name")) -ne "SSM") { continue }
                $ssmId = [string](Get-PropertyValue -Object $service -PropertyName "id")
                if (-not [string]::IsNullOrWhiteSpace($ssmId)) {
                    $ssmIdByNodeId[$serviceEntry.NodeId] = $ssmId
                    Write-Verbose "[NodeAttr] Found SSM service for node $($serviceEntry.NodeId): $ssmId"
                }
                break
            }
        }
        Write-Verbose "[NodeAttr] Total SSM nodes to query: $($ssmIdByNodeId.Count)"
    }

    $nodeRows = @()
    foreach ($nodeId in @($ssmIdByNodeId.Keys | Sort-Object)) {
        $ssmId = $ssmIdByNodeId[$nodeId]
        $nodeInfo = Resolve-StorageGridNodeMetricLabel -LabelValue $nodeId -NodeHealth $NodeHealth

        Write-Verbose "Querying /private/attributes/$attributeQuery/node/$ssmId ..."
        $response = Invoke-StorageGridApi -BaseUrl $BaseUrl -Endpoint "/private/attributes/$attributeQuery/node/$ssmId" -BearerToken $BearerToken

        $dataType = if ($null -eq $response.Data) { "<null>" } else { $response.Data.GetType().FullName }
        Write-Verbose "[NodeAttr] Response Failed: $($response.Failed), Data type: $dataType, Data is null: $($null -eq $response.Data)"

        $computeSerial = "N/A"
        $bmcIp = "N/A"
        $applianceModel = "N/A"
        $driveSize = "N/A"
        $driveType = "N/A"
        $raidMode = "N/A"
        $controllerName = "N/A"
        $controllerAIp = "N/A"
        $controllerBIp = "N/A"
        $shelfSerials = @()
        $shelfIds = @()

        if (-not $response.Failed) {
            $attributeItems = Convert-ToArrayPayload -Payload $response.Data
            Write-Verbose "[NodeAttr]   Attribute items count: $(@($attributeItems).Count)"
            foreach ($attributeItem in @($attributeItems)) {
                $code = [string](Get-PropertyValue -Object $attributeItem -PropertyName "code")
                $value = [string](Get-PropertyValue -Object $attributeItem -PropertyName "value")
                if ([string]::IsNullOrWhiteSpace($value)) { continue }
                switch ($code) {
                    "CNSN" { $computeSerial = $value }
                    "CBMC" { $bmcIp = $value }
                    "SAMD" { $applianceModel = $value }
                    "DDSZ" { $driveSize = $value }
                    "DDTP" { $driveType = $value }
                    "RDMD" { $raidMode = $value }
                    "SFSN" { $shelfSerials += $value }
                    "SFID" { $shelfIds += $value }
                    "SANM" { $controllerName = $value }
                    "SAIP" { $controllerAIp = $value }
                    "SAIQ" { $controllerBIp = $value }
                }
            }
            Write-Verbose "[NodeAttr]   Collected: model=$applianceModel, controllerAIp=$controllerAIp, controllerBIp=$controllerBIp"
        }
        else {
            Write-Verbose "[NodeAttr]   Response failed: $($response.Message)"
        }

        $nodeRows += [pscustomobject][ordered]@{
            nodeId         = [string]$nodeId
            nodeName       = [string]$nodeInfo.NodeName
            siteName       = [string]$nodeInfo.SiteName
            computeSerial  = $computeSerial
            bmcIp          = $bmcIp
            applianceModel = $applianceModel
            driveSize      = $driveSize
            driveType      = $driveType
            raidMode       = $raidMode
            controllerName = $controllerName
            controllerAIp  = $controllerAIp
            controllerBIp  = $controllerBIp
            shelfSerials   = [object[]]@($shelfSerials)
            shelfIds       = [object[]]@($shelfIds)
        }
    }
    Write-Verbose "[NodeAttr] Total rows collected: $($nodeRows.Count)"

    return [pscustomobject][ordered]@{
        available      = [bool]($nodeRows.Count -gt 0)
        attributeCodes = $attributeCodes
        nodes          = [object[]]@($nodeRows)
    }
}

function New-StorageGridCapacityRecord {
    param([Parameter(Mandatory = $true)][hashtable]$MetricValues)

    $overallTotalBytes = $MetricValues["overallTotalBytes"]
    $overallAvailableBytes = $MetricValues["overallAvailableBytes"]
    $objectUsedBytes = $MetricValues["objectUsedBytes"]
    $objectUsableBytes = $MetricValues["objectTotalBytes"]
    $metadataUsedBytes = $MetricValues["metadataUsedBytes"]
    $metadataAllowedBytes = $MetricValues["metadataAllowedBytes"]

    $overallUsedBytes = if ($null -ne $overallTotalBytes -and $null -ne $overallAvailableBytes) {
        [math]::Max(0.0, ([double]$overallTotalBytes - [double]$overallAvailableBytes))
    }
    else {
        $null
    }

    $overallUsedPct = if ($null -ne $overallUsedBytes -and $null -ne $overallTotalBytes -and [double]$overallTotalBytes -gt 0) {
        [math]::Round((100.0 * [double]$overallUsedBytes / [double]$overallTotalBytes), 2)
    }
    else {
        $null
    }

    $objectTotalBytes = if ($null -ne $objectUsableBytes -and $null -ne $objectUsedBytes) {
        [math]::Max(0.0, ([double]$objectUsableBytes + [double]$objectUsedBytes))
    }
    elseif ($null -ne $objectUsableBytes) {
        [double]$objectUsableBytes
    }
    else {
        $null
    }

    $objectAvailableBytes = if ($null -ne $objectUsableBytes) {
        [math]::Max(0.0, [double]$objectUsableBytes)
    }
    elseif ($null -ne $objectTotalBytes -and $null -ne $objectUsedBytes) {
        [math]::Max(0.0, ([double]$objectTotalBytes - [double]$objectUsedBytes))
    }
    else {
        $null
    }

    $objectUsedPct = if ($null -ne $objectUsedBytes -and $null -ne $objectTotalBytes -and [double]$objectTotalBytes -gt 0) {
        [math]::Round((100.0 * [double]$objectUsedBytes / [double]$objectTotalBytes), 2)
    }
    else {
        $null
    }

    $metadataAvailableBytes = if ($null -ne $metadataAllowedBytes -and $null -ne $metadataUsedBytes) {
        [math]::Max(0.0, ([double]$metadataAllowedBytes - [double]$metadataUsedBytes))
    }
    else {
        $null
    }

    $metadataUsedPct = if ($null -ne $metadataUsedBytes -and $null -ne $metadataAllowedBytes -and [double]$metadataAllowedBytes -gt 0) {
        [math]::Round((100.0 * [double]$metadataUsedBytes / [double]$metadataAllowedBytes), 2)
    }
    else {
        $null
    }

    return [pscustomobject][ordered]@{
        overallTotalBytes      = $overallTotalBytes
        overallUsedBytes       = $overallUsedBytes
        overallAvailableBytes  = $overallAvailableBytes
        overallUsedPct         = $overallUsedPct
        objectTotalBytes       = $objectTotalBytes
        objectUsedBytes        = $objectUsedBytes
        objectAvailableBytes   = $objectAvailableBytes
        objectUsedPct          = $objectUsedPct
        metadataAllowedBytes   = $metadataAllowedBytes
        metadataUsedBytes      = $metadataUsedBytes
        metadataAvailableBytes = $metadataAvailableBytes
        metadataUsedPct        = $metadataUsedPct
    }
}

function Test-StorageGridObjectCapacityRecordValidity {
    param([Parameter(Mandatory = $false)]$Record)

    if ($null -eq $Record) {
        return $false
    }

    $objectTotalBytes = Get-PropertyValue -Object $Record -PropertyName "objectTotalBytes"
    $objectUsedBytes = Get-PropertyValue -Object $Record -PropertyName "objectUsedBytes"
    $objectUsedPct = Get-PropertyValue -Object $Record -PropertyName "objectUsedPct"

    if ($null -eq $objectTotalBytes -or $null -eq $objectUsedBytes) {
        return $false
    }

    if ([double]$objectUsedBytes -gt [double]$objectTotalBytes) {
        return $false
    }

    if ($null -ne $objectUsedPct -and [double]$objectUsedPct -gt 100.0) {
        return $false
    }

    return $true
}

function Repair-StorageGridNodeObjectCapacityRecord {
    param([Parameter(Mandatory = $true)]$Record)

    if (Test-StorageGridObjectCapacityRecordValidity -Record $Record) {
        return $Record
    }

    $fallbackTotalBytes = Get-PropertyValue -Object $Record -PropertyName "overallTotalBytes"
    $fallbackUsedBytes = Get-PropertyValue -Object $Record -PropertyName "objectUsedBytes"
    if ($null -eq $fallbackTotalBytes -or $null -eq $fallbackUsedBytes -or [double]$fallbackTotalBytes -lt [double]$fallbackUsedBytes -or [double]$fallbackTotalBytes -le 0) {
        return $Record
    }

    $fallbackAvailableBytes = [math]::Max(0.0, ([double]$fallbackTotalBytes - [double]$fallbackUsedBytes))
    $fallbackUsedPct = [math]::Round((100.0 * [double]$fallbackUsedBytes / [double]$fallbackTotalBytes), 2)

    return [pscustomobject][ordered]@{
        name                   = Get-PropertyValue -Object $Record -PropertyName "name"
        siteName               = Get-PropertyValue -Object $Record -PropertyName "siteName"
        labelValue             = Get-PropertyValue -Object $Record -PropertyName "labelValue"
        overallTotalBytes      = Get-PropertyValue -Object $Record -PropertyName "overallTotalBytes"
        overallUsedBytes       = Get-PropertyValue -Object $Record -PropertyName "overallUsedBytes"
        overallAvailableBytes  = Get-PropertyValue -Object $Record -PropertyName "overallAvailableBytes"
        overallUsedPct         = Get-PropertyValue -Object $Record -PropertyName "overallUsedPct"
        objectTotalBytes       = $fallbackTotalBytes
        objectUsedBytes        = $fallbackUsedBytes
        objectAvailableBytes   = $fallbackAvailableBytes
        objectUsedPct          = $fallbackUsedPct
        metadataAllowedBytes   = Get-PropertyValue -Object $Record -PropertyName "metadataAllowedBytes"
        metadataUsedBytes      = Get-PropertyValue -Object $Record -PropertyName "metadataUsedBytes"
        metadataAvailableBytes = Get-PropertyValue -Object $Record -PropertyName "metadataAvailableBytes"
        metadataUsedPct        = Get-PropertyValue -Object $Record -PropertyName "metadataUsedPct"
        objectFallbackSource   = "overallTotalBytes"
    }
}

function Resolve-StorageGridNodeMetricLabel {
    param(
        [Parameter(Mandatory = $true)][string]$LabelValue,
        [Parameter(Mandatory = $false)][object[]]$NodeHealth = @()
    )

    $hostCandidate = [string]$LabelValue
    if ($hostCandidate.Contains(':')) {
        $hostCandidate = $hostCandidate.Split(':')[0]
    }

    foreach ($node in @($NodeHealth)) {
        $nodeName = [string](Get-PropertyValue -Object $node -PropertyName "name")
        $nodeId = [string](Get-PropertyValue -Object $node -PropertyName "id")
        if ($nodeName -eq $LabelValue -or $nodeName -eq $hostCandidate -or $nodeId -eq $LabelValue) {
            return [pscustomobject]@{
                NodeName = $nodeName
                SiteName = [string](Get-PropertyValue -Object $node -PropertyName "siteName")
                LabelValue = [string]$LabelValue
            }
        }
    }

    return [pscustomobject]@{
        NodeName = $hostCandidate
        SiteName = "N/A"
        LabelValue = [string]$LabelValue
    }
}

function Merge-StorageGridCapacityMetricRows {
    param(
        [Parameter(Mandatory = $true)][hashtable]$MetricDefinitions,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][string]$GroupLabel,
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $false)][object[]]$NodeHealth = @()
    )

    $rowMap = @{}
    foreach ($metricKey in $MetricDefinitions.Keys) {
        $metricName = [string]$MetricDefinitions[$metricKey]
        $groupRows = Get-StorageGridMetricGroupedValues -BaseUrl $BaseUrl -BearerToken $BearerToken -MetricName $metricName -GroupLabel $GroupLabel
        foreach ($groupRow in @($groupRows)) {
            $labelValue = [string]$groupRow.Label
            if ([string]::IsNullOrWhiteSpace($labelValue)) {
                continue
            }

            if (-not $rowMap.ContainsKey($labelValue)) {
                $rowMap[$labelValue] = @{}
            }

            $rowMap[$labelValue][$metricKey] = [double]$groupRow.Value
        }
    }

    $mergedRows = @()
    foreach ($labelValue in @($rowMap.Keys | Sort-Object)) {
        $derived = New-StorageGridCapacityRecord -MetricValues $rowMap[$labelValue]
        if ($Scope -eq "node") {
            $nodeInfo = Resolve-StorageGridNodeMetricLabel -LabelValue $labelValue -NodeHealth $NodeHealth
            $nodeRecord = [pscustomobject][ordered]@{
                name                   = [string]$nodeInfo.NodeName
                siteName               = [string]$nodeInfo.SiteName
                labelValue             = [string]$nodeInfo.LabelValue
                overallTotalBytes      = Get-PropertyValue -Object $derived -PropertyName "overallTotalBytes"
                overallUsedBytes       = Get-PropertyValue -Object $derived -PropertyName "overallUsedBytes"
                overallAvailableBytes  = Get-PropertyValue -Object $derived -PropertyName "overallAvailableBytes"
                overallUsedPct         = Get-PropertyValue -Object $derived -PropertyName "overallUsedPct"
                objectTotalBytes       = Get-PropertyValue -Object $derived -PropertyName "objectTotalBytes"
                objectUsedBytes        = Get-PropertyValue -Object $derived -PropertyName "objectUsedBytes"
                objectAvailableBytes   = Get-PropertyValue -Object $derived -PropertyName "objectAvailableBytes"
                objectUsedPct          = Get-PropertyValue -Object $derived -PropertyName "objectUsedPct"
                metadataAllowedBytes   = Get-PropertyValue -Object $derived -PropertyName "metadataAllowedBytes"
                metadataUsedBytes      = Get-PropertyValue -Object $derived -PropertyName "metadataUsedBytes"
                metadataAvailableBytes = Get-PropertyValue -Object $derived -PropertyName "metadataAvailableBytes"
                metadataUsedPct        = Get-PropertyValue -Object $derived -PropertyName "metadataUsedPct"
            }
            $mergedRows += Repair-StorageGridNodeObjectCapacityRecord -Record $nodeRecord
            continue
        }

        $mergedRows += [pscustomobject][ordered]@{
            name                   = [string]$labelValue
            labelValue             = [string]$labelValue
            overallTotalBytes      = Get-PropertyValue -Object $derived -PropertyName "overallTotalBytes"
            overallUsedBytes       = Get-PropertyValue -Object $derived -PropertyName "overallUsedBytes"
            overallAvailableBytes  = Get-PropertyValue -Object $derived -PropertyName "overallAvailableBytes"
            overallUsedPct         = Get-PropertyValue -Object $derived -PropertyName "overallUsedPct"
            objectTotalBytes       = Get-PropertyValue -Object $derived -PropertyName "objectTotalBytes"
            objectUsedBytes        = Get-PropertyValue -Object $derived -PropertyName "objectUsedBytes"
            objectAvailableBytes   = Get-PropertyValue -Object $derived -PropertyName "objectAvailableBytes"
            objectUsedPct          = Get-PropertyValue -Object $derived -PropertyName "objectUsedPct"
            metadataAllowedBytes   = Get-PropertyValue -Object $derived -PropertyName "metadataAllowedBytes"
            metadataUsedBytes      = Get-PropertyValue -Object $derived -PropertyName "metadataUsedBytes"
            metadataAvailableBytes = Get-PropertyValue -Object $derived -PropertyName "metadataAvailableBytes"
            metadataUsedPct        = Get-PropertyValue -Object $derived -PropertyName "metadataUsedPct"
        }
    }

    return ,$mergedRows
}

function Get-StorageGridCapacitySummary {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$BearerToken,
        [Parameter(Mandatory = $false)][object[]]$NodeHealth = @()
    )

    $metricDefinitions = [ordered]@{
        overallTotalBytes     = "storagegrid_storage_utilization_total_space_bytes"
        overallAvailableBytes = "storagegrid_storage_volume_available_space"
        objectUsedBytes       = "storagegrid_storage_utilization_data_bytes"
        objectTotalBytes      = "storagegrid_storage_utilization_usable_space_bytes"
        metadataUsedBytes     = "storagegrid_storage_utilization_metadata_bytes"
        metadataAllowedBytes  = "storagegrid_storage_utilization_metadata_allowed_bytes"
    }

    $gridMetricValues = @{}
    foreach ($metricKey in $metricDefinitions.Keys) {
        $gridMetricValues[$metricKey] = Get-StorageGridMetricAggregateValue -BaseUrl $BaseUrl -BearerToken $BearerToken -MetricName ([string]$metricDefinitions[$metricKey])
    }

    $siteLabel = Find-StorageGridMetricGroupingLabel -BaseUrl $BaseUrl -BearerToken $BearerToken -MetricNames @($metricDefinitions.Values) -LabelCandidates @("site_name", "site_id")
    $nodeLabel = Find-StorageGridMetricGroupingLabel -BaseUrl $BaseUrl -BearerToken $BearerToken -MetricNames @($metricDefinitions.Values) -LabelCandidates @("instance", "node", "node_id")

    $siteRows = @()
    if (-not [string]::IsNullOrWhiteSpace($siteLabel)) {
        $siteRows = Merge-StorageGridCapacityMetricRows -MetricDefinitions $metricDefinitions -Scope "site" -GroupLabel $siteLabel -BaseUrl $BaseUrl -BearerToken $BearerToken
    }

    $nodeRows = @()
    if (-not [string]::IsNullOrWhiteSpace($nodeLabel)) {
        $nodeRows = Merge-StorageGridCapacityMetricRows -MetricDefinitions $metricDefinitions -Scope "node" -GroupLabel $nodeLabel -BaseUrl $BaseUrl -BearerToken $BearerToken -NodeHealth $NodeHealth
    }

    $gridRecord = New-StorageGridCapacityRecord -MetricValues $gridMetricValues
    $hasCapacityData = $false
    foreach ($propertyName in @("overallTotalBytes", "objectTotalBytes", "metadataAllowedBytes")) {
        if ($null -ne (Get-PropertyValue -Object $gridRecord -PropertyName $propertyName)) {
            $hasCapacityData = $true
            break
        }
    }

    return [pscustomobject][ordered]@{
        available = [bool]$hasCapacityData
        siteLabel = [string]$siteLabel
        nodeLabel = [string]$nodeLabel
        metricNames = [pscustomobject]$metricDefinitions
        grid = $gridRecord
        sites = [object[]]@($siteRows)
        nodes = [object[]]@($nodeRows)
    }
}

function Invoke-StorageGridCollection {
    [CmdletBinding()]
    param(
        [string]$Target,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$ValidateCerts = $true,
        [switch]$NonInteractive,
        [bool]$DetectSantricityAppliances = $true
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ScriptVersion = '2026.11.30.1'
    $Target = Resolve-StorageGridCollectionTarget -Target $Target -NonInteractive:$NonInteractive
    if ($null -eq $Credential) {
        if ($NonInteractive) { throw 'Credential is required in non-interactive mode.' }
        $Credential = Read-AsBuiltCredential -Message 'Enter StorageGRID Management API credentials'
    }
    # Nested API helpers append failures to the list owned by this collection.
    $collectionFailures = New-Object 'System.Collections.Generic.List[object]'
    $iso8601 = (Get-Date).ToUniversalTime().ToString('o')
    $santricityDetectionEnabled = $DetectSantricityAppliances
Set-TlsPolicy -ValidateCertificates $ValidateCerts.IsPresent
Set-ProxyPolicy -UseProxy $false
$apiUrl = $Target

    Write-Host "Authenticating to StorageGRID Management API ..."
    $bearerToken = Get-StorageGridToken -BaseUrl $apiUrl -Credential $Credential

    # --- Endpoint map ---
$endpointMap = @(
    # --- Public API endpoints ---
    @{ Key = "product_version";           Endpoint = "/grid/config/product-version" },
    @{ Key = "grid_health";               Endpoint = "/grid/health" },
    @{ Key = "node_health";               Endpoint = "/grid/node-health" },
    @{ Key = "service_ids";               Endpoint = "/grid/service-ids" },
    @{ Key = "grid_regions";              Endpoint = "/grid/regions" },
    @{ Key = "grid_networks";             Endpoint = "/grid/grid-networks" },
    @{ Key = "dns_servers";               Endpoint = "/grid/dns-servers" },
    @{ Key = "ntp_servers";               Endpoint = "/grid/ntp-servers" },
    @{ Key = "browser_timeout";           Endpoint = "/grid/browser-inactivity-timeout" },
    @{ Key = "grid_license";              Endpoint = "/grid/license" },
    @{ Key = "identity_source";           Endpoint = "/grid/identity-source" },
    @{ Key = "grid_groups";               Endpoint = "/grid/groups" },
    @{ Key = "grid_users";                Endpoint = "/grid/users" },
    @{ Key = "audit_config";              Endpoint = "/grid/audit" },
    @{ Key = "alert_receivers";           Endpoint = "/grid/alert-receivers" },
    @{ Key = "alert_rules";               Endpoint = "/grid/alert-rules" },
    @{ Key = "alert_silences";            Endpoint = "/grid/alert-silences" },
    @{ Key = "snmp";                      Endpoint = "/grid/snmp" },
    @{ Key = "compliance_global";         Endpoint = "/grid/compliance-global" },
    @{ Key = "storage_watermarks";        Endpoint = "/grid/storage-watermarks" },
    @{ Key = "management_certificate";    Endpoint = "/grid/management-certificate" },
    @{ Key = "internal_ca_cert";          Endpoint = "/grid/internal-ca-certificate" },
    @{ Key = "client_certificates";       Endpoint = "/grid/client-certificates" },
    @{ Key = "untrusted_client_network";  Endpoint = "/grid/untrusted-client-network" },
    @{ Key = "domain_names";              Endpoint = "/grid/domain-names" },
    @{ Key = "management_cors";           Endpoint = "/grid/management-cross-origin-request" },
    @{ Key = "traffic_policies";          Endpoint = "/grid/traffic-classes/policies" },
    @{ Key = "ilm_rules";                 Endpoint = "/grid/ilm-rules?include=compliance" },
    @{ Key = "ilm_policies";              Endpoint = "/grid/ilm-policies" },
    @{ Key = "ilm_policy_tags";           Endpoint = "/grid/ilm-policy-tags" },
    @{ Key = "ec_profiles";               Endpoint = "/grid/ec-profiles" },
    @{ Key = "ec_schemes";                Endpoint = "/grid/schemes" },
    @{ Key = "grid_accounts";             Endpoint = "/grid/accounts" },
    @{ Key = "mav_configuration";         Endpoint = "/grid/mav-configuration" },
    @{ Key = "mav_requests";              Endpoint = "/grid/mav-requests?my-request=false" },
    @{ Key = "mav_requests_history";      Endpoint = "/grid/mav-requests-history?my-request=false" },

    # --- Private API endpoints ---
    @{ Key = "grid_config";               Endpoint = "/private/grid-config" },
    @{ Key = "autosupport";               Endpoint = "/private/autosupport" },
    @{ Key = "audit_destinations";        Endpoint = "/private/audit-destinations" },
    @{ Key = "ha_groups";                 Endpoint = "/private/ha-groups" },
    @{ Key = "gateway_configs";           Endpoint = "/private/gateway-configs" },
    @{ Key = "vlan_interfaces";           Endpoint = "/private/vlan-interfaces" },
    @{ Key = "ilm_pools";                 Endpoint = "/private/ilm-pools?expand=storage-nodes" },
    @{ Key = "ilm_grades";                Endpoint = "/private/ilm-grades" },
    @{ Key = "ilm_grade_site";            Endpoint = "/private/ilm-grade-site" },
    @{ Key = "cloud_storage_pools";       Endpoint = "/private/cloud-storage-pools" },
    @{ Key = "kmip_clusters";             Endpoint = "/private/kmip-clusters" },
    @{ Key = "storage_proxy";             Endpoint = "/private/storage-proxy" },
    @{ Key = "admin_proxy";               Endpoint = "/private/admin-proxy" },
    @{ Key = "sso";                       Endpoint = "/private/single-sign-on" },
    @{ Key = "ciphers";                   Endpoint = "/private/ciphers" },
    @{ Key = "bmc";                       Endpoint = "/private/bmc" },
    @{ Key = "external_load_balancers";   Endpoint = "/private/external-load-balancers" },
    @{ Key = "firewall_blocked_ports";    Endpoint = "/private/firewall-blocked-ports" },
    @{ Key = "firewall_external_ports";   Endpoint = "/private/firewall-external-ports" },
    @{ Key = "firewall_privileged_ips";   Endpoint = "/private/firewall-privileged-ips" },
    @{ Key = "grid_federation";           Endpoint = "/private/grid-federation-connections" },
    @{ Key = "network_topology";          Endpoint = "/private/network-topology" }
)

$responses = @{}

foreach ($entry in $endpointMap) {
    Write-Host "Querying $($entry.Endpoint) ..."
    $responses[$entry.Key] = Invoke-StorageGridApi -BaseUrl $apiUrl -Endpoint $entry.Endpoint -BearerToken $bearerToken
}

# --- Per-account usage ---
$accountUsageList = @()
$accountsData = $responses["grid_accounts"]
if (-not $accountsData.Failed -and $accountsData.Data -is [array]) {
    foreach ($account in $accountsData.Data) {
        $accountId = Get-PropertyValue -Object $account -PropertyName "id"
        if ([string]::IsNullOrWhiteSpace([string]$accountId)) { continue }
        Write-Host "Querying /grid/accounts/$accountId/usage ..."
        $usageResp = Invoke-StorageGridApi -BaseUrl $apiUrl -Endpoint "/grid/accounts/$accountId/usage?includeBucketDetail=true" -BearerToken $bearerToken
        if (-not $usageResp.Failed) {
            $usageData = $usageResp.Data
            if ($null -ne $usageData) {
                $usageData | Add-Member -NotePropertyName "__accountId" -NotePropertyValue ([string]$accountId) -Force -ErrorAction SilentlyContinue
                $accountUsageList += $usageData
            }
        }
    }
}
$responses["grid_account_usage"] = [pscustomobject]@{
    Endpoint = "/grid/accounts/*/usage"
    Failed   = $false
    Status   = 200
    Data     = $accountUsageList
    Message  = ""
}

# --- Per-traffic-policy details ---
$trafficPolicyDetails = @()
$trafficPoliciesData = $responses["traffic_policies"]
if (-not $trafficPoliciesData.Failed -and $trafficPoliciesData.Data -is [array]) {
    foreach ($policy in $trafficPoliciesData.Data) {
        $policyId = Get-PropertyValue -Object $policy -PropertyName "id"
        if ([string]::IsNullOrWhiteSpace([string]$policyId)) { continue }
        Write-Host "Querying /grid/traffic-classes/policies/$policyId ..."
        $policyResp = Invoke-StorageGridApi -BaseUrl $apiUrl -Endpoint "/grid/traffic-classes/policies/$policyId" -BearerToken $bearerToken
        if (-not $policyResp.Failed -and $null -ne $policyResp.Data) {
            $trafficPolicyDetails += $policyResp.Data
        }
    }
}
$responses["traffic_policy_details"] = [pscustomobject]@{
    Endpoint = "/grid/traffic-classes/policies/*"
    Failed   = $false
    Status   = 200
    Data     = $trafficPolicyDetails
    Message  = ""
}

# --- Per-LB-endpoint server configs ---
$lbServerConfigs = @()
$gatewayConfigsData = $responses["gateway_configs"]
if (-not $gatewayConfigsData.Failed -and $gatewayConfigsData.Data -is [array]) {
    foreach ($ep in $gatewayConfigsData.Data) {
        $epId = Get-PropertyValue -Object $ep -PropertyName "id"
        if ([string]::IsNullOrWhiteSpace([string]$epId)) { continue }
        Write-Host "Querying /private/gateway-configs/$epId/server-config ..."
        $scResp = Invoke-StorageGridApi -BaseUrl $apiUrl -Endpoint "/private/gateway-configs/$epId/server-config" -BearerToken $bearerToken
        if (-not $scResp.Failed -and $null -ne $scResp.Data) {
            $scData = $scResp.Data
            $scData | Add-Member -NotePropertyName "__endpointId" -NotePropertyValue ([string]$epId) -Force -ErrorAction SilentlyContinue
            $lbServerConfigs += $scData
        }
    }
}
$responses["lb_server_configs"] = [pscustomobject]@{
    Endpoint = "/private/gateway-configs/*/server-config"
    Failed   = $false
    Status   = 200
    Data     = $lbServerConfigs
    Message  = ""
}

$nodeHealthData = $responses["node_health"]
$capacityMetrics = Get-StorageGridCapacitySummary -BaseUrl $apiUrl -BearerToken $bearerToken -NodeHealth (Convert-ToArrayPayload -Payload $nodeHealthData.Data)
$applianceStorageMetrics = [pscustomobject]@{ available = $false; nodes = [object[]]@() }
$nodeAttributeDetails = [pscustomobject]@{ available = $false; nodes = [object[]]@() }
$santricityApplianceCandidates = @()
if ($santricityDetectionEnabled) {
    $applianceStorageMetrics = Get-StorageGridApplianceStorageMetrics -BaseUrl $apiUrl -BearerToken $bearerToken -NodeHealth (Convert-ToArrayPayload -Payload $nodeHealthData.Data)
    # Must run before the array-conversion loop below mutates responses["service_ids"].Data
    $nodeAttributeDetails = Get-StorageGridNodeAttributeDetails -BaseUrl $apiUrl -BearerToken $bearerToken -ServiceIdsData $responses["service_ids"].Data -NetworkTopologyData $responses["network_topology"].Data -NodeHealth (Convert-ToArrayPayload -Payload $nodeHealthData.Data)
    $santricityApplianceCandidates = Get-StorageGridSantricityApplianceCandidates -NetworkTopology $responses["network_topology"].Data -NodeAttributes $nodeAttributeDetails -NodeHealth (Convert-ToArrayPayload -Payload $nodeHealthData.Data) -ApplianceStorageMetrics $applianceStorageMetrics
}
$santricityCollectionResults = @()
if ($santricityApplianceCandidates.Count -gt 0) {
    Write-Host "Discovered SANtricity-capable appliances:"
    foreach ($candidate in $santricityApplianceCandidates) {
        Write-Host ("  {0} ({1}): {2}" -f $candidate.NodeName, $candidate.ApplianceModel, ($candidate.CandidateIps -join ', '))
    }
}
# Keys whose Data payloads are arrays that may need Convert-ToArrayPayload
$arrayPayloadKeys = @(
    "grid_regions",
    "grid_networks",
    "dns_servers",
    "ntp_servers",
    "node_health",
    "service_ids",
    "grid_groups",
    "grid_users",
    "alert_receivers",
    "alert_rules",
    "alert_silences",
    "client_certificates",
    "traffic_policies",
    "ilm_rules",
    "ilm_policies",
    "ilm_policy_tags",
    "ec_profiles",
    "ec_schemes",
    "grid_accounts",
    "ha_groups",
    "gateway_configs",
    "vlan_interfaces",
    "ilm_pools",
    "ilm_grades",
    "ilm_grade_site",
    "cloud_storage_pools",
    "kmip_clusters",
    "external_load_balancers",
    "firewall_blocked_ports",
    "domain_names",
    "grid_federation",
    "mav_requests",
    "mav_requests_history"
)

foreach ($arrayKey in $arrayPayloadKeys) {
    if ($responses.ContainsKey($arrayKey)) {
        $responses[$arrayKey].Data = Convert-ToArrayPayload -Payload $responses[$arrayKey].Data
    }
}

$asbuiltExport = [ordered]@{
    changed           = $false
    failed            = $false
    msg               = "REST-collected data"
    storagegrid_facts = [ordered]@{
        sg_product_version          = Get-ResponseData -Responses $responses -Key "product_version"
        sg_grid_config              = Get-ResponseData -Responses $responses -Key "grid_config"
        sg_grid_health              = Get-ResponseData -Responses $responses -Key "grid_health"
        sg_node_health              = Get-ResponseData -Responses $responses -Key "node_health"          -AsArray
        sg_service_ids              = Get-ResponseData -Responses $responses -Key "service_ids"          -AsArray
        sg_network_topology         = Get-ResponseData -Responses $responses -Key "network_topology"
        sg_grid_regions             = Get-ResponseData -Responses $responses -Key "grid_regions"         -AsArray
        sg_grid_networks            = Get-ResponseData -Responses $responses -Key "grid_networks"          -AsArray
        sg_dns_servers              = Get-ResponseData -Responses $responses -Key "dns_servers"            -AsArray
        sg_ntp_servers              = Get-ResponseData -Responses $responses -Key "ntp_servers"            -AsArray
        sg_browser_timeout          = Get-ResponseData -Responses $responses -Key "browser_timeout"
        sg_grid_license             = Get-ResponseData -Responses $responses -Key "grid_license"
        sg_capacity_metrics         = $capacityMetrics
        sg_appliance_storage_metrics = $applianceStorageMetrics
        sg_node_attribute_details   = $nodeAttributeDetails
        sg_santricity_appliance_candidates = [object[]]@($santricityApplianceCandidates)
        sg_santricity_appliance_collection = [object[]]@($santricityCollectionResults)
        sg_autosupport              = Get-ResponseData -Responses $responses -Key "autosupport"
        sg_identity_source          = Get-ResponseData -Responses $responses -Key "identity_source"
        sg_grid_groups              = Get-ResponseData -Responses $responses -Key "grid_groups"          -AsArray
        sg_grid_users               = Get-ResponseData -Responses $responses -Key "grid_users"           -AsArray
        sg_audit_config             = Get-ResponseData -Responses $responses -Key "audit_config"
        sg_audit_destinations       = Get-ResponseData -Responses $responses -Key "audit_destinations"
        sg_alert_receivers          = Get-ResponseData -Responses $responses -Key "alert_receivers"      -AsArray
        sg_alert_rules              = Get-ResponseData -Responses $responses -Key "alert_rules"          -AsArray
        sg_alert_silences           = Get-ResponseData -Responses $responses -Key "alert_silences"       -AsArray
        sg_snmp                     = Get-ResponseData -Responses $responses -Key "snmp"
        sg_compliance_global        = Get-ResponseData -Responses $responses -Key "compliance_global"
        sg_storage_watermarks       = Get-ResponseData -Responses $responses -Key "storage_watermarks"
        sg_management_certificate   = Get-ResponseData -Responses $responses -Key "management_certificate"
        sg_internal_ca_cert         = Get-ResponseData -Responses $responses -Key "internal_ca_cert"
        sg_client_certificates      = Get-ResponseData -Responses $responses -Key "client_certificates"  -AsArray
        sg_untrusted_client_network = Get-ResponseData -Responses $responses -Key "untrusted_client_network"
        sg_management_cors         = Get-ResponseData -Responses $responses -Key "management_cors"
        sg_domain_names             = Get-ResponseData -Responses $responses -Key "domain_names"           -AsArray
        sg_ha_groups                = Get-ResponseData -Responses $responses -Key "ha_groups"            -AsArray
        sg_gateway_configs          = Get-ResponseData -Responses $responses -Key "gateway_configs"      -AsArray
        sg_lb_server_configs        = [object[]]@($lbServerConfigs)
        sg_traffic_policies         = Get-ResponseData -Responses $responses -Key "traffic_policies"     -AsArray
        sg_traffic_policy_details   = [object[]]@($trafficPolicyDetails)
        sg_vlan_interfaces          = Get-ResponseData -Responses $responses -Key "vlan_interfaces"      -AsArray
        sg_external_load_balancers  = Get-ResponseData -Responses $responses -Key "external_load_balancers" -AsArray
        sg_firewall_blocked_ports   = Get-ResponseData -Responses $responses -Key "firewall_blocked_ports"  -AsArray
        sg_firewall_external_ports  = Get-ResponseData -Responses $responses -Key "firewall_external_ports"
        sg_firewall_privileged_ips  = Get-ResponseData -Responses $responses -Key "firewall_privileged_ips"
        sg_ilm_rules                = Get-ResponseData -Responses $responses -Key "ilm_rules"            -AsArray
        sg_ilm_policies             = Get-ResponseData -Responses $responses -Key "ilm_policies"         -AsArray
        sg_ilm_policy_tags          = Get-ResponseData -Responses $responses -Key "ilm_policy_tags"      -AsArray
        sg_ec_profiles              = Get-ResponseData -Responses $responses -Key "ec_profiles"          -AsArray
        sg_ec_schemes               = Get-ResponseData -Responses $responses -Key "ec_schemes"           -AsArray
        sg_ilm_pools                = Get-ResponseData -Responses $responses -Key "ilm_pools"            -AsArray
        sg_ilm_grades               = Get-ResponseData -Responses $responses -Key "ilm_grades"           -AsArray
        sg_ilm_grade_site           = Get-ResponseData -Responses $responses -Key "ilm_grade_site"       -AsArray
        sg_cloud_storage_pools      = Get-ResponseData -Responses $responses -Key "cloud_storage_pools"  -AsArray
        sg_kmip_clusters            = Get-ResponseData -Responses $responses -Key "kmip_clusters"        -AsArray
        sg_storage_proxy            = Get-ResponseData -Responses $responses -Key "storage_proxy"
        sg_admin_proxy              = Get-ResponseData -Responses $responses -Key "admin_proxy"
        sg_sso                      = Get-ResponseData -Responses $responses -Key "sso"
        sg_ciphers                  = Get-ResponseData -Responses $responses -Key "ciphers"
        sg_bmc                      = Get-ResponseData -Responses $responses -Key "bmc"
        sg_grid_federation          = Get-ResponseData -Responses $responses -Key "grid_federation"      -AsArray
        sg_grid_accounts            = Get-ResponseData -Responses $responses -Key "grid_accounts"        -AsArray
        sg_grid_account_usage       = [object[]]@($accountUsageList)
        sg_mav_configuration        = Get-ResponseData -Responses $responses -Key "mav_configuration"
        sg_mav_requests             = Get-ResponseData -Responses $responses -Key "mav_requests"          -AsArray
        sg_mav_requests_history     = Get-ResponseData -Responses $responses -Key "mav_requests_history"  -AsArray
    }
}

$restQueryFailures = @($collectionFailures.ToArray())

if ($restQueryFailures.Count -gt 0) {
    Write-Warning "One or more REST endpoint queries failed; exported data may be incomplete."
    $restQueryFailures | Format-Table -AutoSize | Out-String | Write-Host
}
$asbuiltExport['collection_metadata'] = [ordered]@{
    schema_version = 1
    platform = 'StorageGRID'
    collector_version = $ScriptVersion
    collected_at_utc = $iso8601
    api_url = $apiUrl
    rest_query_failures = [object[]]@($restQueryFailures)
}
    return $asbuiltExport
}

function Get-StorageGridCollectionSystemName {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Export)
    $asbuiltExport = $Export
    $gridLicenseObject = Get-PropertyValue -Object $asbuiltExport.storagegrid_facts -PropertyName 'sg_grid_license'
    $reportSystemNameSource = "storagegrid"
    $gridNameRaw = Get-PropertyValue -Object $gridLicenseObject -PropertyName "systemName"
    if ([string]::IsNullOrWhiteSpace([string]$gridNameRaw)) {
        $gridNameRaw = Get-PropertyValue -Object $gridLicenseObject -PropertyName "displayName"
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$gridNameRaw)) {
        $reportSystemNameSource = [string]$gridNameRaw
    }
    return $reportSystemNameSource
}

Export-ModuleMember -Function @(
    'Invoke-StorageGridCollection', 'Get-StorageGridCollectionSystemName',
    'Resolve-StorageGridCollectionTarget', 'Get-PropertyValue', 'Convert-ToArrayPayload', 'Get-FirstItem',
    'Get-StorageGridSantricityCollectionMode', 'Read-StorageGridSantricityYesNo',
    'Invoke-StorageGridSantricityCandidates',
    'Resolve-StorageGridSantricityCredentials', 'Test-StorageGridObjectCapacityRecordValidity',
    'Repair-StorageGridNodeObjectCapacityRecord'
)
