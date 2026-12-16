BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'WinDSC.Common.ps1')

    # Stand-in for SecretManagement's Get-Secret, so it can be mocked where the module
    # is not installed.
    function Get-Secret { param($Name, [switch]$AsPlainText) }

    function New-MissingSet {
        New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    }
}

Describe 'Get-WinDSCSecret (review I3)' {

    BeforeEach {
        Mock Get-Secret { throw 'not found' }
    }

    AfterEach {
        Remove-Item Env:\WinDscTestSecret -ErrorAction SilentlyContinue
    }

    It 'reads an environment variable' {
        $env:WinDscTestSecret = 'from-env'
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -Be 'from-env'
        Should -Invoke Get-Secret -Times 0 -Exactly
    }

    It 'falls back to SecretManagement when there is no environment variable' {
        Mock Get-Secret { 'from-vault' } -ParameterFilter { $Name -eq 'WinDscTestSecret' -and $AsPlainText }
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -Be 'from-vault'
    }

    It 'returns $null when neither has it' {
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-WinDSCToken (review I3, B23)' {

    BeforeEach {
        Mock Get-Secret { throw 'not found' }
        $env:WinDscTestTokA = 'valueA'
        $env:WinDscTestTokQuote = 'pa"ss\word'
    }

    AfterEach {
        Remove-Item Env:\WinDscTestTokA, Env:\WinDscTestTokQuote -ErrorAction SilentlyContinue
    }

    It 'replaces tokens in nested objects and arrays, in place' {
        $config = '{"a":"#{WinDscTestTokA}#","inner":{"b":"x-#{WinDscTestTokA}#-#{WinDscTestTokA}#"},"list":["#{WinDscTestTokA}#",{"c":"#{ WinDscTestTokA }#"}],"n":5,"t":true,"z":null}' | ConvertFrom-Json
        $missing = New-MissingSet

        $null = Resolve-WinDSCToken -Value $config -Missing $missing

        $config.a | Should -Be 'valueA'
        $config.inner.b | Should -Be 'x-valueA-valueA'
        $config.list[0] | Should -Be 'valueA'
        $config.list[1].c | Should -Be 'valueA'
        $config.n | Should -Be 5
        $config.t | Should -BeTrue
        $config.z | Should -BeNullOrEmpty
        $missing.Count | Should -Be 0
    }

    It 'keeps \ and " in a value intact (review B23)' {
        $config = '{"p":"#{WinDscTestTokQuote}#"}' | ConvertFrom-Json
        $null = Resolve-WinDSCToken -Value $config -Missing (New-MissingSet)

        $config.p | Should -BeExactly 'pa"ss\word'
    }

    It 'leaves a token without a value in place and reports its name' {
        $config = '{"a":"#{WinDscTestTokA}#","b":"#{WinDscTestTokNone}#","c":["#{WinDscTestTokNone}#"]}' | ConvertFrom-Json
        $missing = New-MissingSet

        $null = Resolve-WinDSCToken -Value $config -Missing $missing

        $config.a | Should -Be 'valueA'
        $config.b | Should -Be '#{WinDscTestTokNone}#'
        @($missing) | Should -Be @('WinDscTestTokNone')
    }

    It 'reads a token from SecretManagement when there is no environment variable' {
        Mock Get-Secret { 'from-vault' } -ParameterFilter { $Name -eq 'WinDscTestTokVault' }
        $config = '{"a":"#{WinDscTestTokVault}#"}' | ConvertFrom-Json

        $null = Resolve-WinDSCToken -Value $config -Missing (New-MissingSet)

        $config.a | Should -Be 'from-vault'
    }

    It 'returns the resolved value for a plain string' {
        Resolve-WinDSCToken -Value 'pre #{WinDscTestTokA}#' -Missing (New-MissingSet) | Should -Be 'pre valueA'
    }
}

Describe 'Set-WinDSCIISProperty hides secret values' {

    BeforeAll {
        function Get-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Location) }
        function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
    }

    BeforeEach {
        Mock Get-WebConfigurationProperty { 'old' }
        Mock Set-WebConfigurationProperty {}
    }

    It 'does not show the value of a <name> property' -TestCases @(
        @{ Name = 'password' }
        @{ Name = 'validationKey' }
    ) {
        $result = New-WinDSCResult -Resource 'Website' -Name 'Site1'
        Set-WinDSCIISProperty -Result $result -Location @{ PSPath = 'IIS:\'; Filter = 'system.webServer/x'; Name = $Name } -Value 'Sup3rSecret' -Description $Name

        ($result.Changes -join "`n") | Should -Not -Match 'Sup3rSecret'
        ($result.Changes -join "`n") | Should -Match 'hidden'
    }

    It 'shows the value of other properties' {
        $result = New-WinDSCResult -Resource 'Website' -Name 'Site1'
        Set-WinDSCIISProperty -Result $result -Location @{ PSPath = 'IIS:\'; Filter = 'system.webServer/x'; Name = 'enabled' } -Value 'True' -Description 'enabled'

        ($result.Changes -join "`n") | Should -Match "'True'"
    }
}

Describe 'binding and certificate helpers (review I5)' {

    It 'normalises a thumbprint copied from the certificate dialog' {
        $copied = ([char]0x200E) + 'a9 09 50 2d d8 2a e4 14 33 e6 f8 38 86 b0 0d 42 77 a3 2a 7b'
        ConvertTo-WinDSCThumbprint -Thumbprint $copied | Should -Be 'A909502DD82AE41433E6F83886B00D4277A32A7B'
    }

    It 'returns nothing for a value that is not a thumbprint' {
        ConvertTo-WinDSCThumbprint -Thumbprint 'ABC' | Should -BeNullOrEmpty
    }

    It 'splits <info>' -TestCases @(
        @{ info = '*:443:shop.local'; ip = '*'; port = '443'; hostName = 'shop.local' }
        @{ info = '10.0.0.1:80:'; ip = '10.0.0.1'; port = '80'; hostName = '' }
        @{ info = '[fe80::1]:8080:x'; ip = '[fe80::1]'; port = '8080'; hostName = 'x' }
    ) {
        $parts = ConvertFrom-WinDSCBindingInformation -BindingInformation $info
        $parts.IPAddress | Should -Be $ip
        $parts.Port | Should -Be $port
        $parts.HostHeader | Should -Be $hostName
    }

    It 'returns nothing for net.tcp binding information' {
        ConvertFrom-WinDSCBindingInformation -BindingInformation '808:*' | Should -BeNullOrEmpty
    }

    It 'gives the same key for *, empty and 0.0.0.0, and ignores case and IPv6 brackets' {
        $a = Get-WinDSCBindingKey -Protocol 'HTTP' -IPAddress '*' -Port 80 -HostHeader 'Shop.Local'
        Get-WinDSCBindingKey -Protocol 'http' -IPAddress '' -Port '80' -HostHeader 'shop.local' | Should -Be $a
        Get-WinDSCBindingKey -Protocol 'http' -IPAddress '0.0.0.0' -Port 80 -HostHeader 'shop.local' | Should -Be $a
        Get-WinDSCBindingKey -Protocol 'http' -IPAddress '[FE80::1]' -Port 80 -HostHeader '' |
            Should -Be (Get-WinDSCBindingKey -Protocol 'http' -IPAddress 'fe80::1' -Port 80 -HostHeader '')
        Get-WinDSCBindingKey -Protocol 'http' -IPAddress '10.0.0.1' -Port 80 -HostHeader 'shop.local' | Should -Not -Be $a
    }
}

Describe 'certificate key flags (review V5)' {

    It 'does not make the private key exportable unless asked' {
        $flags = Get-WinDSCKeyStorageFlag -MachineStore -Persist
        $flags.HasFlag([System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable) | Should -BeFalse
        $flags.HasFlag([System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet) | Should -BeTrue
        $flags.HasFlag([System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet) | Should -BeTrue
    }

    It 'makes it exportable with -Exportable, in the user store too' {
        $flags = Get-WinDSCKeyStorageFlag -Persist -Exportable
        $flags.HasFlag([System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable) | Should -BeTrue
        $flags.HasFlag([System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet) | Should -BeTrue
    }

    It 'is what Ensure-Certs.ps1 uses to import a certificate' {
        # The import needs a real certificate store, so check the script calls the helper.
        $text = Get-Content (Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Certs.ps1') -Raw
        $text | Should -Match 'Get-WinDSCKeyStorageFlag -MachineStore:\$isMachineStore -Persist -Exportable:\$exportable'
        $text | Should -Not -Match 'X509KeyStorageFlags\]::Exportable'
    }
}

Describe 'Test-WinDSCHostName (review V11)' {

    It 'accepts <name>' -TestCases @(
        @{ name = 'localhost' }, @{ name = 'site1.local' }, @{ name = 'api_v2.site-1.contoso.com' }, @{ name = 'fqdn.example.com.' }
    ) {
        Test-WinDSCHostName -Name $name | Should -BeTrue
    }

    It 'rejects <name>' -TestCases @(
        @{ name = '' }, @{ name = 'a b' }, @{ name = 'a#b' }, @{ name = '-a.local' }, @{ name = 'a-.local' }, @{ name = 'a..b' }, @{ name = ('a' * 64) }, @{ name = ((1..60 | ForEach-Object { 'abcd' }) -join '.') }
    ) {
        Test-WinDSCHostName -Name $name | Should -BeFalse
    }
}

Describe 'Hide-WinDSCExportSecret (review V10)' {

    It 'replaces passwords at any depth by tokens named after their place, and lists them' {
        $redacted = New-Object System.Collections.Generic.List[string]
        $pool = [pscustomobject]@{
            Name             = 'Pool1'
            AdvancedSettings = @{ processModel = @{ userName = 'DOMAIN\svc'; password = 'P@ss'; identityType = 'SpecificUser' } }
            Items            = @(@{ Password = 'x' }, @{ other = 1 })
        }
        $hidden = Hide-WinDSCExportSecret -Value $pool -Prefix 'Pool1' -Redacted $redacted

        $hidden.AdvancedSettings.processModel.password | Should -Be '#{Pool1_AdvancedSettings_processModel_password}#'
        $hidden.AdvancedSettings.processModel.userName | Should -Be 'DOMAIN\svc'
        $hidden.Items[0].Password | Should -Be '#{Pool1_Items_0_Password}#'
        $hidden.Items[1].other | Should -Be 1
        @($redacted) | Should -Be @('Pool1_AdvancedSettings_processModel_password', 'Pool1_Items_0_Password')
        ($hidden | ConvertTo-Json -Depth 10) | Should -Not -Match 'P@ss'
    }

    It 'leaves empty passwords and existing tokens alone' {
        $redacted = New-Object System.Collections.Generic.List[string]
        $hidden = Hide-WinDSCExportSecret -Value @{ password = ''; anonPassword = '#{Anon}#' } -Prefix 'S' -Redacted $redacted
        $hidden.password | Should -Be ''
        $hidden.anonPassword | Should -Be '#{Anon}#'
        $redacted.Count | Should -Be 0
    }

    It 'does not change the original' {
        $original = @{ password = 'secret' }
        $null = Hide-WinDSCExportSecret -Value $original -Prefix 'S'
        $original.password | Should -Be 'secret'
    }
}
