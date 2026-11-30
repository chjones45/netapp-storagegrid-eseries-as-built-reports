# E-Series and StorageGRID as-built data collectors

This package collects E-Series/SANtricity or StorageGRID configuration data and writes JSON files. It contains no report-generation code, templates, or report libraries, and does not upload the data. NetApp Professional Services can generate as-built reports from the returned JSON without connecting to your systems.

## ChangeLog

- **2026.11.30.2** - Documented complete-package upgrades and automatic refresh of cached shared helpers.
- **2026.11.30.1** - Added customer instructions for E-Series and StorageGRID JSON collection, optional SANtricity appliances, unattended credentials, diagnostics, and secure output handoff.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7.
- Network access to the selected StorageGRID Management API or SANtricity Web Services endpoint.
- An account with read access to the required API endpoints.

Extract the complete package and keep the `Modules` directory alongside both scripts. If Windows blocks the downloaded scripts, unblock the extracted package files according to your organization's policy.

When updating, replace all package files together rather than mixing versions. Both scripts refresh their shared helpers on each run, including when PowerShell has an older version cached.

## E-Series

Run from PowerShell:

```powershell
.\collect_eseries.ps1 -Target "https://santricity.example.com:8443"
```

You will be prompted for credentials. The default output directory is `asbuilt_output_eseries` within this package. The resulting JSON contains infrastructure configuration and should be reviewed and transferred using an approved secure method. API responses can contain sensitive data; do not assume the JSON is safe to share publicly.

## StorageGRID

```powershell
.\collect_storagegrid.ps1 -Target "https://sg-admin-node.example.com:443"
```

Enter StorageGRID credentials when prompted. The default output directory is `asbuilt_output_storagegrid` within this package.

The collector saves the StorageGRID JSON before asking about eligible SANtricity appliances. It collects the same configuration, capacity metrics, and appliance attributes used by the full report workflow. Some APIs, including private APIs, may be unavailable or restricted on your grid; failed requests are listed in the JSON and displayed as warnings.

### Embedded SANtricity appliances

| Invocation | Behavior |
| --- | --- |
| Omitted | Detect eligible appliances, save the grid JSON, then ask whether to collect appliance JSON. |
| `-CollectSantricityAppliances` | Collect eligible appliances without a confirmation; prompt for shared or per-appliance credentials if none were supplied. |
| `-CollectSantricityAppliances:$false` | Skip appliance detection, appliance attribute lookups, and SANtricity collection. |
| `-NonInteractive` | Never prompt. Omitted appliance collection mode detects and skips with a warning. Forced appliance collection requires SANtricity credentials. |

For appliance collection you also need network access to the controller management addresses, normally HTTPS port 8443, and appropriate SANtricity credentials. The collector tries the discovered controller addresses in order and continues to other appliances after a failure.

Each successful appliance produces an E-Series JSON in a run-specific subdirectory alongside `santricity-collection-summary.json`. The summary identifies successes, failures, selected controller addresses, and the corresponding JSON filenames. The grid JSON is updated with those results. A successful collection may still contain endpoint warnings; review both the summary and each JSON's `collection_metadata.rest_query_failures`.

Return the grid JSON and the entire appliance subdirectory if appliance collection was performed. Do not send credential-map files or the collector package itself.

## Unattended collection

Provide a PowerShell credential and disable prompts:

```powershell
$credential = Get-Credential
.\collect_eseries.ps1 -Target "https://santricity.example.com:8443" -Credential $credential -NonInteractive
```

For StorageGRID with a shared SANtricity credential:

```powershell
$gridCredential = Get-Credential -Message "StorageGRID credentials"
$santricityCredential = Get-Credential -Message "SANtricity credentials"
.\collect_storagegrid.ps1 -Target "https://sg-admin-node.example.com:443" `
    -Credential $gridCredential -NonInteractive `
    -CollectSantricityAppliances -SantricityCredential $santricityCredential
```

Alternatively, supply a CLIXML-exported hashtable using `-SantricityAuthMapPath`. Keys are appliance node names or controller IPs, and values must be `PSCredential` objects. Node-name entries are checked before controller-IP entries and take precedence over a shared credential. On Windows these credentials are protected for the user/profile that created the map; do not transfer the map to the report author.

```powershell
$map = @{}
$map['sg-storage-node-01'] = Get-Credential
$map | Export-Clixml .\santricity-auth-map.clixml
.\collect_storagegrid.ps1 -Target "https://sg-admin-node.example.com:443" `
    -Credential $gridCredential -NonInteractive -CollectSantricityAppliances `
    -SantricityAuthMapPath .\santricity-auth-map.clixml
```

## Output and diagnostics

Use `-OutputDir` to select an output directory and `-ReportPrefix` to add a filename prefix. TLS certificate validation is enabled by default. `-ValidateCerts:$false` explicitly disables certificate verification and should only be used when the risk is understood.

Relative output and credential-map paths resolve within the extracted package directory. Existing JSON filenames are not overwritten; select another directory or prefix if there is a collision. Use `-Verbose` for additional diagnostics.

Authentication failures stop collection. If some configuration API requests fail, a warning is displayed and the failures are included in the JSON. Appliance failures do not delete the grid JSON or successful appliance JSON files. Forced non-interactive appliance collection without credentials reports an error but retains the grid JSON.

Review the warnings and JSON before sending files. The collector does not export the login credentials or authentication token used for API requests, but configuration returned by the APIs may itself contain sensitive information.

Use HTTPS: HTTP would expose credentials and collected data on the network. Validate the collector in your environment before distributing it.
