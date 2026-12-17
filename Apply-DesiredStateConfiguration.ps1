<#
.SYNOPSIS
    Applies IIS Desired State Configuration based on a JSON configuration file.

.DESCRIPTION
    This script reads a JSON configuration file, identifies the configuration blocks
    that target this server, and applies them using the helper scripts. A block targets
    the server by name (TargetMachineNames, wildcards * and ? allowed), by role
    (TargetRoles, matched against -Roles), or both.

    #{Name}# tokens in the configuration blocks for this machine are replaced in memory,
    after the JSON is read: from an environment variable called Name, or else from the
    PowerShell SecretManagement module (Get-Secret -Name Name). The file is not changed,
    so no secret is written to disk. If any token has no value, nothing is applied and
    the script exits 1.

    The blocks for this machine are then validated against MachineConfiguration.schema.json
    and further rules (see WinDSC.Validation.ps1). Errors stop the run before anything is
    applied; warnings are shown and the run continues.

.PARAMETER ConfigurationPath
    Path to the JSON configuration file. Defaults to '.\MachineConfiguration.json'.

.PARAMETER Roles
    The roles of this server, for blocks with TargetRoles, e.g. -Roles Web,Api.
    Default: the WINDSC_ROLES environment variable (comma-separated), of the process or
    else of the machine. Set it once when the server is built:
    [Environment]::SetEnvironmentVariable('WINDSC_ROLES', 'Web,Api', 'Machine')

.PARAMETER SvcAccount
    Deprecated: give each app pool its own IdentityName and PasswordKey instead.
    Service account (DOMAIN\user) for app pools whose IdentityName matches it and that
    have no PasswordKey.

.PARAMETER SvcAccountPwd
    Deprecated, with -SvcAccount. Password for SvcAccount. Prefer the
    WINDSC_SVC_ACCOUNT_PWD environment variable: a password passed on the command line
    is visible to other processes and to command-line auditing.

.PARAMETER ResultPath
    Optional path of a JSON file to write the run's results to, for example a pipeline
    artifact or a drift report from a scheduled run. Written under -WhatIf too.

.PARAMETER CertificateFolder
    Folder that holds the PFX files named by each certificate's SecureFile. Defaults to
    the Certificates folder next to this script. The pipeline passes the folder where
    DownloadSecureFile@1 put them.

.PARAMETER AllowReboot
    Restart the server at the end of the run when a change needs it (a Windows feature
    that reports RestartNeeded), after -RebootDelaySeconds, so the run and a pipeline's
    later steps can finish first. Without it, a needed restart is only reported: in the
    summary, in -ResultPath (RestartNeeded), and in a pipeline as the variable
    WinDSCRestartNeeded=true. A restart that was already pending before the run is
    reported but does not trigger a restart.

.PARAMETER RebootDelaySeconds
    Seconds between the end of the run and the restart, with -AllowReboot. Default 60.
    At least 15 are used, so the run can finish its log, report and event first.

.PARAMETER LogFolder
    Folder for the run's log (a transcript of everything the run shows), one file per
    run, named WinDSC-<date>-<time>-<process>.log. Default: C:\ProgramData\WinDSC\Logs.
    A new folder is created readable only by SYSTEM, Administrators and the account
    running WinDSC. Values of #{Name}# tokens are shown as *** in it.

.PARAMETER LogRetentionDays
    Log files in -LogFolder older than this are deleted at the start of each run.
    Default 30; 0 keeps them all.

.PARAMETER NoTranscript
    Do not write the log file.

.PARAMETER NoEventLog
    Do not write the run summary to the Application event log (source WinDSC).

.PARAMETER SkipValidation
    Apply the configuration without validating it first. Only for when the validation
    reports a problem that you know is wrong; please report it.

.PARAMETER WhatIf
    Shows what would change without changing anything. The summary lists every change
    that would be made.

.PARAMETER Help
    Displays usage information.

.NOTES
    Every run (except -Help) writes a log file to -LogFolder and a summary event to the
    Application event log, source WinDSC: 1000 applied, 1001 a WhatIf run found
    differences, 1002 a resource failed, 1003 nothing was applied, 1004 no configuration
    for this server. Creating the event source needs Administrator rights; without them
    the run warns and carries on. All of this is written under -WhatIf too.

    Exit code: 0 when every resource was applied (or is already in the desired state),
    1 when the configuration could not be read, a token has no value, the configuration
    is not valid, or any resource failed. A failure in one
    resource does not stop the others; they are all listed in the summary.

.EXAMPLE
    .\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath ".\MyConfig.json"

.EXAMPLE
    $env:SvcAppPwd = '<password>'
    .\Apply-DesiredStateConfiguration.ps1
    An app pool with "IdentityName": "DOMAIN\\svc-app" and "PasswordKey": "SvcAppPwd"
    runs as DOMAIN\svc-app.

.EXAMPLE
    .\Apply-DesiredStateConfiguration.ps1 -WhatIf
    Lists what would change on this machine, without changing it.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [string]$ConfigurationPath = ".\MachineConfiguration.json",

    [Parameter(Mandatory = $false)]
    [string[]]$Roles,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccount,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccountPwd,

    [Parameter(Mandatory = $false)]
    [string]$ResultPath,

    [Parameter(Mandatory = $false)]
    [string]$CertificateFolder,

    [switch]$AllowReboot,

    [ValidateRange(0, 3600)]
    [int]$RebootDelaySeconds = 60,

    [Parameter(Mandatory = $false)]
    [string]$LogFolder = (Join-Path $env:ProgramData 'WinDSC\Logs'),

    [ValidateRange(0, 3650)]
    [int]$LogRetentionDays = 30,

    [switch]$NoTranscript,

    [switch]$NoEventLog,

    [switch]$SkipValidation,

    [switch]$Help

)

function Show-Usage {
    Write-Host "Usage: .\Apply-DesiredStateConfiguration.ps1 [-ConfigurationPath <path>] [-Roles <role,...>] [-ResultPath <file>] [-CertificateFolder <folder>] [-AllowReboot [-RebootDelaySeconds <s>]] [-LogFolder <folder>] [-NoTranscript] [-NoEventLog] [-WhatIf] [-SkipValidation] [-Help]"
    Write-Host ""
    Write-Host "Parameters:"
    Write-Host "  -ConfigurationPath  Path to the JSON configuration file. Default: .\MachineConfiguration.json"
    Write-Host "  -Roles              This server's roles, for blocks with TargetRoles. Default: WINDSC_ROLES."
    Write-Host "  -SvcAccount         Deprecated: use IdentityName and PasswordKey on each app pool."
    Write-Host "  -ResultPath         Also write the results to this JSON file."
    Write-Host "  -CertificateFolder  Folder with the PFX files. Default: Certificates next to this script."
    Write-Host "  -AllowReboot        Restart the server at the end when a change needs it."
    Write-Host "  -RebootDelaySeconds Delay before that restart. Default: 60."
    Write-Host "  -LogFolder          Folder for the run's log. Default: C:\ProgramData\WinDSC\Logs."
    Write-Host "  -LogRetentionDays   Delete logs older than this many days. Default: 30; 0 keeps all."
    Write-Host "  -NoTranscript       Do not write the log file."
    Write-Host "  -NoEventLog         Do not write the run summary to the Application event log."
    Write-Host "  -WhatIf             Show what would change, without changing anything."
    Write-Host "  -SkipValidation     Do not validate the configuration first (not recommended)."
    Write-Host "  -Help               Show this usage message."
    Write-Host ""
    Write-Host "#{Name}# tokens are read from the environment variable Name, or from Get-Secret."
    Write-Host ""
    Write-Host "Exit code: 0 = success, 1 = configuration unreadable or not valid, a token"
    Write-Host "           without a value, a resource failed, or the restart could not be scheduled."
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

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')
. (Join-Path $PSScriptRoot 'WinDSC.Validation.ps1')

# Read the service account password from the environment so it never has to
# appear on a command line. An explicit -SvcAccountPwd still wins, for compatibility.
if (-not $PSBoundParameters.ContainsKey('SvcAccountPwd') -and $env:WINDSC_SVC_ACCOUNT_PWD) {
    $SvcAccountPwd = $env:WINDSC_SVC_ACCOUNT_PWD
}

$ErrorActionPreference = "Stop"

# Every Ensure script adds its results to this list (see WinDSC.Common.ps1).
$WinDSCRunResults = New-Object System.Collections.Generic.List[object]
$runStarted = Get-Date
$currentMachine = $env:COMPUTERNAME
# This server's roles, for blocks with TargetRoles (review I10).
$Roles = if ($PSBoundParameters.ContainsKey('Roles')) { @(ConvertTo-WinDSCRoleList -Value $Roles) } else { @(Get-WinDSCServerRole) }
$matchFound = $false
$pendingRestart = @()
# Values of the #{Name}# tokens used, hidden from the log, the event and the report.
$tokenValues = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
# The deprecated -SvcAccountPwd is hidden the same way.
if ($SvcAccountPwd) { [void]$tokenValues.Add($SvcAccountPwd) }
$runRecorded = $false

# --- Run log (review I11) ---
$transcriptPath = $null
if (-not $NoTranscript) {
    $transcriptPath = Start-WinDSCTranscript -Folder $LogFolder -RetentionDays $LogRetentionDays
}

# Writes the -ResultPath report and the event log summary, once. Outcome: Succeeded,
# Failed, NotApplied (with the reason in Message) or NoConfiguration.
function Save-WinDSCRunRecord {
    param (
        [string]$Outcome,
        [string]$Message
    )

    if ($script:runRecorded) { return }
    $script:runRecorded = $true

    $results = $WinDSCRunResults.ToArray()
    $hide = @($tokenValues)
    $Message = Hide-WinDSCTokenValue -Text $Message -Values $hide
    $changed = @($results | Where-Object { $_.Status -eq 'Changed' }).Count

    if ($ResultPath) {
        try {
            $report = [pscustomobject]@{
                Machine           = $currentMachine
                Roles             = @($Roles)
                ConfigurationPath = $ConfigurationPath
                Started           = $runStarted.ToString('o')
                Finished          = (Get-Date).ToString('o')
                WhatIf            = [bool]$WhatIfPreference
                Outcome           = $Outcome
                Message           = $Message
                ConfigurationFound = $matchFound
                Changed           = $changed
                Unchanged         = @($results | Where-Object { $_.Status -eq 'Unchanged' }).Count
                Failed            = @($results | Where-Object { $_.Status -eq 'Failed' }).Count
                RestartNeeded     = @($results | Where-Object { $_.RestartNeeded }).Count -gt 0
                PendingRestartBefore = $pendingRestart
                TranscriptPath    = $transcriptPath
                Results           = @($results | ForEach-Object {
                    [pscustomobject]@{
                        Resource = $_.Resource
                        Name     = Hide-WinDSCTokenValue -Text $_.Name -Values $hide
                        Status   = $_.Status
                        Changes  = @($_.Changes | ForEach-Object { Hide-WinDSCTokenValue -Text $_ -Values $hide })
                        Errors   = @($_.Errors | ForEach-Object { Hide-WinDSCTokenValue -Text $_ -Values $hide })
                        RestartNeeded = [bool]$_.RestartNeeded
                    }
                })
            }
            # -WhatIf:$false: the report is written under -WhatIf too; it is the point of a plan run.
            $report | ConvertTo-Json -Depth 5 | Set-Content -Path $ResultPath -Encoding UTF8 -WhatIf:$false
            Write-Host "Results written to $ResultPath"
        } catch {
            Write-Warning "Could not write the results to ${ResultPath}: $_"
        }
    }

    if (-not $NoEventLog) {
        $runEvent = Get-WinDSCRunEvent -Outcome $Outcome -WhatIfRun:$WhatIfPreference -Changed $changed
        $summary = Format-WinDSCRunSummary -Outcome $Outcome -Message $Message -Results $results -WhatIfRun:$WhatIfPreference `
            -ConfigurationPath $ConfigurationPath -TranscriptPath $transcriptPath
        [void](Write-WinDSCRunEvent -EventId $runEvent.EventId -EntryType $runEvent.EntryType -Message (Hide-WinDSCTokenValue -Text $summary -Values $hide))
    }
}

# Ends the run: records it (if not done yet), stops the log and exits.
function Exit-WinDSCRun {
    param (
        [int]$ExitCode,
        [string]$Outcome,
        [string]$Message
    )

    Save-WinDSCRunRecord -Outcome $Outcome -Message $Message
    if ($transcriptPath) {
        Write-Host "Log: $transcriptPath"
        Stop-WinDSCTranscript -Path $transcriptPath -HideValues @($tokenValues)
    }
    exit $ExitCode
}

# An error nothing else caught still ends the run with its log, report and event.
trap {
    Write-Host "Stopped by an unexpected error: $_" -ForegroundColor Red
    Exit-WinDSCRun -ExitCode 1 -Outcome 'Failed' -Message "Stopped by an unexpected error: $_"
}

# Validate Configuration File
if (-not (Test-Path $ConfigurationPath)) {
    Write-Error "Configuration file not found at: $ConfigurationPath" -ErrorAction Continue
    Show-Usage
    Exit-WinDSCRun -ExitCode 1 -Outcome 'NotApplied' -Message "Configuration file not found: $ConfigurationPath"
}

try {
    # UTF8: without it Windows PowerShell reads a file that has no byte order mark in
    # the ANSI code page, and mangles any non-ASCII character.
    $jsonContent = Get-Content -Path $ConfigurationPath -Raw -Encoding UTF8
    $configData = $jsonContent | ConvertFrom-Json
} catch {
    Write-Error "Failed to parse JSON configuration file: $_" -ErrorAction Continue
    Exit-WinDSCRun -ExitCode 1 -Outcome 'NotApplied' -Message "The configuration is not valid JSON: $_"
}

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

$roleText = if ($Roles.Count) { " (roles: $($Roles -join ', '))" } else { '' }
Write-Host "Running configuration for machine: $currentMachine$roleText" -ForegroundColor Cyan

# Replace #{Name}# tokens, in memory, in the blocks for this machine only: tokens in
# other machines' blocks may have no value here, and are not needed. Every token must
# have a value before anything is applied.
$missingTokens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($configBlock in @($configData)) {
    if (Test-WinDSCBlockTarget -Block $configBlock -MachineName $currentMachine -Roles $Roles) {
        [void](Resolve-WinDSCToken -Value $configBlock -Missing $missingTokens -Resolved $tokenValues)
    }
}
if ($missingTokens.Count -gt 0) {
    $names = @($missingTokens | Sort-Object)
    Write-Error ("{0} token(s) in {1} have no value, so nothing was applied: {2}. Set an environment variable of that name (in Azure DevOps, map secret variables in the step's env: block), or add a SecretManagement secret." -f $names.Count, $ConfigurationPath, ($names -join ', ')) -ErrorAction Continue
    Exit-WinDSCRun -ExitCode 1 -Outcome 'NotApplied' -Message ("{0} token(s) have no value: {1}" -f $names.Count, ($names -join ', '))
}

# Validate this machine's blocks before changing anything.
if ($SkipValidation) {
    Write-Warning "-SkipValidation: the configuration is applied without being validated."
} else {
    $schemaPath = Join-Path $PSScriptRoot 'MachineConfiguration.schema.json'
    $issues = @(Test-WinDSCConfiguration -Configuration $configData -SchemaPath $schemaPath -MachineName $currentMachine -Roles $Roles | Sort-Object -Property Path)
    foreach ($issue in $issues | Where-Object { $_.Severity -eq 'Warning' }) {
        Write-Warning ("Configuration {0}: {1}" -f $issue.Path, $issue.Message)
    }
    $validationErrors = @($issues | Where-Object { $_.Severity -eq 'Error' })
    if ($validationErrors.Count -gt 0) {
        foreach ($issue in $validationErrors) {
            Write-Host ("  {0}: {1}" -f $issue.Path, $issue.Message) -ForegroundColor Red
        }
        Write-Error ("The configuration for {0} in {1} has {2} error(s), listed above, so nothing was applied." -f $currentMachine, $ConfigurationPath, $validationErrors.Count) -ErrorAction Continue
        Exit-WinDSCRun -ExitCode 1 -Outcome 'NotApplied' -Message (@("The configuration has $($validationErrors.Count) error(s):") + @($validationErrors | ForEach-Object { '  {0}: {1}' -f $_.Path, $_.Message }) -join [Environment]::NewLine)
    }
}
if ($WhatIfPreference) {
    Write-Host "WhatIf: nothing will be changed." -ForegroundColor Yellow
}

# A restart pending from before this run can make feature changes fail (review I7).
$pendingRestart = @(Get-WinDSCPendingRestart)
if ($pendingRestart.Count -gt 0) {
    Write-Warning ("A restart is already pending on this server ({0}). Some changes, such as Windows features, may fail until it restarts." -f ($pendingRestart -join ', '))
}

# Ensure WebAdministration module is loaded
if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
    Write-Warning "WebAdministration module is not installed. IIS configuration cannot proceed."
    # proceed to try anyway, likely fail on helpers
} else {
    Import-Module WebAdministration -ErrorAction SilentlyContinue
}

foreach ($configBlock in $configData) {
    if (Test-WinDSCBlockTarget -Block $configBlock -MachineName $currentMachine -Roles $Roles) {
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

        # 1. Apply AppPools (first: certificate keys and folder permissions can name IIS AppPool\<pool>)
        if ($configBlock.IISAppPools) {
            Write-Host "Processing AppPools..." -ForegroundColor Cyan
            foreach ($pool in $configBlock.IISAppPools) {
                Invoke-WinDSCStep -ScriptName 'Ensure-AppPool.ps1' -Parameters @{ Config = $pool; SvcAccount = $SvcAccount; SvcAccountPwd = $SvcAccountPwd } -Resource 'AppPool' -Name $pool.Name
            }
        }

        # 2. Apply Certificates (before the sites, so https bindings can use them)
        if ($configBlock.Certificates) {
            Write-Host "Processing Certificates..." -ForegroundColor Cyan
            $certificateParameters = @{ Config = @($configBlock.Certificates) }
            if ($CertificateFolder) { $certificateParameters.CertificateFolder = $CertificateFolder }
            Invoke-WinDSCStep -ScriptName 'Ensure-Certs.ps1' -Parameters $certificateParameters -Resource 'Certificate' -Name '(all)'
        }

        # 3. Apply Directories
        if ($configBlock.Directories) {
            Write-Host "Processing Directories..." -ForegroundColor Cyan
            foreach ($dir in $configBlock.Directories) {
                Invoke-WinDSCStep -ScriptName 'Ensure-Directory.ps1' -Parameters @{ Config = $dir } -Resource 'Directory' -Name $dir.Path
            }
        }

        # 4. Apply WebSites
        if ($configBlock.IISWebSites) {
            Write-Host "Processing WebSites..." -ForegroundColor Cyan
            foreach ($site in $configBlock.IISWebSites) {
                Invoke-WinDSCStep -ScriptName 'Ensure-Website.ps1' -Parameters @{ Config = $site } -Resource 'Website' -Name $site.SiteName
            }
        }

        # 5. Apply Hosts file entries
        if ($configBlock.Hosts) {
            Write-Host "Processing Hosts file entries..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-Hosts.ps1' -Parameters @{ Config = $configBlock } -Resource 'HostsFile' -Name '(all)'
        }

        # 6. Apply Event Logs
        if ($configBlock.EventLogs) {
            Write-Host "Processing Event Logs..." -ForegroundColor Cyan
            Invoke-WinDSCStep -ScriptName 'Ensure-EventLog.ps1' -Parameters @{ Config = $configBlock.EventLogs } -Resource 'EventLogSource' -Name '(all)'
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
        if ($r.RestartNeeded) { Write-Host "    restart needed to finish" -ForegroundColor Yellow }
    }

    $verb = if ($WhatIfPreference) { 'would change' } else { 'changed' }
    Write-Host ""
    Write-Host ("{0} {1}, {2} unchanged, {3} failed." -f $changedCount, $verb, $unchangedCount, $failedCount)
    if ($WhatIfPreference) {
        Write-Host "WhatIf: nothing was changed." -ForegroundColor Yellow
    }
}

$outcome = if (-not $matchFound) { 'NoConfiguration' } elseif ($failedCount -gt 0) { 'Failed' } else { 'Succeeded' }

# Report a needed restart, and restart with -AllowReboot. At least 15 seconds later, so
# the report, the event and the log (with token values hidden) are finished first. A
# restart that cannot be scheduled fails the run, and the record says why.
$restartError = $null
try {
    [void](Invoke-WinDSCRestartPolicy -Results $results -AllowReboot:$AllowReboot -DelaySeconds ([Math]::Max($RebootDelaySeconds, 15)))
} catch {
    $restartError = "The restart could not be scheduled: $_"
    Write-Host $restartError -ForegroundColor Red
}
if ($restartError) { $outcome = 'Failed' }
Save-WinDSCRunRecord -Outcome $outcome -Message $restartError

if (-not $matchFound) {
    Write-Warning "No configuration found for machine: $currentMachine$roleText in $ConfigurationPath"
    if ($restartError) { Exit-WinDSCRun -ExitCode 1 -Outcome $outcome }
} elseif ($failedCount -gt 0 -or $restartError) {
    if ($failedCount -gt 0) { Write-Host "Configuration finished with $failedCount failed resource(s)." -ForegroundColor Red }
    Exit-WinDSCRun -ExitCode 1 -Outcome $outcome
} elseif ($WhatIfPreference) {
    if ($changedCount -gt 0 -and $env:TF_BUILD) {
        # In Azure DevOps, a plan run that finds differences (drift, on a scheduled run)
        # shows as "succeeded with issues" and lists the server, so it is noticed (review I9).
        Write-Host "##vso[task.logissue type=warning]$changedCount resource(s) on $currentMachine differ from the configuration."
        Write-Host '##vso[task.complete result=SucceededWithIssues;]'
    }
    Write-Host "WhatIf run complete." -ForegroundColor Green
} else {
    Write-Host "Configuration applied successfully." -ForegroundColor Green
}

Exit-WinDSCRun -ExitCode 0 -Outcome $outcome
