<#
    Helpers for Export-IISConfiguration.ps1 (review B25): turn the IIS configuration
    elements of a site, its applications and its app pools into MachineConfiguration.json
    entries that Ensure-AppPool.ps1 and Ensure-Website.ps1 can apply again.

    An element is what Get-ItemProperty IIS:\Sites\<name> or IIS:\AppPools\<name>
    returns: an object with Attributes (Name, Value, IsInheritedFromDefaultValue,
    Schema.DefaultValue), ChildElements (each with ElementTagName) and, for elements
    that hold a list, Collection. Only these members are used, so the functions can be
    tested with plain objects on a machine without IIS.

    Attributes left at their default are not exported, unless -IncludeDefaults is given.
#>

# A value as the configuration holds it: time spans as d.hh:mm:ss, enums by name.
function ConvertTo-WinDSCExportValue {
    param ([AllowNull()] [object]$Value)

    if ($Value -is [TimeSpan]) { return $Value.ToString('c') }
    if ($Value -is [Enum]) { return $Value.ToString() }
    # The comma keeps an array (e.g. a certificate hash as bytes) from being unrolled.
    , $Value
}

# True when an attribute has its default value: not set at this element (inherited from
# the schema default, or from applicationPoolDefaults / siteDefaults), or set to the
# schema's default value.
function Test-WinDSCExportDefault {
    param ([object]$Attribute)

    if ($Attribute.PSObject.Properties['IsInheritedFromDefaultValue'] -and $Attribute.IsInheritedFromDefaultValue -eq $true) {
        return $true
    }
    $schema = $Attribute.Schema
    if ($null -ne $schema -and $schema.PSObject.Properties['DefaultValue']) {
        $current = "$(ConvertTo-WinDSCExportValue $Attribute.Value)"
        $default = "$(ConvertTo-WinDSCExportValue $schema.DefaultValue)"
        return $current -eq $default
    }
    $false
}

# The value of one attribute of an element ($null when it has none of that name).
function Get-WinDSCExportAttribute {
    param ([object]$Element, [string]$Name)

    foreach ($attribute in @($Element.Attributes)) {
        if ($attribute -and $attribute.Name -eq $Name) { return , (ConvertTo-WinDSCExportValue $attribute.Value) }
    }
    $null
}

# A child element by tag name ($null when there is none).
function Get-WinDSCExportChild {
    param ([object]$Element, [string]$Name)

    foreach ($child in @($Element.ChildElements)) {
        if ($child -and $child.ElementTagName -eq $Name) { return $child }
    }
    $null
}

function Test-WinDSCExportExcluded {
    param ([string]$Name, [string[]]$Exclude)

    foreach ($entry in $Exclude) {
        if ($Name -eq $entry -or $Name.StartsWith("$entry.", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# The attributes of one collection item (e.g. a recycling schedule entry). An item whose
# attributes are all default keeps them all, so that it is not exported empty.
function Get-WinDSCExportCollectionItem {
    param ([object]$Item, [switch]$IncludeDefaults)

    $values = [ordered]@{}
    foreach ($attribute in @($Item.Attributes)) {
        if (-not $attribute) { continue }
        if ($IncludeDefaults -or -not (Test-WinDSCExportDefault $attribute)) {
            $values[$attribute.Name] = ConvertTo-WinDSCExportValue $attribute.Value
        }
    }
    if ($values.Count -eq 0) {
        foreach ($attribute in @($Item.Attributes)) {
            if ($attribute) { $values[$attribute.Name] = ConvertTo-WinDSCExportValue $attribute.Value }
        }
    }
    $values
}

# The element's attributes and those of its child elements, as AdvancedSettings keys:
# "startMode", "processModel.idleTimeout", and for a child element holding a list,
# "recycling.periodicRestart.schedule" = an array of items. The element's own
# Collection (a site's applications, an application's virtual directories) is not
# included. Names in -Exclude are left out, with everything under them.
function Get-WinDSCExportSetting {
    param (
        [object]$Element,
        [string]$Prefix,
        [string[]]$Exclude = @(),
        [switch]$IncludeDefaults
    )

    $settings = [ordered]@{}
    if ($null -eq $Element) { return $settings }

    foreach ($attribute in @($Element.Attributes)) {
        if (-not $attribute) { continue }
        $name = "$Prefix$($attribute.Name)"
        if (Test-WinDSCExportExcluded -Name $name -Exclude $Exclude) { continue }
        if (-not $IncludeDefaults -and (Test-WinDSCExportDefault $attribute)) { continue }
        $settings[$name] = ConvertTo-WinDSCExportValue $attribute.Value
    }

    foreach ($child in @($Element.ChildElements)) {
        if (-not $child -or -not $child.ElementTagName) { continue }
        $childName = "$Prefix$($child.ElementTagName)"
        if (Test-WinDSCExportExcluded -Name $childName -Exclude $Exclude) { continue }

        $items = @($child.Collection | Where-Object { $_ })
        if ($items.Count -gt 0) {
            $settings[$childName] = @($items | ForEach-Object { Get-WinDSCExportCollectionItem -Item $_ -IncludeDefaults:$IncludeDefaults })
        }
        $childSettings = Get-WinDSCExportSetting -Element $child -Prefix "$childName." -Exclude $Exclude -IncludeDefaults:$IncludeDefaults
        foreach ($key in $childSettings.Keys) { $settings[$key] = $childSettings[$key] }
    }
    $settings
}

# One site binding as a configuration entry: Protocol, Port, HostHeader, IPAddress,
# and for https SslFlags, CertificateThumbprint and CertificateStore. Returns $null,
# with a warning, for a binding that is not ip:port:host (e.g. net.tcp 808:*).
function ConvertTo-WinDSCExportBinding {
    param (
        [object]$Binding,
        [string]$SiteName,
        [System.Collections.Generic.List[string]]$Warnings
    )

    $protocol = "$(Get-WinDSCExportAttribute $Binding 'protocol')"
    $information = "$(Get-WinDSCExportAttribute $Binding 'bindingInformation')"
    $parts = ConvertFrom-WinDSCBindingInformation -BindingInformation $information
    if (-not $parts) {
        if ($null -ne $Warnings) { $Warnings.Add("Site '$SiteName': binding $protocol '$information' is not exported; the configuration has no format for it.") }
        return $null
    }

    $entry = [ordered]@{ Protocol = $protocol; Port = [int]$parts.Port }
    if ($parts.HostHeader) { $entry.HostHeader = $parts.HostHeader }
    if ($parts.IPAddress -and $parts.IPAddress -ne '*') { $entry.IPAddress = $parts.IPAddress }

    if ($protocol -eq 'https') {
        $sslFlags = ConvertTo-WinDSCSslFlagValue (Get-WinDSCExportAttribute $Binding 'sslFlags')
        if ($sslFlags -ne 0) { $entry.SslFlags = $sslFlags }
        $hash = Get-WinDSCExportAttribute $Binding 'certificateHash'
        if ($hash -is [byte[]]) { $hash = -join ($hash | ForEach-Object { $_.ToString('X2') }) }
        if ("$hash") { $entry.CertificateThumbprint = "$hash".ToUpperInvariant() }
        $store = "$(Get-WinDSCExportAttribute $Binding 'certificateStoreName')"
        if ($store -and $store -ne 'My') { $entry.CertificateStore = $store }
    }
    $entry
}

# An app pool as an IISAppPools entry. A SpecificUser identity gets a PasswordKey,
# named <pool>_password, whose name is added to $SecretNames: the password itself is
# not exported.
function ConvertTo-WinDSCExportAppPool {
    param (
        [object]$Element,
        [switch]$IncludeDefaults,
        [System.Collections.Generic.List[string]]$SecretNames
    )

    $name = "$(Get-WinDSCExportAttribute $Element 'name')"
    $pool = [ordered]@{ Name = $name }

    $runtime = Get-WinDSCExportAttribute $Element 'managedRuntimeVersion'
    if ($null -ne $runtime) { $pool.ManagedRuntimeVersion = "$runtime" }
    $pipeline = Get-WinDSCExportAttribute $Element 'managedPipelineMode'
    if ($null -ne $pipeline) {
        $pool.ManagedPipelineMode = switch ("$pipeline") { '0' { 'Integrated' } '1' { 'Classic' } default { "$pipeline" } }
    }
    $enable32 = Get-WinDSCExportAttribute $Element 'enable32BitAppOnWin64'
    if ($null -ne $enable32) { $pool.Enable32BitAppOnWin64 = "$enable32" -eq 'True' }

    $processModel = Get-WinDSCExportChild $Element 'processModel'
    if ($processModel) {
        $identityType = "$(Get-WinDSCExportAttribute $processModel 'identityType')"
        $identityType = switch ($identityType) {
            '0' { 'LocalSystem' } '1' { 'LocalService' } '2' { 'NetworkService' } '3' { 'SpecificUser' } '4' { 'ApplicationPoolIdentity' } default { $identityType }
        }
        if ($identityType -eq 'SpecificUser') {
            $userName = "$(Get-WinDSCExportAttribute $processModel 'userName')"
            if ($userName) {
                $pool.IdentityName = $userName
                $pool.PasswordKey = ("${name}_password" -replace '[^A-Za-z0-9_]', '_')
                if ($null -ne $SecretNames) { $SecretNames.Add($pool.PasswordKey) }
            }
        } elseif ($identityType) {
            $pool.IdentityName = $identityType
        }
    }

    $exclude = @('name', 'managedRuntimeVersion', 'managedPipelineMode', 'enable32BitAppOnWin64',
        'processModel.identityType', 'processModel.userName', 'processModel.password')
    $settings = Get-WinDSCExportSetting -Element $Element -Exclude $exclude -IncludeDefaults:$IncludeDefaults
    if ($settings.Count -gt 0) { $pool.AdvancedSettings = $settings }
    $pool
}

# The root virtual directory ("/") of an application element, and the others.
function Get-WinDSCExportVirtualDirectory {
    param ([object]$Application)

    $root = $null
    $others = @()
    foreach ($directory in @($Application.Collection | Where-Object { $_ })) {
        if ("$(Get-WinDSCExportAttribute $directory 'path')" -eq '/') { $root = $directory } else { $others += $directory }
    }
    [pscustomobject]@{ Root = $root; Others = $others }
}

# VirtualDirectories entries for an application's other virtual directories. Settings
# other than the physical path (e.g. a connect-as user) are not in the configuration
# format: they are named in a warning.
function ConvertTo-WinDSCExportVirtualDirectoryList {
    param (
        [object[]]$Directories,
        [string]$Label,
        [switch]$IncludeDefaults,
        [System.Collections.Generic.List[string]]$Warnings
    )

    $list = @()
    foreach ($directory in $Directories) {
        $path = "$(Get-WinDSCExportAttribute $directory 'path')"
        $list += [ordered]@{ Name = $path.Trim('/'); PhysicalPath = "$(Get-WinDSCExportAttribute $directory 'physicalPath')" }
        $extra = Get-WinDSCExportSetting -Element $directory -Exclude @('path', 'physicalPath') -IncludeDefaults:$IncludeDefaults
        if ($extra.Count -gt 0 -and $null -ne $Warnings) {
            $Warnings.Add("Virtual directory '$path' of $Label has settings that are not exported: $(@($extra.Keys) -join ', ').")
        }
    }
    , $list
}

# Settings of an application and of its root virtual directory, as AdvancedSettings
# keys. The root virtual directory's settings (e.g. a connect-as user) become
# virtualDirectoryDefaults.* of the application or site: the configuration has no
# other place for them, and the root directory takes them from there.
function Get-WinDSCExportApplicationSetting {
    param (
        [object]$Application,
        [object]$RootDirectory,
        [string]$ApplicationPrefix,
        [string[]]$ApplicationExclude,
        [System.Collections.IDictionary]$Into,
        [string]$Label,
        [switch]$IncludeDefaults,
        [System.Collections.Generic.List[string]]$Warnings
    )

    $applicationSettings = Get-WinDSCExportSetting -Element $Application -Prefix $ApplicationPrefix -Exclude $ApplicationExclude -IncludeDefaults:$IncludeDefaults
    $directorySettings = Get-WinDSCExportSetting -Element $RootDirectory -Prefix 'virtualDirectoryDefaults.' -Exclude @('virtualDirectoryDefaults.path', 'virtualDirectoryDefaults.physicalPath') -IncludeDefaults:$IncludeDefaults
    foreach ($group in @($applicationSettings, $directorySettings)) {
        foreach ($key in $group.Keys) {
            if (-not $Into.Contains($key)) {
                $Into[$key] = $group[$key]
            } elseif ("$($Into[$key])" -ne "$($group[$key])" -and $null -ne $Warnings) {
                $Warnings.Add("$Label`: $key is '$($Into[$key])', but its root application or directory has '$($group[$key])'; the first is exported.")
            }
        }
    }
}

# A site as an IISWebSites entry: bindings, failed request tracing, virtual
# directories, settings, and every application (nested ones too, parents first) with
# its own virtual directories and settings. The root application's settings are
# exported as applicationDefaults.* (applications without their own value take them
# too). Site-level web.config sections (system.webServer/...) are not exported.
function ConvertTo-WinDSCExportSite {
    param (
        [object]$Element,
        [switch]$IncludeDefaults,
        [System.Collections.Generic.List[string]]$Warnings
    )

    $siteName = "$(Get-WinDSCExportAttribute $Element 'name')"
    $applications = @($Element.Collection | Where-Object { $_ })
    $rootApplication = $applications | Where-Object { "$(Get-WinDSCExportAttribute $_ 'path')" -eq '/' } | Select-Object -First 1
    $rootDirectories = Get-WinDSCExportVirtualDirectory -Application $rootApplication

    $site = [ordered]@{ SiteName = $siteName }
    $contentPath = Get-WinDSCExportAttribute $rootDirectories.Root 'physicalPath'
    if ($contentPath) { $site.ContentPath = "$contentPath" }
    $appPool = Get-WinDSCExportAttribute $rootApplication 'applicationPool'
    if ($appPool) { $site.AppPool = "$appPool" }

    $bindings = @()
    $bindingElement = Get-WinDSCExportChild $Element 'bindings'
    foreach ($binding in @($bindingElement.Collection | Where-Object { $_ })) {
        $entry = ConvertTo-WinDSCExportBinding -Binding $binding -SiteName $siteName -Warnings $Warnings
        if ($entry) { $bindings += $entry }
    }
    $site.Bindings = $bindings

    $tracing = Get-WinDSCExportChild $Element 'traceFailedRequestsLogging'
    $tracingMap = [ordered]@{ enabled = 'Enabled'; directory = 'LogDirectory'; maxLogFiles = 'MaxTraceFiles' }
    $tracingEntry = [ordered]@{}
    foreach ($attribute in @($tracing.Attributes)) {
        if ($attribute -and $tracingMap.Contains($attribute.Name) -and ($IncludeDefaults -or -not (Test-WinDSCExportDefault $attribute))) {
            $value = ConvertTo-WinDSCExportValue $attribute.Value
            $tracingEntry[$tracingMap[$attribute.Name]] = switch ($attribute.Name) {
                'enabled' { "$value" -eq 'True' } 'maxLogFiles' { [int]$value } default { "$value" }
            }
        }
    }
    if ($tracingEntry.Count -gt 0) { $site.FailedRequestTracing = $tracingEntry }

    $directories = ConvertTo-WinDSCExportVirtualDirectoryList -Directories $rootDirectories.Others -Label "site '$siteName'" -IncludeDefaults:$IncludeDefaults -Warnings $Warnings
    if ($directories.Count -gt 0) { $site.VirtualDirectories = $directories }

    $siteExclude = @('name', 'id', 'bindings', 'traceFailedRequestsLogging.enabled', 'traceFailedRequestsLogging.directory', 'traceFailedRequestsLogging.maxLogFiles')
    $settings = Get-WinDSCExportSetting -Element $Element -Exclude $siteExclude -IncludeDefaults:$IncludeDefaults
    if ($rootApplication) {
        Get-WinDSCExportApplicationSetting -Application $rootApplication -RootDirectory $rootDirectories.Root -ApplicationPrefix 'applicationDefaults.' `
            -ApplicationExclude @('applicationDefaults.path', 'applicationDefaults.applicationPool', 'applicationDefaults.virtualDirectoryDefaults') `
            -Into $settings -Label "Site '$siteName'" -IncludeDefaults:$IncludeDefaults -Warnings $Warnings
    }
    if ($settings.Count -gt 0) { $site.AdvancedSettings = $settings }

    $webApps = @()
    $others = $applications | Where-Object { "$(Get-WinDSCExportAttribute $_ 'path')" -ne '/' } |
        Sort-Object { "$(Get-WinDSCExportAttribute $_ 'path')" }
    foreach ($application in $others) {
        $path = "$(Get-WinDSCExportAttribute $application 'path')"
        $label = "application '$siteName$path'"
        $appDirectories = Get-WinDSCExportVirtualDirectory -Application $application
        $app = [ordered]@{ Name = $path.Trim('/') }
        $appContent = Get-WinDSCExportAttribute $appDirectories.Root 'physicalPath'
        if ($appContent) { $app.ContentPath = "$appContent" }
        $appPoolName = Get-WinDSCExportAttribute $application 'applicationPool'
        if ($appPoolName) { $app.AppPool = "$appPoolName" }

        $appSettings = [ordered]@{}
        Get-WinDSCExportApplicationSetting -Application $application -RootDirectory $appDirectories.Root -ApplicationPrefix '' `
            -ApplicationExclude @('path', 'applicationPool') -Into $appSettings -Label $label -IncludeDefaults:$IncludeDefaults -Warnings $Warnings
        if ($appSettings.Count -gt 0) { $app.AdvancedSettings = $appSettings }

        $appVirtualDirectories = ConvertTo-WinDSCExportVirtualDirectoryList -Directories $appDirectories.Others -Label $label -IncludeDefaults:$IncludeDefaults -Warnings $Warnings
        if ($appVirtualDirectories.Count -gt 0) { $app.VirtualDirectories = $appVirtualDirectories }
        $webApps += $app
    }
    if ($webApps.Count -gt 0) { $site.WebApps = $webApps }
    $site
}
