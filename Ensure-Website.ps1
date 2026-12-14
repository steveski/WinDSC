<#
.SYNOPSIS
    Ensures an IIS Website and its Web Applications exist with specified settings.

.PARAMETER Config
    A hashtable or custom object containing the Website configuration.
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config
)

Import-Module WebAdministration -ErrorAction SilentlyContinue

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

# Apply Global Server Advanced Settings if present
if ($Config.IISServerAdvancedSettings) {
    Write-Verbose "Applying IIS Server Advanced Settings"
    $advList = if ($Config.IISServerAdvancedSettings -is [array]) { $Config.IISServerAdvancedSettings } else { @($Config.IISServerAdvancedSettings) }

    foreach ($adv in $advList) {
        if ($adv) {
            foreach ($property in $adv.PSObject.Properties) {
                $propName = $property.Name
                $propValue = Convert-ToHashtable -Obj $property.Value
                
                if (-not [string]::IsNullOrWhiteSpace($propName)) {
                    if ($propName -match "/") {
                        $lastDotIndex = $propName.LastIndexOf('.')
                        $lastSlashIndex = $propName.LastIndexOf('/')
                        $splitIndex = [Math]::Max($lastDotIndex, $lastSlashIndex)
                        if ($splitIndex -gt -1) {
                            $filter = $propName.Substring(0, $splitIndex)
                            $name = $propName.Substring($splitIndex + 1)
                            
                            Write-Verbose "Setting Global WebConfiguration property '$name' in filter '$filter'"
                            try {
                                Set-WebConfigurationProperty -PSPath "MACHINE/WEBROOT" -Filter $filter -Name $name -Value $propValue -ErrorAction Stop
                                Write-Host "Set global $propName successfully" -ForegroundColor Green
                            } catch {
                                Write-Warning "Failed to set global property '$propName'. Error: $_"
                            }
                        } else {
                            Write-Warning "Global WebConfiguration property '$propName' must contain a dot separator."
                        }
                    } else {
                        Write-Warning "Global properties without a path ('/') are not supported yet: $propName"
                    }
                }
            }
        }
    }
    return # Exit early since this was just a global settings call
}

$siteName = $Config.SiteName
Write-Verbose "Ensuring Website: $siteName"


function Set-MachineKeyProperty {
    param (
        [string]$SitePath,
        [object]$MachineKeyConfig
    )

    foreach ($entry in $MachineKeyConfig) {
        if ($entry.Section -and $entry.Property) {
            $filter = $entry.Section
            $name = $entry.Property
            $propValue = $entry.Value

            Write-Verbose "Setting MachineKey property '$name' in section '$filter' for '$SitePath'"
            try {
                # Note: MachineKey settings usually need to be applied at the site/app level 
                # using the -Location parameter to update the web.config
                Set-WebConfigurationProperty -PSPath "$SitePath" `
                    -Filter $filter `
                    -Name $name `
                    -Value $propValue `
                    -ErrorAction Stop

                Write-Host "Set MachineKey $name on $SitePath successfully" -ForegroundColor Green
            } catch {
                Write-Warning "Failed to set MachineKey '$name' on '$SitePath'. Error: $_"
            }
        }
    }

}


# 1. Ensure Website Exists
$ensureSite = if ($Config.Ensure) { $Config.Ensure } else { "Present" }
if ($ensureSite -eq "Absent") {
    if (Test-Path "IIS:\Sites\$siteName") {
        Write-Verbose "Removing Website: $siteName"
        Remove-Website -Name $siteName
    }
    return
}

if (-not (Test-Path "IIS:\Sites\$siteName")) {
    Write-Verbose "Website does not exist. Creating: $siteName"
    
    # Needs at least one binding to create. Use the first one from config.
    $firstBinding = $Config.Bindings[0]
    $port = if ($firstBinding.Port) { $firstBinding.Port } else { 80 }
    $protocol = if ($firstBinding.Protocol) { $firstBinding.Protocol } else { "http" }
    # Empty (not "*") = all host names; this is also how the bindings check below
    # represents "no host header", so the created binding is recognised there.
    $hostHeader = if ($firstBinding.HostHeader) { $firstBinding.HostHeader } else { "" }

    # Ensure content path directory exists first (though Ensure-Directory should have run, duplication for safety)
    if (-not (Test-Path $Config.ContentPath)) { New-Item -Path $Config.ContentPath -ItemType Directory -Force | Out-Null }

    # New-Website only knows http and https (-Ssl). Without -Ssl it always creates an
    # http binding, so an https first binding used to become http on port 443.
    $newSiteParams = @{
        Name            = $siteName
        Port            = $port
        IPAddress       = "*"
        HostHeader      = $hostHeader
        PhysicalPath    = $Config.ContentPath
        ApplicationPool = $Config.AppPool
        Force           = $true
    }
    if ($protocol -eq "https") { $newSiteParams.Ssl = $true }

    New-Website @newSiteParams | Out-Null

    if ($protocol -notin @("http", "https")) {
        # e.g. net.tcp or ftp: New-Website created a placeholder http binding. Remove it;
        # the bindings step below adds the configured bindings with the right protocol.
        Write-Verbose "Removing placeholder http binding created for non-http first binding ($protocol)"
        Get-WebBinding -Name $siteName | Remove-WebBinding
    }
} else {
    # Update Physical Path if changed
    $site = Get-Item "IIS:\Sites\$siteName"
    if ($site.physicalPath -ne $Config.ContentPath) {
        Set-ItemProperty "IIS:\Sites\$siteName" -Name physicalPath -Value $Config.ContentPath
        Write-Verbose "Updated PhysicalPath for $siteName"
    }
    
    # Update AppPool if changed
    if ($site.applicationPool -ne $Config.AppPool) {
        Set-ItemProperty "IIS:\Sites\$siteName" -Name applicationPool -Value $Config.AppPool
        Write-Verbose "Updated AppPool for $siteName"
    }
}

# 2. Ensure Bindings
# Strategy: Add missing bindings and remove extra bindings not in config
$existingBindings = Get-WebBinding -Name $siteName

# Keep track of which bindings should exist based on config
$desiredBindings = @()

foreach ($binding in $Config.Bindings) {
    if ($binding -is [System.Management.Automation.PSCustomObject]) {
        # if it's a parsed object from JSON
        $protocol = $binding.Protocol
        $port = $binding.Port
        $hostHeader = $binding.HostHeader
    } else {
        # if it's a hashtable
        $protocol = $binding["Protocol"]
        $port = $binding["Port"]
        $hostHeader = $binding["HostHeader"]
    }

    if (-not $hostHeader) { $hostHeader = "" }
    
    # Store a normalized form to compare later
    $bindingInfo = "$protocol`:$port`:$hostHeader"
    $desiredBindings += $bindingInfo

    # Check if binding exists
    if ($protocol -and $port) {
        $exists = Get-WebBinding -Name $siteName -Protocol $protocol -Port $port -HostHeader $hostHeader
        if (-not $exists) {
            Write-Verbose ("Adding Binding: {0} {1}:{2}" -f $protocol, $hostHeader, $port)
            if ([string]::IsNullOrWhiteSpace($hostHeader)) {
                New-WebBinding -Name $siteName -Protocol $protocol -Port $port -IPAddress "*"
            } else {
                New-WebBinding -Name $siteName -Protocol $protocol -Port $port -HostHeader $hostHeader -IPAddress "*"
            }
        }
    }
}

# Now evaluate existing bindings to see if any should be removed
if ($existingBindings) {
    foreach ($exBind in $existingBindings) {
        # IIS module returns bindings with bindingInformation like "IP:Port:HostHeader"
        # Since IP might be * (or blank in IIS Manager which is * anyway), parse it out.
        $exBindInfoParts = $exBind.bindingInformation -split ":"
        $exPort = $exBindInfoParts[1]
        $exHostHeader = $exBindInfoParts[2]
        $exProtocol = $exBind.protocol

        if (-not $exHostHeader) { $exHostHeader = "" }
        if (-not $exPort) { $exPort = 80 } # Fallback port

        $exBindingKey = "$exProtocol`:$exPort`:$exHostHeader"

        # Check if the existing binding was in our desired list
        $found = $false
        foreach ($des in $desiredBindings) {
            # Simple case-insensitive match
            if ($des -eq $exBindingKey) {
                $found = $true
                break
            }
        }

        # Bindings that are not in the configuration are reported but NOT removed
        # (removal is not enabled; see docs/CODE_REVIEW.md B18 / I5).
        if (-not $found) {
            Write-Verbose ("Binding {0} {1}:{2} on '{3}' is not in the configuration; leaving it in place." -f $exProtocol, $exHostHeader, $exPort, $siteName)
        }
    }
}

# 3 Failed Request Tracing
if ($Config.FailedRequestTracing) {
    $frt = $Config.FailedRequestTracing
    Write-Verbose "Configuring Failed Request Tracing for Site '$siteName'"
    try {
        if ($null -ne $frt.Enabled) {
            Set-ItemProperty "IIS:\Sites\$siteName" -Name "traceFailedRequestsLogging.enabled" -Value $frt.Enabled -ErrorAction Stop
            Write-Host "Set traceFailedRequestsLogging.enabled on $siteName to $($frt.Enabled)" -ForegroundColor Green
        }
        if ($frt.LogDirectory) {
            Set-ItemProperty "IIS:\Sites\$siteName" -Name "traceFailedRequestsLogging.directory" -Value $frt.LogDirectory -ErrorAction Stop
            Write-Host "Set traceFailedRequestsLogging.directory on $siteName successfully" -ForegroundColor Green
        }
        if ($null -ne $frt.MaxTraceFiles) {
            Set-ItemProperty "IIS:\Sites\$siteName" -Name "traceFailedRequestsLogging.maxLogFiles" -Value $frt.MaxTraceFiles -ErrorAction Stop
            Write-Host "Set traceFailedRequestsLogging.maxLogFiles on $siteName to $($frt.MaxTraceFiles)" -ForegroundColor Green
        }
    } catch {
        Write-Warning "Failed to configure Failed Request Tracing on Site '$siteName'. Check properties! Error: $_"
    }
}

# 4 Advanced Settings
if ($Config.AdvancedSettings) {
    # JSON might have AdvancedSettings as an array of objects or a single object.
    $advList = if ($Config.AdvancedSettings -is [array]) { $Config.AdvancedSettings } else { @($Config.AdvancedSettings) }

    foreach ($adv in $advList) {
        if ($adv) {
            foreach ($property in $adv.PSObject.Properties) {
                $propName = $property.Name
                $propValue = Convert-ToHashtable -Obj $property.Value
                
                if (-not [string]::IsNullOrWhiteSpace($propName)) {
                    
                    # Auto-correct PascalCase to camelCase for the IIS provider
                    if ($propName[0] -cmatch '[A-Z]') {
                        $propName = [char]::ToLower($propName[0]) + $propName.Substring(1)
                    }

                    # Some common "website" properties actually live under virtualDirectoryDefaults or applicationDefaults
                    if ($propName -match "^physicalPathCredential") {
                        $propName = "virtualDirectoryDefaults.$propName"
                    } elseif ($propName -match "^preloadEnabled") {
                        $propName = "applicationDefaults.$propName"
                    }

                    Write-Verbose "Dynamically setting advanced property '$propName' on Site '$siteName'"
                    try {
                        if ($propName -match "/") {
                            # It's an explicit WebConfiguration path (like system.webServer/security/authentication/...)
                            $lastDotIndex = $propName.LastIndexOf('.')
                            $lastSlashIndex = $propName.LastIndexOf('/')
                            $splitIndex = [Math]::Max($lastDotIndex, $lastSlashIndex)
                            if ($splitIndex -gt -1) {
                                $filter = $propName.Substring(0, $splitIndex)
                                $name = $propName.Substring($splitIndex + 1)
                                Set-WebConfigurationProperty -PSPath "IIS:\" -Location $siteName -Filter $filter -Name $name -Value $propValue -ErrorAction Stop
                            } else {
                                Write-Warning "WebConfiguration property '$propName' must contain a dot separator for the property name."
                            }
                        } else {
                            # It's a standard IIS Site item property
                            Set-ItemProperty "IIS:\Sites\$siteName" -Name $propName -Value $propValue -ErrorAction Stop
                        }
                        Write-Host "Set $propName on $siteName successfully" -ForegroundColor Green
                    } catch {
                        Write-Warning "Failed to set property '$propName' on Site '$siteName'. Check property spelling/casing! Error: $_"
                    }
                }
            }
        }
    }
}

# 5 Machine Keys
if ($Config.MachineKeys) {
    # Ensure it's treated as a list/array
    $machineKeyList = if ($Config.MachineKeys -is [array]) { $Config.MachineKeys } else { @($Config.MachineKeys) }

    Set-MachineKeyProperty -SitePath "IIS:\Sites\$siteName" -MachineKeyConfig $machineKeyList

}

# 6. Web Applications
if ($Config.WebApps) {
    foreach ($appConfig in $Config.WebApps) {
        $appName = $appConfig.Name
        $appPath = "/$appName" # IIS Path format
        $fullPath = "IIS:\Sites\$siteName$appPath"
        $ensureApp = if ($appConfig.Ensure) { $appConfig.Ensure } else { "Present" }
        
        Write-Verbose "Ensuring WebApp: $appName on $siteName"

        if ($ensureApp -eq "Absent") {
            if (Test-Path $fullPath) {
                Write-Verbose "Removing WebApp $appName"
                Remove-WebApplication -Name $appName -Site $siteName
            }
            continue
        }

        if (-not (Test-Path $appConfig.ContentPath)) { New-Item -Path $appConfig.ContentPath -ItemType Directory -Force | Out-Null }

        if (-not (Test-Path $fullPath)) {
            Write-Verbose "Creating WebApp $appName"
            New-WebApplication -Name $appName -Site $siteName -PhysicalPath $appConfig.ContentPath -ApplicationPool $appConfig.AppPool
        } else {
            # Update properties
            $app = Get-Item $fullPath
            if ($app.physicalPath -ne $appConfig.ContentPath) {
                 Set-ItemProperty $fullPath -Name physicalPath -Value $appConfig.ContentPath
            }
             if ($app.applicationPool -ne $appConfig.AppPool) {
                 Set-ItemProperty $fullPath -Name applicationPool -Value $appConfig.AppPool
            }
        }

        # Handle Advanced Settings for WebApp
        if ($appConfig.AdvancedSettings) {
            $appAdvList = if ($appConfig.AdvancedSettings -is [array]) { $appConfig.AdvancedSettings } else { @($appConfig.AdvancedSettings) }
            
            foreach ($appAdv in $appAdvList) {
                if ($appAdv) {
                    foreach ($property in $appAdv.PSObject.Properties) {
                        $propName = $property.Name
                        $propValue = Convert-ToHashtable -Obj $property.Value
                        
                        if (-not [string]::IsNullOrWhiteSpace($propName)) {
                            
                            # Auto-correct PascalCase to camelCase for the IIS provider
                            if ($propName[0] -cmatch '[A-Z]') {
                                $propName = [char]::ToLower($propName[0]) + $propName.Substring(1)
                            }
        
                            # Some common "website" properties actually live under virtualDirectoryDefaults or applicationDefaults
                            if ($propName -match "^physicalPathCredential") {
                                $propName = "virtualDirectoryDefaults.$propName"
                            } elseif ($propName -match "^preloadEnabled") {
                                $propName = "applicationDefaults.$propName"
                            }
        
                            Write-Verbose "Dynamically setting advanced property '$propName' on WebApp '$appName'"
                            try {
                                if ($propName -match "/") {
                                    # It's an explicit WebConfiguration path
                                    $lastDotIndex = $propName.LastIndexOf('.')
                                    $lastSlashIndex = $propName.LastIndexOf('/')
                                    $splitIndex = [Math]::Max($lastDotIndex, $lastSlashIndex)
                                    if ($splitIndex -gt -1) {
                                        $filter = $propName.Substring(0, $splitIndex)
                                        $name = $propName.Substring($splitIndex + 1)
                                        # Use Location "$siteName/$appName" for nested apps
                                        Set-WebConfigurationProperty -PSPath "IIS:\" -Location "$siteName/$appName" -Filter $filter -Name $name -Value $propValue -ErrorAction Stop
                                    } else {
                                        Write-Warning "WebConfiguration property '$propName' must contain a dot separator for the property name."
                                    }
                                } else {
                                    # It's a standard IIS Site item property - Use $fullPath for nested apps
                                    Set-ItemProperty $fullPath -Name $propName -Value $propValue -ErrorAction Stop
                                }
                                Write-Host "Set $propName on $appName successfully" -ForegroundColor Green
                            } catch {
                                Write-Warning "Failed to set property '$propName' on WebApp '$appName'. Check property spelling/casing! Error: $_"
                            }
                        }
                    }
                }
            }
        }

        if ($appConfig.MachineKeys) {
            # Ensure it's treated as a list/array
            $appMachineKeyList = if ($appConfig.MachineKeys -is [array]) { $appConfig.MachineKeys } else { @($appConfig.MachineKeys) }

            Set-MachineKeyProperty -SitePath "$fullPath" -MachineKeyConfig $appMachineKeyList

        }
        
    }
}

