# IIS is not needed: WebAdministration cmdlets and the IIS:\ provider calls are mocked.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-AppPool.ps1'

    # Stand-ins for WebAdministration cmdlets so they can be mocked on machines without IIS.
    function New-WebAppPool { param($Name) }
    function Remove-WebAppPool { param($Name) }
    function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
    function Get-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Location) }
}

Describe 'Ensure-AppPool.ps1' {

    BeforeEach {
        # The pool as IIS currently has it. PSPath is there because the script pipes
        # the pool to Set-Item, which binds -Path from it (as real IIS objects do).
        $pool = [pscustomobject]@{
            PSPath                = 'IIS:\AppPools\Pool1'
            name                  = 'Pool1'
            managedRuntimeVersion = 'v4.0'
            enable32BitAppOnWin64 = $false
            managedPipelineMode   = 'Integrated'
        }

        $iis = @{ PoolExists = $true }

        Mock Import-Module {}
        Mock Test-Path { $iis.PoolExists } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-Item { $pool } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-ItemProperty {} -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-WebConfigurationProperty {}
        Mock Set-Item {}
        Mock Set-ItemProperty {}
        Mock Set-WebConfigurationProperty {}
        Mock New-WebAppPool { $iis.PoolExists = $true }
        Mock Write-Host {}
    }

    Context 'basic properties (review B7)' {

        It 'leaves ManagedRuntimeVersion alone when it is not configured' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; ManagedPipelineMode = 'Classic' })

            $pool.managedRuntimeVersion | Should -Be 'v4.0'
            $pool.managedPipelineMode   | Should -Be 'Classic'
            Should -Invoke Set-Item -Times 1 -Exactly
        }

        It 'sets ManagedRuntimeVersion "" (No Managed Code) when configured explicitly' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; ManagedRuntimeVersion = '' })

            $pool.managedRuntimeVersion | Should -Be ''
            Should -Invoke Set-Item -Times 1 -Exactly
        }

        It 'makes no change when the pool already matches (idempotent)' {
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'; ManagedRuntimeVersion = 'v4.0'; ManagedPipelineMode = 'Integrated'; Enable32BitAppOnWin64 = $false
            })

            Should -Invoke Set-Item -Times 0 -Exactly
        }

        It 'creates the pool when it does not exist, then applies its settings' {
            $iis.PoolExists = $false
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; ManagedPipelineMode = 'Classic' })

            Should -Invoke New-WebAppPool -Times 1 -Exactly -ParameterFilter { $Name -eq 'Pool1' }
            Should -Invoke Set-Item -Times 1 -Exactly
        }
    }

    Context 'advanced settings' {

        It 'sets a dotted property with Set-ItemProperty, in camelCase' {
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'; AdvancedSettings = [pscustomobject]@{ 'ProcessModel.idleTimeout' = '00:00:00' }
            })

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'processModel.idleTimeout' -and $Value -eq '00:00:00'
            }
        }

        It 'filters a nested configuration path to the pool''s <add> element (review B15)' {
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'
                AdvancedSettings = [pscustomobject]@{ 'system.applicationHost/applicationPools/add/processModel.idleTimeout' = '00:10:00' }
            })

            Should -Invoke Set-WebConfigurationProperty -Times 1 -Exactly -ParameterFilter {
                $Filter -eq "system.applicationHost/applicationPools/add[@name='Pool1']/processModel" -and $Name -eq 'idleTimeout'
            }
        }

        It 'filters an attribute on the <add> element itself' {
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'
                AdvancedSettings = [pscustomobject]@{ 'system.applicationHost/applicationPools/add.autoStart' = $true }
            })

            Should -Invoke Set-WebConfigurationProperty -Times 1 -Exactly -ParameterFilter {
                $Filter -eq "system.applicationHost/applicationPools/add[@name='Pool1']" -and $Name -eq 'autoStart'
            }
        }

        It 'skips a configuration path that is not under the pool''s <add> element, and reports it as Failed' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'
                AdvancedSettings = [pscustomobject]@{ 'system.applicationHost/applicationPoolDefaults.startMode' = 'AlwaysRunning' }
            }) 3>$null

            Should -Invoke Set-WebConfigurationProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }

        It 'does not set a property that already has the configured value' {
            Mock Get-ItemProperty { [pscustomobject]@{ Value = 'AlwaysRunning' } } -ParameterFilter { $Name -eq 'startMode' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; AdvancedSettings = [pscustomobject]@{ StartMode = 'AlwaysRunning' } })

            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }
    }

    Context 'identity' {

        It 'sets the identity when IdentityName matches -SvcAccount' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'S3cret!'

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'processModel' -and $Value.userName -eq 'DOMAIN\svc' -and $Value.identityType -eq 3
            }
        }

        It 'never writes the password to the console (review V1)' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'S3cret!'

            Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { "$Object" -match 'S3cret' }
        }

        It 'does not set the identity again when account and password are already current (review B21)' {
            Mock Get-ItemProperty { 'DOMAIN\svc' }   -ParameterFilter { $Name -eq 'processModel.userName' }
            Mock Get-ItemProperty { 'SpecificUser' } -ParameterFilter { $Name -eq 'processModel.identityType' }
            Mock Get-ItemProperty { 'S3cret!' }      -ParameterFilter { $Name -eq 'processModel.password' }

            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'S3cret!'

            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
        }

        It 'sets the identity again when the password has changed' {
            Mock Get-ItemProperty { 'DOMAIN\svc' }   -ParameterFilter { $Name -eq 'processModel.userName' }
            Mock Get-ItemProperty { 'SpecificUser' } -ParameterFilter { $Name -eq 'processModel.identityType' }
            Mock Get-ItemProperty { 'Old-Pwd' }      -ParameterFilter { $Name -eq 'processModel.password' }

            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'S3cret!'

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Name -eq 'processModel' }
        }

        It 'does not set an empty identity when neither IdentityName nor -SvcAccount is given' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1' })

            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
        }

        It 'never puts the password in the results' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'S3cret!'

            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'DOMAIN'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Not -Match 'S3cret'
        }

        It 'fails, and sets nothing, when an account has no PasswordKey and does not match -SvcAccount' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\other' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'x' 3>$null

            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            ($WinDSCRunResults[0].Errors -join "`n") | Should -Match 'PasswordKey'
        }
    }

    Context 'identity per pool (review I3)' {

        AfterEach {
            Remove-Item Env:\WinDscTestPoolPwdA, Env:\WinDscTestPoolPwdB -ErrorAction SilentlyContinue
        }

        It 'reads each pool''s password from its own PasswordKey' {
            $env:WinDscTestPoolPwdA = 'Pwd-A'
            $env:WinDscTestPoolPwdB = 'Pwd-B'

            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svcA'; PasswordKey = 'WinDscTestPoolPwdA' })
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svcB'; PasswordKey = 'WinDscTestPoolPwdB' })

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'processModel' -and $Value.userName -eq 'DOMAIN\svcA' -and $Value.password -eq 'Pwd-A' -and $Value.identityType -eq 3
            }
            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'processModel' -and $Value.userName -eq 'DOMAIN\svcB' -and $Value.password -eq 'Pwd-B'
            }
        }

        It 'prefers PasswordKey over -SvcAccountPwd' {
            $env:WinDscTestPoolPwdA = 'Pwd-A'
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svc'; PasswordKey = 'WinDscTestPoolPwdA' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'legacy'

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Name -eq 'processModel' -and $Value.password -eq 'Pwd-A' }
        }

        It 'fails, and sets nothing, when the PasswordKey has no value' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\svcA'; PasswordKey = 'WinDscTestPoolPwdA' }) 3>$null

            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            ($WinDSCRunResults[0].Errors -join "`n") | Should -Match 'WinDscTestPoolPwdA'
        }

        It 'sets a built-in identity (<identity>) without a password' -TestCases @(
            @{ Identity = 'ApplicationPoolIdentity' }
            @{ Identity = 'NetworkService' }
        ) {
            Mock Get-ItemProperty { 'SpecificUser' } -ParameterFilter { $Name -eq 'processModel.identityType' }
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = $Identity })

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Name -eq 'processModel.identityType' -and $Value -eq $Identity }
            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
        }

        It 'leaves a built-in identity alone when it is already set (as <current>)' -TestCases @(
            @{ Current = 'ApplicationPoolIdentity' }
            @{ Current = '4' }
        ) {
            Mock Get-ItemProperty { $Current } -ParameterFilter { $Name -eq 'processModel.identityType' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'applicationpoolidentity' })

            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }
    }

    Context '-WhatIf (review I1)' {

        It 'changes nothing on an existing pool but lists the changes' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'; ManagedPipelineMode = 'Classic'; IdentityName = 'DOMAIN\svc'
                AdvancedSettings = [pscustomobject]@{ StartMode = 'AlwaysRunning' }
            }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'x' -WhatIf

            Should -Invoke Set-Item -Times 0 -Exactly
            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Changed'
            $WinDSCRunResults[0].Changes.Count | Should -Be 3
        }

        It 'does not create a missing pool' {
            $iis.PoolExists = $false
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config ([pscustomobject]@{ Name = 'Pool1' }) -WhatIf

            Should -Invoke New-WebAppPool -Times 0 -Exactly
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Created app pool'
        }
    }

    It 'removes the pool with Ensure = Absent' {
        Mock Remove-WebAppPool {}
        & $script -Config ([pscustomobject]@{ Name = 'Pool1'; Ensure = 'Absent' })

        Should -Invoke Remove-WebAppPool -Times 1 -Exactly -ParameterFilter { $Name -eq 'Pool1' }
        Should -Invoke Set-Item -Times 0 -Exactly
    }
}
