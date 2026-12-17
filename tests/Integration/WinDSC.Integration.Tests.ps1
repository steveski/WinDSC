# Integration tests (review I8): the real scripts against real IIS, NTFS, SMB, the hosts
# file, the event log and the certificate store. Nothing is mocked.
#
# ONLY ON A DISPOSABLE SERVER OR A VM SNAPSHOT. The tests create, change and remove:
#   - app pool WinDSCIT-Pool, site WinDSCIT-Site (http :18080 and https :18443, host
#     windscit.local), its application and virtual directory;
#   - folder C:\WinDSCIT and share WinDSCIT-Share;
#   - a self-signed certificate for windscit.local in Cert:\LocalMachine\My;
#   - the hosts entry windscit.local (the hosts file is restored at the end);
#   - event source WinDSCIT-Source, and events of source WinDSC.
# Everything is removed at the end, also when a test fails, as far as it can be.
#
# Run elevated, on a server with IIS (Web-Server) installed:
#   $env:WINDSC_INTEGRATION = '1'
#   .\tests\Invoke-Tests.ps1 -Integration
# Without WINDSC_INTEGRATION=1, administrator rights and IIS, every test is skipped.

BeforeDiscovery {
    $identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    $skipReason = if ($env:WINDSC_INTEGRATION -ne '1') {
        'WINDSC_INTEGRATION is not 1'
    } elseif (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        'not running as Administrator'
    } elseif (-not (Get-Module -Name WebAdministration -ListAvailable)) {
        'IIS (WebAdministration) is not installed'
    } else {
        $null
    }
    if ($skipReason) { Write-Host "Integration tests skipped: $skipReason." -ForegroundColor Yellow }
}

Describe 'WinDSC on a real server (review I8)' -Skip:([bool]$skipReason) {

    BeforeAll {
        $repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $orchestrator = Join-Path $repoRoot 'Apply-DesiredStateConfiguration.ps1'
        Import-Module WebAdministration
        . (Join-Path $repoRoot 'WinDSC.Common.ps1')
        . (Join-Path $repoRoot 'WinDSC.Validation.ps1')

        $pool = 'WinDSCIT-Pool'
        $site = 'WinDSCIT-Site'
        $app = 'api'
        $vdir = 'files'
        $root = 'C:\WinDSCIT'
        $share = 'WinDSCIT-Share'
        $hostName = 'windscit.local'
        $source = 'WinDSCIT-Source'
        $hostsPath = Join-Path $env:windir 'System32\drivers\etc\hosts'

        # The hosts file as it was, restored at the end.
        $hostsBefore = [System.IO.File]::ReadAllBytes($hostsPath)

        # A PFX for WinDSC to import: made here, then removed from the store.
        $certFolder = Join-Path $TestDrive 'certs'
        New-Item -ItemType Directory -Path $certFolder | Out-Null
        $made = New-SelfSignedCertificate -DnsName $hostName -CertStoreLocation 'Cert:\LocalMachine\My' -KeyExportPolicy Exportable
        $thumbprint = $made.Thumbprint
        $env:WinDSCIT_PfxPassword = [guid]::NewGuid().ToString()
        Export-PfxCertificate -Cert $made -FilePath (Join-Path $certFolder 'windscit.pfx') `
            -Password (ConvertTo-SecureString $env:WinDSCIT_PfxPassword -AsPlainText -Force) | Out-Null
        Remove-Item -LiteralPath "Cert:\LocalMachine\My\$thumbprint" -DeleteKey

        # Runs the orchestrator in its own process; returns the exit code, the output
        # and the report.
        function Invoke-WinDSCRun {
            param ([object[]]$Blocks, [switch]$WhatIf)

            $configPath = Join-Path $TestDrive 'config.json'
            $resultPath = Join-Path $TestDrive 'result.json'
            Remove-Item -LiteralPath $resultPath -ErrorAction SilentlyContinue
            ConvertTo-Json -InputObject @($Blocks) -Depth 10 | Set-Content -LiteralPath $configPath -Encoding UTF8

            $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $orchestrator,
                '-ConfigurationPath', $configPath, '-ResultPath', $resultPath,
                '-CertificateFolder', $certFolder, '-LogFolder', (Join-Path $TestDrive 'logs'))
            if ($WhatIf) { $arguments += '-WhatIf' }

            $ErrorActionPreference = 'Continue'
            $output = & powershell.exe @arguments 2>&1 | Out-String
            [pscustomobject]@{
                ExitCode = $LASTEXITCODE
                Output   = $output
                Report   = if (Test-Path -LiteralPath $resultPath) { Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json } else { $null }
            }
        }

        # The resources in the report that are not Unchanged, as text, for messages.
        function Get-Difference {
            param ($Report)
            (@($Report.Results | Where-Object { $_.Status -ne 'Unchanged' } | ForEach-Object {
                "$($_.Resource) '$($_.Name)' $($_.Status): $(@($_.Changes) + @($_.Errors) -join '; ')"
            }) -join "`n")
        }

        # The newest event of source WinDSC since $Since.
        function Get-RunEvent {
            param ([datetime]$Since)
            Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'WinDSC'; StartTime = $Since } -MaxEvents 1 -ErrorAction SilentlyContinue
        }

        $present = [pscustomobject]@{
            TargetMachineNames = @($env:COMPUTERNAME)
            IISAppPools        = @([pscustomobject]@{
                    Name                  = $pool
                    ManagedRuntimeVersion = 'v4.0'
                    ManagedPipelineMode   = 'Integrated'
                    IdentityName          = 'ApplicationPoolIdentity'
                    AdvancedSettings      = [pscustomobject]@{ StartMode = 'AlwaysRunning' }
                })
            Certificates       = @([pscustomobject]@{
                    Name               = 'WinDSCIT'
                    SecureFile         = 'windscit.pfx'
                    PasswordKey        = 'WinDSCIT_PfxPassword'
                    ManageForAccount   = 'Computer'
                    ReadAccessAccounts = @("IIS AppPool\$pool")
                    # A name without its domain must match its rule, or it is granted
                    # again on every run (the second test checks).
                    Accounts           = [pscustomobject]@{ 'NETWORK SERVICE' = 'Read' }
                })
            Directories        = @(
                [pscustomobject]@{
                    Path   = $root
                    Shares = @([pscustomobject]@{
                            Name        = $share
                            Description = 'WinDSC integration test'
                            Permissions = @([pscustomobject]@{ AccountName = 'Administrators'; Access = 'Full' })
                        })
                },
                [pscustomobject]@{
                    Path        = "$root\site"
                    Permissions = @([pscustomobject]@{ AccountName = "IIS AppPool\$pool"; Access = 'ReadAndExecute' })
                },
                [pscustomobject]@{ Path = "$root\api" },
                [pscustomobject]@{ Path = "$root\files" }
            )
            IISWebSites        = @([pscustomobject]@{
                    SiteName           = $site
                    ContentPath        = "$root\site"
                    AppPool            = $pool
                    Bindings           = @(
                        [pscustomobject]@{ Protocol = 'http'; Port = 18080; HostHeader = $hostName },
                        [pscustomobject]@{ Protocol = 'https'; Port = 18443; HostHeader = $hostName; SslFlags = 1; CertificateThumbprint = $thumbprint }
                    )
                    VirtualDirectories = @([pscustomobject]@{ Name = $vdir; PhysicalPath = "$root\files" })
                    WebApps            = @([pscustomobject]@{ Name = $app; ContentPath = "$root\api"; AppPool = $pool })
                })
            Hosts              = @([pscustomobject]@{ HostName = $hostName; IpAddress = '127.0.0.1' })
            EventLogs          = [pscustomobject]@{ $source = [pscustomobject]@{ LogName = 'Application' } }
        }
        # A Windows feature that is installed already must be left alone.
        if ((Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) -and (Get-WindowsFeature -Name Web-Server).Installed) {
            $present | Add-Member -NotePropertyName EnabledFeatures -NotePropertyValue @('Web-Server')
        }

        # Removes everything. The folder's share is removed with the folder.
        $absent = [pscustomobject]@{
            TargetMachineNames = @($env:COMPUTERNAME)
            IISWebSites        = @([pscustomobject]@{ SiteName = $site; Ensure = 'Absent' })
            IISAppPools        = @([pscustomobject]@{ Name = $pool; Ensure = 'Absent' })
            # As pasted from the certificate dialog: an invisible mark, lower case, spaces.
            Certificates       = @([pscustomobject]@{ Name = 'WinDSCIT'; Thumbprint = ([string][char]0x200E + ($thumbprint.ToLowerInvariant() -replace '(..)', '$1 ').Trim()); ManageForAccount = 'Computer'; Ensure = 'Absent' })
            Directories        = @([pscustomobject]@{ Path = $root; Ensure = 'Absent'; Shares = @([pscustomobject]@{ Name = $share }) })
            Hosts              = @([pscustomobject]@{ HostName = $hostName; Ensure = 'Absent' })
            EventLogs          = [pscustomobject]@{ $source = [pscustomobject]@{ Ensure = 'Absent' } }
        }
    }

    AfterAll {
        # Clean up whatever is left, whatever happened in the tests.
        if (Get-Website -Name $site -ErrorAction SilentlyContinue) { Remove-Website -Name $site }
        if (Test-Path "IIS:\AppPools\$pool") { Remove-WebAppPool -Name $pool }
        if (Get-SmbShare -Name $share -ErrorAction SilentlyContinue) { Remove-SmbShare -Name $share -Force }
        if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
        if ($thumbprint -and (Test-Path "Cert:\LocalMachine\My\$thumbprint")) { Remove-Item "Cert:\LocalMachine\My\$thumbprint" -DeleteKey }
        if ([System.Diagnostics.EventLog]::SourceExists($source)) { [System.Diagnostics.EventLog]::DeleteEventSource($source) }
        if ($hostsBefore) { [System.IO.File]::WriteAllBytes($hostsPath, $hostsBefore) }
        # The SNI certificate binding in HTTP.sys, which removing a site may leave.
        & netsh.exe http delete sslcert "hostnameport=${hostName}:18443" 2>&1 | Out-Null
        Remove-Item Env:\WinDSCIT_PfxPassword -ErrorAction SilentlyContinue
    }

    It 'creates everything on the first run' {
        $started = Get-Date
        $run = Invoke-WinDSCRun $present

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Report.Failed | Should -Be 0 -Because (Get-Difference $run.Report)

        (Get-ItemProperty "IIS:\AppPools\$pool").startMode | Should -Be 'AlwaysRunning'
        $website = Get-Website -Name $site
        $website.physicalPath | Should -Be "$root\site"
        $website.applicationPool | Should -Be $pool
        @(Get-WebBinding -Name $site -Protocol http).bindingInformation | Should -Be "*:18080:$hostName"
        $https = Get-WebBinding -Name $site -Protocol https
        $https.bindingInformation | Should -Be "*:18443:$hostName"
        $https.sslFlags | Should -Be 1
        $https.certificateHash | Should -Be $thumbprint
        Get-WebApplication -Site $site -Name $app | Should -Not -BeNullOrEmpty
        Get-WebVirtualDirectory -Site $site -Name $vdir | Should -Not -BeNullOrEmpty

        @((Get-Acl -LiteralPath "$root\site").Access | Where-Object { $_.IdentityReference.Value -eq "IIS APPPOOL\$pool" }).Count | Should -BeGreaterThan 0
        @(Get-SmbShareAccess -Name $share | ForEach-Object AccountName) | Should -Contain 'BUILTIN\Administrators'
        @(Get-SmbShareAccess -Name $share | ForEach-Object AccountName) | Should -Not -Contain 'Everyone'

        Test-Path "Cert:\LocalMachine\My\$thumbprint" | Should -BeTrue
        # PrivateKey is null for CNG keys on .NET Framework; HasPrivateKey is not.
        (Get-Item "Cert:\LocalMachine\My\$thumbprint").HasPrivateKey | Should -BeTrue
        Get-Content -LiteralPath $hostsPath | Where-Object { $_ -match "^\s*127\.0\.0\.1\s+$([regex]::Escape($hostName))\s*$" } | Should -Not -BeNullOrEmpty
        [System.Diagnostics.EventLog]::SourceExists($source) | Should -BeTrue

        (Get-RunEvent -Since $started).Id | Should -Be 1000
        Test-Path -LiteralPath $run.Report.TranscriptPath | Should -BeTrue
    }

    It 'reports every resource Unchanged on the second run' {
        $run = Invoke-WinDSCRun $present
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Get-Difference $run.Report | Should -BeNullOrEmpty
    }

    It 'finds drift with -WhatIf without correcting it, then corrects it' {
        Set-ItemProperty "IIS:\AppPools\$pool" -Name startMode -Value 'OnDemand'
        $started = Get-Date

        $plan = Invoke-WinDSCRun $present -WhatIf
        $plan.ExitCode | Should -Be 0 -Because $plan.Output
        $plan.Report.Changed | Should -Be 1 -Because (Get-Difference $plan.Report)
        (Get-ItemProperty "IIS:\AppPools\$pool").startMode | Should -Be 'OnDemand'
        (Get-RunEvent -Since $started).Id | Should -Be 1001

        $run = Invoke-WinDSCRun $present
        $run.Report.Changed | Should -Be 1 -Because (Get-Difference $run.Report)
        (Get-ItemProperty "IIS:\AppPools\$pool").startMode | Should -Be 'AlwaysRunning'
    }

    It 'exports the site as a configuration that applies with no changes (review B25)' {
        $exportPath = Join-Path $TestDrive 'export.json'
        & (Join-Path $repoRoot 'Export-IISConfiguration.ps1') -SiteName $site -AsJson -OutputFile $exportPath
        $exported = Get-Content -LiteralPath $exportPath -Raw | ConvertFrom-Json

        $issues = @(Test-WinDSCConfiguration -Configuration $exported -SchemaPath (Join-Path $repoRoot 'MachineConfiguration.schema.json') -MachineName $env:COMPUTERNAME)
        @($issues | Where-Object Severity -eq 'Error') | Should -BeNullOrEmpty

        $run = Invoke-WinDSCRun @($exported)
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Get-Difference $run.Report | Should -BeNullOrEmpty
    }

    It 'removes everything with Absent, then reports nothing to do' {
        $run = Invoke-WinDSCRun $absent
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Report.Failed | Should -Be 0 -Because (Get-Difference $run.Report)

        Get-Website -Name $site | Should -BeNullOrEmpty
        Test-Path "IIS:\AppPools\$pool" | Should -BeFalse
        Get-SmbShare -Name $share -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Test-Path -LiteralPath $root | Should -BeFalse
        Test-Path "Cert:\LocalMachine\My\$thumbprint" | Should -BeFalse
        Get-Content -LiteralPath $hostsPath | Where-Object { $_ -match [regex]::Escape($hostName) } | Should -BeNullOrEmpty
        [System.Diagnostics.EventLog]::SourceExists($source) | Should -BeFalse

        $again = Invoke-WinDSCRun $absent
        $again.ExitCode | Should -Be 0 -Because $again.Output
        Get-Difference $again.Report | Should -BeNullOrEmpty
    }
}
