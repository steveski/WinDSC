<#
.SYNOPSIS
    Ensures an IIS Website and its Web Applications exist with specified settings:
    bindings (with the certificate of an https binding), settings, machine keys,
    applications and virtual directories. Supports -WhatIf.

.PARAMETER Config
    A hashtable or custom object containing the Website configuration, or a hashtable
    with only IISServerAdvancedSettings for the server-wide settings.

    Server-wide settings are written to MACHINE/WEBROOT, the root web.config of the
    running PowerShell's bitness, and to the other bitness's root web.config
    (Framework\v4.0.30319\Config\web.config from 64-bit PowerShell), so 32-bit app
    pools get them too. That file is backed up to web.config.windsc.bak before it is
    changed.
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
        [string]$Label,

        # The settings are a site's: PreloadEnabled is the site's applicationDefaults.
        # An application has its own preloadEnabled (review B25).
        [switch]$Site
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
            } elseif ($Site -and $propName -match "^preloadEnabled") {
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

# The site's bindings, each with its key (Get-WinDSCBindingKey) and a label for messages.
function Get-SiteBindingList {
    param ([string]$SiteName)

    foreach ($binding in @(Get-WebBinding -Name $SiteName)) {
        if (-not $binding) { continue }
        $info = ConvertFrom-WinDSCBindingInformation -BindingInformation $binding.bindingInformation
        if ($info) {
            $key = Get-WinDSCBindingKey -Protocol $binding.protocol -IPAddress $info.IPAddress -Port $info.Port -HostHeader $info.HostHeader
            $label = Format-BindingLabel -Protocol $binding.protocol -IPAddress $info.IPAddress -Port $info.Port -HostHeader $info.HostHeader
        } else {
            $key = ('{0}/{1}' -f $binding.protocol, $binding.bindingInformation).ToLowerInvariant()
            $label = '{0} {1}' -f $binding.protocol, $binding.bindingInformation
        }
        [pscustomobject]@{ Key = $key; Label = $label; Binding = $binding }
    }
}

function Format-BindingLabel {
    param ([string]$Protocol, [string]$IPAddress, [string]$Port, [string]$HostHeader)

    $label = '{0} {1}:{2}' -f $Protocol, $HostHeader, $Port
    if ($IPAddress -and $IPAddress -notin @('*', '0.0.0.0')) { $label += " on $IPAddress" }
    $label
}

# Finds the certificate for an https binding in Cert:\LocalMachine\<store>: by thumbprint,
# or by subject (the valid certificate with a private key that expires last, so a renewed
# certificate is picked up on the next run).
function Find-BindingCertificate {
    param ([object]$Binding, [string]$StoreName)

    $certificates = @(Get-ChildItem -Path "Cert:\LocalMachine\$StoreName" -ErrorAction Stop)
    if ($Binding.CertificateThumbprint) {
        $thumbprint = ConvertTo-WinDSCThumbprint -Thumbprint $Binding.CertificateThumbprint
        return $certificates | Where-Object { $_.Thumbprint -eq $thumbprint } | Select-Object -First 1
    }

    $subject = "$($Binding.CertificateSubject)"
    $pattern = '^CN=' + [regex]::Escape($subject) + '(,|$)'
    $now = Get-Date
    $certificates |
        Where-Object { $_.HasPrivateKey -and $_.NotBefore -le $now -and $_.NotAfter -gt $now -and ($_.Subject -eq $subject -or $_.Subject -match $pattern) } |
        Sort-Object -Property NotAfter -Descending |
        Select-Object -First 1
}

# Makes the https binding use the configured certificate. $Current is the binding as it
# was before this run, or $null if it was added just now.
function Set-BindingCertificate {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [object]$Result,
        [object]$Binding,
        [object]$Current,
        [string]$SiteName,
        [string]$Key,
        [string]$Label
    )

    $storeName = if ($Binding.CertificateStore) { "$($Binding.CertificateStore)" } else { 'My' }
    $wanted = if ($Binding.CertificateThumbprint) { "thumbprint $(ConvertTo-WinDSCThumbprint -Thumbprint $Binding.CertificateThumbprint)" } else { "subject '$($Binding.CertificateSubject)' (valid, with a private key)" }

    try {
        $certificate = Find-BindingCertificate -Binding $Binding -StoreName $storeName
    } catch {
        Add-WinDSCFailure -Result $Result -Message "Cannot read Cert:\LocalMachine\$storeName for binding ${Label}: $($_.Exception.Message)"
        return
    }

    if (-not $certificate) {
        if ($WhatIfPreference) {
            # The certificate may be imported earlier in a real run (Certificates).
            Add-WinDSCChange -Result $Result -Description "Bind the certificate with $wanted to binding $Label (it is not in LocalMachine\$storeName yet)"
        } else {
            Add-WinDSCFailure -Result $Result -Message "No certificate with $wanted in Cert:\LocalMachine\$storeName for binding $Label."
        }
        return
    }
    if (-not $certificate.HasPrivateKey) {
        Add-WinDSCFailure -Result $Result -Message "Certificate $($certificate.Thumbprint) for binding $Label has no private key."
        return
    }

    $currentHash = if ($Current) { "$($Current.certificateHash)".ToUpperInvariant() } else { '' }
    $currentStore = if ($Current) { "$($Current.certificateStoreName)" } else { '' }
    if ($currentHash -eq $certificate.Thumbprint -and (-not $currentStore -or $currentStore -eq $storeName)) {
        return
    }

    $description = if ($currentHash) {
        "Replaced the certificate of binding $Label ($currentHash) with $($certificate.Thumbprint) ($($certificate.Subject))"
    } else {
        "Bound certificate $($certificate.Thumbprint) ($($certificate.Subject)) to binding $Label"
    }
    if ($PSCmdlet.ShouldProcess($SiteName, $description)) {
        try {
            $target = $Current
            if (-not $target) {
                $target = (Get-SiteBindingList -SiteName $SiteName | Where-Object { $_.Key -eq $Key } | Select-Object -First 1).Binding
            }
            if (-not $target) { throw "the binding was not found after it was added" }
            if ($currentHash) { $target.RemoveSslCertificate() }
            $target.AddSslCertificate($certificate.Thumbprint, $storeName)
        } catch {
            Add-WinDSCFailure -Result $Result -Message "Failed to bind certificate $($certificate.Thumbprint) to binding ${Label}: $($_.Exception.Message)"
            return
        }
    }
    Add-WinDSCChange -Result $Result -Description $description
}

# Ensures the virtual directories of the site root ($Application empty) or of an application.
function Invoke-VirtualDirectoryList {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [object]$Result,
        [object]$Directories,
        [string]$SiteName,
        [string]$Application
    )

    foreach ($directory in @($Directories)) {
        if (-not $directory -or -not $directory.Name) { continue }

        $name = "$($directory.Name)".Trim('/')
        $parentPath = if ($Application) { "IIS:\Sites\$SiteName\$($Application -replace '/', '\')" } else { "IIS:\Sites\$SiteName" }
        $itemPath = "$parentPath\$($name -replace '/', '\')"
        $label = "virtual directory '/" + ((@($Application, $name) | Where-Object { $_ }) -join '/') + "'"
        $ensure = if ($directory.Ensure) { $directory.Ensure } else { 'Present' }

        # The IIS: drive also shows physical folders under the content folder, so only an
        # item whose element is virtualDirectory counts.
        $item = Get-Item -Path $itemPath -ErrorAction SilentlyContinue
        $tag = if ($item) { "$($item.ElementTagName)" } else { '' }
        if ($tag -eq 'application') {
            Add-WinDSCFailure -Result $Result -Message "Cannot manage $label on site '$SiteName': that path is an application."
            continue
        }
        $exists = $tag -eq 'virtualDirectory'

        if ($ensure -eq 'Absent') {
            if ($exists) {
                $description = "Removed $label"
                if ($PSCmdlet.ShouldProcess($SiteName, $description)) {
                    $applicationName = if ($Application) { $Application } else { '\' }
                    Remove-WebVirtualDirectory -Site $SiteName -Application $applicationName -Name $name
                }
                Add-WinDSCChange -Result $Result -Description $description
            }
            continue
        }

        if (-not $exists) {
            $description = "Created $label -> $($directory.PhysicalPath)"
            if ($PSCmdlet.ShouldProcess($SiteName, $description)) {
                if (-not (Test-Path $directory.PhysicalPath)) { New-Item -Path $directory.PhysicalPath -ItemType Directory -Force | Out-Null }
                $params = @{ Site = $SiteName; Name = $name; PhysicalPath = $directory.PhysicalPath }
                if ($Application) { $params.Application = $Application }
                New-WebVirtualDirectory @params | Out-Null
            }
            Add-WinDSCChange -Result $Result -Description $description
        } elseif ($item.physicalPath -ne $directory.PhysicalPath) {
            $description = "Set physicalPath of $label from '$($item.physicalPath)' to '$($directory.PhysicalPath)'"
            if ($PSCmdlet.ShouldProcess($SiteName, $description)) {
                Set-ItemProperty -Path $itemPath -Name physicalPath -Value $directory.PhysicalPath
            }
            Add-WinDSCChange -Result $Result -Description $description
        }
    }
}

# Server-wide settings (IISServerAdvancedSettings)
if ($Config.IISServerAdvancedSettings) {
    Write-Verbose "Applying IIS Server Advanced Settings"
    $result = New-WinDSCResult -Resource 'IISServer' -Name 'MACHINE/WEBROOT'
    # Also written to the other bitness's root web.config (review B22), below.
    $rootWebSettings = @()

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
            $rootWebSettings += [pscustomobject]@{ Filter = $parts.Filter; Name = $parts.Name; Value = $propValue }
        }
    }

    # MACHINE/WEBROOT is the root web.config of this PowerShell's bitness only. App pools
    # of the other bitness (enable32BitAppOnWin64) read the other one, so the settings
    # (machine keys especially) are written there too.
    $otherRootWebConfig = Get-WinDSCOtherRootWebConfigPath
    if ($otherRootWebConfig -and $rootWebSettings.Count -gt 0) {
        $bitness = if ([Environment]::Is64BitProcess) { '32-bit' } else { '64-bit' }
        Set-WinDSCRootWebConfig -Result $result -Path $otherRootWebConfig -Settings $rootWebSettings -Label "$bitness root web.config"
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
    $ipAddress = if ($firstBinding.IPAddress) { $firstBinding.IPAddress } else { "*" }

    if ($PSCmdlet.ShouldProcess($siteName, "Create website")) {
        Write-Verbose "Website does not exist. Creating: $siteName"

        # Ensure content path directory exists first (though Ensure-Directory should have run, duplication for safety)
        if (-not (Test-Path $Config.ContentPath)) { New-Item -Path $Config.ContentPath -ItemType Directory -Force | Out-Null }

        # New-Website only knows http and https (-Ssl). Without -Ssl it always creates an
        # http binding, so an https first binding used to become http on port 443.
        $newSiteParams = @{
            Name            = $siteName
            Port            = $port
            IPAddress       = $ipAddress
            HostHeader      = $hostHeader
            PhysicalPath    = $Config.ContentPath
            Force           = $true
        }
        # Without AppPool, IIS uses its default pool.
        if ($Config.AppPool) { $newSiteParams.ApplicationPool = $Config.AppPool }
        if ($protocol -eq "https") {
            $newSiteParams.Ssl = $true
            if ($null -ne $firstBinding.SslFlags) { $newSiteParams.SslFlags = [int]$firstBinding.SslFlags }
        }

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

    # Update AppPool if changed. Without AppPool the site keeps the pool it has.
    if ($Config.AppPool -and $site.applicationPool -ne $Config.AppPool) {
        $description = "Set applicationPool from '$($site.applicationPool)' to '$($Config.AppPool)'"
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            Set-ItemProperty $sitePath -Name applicationPool -Value $Config.AppPool
        }
        Add-WinDSCChange -Result $result -Description $description
    }
}

# 2. Ensure Bindings
# A binding is identified by protocol, IP address, port and host name. Missing bindings
# are added, sslFlags are corrected, and an https binding with CertificateThumbprint or
# CertificateSubject gets that certificate. Bindings that are not in the configuration
# are removed only with RemoveUnlistedBindings; otherwise they are reported with -Verbose.
$existingBindings = @(Get-SiteBindingList -SiteName $siteName)
$desiredKeys = @{}

foreach ($binding in @($Config.Bindings)) {
    if (-not $binding) { continue }

    # Property access works for both JSON objects and hashtables.
    $protocol = "$($binding.Protocol)"
    $port = $binding.Port
    if (-not ($protocol -and $port)) { continue }
    $hostHeader = if ($binding.HostHeader) { "$($binding.HostHeader)" } else { "" }
    $ipAddress = if ($binding.IPAddress) { "$($binding.IPAddress)" } else { "*" }

    $key = Get-WinDSCBindingKey -Protocol $protocol -IPAddress $ipAddress -Port $port -HostHeader $hostHeader
    $label = Format-BindingLabel -Protocol $protocol -IPAddress $ipAddress -Port $port -HostHeader $hostHeader
    $desiredKeys[$key] = $true
    $current = ($existingBindings | Where-Object { $_.Key -eq $key } | Select-Object -First 1).Binding

    if (-not $current) {
        $description = "Added binding $label"
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            $newBindingParams = @{ Name = $siteName; Protocol = $protocol; Port = $port; IPAddress = $ipAddress }
            if ($hostHeader) { $newBindingParams.HostHeader = $hostHeader }
            if ($null -ne $binding.SslFlags) { $newBindingParams.SslFlags = [int]$binding.SslFlags }
            New-WebBinding @newBindingParams
        }
        Add-WinDSCChange -Result $result -Description $description
    } elseif ($null -ne $binding.SslFlags -and (ConvertTo-WinDSCSslFlagValue $current.sslFlags) -ne [int]$binding.SslFlags) {
        $description = "Set sslFlags of binding {0} from {1} to {2}" -f $label, (ConvertTo-WinDSCSslFlagValue $current.sslFlags), [int]$binding.SslFlags
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            Set-WebBinding -Name $siteName -BindingInformation $current.bindingInformation -PropertyName sslFlags -Value ([int]$binding.SslFlags)
        }
        Add-WinDSCChange -Result $result -Description $description
    }

    if ($protocol -eq 'https' -and ($binding.CertificateThumbprint -or $binding.CertificateSubject)) {
        Set-BindingCertificate -Result $result -Binding $binding -Current $current -SiteName $siteName -Key $key -Label $label
    }
}

foreach ($existing in $existingBindings) {
    if ($desiredKeys.ContainsKey($existing.Key)) { continue }

    if ($Config.RemoveUnlistedBindings -eq $true) {
        if ($desiredKeys.Count -eq 0) {
            # Never leave a site without any binding because of an empty list.
            Add-WinDSCFailure -Result $result -Message "RemoveUnlistedBindings is set but no bindings are configured, so binding $($existing.Label) was kept."
            continue
        }
        $description = "Removed binding $($existing.Label), which is not in the configuration"
        if ($PSCmdlet.ShouldProcess($siteName, $description)) {
            $existing.Binding | Remove-WebBinding
        }
        Add-WinDSCChange -Result $result -Description $description
    } else {
        Write-Verbose ("Binding {0} on '{1}' is not in the configuration; leaving it in place (set RemoveUnlistedBindings to remove it)." -f $existing.Label, $siteName)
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
    Invoke-AdvancedSettingList -Result $result -Settings $Config.AdvancedSettings -ItemPath $sitePath -ConfigLocation $siteName -Label "site '$siteName'" -Site
}

# 5 Machine Keys
if ($Config.MachineKeys) {
    Invoke-MachineKeyList -Result $result -MachineKeyConfig $Config.MachineKeys -ConfigLocation $siteName
}

# 6 Virtual directories of the site root
if ($Config.VirtualDirectories) {
    Invoke-VirtualDirectoryList -Result $result -Directories $Config.VirtualDirectories -SiteName $siteName
}

# 7. Web Applications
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
            # Without AppPool, the application uses its site's pool.
            $newAppParams = @{ Name = $appName; Site = $siteName; PhysicalPath = $appConfig.ContentPath }
            if ($appConfig.AppPool) { $newAppParams.ApplicationPool = $appConfig.AppPool }
            New-WebApplication @newAppParams | Out-Null
        }
        Add-WinDSCChange -Result $result -Description "Created application $appName"

        if (-not (Test-Path $fullPath)) {
            # Only under -WhatIf.
            if ($appConfig.AdvancedSettings -or $appConfig.MachineKeys -or $appConfig.VirtualDirectories) {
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
        if ($appConfig.AppPool -and $app.applicationPool -ne $appConfig.AppPool) {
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

    if ($appConfig.VirtualDirectories) {
        Invoke-VirtualDirectoryList -Result $result -Directories $appConfig.VirtualDirectories -SiteName $siteName -Application $appName
    }
}

Complete-WinDSCResult -Result $result
