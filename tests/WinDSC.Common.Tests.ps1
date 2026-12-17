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

    It 'treats an undefined Azure DevOps variable, passed as $(Name), as missing' {
        $env:WinDscTestSecret = '$(WinDscTestSecret)'
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -BeNullOrEmpty
        $env:WinDscTestSecret = 'pa$(s)word'
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -Be 'pa$(s)word'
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

Describe 'Invoke-WinDSCRestartPolicy (review I7)' {

    BeforeEach {
        # Never restart this machine.
        Mock Restart-WinDSCComputer {}
        Mock Write-Host {}
        $savedTfBuild = $env:TF_BUILD
        $env:TF_BUILD = $null
        $feature = New-WinDSCResult -Resource 'Feature' -Name 'Web-Server'
        $folder = New-WinDSCResult -Resource 'Directory' -Name 'C:\Apps'
    }

    AfterEach {
        $env:TF_BUILD = $savedTfBuild
    }

    It 'does nothing when no resource needs a restart' {
        $needed = Invoke-WinDSCRestartPolicy -Results @($feature, $folder) -AllowReboot -WarningVariable warnings
        @($needed).Count | Should -Be 0
        @($warnings).Count | Should -Be 0
        Should -Invoke Restart-WinDSCComputer -Times 0 -Exactly
    }

    It 'reports a needed restart without restarting by default' {
        Set-WinDSCRestartNeeded -Result $feature -Reason 'x' -WarningAction SilentlyContinue
        $needed = Invoke-WinDSCRestartPolicy -Results @($feature, $folder) -WarningVariable warnings -WarningAction SilentlyContinue
        @($needed) | Should -Be @("Feature 'Web-Server'")
        "$warnings" | Should -Match "A restart is needed to finish: Feature 'Web-Server'. Restart the server, or run with -AllowReboot."
        Should -Invoke Restart-WinDSCComputer -Times 0 -Exactly
    }

    It 'restarts after the delay with -AllowReboot' {
        Set-WinDSCRestartNeeded -Result $feature -Reason 'x' -WarningAction SilentlyContinue
        Invoke-WinDSCRestartPolicy -Results @($feature) -AllowReboot -DelaySeconds 120 -WarningAction SilentlyContinue | Out-Null
        Should -Invoke Restart-WinDSCComputer -Times 1 -Exactly -ParameterFilter { $DelaySeconds -eq 120 -and $Reason -match "Feature 'Web-Server'" }
    }

    It 'does not restart under -WhatIf' {
        Set-WinDSCRestartNeeded -Result $feature -Reason 'x' -WarningAction SilentlyContinue
        Invoke-WinDSCRestartPolicy -Results @($feature) -AllowReboot -WhatIf -WarningAction SilentlyContinue | Out-Null
        Should -Invoke Restart-WinDSCComputer -Times 0 -Exactly
    }

    It 'sets the pipeline variable WinDSCRestartNeeded in Azure DevOps only' {
        Set-WinDSCRestartNeeded -Result $feature -Reason 'x' -WarningAction SilentlyContinue
        Invoke-WinDSCRestartPolicy -Results @($feature) -WarningAction SilentlyContinue | Out-Null
        Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { "$Object" -match 'WinDSCRestartNeeded' }

        $env:TF_BUILD = 'True'
        Invoke-WinDSCRestartPolicy -Results @($feature) -WarningAction SilentlyContinue | Out-Null
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -eq '##vso[task.setvariable variable=WinDSCRestartNeeded]true' }
    }
}

Describe 'Get-WinDSCPendingRestart (review I7)' {

    It 'lists the reasons a restart is pending' {
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like '*RebootPending' }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*RebootRequired' }
        Mock Get-ItemProperty { [pscustomobject]@{ PendingFileRenameOperations = @('\??\C:\a', '') } } -ParameterFilter { $Name -eq 'PendingFileRenameOperations' }
        @(Get-WinDSCPendingRestart) | Should -Be @('Windows servicing (Component Based Servicing)', 'file renames waiting for a restart')
    }

    It 'returns nothing when no restart is pending' {
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like 'HKLM:*' }
        Mock Get-ItemProperty { $null } -ParameterFilter { $Name -eq 'PendingFileRenameOperations' }
        @(Get-WinDSCPendingRestart).Count | Should -Be 0
    }
}

Describe 'Set-WinDSCRootWebConfig (review B22)' {

    BeforeEach {
        $rootWeb = Join-Path $TestDrive 'web.config'
        Set-Content -LiteralPath $rootWeb -Encoding UTF8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <!-- keep this comment -->
  <system.web>
    <machineKey validation="SHA1" />
    <securityPolicy><trustLevel name="Full" /></securityPolicy>
  </system.web>
  <connectionStrings configProtectionProvider="RsaProtectedConfigurationProvider"><EncryptedData /></connectionStrings>
</configuration>
'@
        Remove-Item -LiteralPath "$rootWeb.windsc.bak" -ErrorAction SilentlyContinue
        $result = New-WinDSCResult -Resource 'IISServer' -Name 'MACHINE/WEBROOT'
    }

    It 'changes an attribute, creates missing elements, keeps the rest of the file and backs it up' {
        $settings = @(
            [pscustomobject]@{ Filter = 'system.web/machineKey'; Name = 'validation'; Value = 'HMACSHA256' },
            [pscustomobject]@{ Filter = 'system.webServer/httpErrors'; Name = 'existingResponse'; Value = 'Replace' },
            [pscustomobject]@{ Filter = 'system.web/sessionState'; Name = 'cookieless'; Value = $false }
        )
        Set-WinDSCRootWebConfig -Result $result -Path $rootWeb -Settings $settings -Label 'test root web.config'

        $text = Get-Content -LiteralPath $rootWeb -Raw
        [xml]$written = $text
        $written.configuration.'system.web'.machineKey.validation | Should -Be 'HMACSHA256'
        $written.configuration.'system.webServer'.httpErrors.existingResponse | Should -Be 'Replace'
        $written.configuration.'system.web'.sessionState.cookieless | Should -Be 'false'
        $text | Should -Match 'keep this comment'
        $text | Should -Match '<trustLevel name="Full" />'
        Get-Content -LiteralPath "$rootWeb.windsc.bak" -Raw | Should -Match 'validation="SHA1"'
        $result.Changes.Count | Should -Be 3
        $result.Status | Should -Be 'Changed'
    }

    It 'changes nothing and writes no backup when the values are already set' {
        $before = Get-Content -LiteralPath $rootWeb -Raw
        Set-WinDSCRootWebConfig -Result $result -Path $rootWeb -Settings @([pscustomobject]@{ Filter = 'system.web/machineKey'; Name = 'validation'; Value = 'SHA1' })
        Get-Content -LiteralPath $rootWeb -Raw | Should -Be $before
        Test-Path -LiteralPath "$rootWeb.windsc.bak" | Should -BeFalse
        $result.Status | Should -Be 'Unchanged'
    }

    It 'hides key values in the changes' {
        Set-WinDSCRootWebConfig -Result $result -Path $rootWeb -Settings @([pscustomobject]@{ Filter = 'system.web/machineKey'; Name = 'decryptionKey'; Value = 'SECRETVALUE' })
        $result.Changes[0] | Should -Match '\(hidden\)'
        $result.Changes[0] | Should -Not -Match 'SECRETVALUE'
    }

    It 'changes nothing under -WhatIf, but reports the change' {
        $before = Get-Content -LiteralPath $rootWeb -Raw
        Set-WinDSCRootWebConfig -Result $result -Path $rootWeb -Settings @([pscustomobject]@{ Filter = 'system.web/machineKey'; Name = 'validation'; Value = 'AES' }) -WhatIf
        Get-Content -LiteralPath $rootWeb -Raw | Should -Be $before
        $result.Status | Should -Be 'Changed'
    }

    It 'refuses conditions, collections and encrypted sections, and still writes the rest' {
        $settings = @(
            [pscustomobject]@{ Filter = "system.webServer/handlers/add[@name='x']"; Name = 'path'; Value = '*' },
            [pscustomobject]@{ Filter = 'system.web/x'; Name = 'items'; Value = @('a', 'b') },
            [pscustomobject]@{ Filter = 'connectionStrings/add'; Name = 'name'; Value = 'Db' },
            [pscustomobject]@{ Filter = 'system.web/machineKey'; Name = 'validation'; Value = 'HMACSHA256' }
        )
        Set-WinDSCRootWebConfig -Result $result -Path $rootWeb -Settings $settings -WarningAction SilentlyContinue

        $result.Errors.Count | Should -Be 3
        $result.Errors[2] | Should -Match 'encrypted'
        ([xml](Get-Content -LiteralPath $rootWeb -Raw)).configuration.'system.web'.machineKey.validation | Should -Be 'HMACSHA256'
    }

    It 'reports a file that cannot be read' {
        Set-WinDSCRootWebConfig -Result $result -Path (Join-Path $TestDrive 'missing.config') -Settings @([pscustomobject]@{ Filter = 'a'; Name = 'b'; Value = 'c' }) -WarningAction SilentlyContinue
        $result.Status | Should -Be 'Failed'
    }
}

Describe 'Get-WinDSCOtherRootWebConfigPath (review B22)' {

    It 'names the root web.config of the other bitness' {
        Mock Test-Path { $true }
        $expected = if ([Environment]::Is64BitProcess) { '\Microsoft.NET\Framework\v4.0.30319\Config\web.config' } else { '\Microsoft.NET\Framework64\v4.0.30319\Config\web.config' }
        Get-WinDSCOtherRootWebConfigPath | Should -Be (Join-Path $env:windir $expected.TrimStart('\'))
    }

    It 'returns nothing when that file does not exist' {
        Mock Test-Path { $false }
        Get-WinDSCOtherRootWebConfigPath | Should -BeNullOrEmpty
    }
}

Describe 'run log helpers (review I11)' {

    Context 'Hide-WinDSCTokenValue' {

        It 'replaces token values with ***, longest first' {
            Hide-WinDSCTokenValue -Text 'key=s3cret-long; other=s3cret' -Values @('s3cret', 's3cret-long') |
                Should -Be 'key=***; other=***'
        }

        It 'leaves values shorter than 4 characters, and text without values' {
            Hide-WinDSCTokenValue -Text 'port 80 is true' -Values @('80', 'true') | Should -Be 'port 80 is ***'
            Hide-WinDSCTokenValue -Text 'nothing' -Values @() | Should -Be 'nothing'
            Hide-WinDSCTokenValue -Text '' -Values @('abcd') | Should -BeNullOrEmpty
        }

        It 'Resolve-WinDSCToken collects the values it used' {
            $env:WinDscTestTokHide = 'p@ss-word'
            try {
                $resolved = New-Object 'System.Collections.Generic.HashSet[string]'
                $config = [pscustomobject]@{ A = @([pscustomobject]@{ B = 'x #{WinDscTestTokHide}# y' }) }
                [void](Resolve-WinDSCToken -Value $config -Missing (New-MissingSet) -Resolved $resolved)
                @($resolved) | Should -Be @('p@ss-word')
            } finally {
                Remove-Item Env:\WinDscTestTokHide -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Start-WinDSCTranscript and Stop-WinDSCTranscript' {

        BeforeEach {
            Mock Start-Transcript {}
            Mock Stop-Transcript {}
            $folder = Join-Path $TestDrive ('logs' + [guid]::NewGuid().ToString('N'))
        }

        It 'creates the folder readable only by SYSTEM, Administrators and the current account' {
            $path = Start-WinDSCTranscript -Folder $folder
            $path | Should -BeLike (Join-Path $folder 'WinDSC-*.log')
            Should -Invoke Start-Transcript -Times 1 -ParameterFilter { $LiteralPath -eq $path }

            $acl = Get-Acl -LiteralPath $folder
            $acl.AreAccessRulesProtected | Should -BeTrue
            $sids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
            $expected = @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) | Sort-Object -Unique
            $sids | Should -Be $expected
        }

        It 'warns when others can read an existing folder' {
            New-Item -ItemType Directory -Path $folder | Out-Null
            $acl = Get-Acl -LiteralPath $folder
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', 'Allow')))
            (Get-Item -LiteralPath $folder).SetAccessControl($acl)

            [void](Start-WinDSCTranscript -Folder $folder -WarningVariable warnings -WarningAction SilentlyContinue)
            $warnings | Should -Match 'can be read by .*BUILTIN\\Users'
        }

        It 'leaves the permissions of an existing folder alone' {
            New-Item -ItemType Directory -Path $folder | Out-Null
            # Only the current account and Administrators, so there is nothing to warn about.
            $acl = Get-Acl -LiteralPath $folder
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier $sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
            }
            (Get-Item -LiteralPath $folder).SetAccessControl($acl)
            $before = (Get-Acl -LiteralPath $folder).Sddl
            [void](Start-WinDSCTranscript -Folder $folder -WarningVariable warnings)
            (Get-Acl -LiteralPath $folder).Sddl | Should -Be $before
            Get-WinDSCLogFolderExposure -Folder $folder | Should -BeNullOrEmpty
        }

        It 'deletes WinDSC logs older than the retention, and nothing else' {
            New-Item -ItemType Directory -Path $folder | Out-Null
            foreach ($name in 'WinDSC-old.log', 'WinDSC-new.log', 'other-old.log') {
                Set-Content -LiteralPath (Join-Path $folder $name) -Value 'x'
            }
            foreach ($name in 'WinDSC-old.log', 'other-old.log') {
                (Get-Item -LiteralPath (Join-Path $folder $name)).LastWriteTime = (Get-Date).AddDays(-40)
            }

            [void](Start-WinDSCTranscript -Folder $folder -RetentionDays 30)
            Test-Path -LiteralPath (Join-Path $folder 'WinDSC-old.log') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $folder 'WinDSC-new.log') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $folder 'other-old.log') | Should -BeTrue
        }

        It 'keeps every log with a retention of 0' {
            New-Item -ItemType Directory -Path $folder | Out-Null
            $old = Join-Path $folder 'WinDSC-old.log'
            Set-Content -LiteralPath $old -Value 'x'
            (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddDays(-4000)
            [void](Start-WinDSCTranscript -Folder $folder -RetentionDays 0)
            Test-Path -LiteralPath $old | Should -BeTrue
        }

        It 'warns and returns nothing when the transcript cannot start' {
            Mock Start-Transcript { throw 'busy' }
            $path = Start-WinDSCTranscript -Folder $folder -WarningVariable warnings -WarningAction SilentlyContinue
            $path | Should -BeNullOrEmpty
            $warnings | Should -Match 'carries on without it'
        }

        It 'hides token values in the log when it stops' {
            New-Item -ItemType Directory -Path $folder | Out-Null
            $log = Join-Path $folder 'WinDSC-x.log'
            Set-Content -LiteralPath $log -Value 'password is hunter22, again hunter22' -Encoding UTF8
            Stop-WinDSCTranscript -Path $log -HideValues @('hunter22')
            Should -Invoke Stop-Transcript -Times 1
            (Get-Content -LiteralPath $log -Raw) | Should -Match 'password is \*\*\*, again \*\*\*'
        }
    }

    Context 'run summary event' {

        It 'chooses the event ID and type from the outcome' {
            (Get-WinDSCRunEvent -Outcome Succeeded).EventId | Should -Be 1000
            (Get-WinDSCRunEvent -Outcome Succeeded -WhatIfRun).EventId | Should -Be 1000
            $drift = Get-WinDSCRunEvent -Outcome Succeeded -WhatIfRun -Changed 2
            $drift.EventId | Should -Be 1001
            $drift.EntryType | Should -Be 'Warning'
            (Get-WinDSCRunEvent -Outcome Succeeded -Changed 2).EventId | Should -Be 1000
            (Get-WinDSCRunEvent -Outcome Failed).EntryType | Should -Be 'Error'
            (Get-WinDSCRunEvent -Outcome Failed).EventId | Should -Be 1002
            (Get-WinDSCRunEvent -Outcome NotApplied).EventId | Should -Be 1003
            (Get-WinDSCRunEvent -Outcome NoConfiguration).EventId | Should -Be 1004
        }

        It 'summarises the run, listing only what changed or failed' {
            $ok = New-WinDSCResult -Resource Directory -Name 'C:\ok'
            $changed = New-WinDSCResult -Resource AppPool -Name 'Pool1'
            Add-WinDSCChange -Result $changed -Description 'Set startMode'
            $failed = New-WinDSCResult -Resource Website -Name 'Site1'
            Add-WinDSCFailure -Result $failed -Message 'binding broken' -WarningAction SilentlyContinue

            $text = Format-WinDSCRunSummary -Outcome Failed -Results @($ok, $changed, $failed) -ConfigurationPath 'C:\c.json' -TranscriptPath 'C:\l.log'
            $text | Should -Match 'finished with failed resources'
            $text | Should -Match '1 changed, 1 unchanged, 1 failed'
            $text | Should -Match "AppPool 'Pool1': Changed"
            $text | Should -Match 'change: Set startMode'
            $text | Should -Match 'error:  binding broken'
            $text | Should -Not -Match 'C:\\ok'
            $text | Should -Match 'Log: C:\\l\.log'
        }

        It 'gives the reason when nothing was applied, and says when a WhatIf run found differences' {
            Format-WinDSCRunSummary -Outcome NotApplied -Message '1 token(s) have no value: X' | Should -Match '(?s)applied nothing.*1 token'
            $changed = New-WinDSCResult -Resource AppPool -Name 'Pool1'
            Add-WinDSCChange -Result $changed -Description 'Set startMode'
            Format-WinDSCRunSummary -Outcome Succeeded -WhatIfRun -Results @($changed) | Should -Match '(?s)WhatIf run .* found differences.*1 would change'
        }

        It 'writes the event, creating the source when it is missing' {
            $script:writes = 0
            Mock Write-EventLog { $script:writes++; if ($script:writes -eq 1) { throw 'source not found' } }
            Mock New-EventLog {}

            Write-WinDSCRunEvent -EventId 1002 -EntryType Error -Message 'm' | Should -BeTrue
            Should -Invoke New-EventLog -Times 1 -ParameterFilter { $Source -eq 'WinDSC' -and $LogName -eq 'Application' }
            Should -Invoke Write-EventLog -Times 2 -ParameterFilter { $EventId -eq 1002 -and $EntryType -eq 'Error' -and $Source -eq 'WinDSC' }
        }

        It 'does not create the source when it exists' {
            Mock Write-EventLog {}
            Mock New-EventLog {}
            Write-WinDSCRunEvent -EventId 1000 -EntryType Information -Message 'm' | Should -BeTrue
            Should -Invoke New-EventLog -Times 0
        }

        It 'warns and returns false when it cannot write, and cuts a long message short' {
            Mock Write-EventLog { throw 'access denied' }
            Mock New-EventLog { throw 'access denied' }
            Write-WinDSCRunEvent -EventId 1000 -EntryType Information -Message ('x' * 40000) -WarningVariable warnings -WarningAction SilentlyContinue |
                Should -BeFalse
            $warnings | Should -Match 'New-EventLog -LogName Application -Source WinDSC'
            Should -Invoke Write-EventLog -ParameterFilter { $Message.Length -lt 31839 }
        }
    }
}

Describe 'targeting (review I10)' {

    BeforeAll {
        function New-TargetBlock {
            param ([string[]]$Names, [string[]]$Roles)
            $block = [pscustomobject]@{}
            if ($null -ne $Names) { $block | Add-Member -NotePropertyName TargetMachineNames -NotePropertyValue $Names }
            if ($null -ne $Roles) { $block | Add-Member -NotePropertyName TargetRoles -NotePropertyValue $Roles }
            $block
        }
    }

    It 'matches names exactly, ignoring case' {
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB01', 'WEB02') -MachineName 'web02' | Should -BeTrue
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB01') -MachineName 'WEB011' | Should -BeFalse
    }

    It 'matches the wildcards * and ?' {
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB*') -MachineName 'WEB-API' | Should -BeTrue
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB0?') -MachineName 'WEB07' | Should -BeTrue
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB0?') -MachineName 'WEB10' | Should -BeFalse
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names '*') -MachineName 'ANY' | Should -BeTrue
    }

    It 'never treats [ and ] as wildcards' {
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names 'WEB0[1-3]') -MachineName 'WEB02' | Should -BeFalse
    }

    It 'matches roles: the server needs one of them' {
        $block = New-TargetBlock -Roles 'Web', 'Api'
        Test-WinDSCBlockTarget -Block $block -MachineName 'X' -Roles 'api' | Should -BeTrue
        Test-WinDSCBlockTarget -Block $block -MachineName 'X' -Roles 'Batch' | Should -BeFalse
        Test-WinDSCBlockTarget -Block $block -MachineName 'X' | Should -BeFalse
        Test-WinDSCBlockTarget -Block $block -MachineName 'X' -Roles 'Batch, Web' | Should -BeTrue
    }

    It 'with names and roles, needs both' {
        $block = New-TargetBlock -Names 'PROD-*' -Roles 'Web'
        Test-WinDSCBlockTarget -Block $block -MachineName 'PROD-1' -Roles 'Web' | Should -BeTrue
        Test-WinDSCBlockTarget -Block $block -MachineName 'TEST-1' -Roles 'Web' | Should -BeFalse
        Test-WinDSCBlockTarget -Block $block -MachineName 'PROD-1' -Roles 'Api' | Should -BeFalse
    }

    It 'applies a block with neither to no server' {
        Test-WinDSCBlockTarget -Block (New-TargetBlock) -MachineName 'X' -Roles 'Web' | Should -BeFalse
        Test-WinDSCBlockTarget -Block (New-TargetBlock -Names @()) -MachineName 'X' | Should -BeFalse
        Test-WinDSCBlockTarget -Block $null -MachineName 'X' | Should -BeFalse
    }

    It 'splits role lists, trims them and drops duplicates' {
        ConvertTo-WinDSCRoleList -Value 'Web, Api;web', ' Batch ', '' | Should -Be @('Web', 'Api', 'Batch')
        @(ConvertTo-WinDSCRoleList -Value $null).Count | Should -Be 0
    }

    It 'reads the server roles from WINDSC_ROLES' {
        $saved = $env:WINDSC_ROLES
        try {
            $env:WINDSC_ROLES = 'Web,Api'
            Get-WinDSCServerRole | Should -Be @('Web', 'Api')
        } finally {
            $env:WINDSC_ROLES = $saved
        }
    }
}
