[CmdletBinding()]
param (
    [Parameter(Mandatory=$true)]
    [array]$Config
)

# Returns the file that holds a certificate's private key, or $null.
# Handles both key types Windows uses:
#   - CAPI (legacy CSP) keys:  %ProgramData%\Microsoft\Crypto\RSA\MachineKeys\<container>
#   - CNG (KSP) keys:          %ProgramData%\Microsoft\Crypto\Keys\<unique name>
# PFX files imported by Windows PowerShell 5.1 usually end up as CAPI keys, and
# RSACryptoServiceProvider has no .Key property, so both shapes must be handled.
function Get-PrivateKeyFilePath {
    param (
        [Parameter(Mandatory = $true)]
        [System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )

    $keyName = $null

    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    if ($rsa -is [System.Security.Cryptography.RSACng]) {
        $keyName = $rsa.Key.UniqueName
    } elseif ($rsa -is [System.Security.Cryptography.RSACryptoServiceProvider]) {
        $keyName = $rsa.CspKeyContainerInfo.UniqueKeyContainerName
    }

    if (-not $keyName) {
        # ECDSA certificates have no RSA key. Their keys are always CNG.
        try {
            $ecdsa = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($Certificate)
            if ($ecdsa -is [System.Security.Cryptography.ECDsaCng]) {
                $keyName = $ecdsa.Key.UniqueName
            }
        } catch {
            Write-Verbose "Could not read an ECDSA private key: $_"
        }
    }

    if (-not $keyName) { return $null }

    foreach ($keyDirectory in @(
        "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys",
        "$env:ProgramData\Microsoft\Crypto\Keys"
    )) {
        $candidate = Join-Path $keyDirectory $keyName
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    return $null
}

foreach ($cert in $Config) {
    $ensure = if ($cert.Ensure) { $cert.Ensure } else { "Present" }

    $storeLocation = [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine
    if ($cert.ManageForAccount -eq "User") {
        $storeLocation = [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser
    }

    if ($ensure -eq "Absent") {
        if (-not $cert.Thumbprint) {
            Write-Warning "Certificate Ensure is Absent, but Thumbprint is missing. Cannot remove."
            continue
        }
        $thumbprintToRemove = $cert.Thumbprint -replace "\s",""

        Write-Host "Ensuring certificate ($thumbprintToRemove) is removed from $storeLocation\My..." -ForegroundColor Cyan

        try {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::My, $storeLocation)
            $store.Open('ReadWrite')

            $existing = $store.Certificates | Where-Object { $_.Thumbprint -eq $thumbprintToRemove }

            if ($existing) {
                Write-Host "  -> Removing certificate ($thumbprintToRemove)..." -ForegroundColor Yellow
                foreach ($c in $existing) {
                    $store.Remove($c)
                }
                Write-Host "  -> Certificate removed successfully." -ForegroundColor Green
            } else {
                Write-Host "  -> Certificate ($thumbprintToRemove) is already absent." -ForegroundColor DarkGreen
            }
            $store.Close()
        } catch {
            Write-Error "Failed to remove certificate $thumbprintToRemove : $($_.Exception.Message)"
        }
        continue
    }

    if (-not $cert.SecureFile -or -not $cert.PasswordKey -or -not $cert.ManageForAccount) {
        Write-Warning "Certificate configuration is missing SecureFile, PasswordKey, or ManageForAccount. Skipping."
        continue
    }

    # Certificate drops will be placed here by the pipeline securely.
    # Check that the file exists BEFORE resolving it: Resolve-Path throws on a missing
    # file, which used to end the whole run instead of skipping this certificate.
    $certPath = Join-Path (Join-Path (Get-Location).Path "Certificates") $cert.SecureFile

    if (-not (Test-Path -LiteralPath $certPath)) {
        Write-Warning "Certificate file not found at: $certPath. Did the pipeline download it securely?"
        continue
    }

    # Dynamically resolve the password from the pipeline environment variables
    $certPassword = [Environment]::GetEnvironmentVariable($cert.PasswordKey)

    if (-not $certPassword) {
        Write-Warning "Failed to resolve password variable '$($cert.PasswordKey)' from environment. Skipping $($cert.SecureFile)"
        continue
    }

    Write-Host "Ensuring certificate $certPath is installed to $storeLocation\My..." -ForegroundColor Cyan

    $isMachineStore = $storeLocation -eq [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine
    $store = $null
    $certObj = $null

    try {
        # Load the certificate into memory to compute Thumbprint and validate Password
        $keyFlags =
            if ($isMachineStore) {
                [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet
            }
            else {
                [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet
            }

        $keyFlags = $keyFlags `
            -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet `
            -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable

        $certObj = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $certPath,
            $certPassword,
            $keyFlags
        )

        $thumbprint = $certObj.Thumbprint

        # Open the Personal store based on the requested account context
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::My, $storeLocation)
        $store.Open('ReadWrite')

        $existing = $store.Certificates | Where-Object { $_.Thumbprint -eq $thumbprint }

        if (-not $existing) {
            Write-Host "  -> Installing certificate ($thumbprint)..." -ForegroundColor Yellow
            $store.Add($certObj)
            Write-Host "  -> Certificate installed successfully." -ForegroundColor Green
        } else {
            Write-Host "  -> Certificate ($thumbprint) is already installed." -ForegroundColor DarkGreen
        }

        # --- Private key permissions (ReadAccessAccounts and/or Accounts) ---
        $wantsKeyPermissions = $cert.ReadAccessAccounts -or $cert.Accounts

        if ($wantsKeyPermissions -and -not $isMachineStore) {
            Write-Warning "Private key permissions are only supported for ManageForAccount = 'Computer'. Skipping them for $thumbprint."
        }
        elseif ($wantsKeyPermissions) {
            # Re-fetch from the actual store so we get the persisted Private Key context, not the in-memory parsed one
            $installedCert = @($store.Certificates | Where-Object { $_.Thumbprint -eq $thumbprint })[0]

            $keyPath = $null
            if ($installedCert -and $installedCert.HasPrivateKey) {
                $keyPath = Get-PrivateKeyFilePath -Certificate $installedCert
            }

            if (-not $keyPath) {
                Write-Warning "Could not locate the private key file for $thumbprint. Private key permissions were not set."
            }
            else {
                Write-Verbose "Private key file: $keyPath"

                # ReadAccessAccounts: list of accounts that get Read access
                if ($cert.ReadAccessAccounts) {
                    try {
                        $acl = Get-Acl -Path $keyPath
                        foreach ($account in $cert.ReadAccessAccounts) {
                            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($account, "Read", "Allow")
                            $acl.SetAccessRule($rule)
                            Write-Host "  -> Granted Read access to private key for: $account " -ForegroundColor Green
                        }
                        Set-Acl -Path $keyPath -AclObject $acl
                    } catch {
                        Write-Warning "Failed to set Private Key ACLs for $thumbprint on $keyPath : $_"
                    }
                }

                # Accounts: map of account -> "Read" | "FullControl"
                if ($cert.Accounts) {
                    $permissionMap = @{
                        Read        = 'R'
                        FullControl = 'F'
                    }

                    # Read the ACL after the ReadAccessAccounts changes above
                    $acl = Get-Acl -Path $keyPath

                    foreach ($entry in $cert.Accounts.PSObject.Properties) {
                        $account    = $entry.Name
                        $permission = $entry.Value

                        if (-not $permissionMap.ContainsKey($permission)) {
                            Write-Warning "Unsupported permission '$permission' for $account - skipping"
                            continue
                        }

                        $requiredRight = $permissionMap[$permission]

                        # Get existing allow rule for this account
                        $existingRule = $acl.Access | Where-Object {
                            $_.IdentityReference -eq $account -and
                            $_.AccessControlType -eq 'Allow'
                        }

                        $needsUpdate = $true

                        if ($existingRule) {

                            $hasFullControl =
                                ($existingRule.FileSystemRights -band
                                [System.Security.AccessControl.FileSystemRights]::FullControl) -eq
                                [System.Security.AccessControl.FileSystemRights]::FullControl

                            $hasReadOnly =
                                ($existingRule.FileSystemRights -band
                                [System.Security.AccessControl.FileSystemRights]::ReadAndExecute) -eq
                                [System.Security.AccessControl.FileSystemRights]::ReadAndExecute -and
                                -not $hasFullControl

                            if ($permission -eq 'Read' -and $hasReadOnly) {
                                $needsUpdate = $false
                            }
                            elseif ($permission -eq 'FullControl' -and $hasFullControl) {
                                $needsUpdate = $false
                            }
                            else {
                                # Wrong permission: remove the existing rule before granting again
                                Write-Host "Replacing incorrect permission for $account"
                                icacls $keyPath /remove "$account" | Out-Null
                            }
                        }

                        if ($needsUpdate) {
                            Write-Host "Applying $permission permission for $account"
                            icacls $keyPath /grant "$($account):$requiredRight" | Out-Null
                        }
                        else {
                            Write-Host "Permission already correct for $account - skipping"
                        }
                    }
                }
            }
        }
    } catch {
        Write-Error "Failed to install certificate $certPath : $($_.Exception.Message)"
    } finally {
        if ($store) { $store.Close() }
        if ($certObj) { $certObj.Reset() }
    }
}
