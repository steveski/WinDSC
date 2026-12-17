# ServerManager cmdlets are mocked: nothing is installed or removed.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Server-Features.ps1'

    # Stand-ins for the ServerManager cmdlets (Windows Server only), so they can be mocked.
    function Get-WindowsFeature { param($Name) }
    function Install-WindowsFeature { param($Name, [switch]$IncludeManagementTools) }
    function Uninstall-WindowsFeature { param($Name, [switch]$Remove) }
}

Describe 'Ensure-Server-Features.ps1' {

    BeforeEach {
        Mock Get-Module { [pscustomobject]@{ Name = 'ServerManager' } } -ParameterFilter { $Name -eq 'ServerManager' }
        Mock Import-Module {}
        Mock Get-WindowsFeature { [pscustomobject]@{ Name = $Name; InstallState = 'Installed' } }
        Mock Install-WindowsFeature { [pscustomobject]@{ Success = $true; RestartNeeded = 'No' } }
        Mock Uninstall-WindowsFeature { [pscustomobject]@{ Success = $true; RestartNeeded = 'No' } }
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
    }

    It 'does not install again a feature waiting for a restart, and reports the restart' {
        Mock Get-WindowsFeature { [pscustomobject]@{ Name = $Name; InstallState = 'InstallPending' } }
        & $script -Config ([pscustomobject]@{ EnabledFeatures = @('Web-Server'); DisabledFeatures = @() }) 3>$null

        Should -Invoke Install-WindowsFeature -Times 0 -Exactly
        $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        $WinDSCRunResults[0].RestartNeeded | Should -BeTrue
    }

    It 'does not uninstall again a feature waiting for a restart, and reports the restart' {
        Mock Get-WindowsFeature { [pscustomobject]@{ Name = $Name; InstallState = 'UninstallPending' } }
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Web-Server') }) 3>$null

        Should -Invoke Uninstall-WindowsFeature -Times 0 -Exactly
        $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        $WinDSCRunResults[0].RestartNeeded | Should -BeTrue
    }

    It 'installs a feature that is not installed' {
        Mock Get-WindowsFeature { [pscustomobject]@{ Name = $Name; InstallState = 'Available' } }
        & $script -Config ([pscustomobject]@{ EnabledFeatures = @('Web-Server') })

        Should -Invoke Install-WindowsFeature -Times 1 -Exactly -ParameterFilter { $Name -eq 'Web-Server' }
        $WinDSCRunResults[0].Status | Should -Be 'Changed'
    }

    It 'uninstalls a feature but keeps its files by default (review V12)' {
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Telnet-Client') })

        Should -Invoke Uninstall-WindowsFeature -Times 1 -Exactly -ParameterFilter { $Name -eq 'Telnet-Client' -and -not $Remove }
        $WinDSCRunResults[0].Changes[0] | Should -Be 'Uninstalled feature'
    }

    It 'removes the files only with RemoveFeatureFiles' {
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Telnet-Client'); RemoveFeatureFiles = $true })

        Should -Invoke Uninstall-WindowsFeature -Times 1 -Exactly -ParameterFilter { $Remove }
        $WinDSCRunResults[0].Changes[0] | Should -Match 'removed its files'
    }

    It 'marks a feature that needs a restart, installing or uninstalling (review I7)' {
        Mock Get-WindowsFeature { [pscustomobject]@{ Name = $Name; InstallState = 'Available' } } -ParameterFilter { $Name -eq 'Web-Server' }
        Mock Install-WindowsFeature { [pscustomobject]@{ Success = $true; RestartNeeded = 'Yes' } }
        Mock Uninstall-WindowsFeature { [pscustomobject]@{ Success = $true; RestartNeeded = 'Yes' } }
        & $script -Config ([pscustomobject]@{ EnabledFeatures = @('Web-Server'); DisabledFeatures = @('Telnet-Client') }) -WarningVariable warnings -WarningAction SilentlyContinue

        @($WinDSCRunResults | Where-Object { $_.RestartNeeded }).Count | Should -Be 2
        "$warnings" | Should -Match "Feature 'Web-Server' needs a restart to finish installing"
    }

    It 'does not mark a feature that needs no restart' {
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Telnet-Client') })
        $WinDSCRunResults[0].RestartNeeded | Should -BeFalse
    }

    It 'changes nothing under -WhatIf' {
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Telnet-Client'); RemoveFeatureFiles = $true }) -WhatIf

        Should -Invoke Uninstall-WindowsFeature -Times 0 -Exactly
        $WinDSCRunResults[0].Status | Should -Be 'Changed'
    }
}
