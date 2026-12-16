<#
.SYNOPSIS
    Exports an IIS website, its applications and their app pools as WinDSC configuration.

.DESCRIPTION
    Reads a site from IIS and writes it in the MachineConfiguration.json format, so that
    the output can be applied to another server (review B25):

    - IISAppPools: the site's and its applications' pools, with ManagedRuntimeVersion,
      ManagedPipelineMode, Enable32BitAppOnWin64, IdentityName (and PasswordKey for an
      account) and AdvancedSettings.
    - IISWebSites: the site with ContentPath, AppPool, Bindings (Protocol, Port,
      HostHeader, IPAddress, and for https SslFlags, CertificateThumbprint and
      CertificateStore), FailedRequestTracing, VirtualDirectories, AdvancedSettings and
      WebApps (nested applications too, parents first, each with its own virtual
      directories).

    Settings left at their IIS default are not exported, so the output lists only what
    was changed. Settings are written as AdvancedSettings keys such as
    "processModel.idleTimeout" and "recycling.periodicRestart.schedule".

    With -AsJson the output is a configuration file: an array with one block for this
    server, checked against MachineConfiguration.schema.json before it is written.
    Without it, the same entries are written as text, with every setting, defaults
    included, for reading.

    Not exported: site and application web.config sections (system.webServer/...,
    system.web/...), settings that come from applicationPoolDefaults or siteDefaults,
    virtual directory settings other than the physical path, and bindings that are not
    ip:port:host (such as net.tcp). Warnings name what was left out.

.PARAMETER SiteName
    The name of the IIS website to export (e.g. "Site1").

.PARAMETER OutputFile
    Optional. The file to write the export to (e.g. "C:\temp\Site1.json").

.PARAMETER AsJson
    Writes a MachineConfiguration.json configuration instead of text.

.NOTES
    Passwords are not exported. Settings whose name ends in "password" (such as a
    virtual directory's connect-as password) are replaced by #{Token}# placeholders,
    e.g. #{Site1_AdvancedSettings_virtualDirectoryDefaults_password}#, and an app pool
    that runs as an account gets a PasswordKey, e.g. Pool1_password. The names are
    listed at the end: store the passwords as secrets under them before applying the
    configuration (see docs/USER_GUIDE.md section 7).
    With -OutputFile the export is written only to the file, not to the console.

.EXAMPLE
    .\Export-IISConfiguration.ps1 -SiteName Site1 -AsJson -OutputFile C:\temp\Site1.json
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$SiteName,

    [Parameter(Mandatory = $false)]
    [string]$OutputFile,

    [Parameter(Mandatory = $false)]
    [switch]$AsJson
)

if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
    Write-Warning "WebAdministration module is not available. Please ensure IIS is installed."
    return
}
Import-Module WebAdministration
. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')
. (Join-Path $PSScriptRoot 'WinDSC.Export.ps1')
. (Join-Path $PSScriptRoot 'WinDSC.Validation.ps1')

if (-not (Test-Path "IIS:\Sites\$SiteName")) {
    Write-Error "Website '$SiteName' does not exist in IIS."
    return
}

# The text output shows every setting; the configuration only the changed ones.
$includeDefaults = -not $AsJson
$warnings = New-Object System.Collections.Generic.List[string]
$secretNames = New-Object System.Collections.Generic.List[string]

# --- 1. The site, its applications and virtual directories ---
Write-Verbose "Reading website $SiteName"
$siteElement = Get-ItemProperty "IIS:\Sites\$SiteName"
$site = ConvertTo-WinDSCExportSite -Element $siteElement -IncludeDefaults:$includeDefaults -Warnings $warnings

# --- 2. Their app pools ---
$poolNames = @()
foreach ($poolName in @($site.AppPool) + @($site.WebApps | ForEach-Object { $_.AppPool })) {
    if ($poolName -and $poolNames -notcontains $poolName) { $poolNames += $poolName }
}

$pools = @()
foreach ($poolName in $poolNames) {
    if (-not (Test-Path "IIS:\AppPools\$poolName")) {
        $warnings.Add("App pool '$poolName' does not exist; it is not exported.")
        continue
    }
    Write-Verbose "Reading app pool $poolName"
    $pools += ConvertTo-WinDSCExportAppPool -Element (Get-ItemProperty "IIS:\AppPools\$poolName") -IncludeDefaults:$includeDefaults -SecretNames $secretNames
}

# --- 3. Replace passwords by tokens (review V10) ---
# Applications first, under their own names; the site then holds the redacted copies.
if ($site.Contains('WebApps')) {
    $site.WebApps = @($site.WebApps | ForEach-Object { Hide-WinDSCExportSecret -Value $_ -Prefix "${SiteName}_$($_.Name)" -Redacted $secretNames })
}
$site = Hide-WinDSCExportSecret -Value $site -Prefix $SiteName -Redacted $secretNames
$pools = @($pools | ForEach-Object { Hide-WinDSCExportSecret -Value $_ -Prefix $_.Name -Redacted $secretNames })

# --- 4. Output ---
if ($AsJson) {
    $block = [ordered]@{
        TargetMachineNames = @($env:COMPUTERNAME)
        IISAppPools        = $pools
        IISWebSites        = @($site)
    }
    $output = ConvertTo-Json -InputObject @($block) -Depth 20

    # The export must be a configuration the scripts accept.
    $schemaPath = Join-Path $PSScriptRoot 'MachineConfiguration.schema.json'
    foreach ($issue in @(Test-WinDSCConfiguration -Configuration ($output | ConvertFrom-Json) -SchemaPath $schemaPath -MachineName $env:COMPUTERNAME)) {
        $warnings.Add("Check the export before applying it: $($issue.Severity) at $($issue.Path): $($issue.Message)")
    }
    $kind = 'JSON'
} else {
    $output = "========================================================`n"
    $output += " IIS EXPORT: $SiteName `n"
    $output += "========================================================`n`n"
    $output += "---- WEBSITE (applications included) ----`n"
    $output += ConvertTo-Json -InputObject $site -Depth 20
    $output += "`n`n---- APPLICATION POOLS ----`n"
    $output += ConvertTo-Json -InputObject @($pools) -Depth 20
    $kind = 'Raw text'
}

# The console (and with it transcripts and pipeline logs) gets the export only when it
# is not written to a file.
if ($OutputFile) {
    $output | Out-File -FilePath $OutputFile -Encoding utf8
    Write-Host "$kind exported to $OutputFile" -ForegroundColor Green
} else {
    Write-Host $output -ForegroundColor Cyan
}

foreach ($warning in $warnings) { Write-Warning $warning }
if ($secretNames.Count -gt 0) {
    Write-Warning ("{0} password(s) were not exported. Store them as secrets under these names before applying the configuration: {1}." -f $secretNames.Count, ($secretNames -join ', '))
}
