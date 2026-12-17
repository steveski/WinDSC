# IIS is not needed: WebAdministration cmdlets and the IIS:\ provider calls are mocked.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Website.ps1'
    # Loaded so its functions can be mocked (the script loads it again).
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'WinDSC.Common.ps1')

    # Stand-ins for WebAdministration cmdlets so they can be mocked on machines without IIS.
    function New-Website { param($Name, $Port, $IPAddress, $HostHeader, $PhysicalPath, $ApplicationPool, [switch]$Force, [switch]$Ssl, $SslFlags) }
    function Remove-Website { param($Name) }
    function Get-WebBinding { param($Name, $Protocol, $Port, $HostHeader) }
    function New-WebBinding { param($Name, $Protocol, $Port, $HostHeader, $IPAddress, $SslFlags) }
    function Set-WebBinding { param($Name, $BindingInformation, $PropertyName, $Value) }
    function New-WebVirtualDirectory { param($Site, $Application, $Name, $PhysicalPath) }
    function Remove-WebVirtualDirectory { param($Site, $Application, $Name) }
    function Remove-WebBinding { param([Parameter(ValueFromPipeline = $true)]$InputObject) process {} }
    function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
    function Get-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Location) }
    function New-WebApplication { param($Name, $Site, $PhysicalPath, $ApplicationPool) }

    # A binding as Get-WebBinding returns it; certificate calls are recorded in Calls.
    function New-FakeBinding {
        param ([string]$Protocol = 'https', [string]$Info = '*:443:shop.local', [string]$Hash = '', [string]$Store = '', $SslFlags = 0)
        $binding = [pscustomobject]@{
            protocol = $Protocol; bindingInformation = $Info; certificateHash = $Hash; certificateStoreName = $Store; sslFlags = $SslFlags
            Calls = New-Object System.Collections.Generic.List[string]
        }
        $binding | Add-Member -MemberType ScriptMethod -Name AddSslCertificate -Value { param($hash, $store) $this.Calls.Add("add $hash $store") }
        $binding | Add-Member -MemberType ScriptMethod -Name RemoveSslCertificate -Value { $this.Calls.Add('remove') }
        $binding
    }

    function New-FakeCertificate {
        param ([string]$Thumbprint, [string]$Subject = 'CN=shop.local', [bool]$HasPrivateKey = $true, [int]$DaysLeft = 300)
        [pscustomobject]@{ Thumbprint = $Thumbprint; Subject = $Subject; HasPrivateKey = $HasPrivateKey; NotBefore = (Get-Date).AddDays(-10); NotAfter = (Get-Date).AddDays($DaysLeft) }
    }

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
        Mock Set-WebBinding {}
        Mock Set-ItemProperty {}
        Mock Set-WebConfigurationProperty {}
        Mock Write-Host {}
        # Never the real root web.config of this machine (review B22).
        Mock Get-WinDSCOtherRootWebConfigPath { $null }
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

    Context 'binding identity, IP address and SNI (review I5)' {

        It 'adds a binding on a specific IP address with its sslFlags' {
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; IPAddress = '10.0.0.5'; SslFlags = 1 }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            Should -Invoke New-WebBinding -Times 1 -Exactly -ParameterFilter {
                $Protocol -eq 'https' -and $Port -eq 443 -and $IPAddress -eq '10.0.0.5' -and $HostHeader -eq 'shop.local' -and $SslFlags -eq 1
            }
        }

        It 'treats a binding on another IP address as a different binding' {
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '10.0.0.9:80:site1.local' } }
            & $script -Config (New-SiteConfig)

            Should -Invoke New-WebBinding -Times 1 -Exactly -ParameterFilter { $IPAddress -eq '*' }
        }

        It 'reads IPv6 binding information' {
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '[fe80::1]:80:site1.local' } }
            $binding = [pscustomobject]@{ Protocol = 'http'; Port = 80; HostHeader = 'site1.local'; IPAddress = 'fe80::1' }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            Should -Invoke New-WebBinding -Times 0 -Exactly
        }

        It 'corrects the sslFlags of an existing binding' {
            Mock Get-WebBinding { New-FakeBinding -SslFlags 0 }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; SslFlags = 1 }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            Should -Invoke Set-WebBinding -Times 1 -Exactly -ParameterFilter { $BindingInformation -eq '*:443:shop.local' -and $PropertyName -eq 'sslFlags' -and $Value -eq 1 }
            Should -Invoke New-WebBinding -Times 0 -Exactly
        }

        It 'leaves sslFlags alone when they match, also when IIS returns them as a name' {
            Mock Get-WebBinding { New-FakeBinding -SslFlags 'Sni' }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; SslFlags = 1 }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            Should -Invoke Set-WebBinding -Times 0 -Exactly
        }
    }

    Context 'https certificates (review I5)' {

        BeforeEach {
            $thumb = 'A909502DD82AE41433E6F83886B00D4277A32A7B'
            $other = '1111111111111111111111111111111111111111'
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-ChildItem { New-FakeCertificate -Thumbprint $thumb } -ParameterFilter { "$Path" -eq 'Cert:\LocalMachine\My' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        }

        It 'binds the certificate given by thumbprint, ignoring spaces and invisible characters' {
            $existing = New-FakeBinding
            Mock Get-WebBinding { $existing }
            $spaced = ([char]0x200E) + 'a9 09 50 2d d8 2a e4 14 33 e6 f8 38 86 b0 0d 42 77 a3 2a 7b'
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $spaced }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            $existing.Calls | Should -Be @("add $thumb My")
            $WinDSCRunResults[0].Status | Should -Be 'Changed'
        }

        It 'does nothing when the certificate is already bound' {
            $existing = New-FakeBinding -Hash $thumb.ToLowerInvariant() -Store 'MY'
            Mock Get-WebBinding { $existing }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            $existing.Calls.Count | Should -Be 0
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'replaces a different certificate' {
            $existing = New-FakeBinding -Hash $other -Store 'My'
            Mock Get-WebBinding { $existing }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            $existing.Calls | Should -Be @('remove', "add $thumb My")
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match "Replaced the certificate .*$other"
        }

        It 'picks the valid certificate with a private key that expires last by subject' {
            Mock Get-ChildItem {
                New-FakeCertificate -Thumbprint 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' -Subject 'CN=shop.local, O=Shop' -DaysLeft 30
                New-FakeCertificate -Thumbprint 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB' -Subject 'CN=shop.local' -DaysLeft 400
                New-FakeCertificate -Thumbprint 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC' -Subject 'CN=shop.local' -DaysLeft 900 -HasPrivateKey $false
                New-FakeCertificate -Thumbprint 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD' -Subject 'CN=shop.local' -DaysLeft -1
                New-FakeCertificate -Thumbprint 'EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE' -Subject 'CN=shop.local.evil' -DaysLeft 999
            } -ParameterFilter { "$Path" -eq 'Cert:\LocalMachine\WebHosting' }
            $existing = New-FakeBinding
            Mock Get-WebBinding { $existing }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateSubject = 'shop.local'; CertificateStore = 'WebHosting' }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            $existing.Calls | Should -Be @('add BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB WebHosting')
        }

        It 'binds the certificate to a binding it has just added' {
            $added = New-FakeBinding
            $state = @{ Added = $false }
            Mock Get-WebBinding { if ($state.Added) { $added } }
            Mock New-WebBinding { $state.Added = $true }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) })

            Should -Invoke New-WebBinding -Times 1 -Exactly
            $added.Calls | Should -Be @("add $thumb My")
        }

        It 'fails when the certificate is not in the store' {
            Mock Get-ChildItem {} -ParameterFilter { "$Path" -eq 'Cert:\LocalMachine\My' }
            Mock Get-WebBinding { New-FakeBinding }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) }) 3>$null

            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            ($WinDSCRunResults[0].Errors -join "`n") | Should -Match "No certificate with thumbprint $thumb"
        }

        It 'under -WhatIf reports a missing certificate as a change, since Certificates may import it' {
            Mock Get-ChildItem {} -ParameterFilter { "$Path" -eq 'Cert:\LocalMachine\My' }
            Mock Get-WebBinding { New-FakeBinding }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) }) -WhatIf

            $WinDSCRunResults[0].Status | Should -Be 'Changed'
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'not in LocalMachine\\My yet'
        }

        It 'changes nothing under -WhatIf' {
            $existing = New-FakeBinding
            Mock Get-WebBinding { $existing }
            $binding = [pscustomobject]@{ Protocol = 'https'; Port = 443; HostHeader = 'shop.local'; CertificateThumbprint = $thumb }
            & $script -Config (New-SiteConfig -Extra @{ Bindings = @($binding) }) -WhatIf

            $existing.Calls.Count | Should -Be 0
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match "Bound certificate $thumb"
        }
    }

    Context 'bindings that are not in the configuration (review B18)' {

        BeforeEach {
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-WebBinding {
                [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:80:site1.local' }
                [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:8080:old.local' }
            }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        }

        It 'leaves them in place by default' {
            & $script -Config (New-SiteConfig)

            Should -Invoke Remove-WebBinding -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'removes them with RemoveUnlistedBindings' {
            & $script -Config (New-SiteConfig -Extra @{ RemoveUnlistedBindings = $true })

            Should -Invoke Remove-WebBinding -Times 1 -Exactly -ParameterFilter { $InputObject.bindingInformation -eq '*:8080:old.local' }
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Removed binding http old.local:8080'
        }

        It 'removes nothing under -WhatIf' {
            & $script -Config (New-SiteConfig -Extra @{ RemoveUnlistedBindings = $true }) -WhatIf

            Should -Invoke Remove-WebBinding -Times 0 -Exactly
            ($WinDSCRunResults[0].Changes -join "`n") | Should -Match 'Removed binding http old.local:8080'
        }

        It 'never removes every binding because the list is empty' {
            & $script -Config (New-SiteConfig -Extra @{ RemoveUnlistedBindings = $true; Bindings = @() }) 3>$null

            Should -Invoke Remove-WebBinding -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }
    }

    Context 'virtual directories (review I5)' {

        BeforeEach {
            $iis.SiteExists = $true
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock New-WebVirtualDirectory {}
            Mock Remove-WebVirtualDirectory {}
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        }

        It 'creates a missing virtual directory of the site and its folder' {
            Mock Get-Item {} -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\images' }
            $folder = Join-Path $TestDrive 'images'
            & $script -Config (New-SiteConfig -Extra @{ VirtualDirectories = @([pscustomobject]@{ Name = 'images'; PhysicalPath = $folder }) })

            Should -Invoke New-WebVirtualDirectory -Times 1 -Exactly -ParameterFilter { $Site -eq 'Site1' -and $Name -eq 'images' -and $PhysicalPath -eq $folder -and -not $Application }
            Test-Path $folder | Should -BeTrue
        }

        It 'creates a virtual directory over a physical folder of the same name' {
            Mock Get-Item { [pscustomobject]@{ FullName = 'C:\x' } } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\images' }
            & $script -Config (New-SiteConfig -Extra @{ VirtualDirectories = @([pscustomobject]@{ Name = 'images'; PhysicalPath = (Join-Path $TestDrive 'images') }) })

            Should -Invoke New-WebVirtualDirectory -Times 1 -Exactly
        }

        It 'creates a virtual directory of an application' {
            Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'api'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:\Sites\Site1/api' }
            Mock Get-Item {} -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\api\docs' }
            $app = [pscustomobject]@{ Name = 'api'; ContentPath = (Join-Path $TestDrive 'api'); AppPool = 'Pool1'; VirtualDirectories = @([pscustomobject]@{ Name = 'docs'; PhysicalPath = (Join-Path $TestDrive 'docs') }) }
            & $script -Config (New-SiteConfig -Extra @{ WebApps = @($app) })

            Should -Invoke New-WebVirtualDirectory -Times 1 -Exactly -ParameterFilter { $Application -eq 'api' -and $Name -eq 'docs' }
        }

        It 'updates the physical path of an existing virtual directory' {
            Mock Get-Item { [pscustomobject]@{ ElementTagName = 'virtualDirectory'; physicalPath = 'C:\old' } } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\images' }
            $folder = Join-Path $TestDrive 'images'
            & $script -Config (New-SiteConfig -Extra @{ VirtualDirectories = @([pscustomobject]@{ Name = 'images'; PhysicalPath = $folder }) })

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Path -eq 'IIS:\Sites\Site1\images' -and $Name -eq 'physicalPath' -and $Value -eq $folder }
            Should -Invoke New-WebVirtualDirectory -Times 0 -Exactly
        }

        It 'removes a virtual directory with Ensure = Absent' {
            Mock Get-Item { [pscustomobject]@{ ElementTagName = 'virtualDirectory'; physicalPath = 'C:\old' } } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\old' }
            & $script -Config (New-SiteConfig -Extra @{ VirtualDirectories = @([pscustomobject]@{ Name = 'old'; Ensure = 'Absent' }) })

            Should -Invoke Remove-WebVirtualDirectory -Times 1 -Exactly -ParameterFilter { $Site -eq 'Site1' -and $Application -eq '\' -and $Name -eq 'old' }
        }

        It 'refuses to treat an application as a virtual directory' {
            Mock Get-Item { [pscustomobject]@{ ElementTagName = 'application' } } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1\api' }
            & $script -Config (New-SiteConfig -Extra @{ VirtualDirectories = @([pscustomobject]@{ Name = 'api'; Ensure = 'Absent' }) }) 3>$null

            Should -Invoke Remove-WebVirtualDirectory -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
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

        It 'sets an application''s own preloadEnabled, as the export writes it (review B25)' {
            Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'api'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:\Sites\Site1/api' }
            Mock Get-Item { [pscustomobject]@{ physicalPath = (Join-Path $TestDrive 'site1'); applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1' }
            $app = [pscustomobject]@{ Name = 'api'; ContentPath = (Join-Path $TestDrive 'api'); AppPool = 'Pool1'; AdvancedSettings = [pscustomobject]@{ preloadEnabled = $true } }
            & $script -Config (New-SiteConfig -Extra @{ WebApps = @($app) })

            Should -Invoke Set-ItemProperty -Times 1 -Exactly -ParameterFilter { $Path -eq 'IIS:\Sites\Site1/api' -and $Name -eq 'preloadEnabled' }
            Should -Invoke Set-ItemProperty -Times 0 -Exactly -ParameterFilter { $Name -eq 'applicationDefaults.preloadEnabled' }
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

        It 'also writes them to the other bitness''s root web.config, backed up first (review B22)' {
            $rootWeb = Join-Path $TestDrive 'web32.config'
            Set-Content -LiteralPath $rootWeb -Value "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<configuration>`r`n  <system.web>`r`n    <compilation debug=`"false`" />`r`n  </system.web>`r`n</configuration>" -Encoding UTF8
            Remove-Item -LiteralPath "$rootWeb.windsc.bak" -ErrorAction SilentlyContinue
            Mock Get-WinDSCOtherRootWebConfigPath { $rootWeb }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            $settings = [pscustomobject]@{ 'system.web/machineKey/validation' = 'HMACSHA256'; 'system.web/machineKey/validationKey' = 'ABCDEF' }
            & $script -Config @{ IISServerAdvancedSettings = @($settings) }

            [xml]$written = Get-Content -LiteralPath $rootWeb -Raw
            $written.configuration.'system.web'.machineKey.validation | Should -Be 'HMACSHA256'
            $written.configuration.'system.web'.machineKey.validationKey | Should -Be 'ABCDEF'
            $written.configuration.'system.web'.compilation.debug | Should -Be 'false'
            Get-Content -LiteralPath "$rootWeb.windsc.bak" -Raw | Should -Not -Match 'machineKey'
            $WinDSCRunResults[0].Changes -join ';' | Should -Match 'validationKey in the 32-bit root web.config to \(hidden\)'
            $WinDSCRunResults[0].Changes -join ';' | Should -Not -Match 'ABCDEF'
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

        It 'leaves the pool of a site and an application alone when AppPool is not configured' {
            $iis.SiteExists = $true
            $content = Join-Path $TestDrive 'site1'
            Mock Get-Item { [pscustomobject]@{ physicalPath = $content; applicationPool = 'Pool1' } } -ParameterFilter { "$Path" -like 'IIS:*' }
            Mock Get-WebBinding { [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:80:site1.local' } }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            $config = New-SiteConfig -Extra @{ WebApps = @([pscustomobject]@{ Name = 'api'; ContentPath = $content }) }
            $config.PSObject.Properties.Remove('AppPool')
            & $script -Config $config

            Should -Invoke Set-ItemProperty -Times 0 -Exactly
            $WinDSCRunResults[0].Status | Should -Be 'Unchanged'
        }

        It 'creates a site and an application without AppPool, leaving the pool to IIS' {
            Mock New-WebApplication {}
            $config = New-SiteConfig -Extra @{ WebApps = @([pscustomobject]@{ Name = 'api'; ContentPath = (Join-Path $TestDrive 'api') }) }
            $config.PSObject.Properties.Remove('AppPool')
            Mock Test-Path { $false } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1/api' }
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -Config $config 3>$null

            Should -Invoke New-Website -Times 1 -Exactly -ParameterFilter { -not $PSBoundParameters.ContainsKey('ApplicationPool') }
            Should -Invoke New-WebApplication -Times 1 -Exactly -ParameterFilter { -not $PSBoundParameters.ContainsKey('ApplicationPool') }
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
