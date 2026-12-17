<#
.SYNOPSIS
    Shared helpers for the WinDSC scripts: per-resource results for the run summary,
    secrets and #{Token}# resolution, and IIS property compare-then-set.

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
        # A change to this resource needs a restart to finish (review I7).
        RestartNeeded = $false
    }
}

# Records that the resource needs a restart to finish, and shows why.
function Set-WinDSCRestartNeeded {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Changes an in-memory object only.')]
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [string]$Reason
    )

    $Result.RestartNeeded = $true
    Write-Warning $Reason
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

    # Values of password and key properties are hidden even when -Secret is not given:
    # they usually come from a token, and a token's value is often a secret.
    $isSecret = $Secret -or ($Location['Name'] -match 'password|secret|key$')
    $shownValue = if ($isSecret) { '(hidden)' } elseif ($Value -is [System.Collections.IDictionary] -or ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string])) { '(collection)' } else { "'$Value'" }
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

# Reads a secret, or any other configuration value, by name. Looks in two places:
#   1. an environment variable of that name (how Azure DevOps passes pipeline variables);
#   2. the PowerShell SecretManagement module (Get-Secret), when it is installed and a
#      vault is registered, for servers that are configured without a pipeline.
# Returns $null when neither has it. An environment value that is just "$(Name)" counts
# as missing: it is what an Azure DevOps env: mapping passes when the variable is not
# defined, and it used to become the password.
function Get-WinDSCSecret {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $value = [Environment]::GetEnvironmentVariable($Name)
    if ($null -ne $value -and $value -notmatch '^\$\([^)]*\)$') { return $value }
    if ($null -ne $value) { Write-Verbose "Environment variable $Name holds '$value': the pipeline variable is not defined." }

    if (Get-Command -Name Get-Secret -ErrorAction SilentlyContinue) {
        try {
            $secret = Get-Secret -Name $Name -AsPlainText -ErrorAction Stop
            if ($null -ne $secret) { return [string]$secret }
        } catch {
            Write-Verbose "Get-Secret found no secret named '$Name'. $($_.Exception.Message)"
        }
    }

    return $null
}

# Replaces #{Name}# tokens in every string of a parsed JSON configuration, in memory.
# Objects and arrays are changed in place; the (possibly new) value is returned, so a
# caller passing a plain string must use the result. Each token's value comes from
# Get-WinDSCSecret. A token with no value is left as it is and its name is added to
# $Missing, so the caller can stop before anything is applied. With $Resolved, every
# value used is added to it, so the run log can hide them (review I11).
#
# Because the values go into strings after the JSON has been parsed, a value can hold any
# character, including the \ and " that broke the JSON when tokens were replaced in the
# file (review B23), and no secret is ever written to disk.
function Resolve-WinDSCToken {
    [CmdletBinding()]
    param (
        [AllowNull()]
        [object]$Value,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[string]]$Missing,

        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[string]]$Resolved
    )

    if ($Value -is [string]) {
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
            param($match)
            $tokenName = $match.Groups[1].Value.Trim()
            $tokenValue = Get-WinDSCSecret -Name $tokenName
            if ($null -eq $tokenValue) {
                [void]$Missing.Add($tokenName)
                return $match.Value
            }
            if ($null -ne $Resolved) { [void]$Resolved.Add($tokenValue) }
            return $tokenValue
        }
        return [regex]::Replace($Value, '#\{(.*?)\}#', $evaluator)
    }

    if ($Value -is [array]) {
        for ($i = 0; $i -lt $Value.Count; $i++) {
            $Value[$i] = Resolve-WinDSCToken -Value $Value[$i] -Missing $Missing -Resolved $Resolved
        }
        return , $Value
    }

    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) {
            $property.Value = Resolve-WinDSCToken -Value $property.Value -Missing $Missing -Resolved $Resolved
        }
    }

    return $Value
}

# Says why a folder must never be deleted, or returns $null if it may be. Refused: drive
# and network share roots, Windows and everything in it, Program Files, ProgramData,
# the Users folder, the current user's profile, the WinDSC scripts folder, any folder
# that contains one of them (review V8), and paths that are not absolute.
function Test-WinDSCProtectedPath {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    # "C:" or "Sites\Old" would be resolved against the current folder, whatever that is.
    if ($Path -notmatch '^[A-Za-z]:\\' -and $Path -notmatch '^\\\\') {
        return "'$Path' is not an absolute path"
    }

    try {
        $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    } catch {
        return "'$Path' is not a valid path"
    }

    if ($full -match '^[A-Za-z]:$') { return 'it is a drive root' }
    if ($full -match '^\\\\[^\\]+(\\[^\\]+)?$') { return 'it is the root of a network share' }

    $windows = "$env:SystemRoot".TrimEnd('\')
    if ($windows -and $full.StartsWith("$windows\", [System.StringComparison]::OrdinalIgnoreCase)) {
        return "it is inside $windows"
    }

    $protected = @(
        $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData,
        (Join-Path $env:SystemDrive 'Users'), $env:USERPROFILE, $PSScriptRoot
    ) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }

    foreach ($folder in $protected) {
        if ($full -ieq $folder) { return "it is a protected folder ($folder)" }
        if ($folder.StartsWith("$full\", [System.StringComparison]::OrdinalIgnoreCase)) { return "it contains the protected folder $folder" }
    }
    return $null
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

# Returns a certificate thumbprint as 40 upper-case hex digits. Thumbprints copied from
# the certificate dialog contain spaces and an invisible left-to-right mark, which made
# an exact comparison fail. Returns $null when the value is not a SHA-1 thumbprint.
function ConvertTo-WinDSCThumbprint {
    param ([string]$Thumbprint)

    $clean = ($Thumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($clean.Length -ne 40) { return $null }
    $clean
}

# A binding's identity as IIS sees it: protocol, IP address, port and host name.
# "*", "" and "0.0.0.0" all mean every address; host names are case-insensitive.
function Get-WinDSCBindingKey {
    param (
        [string]$Protocol,
        [string]$IPAddress,
        [string]$Port,
        [string]$HostHeader
    )

    $address = if ([string]::IsNullOrWhiteSpace($IPAddress) -or $IPAddress -eq '0.0.0.0') { '*' } else { $IPAddress.Trim('[', ']').ToLowerInvariant() }
    $hostName = if ($HostHeader) { $HostHeader.ToLowerInvariant() } else { '' }
    '{0}/{1}/{2}/{3}' -f "$Protocol".ToLowerInvariant(), $address, $Port, $hostName
}

# Splits an IIS bindingInformation string ("IP:Port:Host", where an IPv6 address is in
# brackets and may contain ':') into IPAddress, Port and HostHeader. Returns $null for
# formats without a port in the middle, such as net.tcp's "808:*".
function ConvertFrom-WinDSCBindingInformation {
    param ([string]$BindingInformation)

    if ($BindingInformation -match '^(?<ip>.*):(?<port>\d+):(?<host>[^:]*)$') {
        [pscustomobject]@{ IPAddress = $Matches.ip; Port = $Matches.port; HostHeader = $Matches.host }
    }
}

# Converts an sslFlags value (a number, or names such as "Sni" as IIS sometimes
# returns them) to a number: 1 = SNI, 2 = central certificate store.
function ConvertTo-WinDSCSslFlagValue {
    param ([object]$Value)

    if ($null -eq $Value -or "$Value" -eq '') { return 0 }
    $number = 0
    if ([int]::TryParse("$Value", [ref]$number)) { return $number }
    $names = @{ none = 0; sni = 1; centralcertstore = 2; disablehttp2 = 4; disableocspstp = 8; disablequic = 16; disabletls13overtcp = 32; disablelegacytls = 64 }
    $total = 0
    foreach ($name in "$Value" -split '[,\s]+') {
        if ($name -and $names.ContainsKey($name.ToLowerInvariant())) { $total = $total -bor $names[$name.ToLowerInvariant()] }
    }
    $total
}

# Key storage flags for importing a PFX. The private key is exportable only when asked
# for (review V5): an exportable key can be copied off the server by anyone who can
# read it, while a non-exportable one can only be used where it is.
function Get-WinDSCKeyStorageFlag {
    param (
        [switch]$MachineStore,
        [switch]$Persist,
        [switch]$Exportable
    )

    $flags = if ($MachineStore) {
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet
    } else {
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet
    }
    if ($Persist) { $flags = $flags -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet }
    if ($Exportable) { $flags = $flags -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable }
    $flags
}

# True if $Name is a host name that can go in the hosts file: letters, digits, '-' and
# '_' in dot-separated labels of up to 63 characters, 253 in all (review V11). Rejects
# spaces, '#' and other characters that would corrupt or comment out a hosts line.
function Test-WinDSCHostName {
    param ([string]$Name)

    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -gt 253) { return $false }
    $label = '[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?'
    return $Name -match "^$label(?:\.$label)*\.?$"
}

# Returns a copy of exported settings (hashtables, arrays, objects) in which every value
# whose name ends in "password" is replaced by a #{Token}# named after where it was
# found, e.g. #{Pool1_processModel_password}# (review V10). The export can then be
# used as a configuration: the token is resolved from a secret at apply time.
# $Redacted collects the token names.
function Hide-WinDSCExportSecret {
    param (
        [AllowNull()]
        [object]$Value,

        [string]$Prefix,

        [System.Collections.Generic.List[string]]$Redacted
    )

    if ($null -eq $Value) { return $null }

    if ($Value -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in @($Value.Keys)) {
            $copy[$key] = Hide-WinDSCExportSecretMember -Name "$key" -Value $Value[$key] -Prefix $Prefix -Redacted $Redacted
        }
        return $copy
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $copy = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) {
            $copy[$property.Name] = Hide-WinDSCExportSecretMember -Name $property.Name -Value $property.Value -Prefix $Prefix -Redacted $Redacted
        }
        return [pscustomobject]$copy
    }
    if ($Value -is [array] -or $Value -is [System.Collections.IList]) {
        $items = @()
        $i = 0
        foreach ($item in $Value) {
            $items += , (Hide-WinDSCExportSecret -Value $item -Prefix "${Prefix}_$i" -Redacted $Redacted)
            $i++
        }
        return , $items
    }
    return $Value
}

function Hide-WinDSCExportSecretMember {
    param ([string]$Name, [object]$Value, [string]$Prefix, [System.Collections.Generic.List[string]]$Redacted)

    $path = if ($Prefix) { "${Prefix}_$Name" } else { $Name }
    if ($Name -match '(?i)password$' -and $Value -isnot [System.Collections.IDictionary] -and $Value -isnot [System.Management.Automation.PSCustomObject]) {
        # Empty: nothing to hide. Already a token: hidden before (or never a secret).
        if ([string]::IsNullOrEmpty("$Value") -or "$Value" -match '^#\{.*\}#$') { return $Value }
        $token = ($path -replace '[^A-Za-z0-9_]', '_')
        if ($null -ne $Redacted) { $Redacted.Add($token) }
        return "#{$token}#"
    }
    Hide-WinDSCExportSecret -Value $Value -Prefix $path -Redacted $Redacted
}

# --- Restarts (review I7) ----------------------------------------------------------

# Why a restart is already pending, from before this run: Windows servicing, Windows
# Update or file renames waiting for the next start. Installing features can fail until
# the server restarts. Returns the reasons (none when no restart is pending).
function Get-WinDSCPendingRestart {
    [CmdletBinding()]
    [OutputType([string[]])]
    param ()

    $reasons = @()
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons += 'Windows servicing (Component Based Servicing)'
    }
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons += 'Windows Update'
    }
    $renames = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
    if ($renames -and $renames.PendingFileRenameOperations) {
        $reasons += 'file renames waiting for a restart'
    }
    $reasons
}

# Restarts the server after a delay, so that the pipeline step and the clean-up step
# can finish first, with a planned "application installation" reason in the event log.
function Restart-WinDSCComputer {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [ValidateRange(0, 3600)]
        [int]$DelaySeconds = 60,

        [string]$Reason = 'WinDSC: restart to finish configuration changes'
    )

    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Restart in $DelaySeconds seconds")) {
        $comment = if ($Reason.Length -gt 500) { $Reason.Substring(0, 500) } else { $Reason }
        & (Join-Path $env:windir 'System32\shutdown.exe') /r /t $DelaySeconds /d p:4:2 /c $comment
        if ($LASTEXITCODE -ne 0) { throw "shutdown.exe exited with code $LASTEXITCODE." }
    }
}

# After a run: reports the resources that need a restart, sets the Azure DevOps job
# variable WinDSCRestartNeeded=true when running in a pipeline, and with -AllowReboot
# restarts the server after -DelaySeconds. Returns the resources that need a restart.
function Invoke-WinDSCRestartPolicy {
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([string[]])]
    param (
        [AllowEmptyCollection()]
        [object[]]$Results = @(),

        [switch]$AllowReboot,

        [ValidateRange(0, 3600)]
        [int]$DelaySeconds = 60
    )

    $needed = @($Results | Where-Object { $_ -and $_.PSObject.Properties['RestartNeeded'] -and $_.RestartNeeded -eq $true } |
        ForEach-Object { "{0} '{1}'" -f $_.Resource, $_.Name })
    if ($needed.Count -eq 0) { return }

    $list = $needed -join ', '
    if ($env:TF_BUILD) {
        # Lets the job's later steps act on it.
        Write-Host '##vso[task.setvariable variable=WinDSCRestartNeeded]true'
    }
    if ($AllowReboot) {
        if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Restart in $DelaySeconds seconds to finish: $list")) {
            Restart-WinDSCComputer -DelaySeconds $DelaySeconds -Reason "WinDSC: restart to finish $list" -Confirm:$false
            Write-Warning "The server restarts in $DelaySeconds seconds to finish: $list."
        }
    } else {
        Write-Warning "A restart is needed to finish: $list. Restart the server, or run with -AllowReboot."
    }
    $needed
}

# --- Root web.config of the other bitness (review B22) -------------------------------

# MACHINE/WEBROOT is the root web.config of the running PowerShell's bitness only
# (Framework64 from 64-bit PowerShell). App pools with enable32BitAppOnWin64 read the
# Framework (32-bit) one. Returns the path of the other one, or $null when there is
# none (a 32-bit Windows, or .NET 4 not installed for that bitness).
function Get-WinDSCOtherRootWebConfigPath {
    [CmdletBinding()]
    [OutputType([string])]
    param ()

    $framework = if ([Environment]::Is64BitProcess) { 'Framework' } else { 'Framework64' }
    $path = Join-Path $env:windir "Microsoft.NET\$framework\v4.0.30319\Config\web.config"
    if (Test-Path -LiteralPath $path) { $path } else { $null }
}

# Writes server-wide settings to a root web.config file directly, as XML: the IIS
# cmdlets cannot address the other bitness's file. $Settings holds objects with
# Filter (e.g. system.web/machineKey), Name and Value. Each setting is compared first;
# when any differs, the file is backed up to <file>.windsc.bak and saved once.
# Only simple paths (elements, no [@name='...'] predicates) and single values can be
# written; anything else is reported as a failure.
function Set-WinDSCRootWebConfig {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [object[]]$Settings = @(),

        # For messages, e.g. "32-bit root web.config"
        [string]$Label = $Path
    )

    try {
        $document = New-Object System.Xml.XmlDocument
        $document.PreserveWhitespace = $true
        $document.Load($Path)
    } catch {
        Add-WinDSCFailure -Result $Result -Message "Could not read the $Label ($Path), so the server-wide settings were not written to it. Error: $_"
        return
    }

    $changes = @()
    foreach ($setting in $Settings) {
        $description = "server setting $($setting.Filter).$($setting.Name) in the $Label"
        $value = $setting.Value
        if ($setting.Filter -match '[\[\]@]' -or $setting.Name -match '[^A-Za-z0-9_.:-]') {
            Add-WinDSCFailure -Result $Result -Message "Cannot write $description`: only element paths without [@...] conditions can be written to it. Set it there by hand."
            continue
        }
        if ($value -is [System.Collections.IDictionary] -or ($value -is [System.Collections.IEnumerable] -and $value -isnot [string])) {
            Add-WinDSCFailure -Result $Result -Message "Cannot write $description`: collections can only be set through IIS. Set it there by hand."
            continue
        }

        $node = $document.DocumentElement
        $encrypted = $false
        foreach ($segment in ($setting.Filter.Trim('/') -split '/')) {
            $child = $null
            foreach ($candidate in $node.ChildNodes) {
                if ($candidate.NodeType -eq [System.Xml.XmlNodeType]::Element -and $candidate.LocalName -eq $segment) { $child = $candidate; break }
            }
            if ($null -eq $child) {
                $child = $document.CreateElement($segment, $node.NamespaceURI)
                [void]$node.AppendChild($child)
            }
            if ($child.HasAttribute('configProtectionProvider')) { $encrypted = $true; break }
            $node = $child
        }
        if ($encrypted) {
            Add-WinDSCFailure -Result $Result -Message "Cannot write $description`: that section is encrypted."
            continue
        }

        $desired = if ($value -is [bool]) { "$value".ToLowerInvariant() } else { "$value" }
        if ($node.HasAttribute($setting.Name) -and $node.GetAttribute($setting.Name) -eq $desired) {
            Write-Verbose "$description is already set"
            continue
        }
        $node.SetAttribute($setting.Name, $desired)
        $shown = if ($setting.Name -match 'password|secret|key$') { '(hidden)' } else { "'$desired'" }
        $changes += "Set $description to $shown"
    }

    if ($changes.Count -eq 0) { return }
    if ($PSCmdlet.ShouldProcess($Path, ($changes -join '; '))) {
        try {
            Copy-Item -LiteralPath $Path -Destination "$Path.windsc.bak" -Force -ErrorAction Stop
            $document.Save($Path)
        } catch {
            Add-WinDSCFailure -Result $Result -Message "Could not write the $Label ($Path). Run as Administrator. Error: $_"
            return
        }
    }
    foreach ($change in $changes) { Add-WinDSCChange -Result $Result -Description $change }
}

# --- Run log (review I11) -----------------------------------------------------------

# Replaces every value in $Values found in $Text with ***, longest first, so that the
# values of #{Name}# tokens (secrets, mostly) do not reach a log file, the event log or
# the report. Azure DevOps hides secrets in its own log, but not in files on the server.
# Values shorter than 4 characters are left: hiding every "80" or "true" would make the
# log unreadable, and such a value is no secret.
function Hide-WinDSCTokenValue {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]]$Values
    )

    if (-not $Text -or -not $Values) { return $Text }
    foreach ($value in @($Values | Where-Object { $_ -and $_.Length -ge 4 } | Sort-Object -Property Length -Descending)) {
        $Text = $Text.Replace($value, '***')
    }
    $Text
}

# Starts a transcript of the run in $Folder, named WinDSC-<date>-<time>-<process>.log,
# and deletes the folder's WinDSC-*.log files older than $RetentionDays (0 keeps them
# all). A new folder is created readable only by SYSTEM, Administrators and the account
# running WinDSC; an existing folder keeps its permissions. Runs under -WhatIf too: the
# log is the record of the run. Returns the transcript's path, or $null (with a
# warning) when it could not be started; the run carries on without it.
function Start-WinDSCTranscript {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'The run log is written under -WhatIf too.')]
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Folder,

        [ValidateRange(0, 3650)]
        [int]$RetentionDays = 30
    )

    try {
        if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
            $security = New-Object System.Security.AccessControl.DirectorySecurity
            $security.SetAccessRuleProtection($true, $false)
            $sids = @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) | Select-Object -Unique
            foreach ($sid in $sids) {
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier $sid), 'FullControl',
                    'ContainerInherit, ObjectInherit', 'None', 'Allow')
                $security.AddAccessRule($rule)
            }
            # Created with its permissions in one step, so it is never readable by others.
            [void][System.IO.Directory]::CreateDirectory($Folder, $security)
        } else {
            $exposure = Get-WinDSCLogFolderExposure -Folder $Folder
            if ($exposure) {
                Write-Warning "The log folder $Folder $exposure. A run's log shows configuration details, and holds token values until the run ends. Restrict it to SYSTEM and Administrators, or delete it so the next run creates it."
            }
        }

        if ($RetentionDays -gt 0) {
            $cutoff = (Get-Date).AddDays(-$RetentionDays)
            Get-ChildItem -LiteralPath $Folder -Filter 'WinDSC-*.log' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cutoff } |
                Remove-Item -Force -WhatIf:$false -ErrorAction SilentlyContinue
        }

        $path = Join-Path $Folder ('WinDSC-{0}-{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
        [void](Start-Transcript -LiteralPath $path -WhatIf:$false -ErrorAction Stop)
        return $path
    } catch {
        Write-Warning "Could not start the run log in ${Folder}: $($_.Exception.Message) The run carries on without it."
        return $null
    }
}

# Says who else can read an existing log folder, or owns it, or returns $null when only
# SYSTEM, Administrators, the account running WinDSC, CREATOR OWNER and TrustedInstaller
# can. A folder made by someone else before the first run could be read by them.
function Get-WinDSCLogFolderExposure {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Folder
    )

    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-0',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464',
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $acl = Get-Acl -LiteralPath $Folder
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    $readers = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
            $_.AccessControlType -eq 'Allow' -and
            ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::ReadData) -and
            $trusted -notcontains $_.IdentityReference.Value
        } | ForEach-Object {
            try { $_.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } catch { $_.IdentityReference.Value }
        } | Sort-Object -Unique)

    $problems = @()
    if ($trusted -notcontains $owner) {
        $ownerName = try { (New-Object System.Security.Principal.SecurityIdentifier $owner).Translate([System.Security.Principal.NTAccount]).Value } catch { $owner }
        $problems += "is owned by $ownerName"
    }
    if ($readers.Count -gt 0) { $problems += "can be read by $($readers -join ', ')" }
    if ($problems.Count -eq 0) { return $null }
    $problems -join ' and '
}

# Stops the transcript started by Start-WinDSCTranscript and replaces the values of
# #{Name}# tokens in it with ***.
function Stop-WinDSCTranscript {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'The run log is written under -WhatIf too.')]
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]]$HideValues
    )

    try {
        [void](Stop-Transcript -ErrorAction Stop)
    } catch {
        Write-Verbose "No transcript to stop: $($_.Exception.Message)"
    }
    if (-not $HideValues -or -not (Test-Path -LiteralPath $Path)) { return }
    try {
        $text = [System.IO.File]::ReadAllText($Path)
        $hidden = Hide-WinDSCTokenValue -Text $text -Values $HideValues
        if ($hidden -ne $text) {
            [System.IO.File]::WriteAllText($Path, $hidden, (New-Object System.Text.UTF8Encoding $true))
        }
    } catch {
        Write-Warning "Could not hide the token values in the run log ${Path}: $($_.Exception.Message) Delete it, or restrict who can read it."
    }
}

# The event ID and type of the run summary written to the event log:
#   1000 Information  the configuration was applied (or a WhatIf run found nothing to change)
#   1001 Warning      a WhatIf run found differences (drift)
#   1002 Error        one or more resources failed
#   1003 Error        nothing was applied: unreadable configuration, a token without a
#                     value, or a configuration that is not valid
#   1004 Warning      no block of the configuration targets this server
function Get-WinDSCRunEvent {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateSet('Succeeded', 'Failed', 'NotApplied', 'NoConfiguration')]
        [string]$Outcome,

        [switch]$WhatIfRun,

        [int]$Changed = 0
    )

    switch ($Outcome) {
        'Failed'          { return [pscustomobject]@{ EventId = 1002; EntryType = 'Error' } }
        'NotApplied'      { return [pscustomobject]@{ EventId = 1003; EntryType = 'Error' } }
        'NoConfiguration' { return [pscustomobject]@{ EventId = 1004; EntryType = 'Warning' } }
    }
    if ($WhatIfRun -and $Changed -gt 0) { return [pscustomobject]@{ EventId = 1001; EntryType = 'Warning' } }
    [pscustomobject]@{ EventId = 1000; EntryType = 'Information' }
}

# The text of the run summary event: the outcome, the counts, and every resource that
# changed or failed, with its changes and errors.
function Format-WinDSCRunSummary {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Outcome,

        [AllowEmptyString()]
        [string]$Message,

        [AllowEmptyCollection()]
        [object[]]$Results = @(),

        [switch]$WhatIfRun,

        [string]$ConfigurationPath,

        [string]$TranscriptPath
    )

    $Results = @($Results | Where-Object { $_ })
    $count = { param($status) @($Results | Where-Object { $_.Status -eq $status }).Count }
    $changed = & $count 'Changed'
    $headline = switch ($Outcome) {
        'Failed'          { 'finished with failed resources' }
        'NotApplied'      { 'applied nothing' }
        'NoConfiguration' { 'found no configuration for this server' }
        default {
            if (-not $WhatIfRun) { 'applied the configuration' }
            elseif ($changed -gt 0) { 'found differences from the configuration' }
            else { 'found no differences from the configuration' }
        }
    }
    $run = if ($WhatIfRun) { 'WhatIf run' } else { 'run' }
    $verb = if ($WhatIfRun) { 'would change' } else { 'changed' }

    $lines = @("WinDSC $run on $env:COMPUTERNAME $headline.")
    if ($Message) { $lines += $Message }
    if ($ConfigurationPath) { $lines += "Configuration: $ConfigurationPath" }
    if ($Results.Count -gt 0) {
        $lines += ('{0} {1}, {2} unchanged, {3} failed.' -f $changed, $verb, (& $count 'Unchanged'), (& $count 'Failed'))
    }
    foreach ($r in $Results | Where-Object { $_.Status -ne 'Unchanged' }) {
        $lines += ''
        $lines += ("{0} '{1}': {2}" -f $r.Resource, $r.Name, $r.Status)
        foreach ($c in $r.Changes) { $lines += "    change: $c" }
        foreach ($e in $r.Errors)  { $lines += "    error:  $e" }
        if ($r.RestartNeeded) { $lines += '    restart needed to finish' }
    }
    if ($TranscriptPath) { $lines += ''; $lines += "Log: $TranscriptPath" }
    $lines -join [Environment]::NewLine
}

# Writes the run summary to the event log, as source WinDSC in the Application log,
# creating the source the first time (which needs Administrator rights). Returns $true
# when written; otherwise warns, and the run carries on.
function Write-WinDSCRunEvent {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [int]$EventId,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Information', 'Warning', 'Error')]
        [string]$EntryType,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [string]$Source = 'WinDSC',

        [string]$LogName = 'Application'
    )

    # An event message holds at most 31,839 characters.
    if ($Message.Length -gt 30000) { $Message = $Message.Substring(0, 30000) + [Environment]::NewLine + '(cut short; see the log file)' }
    $entry = @{ LogName = $LogName; Source = $Source; EventId = $EventId; EntryType = $EntryType; Message = $Message; ErrorAction = 'Stop' }
    try {
        Write-EventLog @entry
        return $true
    } catch {
        $firstError = $_.Exception.Message
    }
    try {
        # Most likely the source does not exist yet.
        New-EventLog -LogName $LogName -Source $Source -ErrorAction Stop
        Write-EventLog @entry
        return $true
    } catch {
        Write-Warning "Could not write the run summary to the $LogName event log: $firstError Run as Administrator, or create the source once with: New-EventLog -LogName $LogName -Source $Source"
        return $false
    }
}

# --- Targeting (review I10) ---------------------------------------------------------

# The roles of this server: the WINDSC_ROLES environment variable of the process, or
# else the machine's (set once when the server is built; read directly, so an agent
# service started before it was set still sees it). A comma- or semicolon-separated
# list, e.g. "Web, Api". Returns the roles, trimmed, without duplicates.
function Get-WinDSCServerRole {
    [CmdletBinding()]
    [OutputType([string[]])]
    param ()

    $value = $env:WINDSC_ROLES
    if ([string]::IsNullOrWhiteSpace($value)) {
        $value = [Environment]::GetEnvironmentVariable('WINDSC_ROLES', 'Machine')
    }
    ConvertTo-WinDSCRoleList -Value $value
}

# Splits role lists ("Web, Api", or several strings) into single roles, trimmed, without
# empty entries or duplicates (ignoring case).
function ConvertTo-WinDSCRoleList {
    [CmdletBinding()]
    [OutputType([string[]])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]]$Value
    )

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Value)) {
        foreach ($role in ("$item" -split '[,;]')) {
            $role = $role.Trim()
            if ($role -and $seen.Add($role)) { $role }
        }
    }
}

# Whether a configuration block applies to a server:
#   - TargetMachineNames, if the block has it: one entry matches the computer name.
#     Entries may use the wildcards * (any characters) and ? (one character); case is
#     ignored. "WEB*" matches WEB01 and WEB-API; "WEB0?" matches WEB01 to WEB09.
#   - TargetRoles, if the block has it: the server has at least one of the roles.
# With both, both must match. A block with neither applies to no server.
function Test-WinDSCBlockTarget {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowNull()]
        [object]$Block,

        [Parameter(Mandatory = $true)]
        [string]$MachineName,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]]$Roles
    )

    if ($null -eq $Block -or $Block -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $names = @($Block.TargetMachineNames | Where-Object { $_ -is [string] -and $_ })
    $targetRoles = @($Block.TargetRoles | Where-Object { $_ -is [string] -and $_ })
    if ($names.Count -eq 0 -and $targetRoles.Count -eq 0) { return $false }

    if ($names.Count -gt 0) {
        # [ and ] are not wildcards here: validation refuses them, and a name cannot hold them.
        if (-not @($names | Where-Object { $_ -notmatch '[\[\]]' -and $MachineName -like $_ })) { return $false }
    }
    if ($targetRoles.Count -gt 0) {
        $serverRoles = @(ConvertTo-WinDSCRoleList -Value $Roles)
        if (-not @($targetRoles | Where-Object { $serverRoles -contains $_.Trim() })) { return $false }
    }
    $true
}
