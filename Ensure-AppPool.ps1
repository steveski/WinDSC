<#
.SYNOPSIS
    Ensures an IIS Application Pool exists with specified settings. Supports -WhatIf.

.PARAMETER Config
    A hashtable or custom object containing the App Pool configuration.
    Expected structure:
    {
        "Name": "Pool1",
        "ManagedRuntimeVersion": "v4.0",
        "ManagedPipelineMode": "Integrated",
        "AdvancedSettings": { "StartMode": "AlwaysRunning" }
    }
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccount,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccountPwd

)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')
Import-Module WebAdministration -ErrorAction SilentlyContinue

$poolName = $Config.Name
$poolPath = "IIS:\AppPools\$poolName"
Write-Verbose "Ensuring AppPool: $poolName"

$result = New-WinDSCResult -Resource 'AppPool' -Name $poolName
$ensure = if ($Config.Ensure) { $Config.Ensure } else { "Present" }

# 1. Ensure AppPool Exists or Absent
if ($ensure -eq "Absent") {
    if (Test-Path $poolPath) {
        if ($PSCmdlet.ShouldProcess($poolName, "Remove app pool")) {
            Remove-WebAppPool -Name $poolName
        }
        Add-WinDSCChange -Result $result -Description "Removed app pool"
    }
    Complete-WinDSCResult -Result $result
    return
}

if (-not (Test-Path $poolPath)) {
    if ($PSCmdlet.ShouldProcess($poolName, "Create app pool")) {
        Write-Verbose "AppPool does not exist. Creating: $poolName"
        New-WebAppPool -Name $poolName | Out-Null
    }
    Add-WinDSCChange -Result $result -Description "Created app pool"

    if (-not (Test-Path $poolPath)) {
        # Only under -WhatIf: the pool was not created, so its settings cannot be compared.
        Add-WinDSCChange -Result $result -Description "Apply the configured settings to the new app pool"
        Complete-WinDSCResult -Result $result
        return
    }
}

# 2. Set Basic Settings
$pool = Get-Item $poolPath
$basicChanges = @()

# Only manage properties the configuration actually specifies. An omitted property
# must leave the pool unchanged rather than reset it (e.g. to No Managed Code).
# Note: ManagedRuntimeVersion "" is a real value (No Managed Code), so test for the
# property's presence, not its truthiness.
$basicProperties = [ordered]@{
    ManagedRuntimeVersion = 'managedRuntimeVersion'
    Enable32BitAppOnWin64 = 'enable32BitAppOnWin64'
    ManagedPipelineMode   = 'managedPipelineMode'
}

foreach ($configName in $basicProperties.Keys) {
    $configProperty = $Config.PSObject.Properties[$configName]
    if ($null -eq $configProperty -or $null -eq $configProperty.Value) { continue }

    $iisName = $basicProperties[$configName]
    $desired = $configProperty.Value
    if ([string]$pool.$iisName -ne [string]$desired) {
        $basicChanges += "Set $iisName from '$($pool.$iisName)' to '$desired'"
        $pool.$iisName = $desired
    }
}

if ($basicChanges.Count -gt 0) {
    if ($PSCmdlet.ShouldProcess($poolName, ($basicChanges -join '; '))) {
        $pool | Set-Item
    }
    foreach ($change in $basicChanges) {
        Add-WinDSCChange -Result $result -Description $change
    }
}

# 3. Handle Advanced Settings
$advSettings = $Config.AdvancedSettings

if ($advSettings) {
    foreach ($property in $advSettings.PSObject.Properties) {
        $propName = $property.Name
        $propValue = Convert-ToHashtable -Obj $property.Value

        # Skip empty properties
        if ([string]::IsNullOrWhiteSpace($propName)) { continue }

        # Auto-correct PascalCase to camelCase for the IIS provider
        # e.g. "StartMode" -> "startMode", "ProcessModel.idleTimeout" -> "processModel.idleTimeout"
        if ($propName[0] -cmatch '[A-Z]') {
            $propName = [char]::ToLower($propName[0]) + $propName.Substring(1)
        }

        if ($propName -match "/") {
            # It's an explicit WebConfiguration path under this pool's <add> element, e.g.
            #   system.applicationHost/applicationPools/add.autoStart
            #   system.applicationHost/applicationPools/add/processModel.idleTimeout
            # Split at the last '.' or '/' (same rule as Ensure-Website.ps1), then put
            # the [@name='pool'] predicate on the <add> element, not on the last element.
            $parts = Split-WinDSCConfigurationPath -Path $propName
            $poolElementPattern = '^(system\.applicationHost/applicationPools/add)(/.*)?$'
            if (-not $parts -or $parts.Filter -notmatch $poolElementPattern) {
                Add-WinDSCFailure -Result $result -Message "App pool configuration path '$propName' must start with 'system.applicationHost/applicationPools/add'. Use a dotted property name (e.g. 'processModel.idleTimeout') for everything else."
                continue
            }
            $location = @{
                PSPath = "IIS:\"
                Filter = "$($Matches[1])[@name='$poolName']$($Matches[2])"
                Name   = $parts.Name
            }
        } else {
            $location = @{ Path = $poolPath; Name = $propName }
        }

        Set-WinDSCIISProperty -Result $result -Location $location -Value $propValue -Description "$propName on app pool '$poolName'"
    }
}

# 4 Set AppPool Identity if provided
$IdentityName = $Config.IdentityName
if ($SvcAccount -and $SvcAccount -eq $IdentityName) {
    # Compare first: setting the identity recycles the pool, so only do it when the
    # account, identity type or password differs. The password is never shown.
    $identityIsCurrent = $false
    try {
        $currentUser = [string](Get-ItemProperty -Path $poolPath -Name processModel.userName -ErrorAction Stop)
        $currentType = [string](Get-ItemProperty -Path $poolPath -Name processModel.identityType -ErrorAction Stop)
        $currentPwd  = [string](Get-ItemProperty -Path $poolPath -Name processModel.password -ErrorAction Stop)
        $identityIsCurrent = ($currentUser -eq $SvcAccount) -and
                             ($currentType -in @('SpecificUser', '3')) -and
                             ($currentPwd -ceq $SvcAccountPwd)
        $currentPwd = $null
    } catch {
        Write-Verbose "Could not read the identity of app pool '$poolName'; it will be set. $_"
    }

    if ($identityIsCurrent) {
        Write-Verbose "App pool '$poolName' already runs as '$SvcAccount'"
    } else {
        $description = "Set identity to '$SvcAccount'"
        if ($PSCmdlet.ShouldProcess($poolName, $description)) {
            try {
                Set-ItemProperty -Path $poolPath -Name processModel -Value @{ userName = "$SvcAccount"; password = "$SvcAccountPwd"; identityType = 3 } -ErrorAction Stop
                Add-WinDSCChange -Result $result -Description $description
            } catch {
                Add-WinDSCFailure -Result $result -Message "Failed to set the identity of app pool '$poolName' to '$SvcAccount': $($_.Exception.Message)"
            }
        } else {
            Add-WinDSCChange -Result $result -Description $description
        }
    }
}

Complete-WinDSCResult -Result $result
