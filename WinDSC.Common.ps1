<#
.SYNOPSIS
    Shared helpers for the WinDSC scripts: per-resource results for the run summary.

.DESCRIPTION
    Dot-sourced by Apply-DesiredStateConfiguration.ps1 and by every Ensure-*.ps1 script.

    Each Ensure script creates one result for each resource it manages (a folder, an
    app pool, a site...). It records every change it makes, or would make under
    -WhatIf, and every failure, then completes the result. While the orchestrator is
    running, completed results are added to its $WinDSCRunResults list and shown in
    the summary at the end of the run. A script run on its own just reports through
    Write-Verbose.

    Status values:
      Unchanged  the resource was already in the desired state
      Changed    at least one change was made (under -WhatIf: would be made)
      Failed     at least one part of the resource could not be applied
#>

function New-WinDSCResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates an in-memory object only.')]
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Resource,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name
    )

    [pscustomobject]@{
        PSTypeName = 'WinDSC.Result'
        Resource   = $Resource
        Name       = $Name
        Status     = 'Unchanged'
        Changes    = New-Object System.Collections.Generic.List[string]
        Errors     = New-Object System.Collections.Generic.List[string]
    }
}

# Records a change. Call it whether or not ShouldProcess allowed the change, so that a
# -WhatIf run lists what would be changed.
function Add-WinDSCChange {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    $Result.Changes.Add($Description)
    if ($Result.Status -eq 'Unchanged') { $Result.Status = 'Changed' }
}

# Records a failure and shows it as a warning. The script carries on with the rest of
# the resource; the orchestrator's exit code reports the failure at the end of the run.
function Add-WinDSCFailure {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $Result.Errors.Add($Message)
    $Result.Status = 'Failed'
    Write-Warning $Message
}

# Compares a current IIS value with the configured one. Best effort: values are compared
# as strings, case-insensitively, so True/"true", 100/"100" and a TimeSpan/"00:20:00"
# all match. Collections and hashtables cannot be compared and always count as different.
function Test-WinDSCValueEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowNull()] [object]$Current,
        [AllowNull()] [object]$Desired
    )

    if ($Desired -is [System.Collections.IDictionary] -or
        ($Desired -is [System.Collections.IEnumerable] -and $Desired -isnot [string])) {
        return $false
    }

    # The IIS provider often returns a ConfigurationAttribute; its .Value is the setting.
    if ($null -ne $Current -and $Current -isnot [string] -and $null -ne $Current.PSObject.Properties['Value']) {
        $Current = $Current.Value
    }

    return ([string]$Current -eq [string]$Desired)
}

# Sets one IIS property if it differs from the configured value, and records the change
# or failure. $Location holds the parameters that address the property:
#   item property:        @{ Path = 'IIS:\AppPools\Pool1'; Name = 'startMode' }
#   configuration path:   @{ PSPath = 'IIS:\'; Location = 'Site1'; Filter = '...'; Name = '...' }
# Item properties use Get-/Set-ItemProperty, configuration paths use
# Get-/Set-WebConfigurationProperty.
function Set-WinDSCIISProperty {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [hashtable]$Location,

        [AllowNull()]
        [object]$Value,

        # What the property is, for messages, e.g. "startMode on app pool 'Pool1'"
        [Parameter(Mandatory = $true)]
        [string]$Description,

        # Do not show the value in messages (passwords, machine keys).
        [switch]$Secret
    )

    $isItemProperty = $Location.ContainsKey('Path')

    $current = $null
    try {
        if ($isItemProperty) {
            $current = Get-ItemProperty @Location -ErrorAction Stop
        } else {
            $current = Get-WebConfigurationProperty @Location -ErrorAction Stop
        }
    } catch {
        # Unreadable (for example a misspelt property): treat it as different, so the
        # set below runs and reports the real error.
        Write-Verbose "Could not read $Description; it will be set. $_"
    }

    if (Test-WinDSCValueEqual -Current $current -Desired $Value) {
        Write-Verbose "$Description is already set"
        return
    }

    $shownValue = if ($Secret) { '(hidden)' } elseif ($Value -is [System.Collections.IDictionary] -or ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string])) { '(collection)' } else { "'$Value'" }
    $change = "Set $Description to $shownValue"

    if ($PSCmdlet.ShouldProcess($Description, "Set to $shownValue")) {
        try {
            if ($isItemProperty) {
                Set-ItemProperty @Location -Value $Value -ErrorAction Stop
            } else {
                Set-WebConfigurationProperty @Location -Value $Value -ErrorAction Stop
            }
            Add-WinDSCChange -Result $Result -Description $change
        } catch {
            Add-WinDSCFailure -Result $Result -Message "Failed to set ${Description}. Check the property name and casing. Error: $_"
        }
    } else {
        Add-WinDSCChange -Result $Result -Description $change
    }
}

# Splits an IIS configuration path such as
#   system.webServer/security/authentication/anonymousAuthentication.enabled
# into the filter (everything before the last '.' or '/') and the property name.
# Returns $null when there is no separator.
function Split-WinDSCConfigurationPath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $splitIndex = [Math]::Max($Path.LastIndexOf('.'), $Path.LastIndexOf('/'))
    if ($splitIndex -lt 1) { return $null }

    [pscustomobject]@{
        Filter = $Path.Substring(0, $splitIndex)
        Name   = $Path.Substring($splitIndex + 1)
    }
}

# Turns parsed-JSON objects into hashtables, recursively, as the IIS cmdlets expect
# for collection values.
function Convert-ToHashtable {
    param([Parameter(Mandatory = $true)] [AllowNull()] $Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [array]) {
        $arr = @()
        foreach ($item in $Obj) { $arr += Convert-ToHashtable -Obj $item }
        return $arr
    } elseif ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $hash = @{}
        foreach ($prop in $Obj.PSObject.Properties) {
            $hash[$prop.Name] = Convert-ToHashtable -Obj $prop.Value
        }
        return $hash
    }
    return $Obj
}

# Hands the result to the orchestrator's list, if the script was called by it.
function Complete-WinDSCResult {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result
    )

    # Found through PowerShell's dynamic scoping: the variable lives in the
    # orchestrator's scope, which is a parent of the calling Ensure script's scope.
    $collector = Get-Variable -Name WinDSCRunResults -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $collector) {
        $collector.Add($Result)
    }

    Write-Verbose ("{0} '{1}': {2}" -f $Result.Resource, $Result.Name, $Result.Status)
}
