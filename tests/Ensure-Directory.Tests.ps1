# Runs Ensure-Directory.ps1 against real folders under TestDrive. Shares are not
# covered (they need administrator rights).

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
}
