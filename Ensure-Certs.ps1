<#
.SYNOPSIS
    Installs certificates from PFX files into the Personal (My) store, sets private key
    permissions, or removes certificates by thumbprint. Supports -WhatIf.

.PARAMETER Config
    The Certificates array from the machine configuration.

.PARAMETER CertificateFolder
    Folder that holds the PFX files named by each certificate's SecureFile. Defaults to
    the Certificates folder next to this script, where the pipeline downloads them.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory=$true)]
    [array]$Config,

    [Parameter(Mandatory = $false)]
    [string]$CertificateFolder = (Join-Path $PSScriptRoot 'Certificates')
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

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
        $result = New-WinDSCResult -Resource 'Certificate' -Name ([string]$cert.Thumbprint)
        if (-not $cert.Thumbprint) {
            Add-WinDSCFailure -Result $result -Message "Certificate Ensure is Absent, but Thumbprint is missing. Cannot remove."
            Complete-WinDSCResult -Result $result
            continue
        }
        # Also drops the invisible marks a thumbprint copied from the certificate
        # dialog carries, which made it match nothing.
        $thumbprintToRemove = ConvertTo-WinDSCThumbprint $cert.Thumbprint
        if (-not $thumbprintToRemove) {
            Add-WinDSCFailure -Result $result -Message "Thumbprint '$($cert.Thumbprint)' is not 40 hexadecimal digits. Cannot remove."
            Complete-WinDSCResult -Result $result
            continue
        }
        $result.Name = $thumbprintToRemove

        Write-Verbose "Ensuring certificate ($thumbprintToRemove) is removed from $storeLocation\My"

        $store = $null
        try {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::My, $storeLocation)
            $store.Open('ReadWrite')

            $existing = @($store.Certificates | Where-Object { $_.Thumbprint -eq $thumbprintToRemove })

            if ($existing.Count -gt 0) {
                if ($PSCmdlet.ShouldProcess("$storeLocation\My\$thumbprintToRemove", "Remove certificate")) {
                    foreach ($c in $existing) {
                        $store.Remove($c)
                    }
                }
                Add-WinDSCChange -Result $result -Description "Removed certificate from $storeLocation\My"
            } else {
                Write-Verbose "Certificate ($thumbprintToRemove) is already absent."
            }
        } catch {
            Add-WinDSCFailure -Result $result -Message "Failed to remove certificate ${thumbprintToRemove}: $($_.Exception.Message)"
        } finally {
            if ($store) { $store.Close() }
        }
        Complete-WinDSCResult -Result $result
        continue
    }

    $result = New-WinDSCResult -Resource 'Certificate' -Name ([string]$cert.SecureFile)

    if (-not $cert.SecureFile -or -not $cert.PasswordKey -or -not $cert.ManageForAccount) {
        Add-WinDSCFailure -Result $result -Message "Certificate configuration is missing SecureFile, PasswordKey, or ManageForAccount. Skipping."
        Complete-WinDSCResult -Result $result
        continue
    }

    # Certificate drops will be placed here by the pipeline securely.
    # Check that the file exists first: a missing file must skip this certificate,
    # not end the whole run.
    $certPath = Join-Path $CertificateFolder $cert.SecureFile

    if (-not (Test-Path -LiteralPath $certPath)) {
        Add-WinDSCFailure -Result $result -Message "Certificate file not found at: $certPath. In the pipeline, list it in the certificateFiles parameter; when running by hand, put it in the Certificates folder or pass -CertificateFolder."
        Complete-WinDSCResult -Result $result
        continue
    }

    # The password comes from an environment variable named by PasswordKey (a pipeline
    # variable), or else from a SecretManagement secret of that name.
    $certPassword = Get-WinDSCSecret -Name $cert.PasswordKey

    if (-not $certPassword) {
        Add-WinDSCFailure -Result $result -Message "No password found for $($cert.SecureFile): set an environment variable or SecretManagement secret named '$($cert.PasswordKey)' (the certificate's PasswordKey). Skipping it."
        Complete-WinDSCResult -Result $result
        continue
    }

    Write-Verbose "Ensuring certificate $certPath is installed to $storeLocation\My"

    $isMachineStore = $storeLocation -eq [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine
    $store = $null
    $certObj = $null

    try {
        $keyFlags = Get-WinDSCKeyStorageFlag -MachineStore:$isMachineStore

        # First read the PFX without persisting its key, to learn the thumbprint and check
        # the password. Loading it with PersistKeySet writes a new private key file every
        # time, which used to leave an orphaned key file on every run for a certificate
        # that was already installed (and would be a change under -WhatIf).
        $probe = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certPath, $certPassword, $keyFlags)
        $thumbprint = $probe.Thumbprint
        $probe.Reset()
        $result.Name = "$($cert.SecureFile) ($thumbprint)"

        # Open the Personal store based on the requested account context
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store([System.Security.Cryptography.X509Certificates.StoreName]::My, $storeLocation)
        $store.Open('ReadWrite')

        $existing = $store.Certificates | Where-Object { $_.Thumbprint -eq $thumbprint }

        if (-not $existing) {
            # The private key is not exportable unless the certificate says so (review V5).
            $exportable = $cert.Exportable -eq $true
            if ($PSCmdlet.ShouldProcess("$storeLocation\My", "Install certificate $thumbprint from $($cert.SecureFile)")) {
                $persistFlags = Get-WinDSCKeyStorageFlag -MachineStore:$isMachineStore -Persist -Exportable:$exportable
                $certObj = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certPath, $certPassword, $persistFlags)
                $store.Add($certObj)
            }
            $keyNote = if ($exportable) { 'exportable private key' } else { 'private key not exportable' }
            Add-WinDSCChange -Result $result -Description "Installed certificate in $storeLocation\My ($keyNote)"
        } else {
            Write-Verbose "Certificate ($thumbprint) is already installed."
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

            if (-not $installedCert) {
                # Only under -WhatIf: the certificate was not installed.
                Add-WinDSCChange -Result $result -Description "Set private key permissions"
            }
            elseif (-not $keyPath) {
                Add-WinDSCFailure -Result $result -Message "Could not locate the private key file for $thumbprint. Private key permissions were not set."
            }
            else {
                Write-Verbose "Private key file: $keyPath"

                # ReadAccessAccounts: list of accounts that get Read access
                if ($cert.ReadAccessAccounts) {
                    try {
                        $acl = Get-Acl -Path $keyPath
                        $grants = @()
                        foreach ($account in $cert.ReadAccessAccounts) {
                            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($account, "Read", "Allow")
                            $hasRead = $acl.Access | Where-Object {
                                $_.AccessControlType -eq 'Allow' -and
                                ($_.IdentityReference.Value -eq $account -or $_.IdentityReference.Value.EndsWith("\$account", [System.StringComparison]::OrdinalIgnoreCase)) -and
                                ($_.FileSystemRights -band $rule.FileSystemRights) -eq $rule.FileSystemRights
                            }
                            if (-not $hasRead) {
                                $acl.SetAccessRule($rule)
                                $grants += $account
                            }
                        }
                        if ($grants.Count -gt 0) {
                            $description = "Granted Read on the private key to $($grants -join ', ')"
                            if ($PSCmdlet.ShouldProcess($keyPath, $description)) {
                                # Writes only the access rules, not the owner.
                                [System.IO.File]::SetAccessControl($keyPath, $acl)
                            }
                            Add-WinDSCChange -Result $result -Description $description
                        }
                    } catch {
                        Add-WinDSCFailure -Result $result -Message "Failed to set Private Key ACLs for $thumbprint on ${keyPath}: $_"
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
                            Add-WinDSCFailure -Result $result -Message "Unsupported private key permission '$permission' for $account. Use Read or FullControl."
                            continue
                        }

                        $requiredRight = $permissionMap[$permission]

                        # The account's allow rules, matched like ReadAccessAccounts above, so a
                        # bare name ("Users") matches "BUILTIN\Users"; their rights combined.
                        $existingRules = @($acl.Access | Where-Object {
                                $_.AccessControlType -eq 'Allow' -and
                                ($_.IdentityReference.Value -eq $account -or $_.IdentityReference.Value.EndsWith("\$account", [System.StringComparison]::OrdinalIgnoreCase))
                            })

                        $needsUpdate = $true
                        $replace = $false

                        if ($existingRules.Count -gt 0) {
                            $existingRights = [System.Security.AccessControl.FileSystemRights]0
                            foreach ($existingRule in $existingRules) { $existingRights = $existingRights -bor $existingRule.FileSystemRights }

                            $hasFullControl =
                                ($existingRights -band
                                [System.Security.AccessControl.FileSystemRights]::FullControl) -eq
                                [System.Security.AccessControl.FileSystemRights]::FullControl

                            $hasReadOnly =
                                ($existingRights -band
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
                                $replace = $true
                            }
                        }

                        if (-not $needsUpdate) {
                            Write-Verbose "Private key permission for $account is already $permission"
                            continue
                        }

                        $description = "Granted $permission on the private key to $account"
                        if ($PSCmdlet.ShouldProcess($keyPath, $description)) {
                            if ($replace) {
                                icacls $keyPath /remove "$account" | Out-Null
                            }
                            icacls $keyPath /grant "$($account):$requiredRight" | Out-Null
                            if ($LASTEXITCODE -ne 0) {
                                Add-WinDSCFailure -Result $result -Message "icacls could not grant $permission on the private key of $thumbprint to $account (exit code $LASTEXITCODE)."
                                continue
                            }
                        }
                        Add-WinDSCChange -Result $result -Description $description
                    }
                }
            }
        }
    } catch {
        Add-WinDSCFailure -Result $result -Message "Failed to install certificate ${certPath}: $($_.Exception.Message)"
    } finally {
        if ($store) { $store.Close() }
        if ($certObj) { $certObj.Reset() }
    }

    Complete-WinDSCResult -Result $result
}
