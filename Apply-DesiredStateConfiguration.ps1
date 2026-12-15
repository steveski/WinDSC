<#
.SYNOPSIS
    Applies IIS Desired State Configuration based on a JSON configuration file.

.DESCRIPTION
    This script reads a JSON configuration file, identifies the configuration block
    targeted for the current machine, and applies the settings for Directories,
    AppPools, and Websites using helper scripts.

.PARAMETER ConfigurationPath
    Path to the JSON configuration file. Defaults to '.\MachineConfiguration.json'.

.PARAMETER SvcAccount
    Service account (DOMAIN\user) applied to app pools whose IdentityName matches it.

.PARAMETER SvcAccountPwd
    Password for SvcAccount. Prefer the WINDSC_SVC_ACCOUNT_PWD environment variable instead:
    a password passed on the command line is visible to other processes and to
    command-line auditing. The parameter, when given, takes precedence.

.PARAMETER ResultPath
    Optional path of a JSON file to write the run's results to, for example a pipeline
    artifact or a drift report from a scheduled run. Written under -WhatIf too.

.PARAMETER WhatIf
    Shows what would change without changing anything. The summary lists every change
    that would be made.

.PARAMETER Help
    Displays usage information.

.NOTES
    Exit code: 0 when every resource was applied (or is already in the desired state),
    1 when the configuration could not be read or any resource failed. A failure in one
    resource does not stop the others; they are all listed in the summary.

.EXAMPLE
    .\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath ".\MyConfig.json"

.EXAMPLE
    $env:WINDSC_SVC_ACCOUNT_PWD = '<password>'
    .\Apply-DesiredStateConfiguration.ps1 -SvcAccount 'DOMAIN\svc-app'

.EXAMPLE
    .\Apply-DesiredStateConfiguration.ps1 -WhatIf
    Lists what would change on this machine, without changing it.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [string]$ConfigurationPath = ".\MachineConfiguration.json",

    [Parameter(Mandatory = $false)]
    [string]$SvcAccount,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccountPwd,

    [Parameter(Mandatory = $false)]
    [string]$ResultPath,

    [switch]$Help

)

function Show-Usage {
    Write-Host "Usage: .\Apply-DesiredStateConfiguration.ps1 [-ConfigurationPath <path>] [-SvcAccount <DOMAIN\user>] [-ResultPath <file>] [-WhatIf] [-Help]"
    Write-Host ""
    Write-Host "Parameters:"
    Write-Host "  -ConfigurationPath  Path to the JSON configuration file. Default: .\MachineConfiguration.json"
    Write-Host "  -SvcAccount         Service account for app pools whose IdentityName matches."
    Write-Host "                      Its password is read from `$env:WINDSC_SVC_ACCOUNT_PWD."
    Write-Host "  -ResultPath         Also write the results to this JSON file."
    Write-Host "  -WhatIf             Show what would change, without changing anything."
    Write-Host "  -Help               Show this usage message."
    Write-Host ""
    Write-Host "Exit code: 0 = success, 1 = configuration unreadable or a resource failed."
    Write-Host ""
    Write-Host "Examples:"
    Write-Host "  .\Apply-DesiredStateConfiguration.ps1"
    Write-Host "  .\Apply-DesiredStateConfiguration.ps1 -WhatIf"
    Write-Host "  .\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath .\Config\Prod.json"
}

if ($Help) {
    Show-Usage
    exit
}

# Read the service account password from the environment so it never has to
# appear on a command line. An explicit -SvcAccountPwd still wins, for compatibility.
if (-not $PSBoundParameters.ContainsKey('SvcAccountPwd') -and $env:WINDSC_SVC_ACCOUNT_PWD) {
    $SvcAccountPwd = $env:WINDSC_SVC_ACCOUNT_PWD
}

$ErrorActionPreference = "Stop"

# Validate Configuration File
if (-not (Test-Path $ConfigurationPath)) {
    Write-Error "Configuration file not found at: $ConfigurationPath"
    Show-Usage
    exit 1
}

try {
    $jsonContent = Get-Content -Path $ConfigurationPath -Raw
    $configData = $jsonContent | ConvertFrom-Json
} catch {
    Write-Error "Failed to parse JSON configuration file: $_"
    exit 1
}

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

# Every Ensure script adds its results to this list (see WinDSC.Common.ps1).
$WinDSCRunResults = New-Object System.Collections.Generic.List[object]
$runStarted = Get-Date

# Runs one Ensure script from this script's folder, so the working directory does not
# matter. An error that stops the script is recorded as a failure of that step and the
# run carries on with the next one.
function Invoke-WinDSCStep {
    param (
        [string]$ScriptName,
        [hashtable]$Parameters,
        [string]$Resource,
        [string]$Name
    )

    $scriptPath = Join-Path $PSScriptRoot $ScriptName
    try {
        & $scriptPath @Parameters -WhatIf:$WhatIfPreference
    } catch {
        $failed = New-WinDSCResult -Resource $Resource -Name $Name
        Add-WinDSCFailure -Result $failed -Message "$ScriptName stopped with an error: $_"
        Complete-WinDSCResult -Result $failed
    }
}

$currentMachine = $env:COMPUTERNAME
Write-Host "Running configuration for machine: $currentMachine" -ForegroundColor Cyan
if ($WhatIfPreference) {
    Write-Host "WhatIf: nothing will be changed." -ForegroundColor Yellow
}

# Ensure WebAdministration module is loaded
if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
    Write-Warning "WebAdministration module is not installed. IIS configuration cannot proceed."
    # proceed to try anyway, likely fail on helpers
} else {
    Import-Module WebAdministration -ErrorAction SilentlyContinue
}

$matchFound = $false

foreach ($configBlock in $configData) {
    if ($configBlock.TargetMachineNames -contains $currentMachine) {
        $matchFound = $true
        Write-Host "Found configuration for $currentMachine" -ForegroundColor Green

        # 0. Set TimeZone
        if ($configBlock.TimeZone) {
            Write-Host "Checking TimeZone..." -ForegroundColor Cyan
            $timeZoneResult = New-WinDSCResult -Resource 'TimeZone' -Name $configBlock.TimeZone
            try {
                $currentTimeZone = (Get-TimeZone).Id
                if ($currentTimeZone -ne $configBlock.TimeZone) {
                    $description = "Change time zone from '$currentTimeZone' to '$($configBlock.TimeZone)'"
                    if ($PSCmdlet.ShouldProcess($currentMachine, $description)) {
                        Set-TimeZone -Id $configBlock.TimeZone -ErrorAction Stop
                    }
                    Add-WinDSCChange -Result $timeZoneResult -Description $description
                } else {
                    Write-Verbose "TimeZone is already '$currentTimeZone'."
                }
            } catch {
                Add-WinDSCFailure -Result $timeZoneResult -Message "Failed to set TimeZone to '$($configBlock.TimeZone)'. Ensure the ID is valid and the script runs as Administrator. Error: $_"
            }
            Complete-WinDSCResult -Result $timeZoneResult
        }

        # 0.5. Apply Windows Server Features
        if ($configBlock.EnabledFeatures -or $configBlock.DisabledFeatures) {
            Write-Host "Processing Windows Server Features..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-Server-Features.ps1' -Parameters @{ Config = $configBlock } -Resource 'Features' -Name '(all)'
        }

        # 0.75 Apply IIS Server Advanced Settings
        if ($configBlock.IISServerAdvancedSettings) {
            Write-Host "Processing IIS Server Advanced Settings..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-Website.ps1' -Parameters @{ Config = @{ IISServerAdvancedSettings = $configBlock.IISServerAdvancedSettings } } -Resource 'IISServer' -Name 'MACHINE/WEBROOT'
        }

        # 1. Apply Directories
        if ($configBlock.Directories) {
            Write-Host "Processing Directories..." -ForegroundColor Cyan
            foreach ($dir in $configBlock.Directories) {
                Invoke-WinDSCStep -ScriptName 'Ensure-Directory.ps1' -Parameters @{ Config = $dir } -Resource 'Directory' -Name $dir.Path
            }
        }

        # 2. Apply AppPools
        if ($configBlock.IISAppPools) {
            Write-Host "Processing AppPools..." -ForegroundColor Cyan
            foreach ($pool in $configBlock.IISAppPools) {
                Invoke-WinDSCStep -ScriptName 'Ensure-AppPool.ps1' -Parameters @{ Config = $pool; SvcAccount = $SvcAccount; SvcAccountPwd = $SvcAccountPwd } -Resource 'AppPool' -Name $pool.Name
            }
        }

        # 3. Apply WebSites
        if ($configBlock.IISWebSites) {
            Write-Host "Processing WebSites..." -ForegroundColor Cyan
            foreach ($site in $configBlock.IISWebSites) {
                Invoke-WinDSCStep -ScriptName 'Ensure-Website.ps1' -Parameters @{ Config = $site } -Resource 'Website' -Name $site.SiteName
            }
        }

        # 4. Apply Hosts file entries
        if ($configBlock.Hosts) {
            Write-Host "Processing Hosts file entries..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-Hosts.ps1' -Parameters @{ Config = $configBlock } -Resource 'HostsFile' -Name '(all)'
        }

        # 5. Apply Event Logs
        if ($configBlock.EventLogs) {
            Write-Host "Processing Event Logs..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-EventLog.ps1' -Parameters @{ Config = $configBlock.EventLogs } -Resource 'EventLogSource' -Name '(all)'
        }

        # 6. Apply Certificates
        if ($configBlock.Certificates) {
            Write-Host "Processing Certificates..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-Certs.ps1' -Parameters @{ Config = @($configBlock.Certificates) } -Resource 'Certificate' -Name '(all)'
        }
    }
}

# --- Summary ---
# ToArray(): @() around a generic List fails in Windows PowerShell 5.1 ("Argument types do not match").
$results = $WinDSCRunResults.ToArray()
$failedCount    = @($results | Where-Object { $_.Status -eq 'Failed' }).Count
$changedCount   = @($results | Where-Object { $_.Status -eq 'Changed' }).Count
$unchangedCount = @($results | Where-Object { $_.Status -eq 'Unchanged' }).Count

if ($results.Count -gt 0) {
    Write-Host ""
    Write-Host "Summary" -ForegroundColor Cyan
    $table = $results |
        Format-Table -AutoSize Resource, Name, Status,
            @{ Label = 'Changes'; Expression = { $_.Changes.Count } },
            @{ Label = 'Errors'; Expression = { $_.Errors.Count } } |
        Out-String -Width 200
    Write-Host $table.Trim()
    Write-Host ""

    foreach ($r in $results | Where-Object { $_.Status -ne 'Unchanged' }) {
        $colour = if ($r.Status -eq 'Failed') { 'Red' } else { 'Yellow' }
        Write-Host ("{0} '{1}': {2}" -f $r.Resource, $r.Name, $r.Status) -ForegroundColor $colour
        foreach ($c in $r.Changes) { Write-Host "    change: $c" }
        foreach ($e in $r.Errors)  { Write-Host "    error:  $e" -ForegroundColor Red }
    }

    $verb = if ($WhatIfPreference) { 'would change' } else { 'changed' }
    Write-Host ""
    Write-Host ("{0} {1}, {2} unchanged, {3} failed." -f $changedCount, $verb, $unchangedCount, $failedCount)
    if ($WhatIfPreference) {
        Write-Host "WhatIf: nothing was changed." -ForegroundColor Yellow
    }
}

if ($ResultPath) {
    $report = [pscustomobject]@{
        Machine           = $currentMachine
        ConfigurationPath = $ConfigurationPath
        Started           = $runStarted.ToString('o')
        Finished          = (Get-Date).ToString('o')
        WhatIf            = [bool]$WhatIfPreference
        ConfigurationFound = $matchFound
        Changed           = $changedCount
        Unchanged         = $unchangedCount
        Failed            = $failedCount
        Results           = @($results | ForEach-Object {
            [pscustomobject]@{
                Resource = $_.Resource
                Name     = $_.Name
                Status   = $_.Status
                Changes  = @($_.Changes)
                Errors   = @($_.Errors)
            }
        })
    }
    # -WhatIf:$false: the report is written under -WhatIf too; it is the point of a plan run.
    $report | ConvertTo-Json -Depth 5 | Set-Content -Path $ResultPath -Encoding UTF8 -WhatIf:$false
    Write-Host "Results written to $ResultPath"
}

if (-not $matchFound) {
    Write-Warning "No configuration found for machine: $currentMachine in $ConfigurationPath"
} elseif ($failedCount -gt 0) {
    Write-Host "Configuration finished with $failedCount failed resource(s)." -ForegroundColor Red
    exit 1
} elseif ($WhatIfPreference) {
    Write-Host "WhatIf run complete." -ForegroundColor Green
} else {
    Write-Host "Configuration applied successfully." -ForegroundColor Green
}

exit 0
