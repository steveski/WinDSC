# IIS is not needed: WebAdministration cmdlets and the IIS:\ provider calls are mocked.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-AppPool.ps1'

    # Stand-ins for WebAdministration cmdlets so they can be mocked on machines without IIS.
    function New-WebAppPool { param($Name) }
    function Remove-WebAppPool { param($Name) }
    function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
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

        Mock Import-Module {}
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-Item { $pool } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Set-Item {}
        Mock Set-ItemProperty {}
        Mock Set-WebConfigurationProperty {}
        Mock New-WebAppPool {}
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

        It 'creates the pool when it does not exist' {
            Mock Test-Path { $false } -ParameterFilter { "$Path" -like 'IIS:*' }
            & $script -Config ([pscustomobject]@{ Name = 'Pool1' })

            Should -Invoke New-WebAppPool -Times 1 -Exactly -ParameterFilter { $Name -eq 'Pool1' }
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

        It 'skips a configuration path that is not under the pool''s <add> element' {
            & $script -Config ([pscustomobject]@{
                Name = 'Pool1'
                AdvancedSettings = [pscustomobject]@{ 'system.applicationHost/applicationPoolDefaults.startMode' = 'AlwaysRunning' }
            }) 3>$null

            Should -Invoke Set-WebConfigurationProperty -Times 0 -Exactly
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

        It 'does not set the identity when IdentityName does not match' {
            & $script -Config ([pscustomobject]@{ Name = 'Pool1'; IdentityName = 'DOMAIN\other' }) -SvcAccount 'DOMAIN\svc' -SvcAccountPwd 'x'

            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'processModel' }
        }
    }

    It 'removes the pool with Ensure = Absent' {
        Mock Remove-WebAppPool {}
        & $script -Config ([pscustomobject]@{ Name = 'Pool1'; Ensure = 'Absent' })

        Should -Invoke Remove-WebAppPool -Times 1 -Exactly -ParameterFilter { $Name -eq 'Pool1' }
        Should -Invoke Set-Item -Times 0 -Exactly
    }
}
