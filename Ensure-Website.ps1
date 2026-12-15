<#
.SYNOPSIS
    Ensures an IIS Website and its Web Applications exist with specified settings.
    Supports -WhatIf.

.PARAMETER Config
    A hashtable or custom object containing the Website configuration, or a hashtable
    with only IISServerAdvancedSettings for the server-wide settings.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')
Import-Module WebAdministration -ErrorAction SilentlyContinue

# Applies a site's or application's AdvancedSettings. A name containing '/' is a
# configuration path (filter + '.' + attribute), set for $ConfigLocation; any other
# name is a property of the IIS item at $ItemPath.
function Invoke-AdvancedSettingList {
    param (
        [object]$Result,
        [object]$Settings,
        [string]$ItemPath,
        [string]$ConfigLocation,
        [string]$Label
    )

    foreach ($adv in @($Settings)) {
        if (-not $adv) { continue }

        foreach ($property in $adv.PSObject.Properties) {
            $propName = $property.Name
            $propValue = Convert-ToHashtable -Obj $property.Value

            if ([string]::IsNullOrWhiteSpace($propName)) { continue }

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

            if ($propName -match "/") {
                # An explicit configuration path (like system.webServer/security/authentication/...)
                $parts = Split-WinDSCConfigurationPath -Path $propName
                if (-not $parts) {
                    Add-WinDSCFailure -Result $Result -Message "Configuration path '$propName' on $Label needs a '.' before the property name."
                    continue
                }
                $location = @{ PSPath = "IIS:\"; Location = $ConfigLocation; Filter = $parts.Filter; Name = $parts.Name }
            } else {
                $location = @{ Path = $ItemPath; Name = $propName }
            }

            Set-WinDSCIISProperty -Result $Result -Location $location -Value $propValue -Description "$propName on $Label"
        }
    }
}

# Applies MachineKeys entries ({ Section, Property, Value }) for a site or application.
# The values are secrets, so they are never shown.
function Invoke-MachineKeyList {
    param (
        [object]$Result,
        [object]$MachineKeyConfig,
        [string]$ConfigLocation
    )

    foreach ($entry in @($MachineKeyConfig)) {
        if (-not ($entry.Section -and $entry.Property)) { continue }

        # -Location writes to the web.config of the site or application. Passing the
        # IIS:\Sites\... path as -PSPath instead (as before) left the target ambiguous.
        $location = @{ PSPath = "IIS:\"; Location = $ConfigLocation; Filter = $entry.Section; Name = $entry.Property }
        Set-WinDSCIISProperty -Result $Result -Location $location -Value $entry.Value -Description "machine key $($entry.Property) on '$ConfigLocation'" -Secret
    }
}

# Server-wide settings (IISServerAdvancedSettings)
if ($Config.IISServerAdvancedSettings) {
    Write-Verbose "Applying IIS Server Advanced Settings"
    $result = New-WinDSCResult -Resource 'IISServer' -Name 'MACHINE/WEBROOT'

    foreach ($adv in @($Config.IISServerAdvancedSettings)) {
        if (-not $adv) { continue }

        foreach ($property in $adv.PSObject.Properties) {
            $propName = $property.Name
            $propValue = Convert-ToHashtable -Obj $property.Value

            if ([string]::IsNullOrWhiteSpace($propName)) { continue }

            if ($propName -notmatch "/") {
                Add-WinDSCFailure -Result $result -Message "Server-wide setting '$propName' must be a configuration path containing '/'."
                continue
            }

            $parts = Split-WinDSCConfigurationPath -Path $propName
            if (-not $parts) {
                Add-WinDSCFailure -Result $result -Message "Server-wide setting '$propName' needs a '.' before the property name."
                continue
            }

            $location = @{ PSPath = "MACHINE/WEBROOT"; Filter = $parts.Filter; Name = $parts.Name }
            Set-WinDSCIISProperty -Result $result -Location $location -Value $propValue -Description "server setting $propName"
        }
    }

    Complete-WinDSCResult -Result $result
    return # Exit early since this was just a global settings call
}

$siteName = $Config.SiteName
$sitePath = "IIS:\Sites\$siteName"
Write-Verbose "Ensuring Website: $siteName"

$result = New-WinDSCResult -Resource 'Website' -Name $siteName

# 1. Ensure Website Exists
$ensureSite = if ($Config.Ensure) { $Config.Ensure } else { "Present" }
if ($ensureSite -eq "Absent") {
    if (Test-Path $sitePath) {
        if ($PSCmdlet.ShouldProcess($siteName, "Remove website")) {
            Remove-Website -Name $siteName
        }
        Add-WinDSCChange -Result $result -Description "Removed website"
    }
    Complete-WinDSCResult -Result $result
    return
}

if (-not (Test-Path $sitePath)) {
    # Needs at least one binding to create. Use the first one from config.
    $firstBinding = $Config.Bindings[0]
    $port = if ($firstBinding.Port) { $firstBinding.Port } else { 80 }
    $protocol = if ($firstBinding.Protocol) { $firstBinding.Protocol } else { "http" }
    # Empty (not "*") = all host names; this is also how the bindings check below
    # represents "no host header", so the created binding is recognised there.
    $hostHeader = if ($firstBinding.HostHeader) { $firstBinding.HostHeader } else { "" }

    if ($PSCmdlet.ShouldProcess($siteName, "Create website")) {
        Write-Verbose "Website does not exist. Creating: $siteName"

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
    }
    Add-WinDSCChange -Result $result -Description "Created website"

    if (-not (Test-Path $sitePath)) {
        # Only under -WhatIf: the site was not created, so its settings cannot be compared.
        Add-WinDSCChange -Result $result -Description "Apply the configured bindings, settings and applications to the new website"
        Complete-WinDSCResult -Result $result
        return
    }
} else {
    $site = Get-Item $sitePath

    # Update Physical Path if changed
    if ($site.physicalPath -ne $Config.ContentPath) {
        $description = "Set physicalPath from '$($site.physicalPath)' to '$($Config.ContentPath)'"
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            Set-ItemProperty $sitePath -Name physicalPath -Value $Config.ContentPath
        }
        Add-WinDSCChange -Result $result -Description $description
    }

    # Update AppPool if changed
    if ($site.applicationPool -ne $Config.AppPool) {
        $description = "Set applicationPool from '$($site.applicationPool)' to '$($Config.AppPool)'"
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            Set-ItemProperty $sitePath -Name applicationPool -Value $Config.AppPool
        }
        Add-WinDSCChange -Result $result -Description $description
    }
}

# 2. Ensure Bindings
# Missing bindings are added. Bindings that are not in the configuration are reported
# with -Verbose but not removed (see docs/CODE_REVIEW.md B18 / I5).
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
    $desiredBindings += "$protocol`:$port`:$hostHeader"

    # Check if binding exists
    if ($protocol -and $port) {
        $exists = Get-WebBinding -Name $siteName -Protocol $protocol -Port $port -HostHeader $hostHeader
        if (-not $exists) {
            $description = "Added binding {0} {1}:{2}" -f $protocol, $hostHeader, $port
            if ($PSCmdlet.ShouldProcess($siteName, $description)) {
                if ([string]::IsNullOrWhiteSpace($hostHeader)) {
                    New-WebBinding -Name $siteName -Protocol $protocol -Port $port -IPAddress "*"
                } else {
                    New-WebBinding -Name $siteName -Protocol $protocol -Port $port -HostHeader $hostHeader -IPAddress "*"
                }
            }
            Add-WinDSCChange -Result $result -Description $description
        }
    }
}

foreach ($exBind in @($existingBindings)) {
    if (-not $exBind) { continue }

    # IIS module returns bindings with bindingInformation like "IP:Port:HostHeader"
    $exBindInfoParts = $exBind.bindingInformation -split ":"
    $exPort = $exBindInfoParts[1]
    $exHostHeader = $exBindInfoParts[2]
    $exProtocol = $exBind.protocol

    if (-not $exHostHeader) { $exHostHeader = "" }
    if (-not $exPort) { $exPort = 80 } # Fallback port

    # -contains is case-insensitive, like IIS host names
    if ($desiredBindings -notcontains "$exProtocol`:$exPort`:$exHostHeader") {
        Write-Verbose ("Binding {0} {1}:{2} on '{3}' is not in the configuration; leaving it in place." -f $exProtocol, $exHostHeader, $exPort, $siteName)
    }
}

# 3 Failed Request Tracing
if ($Config.FailedRequestTracing) {
    $frt = $Config.FailedRequestTracing
    Write-Verbose "Configuring Failed Request Tracing for Site '$siteName'"
    $frtSettings = [ordered]@{
        'traceFailedRequestsLogging.enabled'     = $frt.Enabled
        'traceFailedRequestsLogging.directory'   = $frt.LogDirectory
        'traceFailedRequestsLogging.maxLogFiles' = $frt.MaxTraceFiles
    }
    foreach ($name in $frtSettings.Keys) {
        $value = $frtSettings[$name]
        if ($null -eq $value -or ($value -is [string] -and $value -eq '')) { continue }
        Set-WinDSCIISProperty -Result $result -Location @{ Path = $sitePath; Name = $name } -Value $value -Description "$name on site '$siteName'"
    }
}

# 4 Advanced Settings
if ($Config.AdvancedSettings) {
    Invoke-AdvancedSettingList -Result $result -Settings $Config.AdvancedSettings -ItemPath $sitePath -ConfigLocation $siteName -Label "site '$siteName'"
}

# 5 Machine Keys
if ($Config.MachineKeys) {
    Invoke-MachineKeyList -Result $result -MachineKeyConfig $Config.MachineKeys -ConfigLocation $siteName
}

# 6. Web Applications
foreach ($appConfig in @($Config.WebApps)) {
    if (-not $appConfig) { continue }

    $appName = $appConfig.Name
    $appPath = "/$appName" # IIS Path format
    $fullPath = "IIS:\Sites\$siteName$appPath"
    $ensureApp = if ($appConfig.Ensure) { $appConfig.Ensure } else { "Present" }

    Write-Verbose "Ensuring WebApp: $appName on $siteName"

    if ($ensureApp -eq "Absent") {
        if (Test-Path $fullPath) {
            if ($PSCmdlet.ShouldProcess("$siteName/$appName", "Remove web application")) {
                Remove-WebApplication -Name $appName -Site $siteName
            }
            Add-WinDSCChange -Result $result -Description "Removed application $appName"
        }
        continue
    }

    if (-not (Test-Path $fullPath)) {
        if ($PSCmdlet.ShouldProcess("$siteName/$appName", "Create web application")) {
            Write-Verbose "Creating WebApp $appName"
            if (-not (Test-Path $appConfig.ContentPath)) { New-Item -Path $appConfig.ContentPath -ItemType Directory -Force | Out-Null }
            New-WebApplication -Name $appName -Site $siteName -PhysicalPath $appConfig.ContentPath -ApplicationPool $appConfig.AppPool | Out-Null
        }
        Add-WinDSCChange -Result $result -Description "Created application $appName"

        if (-not (Test-Path $fullPath)) {
            # Only under -WhatIf.
            if ($appConfig.AdvancedSettings -or $appConfig.MachineKeys) {
                Add-WinDSCChange -Result $result -Description "Apply the configured settings to the new application $appName"
            }
            continue
        }
    } else {
        # Update properties
        $app = Get-Item $fullPath
        if ($app.physicalPath -ne $appConfig.ContentPath) {
            $description = "Set physicalPath of application $appName to '$($appConfig.ContentPath)'"
            if ($PSCmdlet.ShouldProcess("$siteName/$appName", $description)) {
                Set-ItemProperty $fullPath -Name physicalPath -Value $appConfig.ContentPath
            }
            Add-WinDSCChange -Result $result -Description $description
        }
        if ($app.applicationPool -ne $appConfig.AppPool) {
            $description = "Set applicationPool of application $appName to '$($appConfig.AppPool)'"
            if ($PSCmdlet.ShouldProcess("$siteName/$appName", $description)) {
                Set-ItemProperty $fullPath -Name applicationPool -Value $appConfig.AppPool
            }
            Add-WinDSCChange -Result $result -Description $description
        }
    }

    # Handle Advanced Settings for WebApp
    if ($appConfig.AdvancedSettings) {
        # Use Location "$siteName/$appName" for nested apps
        Invoke-AdvancedSettingList -Result $result -Settings $appConfig.AdvancedSettings -ItemPath $fullPath -ConfigLocation "$siteName/$appName" -Label "application '$siteName/$appName'"
    }

    if ($appConfig.MachineKeys) {
        Invoke-MachineKeyList -Result $result -MachineKeyConfig $appConfig.MachineKeys -ConfigLocation "$siteName/$appName"
    }
}

Complete-WinDSCResult -Result $result
