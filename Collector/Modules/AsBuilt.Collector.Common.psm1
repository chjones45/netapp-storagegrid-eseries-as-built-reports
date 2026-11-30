# ChangeLog:
# 2026.11.30.1 - Extracted secure terminal credential and safe-name helpers; added shared JSON output with UTC filenames, metadata preservation, and overwrite protection.
Set-StrictMode -Version Latest

function Read-AsBuiltCredential {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.PSCredential])]
    param([Parameter(Mandatory = $true)][string]$Message)

    Write-Host ''
    Write-Host '======================================================================' -ForegroundColor DarkCyan
    Write-Host ' CREDENTIALS REQUIRED' -ForegroundColor Yellow
    Write-Host '======================================================================' -ForegroundColor DarkCyan
    Write-Host $Message -ForegroundColor Yellow
    Write-Host ''
    do {
        $userName = Read-Host 'Username'
        if ([string]::IsNullOrWhiteSpace($userName)) {
            Write-Warning 'Username cannot be empty.'
        }
    } while ([string]::IsNullOrWhiteSpace($userName))

    $password = Read-Host 'Password' -AsSecureString
    return [System.Management.Automation.PSCredential]::new($userName, $password)
}

function ConvertTo-AsBuiltSafeName {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Value)

    $safe = $Value.ToLowerInvariant()
    $safe = [regex]::Replace($safe, '[^a-z0-9-]+', '_').Trim('_')

    if ([string]::IsNullOrWhiteSpace($safe)) {
        return 'unknown'
    }

    return $safe
}

function Write-AsBuiltCollectionJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Collection,
        [Parameter(Mandatory = $true)][string]$SystemName,
        [Parameter(Mandatory = $true)][string]$OutputDir,
        [Parameter(Mandatory = $true)][string]$BasePath,
        [string]$ReportPrefix
    )

    if ([string]::IsNullOrWhiteSpace($OutputDir)) {
        throw 'OutputDir must not be empty.'
    }
    $resolvedOutputDir = if ([IO.Path]::IsPathRooted($OutputDir)) {
        $OutputDir
    }
    else {
        Join-Path $BasePath $OutputDir
    }
    $safeSystemName = ConvertTo-AsBuiltSafeName -Value $SystemName
    $timestamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmss')
    $baseName = if ([string]::IsNullOrWhiteSpace($ReportPrefix)) {
        "${safeSystemName}_${timestamp}"
    }
    else {
        $safePrefix = ConvertTo-AsBuiltSafeName -Value $ReportPrefix
        "${safePrefix}_${safeSystemName}_${timestamp}"
    }
    if (-not (Test-Path -LiteralPath $resolvedOutputDir -PathType Container)) {
        New-Item -ItemType Directory -Path $resolvedOutputDir -Force | Out-Null
    }
    $jsonPath = Join-Path $resolvedOutputDir "${baseName}.json"
    if (Test-Path -LiteralPath $jsonPath) {
        throw "Output file already exists: $jsonPath. Choose another output directory or prefix."
    }
    $Collection | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
    return (Resolve-Path -LiteralPath $jsonPath).ProviderPath
}

Export-ModuleMember -Function 'Read-AsBuiltCredential', 'ConvertTo-AsBuiltSafeName', 'Write-AsBuiltCollectionJson'
