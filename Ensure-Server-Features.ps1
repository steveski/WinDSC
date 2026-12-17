<#
.SYNOPSIS
    Ensures specific Windows Server Features are enabled or disabled.

.DESCRIPTION
    Checks the installation state of specified Windows Server Features.
    If a feature should be enabled and is not, it is installed.
    If a feature should be disabled and is, it is uninstalled. Its files are kept, so it
    can be installed again without installation media, unless the block sets
    "RemoveFeatureFiles": true (Uninstall-WindowsFeature -Remove).

.PARAMETER Config
    A hashtable or custom object containing 'EnabledFeatures' and 'DisabledFeatures' arrays.
    Expected structure:
    {
        "EnabledFeatures": [ "Web-Static-Content" ],
        "DisabledFeatures": [ "DHCP" ]
    }

    Supports -WhatIf. A feature change that needs a restart marks the feature's result
    with RestartNeeded (review I7): the orchestrator reports it at the end of the run,
    and restarts the server when run with -AllowReboot.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

if (-not (Get-Module -Name ServerManager -ListAvailable)) {
    $result = New-WinDSCResult -Resource 'Features' -Name 'ServerManager'
    Add-WinDSCFailure -Result $result -Message "ServerManager module is not available, so Windows features cannot be managed. This is expected if not running on Windows Server."
    Complete-WinDSCResult -Result $result
    return
}
Import-Module ServerManager -ErrorAction SilentlyContinue

# Ensure we have arrays
$enabled = if ($Config.EnabledFeatures) { @($Config.EnabledFeatures) } else { @() }
$disabled = if ($Config.DisabledFeatures) { @($Config.DisabledFeatures) } else { @() }

# Process Enabled Features
foreach ($feature in $enabled) {
    if ([string]::IsNullOrWhiteSpace($feature)) { continue }
    
    $result = New-WinDSCResult -Resource 'Feature' -Name $feature
    try {
        $state = Get-WindowsFeature -Name $feature -ErrorAction Stop
        if (-not $state) {
            Add-WinDSCFailure -Result $result -Message "Feature '$feature' does not exist."
        } elseif ("$($state.InstallState)" -eq 'InstallPending') {
            # Installed, waiting for a restart: installing again would change nothing.
            Set-WinDSCRestartNeeded -Result $result -Reason "Feature '$feature' is installed and waiting for a restart to finish."
        } elseif ("$($state.InstallState)" -ne "Installed") {
            if ($PSCmdlet.ShouldProcess($feature, "Install Windows feature")) {
                $installResult = Install-WindowsFeature -Name $feature -IncludeManagementTools -ErrorAction Stop
                if ($installResult -and -not $installResult.Success) {
                    throw "Install-WindowsFeature did not succeed (exit code $($installResult.ExitCode))."
                }
                if ($installResult -and [string]$installResult.RestartNeeded -eq 'Yes') {
                    Set-WinDSCRestartNeeded -Result $result -Reason "Feature '$feature' needs a restart to finish installing."
                }
            }
            Add-WinDSCChange -Result $result -Description "Installed feature"
        } else {
            Write-Verbose "Feature already enabled: $feature"
        }
    } catch {
        Add-WinDSCFailure -Result $result -Message "Could not enable feature '$feature'. Error: $_"
    }
    Complete-WinDSCResult -Result $result
}

# Process Disabled Features
foreach ($feature in $disabled) {
    if ([string]::IsNullOrWhiteSpace($feature)) { continue }

    $result = New-WinDSCResult -Resource 'Feature' -Name $feature
    try {
        $state = Get-WindowsFeature -Name $feature -ErrorAction Stop
        if (-not $state) {
            Add-WinDSCFailure -Result $result -Message "Feature '$feature' does not exist."
        } elseif ("$($state.InstallState)" -eq 'UninstallPending') {
            Set-WinDSCRestartNeeded -Result $result -Reason "Feature '$feature' is uninstalled and waiting for a restart to finish."
        } elseif ("$($state.InstallState)" -in @('Installed', 'InstallPending')) {
            # -Remove deletes the feature's files from the side-by-side store, so installing
            # it again needs installation media: only when asked for (review V12).
            $removeFiles = $Config.RemoveFeatureFiles -eq $true
            $action = if ($removeFiles) { "Uninstall Windows feature and remove its files" } else { "Uninstall Windows feature" }
            if ($PSCmdlet.ShouldProcess($feature, $action)) {
                $uninstallResult = Uninstall-WindowsFeature -Name $feature -Remove:$removeFiles -ErrorAction Stop
                if ($uninstallResult -and -not $uninstallResult.Success) {
                    throw "Uninstall-WindowsFeature did not succeed (exit code $($uninstallResult.ExitCode))."
                }
                if ($uninstallResult -and [string]$uninstallResult.RestartNeeded -eq 'Yes') {
                    Set-WinDSCRestartNeeded -Result $result -Reason "Feature '$feature' needs a restart to finish uninstalling."
                }
            }
            $description = if ($removeFiles) { "Uninstalled feature and removed its files" } else { "Uninstalled feature" }
            Add-WinDSCChange -Result $result -Description $description
        } else {
            Write-Verbose "Feature already disabled: $feature"
        }
    } catch {
        Add-WinDSCFailure -Result $result -Message "Could not disable feature '$feature'. Error: $_"
    }
    Complete-WinDSCResult -Result $result
}
