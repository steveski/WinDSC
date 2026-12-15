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
        "IdentityName": "DOMAIN\\svc-app1",
        "PasswordKey": "SvcApp1Pwd",
        "AdvancedSettings": { "StartMode": "AlwaysRunning" }
    }

    IdentityName is an account (DOMAIN\user), or one of the built-in identities
    ApplicationPoolIdentity, NetworkService, LocalService or LocalSystem. An account
    needs PasswordKey: the name of the environment variable, or SecretManagement
    secret, that holds its password. Each pool can have its own account.

.PARAMETER SvcAccount
    Deprecated. Used only for a pool whose IdentityName equals it and that has no
    PasswordKey; the password is then SvcAccountPwd.

.PARAMETER SvcAccountPwd
    Deprecated, with SvcAccount.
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

# 4. Set the app pool identity, if configured
$identityName = [string]$Config.IdentityName

# identityType as IIS stores it: by name or, from some providers, by number.
$builtInIdentities = @{
    LocalSystem             = 0
    LocalService            = 1
    NetworkService          = 2
    ApplicationPoolIdentity = 4
}

if (-not $identityName) {
    Write-Verbose "No IdentityName for app pool '$poolName'; its identity is not managed"
} elseif ($builtInIdentities.ContainsKey($identityName)) {
    $identityName = ($builtInIdentities.Keys | Where-Object { $_ -eq $identityName })   # canonical casing
    $currentType = $null
    try {
        $currentType = [string](Get-ItemProperty -Path $poolPath -Name processModel.identityType -ErrorAction Stop)
    } catch {
        Write-Verbose "Could not read the identity type of app pool '$poolName'; it will be set. $_"
    }

    if ($currentType -in @($identityName, [string]$builtInIdentities[$identityName])) {
        Write-Verbose "App pool '$poolName' already runs as $identityName"
    } else {
        $description = "Set identity to $identityName"
        if ($PSCmdlet.ShouldProcess($poolName, $description)) {
            try {
                Set-ItemProperty -Path $poolPath -Name processModel.identityType -Value $identityName -ErrorAction Stop
                Add-WinDSCChange -Result $result -Description $description
            } catch {
                Add-WinDSCFailure -Result $result -Message "Failed to set the identity of app pool '$poolName' to ${identityName}: $($_.Exception.Message)"
            }
        } else {
            Add-WinDSCChange -Result $result -Description $description
        }
    }
} else {
    # A specific account. Its password comes from the pool's PasswordKey or, for older
    # configurations, from the deprecated -SvcAccount/-SvcAccountPwd parameters.
    $password = $null
    if ($Config.PasswordKey) {
        $password = Get-WinDSCSecret -Name $Config.PasswordKey
        if ([string]::IsNullOrEmpty($password)) {
            Add-WinDSCFailure -Result $result -Message "App pool '$poolName': no password found for '$identityName'. Set an environment variable or SecretManagement secret named '$($Config.PasswordKey)' (the pool's PasswordKey)."
        }
    } elseif ($SvcAccount -and $SvcAccount -eq $identityName) {
        $password = $SvcAccountPwd
        if ([string]::IsNullOrEmpty($password)) {
            Add-WinDSCFailure -Result $result -Message "App pool '$poolName': -SvcAccount '$identityName' was given without a password."
        }
    } else {
        Add-WinDSCFailure -Result $result -Message "App pool '$poolName': IdentityName '$identityName' needs a PasswordKey, the name of the environment variable or SecretManagement secret that holds the account's password."
    }

    if (-not [string]::IsNullOrEmpty($password)) {
        # Compare first: setting the identity recycles the pool, so only do it when the
        # account, identity type or password differs. The password is never shown.
        $identityIsCurrent = $false
        try {
            $currentUser = [string](Get-ItemProperty -Path $poolPath -Name processModel.userName -ErrorAction Stop)
            $currentType = [string](Get-ItemProperty -Path $poolPath -Name processModel.identityType -ErrorAction Stop)
            $currentPwd  = [string](Get-ItemProperty -Path $poolPath -Name processModel.password -ErrorAction Stop)
            $identityIsCurrent = ($currentUser -eq $identityName) -and
                                 ($currentType -in @('SpecificUser', '3')) -and
                                 ($currentPwd -ceq $password)
            $currentPwd = $null
        } catch {
            Write-Verbose "Could not read the identity of app pool '$poolName'; it will be set. $_"
        }

        if ($identityIsCurrent) {
            Write-Verbose "App pool '$poolName' already runs as '$identityName'"
        } else {
            $description = "Set identity to '$identityName'"
            if ($PSCmdlet.ShouldProcess($poolName, $description)) {
                try {
                    Set-ItemProperty -Path $poolPath -Name processModel -Value @{ userName = $identityName; password = $password; identityType = 3 } -ErrorAction Stop
                    Add-WinDSCChange -Result $result -Description $description
                } catch {
                    Add-WinDSCFailure -Result $result -Message "Failed to set the identity of app pool '$poolName' to '$identityName': $($_.Exception.Message)"
                }
            } else {
                Add-WinDSCChange -Result $result -Description $description
            }
        }
        $password = $null
    }
}

Complete-WinDSCResult -Result $result
