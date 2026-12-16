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

    It 'changes nothing under -WhatIf' {
        & $script -Config ([pscustomobject]@{ DisabledFeatures = @('Telnet-Client'); RemoveFeatureFiles = $true }) -WhatIf

        Should -Invoke Uninstall-WindowsFeature -Times 0 -Exactly
        $WinDSCRunResults[0].Status | Should -Be 'Changed'
    }
}
