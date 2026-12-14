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
        Mock Import-Module {}
        Mock Test-Path { $false } -ParameterFilter { "$Path" -like 'IIS:*' }   # site does not exist yet
        Mock New-Website {}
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

    It 'removes the site with Ensure = Absent' {
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Remove-Website {}
        & $script -Config ([pscustomobject]@{ SiteName = 'Site1'; Ensure = 'Absent' })

        Should -Invoke Remove-Website -Times 1 -Exactly -ParameterFilter { $Name -eq 'Site1' }
        Should -Invoke New-Website -Times 0 -Exactly
    }
}
