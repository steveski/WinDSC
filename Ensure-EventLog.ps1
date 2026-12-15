<#
.SYNOPSIS
    Ensures specific Event Log Sources and Logs exist in Windows.

.DESCRIPTION
    Reads an EventLogs dictionary/object from the configuration. 
    Keys are the SourceNames. Values are hashtables defining the LogName and other potential properties.
    If the SourceName does not exist, it will be created.

.PARAMETER Config
    A hashtable or custom object containing 'EventLogs'.
    Expected structure:
    {
        "MyCustomAppSource": {
            "LogName": "Application"
        },
        "AnotherSource": {
            "LogName": "MyCustomLog"
        }
    }

    Supports -WhatIf.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

# Ensure the config we received handles PowerShell's PSCustomObject gracefully
$eventLogsObject = $Config

# Iterate through the properties of the object (Keys are SourceNames, Values are properties)
foreach ($property in $eventLogsObject.PSObject.Properties) {
    if ([string]::IsNullOrWhiteSpace($property.Name)) { continue }

    $sourceName = $property.Name
    $logProps = $property.Value
    
    # Extract properties safely handles PSCustomObject or Hashtable
    $logName = if ($logProps -is [System.Management.Automation.PSCustomObject]) { $logProps.LogName } else { $logProps["LogName"] }
    
    # Default to Application log if not specified
    if (-not $logName) {
        $logName = "Application"
    }

    $ensure = if ($logProps -is [System.Management.Automation.PSCustomObject]) { $logProps.Ensure } else { $logProps["Ensure"] }
    if (-not $ensure) { $ensure = "Present" }

    Write-Verbose "Ensuring Event Log Source: '$sourceName' in Log: '$logName' (Ensure: $ensure)"
    $result = New-WinDSCResult -Resource 'EventLogSource' -Name $sourceName

    if ($ensure -eq "Absent") {
        try {
            if ([System.Diagnostics.EventLog]::SourceExists($sourceName)) {
                if ($PSCmdlet.ShouldProcess($sourceName, "Remove event log source")) {
                    [System.Diagnostics.EventLog]::DeleteEventSource($sourceName)
                }
                Add-WinDSCChange -Result $result -Description "Removed event log source"
            }
        } catch {
            Add-WinDSCFailure -Result $result -Message "Failed to remove Event Log source '$sourceName'. Error: $_"
        }
        Complete-WinDSCResult -Result $result
        continue
    }

    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($sourceName)) {
            if ($PSCmdlet.ShouldProcess($sourceName, "Create event log source in log '$logName'")) {
                New-EventLog -LogName $logName -Source $sourceName -ErrorAction Stop
            }
            Add-WinDSCChange -Result $result -Description "Created event log source in log '$logName'"
        } else {
            # Check if existing source is associated with the correct log
            $existingLog = [System.Diagnostics.EventLog]::LogNameFromSourceName($sourceName, ".")
            if ($existingLog -ne $logName) {
                Add-WinDSCFailure -Result $result -Message "Source '$sourceName' exists but is associated with log '$existingLog', not the requested '$logName'. Moving a source means deleting it first, which this script does not do automatically."
            } else {
                Write-Verbose "Event Source '$sourceName' already exists and is associated with Log '$logName'."
            }
        }
    } catch {
        Add-WinDSCFailure -Result $result -Message "Failed to ensure Event Log source '$sourceName'. Ensure the script is running as Administrator. Error: $_"
    }
    Complete-WinDSCResult -Result $result

    # The user request mentioned EventId and Level, which implies they want to *write* an event,
    # but the task of a DSC configuration is usually to *create* the structure (the log/source).
    # Writing actual events like a test message can be problematic if run repeatedly, but if the user wants it to log a config message:
    
    $eventId = if ($logProps -is [System.Management.Automation.PSCustomObject]) { $logProps.EventId } else { $logProps["EventId"] }
    $level = if ($logProps -is [System.Management.Automation.PSCustomObject]) { $logProps.Level } else { $logProps["Level"] }

    # EventId and Level are accepted but deliberately not used: writing a test event on
    # every run would spam the log. The source is ready to receive events.
    if ($eventId -and $level) {
        Write-Verbose "Configuration defines EventId $eventId and Level $level. Not writing test event to avoid log spam, but source is ready to receive them."
    }
}
