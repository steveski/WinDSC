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
        }

        AfterEach {
            Pop-Location
            Remove-Item Env:\WinDscTestPfxPassword -ErrorAction SilentlyContinue
        }

        It 'warns and continues when the PFX file is missing (review B9)' {
            $env:WinDscTestPfxPassword = 'x'
            $config = @([pscustomobject]@{ SecureFile = 'missing.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'Computer' })

            { & $script -Config $config 3>$null 6>$null } | Should -Not -Throw
            $warnings = & $script -Config $config 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'Certificate file not found'
        }

        It 'warns and continues when the password variable is not set' {
            New-Item -ItemType Directory -Path (Join-Path $TestDrive 'Certificates') -Force | Out-Null
            Set-Content -Path (Join-Path $TestDrive 'Certificates\present.pfx') -Value 'not a real pfx'
            $config = @([pscustomobject]@{ SecureFile = 'present.pfx'; PasswordKey = 'WinDscTestPfxPassword'; ManageForAccount = 'Computer' })

            $warnings = & $script -Config $config 3>&1 6>$null
            ($warnings -join "`n") | Should -Match "Failed to resolve password variable 'WinDscTestPfxPassword'"
        }

        It 'warns when required fields are missing' {
            $warnings = & $script -Config @([pscustomobject]@{ SecureFile = 'x.pfx' }) 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'missing SecureFile, PasswordKey, or ManageForAccount'
        }

        It 'warns when Ensure = Absent has no thumbprint' {
            $warnings = & $script -Config @([pscustomobject]@{ Ensure = 'Absent'; ManageForAccount = 'Computer' }) 3>&1 6>$null
            ($warnings -join "`n") | Should -Match 'Thumbprint is missing'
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
