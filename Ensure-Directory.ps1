<#
.SYNOPSIS
    Ensures a directory exists with specified attributes, permissions, and share settings.

.DESCRIPTION
    This script is designed to be idempotent. It checks the current state of the directory
    and applies changes only if necessary. Supports -WhatIf.

.PARAMETER Config
    A hashtable or custom object containing the directory configuration.
    Expected structure:
    {
        "Path": "e:\\BusinessObjects",
        "Attributes": { "ReadOnly": false, "Hidden": false, "System": false },
        "Permissions": [ { "AccountName": "Domain\\User", "Access": "FullControl" } ],
        "Share": { ... }
    }
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

Write-Verbose "Ensuring Directory: $($Config.Path)"

$result = New-WinDSCResult -Resource 'Directory' -Name $Config.Path
$ensureDir = if ($Config.Ensure) { $Config.Ensure } else { "Present" }

# Returns the SID for an account name, or $null if it cannot be resolved.
function Get-AccountSid {
    param ([string]$AccountName)
    try {
        return (New-Object System.Security.Principal.NTAccount($AccountName)).Translate([System.Security.Principal.SecurityIdentifier])
    } catch {
        return $null
    }
}

# 1. Ensure Directory Exists or Absent
if ($ensureDir -eq "Absent") {
    # A drive root, system folder or mistyped path must never be deleted (review V8).
    $protectedReason = Test-WinDSCProtectedPath -Path $Config.Path
    if ($protectedReason) {
        Add-WinDSCFailure -Result $result -Message "Refusing to delete '$($Config.Path)': $protectedReason."
        Complete-WinDSCResult -Result $result
        return
    }

    if (Test-Path -Path $Config.Path) {
        if ($PSCmdlet.ShouldProcess($Config.Path, "Remove folder and its contents")) {
            Write-Verbose "Directory exists and Ensure is Absent. Removing: $($Config.Path)"
            Remove-Item -Path $Config.Path -Recurse -Force
        }
        Add-WinDSCChange -Result $result -Description "Removed folder"
    }
    Complete-WinDSCResult -Result $result
    return # Skip the rest of the configuration
}

if (-not (Test-Path -Path $Config.Path)) {
    if ($PSCmdlet.ShouldProcess($Config.Path, "Create folder")) {
        Write-Verbose "Directory does not exist. Creating: $($Config.Path)"
        New-Item -Path $Config.Path -ItemType Directory -Force | Out-Null
    }
    Add-WinDSCChange -Result $result -Description "Created folder"
} else {
    Write-Verbose "Directory already exists: $($Config.Path)"
}

if (-not (Test-Path -Path $Config.Path)) {
    # Only under -WhatIf: the folder was not created, so its attributes, permissions and
    # shares cannot be compared. They would all be applied to the new folder.
    if ($Config.Attributes -or $Config.Permissions -or $Config.Share -or $Config.Shares) {
        Add-WinDSCChange -Result $result -Description "Apply the configured attributes, permissions and shares to the new folder"
    }
    Complete-WinDSCResult -Result $result
    return
}

# 2. Apply Attributes
if ($Config.Attributes) {
    # -Force: without it Get-Item cannot see hidden folders, so a folder set to
    # Hidden made every later run fail here.
    $item = Get-Item -Path $Config.Path -Force
    $desiredAttributes = $item.Attributes
    $attributeChanges = @()

    foreach ($attributeName in @('ReadOnly', 'Hidden', 'System')) {
        $wanted = $Config.Attributes.$attributeName
        if ($null -eq $wanted) { continue }

        $flag = [System.IO.FileAttributes]$attributeName
        if ($desiredAttributes.HasFlag($flag) -ne [bool]$wanted) {
            if ($wanted) {
                $desiredAttributes = $desiredAttributes -bor $flag
            } else {
                $desiredAttributes = $desiredAttributes -band (-bnot $flag)
            }
            $attributeChanges += "$attributeName=$([bool]$wanted)"
        }
    }

    if ($attributeChanges.Count -gt 0) {
        $description = "Set attributes: $($attributeChanges -join ', ')"
        if ($PSCmdlet.ShouldProcess($Config.Path, $description)) {
            Write-Verbose $description
            $item.Attributes = $desiredAttributes
        }
        Add-WinDSCChange -Result $result -Description $description
    }
}

# 3. Apply Permissions (ACLs)
if ($Config.Permissions) {
    $acl = Get-Acl -Path $Config.Path
    $aclChanges = @()

    foreach ($perm in $Config.Permissions) {
        $acc = $perm.AccountName
        $ensurePerm = if ($perm.Ensure) { $perm.Ensure } else { "Present" }

        if ($ensurePerm -eq "Absent") {
            # Match "DOMAIN\user" exactly, or a bare name ("Administrators") against
            # "BUILTIN\Administrators". Plain string comparison: account names must not
            # be treated as regex (e.g. "Domain\OldUser" contains the invalid escape "\O").
            # Inherited rules cannot be removed here, so only explicit rules count.
            $rules = $acl.Access | Where-Object {
                -not $_.IsInherited -and (
                    $_.IdentityReference.Value -eq $acc -or
                    $_.IdentityReference.Value.EndsWith("\$acc", [System.StringComparison]::OrdinalIgnoreCase)
                )
            }
            if ($rules) {
                foreach ($rule in $rules) {
                    # Needs specific cast back to FileSystemAccessRule
                    $accessRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $rule.IdentityReference,
                        $rule.FileSystemRights,
                        $rule.InheritanceFlags,
                        $rule.PropagationFlags,
                        $rule.AccessControlType
                    )
                    [void]$acl.RemoveAccessRule($accessRule)
                }
                $aclChanges += "remove permissions for $acc"
            } else {
                Write-Verbose "No explicit NTFS permissions found to remove for $acc"
            }
        } else {
            # Default to Allow if not specified
            $type = if ($perm.Type) { $perm.Type } else { "Allow" }
            # Default to ContainerInherit, ObjectInherit if not specified (standard for folders)
            $inheritance = if ($perm.Inheritance) { $perm.Inheritance } else { "ContainerInherit, ObjectInherit" }
            $propagation = if ($perm.Propagation) { $perm.Propagation } else { "None" }

            try {
                $accessRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $acc,
                    $perm.Access,
                    $inheritance,
                    $propagation,
                    $type
                )
            }
            catch {
                Add-WinDSCFailure -Result $result -Message "Failed to create access rule for ${acc} on $($Config.Path): $_"
                continue
            }

            # Only add the rule if no explicit rule already grants at least these rights
            # with the same inheritance. Comparing SIDs makes "Users" match "BUILTIN\Users".
            $sid = Get-AccountSid -AccountName $acc
            $alreadyGranted = $false
            if ($sid) {
                $existingRules = $acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier])
                foreach ($existingRule in $existingRules) {
                    if ($existingRule.IdentityReference -eq $sid -and
                        $existingRule.AccessControlType -eq $accessRule.AccessControlType -and
                        $existingRule.InheritanceFlags -eq $accessRule.InheritanceFlags -and
                        $existingRule.PropagationFlags -eq $accessRule.PropagationFlags -and
                        ($existingRule.FileSystemRights -band $accessRule.FileSystemRights) -eq $accessRule.FileSystemRights) {
                        $alreadyGranted = $true
                        break
                    }
                }
            }

            if ($alreadyGranted) {
                Write-Verbose "Permission $($perm.Access) for $acc is already in place"
            } else {
                $acl.AddAccessRule($accessRule)
                $aclChanges += "grant $($perm.Access) to $acc"
            }
        }
    }

    if ($aclChanges.Count -gt 0) {
        $description = "Permissions: $($aclChanges -join '; ')"
        if ($PSCmdlet.ShouldProcess($Config.Path, $description)) {
            try {
                # SetAccessControl writes only the access rules. Set-Acl also rewrites the
                # owner and can fail with "The security identifier is not allowed to be
                # the owner of this object".
                (Get-Item -Path $Config.Path -Force).SetAccessControl($acl)
                Add-WinDSCChange -Result $result -Description $description
            } catch {
                Add-WinDSCFailure -Result $result -Message "Failed to set permissions on $($Config.Path): $_"
            }
        } else {
            Add-WinDSCChange -Result $result -Description $description
        }
    }
}

# 4. Ensure Shares

# True if a share access entry's account ($EntryName, e.g. "BUILTIN\Administrators") is
# the configured account ($Account, e.g. "Administrators" or "BUILTIN\Administrators").
function Test-ShareAccountMatch {
    param ([string]$EntryName, [string]$Account)
    $EntryName -eq $Account -or $EntryName.EndsWith("\$Account", [System.StringComparison]::OrdinalIgnoreCase)
}

# SMB calls it "Full"; NTFS, and so many configurations, "FullControl".
function ConvertTo-ShareAccessRight {
    param ([string]$Access)
    if ($Access -eq 'FullControl') { 'Full' } else { $Access }
}
$sharesToProcess = @()
if ($Config.Share) { $sharesToProcess += $Config.Share }
if ($Config.Shares) { $sharesToProcess += $Config.Shares }

foreach ($shareConfig in $sharesToProcess) {
    if (-not $shareConfig.Name) { continue }

    $shareName = $shareConfig.Name
    $ensureShare = if ($shareConfig.Ensure) { $shareConfig.Ensure } else { "Present" }
    Write-Verbose "Ensuring Share: $shareName"

    $existing = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue

    if ($ensureShare -eq "Absent") {
        if ($existing) {
            if ($PSCmdlet.ShouldProcess($shareName, "Remove share")) {
                Remove-SmbShare -Name $shareName -Force
            }
            Add-WinDSCChange -Result $result -Description "Removed share $shareName"
        }
        continue
    }

    if ($existing) {
        if ($existing.Path -ne $Config.Path) {
            Add-WinDSCFailure -Result $result -Message "Share $shareName exists but points to a different path ($($existing.Path)). Fix it manually or rename the share."
            continue
        }
    } else {
        # Create the share with the configured access only. Without access parameters,
        # New-SmbShare grants Everyone Read, which then stayed on every share (review V7).
        # With no permissions configured, only Administrators get access.
        $createParams = @{ Name = $shareName; Path = $Config.Path; Description = $shareConfig.Description; ErrorAction = 'Stop' }
        $grants = @{ Full = @(); Change = @(); Read = @() }
        foreach ($perm in @($shareConfig.Permissions)) {
            if (-not $perm -or -not $perm.AccountName -or $perm.Ensure -eq 'Absent') { continue }
            $right = ConvertTo-ShareAccessRight $perm.Access
            if ($grants.ContainsKey($right)) { $grants[$right] += $perm.AccountName }
        }
        if ($grants.Full.Count + $grants.Change.Count + $grants.Read.Count -eq 0) {
            $grants.Full = @('BUILTIN\Administrators')
        }
        if ($grants.Full.Count) { $createParams.FullAccess = $grants.Full }
        if ($grants.Change.Count) { $createParams.ChangeAccess = $grants.Change }
        if ($grants.Read.Count) { $createParams.ReadAccess = $grants.Read }

        if ($PSCmdlet.ShouldProcess($shareName, "Create share for $($Config.Path)")) {
            try {
                New-SmbShare @createParams | Out-Null
                Write-Verbose "Created Share $shareName"
            } catch {
                Add-WinDSCFailure -Result $result -Message "Failed to create share ${shareName}: $_"
                continue
            }
        }
        Add-WinDSCChange -Result $result -Description "Created share $shareName"
    }

    if (-not $shareConfig.Permissions) {
        if ($shareConfig.RemoveUnlistedAccess -eq $true) {
            Add-WinDSCFailure -Result $result -Message "Share ${shareName}: RemoveUnlistedAccess is set but no Permissions are configured, so no access was removed."
        }
        continue
    }

    # Under -WhatIf a new share was not created, so there is nothing to compare against:
    # every listed permission would be applied.
    $currentAccess = @()
    if ($existing -or -not $WhatIfPreference) {
        $currentAccess = @(Get-SmbShareAccess -Name $shareName -ErrorAction SilentlyContinue)
    }

    foreach ($perm in $shareConfig.Permissions) {
        $acc = $perm.AccountName
        $ensurePerm = if ($perm.Ensure) { $perm.Ensure } else { "Present" }

        # "Everyone" matches "Everyone"; "Administrators" matches "BUILTIN\Administrators".
        $accountEntries = @($currentAccess | Where-Object { Test-ShareAccountMatch -EntryName $_.AccountName -Account $acc })

        if ($ensurePerm -eq "Absent") {
            if ($accountEntries.Count -eq 0) {
                Write-Verbose "No share access to remove for $acc on $shareName"
                continue
            }
            $description = "Removed share access for $acc on $shareName"
            if ($PSCmdlet.ShouldProcess($shareName, "Revoke share access for $acc")) {
                try {
                    Revoke-SmbShareAccess -Name $shareName -AccountName $acc -Force -ErrorAction Stop | Out-Null
                    Add-WinDSCChange -Result $result -Description $description
                } catch {
                    Add-WinDSCFailure -Result $result -Message "Failed to revoke share access for ${acc} on ${shareName}: $_"
                }
            } else {
                Add-WinDSCChange -Result $result -Description $description
            }
        } else {
            $access = ConvertTo-ShareAccessRight $perm.Access

            $alreadyGranted = $accountEntries | Where-Object {
                [string]$_.AccessControlType -eq 'Allow' -and [string]$_.AccessRight -eq $access
            }
            if ($alreadyGranted) {
                Write-Verbose "Share access $access for $acc on $shareName is already in place"
                continue
            }

            # Grant-SmbShareAccess handles adding/updating
            $description = "Granted share access $access to $acc on $shareName"
            if ($PSCmdlet.ShouldProcess($shareName, "Grant share access $access to $acc")) {
                try {
                    Grant-SmbShareAccess -Name $shareName -AccountName $acc -AccessRight $access -Force -ErrorAction Stop | Out-Null
                    Add-WinDSCChange -Result $result -Description $description
                } catch {
                    Add-WinDSCFailure -Result $result -Message "Failed to grant share access for ${acc} on ${shareName}: $_"
                }
            } else {
                Add-WinDSCChange -Result $result -Description $description
            }
        }
    }

    # Access for accounts that are not in Permissions: removed only with RemoveUnlistedAccess.
    # Accounts with Ensure Absent were handled above, so they count as listed here.
    $mentioned = @($shareConfig.Permissions | Where-Object { $_ -and $_.AccountName } | ForEach-Object { $_.AccountName })
    $listed = @($shareConfig.Permissions | Where-Object { $_ -and $_.AccountName -and $_.Ensure -ne 'Absent' } | ForEach-Object { $_.AccountName })
    foreach ($entry in @($currentAccess | Where-Object { [string]$_.AccessControlType -eq 'Allow' })) {
        $isListed = @($mentioned | Where-Object { Test-ShareAccountMatch -EntryName $entry.AccountName -Account $_ }).Count -gt 0
        if ($isListed) { continue }

        if ($shareConfig.RemoveUnlistedAccess -ne $true) {
            Write-Verbose "Share access $($entry.AccessRight) for $($entry.AccountName) on $shareName is not in the configuration; leaving it (set RemoveUnlistedAccess to remove it)."
            continue
        }
        if ($listed.Count -eq 0) {
            Add-WinDSCFailure -Result $result -Message "Share ${shareName}: RemoveUnlistedAccess is set but no account is granted access, so $($entry.AccountName) was kept."
            continue
        }

        $description = "Removed share access $($entry.AccessRight) for $($entry.AccountName) on $shareName, which is not in the configuration"
        if ($PSCmdlet.ShouldProcess($shareName, "Revoke share access for $($entry.AccountName)")) {
            try {
                Revoke-SmbShareAccess -Name $shareName -AccountName $entry.AccountName -Force -ErrorAction Stop | Out-Null
                Add-WinDSCChange -Result $result -Description $description
            } catch {
                Add-WinDSCFailure -Result $result -Message "Failed to revoke share access for $($entry.AccountName) on ${shareName}: $_"
            }
        } else {
            Add-WinDSCChange -Result $result -Description $description
        }
    }
}

Complete-WinDSCResult -Result $result
