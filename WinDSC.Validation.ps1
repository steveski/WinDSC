<#
.SYNOPSIS
    Validates a WinDSC configuration before anything is applied.

.DESCRIPTION
    Dot-sourced, after WinDSC.Common.ps1, by Apply-DesiredStateConfiguration.ps1 and
    Test-MachineConfiguration.ps1. Two kinds of check:

      1. Structure, against MachineConfiguration.schema.json: property names and types,
         required properties, allowed values. Windows PowerShell 5.1 has no Test-Json, so
         the schema is read by the small interpreter below. It supports only the keywords
         the schema uses, and matches enum values without regard to case, as the scripts do.
      2. Rules a schema cannot express: valid NTFS rights and IP addresses, absolute
         paths, folders that must never be deleted, duplicates, conflicting bindings, and
         sites that use app pools that are not defined.

    Every problem is an issue with a Severity (Error or Warning), a Path in the file,
    such as [0].IISWebSites[1].Bindings[0].Port, and a Message. Errors stop the run;
    warnings are reported only. An unknown property is a warning: it is ignored, but it
    is usually a misspelling.

    String values that still contain a #{Name}# token are not checked against allowed
    values or formats, so a file can be checked before its tokens are resolved.
#>

$WinDSCTokenPattern = '#\{.*?\}#'

function New-WinDSCIssue {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates an in-memory object only.')]
    [CmdletBinding()]
    param (
        [ValidateSet('Error', 'Warning')] [string]$Severity,
        [string]$Path,
        [string]$Message
    )
    [pscustomobject]@{ PSTypeName = 'WinDSC.Issue'; Severity = $Severity; Path = $Path; Message = $Message }
}

# --- JSON Schema interpreter -------------------------------------------------------

function Get-WinDSCJsonType {
    [CmdletBinding()]
    [OutputType([string])]
    param ([AllowNull()] [object]$Value)

    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return 'string' }
    if ($Value -is [bool]) { return 'boolean' }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte]) { return 'integer' }
    if ($Value -is [double] -or $Value -is [decimal] -or $Value -is [single]) {
        if ([math]::Floor([double]$Value) -eq [double]$Value) { return 'integer' }
        return 'number'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject] -or $Value -is [System.Collections.IDictionary]) { return 'object' }
    if ($Value -is [System.Collections.IEnumerable]) { return 'array' }
    return 'unknown'
}

# Name/value pairs of a parsed JSON object (or a hashtable).
function Get-WinDSCObjectMember {
    [CmdletBinding()]
    param ([object]$Value)

    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) { [pscustomobject]@{ Name = [string]$key; Value = $Value[$key] } }
    } else {
        foreach ($property in $Value.PSObject.Properties) { [pscustomobject]@{ Name = $property.Name; Value = $property.Value } }
    }
}

# The value of a schema keyword, and whether it is there at all ($false is a value).
function Get-WinDSCSchemaKeyword {
    [CmdletBinding()]
    param ([object]$Schema, [string]$Name)

    $property = $Schema.PSObject.Properties[$Name]
    if ($null -eq $property) { return [pscustomobject]@{ Present = $false; Value = $null } }
    return [pscustomobject]@{ Present = $true; Value = $property.Value }
}

function Join-WinDSCPath {
    [CmdletBinding()]
    [OutputType([string])]
    param ([string]$Path, [string]$Name)
    if ($Name -match '^[A-Za-z_][A-Za-z0-9_]*$') { return "$Path.$Name" }
    return "$Path['$Name']"
}

# Validates $Value against $Schema and adds any issues to $Issues.
function Test-WinDSCSchemaNode {
    [CmdletBinding()]
    param (
        [AllowNull()] [object]$Value,
        [object]$Schema,
        [object]$RootSchema,
        [string]$Path,
        [System.Collections.Generic.List[object]]$Issues
    )

    $ref = Get-WinDSCSchemaKeyword $Schema '$ref'
    if ($ref.Present) {
        if ($ref.Value -notmatch '^#/definitions/(.+)$' -or $null -eq $RootSchema.definitions.PSObject.Properties[$Matches[1]]) {
            throw "Schema error: unsupported or unknown `$ref '$($ref.Value)'."
        }
        $Schema = $RootSchema.definitions.PSObject.Properties[$Matches[1]].Value
    }

    $actualType = Get-WinDSCJsonType $Value
    $isToken = ($actualType -eq 'string') -and ($Value -match $WinDSCTokenPattern)

    $type = Get-WinDSCSchemaKeyword $Schema 'type'
    if ($type.Present) {
        $allowed = @($type.Value)
        $matchesType = ($allowed -contains $actualType) -or ($actualType -eq 'integer' -and $allowed -contains 'number')
        if (-not $matchesType) {
            $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message ("must be {0}, but is {1}" -f ($allowed -join ' or '), $actualType)))
            return
        }
    }

    $anyOf = Get-WinDSCSchemaKeyword $Schema 'anyOf'
    if ($anyOf.Present) {
        $branchResults = @()
        $matched = $null
        foreach ($branch in $anyOf.Value) {
            $branchIssues = New-Object System.Collections.Generic.List[object]
            Test-WinDSCSchemaNode -Value $Value -Schema $branch -RootSchema $RootSchema -Path $Path -Issues $branchIssues
            if (-not ($branchIssues | Where-Object { $_.Severity -eq 'Error' })) { $matched = $branchIssues; break }
            $branchResults += , $branchIssues
        }
        if ($null -ne $matched) {
            foreach ($issue in $matched) { $Issues.Add($issue) }
        } else {
            # Report the errors of the one branch for the value's type, if there is one;
            # they say more than "matches none".
            $typed = @($branchResults | Where-Object { -not ($_ | Where-Object { $_.Path -eq $Path -and $_.Message -like 'must be *' }) })
            if ($typed.Count -eq 1) {
                foreach ($issue in $typed[0]) { $Issues.Add($issue) }
            } else {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "is not in any of the allowed forms"))
            }
        }
    }

    $condition = Get-WinDSCSchemaKeyword $Schema 'if'
    if ($condition.Present) {
        $probe = New-Object System.Collections.Generic.List[object]
        Test-WinDSCSchemaNode -Value $Value -Schema $condition.Value -RootSchema $RootSchema -Path $Path -Issues $probe
        $branchName = if ($probe | Where-Object { $_.Severity -eq 'Error' }) { 'else' } else { 'then' }
        $branch = Get-WinDSCSchemaKeyword $Schema $branchName
        if ($branch.Present) {
            Test-WinDSCSchemaNode -Value $Value -Schema $branch.Value -RootSchema $RootSchema -Path $Path -Issues $Issues
        }
    }

    $enum = Get-WinDSCSchemaKeyword $Schema 'enum'
    if ($enum.Present -and -not $isToken) {
        $found = $false
        foreach ($candidate in $enum.Value) {
            if ([string]$candidate -eq [string]$Value) { $found = $true; break }   # -eq on strings ignores case
        }
        if (-not $found) {
            $shown = @($enum.Value | ForEach-Object { if ($_ -eq '') { '""' } else { $_ } })
            $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message ("'{0}' is not allowed; use one of: {1}" -f $Value, ($shown -join ', '))))
        }
    }

    switch ($actualType) {
        'string' {
            $minLength = Get-WinDSCSchemaKeyword $Schema 'minLength'
            if ($minLength.Present -and $Value.Length -lt $minLength.Value) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message 'must not be empty'))
            }
            $pattern = Get-WinDSCSchemaKeyword $Schema 'pattern'
            if ($pattern.Present -and -not $isToken -and $Value -notmatch $pattern.Value) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "'$Value' is not in the expected format"))
            }
        }
        { $_ -in 'integer', 'number' } {
            $minimum = Get-WinDSCSchemaKeyword $Schema 'minimum'
            $maximum = Get-WinDSCSchemaKeyword $Schema 'maximum'
            if ($minimum.Present -and $Value -lt $minimum.Value) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "$Value is less than $($minimum.Value)"))
            }
            if ($maximum.Present -and $Value -gt $maximum.Value) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "$Value is more than $($maximum.Value)"))
            }
        }
        'array' {
            $items = @($Value)
            $minItems = Get-WinDSCSchemaKeyword $Schema 'minItems'
            if ($minItems.Present -and $items.Count -lt $minItems.Value) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "must have at least $($minItems.Value) item(s)"))
            }
            $itemSchema = Get-WinDSCSchemaKeyword $Schema 'items'
            if ($itemSchema.Present) {
                for ($i = 0; $i -lt $items.Count; $i++) {
                    Test-WinDSCSchemaNode -Value $items[$i] -Schema $itemSchema.Value -RootSchema $RootSchema -Path "$Path[$i]" -Issues $Issues
                }
            }
        }
        'object' {
            $members = @(Get-WinDSCObjectMember $Value)
            $required = Get-WinDSCSchemaKeyword $Schema 'required'
            if ($required.Present) {
                foreach ($name in $required.Value) {
                    if (-not ($members | Where-Object { $_.Name -eq $name })) {
                        $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "is missing the required property '$name'"))
                    }
                }
            }

            $properties = Get-WinDSCSchemaKeyword $Schema 'properties'
            $patternProperties = Get-WinDSCSchemaKeyword $Schema 'patternProperties'
            $additional = Get-WinDSCSchemaKeyword $Schema 'additionalProperties'

            foreach ($member in $members) {
                $memberPath = Join-WinDSCPath -Path $Path -Name $member.Name
                $known = $false

                if ($properties.Present) {
                    # Property names are matched without regard to case, as PowerShell does.
                    $propertySchema = $properties.Value.PSObject.Properties[$member.Name]
                    if ($null -ne $propertySchema) {
                        $known = $true
                        Test-WinDSCSchemaNode -Value $member.Value -Schema $propertySchema.Value -RootSchema $RootSchema -Path $memberPath -Issues $Issues
                        # "deprecated": accepted for older configurations, but has no effect.
                        $deprecated = Get-WinDSCSchemaKeyword $propertySchema.Value 'deprecated'
                        if ($deprecated.Present -and $deprecated.Value -eq $true) {
                            $reason = Get-WinDSCSchemaKeyword $propertySchema.Value 'description'
                            $message = if ($reason.Present) { [string]$reason.Value } else { 'is ignored' }
                            $Issues.Add((New-WinDSCIssue -Severity Warning -Path $memberPath -Message $message))
                        }
                    }
                }
                if ($patternProperties.Present) {
                    foreach ($patternProperty in $patternProperties.Value.PSObject.Properties) {
                        if ($member.Name -match $patternProperty.Name) {
                            $known = $true
                            Test-WinDSCSchemaNode -Value $member.Value -Schema $patternProperty.Value -RootSchema $RootSchema -Path $memberPath -Issues $Issues
                        }
                    }
                }
                if (-not $known -and $additional.Present) {
                    if ($additional.Value -is [bool]) {
                        if (-not $additional.Value) {
                            $Issues.Add((New-WinDSCIssue -Severity Warning -Path $memberPath -Message 'is not a known property and is ignored; check the spelling'))
                        }
                    } else {
                        Test-WinDSCSchemaNode -Value $member.Value -Schema $additional.Value -RootSchema $RootSchema -Path $memberPath -Issues $Issues
                    }
                }
            }
        }
    }
}

# --- Rules a schema cannot express --------------------------------------------------

# IIS names end up in IIS:\ drive paths, where [ and ] are wildcard characters: a site
# named "Shop [EU]" is not found, so it would be created again on every run.
function Add-WinDSCIISNameIssue {
    [CmdletBinding()]
    param ([AllowNull()] [object]$Name, [string]$Path, $Issues)
    if ((Test-WinDSCHasValue $Name) -and $Name -match '[\[\]]') {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "'$Name' contains [ or ], which WinDSC cannot handle in IIS names; rename it"))
    }
}

function Test-WinDSCHasValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param ([AllowNull()] [object]$Value)
    return ($Value -is [string]) -and ($Value -ne '') -and ($Value -notmatch $WinDSCTokenPattern)
}

function Test-WinDSCIsAbsent {
    [CmdletBinding()]
    [OutputType([bool])]
    param ([object]$Item)
    return [string]$Item.Ensure -eq 'Absent'
}

# Adds an error for each key that occurs more than once in $Entries (Key, Path).
function Add-WinDSCDuplicateIssue {
    [CmdletBinding()]
    param (
        [object[]]$Entries,
        [string]$What,
        [System.Collections.Generic.List[object]]$Issues
    )
    $Entries | Where-Object { $_.Key } | Group-Object -Property Key | Where-Object { $_.Count -gt 1 } | ForEach-Object {
        $first = $_.Group[0]
        foreach ($entry in @($_.Group | Select-Object -Skip 1)) {
            $Issues.Add((New-WinDSCIssue -Severity Error -Path $entry.Path -Message "$What '$($entry.Display)' is already defined at $($first.Path)"))
        }
    }
}

# A binding's identity for duplicate checks: protocol, IP address, port and host name.
function Get-WinDSCBindingIdentity {
    param ([object]$Binding)
    Get-WinDSCBindingKey -Protocol $Binding.Protocol -IPAddress $Binding.IPAddress -Port $Binding.Port -HostHeader $Binding.HostHeader
}

function Format-WinDSCBindingDisplay {
    param ([object]$Binding)
    $display = "{0} {1}:{2}" -f $Binding.Protocol, $Binding.HostHeader, $Binding.Port
    if ($Binding.IPAddress -and $Binding.IPAddress -notin @('*', '0.0.0.0')) { $display += " on $($Binding.IPAddress)" }
    $display
}

# Rules for one binding: IP address, and the https-only settings.
function Test-WinDSCBindingRule {
    [CmdletBinding()]
    param (
        [object]$Binding,
        [string]$Path,
        [System.Collections.Generic.List[object]]$Issues
    )

    if ((Test-WinDSCHasValue $Binding.IPAddress) -and $Binding.IPAddress -ne '*') {
        $address = $null
        if (-not [System.Net.IPAddress]::TryParse($Binding.IPAddress.Trim('[', ']'), [ref]$address)) {
            $Issues.Add((New-WinDSCIssue -Severity Error -Path "$Path.IPAddress" -Message "'$($Binding.IPAddress)' is not * or a valid IPv4 or IPv6 address"))
        }
    }

    $isHttps = "$($Binding.Protocol)" -eq 'https' -or "$($Binding.Protocol)" -match $WinDSCTokenPattern
    $httpsOnly = @('SslFlags', 'CertificateThumbprint', 'CertificateSubject', 'CertificateStore')
    if (-not $isHttps) {
        foreach ($name in $httpsOnly) {
            if ($null -ne $Binding.$name) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path "$Path.$name" -Message "only applies to https bindings, but the protocol is '$($Binding.Protocol)'"))
            }
        }
        return
    }

    if ($null -ne $Binding.CertificateThumbprint -and $null -ne $Binding.CertificateSubject) {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "has both CertificateThumbprint and CertificateSubject; use one"))
    } elseif ($null -eq $Binding.CertificateThumbprint -and $null -eq $Binding.CertificateSubject) {
        $Issues.Add((New-WinDSCIssue -Severity Warning -Path $Path -Message "https binding without CertificateThumbprint or CertificateSubject; its certificate must be bound outside WinDSC"))
    }

    if ((Test-WinDSCHasValue $Binding.CertificateThumbprint) -and -not (ConvertTo-WinDSCThumbprint -Thumbprint $Binding.CertificateThumbprint)) {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path "$Path.CertificateThumbprint" -Message "'$($Binding.CertificateThumbprint)' is not a certificate thumbprint (40 hexadecimal digits)"))
    }

    if ((Get-WinDSCJsonType $Binding.SslFlags) -eq 'integer' -and ($Binding.SslFlags -band 1) -and -not $Binding.HostHeader) {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path "$Path.SslFlags" -Message "SNI (SslFlags 1) needs a HostHeader"))
    }
}

# Rules for a list of virtual directories: absolute paths and duplicate names.
function Test-WinDSCVirtualDirectoryRule {
    [CmdletBinding()]
    param (
        [object]$Directories,
        [string]$Path,
        [System.Collections.Generic.List[object]]$Issues
    )

    $keys = @()
    $i = 0
    foreach ($directory in @($Directories)) {
        $directoryPath = "$Path[$i]"
        $i++
        if ((Get-WinDSCJsonType $directory) -ne 'object') { continue }
        if (Test-WinDSCHasValue $directory.Name) {
            $keys += [pscustomobject]@{ Key = $directory.Name.Trim('/').ToLowerInvariant(); Display = $directory.Name; Path = "$directoryPath.Name" }
        }
        Add-WinDSCIISNameIssue -Name $directory.Name -Path "$directoryPath.Name" -Issues $Issues
        $folder = $directory.PhysicalPath
        if (-not (Test-WinDSCIsAbsent $directory) -and (Test-WinDSCHasValue $folder) -and $folder -notmatch '^[A-Za-z]:\\' -and $folder -notmatch '^\\\\[^\\]+\\[^\\]+') {
            $Issues.Add((New-WinDSCIssue -Severity Error -Path "$directoryPath.PhysicalPath" -Message "'$folder' must be an absolute path, e.g. D:\Sites\Shop\images"))
        }
    }
    Add-WinDSCDuplicateIssue -Entries $keys -What 'Virtual directory' -Issues $Issues
}

# Target entries that can never match a server: [ or ] in a name, or a #{Token}# (tokens
# are not resolved in TargetMachineNames or TargetRoles). Returns objects with Path and
# Message.
function Get-WinDSCTargetProblem {
    [CmdletBinding()]
    param (
        [object]$Block,
        [string]$Path
    )

    foreach ($field in 'TargetMachineNames', 'TargetRoles') {
        $i = 0
        foreach ($entry in @($Block.$field)) {
            if ($entry -is [string]) {
                if ($entry -match '#\{.*?\}#') {
                    [pscustomobject]@{ Path = "$Path.$field[$i]"; Message = "'$entry' is a token; tokens are not resolved in $field" }
                } elseif ($field -eq 'TargetMachineNames' -and $entry -match '[\[\]]') {
                    [pscustomobject]@{ Path = "$Path.$field[$i]"; Message = "'$entry' contains [ or ]; computer names cannot, and the only wildcards are * and ?" }
                }
            }
            $i++
        }
    }
}

function Test-WinDSCBlockRule {
    [CmdletBinding()]
    param (
        [object]$Block,
        [string]$Path,
        [System.Collections.Generic.List[object]]$Issues
    )

    # Targeting (review I10): by name, with wildcards, and/or by role.
    $names = @($Block.TargetMachineNames | Where-Object { $_ -is [string] })
    $names | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object {
        $Issues.Add((New-WinDSCIssue -Severity Warning -Path "$Path.TargetMachineNames" -Message "'$($_.Name)' is listed more than once"))
    }
    foreach ($problem in @(Get-WinDSCTargetProblem -Block $Block -Path $Path)) {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path $problem.Path -Message $problem.Message))
    }
    $roles = @($Block.TargetRoles | Where-Object { $_ -is [string] })
    $roles | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object {
        $Issues.Add((New-WinDSCIssue -Severity Warning -Path "$Path.TargetRoles" -Message "'$($_.Name)' is listed more than once"))
    }
    if ($null -eq $Block.PSObject.Properties['TargetMachineNames'] -and $null -eq $Block.PSObject.Properties['TargetRoles']) {
        $Issues.Add((New-WinDSCIssue -Severity Error -Path $Path -Message "needs TargetMachineNames, TargetRoles or both; without them it applies to no server"))
    }

    # Collection values in AdvancedSettings cannot be compared with what IIS has, so they
    # are written on every run and always reported as a change; a WhatIf run or the
    # nightly drift check then always finds drift.
    $settingsSets = @()
    $j = 0
    foreach ($pool in @($Block.IISAppPools)) {
        if ((Get-WinDSCJsonType $pool) -eq 'object') { $settingsSets += [pscustomobject]@{ Path = "$Path.IISAppPools[$j].AdvancedSettings"; Value = $pool.AdvancedSettings } }
        $j++
    }
    $j = 0
    foreach ($site in @($Block.IISWebSites)) {
        if ((Get-WinDSCJsonType $site) -eq 'object') {
            $settingsSets += [pscustomobject]@{ Path = "$Path.IISWebSites[$j].AdvancedSettings"; Value = $site.AdvancedSettings }
            $k = 0
            foreach ($app in @($site.WebApps)) {
                if ((Get-WinDSCJsonType $app) -eq 'object') { $settingsSets += [pscustomobject]@{ Path = "$Path.IISWebSites[$j].WebApps[$k].AdvancedSettings"; Value = $app.AdvancedSettings } }
                $k++
            }
        }
        $j++
    }
    foreach ($set in $settingsSets) {
        $entries = if ((Get-WinDSCJsonType $set.Value) -eq 'array') { @($set.Value) } else { @(, $set.Value) }
        $n = 0
        foreach ($entry in $entries) {
            $entryPath = if ((Get-WinDSCJsonType $set.Value) -eq 'array') { "$($set.Path)[$n]" } else { $set.Path }
            $n++
            if ((Get-WinDSCJsonType $entry) -ne 'object') { continue }
            foreach ($member in Get-WinDSCObjectMember $entry) {
                if ((Get-WinDSCJsonType $member.Value) -eq 'array') {
                    $Issues.Add((New-WinDSCIssue -Severity Warning -Path (Join-WinDSCPath $entryPath $member.Name) -Message "is a collection: it cannot be compared with the server, so it is written on every run and always reported as a change (and as drift by a WhatIf run)"))
                }
            }
        }
    }

    # Server-wide settings must be configuration paths.
    $i = 0
    foreach ($settings in @($Block.IISServerAdvancedSettings | Where-Object { $null -ne $_ })) {
        $settingsPath = if ($Block.IISServerAdvancedSettings -is [array]) { "$Path.IISServerAdvancedSettings[$i]" } else { "$Path.IISServerAdvancedSettings" }
        if ((Get-WinDSCJsonType $settings) -eq 'object') {
            foreach ($member in Get-WinDSCObjectMember $settings) {
                if ($member.Name -notmatch '/' -and $member.Name -notmatch '^_') {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path (Join-WinDSCPath $settingsPath $member.Name) -Message "must be a configuration path containing '/', e.g. system.web/machineKey/validation"))
                }
            }
        }
        $i++
    }

    # Directories
    $directoryKeys = @()
    $i = 0
    foreach ($directory in @($Block.Directories)) {
        $directoryPath = "$Path.Directories[$i]"
        $i++
        if ((Get-WinDSCJsonType $directory) -ne 'object') { continue }
        $folder = $directory.Path
        if (Test-WinDSCHasValue $folder) {
            if ($folder -notmatch '^[A-Za-z]:\\' -and $folder -notmatch '^\\\\[^\\]+\\[^\\]+') {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path "$directoryPath.Path" -Message "'$folder' must be an absolute path, e.g. D:\Sites\Shop or \\server\share\folder"))
            } elseif (Test-WinDSCIsAbsent $directory) {
                $reason = Test-WinDSCProtectedPath -Path $folder
                if ($reason) {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path $directoryPath -Message "Ensure Absent would delete '$folder', but $reason"))
                }
            }
            $directoryKeys += [pscustomobject]@{ Key = $folder.TrimEnd('\').ToLowerInvariant(); Display = $folder; Path = "$directoryPath.Path" }
        }

        if (-not (Test-WinDSCIsAbsent $directory)) {
            $j = 0
            foreach ($permission in @($directory.Permissions)) {
                $permissionPath = "$directoryPath.Permissions[$j]"
                $j++
                if ((Get-WinDSCJsonType $permission) -ne 'object' -or (Test-WinDSCIsAbsent $permission)) { continue }
                $flagChecks = @(
                    @{ Name = 'Access'; Type = [System.Security.AccessControl.FileSystemRights]; Example = 'FullControl, Modify, ReadAndExecute, Read, Write' }
                    @{ Name = 'Inheritance'; Type = [System.Security.AccessControl.InheritanceFlags]; Example = 'None, ContainerInherit, ObjectInherit' }
                    @{ Name = 'Propagation'; Type = [System.Security.AccessControl.PropagationFlags]; Example = 'None, NoPropagateInherit, InheritOnly' }
                )
                foreach ($check in $flagChecks) {
                    $value = $permission.($check.Name)
                    if (-not (Test-WinDSCHasValue $value)) { continue }
                    try {
                        $null = [System.Enum]::Parse($check.Type, $value, $true)
                    } catch {
                        $Issues.Add((New-WinDSCIssue -Severity Error -Path "$permissionPath.$($check.Name)" -Message "'$value' is not valid; use one or more of: $($check.Example)"))
                    }
                }
            }

            # RemoveUnlistedPermissions needs at least one account that keeps access (review I6).
            if ($directory.RemoveUnlistedPermissions -eq $true) {
                $grantedAccounts = @(@($directory.Permissions) | Where-Object { (Get-WinDSCJsonType $_) -eq 'object' -and -not (Test-WinDSCIsAbsent $_) -and (Test-WinDSCHasValue $_.AccountName) } | ForEach-Object { $_.AccountName })
                if ($grantedAccounts.Count -eq 0) {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path "$directoryPath.RemoveUnlistedPermissions" -Message "is true but no account is granted a permission in Permissions; list at least one"))
                } elseif ($directory.InheritPermissions -eq $false -and
                    -not @($grantedAccounts | Where-Object { $_ -match '^((BUILTIN|NT AUTHORITY)\\)?(Administrators|SYSTEM)$|^S-1-5-(18|32-544)$' })) {
                    $Issues.Add((New-WinDSCIssue -Severity Warning -Path "$directoryPath.RemoveUnlistedPermissions" -Message "with InheritPermissions false removes every rule not listed, and neither Administrators nor SYSTEM is listed; they lose access to the folder"))
                }
            }
        }

        # Shares: RemoveUnlistedAccess needs at least one account that keeps access.
        $shares = @(@($directory.Share) + @($directory.Shares) | Where-Object { (Get-WinDSCJsonType $_) -eq 'object' })
        foreach ($share in $shares) {
            if ($share.RemoveUnlistedAccess -ne $true -or (Test-WinDSCIsAbsent $share)) { continue }
            $granted = @($share.Permissions | Where-Object { (Get-WinDSCJsonType $_) -eq 'object' -and -not (Test-WinDSCIsAbsent $_) })
            if ($granted.Count -eq 0) {
                $sharePath = if ($directory.Share -eq $share) { "$directoryPath.Share" } else { "$directoryPath.Shares[$([array]::IndexOf(@($directory.Shares), $share))]" }
                $Issues.Add((New-WinDSCIssue -Severity Error -Path "$sharePath.RemoveUnlistedAccess" -Message "is true but no account is granted access in Permissions; list at least one"))
            }
        }
    }
    Add-WinDSCDuplicateIssue -Entries $directoryKeys -What 'Folder' -Issues $Issues

    # App pools
    $builtInIdentities = @('ApplicationPoolIdentity', 'NetworkService', 'LocalService', 'LocalSystem')
    $poolKeys = @()
    $i = 0
    foreach ($pool in @($Block.IISAppPools)) {
        $poolPath = "$Path.IISAppPools[$i]"
        $i++
        if ((Get-WinDSCJsonType $pool) -ne 'object') { continue }
        if (Test-WinDSCHasValue $pool.Name) {
            $poolKeys += [pscustomobject]@{ Key = $pool.Name.ToLowerInvariant(); Display = $pool.Name; Path = "$poolPath.Name" }
        }
        Add-WinDSCIISNameIssue -Name $pool.Name -Path "$poolPath.Name" -Issues $Issues
        if (Test-WinDSCIsAbsent $pool) { continue }

        if ((Get-WinDSCJsonType $pool.AdvancedSettings) -eq 'object') {
            foreach ($member in Get-WinDSCObjectMember $pool.AdvancedSettings) {
                if ($member.Name -match '/' -and $member.Name -notmatch '^system\.applicationHost/applicationPools/add([./]|$)') {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path (Join-WinDSCPath "$poolPath.AdvancedSettings" $member.Name) -Message "a configuration path on an app pool must start with 'system.applicationHost/applicationPools/add'; use a dotted name such as processModel.idleTimeout instead"))
                }
            }
        }

        if ((Test-WinDSCHasValue $pool.IdentityName) -and $builtInIdentities -notcontains $pool.IdentityName -and -not $pool.PasswordKey) {
            $Issues.Add((New-WinDSCIssue -Severity Warning -Path "$poolPath.IdentityName" -Message "'$($pool.IdentityName)' is an account but the pool has no PasswordKey; it will fail unless the deprecated -SvcAccount parameter names this account"))
        }
    }
    Add-WinDSCDuplicateIssue -Entries $poolKeys -What 'App pool' -Issues $Issues

    # Websites
    $siteKeys = @()
    $i = 0
    foreach ($site in @($Block.IISWebSites)) {
        $sitePath = "$Path.IISWebSites[$i]"
        $i++
        if ((Get-WinDSCJsonType $site) -ne 'object') { continue }
        if (Test-WinDSCHasValue $site.SiteName) {
            $siteKeys += [pscustomobject]@{ Key = $site.SiteName.ToLowerInvariant(); Display = $site.SiteName; Path = "$sitePath.SiteName" }
        }
        Add-WinDSCIISNameIssue -Name $site.SiteName -Path "$sitePath.SiteName" -Issues $Issues

        $bindingKeys = @()
        $j = 0
        foreach ($binding in @($site.Bindings)) {
            $bindingPath = "$sitePath.Bindings[$j]"
            $j++
            if ((Get-WinDSCJsonType $binding) -ne 'object') { continue }
            if ($binding.Protocol -and $binding.Port) {
                $bindingKeys += [pscustomobject]@{ Key = (Get-WinDSCBindingIdentity $binding); Display = (Format-WinDSCBindingDisplay $binding); Path = $bindingPath }
            }
            if (-not (Test-WinDSCIsAbsent $site)) {
                Test-WinDSCBindingRule -Binding $binding -Path $bindingPath -Issues $Issues
            }
        }
        Add-WinDSCDuplicateIssue -Entries $bindingKeys -What 'Binding' -Issues $Issues

        if ($site.RemoveUnlistedBindings -eq $true -and @($site.Bindings | Where-Object { $null -ne $_ }).Count -eq 0) {
            $Issues.Add((New-WinDSCIssue -Severity Error -Path "$sitePath.RemoveUnlistedBindings" -Message "is true but the site has no Bindings; list at least one binding"))
        }
        Test-WinDSCVirtualDirectoryRule -Directories $site.VirtualDirectories -Path "$sitePath.VirtualDirectories" -Issues $Issues

        $appKeys = @()
        $j = 0
        foreach ($app in @($site.WebApps)) {
            if ((Get-WinDSCJsonType $app) -eq 'object') {
                if (Test-WinDSCHasValue $app.Name) {
                    $appKeys += [pscustomobject]@{ Key = $app.Name.Trim('/').ToLowerInvariant(); Display = $app.Name; Path = "$sitePath.WebApps[$j].Name" }
                }
                Add-WinDSCIISNameIssue -Name $app.Name -Path "$sitePath.WebApps[$j].Name" -Issues $Issues
                Test-WinDSCVirtualDirectoryRule -Directories $app.VirtualDirectories -Path "$sitePath.WebApps[$j].VirtualDirectories" -Issues $Issues
            }
            $j++
        }
        Add-WinDSCDuplicateIssue -Entries $appKeys -What 'Application' -Issues $Issues

        # A virtual directory of the site root at the path of an application.
        $j = 0
        foreach ($directory in @($site.VirtualDirectories)) {
            if ((Get-WinDSCJsonType $directory) -eq 'object' -and (Test-WinDSCHasValue $directory.Name)) {
                $directoryKey = $directory.Name.Trim('/').ToLowerInvariant()
                $clash = $appKeys | Where-Object { $_.Key -eq $directoryKey } | Select-Object -First 1
                if ($clash) {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path "$sitePath.VirtualDirectories[$j].Name" -Message "'$($directory.Name)' is also an application ($($clash.Path)); a path is either an application or a virtual directory"))
                }
            }
            $j++
        }
    }
    Add-WinDSCDuplicateIssue -Entries $siteKeys -What 'Website' -Issues $Issues

    # Hosts entries
    $hostKeys = @()
    $i = 0
    foreach ($entry in @($Block.Hosts)) {
        $entryPath = "$Path.Hosts[$i]"
        $i++
        if ((Get-WinDSCJsonType $entry) -ne 'object') { continue }
        if (Test-WinDSCHasValue $entry.HostName) {
            $hostKeys += [pscustomobject]@{ Key = $entry.HostName.ToLowerInvariant(); Display = $entry.HostName; Path = "$entryPath.HostName" }
            if (-not (Test-WinDSCHostName -Name $entry.HostName)) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path "$entryPath.HostName" -Message "'$($entry.HostName)' is not a valid host name: use letters, digits, '-', '_' and '.', in labels of up to 63 characters"))
            }
        }
        if (-not (Test-WinDSCIsAbsent $entry) -and (Test-WinDSCHasValue $entry.IpAddress)) {
            $address = $null
            if (-not [System.Net.IPAddress]::TryParse($entry.IpAddress, [ref]$address)) {
                $Issues.Add((New-WinDSCIssue -Severity Error -Path "$entryPath.IpAddress" -Message "'$($entry.IpAddress)' is not a valid IPv4 or IPv6 address"))
            }
        }
    }
    Add-WinDSCDuplicateIssue -Entries $hostKeys -What 'Hosts entry' -Issues $Issues

    # Certificates
    $certificateKeys = @()
    $i = 0
    foreach ($certificate in @($Block.Certificates)) {
        $certificatePath = "$Path.Certificates[$i]"
        $i++
        if ((Get-WinDSCJsonType $certificate) -ne 'object') { continue }
        $key = if (Test-WinDSCIsAbsent $certificate) { $certificate.Thumbprint } else { $certificate.SecureFile }
        if (Test-WinDSCHasValue $key) {
            $certificateKeys += [pscustomobject]@{ Key = ($key -replace '\s', '').ToLowerInvariant(); Display = $key; Path = $certificatePath }
        }
    }
    Add-WinDSCDuplicateIssue -Entries $certificateKeys -What 'Certificate' -Issues $Issues
}

# Rules across all the blocks that apply to one machine. $Blocks: Index and Block.
function Test-WinDSCMachineRule {
    [CmdletBinding()]
    param (
        [object[]]$Blocks,
        [System.Collections.Generic.List[object]]$Issues
    )

    if ($Blocks.Count -lt 1) { return }

    # The same resource in more than one block: allowed (the later block wins), but
    # worth a warning.
    $resources = @()
    foreach ($entry in $Blocks) {
        $b = $entry.Block
        $p = "[$($entry.Index)]"
        foreach ($pool in @($b.IISAppPools)) { if (Test-WinDSCHasValue $pool.Name) { $resources += [pscustomobject]@{ Kind = 'App pool'; Key = $pool.Name.ToLowerInvariant(); Display = $pool.Name; Block = $p } } }
        foreach ($site in @($b.IISWebSites)) { if (Test-WinDSCHasValue $site.SiteName) { $resources += [pscustomobject]@{ Kind = 'Website'; Key = $site.SiteName.ToLowerInvariant(); Display = $site.SiteName; Block = $p } } }
        foreach ($dir in @($b.Directories)) { if (Test-WinDSCHasValue $dir.Path) { $resources += [pscustomobject]@{ Kind = 'Folder'; Key = $dir.Path.TrimEnd('\').ToLowerInvariant(); Display = $dir.Path; Block = $p } } }
        foreach ($entryHost in @($b.Hosts)) { if (Test-WinDSCHasValue $entryHost.HostName) { $resources += [pscustomobject]@{ Kind = 'Hosts entry'; Key = $entryHost.HostName.ToLowerInvariant(); Display = $entryHost.HostName; Block = $p } } }
        if ((Get-WinDSCJsonType $b.EventLogs) -eq 'object') {
            foreach ($source in Get-WinDSCObjectMember $b.EventLogs) { $resources += [pscustomobject]@{ Kind = 'Event source'; Key = $source.Name.ToLowerInvariant(); Display = $source.Name; Block = $p } }
        }
        if (Test-WinDSCHasValue $b.TimeZone) { $resources += [pscustomobject]@{ Kind = 'TimeZone'; Key = 'timezone'; Display = $b.TimeZone; Block = $p } }
    }
    $resources | Group-Object -Property Kind, Key | ForEach-Object {
        $blocksUsed = @($_.Group | Select-Object -ExpandProperty Block -Unique)
        if ($blocksUsed.Count -gt 1) {
            $first = $_.Group[0]
            $message = if ($first.Kind -eq 'TimeZone') {
                "TimeZone is set in more than one block that applies to the same machine; the last one wins"
            } else {
                "$($first.Kind) '$($first.Display)' is defined in blocks $($blocksUsed -join ', '), which apply to the same machine; the last one wins"
            }
            $Issues.Add((New-WinDSCIssue -Severity Warning -Path $blocksUsed[-1] -Message $message))
        }
    }

    # The final state of each pool on this machine: the last definition wins.
    $poolState = @{}
    foreach ($entry in $Blocks) {
        foreach ($pool in @($entry.Block.IISAppPools)) {
            if (Test-WinDSCHasValue $pool.Name) {
                $poolState[$pool.Name.ToLowerInvariant()] = if (Test-WinDSCIsAbsent $pool) { 'Absent' } else { 'Present' }
            }
        }
    }

    $bindingOwners = @{}
    foreach ($entry in $Blocks) {
        $i = 0
        foreach ($site in @($entry.Block.IISWebSites)) {
            $sitePath = "[$($entry.Index)].IISWebSites[$i]"
            $i++
            if ((Get-WinDSCJsonType $site) -ne 'object' -or (Test-WinDSCIsAbsent $site)) { continue }

            # App pools used by the site and its applications.
            $users = @([pscustomobject]@{ Pool = $site.AppPool; Path = "$sitePath.AppPool"; Label = "Website '$($site.SiteName)'" })
            $j = 0
            foreach ($app in @($site.WebApps)) {
                if ((Get-WinDSCJsonType $app) -eq 'object' -and -not (Test-WinDSCIsAbsent $app)) {
                    $users += [pscustomobject]@{ Pool = $app.AppPool; Path = "$sitePath.WebApps[$j].AppPool"; Label = "Application '$($app.Name)'" }
                }
                $j++
            }
            foreach ($user in $users) {
                if (-not (Test-WinDSCHasValue $user.Pool)) { continue }
                $state = $poolState[$user.Pool.ToLowerInvariant()]
                if ($state -eq 'Absent') {
                    $Issues.Add((New-WinDSCIssue -Severity Error -Path $user.Path -Message "$($user.Label) uses app pool '$($user.Pool)', which the configuration removes (Ensure Absent)"))
                } elseif (-not $state -and $user.Pool -ne 'DefaultAppPool') {
                    $Issues.Add((New-WinDSCIssue -Severity Warning -Path $user.Path -Message "$($user.Label) uses app pool '$($user.Pool)', which is not in IISAppPools; it must already exist on the server"))
                }
            }

            # The same binding on two sites: IIS cannot start both.
            $j = 0
            foreach ($binding in @($site.Bindings)) {
                if ((Get-WinDSCJsonType $binding) -eq 'object' -and $binding.Protocol -and $binding.Port -and (Test-WinDSCHasValue $site.SiteName)) {
                    $display = Format-WinDSCBindingDisplay $binding
                    $key = Get-WinDSCBindingIdentity $binding
                    $owner = $bindingOwners[$key]
                    if ($owner -and $owner.Site -ne $site.SiteName) {
                        $Issues.Add((New-WinDSCIssue -Severity Error -Path "$sitePath.Bindings[$j]" -Message "binding '$display' is also used by website '$($owner.Site)' ($($owner.Path))"))
                    } elseif (-not $owner) {
                        $bindingOwners[$key] = [pscustomobject]@{ Site = $site.SiteName; Path = "$sitePath.Bindings[$j]" }
                    }
                }
                $j++
            }
        }
    }
}

<#
.SYNOPSIS
    Validates a parsed configuration. Returns the issues found (none: it is valid).
.PARAMETER Configuration
    The parsed JSON: an array of blocks (or a single block).
.PARAMETER SchemaPath
    Path of MachineConfiguration.schema.json.
.PARAMETER MachineName
    Check only the blocks for this machine (what a run on it would apply). Without it,
    every block is checked. The rules across blocks are then checked for each name or
    pattern in TargetMachineNames, without roles and with each single role: blocks whose
    patterns differ (WEB* and *01) and servers with several roles are only checked with
    -MachineName and -Roles.
.PARAMETER Roles
    With -MachineName: the roles of that machine, for blocks with TargetRoles.
#>
function Test-WinDSCConfiguration {
    [CmdletBinding()]
    param (
        [AllowNull()] [object]$Configuration,
        [Parameter(Mandatory = $true)] [string]$SchemaPath,
        [string]$MachineName,
        [string[]]$Roles
    )

    $issues = New-Object System.Collections.Generic.List[object]

    if (-not (Test-Path -LiteralPath $SchemaPath)) {
        $issues.Add((New-WinDSCIssue -Severity Error -Path '' -Message "The schema file '$SchemaPath' was not found. Deploy MachineConfiguration.schema.json with the scripts."))
        return $issues.ToArray()
    }
    $schema = Get-Content -LiteralPath $SchemaPath -Raw -Encoding UTF8 | ConvertFrom-Json

    $rootType = Get-WinDSCJsonType $Configuration
    if ($rootType -eq 'object') {
        $blocks = @(, $Configuration)
    } elseif ($rootType -eq 'array') {
        $blocks = @($Configuration)
    } else {
        $issues.Add((New-WinDSCIssue -Severity Error -Path '' -Message "The configuration must be a JSON array of blocks, but is $rootType."))
        return $issues.ToArray()
    }

    $selected = @()
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        if (-not $MachineName -or (Test-WinDSCBlockTarget -Block $blocks[$i] -MachineName $MachineName -Roles $Roles)) {
            $selected += [pscustomobject]@{ Index = $i; Block = $blocks[$i] }
        } elseif ((Get-WinDSCJsonType $blocks[$i]) -eq 'object') {
            # Not for this machine, so not checked; but a target that can never match is
            # worth a warning here too: it is why a server finds no configuration.
            foreach ($problem in @(Get-WinDSCTargetProblem -Block $blocks[$i] -Path "[$i]")) {
                $issues.Add((New-WinDSCIssue -Severity Warning -Path $problem.Path -Message "$($problem.Message), so this block applies to no server"))
            }
        }
    }

    foreach ($entry in $selected) {
        Test-WinDSCSchemaNode -Value $entry.Block -Schema $schema.items -RootSchema $schema -Path "[$($entry.Index)]" -Issues $issues
        if ((Get-WinDSCJsonType $entry.Block) -eq 'object') {
            Test-WinDSCBlockRule -Block $entry.Block -Path "[$($entry.Index)]" -Issues $issues
        }
    }

    # The servers to check the rules across blocks for. Without -MachineName the real
    # servers are not known: each name or pattern stands for one, without roles and with
    # each role in turn.
    $objects = @($selected | Where-Object { (Get-WinDSCJsonType $_.Block) -eq 'object' })
    $probes = if ($MachineName) {
        @([pscustomobject]@{ Name = $MachineName; Roles = @($Roles) })
    } else {
        $names = @($objects | ForEach-Object { @($_.Block.TargetMachineNames) } | Where-Object { $_ -is [string] -and $_ } | Sort-Object -Unique)
        if ($names.Count -eq 0) { $names = @('(any server)') }
        $roleSets = New-Object System.Collections.Generic.List[object]
        $roleSets.Add([string[]]@())
        foreach ($role in @($objects | ForEach-Object { @($_.Block.TargetRoles) } | Where-Object { $_ -is [string] -and $_ } | Sort-Object -Unique)) {
            $roleSets.Add([string[]]@($role))
        }
        foreach ($name in $names) {
            foreach ($roleSet in $roleSets) { [pscustomobject]@{ Name = $name; Roles = $roleSet } }
        }
    }
    foreach ($probe in @($probes)) {
        $machineBlocks = @($objects | Where-Object { Test-WinDSCBlockTarget -Block $_.Block -MachineName $probe.Name -Roles $probe.Roles })
        Test-WinDSCMachineRule -Blocks $machineBlocks -Issues $issues
    }

    # The rules across blocks run once per machine; report each issue once.
    $seen = @{}
    $unique = @(foreach ($issue in $issues) {
        $key = "$($issue.Severity)|$($issue.Path)|$($issue.Message)"
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $issue }
    })
    return $unique
}

<#
.SYNOPSIS
    Checks that every certificate the configuration installs is in a list of files, such
    as the secure files the pipeline downloads (its certificateFiles parameter).
    Returns an Error issue for each SecureFile that is not in the list.
#>
function Test-WinDSCCertificateFileList {
    [CmdletBinding()]
    param (
        [object]$Configuration,
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$FileName,
        [string]$MachineName,
        [string[]]$Roles
    )

    $available = @($FileName | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
    $blocks = @($Configuration)
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        $block = $blocks[$i]
        if ((Get-WinDSCJsonType $block) -ne 'object') { continue }
        if ($MachineName -and -not (Test-WinDSCBlockTarget -Block $block -MachineName $MachineName -Roles $Roles)) { continue }
        $j = 0
        foreach ($certificate in @($block.Certificates)) {
            $path = "[$i].Certificates[$j]"
            $j++
            if ((Get-WinDSCJsonType $certificate) -ne 'object' -or (Test-WinDSCIsAbsent $certificate)) { continue }
            if ((Test-WinDSCHasValue $certificate.SecureFile) -and $available -notcontains $certificate.SecureFile) {
                New-WinDSCIssue -Severity Error -Path "$path.SecureFile" -Message ("'{0}' is not in the certificate files the deployment provides ({1}); add it to the pipeline's certificateFiles parameter" -f $certificate.SecureFile, $(if ($available.Count) { $available -join ', ' } else { 'none' }))
            }
        }
    }
}
