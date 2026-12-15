# IIS is not needed: WebAdministration cmdlets and the IIS:\ provider calls are mocked.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Website.ps1'

    # Stand-ins for WebAdministration cmdlets so they can be mocked on machines without IIS.
    function New-Website { param($Name, $Port, $IPAddress, $HostHeader, $PhysicalPath, $ApplicationPool, [switch]$Force, [switch]$Ssl) }
    function Remove-Website { param($Name) }
    function Get-WebBinding { param($Name, $Protocol, $Port, $HostHeader) }
    function New-WebBinding { param($Name, $Protocol, $Port, $HostHeader, $IPAddress) }
    function Remove-WebBinding { param([Parameter(ValueFromPipeline = $true)]$InputObject) process {} }
    function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
    function Get-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Location) }
    function New-WebApplication { param($Name, $Site, $PhysicalPath, $ApplicationPool) }

    function New-SiteConfig {
        param([string]$Protocol = 'http', [int]$Port = 80, [string]$HostHeader = 'site1.local', [hashtable]$Extra = @{})
        $config = @{
            SiteName    = 'Site1'
            ContentPath = (Join-Path $TestDrive 'site1')
            AppPool     = 'Pool1'
            Bindings    = @([pscustomobject]@{ Protocol = $Protocol; Port = $Port; HostHeader = $HostHeader })
        }
        foreach ($key in $Extra.Keys) { $config[$key] = $Extra[$key] }
        [pscustomobject]$config
    }
}

Describe 'Ensure-Website.ps1' {

    BeforeEach {
        # The site does not exist until New-Website "creates" it.
        $iis = @{ SiteExists = $false }
        Mock Import-Module {}
        Mock Test-Path { $iis.SiteExists } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock New-Website { $iis.SiteExists = $true }
        Mock Get-ItemProperty {} -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-WebConfigurationProperty {}
        Mock Get-WebBinding {}
        Mock New-WebBinding {}
        Mock Remove-WebBinding {}
        Mock Set-ItemProperty {}
        Mock Set-WebConfigurationProperty {}
        Mock Write-Host {}
    }

    Context 'creating a site (review B8)' {

        It 'creates an http site from an http first binding' {
            & $script -Config (New-SiteConfig -Protocol http -Port 80)

            Should -Invoke New-Website -Times 1 -Exactly -ParameterFilter {
                $Port -eq 80 -and $HostHeader -eq 'site1.local' -and -not $Ssl
            }
        }

        It 'creates an https site (-Ssl) from an https first binding' {
            & $script -Config (New-SiteConfig -Protocol https -Port 443)

            Should -Invoke New-Website -Times 1 -Exactly -ParameterFilter { $Port -eq 443 -and $Ssl }
        }

        It 'uses an empty host header, not "*", when none is configured' {
            & $script -Config (New-SiteConfig -HostHeader '')

            Should -Invoke New-Website -Times 1 -Exactly -ParameterFilter { $HostHeader -eq '' }
        }

        It 'removes the placeholder http binding when the first binding is another protocol' {
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:808:' } } -ParameterFilter { -not $Protocol }
            & $script -Config (New-SiteConfig -Protocol 'net.tcp' -Port 808 -HostHeader '')

            Should -Invoke Remove-WebBinding -Times 1 -Exactly
        }

        It 'creates the content folder' {
            & $script -Config (New-SiteConfig)
            Test-Path (Join-Path $TestDrive 'site1') | Should -BeTrue
        }
    }

    Context 'bindings' {

        It 'adds a configured binding that does not exist' {
            & $script -Config (New-SiteConfig -Protocol http -Port 8080 -HostHeader 'api.local')

            Should -Invoke New-WebBinding -Times 1 -Exactly -ParameterFilter {
                $Protocol -eq 'http' -and $Port -eq 8080 -and $HostHeader -eq 'api.local'
            }
        }

        It 'does not add a binding that already exists' {
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:80:site1.local' } }
            & $script -Config (New-SiteConfig)

            Should -Invoke New-WebBinding -Times 0 -Exactly
        }
    }

    Context 'advanced settings' {

        It 'applies a configuration path at the site location, split at the last "/" or "."' {
            $extra = @{ AdvancedSettings = @([pscustomobject]@{ 'system.web/machineKey/validationKey' = 'ABC' }) }
            & $script -Config (New-SiteConfig -Extra $extra)

            Should -Invoke Set-WebConfigurationProperty -Times 1 -Exactly -ParameterFilter {
                $Location -eq 'Site1' -and $Filter -eq 'system.web/machineKey' -and $Name -eq 'validationKey' -and $Value -eq 'ABC'
            }
        }

        It 'maps PreloadEnabled to applicationDefaults.preloadEnabled' {
            $extra = @{ AdvancedSettings = @([pscustomobject]@{ PreloadEnabled = $true }) }
            & $script -Config (New-SiteConfig -Extra $extra)

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Name -eq 'applicationDefaults.preloadEnabled' }
        }
    }

    Context 'server-wide settings' {

        It 'writes IISServerAdvancedSettings to MACHINE/WEBROOT and stops there' {
            & $script -Config @{ IISServerAdvancedSettings = @([pscustomobject]@{ 'system.web/machineKey/validation' = 'HMACSHA256' }) }

            Should -Invoke Set-WebConfigurationProperty -Times 1 -Exactly -ParameterFilter {
                $PSPath -eq 'MACHINE/WEBROOT' -and $Filter -eq 'system.web/machineKey' -and $Name -eq 'validation'
            }
            Should -Invoke New-Website -Times 0 -Exactly
        }
    }

    Context 'machine keys (review B19)' {

        It 'writes machine keys at the site location, not through the IIS:\Sites path' {
            $extra = @{ MachineKeys = @([pscustomobject]@{ Section = 'system.web/machineKey'; Property = 'validationKey'; Value = 'SECRET' }) }
            & $script -Config (New-SiteConfig -Extra $extra)

            Should -Invoke Set-WebConfigurationProperty -Times 1 -Exactly -ParameterFilter {
                $PSPath -eq 'IIS:\' -and $Location -eq 'Site1' -and $Filter -eq 'system.web/machineKey' -and $Name -eq 'validationKey'
            }
        }

        It 'never shows a machine key value' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            $extra = @{ MachineKeys = @([pscustomobject]@{ Section = 'system.web/machineKey'; Property = 'validationKey'; Value = 'SECRET' }) }
            $output = & $script -Config (New-SiteConfig -Extra $extra) -Verbose 4>&1 3>&1

            ($output -join "`n") | Should -Not -Match 'SECRET'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Not -Match 'SECRET'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'validationKey'
        }
    }

    Context 'only changes what differs (review I1)' {

        It 'does not set a property that already has the configured value' {
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:80:site1.local' } }
            Mock Get-ItemProperty { 'True' } -ParameterFilter { $Name -eq 'applicationDefaults.preloadEnabled' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            $extra = @{ AdvancedSettings = @([pscustomobject]@{ PreloadEnabled = $true }) }
            & $script -Config (New-SiteConfig -Extra $extra)

            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'reports a failed property as Failed and carries on' {
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Set-ItemProperty { throw 'bad property' } -ParameterFilter { $Name -eq 'noSuchProperty' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            $extra = @{ AdvancedSettings = @([pscustomobject]@{ NoSuchProperty = 1; PreloadEnabled = $true }) }
            & $script -Config (New-SiteConfig -Extra $extra) 3>$null

            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Name -eq 'applicationDefaults.preloadEnabled' }
        }
    }

    Context '-WhatIf (review I1)' {

        It 'creates nothing and reports the site as Changed' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config (New-SiteConfig -Extra @{ AdvancedSettings = @([pscustomobject]@{ PreloadEnabled = $true }) }) -WhatIf

            Should -Invoke New-Website -Times 0 -Exactly
            Should -Invoke New-WebBinding -Times 0 -Exactly
            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            Test-Path (Join-Path $TestDrive 'site1') | Should -BeFalse
            $WinDSCRunResults[0].Status | Should -Be 'Changed'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Created website'
        }

        It 'changes nothing on an existing site but lists the changes' {
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = 'C:\old'; applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            & $script -Config (New-SiteConfig -Protocol http -Port 8080 -HostHeader 'api.local') -WhatIf

            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            Should -Invoke New-WebBinding -Times 0 -Exactly
            $changes = $WinDSCRunResults[0].Changes -join "`n"
            $changes | Should -Match 'physicalPath'
            $changes | Should -Match 'Added binding http api.local:8080'
        }
    }

    It 'removes the site with Ensure = Absent' {
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Remove-Website {}
        & $script -Config ([pscustomobject]@{ SiteName = 'Site1'; Ensure = 'Absent' })

        Should -Invoke Remove-Website -Times 1 -Exactly -ParameterFilter { $Name -eq 'Site1' }
        Should -Invoke New-Website -Times 0 -Exactly
    }
}
