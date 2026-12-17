# Runs Ensure-Directory.ps1 against real folders under TestDrive. The SMB share cmdlets
# are mocked, because real shares need administrator rights.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Directory.ps1'
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    function Invoke-EnsureDirectory {
        param([hashtable]$Config)
        # Same preference as the orchestrator, which child scripts inherit.
        $ErrorActionPreference = 'Stop'
        & $script -Config ([pscustomobject]$Config) 3>$null 6>$null
    }

    function New-Attributes {
        param([hashtable]$Values)
        [pscustomobject]$Values
    }
}

Describe 'Ensure-Directory.ps1' {

    BeforeEach {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }

    AfterEach {
        # Clear attributes so TestDrive can be cleaned up.
        if (Test-Path -LiteralPath $dir) { (Get-Item -LiteralPath $dir -Force).Attributes = 'Directory' }
    }

    It 'creates a missing folder' {
        Invoke-EnsureDirectory @{ Path = $dir }
        Test-Path -LiteralPath $dir -PathType Container | Should -BeTrue
    }

    It 'treats [ and ] in a path literally, never as wildcards' {
        New-Item -ItemType Directory -Path $dir | Out-Null
        $lookAlike = Join-Path $dir 'App1'
        $bracketed = Join-Path $dir 'App[1]'
        New-Item -ItemType Directory -Path $lookAlike | Out-Null

        Invoke-EnsureDirectory @{ Path = $bracketed; Ensure = 'Absent' }
        Test-Path -LiteralPath $lookAlike | Should -BeTrue

        Invoke-EnsureDirectory @{ Path = $bracketed }
        Test-Path -LiteralPath $bracketed | Should -BeTrue
        Invoke-EnsureDirectory @{ Path = $bracketed; Ensure = 'Absent' }
        Test-Path -LiteralPath $bracketed | Should -BeFalse
        Test-Path -LiteralPath $lookAlike | Should -BeTrue
    }

    It 'removes a folder and its contents with Ensure = Absent' {
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -Path (Join-Path $dir 'file.txt') -Value 'x'
        Invoke-EnsureDirectory @{ Path = $dir; Ensure = 'Absent' }
        Test-Path -LiteralPath $dir | Should -BeFalse
    }

    It 'sets attributes' {
        Invoke-EnsureDirectory @{ Path = $dir; Attributes = (New-Attributes @{ Hidden = $true; ReadOnly = $true }) }
        $attributes = (Get-Item -LiteralPath $dir -Force).Attributes
        $attributes.HasFlag([System.IO.FileAttributes]::Hidden)   | Should -BeTrue
        $attributes.HasFlag([System.IO.FileAttributes]::ReadOnly) | Should -BeTrue
    }

    It 'clears one attribute without clearing the others (review B12)' {
        Invoke-EnsureDirectory @{ Path = $dir; Attributes = (New-Attributes @{ Hidden = $true; ReadOnly = $true }) }
        Invoke-EnsureDirectory @{ Path = $dir; Attributes = (New-Attributes @{ Hidden = $false }) }
        $attributes = (Get-Item -LiteralPath $dir -Force).Attributes
        $attributes.HasFlag([System.IO.FileAttributes]::Hidden)   | Should -BeFalse
        $attributes.HasFlag([System.IO.FileAttributes]::ReadOnly) | Should -BeTrue
    }

    It 'can run again on a hidden folder (review B27)' {
        $config = @{ Path = $dir; Attributes = (New-Attributes @{ Hidden = $true }) }
        Invoke-EnsureDirectory $config
        { Invoke-EnsureDirectory $config } | Should -Not -Throw
    }

    It 'grants an NTFS permission' {
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' }) }
        $rule = (Get-Acl -LiteralPath $dir).Access |
            Where-Object { $_.IdentityReference.Value -eq $currentUser -and -not $_.IsInherited }
        $rule | Should -Not -BeNullOrEmpty
        ($rule.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Modify) |
            Should -Be ([System.Security.AccessControl.FileSystemRights]::Modify)
    }

    It 'refuses to delete a drive root, and reports it as Failed (review V8)' {
        # Safe even if the check were broken: Remove-Item is mocked and the drive does not exist.
        Mock Remove-Item {}
        $missingDrive = [char[]](68..90) | Where-Object { -not (Test-Path "$($_):\") } | Select-Object -Last 1
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

        Invoke-EnsureDirectory @{ Path = "$($missingDrive):\"; Ensure = 'Absent' }

        Should -Invoke Remove-Item -Times 0 -Exactly
        $WinDSCRunResults[0].Status | Should -Be 'Failed'
        ($WinDSCRunResults[0].Errors -join "`n") | Should -Match 'drive root'
    }

    It 'refuses a relative path, so nothing is created under the current folder' {
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Push-Location $TestDrive
        try {
            Invoke-EnsureDirectory @{ Path = 'relative-folder' }
            Invoke-EnsureDirectory @{ Path = 'C:relative-folder' }
        } finally {
            Pop-Location
        }
        Test-Path -LiteralPath (Join-Path $TestDrive 'relative-folder') | Should -BeFalse
        $WinDSCRunResults[0].Status | Should -Be 'Failed'
        $WinDSCRunResults[1].Status | Should -Be 'Failed'
        ($WinDSCRunResults[0].Errors -join "`n") | Should -Match 'is not an absolute path'
    }

    It 'removes an explicit NTFS permission with Ensure = Absent' {
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' }) }
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = $currentUser; Ensure = 'Absent' }) }
        (Get-Acl -LiteralPath $dir).Access |
            Where-Object { $_.IdentityReference.Value -eq $currentUser -and -not $_.IsInherited } |
            Should -BeNullOrEmpty
    }

    It 'does not fail on Absent for a DOMAIN\user name that is not present (review B11)' {
        $config = @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = 'Domain\OldUser'; Ensure = 'Absent' }) }
        { Invoke-EnsureDirectory $config } | Should -Not -Throw
    }

    It 'reports Changed on the first run and Unchanged on the next (review B20)' {
        $config = @{
            Path        = $dir
            Attributes  = (New-Attributes @{ ReadOnly = $true })
            Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' })
        }

        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureDirectory $config
        $WinDSCRunResults[0].Status | Should -Be 'Changed'
        $WinDSCRunResults[0].Changes.Count | Should -Be 3   # folder, attribute, permission

        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureDirectory $config
        $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
    }

    It 'treats a permission granted with more rights as already in place' {
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'FullControl' }) }

        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'Read' }) }
        $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
    }

    It 'reports an unknown access right as Failed and carries on' {
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @(
            [pscustomobject]@{ AccountName = $currentUser; Access = 'NotARight' }
            [pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' }
        ) }

        $WinDSCRunResults[0].Status | Should -Be 'Failed'
        (Get-Acl -LiteralPath $dir).Access |
            Where-Object { $_.IdentityReference.Value -eq $currentUser -and -not $_.IsInherited } |
            Should -Not -BeNullOrEmpty
    }

    It 'reports a permission for an account that does not exist as Failed and carries on' {
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        { Invoke-EnsureDirectory @{ Path = $dir; Permissions = @(
            [pscustomobject]@{ AccountName = 'NoSuchDomain\NoSuchUser'; Access = 'Read' }
            [pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' }
        ) } } | Should -Not -Throw

        $WinDSCRunResults[0].Status | Should -Be 'Failed'
        ($WinDSCRunResults[0].Errors -join "`n") | Should -Match "account 'NoSuchDomain\\NoSuchUser' was not found"
        (Get-Acl -LiteralPath $dir).Access |
            Where-Object { $_.IdentityReference.Value -eq $currentUser -and -not $_.IsInherited } |
            Should -Not -BeNullOrEmpty
    }

    It 'accepts an account written as a SID' {
        Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = 'S-1-5-32-545'; Access = 'Read' }) }
        (Get-Acl -LiteralPath $dir).GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' } |
            Should -Not -BeNullOrEmpty
    }

    Context 'inheritance and unlisted permissions (review I6)' {

        BeforeAll {
            function Get-ExplicitRule {
                param ([string]$Path)
                @((Get-Acl -LiteralPath $Path).GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))
            }
            $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $usersSid = 'S-1-5-32-545'
            $fullControl = [pscustomobject]@{ AccountName = $currentUser; Access = 'FullControl' }
        }

        BeforeEach {
            New-Item -ItemType Directory -Path $dir | Out-Null
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        }

        AfterEach {
            # Turn inheritance back on, so TestDrive can always be removed.
            if (Test-Path -LiteralPath $dir) {
                $acl = Get-Acl -LiteralPath $dir
                $acl.SetAccessRuleProtection($false, $false)
                (Get-Item -LiteralPath $dir -Force).SetAccessControl($acl)
            }
        }

        It 'turns off inheritance and keeps the inherited rules as explicit rules' {
            $inherited = @((Get-Acl -LiteralPath $dir).Access | Where-Object IsInherited).Count
            $inherited | Should -BeGreaterThan 0

            Invoke-EnsureDirectory @{ Path = $dir; InheritPermissions = $false }

            $acl = Get-Acl -LiteralPath $dir
            $acl.AreAccessRulesProtected | Should -BeTrue
            @($acl.Access | Where-Object IsInherited).Count | Should -Be 0
            @($acl.Access | Where-Object { -not $_.IsInherited }).Count | Should -Be $inherited
            $WinDSCRunResults[0].Status | Should -Be 'Changed'
        }

        It 'turns inheritance back on, keeping the explicit rules' {
            Invoke-EnsureDirectory @{ Path = $dir; InheritPermissions = $false }
            $explicit = (Get-ExplicitRule $dir).Count

            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory @{ Path = $dir; InheritPermissions = $true }

            $acl = Get-Acl -LiteralPath $dir
            $acl.AreAccessRulesProtected | Should -BeFalse
            @($acl.Access | Where-Object IsInherited).Count | Should -BeGreaterThan 0
            (Get-ExplicitRule $dir).Count | Should -Be $explicit
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'turn on inheritance'
        }

        It 'leaves inheritance alone when InheritPermissions is not set' {
            Invoke-EnsureDirectory @{ Path = $dir; InheritPermissions = $false }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory @{ Path = $dir; Permissions = @($fullControl) }
            (Get-Acl -LiteralPath $dir).AreAccessRulesProtected | Should -BeTrue
        }

        It 'removes explicit rules for unlisted accounts and keeps inherited ones' {
            Invoke-EnsureDirectory @{ Path = $dir; Permissions = @(
                $fullControl
                [pscustomobject]@{ AccountName = 'Users'; Access = 'Read' }) }
            $inheritedBefore = @((Get-Acl -LiteralPath $dir).Access | Where-Object IsInherited).Count

            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory @{ Path = $dir; RemoveUnlistedPermissions = $true; Permissions = @($fullControl) }

            $explicit = Get-ExplicitRule $dir
            @($explicit | Where-Object { $_.IdentityReference.Value -eq $usersSid }).Count | Should -Be 0
            @($explicit | Where-Object { $_.IdentityReference.Value -eq $currentSid }).Count | Should -BeGreaterThan 0
            @((Get-Acl -LiteralPath $dir).Access | Where-Object IsInherited).Count | Should -Be $inheritedBefore
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'remove Allow .* for BUILTIN\\Users, which is not in the configuration'
        }

        It 'with inheritance off, leaves only the listed accounts, and changes nothing on the next run' {
            $config = @{ Path = $dir; InheritPermissions = $false; RemoveUnlistedPermissions = $true; Permissions = @($fullControl) }
            Invoke-EnsureDirectory $config

            $acl = Get-Acl -LiteralPath $dir
            $acl.AreAccessRulesProtected | Should -BeTrue
            @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.IdentityReference.Value -ne $currentSid }).Count | Should -Be 0
            $WinDSCRunResults[0].Status | Should -Be 'Changed'

            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory $config
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'removes nothing when no account is granted a permission' {
            Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Read' }) }
            $sddl = (Get-Acl -LiteralPath $dir).Sddl

            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory @{ Path = $dir; RemoveUnlistedPermissions = $true; Permissions = @(
                [pscustomobject]@{ AccountName = 'Everyone'; Ensure = 'Absent' }) }

            (Get-Acl -LiteralPath $dir).Sddl | Should -Be $sddl
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }

        It 'removes nothing when a listed account does not exist' {
            Invoke-EnsureDirectory @{ Path = $dir; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Read' }) }

            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureDirectory @{ Path = $dir; RemoveUnlistedPermissions = $true; Permissions = @(
                $fullControl
                [pscustomobject]@{ AccountName = 'NoSuchDomain\NoSuchUser'; Access = 'Read' }) }

            @(Get-ExplicitRule $dir | Where-Object { $_.IdentityReference.Value -eq $usersSid }).Count | Should -BeGreaterThan 0
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            ($WinDSCRunResults[0].Errors -join "`n") | Should -Match 'RemoveUnlistedPermissions removed no rules'
        }

        It 'changes nothing under -WhatIf, but lists the inherited rules it would remove' {
            $sddl = (Get-Acl -LiteralPath $dir).Sddl
            & $script -Config ([pscustomobject]@{ Path = $dir; InheritPermissions = $false; RemoveUnlistedPermissions = $true; Permissions = @($fullControl) }) -WhatIf 6>$null

            (Get-Acl -LiteralPath $dir).Sddl | Should -Be $sddl
            $changes = $WinDSCRunResults[0].Changes -join "`n"
            $changes | Should -Match 'turn off inheritance'
            $changes | Should -Match 'for NT AUTHORITY\\SYSTEM, which is not in the configuration'
            $changes | Should -Not -Match ([regex]::Escape("for $currentUser,"))
        }
    }

    Context '-WhatIf (review I1)' {

        It 'does not create a missing folder' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Path = $dir; Attributes = (New-Attributes @{ Hidden = $true }) }) -WhatIf 6>$null

            Test-Path -LiteralPath $dir | Should -BeFalse
            $WinDSCRunResults[0].Status | Should -Be 'Changed'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Created folder'
        }

        It 'does not change attributes or permissions of an existing folder' {
            New-Item -ItemType Directory -Path $dir | Out-Null
            $aclBefore = (Get-Acl -LiteralPath $dir).Sddl
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            & $script -Config ([pscustomobject]@{
                Path        = $dir
                Attributes  = (New-Attributes @{ Hidden = $true })
                Permissions = @([pscustomobject]@{ AccountName = $currentUser; Access = 'Modify' })
            }) -WhatIf 6>$null

            (Get-Item -LiteralPath $dir -Force).Attributes.HasFlag([System.IO.FileAttributes]::Hidden) | Should -BeFalse
            (Get-Acl -LiteralPath $dir).Sddl | Should -Be $aclBefore
            $WinDSCRunResults[0].Changes.Count | Should -Be 2
        }

        It 'does not remove a folder with Ensure = Absent' {
            New-Item -ItemType Directory -Path $dir | Out-Null
            & $script -Config ([pscustomobject]@{ Path = $dir; Ensure = 'Absent' }) -WhatIf 6>$null
            Test-Path -LiteralPath $dir | Should -BeTrue
        }
    }

    Context 'shares (review V7)' {

        BeforeAll {
            # Stand-ins for the SmbShare cmdlets, so they can be mocked.
            function New-SmbShare { param($Name, $Path, $Description, $FullAccess, $ChangeAccess, $ReadAccess) }
            function Get-SmbShare { param($Name) }
            function Get-SmbShareAccess { param($Name) }
            function Grant-SmbShareAccess { param($Name, $AccountName, $AccessRight, [switch]$Force) }
            function Revoke-SmbShareAccess { param($Name, $AccountName, [switch]$Force) }
            function Remove-SmbShare { param($Name, [switch]$Force) }

            function New-AccessEntry {
                param ([string]$Account, [string]$Right)
                [pscustomobject]@{ AccountName = $Account; AccessRight = $Right; AccessControlType = 'Allow' }
            }
        }

        BeforeEach {
            New-Item -ItemType Directory -Path $dir | Out-Null
            Mock New-SmbShare {}
            Mock Get-SmbShare {}
            Mock Get-SmbShareAccess {}
            Mock Grant-SmbShareAccess {}
            Mock Revoke-SmbShareAccess {}
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        }

        It 'creates a share with only the configured access, so Everyone gets nothing' {
            $share = [pscustomobject]@{ Name = 'Data'; Permissions = @(
                    [pscustomobject]@{ AccountName = 'Administrators'; Access = 'FullControl' }
                    [pscustomobject]@{ AccountName = 'DOMAIN\Readers'; Access = 'Read' }) }
            Invoke-EnsureDirectory @{ Path = $dir; Share = $share }

            Should -Invoke New-SmbShare -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Data' -and $Path -eq $dir -and
                "$FullAccess" -eq 'Administrators' -and "$ReadAccess" -eq 'DOMAIN\Readers' -and $null -eq $ChangeAccess
            }
        }

        It 'removes the listed shares of a folder it deletes, but not a share of another folder' {
            Set-Content -LiteralPath (Join-Path $dir 'f.txt') -Value 'x'
            Mock Remove-SmbShare {}
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Data'; Path = "$dir\" } } -ParameterFilter { $Name -eq 'Data' }
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Sub'; Path = "$dir\sub" } } -ParameterFilter { $Name -eq 'Sub' }
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Other'; Path = "$dir-other" } } -ParameterFilter { $Name -eq 'Other' }

            Invoke-EnsureDirectory @{ Path = $dir; Ensure = 'Absent'; Shares = @(
                    [pscustomobject]@{ Name = 'Data' }, [pscustomobject]@{ Name = 'Sub' }, [pscustomobject]@{ Name = 'Other' }, [pscustomobject]@{ Name = 'Gone' }) }

            Test-Path -LiteralPath $dir | Should -BeFalse
            Should -Invoke Remove-SmbShare -Times 1 -Exactly -ParameterFilter { $Name -eq 'Data' }
            Should -Invoke Remove-SmbShare -Times 1 -Exactly -ParameterFilter { $Name -eq 'Sub' }
            Should -Invoke Remove-SmbShare -Times 2 -Exactly
            $WinDSCRunResults[0].Changes | Should -Contain 'Removed share Data'
        }

        It 'gives only Administrators access to a share without permissions' {
            Invoke-EnsureDirectory @{ Path = $dir; Share = [pscustomobject]@{ Name = 'Data' } }

            Should -Invoke New-SmbShare -Times 1 -Exactly -ParameterFilter { "$FullAccess" -eq 'BUILTIN\Administrators' -and $null -eq $ReadAccess }
        }

        It 'leaves access that is not configured on an existing share by default' {
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Data'; Path = $dir } }
            Mock Get-SmbShareAccess { New-AccessEntry 'BUILTIN\Administrators' 'Full'; New-AccessEntry 'Everyone' 'Read' }
            $share = [pscustomobject]@{ Name = 'Data'; Permissions = @([pscustomobject]@{ AccountName = 'Administrators'; Access = 'Full' }) }
            Invoke-EnsureDirectory @{ Path = $dir; Share = $share }

            Should -Invoke Revoke-SmbShareAccess -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'removes access that is not configured with RemoveUnlistedAccess' {
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Data'; Path = $dir } }
            Mock Get-SmbShareAccess { New-AccessEntry 'BUILTIN\Administrators' 'Full'; New-AccessEntry 'Everyone' 'Read'; New-AccessEntry 'DOMAIN\Old' 'Change' }
            $share = [pscustomobject]@{ Name = 'Data'; RemoveUnlistedAccess = $true; Permissions = @(
                    [pscustomobject]@{ AccountName = 'Administrators'; Access = 'Full' }
                    [pscustomobject]@{ AccountName = 'DOMAIN\Old'; Ensure = 'Absent' }) }
            Invoke-EnsureDirectory @{ Path = $dir; Share = $share }

            Should -Invoke Revoke-SmbShareAccess -Times 1 -Exactly -ParameterFilter { $AccountName -eq 'Everyone' }
            Should -Invoke Revoke-SmbShareAccess -Times 1 -Exactly -ParameterFilter { $AccountName -eq 'DOMAIN\Old' }
            Should -Invoke Revoke-SmbShareAccess -Times 0 -Exactly -ParameterFilter { $AccountName -like '*Administrators' }
        }

        It 'removes nothing under -WhatIf, but lists it' {
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Data'; Path = $dir } }
            Mock Get-SmbShareAccess { New-AccessEntry 'BUILTIN\Administrators' 'Full'; New-AccessEntry 'Everyone' 'Read' }
            $share = [pscustomobject]@{ Name = 'Data'; RemoveUnlistedAccess = $true; Permissions = @([pscustomobject]@{ AccountName = 'Administrators'; Access = 'Full' }) }
            & $script -Config ([pscustomobject]@{ Path = $dir; Share = $share }) -WhatIf 6>$null

            Should -Invoke Revoke-SmbShareAccess -Times 0 -Exactly
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Removed share access Read for Everyone'
        }

        It 'never removes all access when no account is granted any' {
            Mock Get-SmbShare { [pscustomobject]@{ Name = 'Data'; Path = $dir } }
            Mock Get-SmbShareAccess { New-AccessEntry 'Everyone' 'Read' }
            $share = [pscustomobject]@{ Name = 'Data'; RemoveUnlistedAccess = $true; Permissions = @([pscustomobject]@{ AccountName = 'DOMAIN\Old'; Ensure = 'Absent' }) }
            Invoke-EnsureDirectory @{ Path = $dir; Share = $share }

            Should -Invoke Revoke-SmbShareAccess -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }
    }
}
