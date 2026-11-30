# ChangeLog:
# 2026.11.30.1 - Extracted E-Series API collection without report code; export schema-versioned metadata and endpoint failures, and require an auto-detected SSID in non-interactive mode.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'AsBuilt.Collector.Common.psm1')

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

    $valueProperty = Get-PropertyValue -Object $Payload -PropertyName "value"
    $countProperty = Get-PropertyValue -Object $Payload -PropertyName "Count"

    if ($null -ne $valueProperty -and $null -ne $countProperty -and -not ($Payload -is [string])) {
        return $valueProperty
    }

    return $Payload
}

function Convert-ToArrayPayload {
    param([Parameter(Mandatory = $false)]$Payload)

    if ($null -eq $Payload) {
        return @()
    }

    if ($Payload -is [array]) {
        return [object[]]$Payload
    }

    if (
        $Payload -is [System.Collections.IEnumerable] -and
        -not ($Payload -is [string]) -and
        -not ($Payload -is [hashtable]) -and
        -not ($Payload -is [pscustomobject])
    ) {
        $items = @($Payload)
        if ($items.Count -eq 0) {
            return @()
        }
        return [object[]]$items
    }

    if ($Payload -is [hashtable]) {
        if ((@($Payload.GetEnumerator())).Count -eq 0) {
            return @()
        }
        return [object[]](,$Payload)
    }

    $propNames = @($Payload.PSObject.Properties.Name)
    if ($propNames.Count -gt 0) {
        return [object[]](,$Payload)
    }

    return [object[]](,$Payload)
}

function Get-ResponseData {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Responses,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $false)][switch]$AsArray
    )

    if (-not $Responses.ContainsKey($Key) -or $null -eq $Responses[$Key]) {
        if ($AsArray) {
            return @()
        }
        return @{}
    }

    $data = $Responses[$Key].Data
    if ($AsArray) {
        $normalized = Convert-ToArrayPayload -Payload $data
        return [object[]]@($normalized)
    }

    if ($null -eq $data) {
        return @{}
    }

    return $data
}

function New-BasicAuthHeader {
    param([Parameter(Mandatory = $true)][System.Management.Automation.PSCredential]$Credential)

    $plainPassword = [System.Net.NetworkCredential]::new("", $Credential.Password).Password
    $pair = "{0}:{1}" -f $Credential.UserName, $plainPassword
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($pair)
    $encoded = [System.Convert]::ToBase64String($bytes)
    return "Basic $encoded"
}

function Invoke-EseriesApi {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$Endpoint,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential]$Credential,
        [Parameter(Mandatory = $true)][string]$AuthorizationHeader,
        [Parameter(Mandatory = $false)][string]$AcceptHeader = "application/json"
    )

    $url = "$BaseUrl$Endpoint"
    $invokeParams = @{
        Uri         = $url
        Method      = "GET"
        Credential  = $Credential
        Headers     = @{
            Accept        = $AcceptHeader
            Authorization = $AuthorizationHeader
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

        $errorMessage = Get-ExceptionMessageChain -Exception $_.Exception
        if ($errorMessage -match '(?i)(certificate|trust relationship|SSL/TLS secure channel)') {
            $errorMessage += ' To bypass certificate verification for this collection, explicitly pass -ValidateCerts:$false. This disables TLS certificate validation and is not recommended outside a trusted network.'
        }

        return [pscustomobject]@{
            Endpoint = $Endpoint
            Failed   = $true
            Status   = $status
            Data     = @{}
            Message  = "Type=$exceptionType; " + $errorMessage
        }
    }
}

function Invoke-ESeriesCollection {
    [CmdletBinding()]
    param(
        [string]$Target,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$ValidateCerts = $true,
        [switch]$NonInteractive
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ScriptVersion = '2026.11.30.1'
    if ([string]::IsNullOrWhiteSpace($Target)) {
        if ($NonInteractive) { throw 'Target is required in non-interactive mode.' }
        $Target = Read-Host 'Enter the E-Series Web Services target including its port'
    }
    if ($null -eq $Credential) {
        if ($NonInteractive) { throw 'Credential is required in non-interactive mode.' }
        $Credential = Read-AsBuiltCredential -Message 'Enter E-Series API credentials'
    }
    $iso8601 = (Get-Date).ToUniversalTime().ToString('o')
 # Default bare host or host:port input to HTTPS; retain an explicit HTTP or HTTPS scheme.
 $Target = $Target.Trim().TrimEnd('/')
 if ($Target -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
     $Target = "https://$Target"
 }
 try {
     $targetUri = [uri]$Target
 }
 catch {
     throw "Invalid E-Series Web Services target: $Target"
 }
 if ($targetUri.Scheme -notin @('http', 'https')) {
     throw "E-Series Web Services target must use HTTP or HTTPS: $Target"
 }
 if (-not [string]::IsNullOrWhiteSpace($targetUri.Query) -or -not [string]::IsNullOrWhiteSpace($targetUri.Fragment)) {
     throw "E-Series Web Services target must not include a query string or fragment: $Target"
 }
 if ($targetUri.AbsolutePath -notin @('/', '/devmgr/v2', '/devmgr/v2/')) {
     throw "E-Series Web Services target must be the server root or /devmgr/v2: $Target"
 }

 $authority = if ($targetUri.HostNameType -eq [System.UriHostNameType]::IPv6) { "[$($targetUri.Host)]" } else { $targetUri.Host }
 $hasExplicitUrlPort = $Target -match '^[a-zA-Z][a-zA-Z0-9+.-]*://(?:\[[^\]]+\]|[^/:]+):\d+(?:/|$)'
 $resolvedPort = if ($hasExplicitUrlPort) { $targetUri.Port } else { 8443 }
 $apiUrl = "{0}://{1}:{2}/devmgr/v2" -f $targetUri.Scheme, $authority, $resolvedPort
 Set-TlsPolicy -ValidateCertificates $ValidateCerts.IsPresent
 Set-ProxyPolicy -UseProxy $false
 $authorizationHeader = New-BasicAuthHeader -Credential $Credential

Write-Host "Querying /storage-systems ..."
$storageSystemsResp = Invoke-EseriesApi -BaseUrl $apiUrl -Endpoint "/storage-systems" -Credential $Credential -AuthorizationHeader $authorizationHeader -AcceptHeader "application/json"

if ($storageSystemsResp.Failed) {
    $statusText = if ($null -ne $storageSystemsResp.Status) { "HTTP $($storageSystemsResp.Status)" } else { "request failure" }
    throw "E-Series storage-system inventory failed ($statusText): $($storageSystemsResp.Message)"
}

$systems = @($storageSystemsResp.Data)
$Ssid = if ($systems.Count -gt 0) { [string](Get-PropertyValue -Object $systems[0] -PropertyName 'id') } else { '' }
if ([string]::IsNullOrWhiteSpace($Ssid)) {
    if ($NonInteractive) { throw 'Could not auto-detect an E-Series SSID in non-interactive mode.' }
    $Ssid = Read-Host "Could not auto-detect SSID. Enter SSID"
    if ([string]::IsNullOrWhiteSpace($Ssid)) { throw 'An E-Series SSID is required.' }
}

$endpointMap = @(
    @{ Key = "storage_pools"; Endpoint = "/storage-systems/$Ssid/storage-pools" },
    @{ Key = "volumes"; Endpoint = "/storage-systems/$Ssid/volumes" },
    @{ Key = "hosts"; Endpoint = "/storage-systems/$Ssid/hosts" },
    @{ Key = "host_types"; Endpoint = "/storage-systems/$Ssid/host-types" },
    @{ Key = "host_groups"; Endpoint = "/storage-systems/$Ssid/host-groups" },
    @{ Key = "snapshot_groups"; Endpoint = "/storage-systems/$Ssid/snapshot-groups" },
    @{ Key = "snapshot_space_utilization"; Endpoint = "/storage-systems/$Ssid/snapshot-groups/repository-utilization" },
    @{ Key = "snapshot_images"; Endpoint = "/storage-systems/$Ssid/snapshot-images" },
    @{ Key = "snapshot_schedules"; Endpoint = "/storage-systems/$Ssid/snapshot-schedules" },
    @{ Key = "snapshot_consistency_groups"; Endpoint = "/storage-systems/$Ssid/consistency-groups" },
    @{ Key = "consistency_group_member_volumes"; Endpoint = "/storage-systems/$Ssid/consistency-groups/member-volumes" },
    @{ Key = "embedded_firmware_versions"; Endpoint = "/firmware/embedded-firmware/$Ssid/versions" },
    @{ Key = "ldap_settings"; Endpoint = "/storage-systems/$Ssid/ldap" },
    @{ Key = "device_alerts"; Endpoint = "/storage-systems/$Ssid/device-alerts" },
    @{ Key = "device_asup"; Endpoint = "/device-asup" },
    @{ Key = "audit_log_config"; Endpoint = "/storage-systems/$Ssid/audit-log/config" },
    @{ Key = "audit_log_syslog_settings"; Endpoint = "/storage-systems/$Ssid/syslog" },
    @{ Key = "snmp_alert_settings"; Endpoint = "/storage-systems/$Ssid/snmp" },
    @{ Key = "hardware_inventory"; Endpoint = "/storage-systems/$Ssid/hardware-inventory" },
    @{ Key = "device_alert_syslog"; Endpoint = "/storage-systems/$Ssid/device-alerts/alert-syslog"; Accept = "application/json" },
    @{ Key = "login_banner"; Endpoint = "/storage-systems/$Ssid/login-banner"; Accept = "*/*" }
)

$responses = @{}
$responses["storage_systems"] = $storageSystemsResp

foreach ($entry in $endpointMap) {
    Write-Host "Querying $($entry.Endpoint) ..."
    $acceptHeader = "application/json"
    if ($entry -is [hashtable] -and $entry.ContainsKey("Accept") -and -not [string]::IsNullOrWhiteSpace([string]$entry["Accept"])) {
        $acceptHeader = [string]$entry["Accept"]
    }
    $responses[$entry.Key] = Invoke-EseriesApi -BaseUrl $apiUrl -Endpoint $entry.Endpoint -Credential $Credential -AuthorizationHeader $authorizationHeader -AcceptHeader $acceptHeader
}

$arrayPayloadKeys = @(
    "storage_pools",
    "volumes",
    "hosts",
    "host_types",
    "host_groups",
    "snapshot_groups",
    "snapshot_space_utilization",
    "snapshot_images",
    "snapshot_schedules",
    "snapshot_consistency_groups",
    "consistency_group_member_volumes",
    "audit_log_syslog_settings"
)

foreach ($arrayKey in $arrayPayloadKeys) {
    if ($responses.ContainsKey($arrayKey)) {
        $responses[$arrayKey].Data = Convert-ToArrayPayload -Payload $responses[$arrayKey].Data
    }
}

$loginBannerRaw = $responses["login_banner"]
$loginBannerMessage = ""
if ($loginBannerRaw.Data -is [string]) {
    $loginBannerMessage = [string]$loginBannerRaw.Data
}
elseif ($loginBannerRaw.Data -is [pscustomobject] -or $loginBannerRaw.Data -is [hashtable]) {
    if ($loginBannerRaw.Data -is [hashtable]) {
        if ($loginBannerRaw.Data.ContainsKey("message") -and -not [string]::IsNullOrWhiteSpace([string]$loginBannerRaw.Data["message"])) {
            $loginBannerMessage = [string]$loginBannerRaw.Data["message"]
        }
        elseif ($loginBannerRaw.Data.ContainsKey("banner") -and -not [string]::IsNullOrWhiteSpace([string]$loginBannerRaw.Data["banner"])) {
            $loginBannerMessage = [string]$loginBannerRaw.Data["banner"]
        }
        elseif ($loginBannerRaw.Data.ContainsKey("text") -and -not [string]::IsNullOrWhiteSpace([string]$loginBannerRaw.Data["text"])) {
            $loginBannerMessage = [string]$loginBannerRaw.Data["text"]
        }
    }
    else {
        $messageProp = $loginBannerRaw.Data.PSObject.Properties["message"]
        $bannerProp = $loginBannerRaw.Data.PSObject.Properties["banner"]
        $textProp = $loginBannerRaw.Data.PSObject.Properties["text"]

        if ($null -ne $messageProp -and -not [string]::IsNullOrWhiteSpace([string]$messageProp.Value)) {
            $loginBannerMessage = [string]$messageProp.Value
        }
        elseif ($null -ne $bannerProp -and -not [string]::IsNullOrWhiteSpace([string]$bannerProp.Value)) {
            $loginBannerMessage = [string]$bannerProp.Value
        }
        elseif ($null -ne $textProp -and -not [string]::IsNullOrWhiteSpace([string]$textProp.Value)) {
            $loginBannerMessage = [string]$textProp.Value
        }
    }
}

$normalizedLoginBanner = [ordered]@{
    status_code  = $loginBannerRaw.Status
    content_type = "application/json"
    enabled      = (-not $loginBannerRaw.Failed) -and -not [string]::IsNullOrWhiteSpace($loginBannerMessage)
    message      = $loginBannerMessage
    raw_json     = $loginBannerRaw.Data
    raw_text     = $loginBannerMessage
}

$asbuiltExport = [ordered]@{
    changed            = $false
    failed             = $false
    msg                = "REST-collected data"
    storage_array_facts = [ordered]@{
        netapp_storage_systems_details                              = Get-ResponseData -Responses $responses -Key "storage_systems"
        netapp_storage_pools_details                                = Get-ResponseData -Responses $responses -Key "storage_pools" -AsArray
        netapp_volumes_details                                      = Get-ResponseData -Responses $responses -Key "volumes" -AsArray
        netapp_hosts_details                                        = Get-ResponseData -Responses $responses -Key "hosts" -AsArray
        netapp_host_types_details                                   = Get-ResponseData -Responses $responses -Key "host_types" -AsArray
        netapp_host_groups_details                                  = Get-ResponseData -Responses $responses -Key "host_groups" -AsArray
        netapp_snapshot_groups_details                              = Get-ResponseData -Responses $responses -Key "snapshot_groups" -AsArray
        netapp_snapshot_space_utilization_details                   = Get-ResponseData -Responses $responses -Key "snapshot_space_utilization" -AsArray
        netapp_snapshot_images_details                              = Get-ResponseData -Responses $responses -Key "snapshot_images" -AsArray
        netapp_snapshot_schedules_details                           = Get-ResponseData -Responses $responses -Key "snapshot_schedules" -AsArray
        netapp_snapshot_consistency_groups_details                  = Get-ResponseData -Responses $responses -Key "snapshot_consistency_groups" -AsArray
        netapp_snapshot_consistency_group_member_volumes_details    = Get-ResponseData -Responses $responses -Key "consistency_group_member_volumes" -AsArray
        netapp_embedded_firmware_versions                           = Get-ResponseData -Responses $responses -Key "embedded_firmware_versions"
        netapp_ldap_settings                                        = Get-ResponseData -Responses $responses -Key "ldap_settings"
        netapp_device_alerts_settings                               = Get-ResponseData -Responses $responses -Key "device_alerts"
        netapp_device_asup_settings                                 = Get-ResponseData -Responses $responses -Key "device_asup"
        netapp_audit_log_config                                     = Get-ResponseData -Responses $responses -Key "audit_log_config"
        netapp_audit_log_syslog_settings                            = Get-ResponseData -Responses $responses -Key "audit_log_syslog_settings" -AsArray
        netapp_snmp_alert_settings                                  = Get-ResponseData -Responses $responses -Key "snmp_alert_settings"
        netapp_hardware_inventory                                   = Get-ResponseData -Responses $responses -Key "hardware_inventory"
        netapp_device_alert_syslog_settings                         = Get-ResponseData -Responses $responses -Key "device_alert_syslog"
        netapp_login_banner_settings                                = $normalizedLoginBanner
    }
}

$arrayFactKeys = @(
    "netapp_storage_pools_details",
    "netapp_volumes_details",
    "netapp_hosts_details",
    "netapp_host_types_details",
    "netapp_host_groups_details",
    "netapp_snapshot_groups_details",
    "netapp_snapshot_space_utilization_details",
    "netapp_snapshot_images_details",
    "netapp_snapshot_schedules_details",
    "netapp_snapshot_consistency_groups_details",
    "netapp_snapshot_consistency_group_member_volumes_details",
    "netapp_audit_log_syslog_settings"
)

foreach ($factKey in $arrayFactKeys) {
    if (-not $asbuiltExport.storage_array_facts.Contains($factKey)) {
        $asbuiltExport.storage_array_facts[$factKey] = [object[]]@()
        continue
    }

    $normalized = Convert-ToArrayPayload -Payload $asbuiltExport.storage_array_facts[$factKey]
    $asbuiltExport.storage_array_facts[$factKey] = [object[]]@($normalized)
}

$restQueryFailures = @()
foreach ($key in $responses.Keys) {
    if ($responses[$key].Failed) {
        $restQueryFailures += [pscustomobject]@{
            endpoint = $responses[$key].Endpoint
            status   = $responses[$key].Status
            msg      = $responses[$key].Message
        }
    }
}

if ($restQueryFailures.Count -gt 0) {
    Write-Warning "One or more REST endpoint queries failed; affected report sections may show N/A."
    $restQueryFailures | Format-Table -AutoSize | Out-String | Write-Host
}
$asbuiltExport['collection_metadata'] = [ordered]@{
    schema_version = 1
    platform = 'ESeries'
    collector_version = $ScriptVersion
    collected_at_utc = $iso8601
    api_url = $apiUrl
    ssid = $Ssid
    rest_query_failures = [object[]]@($restQueryFailures)
}
return $asbuiltExport
}

function Get-ESeriesCollectionSystemName {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Export)
    $asbuiltExport = $Export
$storageSystemObject = Get-PropertyValue -Object $asbuiltExport.storage_array_facts -PropertyName 'netapp_storage_systems_details'
$reportSystemNameSource = "unknown"
if ($storageSystemObject -is [array] -and $storageSystemObject.Count -gt 0) {
    $firstSystem = $storageSystemObject[0]
    if ($firstSystem -is [hashtable]) {
        if ($firstSystem.ContainsKey("name") -and -not [string]::IsNullOrWhiteSpace([string]$firstSystem["name"])) {
            $reportSystemNameSource = [string]$firstSystem["name"]
        }
    }
    elseif ($null -ne $firstSystem.PSObject.Properties["name"] -and -not [string]::IsNullOrWhiteSpace([string]$firstSystem.PSObject.Properties["name"].Value)) {
        $reportSystemNameSource = [string]$firstSystem.PSObject.Properties["name"].Value
    }
}
elseif ($storageSystemObject -is [hashtable]) {
    if ($storageSystemObject.ContainsKey("name") -and -not [string]::IsNullOrWhiteSpace([string]$storageSystemObject["name"])) {
        $reportSystemNameSource = [string]$storageSystemObject["name"]
    }
}
elseif ($null -ne $storageSystemObject -and $null -ne $storageSystemObject.PSObject.Properties["name"] -and -not [string]::IsNullOrWhiteSpace([string]$storageSystemObject.PSObject.Properties["name"].Value)) {
    $reportSystemNameSource = [string]$storageSystemObject.PSObject.Properties["name"].Value
}
return $reportSystemNameSource
}

Export-ModuleMember -Function 'Invoke-ESeriesCollection', 'Get-ESeriesCollectionSystemName', 'Get-PropertyValue', 'Convert-ToArrayPayload'
