# Covers the paths that need no certificate store changes: input validation and
# private-key file lookup. Importing a PFX is not tested here because it changes
# the machine's certificate store.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Certs.ps1'

    # Load only the Get-PrivateKeyFilePath helper from the script.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
    $helper = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-PrivateKeyFilePath'
    }, $true) | Select-Object -First 1
    . ([scriptblock]::Create($helper.Extent.Text))

    function New-InMemoryCertificate {
        param([ValidateSet('RSA', 'ECDSA')][string]$KeyType)
        $name = 'CN=WinDSC-test'
        $request = if ($KeyType -eq 'RSA') {
            [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                $name, [System.Security.Cryptography.RSA]::Create(2048), 'SHA256',
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        } else {
            [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                $name, [System.Security.Cryptography.ECDsa]::Create(), 'SHA256')
        }
        $request.CreateSelfSigned([DateTimeOffset]::Now, [DateTimeOffset]::Now.AddDays(1))
    }
}

Describe 'Ensure-Certs.ps1' {

    Context 'input validation' {

        BeforeEach {
            Push-Location $TestDrive
            $ErrorActionPreference = 'Stop'
            $certFolder = Join-Path $TestDrive 'Certificates'
        }

        AfterEach {
            Pop-Location
            Remove-Item Env:\WinDscTestPfxPassword -ErrorAction SilentlyContinue
        }

        It 'warns and continues when the PFX file is missing (review B9)' {
            $env:WinDscTestPfxPassword = 'x'
            $config = @([pscustomobject]@{ SecureFile = 'missing.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'Computer' })

            { & $script -CertificateFolder $certFolder -Config $config 3>$null 6>$null } | Should -Not -Throw
            $warnings = & $script -CertificateFolder $certFolder -Config $config 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'Certificate file not found'
        }

        It 'warns and continues when the password variable is not set' {
            New-Item -ItemType Directory -Path (Join-Path $TestDrive 'Certificates') -Force | Out-Null
            Set-Content -Path (Join-Path $TestDrive 'Certificates\present.pfx') -Value 'not a real pfx'
            $config = @([pscustomobject]@{ SecureFile = 'present.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'Computer' })

            $warnings = & $script -CertificateFolder $certFolder -Config $config 3>&1 6>$null
            ($warnings -join "`n") | Should -Match "No password found for present\.pfx.*'WinDscTestPfxPassword'"
        }

        It 'warns when required fields are missing' {
            $warnings = & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ SecureFile = 'x.pfx' }) 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'missing SecureFile, PasswordKey, or ManageForAccount'
        }

        It 'reports a thumbprint to remove that is not 40 hexadecimal digits' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ Ensure = 'Absent'; Thumbprint = 'ABC123'; ManageForAccount = 'User' }) 3>$null 6>$null
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
            $WinDSCRunResults[0].Errors[0] | Should -Match 'not 40 hexadecimal digits'
        }

        It 'cleans a pasted thumbprint (spaces, lower case, invisible marks) before looking for it' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            $pasted = [string][char]0x200E + ('ab ' * 20)
            & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ Ensure = 'Absent'; Thumbprint = $pasted; ManageForAccount = 'User' }) -WhatIf 3>$null 6>$null
            $WinDSCRunResults[0].Name | Should -BeExactly ('AB' * 20)
            $WinDSCRunResults[0].Status | Should -Not -Be 'Failed'
        }

        It 'warns when Ensure = Absent has no thumbprint' {
            $warnings = & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ Ensure = 'Absent'; ManageForAccount = 'Computer' }) 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'Thumbprint is missing'
        }
    }

    Context 'results and -WhatIf (review I1)' {

        BeforeEach {
            $certFolder = Join-Path $TestDrive 'Certificates'
            New-Item -ItemType Directory -Path $certFolder -Force | Out-Null
            $env:WinDscTestPfxPassword = 'Test-Pfx-Password-1'
        }

        AfterEach {
            Remove-Item Env:\WinDscTestPfxPassword -ErrorAction SilentlyContinue
        }

        It 'records a missing PFX file as Failed' {
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ SecureFile = 'missing.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'Computer' }) 3>$null

            $WinDSCRunResults.Count | Should -Be 1
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }

        It 'under -WhatIf installs nothing and leaves no private key file behind' {
            $certificate = New-InMemoryCertificate -KeyType RSA
            $thumbprint = $certificate.Thumbprint
            [System.IO.File]::WriteAllBytes((Join-Path $certFolder 'test.pfx'), $certificate.Export('Pfx', $env:WinDscTestPfxPassword))

            # Imported keys land in the CAPI (Crypto\RSA\<SID>) or CNG (Crypto\Keys) folder,
            # depending on the key; watch both.
            $userKeyFolders = @(
                (Join-Path $env:APPDATA ("Microsoft\Crypto\RSA\" + [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)),
                (Join-Path $env:APPDATA 'Microsoft\Crypto\Keys')
            )
            $keysBefore = @(Get-ChildItem -LiteralPath $userKeyFolders -Force -ErrorAction SilentlyContinue | ForEach-Object FullName)
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]

            & $script -CertificateFolder $certFolder -Config @([pscustomobject]@{ SecureFile = 'test.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'User' }) -WhatIf 6>$null

            $leftBehind = @(Get-ChildItem -LiteralPath $userKeyFolders -Force -ErrorAction SilentlyContinue |
                ForEach-Object FullName | Where-Object { $keysBefore -notcontains $_ })
            # Not deleted automatically: another program could have created a key meanwhile.

            $WinDSCRunResults[0].Status | Should -Be 'Changed'
            $WinDSCRunResults[0].Name | Should -Match $thumbprint
            Test-Path "Cert:\CurrentUser\My\$thumbprint" | Should -BeFalse
            $leftBehind.Count | Should -Be 0
        }
    }

    Context 'Get-PrivateKeyFilePath (review B10)' {

        It 'handles an <KeyType> key without throwing' -ForEach @(
            @{ KeyType = 'RSA' }   # On Windows PowerShell 5.1 this is a CAPI RSACryptoServiceProvider key
            @{ KeyType = 'ECDSA' }
        ) {
            $certificate = New-InMemoryCertificate -KeyType $KeyType
            { Get-PrivateKeyFilePath -Certificate $certificate } | Should -Not -Throw
            # The key was never saved to disk, so there is no file to find.
            Get-PrivateKeyFilePath -Certificate $certificate | Should -BeNullOrEmpty
        }
    }
}
