<#
.SYNOPSIS
    Ensures an IIS Application Pool exists with specified settings.

.PARAMETER Config
    A hashtable or custom object containing the App Pool configuration.
    Expected structure:
    {
        "Name": "Pool1",
        "ManagedRuntimeVersion": "v4.0",
        "ManagedPipelineMode": "Integrated",
        "AdvancancedSettings": { "StartMode": "AlwaysRunning" } 
        # Note: Typo 'AdvancancedSettings' in source JSON is handled.
    }
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config,
    
    [Parameter(Mandatory = $false)]
    [string]$SvcAccount,
    
    [Parameter(Mandatory = $false)]
    [string]$SvcAccountPwd

)

Import-Module WebAdministration -ErrorAction SilentlyContinue

$poolName = $Config.Name
Write-Verbose "Ensuring AppPool: $poolName"

$ensure = if ($Config.Ensure) { $Config.Ensure } else { "Present" }

# 1. Ensure AppPool Exists or Absent
if ($ensure -eq "Absent") {
    if (Test-Path "IIS:\AppPools\$poolName") {
        Write-Verbose "Removing AppPool: $poolName"
        Remove-WebAppPool -Name $poolName
    }
    return
}

if (-not (Test-Path "IIS:\AppPools\$poolName")) {
    Write-Verbose "AppPool does not exist. Creating: $poolName"
    New-WebAppPool -Name $poolName
}

# 2. Set Basic Settings
$pool = Get-Item "IIS:\AppPools\$poolName"
$changes = $false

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
        Write-Verbose "Setting $iisName from '$($pool.$iisName)' to '$desired'"
        $pool.$iisName = $desired
        $changes = $true
    }
}

if ($changes) {
    $pool | Set-Item
}

# 3. Handle Advanced Settings
$advSettings = $Config.AdvancedSettings

if ($advSettings) {
    # Convert CustomObject to a Hashtable to easily iterate properties if needed, 
    # or use PSMemberInfo
    # Helper to deeply resolve JSON PSCustomObjects to Hashtables
    function Convert-ToHashtable {
        param([Parameter(Mandatory=$true)] [AllowNull()] $Obj)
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

    foreach ($property in $advSettings.PSObject.Properties) {
        $propName = $property.Name
        $propValue = Convert-ToHashtable -Obj $property.Value

        # Skip empty properties
        if (-not [string]::IsNullOrWhiteSpace($propName)) {
            
            # Auto-correct PascalCase to camelCase for the IIS provider
            # e.g. "StartMode" -> "startMode", "ProcessModel.idleTimeout" -> "processModel.idleTimeout"
            if ($propName[0] -cmatch '[A-Z]') {
                $propName = [char]::ToLower($propName[0]) + $propName.Substring(1)
            }

            Write-Verbose "Dynamically setting advanced property '$propName' on AppPool '$poolName'"
            try {
                if ($propName -match "/") {
                    # It's an explicit WebConfiguration path under this pool's <add> element, e.g.
                    #   system.applicationHost/applicationPools/add.autoStart
                    #   system.applicationHost/applicationPools/add/processModel.idleTimeout
                    # Split at the last '.' or '/' (same rule as Ensure-Website.ps1), then put
                    # the [@name='pool'] predicate on the <add> element, not on the last element.
                    $splitIndex = [Math]::Max($propName.LastIndexOf('.'), $propName.LastIndexOf('/'))
                    $filter = $propName.Substring(0, $splitIndex)
                    $name = $propName.Substring($splitIndex + 1)

                    $poolElementPattern = '^(system\.applicationHost/applicationPools/add)(/.*)?$'
                    if ($filter -match $poolElementPattern) {
                        $filter = "$($Matches[1])[@name='$poolName']$($Matches[2])"
                        Set-WebConfigurationProperty -PSPath "IIS:\" -Filter $filter -Name $name -Value $propValue -ErrorAction Stop
                    } else {
                        Write-Warning "App pool configuration path '$propName' must start with 'system.applicationHost/applicationPools/add'. Use a dotted property name (e.g. 'processModel.idleTimeout') for everything else."
                        continue
                    }
                } else {
                    Set-ItemProperty "IIS:\AppPools\$poolName" -Name $propName -Value $propValue -ErrorAction Stop
                }
                Write-Host "Set $propName on $poolName successfully" -ForegroundColor Green
            } catch {
                Write-Warning "Failed to set property '$propName' on AppPool '$poolName'. Check property spelling/casing! Error: $_"
            }
        }
    }
}

# 4 Set AppPool Identity if provided
$IdentityName = $Config.IdentityName
if (($SvcAccount -eq $IdentityName) -and (Test-Path "IIS:\AppPools\$poolName")) {
    Write-Host "Setting App Pool Identity for pool '$poolName' to '$SvcAccount'"
    Set-ItemProperty -Path "IIS:\AppPools\$poolName" -Name processModel -Value @{ userName = "$SvcAccount"; password = "$SvcAccountPwd"; identityType = 3 }

}

