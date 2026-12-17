# WinDSC — Integration tests

The normal test suite (`tests\Invoke-Tests.ps1`) mocks IIS, the certificate store and SMB, so it runs anywhere without administrator rights. The **integration tests** run the real scripts against a real server, which the normal suite cannot do. They check that:

- a configuration creates what it describes: app pool, site with http and https bindings, application, virtual directory, folder permissions, share, certificate with its private key, hosts entry, event source;
- a second run of the same configuration reports **every resource Unchanged**;
- a `-WhatIf` run finds drift (a setting changed by hand) without correcting it, and a normal run then corrects it;
- an exported site (`Export-IISConfiguration.ps1 -AsJson`) is a valid configuration that applies with **no changes**;
- `Ensure: Absent` removes everything, and a second removal run has nothing to do;
- the run's summary event (1000, or 1001 for drift) and log file are written.

> ⚠ **Only on a disposable server, or a VM you can roll back to a checkpoint.** The tests create, change and remove real IIS objects, certificates, shares, a hosts entry and an event source. They clean up after themselves, but a test run that is interrupted can leave things behind (see [Clean-up by hand](#5-clean-up-by-hand)).

---

## 1. What the tests change

| Item | Name |
|---|---|
| App pool | `WinDSCIT-Pool` |
| Website | `WinDSCIT-Site`: `http` on port **18080** and `https` on port **18443**, host name `windscit.local` |
| Application, virtual directory | `/api`, `/files` |
| Folders | `C:\WinDSCIT` and its subfolders |
| Share | `WinDSCIT-Share` |
| Certificate | a self-signed certificate for `windscit.local` in `Cert:\LocalMachine\My`, created by the tests |
| Hosts file | an entry for `windscit.local`; the file is restored at the end. WinDSC's backup, `hosts.windsc.bak` in the same folder, is left |
| HTTP.sys | the certificate binding for `windscit.local:18443`; removed at the end |
| Event log | event source `WinDSCIT-Source`; events of source `WinDSC` stay in the Application log |
| Windows features | none are installed or removed. If `Web-Server` is installed (Windows Server), the tests check that WinDSC leaves it alone. |

---

## 2. Prepare a test server (one-time)

### 2.1 The machine

A VM running **Windows Server 2016 or later** (2019, 2022, 2025), with PowerShell 5.1, which every supported version includes. Any of these will do:

- a VM from your standard server template, if it is not joined to a production domain, or one where test sites and certificates are acceptable;
- a Hyper-V VM from the Windows Server evaluation ISO (180-day evaluation, free from Microsoft);
- an existing test VM with checkpoints (snapshots).

The server does not need to be domain-joined: the tests use the built-in `ApplicationPoolIdentity` and the local `Administrators` group. It does not need internet access, except to install the test tools (see 2.4).

Ports **18080** and **18443**, and the host name `windscit.local`, must be unused.

### 2.2 IIS

In an elevated PowerShell:

```powershell
Install-WindowsFeature Web-Server -IncludeManagementTools
```

`-IncludeManagementTools` installs the `WebAdministration` module the scripts use. The SMB server (*File and Storage Services*) is installed by default on Windows Server.

### 2.3 Take a checkpoint

Shut the VM down, or leave it running, and take a checkpoint (Hyper-V: `Checkpoint-VM -Name <vm> -SnapshotName 'WinDSC IT ready'`; VMware/vSphere: *Take Snapshot*). Revert to it after each test session, so every run starts from the same clean server.

### 2.4 Pester 5 and PSScriptAnalyzer

The test runner needs both. With internet access:

```powershell
Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck
Install-Module PSScriptAnalyzer -Scope CurrentUser
```

Without internet access, save them on another machine and copy the folder to the server:

```powershell
# On a machine with internet access
Save-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Path C:\Temp\PSModules
Save-Module PSScriptAnalyzer -Path C:\Temp\PSModules
# Copy C:\Temp\PSModules to the server, then run the tests with -ModulePath (see 3)
```

Do this before taking the checkpoint if you want it kept.

---

## 3. Run the tests

1. Copy the repository to the server: `git clone`, or copy the folder. Any location works, for example `C:\Source\WinDSC`.
2. Open **PowerShell as Administrator** (Windows PowerShell 5.1, not PowerShell 7).
3. Run:

```powershell
Set-Location C:\Source\WinDSC
Set-ExecutionPolicy -Scope Process Bypass        # if scripts are blocked
$env:WINDSC_INTEGRATION = '1'                    # confirms this server may be changed
.\tests\Invoke-Tests.ps1 -Integration
# or, with the modules copied in 2.4:
.\tests\Invoke-Tests.ps1 -Integration -ModulePath C:\Temp\PSModules
```

`-Integration` runs **only** the integration tests. It refuses to start, with exit code 1, without `WINDSC_INTEGRATION=1`, without administrator rights, or without IIS. It also fails if no test ran. Add `-CI` to write `TestResults\WinDSC.Integration.Tests.xml` (NUnit).

A run takes a minute or two. The output lists each test; exit code 0 means all passed.

4. Revert the VM to its checkpoint.

### Reading a failure

- Each check names what was expected. Checks on a run show that run's console output, or the resources that changed or failed, for example `AppPool 'WinDSCIT-Pool' Changed: Set startMode to 'AlwaysRunning'`. A resource that changes on the second run is an idempotency bug: please report it with that line.
- The run's log files are in Pester's temporary folder, which is deleted at the end. The WinDSC events stay in the Application log: `Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'WinDSC' } -MaxEvents 10 | Format-List TimeCreated, Id, Message`.

---

## 4. Other ways to run them

These have not been tried; they should work with small adjustments.

- **Windows 10 or 11 (Pro or Enterprise)**, in a VM: install IIS with `Enable-WindowsOptionalFeature -Online -FeatureName IIS-WebServerRole, IIS-WebServer, IIS-ManagementScriptingTools -All`. Windows features are then not checked (`Get-WindowsFeature` exists only on Windows Server).
- **Windows Sandbox** (Windows 10/11 Pro or Enterprise, feature *Windows Sandbox*): a disposable VM that is discarded when closed, so no checkpoint is needed. Map the repository folder into the sandbox with a `.wsb` file, then inside the sandbox install IIS as above, install the modules, and run the tests. The sandbox user is an administrator.
- **Azure DevOps:** a separate pipeline whose job runs on a test VM's agent (an environment with only test servers), with the steps *Get test tools* from `Apply-DesiredStateConfiguration.yml` and then `tests\Invoke-Tests.ps1 -Integration -CI` with the variable `WINDSC_INTEGRATION: 1`. Never point it at an environment with production servers.

---

## 5. Clean-up by hand

If a run is interrupted, remove what it left behind (elevated):

```powershell
Import-Module WebAdministration
if (Get-Website -Name WinDSCIT-Site) { Remove-Website -Name WinDSCIT-Site }
if (Test-Path IIS:\AppPools\WinDSCIT-Pool) { Remove-WebAppPool -Name WinDSCIT-Pool }
if (Get-SmbShare -Name WinDSCIT-Share -ErrorAction SilentlyContinue) { Remove-SmbShare -Name WinDSCIT-Share -Force }
Remove-Item C:\WinDSCIT -Recurse -Force -ErrorAction SilentlyContinue
netsh http delete sslcert hostnameport=windscit.local:18443
Get-ChildItem Cert:\LocalMachine\My | Where-Object Subject -eq 'CN=windscit.local' | Remove-Item -DeleteKey
if ([Diagnostics.EventLog]::SourceExists('WinDSCIT-Source')) { [Diagnostics.EventLog]::DeleteEventSource('WinDSCIT-Source') }
# Hosts file: remove the windscit.local line, or restore hosts.windsc.bak from the same folder
notepad C:\Windows\System32\drivers\etc\hosts
```

Or revert the VM to its checkpoint.

---

## 6. For developers

- The tests are in `tests\Integration\WinDSC.Integration.Tests.ps1`. The normal run leaves the folder out. Without `WINDSC_INTEGRATION=1`, administrator rights and IIS, the file skips every test, so it is safe if it is run by mistake.
- Each test runs `Apply-DesiredStateConfiguration.ps1` in its own PowerShell process, like the pipeline does, and reads its `-ResultPath` report.
- The tests run in order and depend on each other (create, check again, drift, export, remove). Run the whole file, not single tests.
- To test a new resource type, add it to the `$present` and `$absent` configurations, add checks to the first and last tests, and add its clean-up to `AfterAll` and to section 5.
