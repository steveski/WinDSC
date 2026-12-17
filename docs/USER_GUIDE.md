# WinDSC — User Guide

**Windows Server & IIS Configuration-as-Code**

| | |
|---|---|
| Document version | 1.0 |
| Applies to | WinDSC after the December 2026 code review (see `CHANGELOG.md`) |
| Date | 14 December 2026 |
| Audience | Infrastructure engineers, DevOps engineers and release managers who provision on-premises Windows/IIS servers |

---

## Contents

1. [Introduction](#1-introduction)
2. [Components](#2-components)
3. [Requirements](#3-requirements)
4. [How it works](#4-how-it-works)
5. [Quick start (manual run)](#5-quick-start-manual-run)
6. [Configuration file reference](#6-configuration-file-reference)
7. [Token substitution](#7-token-substitution)
8. [Secrets, service accounts and certificates](#8-secrets-service-accounts-and-certificates)
9. [Azure DevOps pipeline integration](#9-azure-devops-pipeline-integration)
10. [Integrating into on-premises server provisioning](#10-integrating-into-on-premises-server-provisioning)
11. [Exporting an existing IIS site](#11-exporting-an-existing-iis-site)
12. [Operations and troubleshooting](#12-operations-and-troubleshooting)
13. [Known limitations](#13-known-limitations)
14. [Security considerations](#14-security-considerations)
- [Appendix A: Complete example configuration](#appendix-a-complete-example-configuration)
- [Appendix B: Resource ordering and dependency rules](#appendix-b-resource-ordering-and-dependency-rules)

---

## 1. Introduction

### 1.1 Purpose

WinDSC is a set of PowerShell scripts that bring a Windows Server into a declared state. You describe the state in one JSON file (`MachineConfiguration.json`). The scripts compare the server with that description and change only what differs.

WinDSC can manage:

- Operating system time zone
- Windows Server roles and features
- File system directories, attributes, NTFS permissions and SMB shares
- The `hosts` file
- Custom Windows Event Log sources
- Certificates in the local machine or current user *Personal* store, including private-key permissions
- IIS server-wide (root `web.config`) settings
- IIS application pools, including identity and any advanced property
- IIS websites, bindings, failed request tracing, authentication, machine keys and nested web applications

### 1.2 What WinDSC is *not*

Despite the name, WinDSC does **not** use the PowerShell Desired State Configuration platform. There is no Local Configuration Manager (LCM), MOF compilation, pull server or `Configuration` keyword. WinDSC is a set of ordinary, idempotent PowerShell scripts that you run on the target server, either by hand or from a pipeline agent. It does not monitor for drift between runs. Drift is corrected only when the scripts run again.

### 1.3 Terminology

| Term | Meaning |
|---|---|
| **Configuration block** | One object in the top-level JSON array. It applies to the servers named in its `TargetMachineNames` (wildcards allowed), to the servers with one of its `TargetRoles`, or, with both, to servers that match both. |
| **Target machine** | The server on which the scripts run. It is matched by `$env:COMPUTERNAME`. |
| **Ensure** | Per-resource switch: `Present` (default) creates or updates the resource; `Absent` removes it. |
| **Token** | A placeholder of the form `#{Name}#` for a secret or an environment-specific value. The orchestrator replaces it in memory, from an environment variable or a SecretManagement secret called `Name`, before anything is applied. |
| **Advanced setting** | A free-form key/value pair passed straight to the IIS configuration system, for properties that have no dedicated field in the schema. |

---

## 2. Components

| File | Role |
|---|---|
| `Apply-DesiredStateConfiguration.ps1` | **Entry point / orchestrator.** Loads the JSON, finds the configuration block(s) for this machine and calls the `Ensure-*` scripts in a fixed order. |
| `Ensure-Server-Features.ps1` | Installs or removes Windows roles and features (`Install-WindowsFeature` / `Uninstall-WindowsFeature`). |
| `Ensure-Directory.ps1` | Creates or removes folders and sets attributes, NTFS ACLs and SMB shares and their permissions. |
| `Ensure-AppPool.ps1` | Creates or removes IIS application pools and sets their runtime, pipeline mode, identity and advanced properties. |
| `Ensure-Website.ps1` | Creates or removes IIS sites, web applications and virtual directories, and sets bindings (with the certificate of an `https` binding), failed request tracing, advanced settings and machine keys. Also applies server-wide `IISServerAdvancedSettings`. |
| `Ensure-Hosts.ps1` | Adds, updates or removes entries in `%windir%\System32\drivers\etc\hosts`. |
| `Ensure-EventLog.ps1` | Creates or removes Event Log sources. |
| `Ensure-Certs.ps1` | Imports PFX certificates and grants private-key access, or removes certificates by thumbprint. |
| `WinDSC.Common.ps1` | Shared helpers used by all the scripts: per-resource results for the run summary, secret lookup and token resolution, and setting an IIS property only when it differs. Must be deployed with the other scripts. |
| `WinDSC.Validation.ps1` | Validates a configuration before it is applied (see [4.4](#44-validation-before-anything-is-applied)). Must be deployed with the other scripts. |
| `WinDSC.Export.ps1` | Helpers for `Export-IISConfiguration.ps1`. Not used when applying a configuration. |
| `MachineConfiguration.schema.json` | JSON Schema of the configuration file. Gives completion and checks in editors, and is read by the validation. Must be deployed with the scripts. |
| `Test-MachineConfiguration.ps1` | Checks a configuration file without applying it, for the build or after editing. |
| `.vscode\settings.json` | Links the schema to `MachineConfiguration*.json` and `Config\*.json` in Visual Studio Code. |
| `Convert-Tokens.ps1` | Optional. Replaces `#{Token}#` placeholders **in a file** (or a folder of files). The orchestrator does not need it; see [7.2](#72-convert-tokensps1). |
| `Export-IISConfiguration.ps1` | Reads an existing IIS site, its applications and its pools, and writes them out as text, or as a WinDSC configuration that can be applied to another server (see [section 11](#11-exporting-an-existing-iis-site)). Uses `WinDSC.Export.ps1`. |
| `Apply-DesiredStateConfiguration.yml` | Azure DevOps YAML pipeline that packages the scripts, deploys them to an environment of registered VMs, downloads certificates and runs the orchestrator. |
| `MachineConfiguration.json` | Sample configuration covering every resource type. |
| `tests\` | Automated tests (Pester 5) and the runner `tests\Invoke-Tests.ps1`. See [12.4](#124-running-the-automated-tests). |
| `PSScriptAnalyzerSettings.psd1` | Static-analysis rules the scripts must pass. |

> **Note:** older copies of `Readme.md` name the orchestrator `Apply-IISConfiguration.ps1`, its former name. The entry point is `Apply-DesiredStateConfiguration.ps1`.

---

## 3. Requirements

### 3.1 Target server

| Requirement | Detail |
|---|---|
| Operating system | Windows Server 2016 or later. The `ServerManager` module is needed for feature management. On a client OS the feature step is skipped and reported as `Failed`, so remove `EnabledFeatures`/`DisabledFeatures` from blocks that target client machines. |
| PowerShell | Windows PowerShell 5.1. The scripts use the `WebAdministration` module, which is designed for Windows PowerShell. PowerShell 7 is not supported. |
| IIS | The `Web-Server` role and `Web-Scripting-Tools` (IIS Management Scripts and Tools, which supplies the `WebAdministration` module) must be installed before any IIS resource is processed. You can install them in the same run through `EnabledFeatures`, because features are processed before IIS resources. |
| ASP.NET | `machineKey` and other `system.web/*` settings only take effect when ASP.NET 4.x is installed (for example the `Web-Asp-Net45` feature). |
| Privileges | Run elevated as a local Administrator. Writing the hosts file, ACLs, the certificate store, IIS configuration and features all require it. |
| SMB | The `SmbShare` module is needed for shares. It is present on all supported Server versions. |
| Execution policy | It must allow the scripts to run, for example `RemoteSigned` with the files unblocked, or `Bypass` for the pipeline. |

### 3.2 Pipeline (optional)

- An Azure DevOps organization and project.
- An **Environment** with each target server registered as a **Virtual machine resource**. The registration installs an agent on the server, which must run with local Administrator rights.
- Variable groups and secure files, as described in [section 9](#9-azure-devops-pipeline-integration).

---

## 4. How it works

### 4.1 Execution flow

```
Apply-DesiredStateConfiguration.ps1
 ├─ Start the run's log file (C:\ProgramData\WinDSC\Logs)
 ├─ Load and parse the JSON file (stop on failure)
 ├─ Resolve #{Name}# tokens in this machine's blocks, in memory (stop if any has no value)
 ├─ Validate this machine's blocks (stop on any error; show warnings)
 ├─ Import WebAdministration
 ├─ For EACH configuration block that targets this server (name and/or role, see 6.3):
 │    0.   TimeZone                    (inline)
 │    0.5  EnabledFeatures / DisabledFeatures   → Ensure-Server-Features.ps1
 │    0.75 IISServerAdvancedSettings   → Ensure-Website.ps1 (global mode)
 │    1.   IISAppPools                 → Ensure-AppPool.ps1     (once per pool)
 │    2.   Certificates                → Ensure-Certs.ps1
 │    3.   Directories                 → Ensure-Directory.ps1   (once per directory)
 │    4.   IISWebSites                 → Ensure-Website.ps1     (once per site)
 │    5.   Hosts                       → Ensure-Hosts.ps1
 │    6.   EventLogs                   → Ensure-EventLog.ps1
 ├─ Summary; -ResultPath report; summary event in the Application log
 └─ Restart, with -AllowReboot, when a change needs it; close the log
```

Notes:

- **Matching** compares `$env:COMPUTERNAME` (the NetBIOS name) with each entry in `TargetMachineNames`, ignoring case. Entries may use the wildcards `*` and `?`. FQDNs and IP addresses are not supported. A block can also, or instead, target roles with `TargetRoles`. See [6.3](#63-targetmachinenames-and-targetroles--array-of-string).
- **Multiple matches:** every block that targets the machine is applied, in file order. You can use this deliberately, for example a "common baseline" block followed by a "role-specific" block. The same resource defined in two blocks is applied twice, and the last one wins.
- **No match:** the script prints a warning and exits successfully (exit code 0) without changing anything.
- **Script location:** the helper scripts, `WinDSC.Common.ps1` and the `Certificates\` folder are found next to `Apply-DesiredStateConfiguration.ps1`, whatever the working directory is.
- **Order.** App pools come first, so folder permissions and private-key permissions for `IIS AppPool\<pool>` work on a first build. Certificates come before sites, so an `https` binding can use a certificate imported in the same run. See [Appendix B](#appendix-b-resource-ordering-and-dependency-rules). The order is per block: a certificate imported by a later block is not there yet when an earlier block's sites run.

### 4.2 Idempotency, results and exit code

Each resource is compared with the configuration before anything is changed, and only differences are applied. A second run of the same configuration reports every resource as **Unchanged**. IIS values are compared as text, case-insensitively (`true`/`True`, `100`/`"100"`, `00:20:00`). Values that are collections or objects cannot be compared, so they are written, and reported as a change, on every run.

Every resource gets one of three results:

| Result | Meaning |
|---|---|
| `Unchanged` | Already in the desired state. Nothing was done. |
| `Changed` | At least one change was made. Under `-WhatIf`: would be made. |
| `Failed` | At least one part of the resource could not be applied. |

**Error policy:** a failure affects only the resource it belongs to. It is shown as a warning, recorded as `Failed`, and the run carries on with the remaining parts and resources. This applies to every kind of failure, including one that stops a helper script altogether (for example a missing drive). At the end the orchestrator prints a summary of every resource and its changes and errors, then exits:

| Exit code | When |
|---|---|
| `0` | Every resource is `Unchanged` or `Changed`, or no block targets this machine. |
| `1` | The configuration file is missing or not valid JSON, a token has no value, the configuration is not valid (nothing is applied in these three cases), **any** resource `Failed`, or a needed restart could not be scheduled. |

In the pipeline, exit code 1 fails the *Apply* step. Example summary:

```
Summary
Resource  Name          Status    Changes Errors
--------  ----          ------    ------- ------
Directory E:\Sites\App1 Changed         2      0
AppPool   App1Pool      Unchanged       0      0
Website   App1          Failed          1      1

Directory 'E:\Sites\App1': Changed
    change: Created folder
    change: Permissions: grant Modify to IIS AppPool\App1Pool
Website 'App1': Failed
    change: Added binding https app1.contoso.com:443
    error:  Failed to set preloadEnabled on site 'App1'. Check the property name and casing. ...

1 changed, 1 unchanged, 1 failed.
```

Use `-ResultPath <file>` to also write the results as JSON, for example to keep them as a pipeline artifact or to collect drift reports from a scheduled run. The report is written on every run, also when nothing was applied. It includes:

- `Outcome`: `Succeeded`, `Failed` (a resource failed), `NotApplied` (an unreadable or invalid configuration, or a token without a value) or `NoConfiguration` (no block targets this server);
- `Message`: why nothing was applied, for `NotApplied`;
- `RestartNeeded` (see [4.5](#45-restarts));
- `TranscriptPath`: the run's log file on the server.

Every run is also recorded on the server, in a log file and in the event log (see [12.1](#121-logging)).

### 4.3 WhatIf: see what would change

```powershell
.\Apply-DesiredStateConfiguration.ps1 -WhatIf
```

`-WhatIf` changes nothing. It prints a `What if:` line for each change and lists them all in the summary, as `Changed`. Things to know:

- When a resource does not exist yet (a new folder, pool or site), its creation is listed with one extra line, *"Apply the configured … to the new …"*. Its individual settings cannot be compared before it exists.
- Under `-WhatIf` the PFX files are still opened, to read their thumbprints and check the passwords, but nothing is imported.
- The `-ResultPath` report, the log file and the event are still written.
- The time zone, features, ACLs, shares, hosts entries, event sources and certificates all honour `-WhatIf`.
- Every token must still have a value: a `-WhatIf` run with a missing token stops before anything is compared.

### 4.4 Validation before anything is applied

After resolving the tokens, the orchestrator checks the blocks for this machine. If it finds any **error**, it lists them and exits with code 1 **before changing anything**. **Warnings** are shown and the run continues.

```
  [0].Directories[1].Permissions[0].Access: 'Reed' is not valid; use one or more of: FullControl, Modify, ReadAndExecute, Read, Write
  [0].IISWebSites[0]: is missing the required property 'ContentPath'
Apply-DesiredStateConfiguration.ps1 : The configuration for WEB01 in .\MachineConfiguration.json has 2 error(s), listed above, so nothing was applied.
```

Each issue gives its place in the file: `[0]` is the first block, `.IISWebSites[0]` the first site in it.

| Check | Severity |
|---|---|
| Structure, against `MachineConfiguration.schema.json`: property types, required properties (including those required only for `Present`, such as a site's `ContentPath`, or only for `Absent`, such as a certificate's `Thumbprint`), allowed values, port numbers | Error |
| A property the schema does not know: it is ignored, and usually misspelt (`ContentPth`, `AppPol`) | Warning |
| A property that is accepted but ignored: `EventId` and `Level` on event sources, `Type` and `AdministrativeShare` on shares, `Bindings` on applications | Warning |
| `[` or `]` in an app pool, site, application or virtual directory name: the `IIS:` drive treats them as wildcards | Error |
| NTFS `Access`, `Inheritance` and `Propagation` values; hosts and binding IP addresses; host names in `Hosts`; folder and virtual directory paths that are not absolute | Error |
| `RemoveUnlistedAccess` on a share with no account granted access; `RemoveUnlistedPermissions` on a folder with no account granted a permission | Error |
| `RemoveUnlistedPermissions` with `InheritPermissions: false` when neither Administrators nor SYSTEM is listed: they would lose access | Warning |
| With `Test-MachineConfiguration.ps1 -CertificateFile`: a certificate to install whose `SecureFile` is not in the list | Error |
| `https` binding settings (`SslFlags`, `Certificate…`) on another protocol; both `CertificateThumbprint` and `CertificateSubject`; a thumbprint that is not 40 hexadecimal digits; SNI without `HostHeader`; `RemoveUnlistedBindings` with no bindings; a virtual directory at an application's path | Error |
| An `https` binding without `CertificateThumbprint` or `CertificateSubject` (its certificate must be bound some other way) | Warning |
| `Ensure: Absent` on a folder that must never be deleted: a drive or share root, anything in the Windows folder, Program Files, ProgramData, the Users folder, a user profile, the WinDSC scripts folder, or a folder containing one of these | Error |
| A server-wide setting without `/`; an app pool configuration path outside `system.applicationHost/applicationPools/add` | Error |
| The same pool, site, folder, hosts entry, binding, application, virtual directory or certificate twice in one block | Error |
| A block with neither `TargetMachineNames` nor `TargetRoles`; `[` or `]` in `TargetMachineNames` | Error |
| A name or role listed twice in one block | Warning |
| The same resource in two blocks for the same machine (allowed: the later block wins). Without `-MachineName`, the machines are not known: each name or pattern is checked, without roles and with each single role. Blocks whose patterns differ (`WEB*` and `*01`) and servers with several roles are checked only with `-MachineName` and `-Roles` | Warning |
| A site or application using a pool that the configuration removes | Error |
| A site or application using a pool that is not in `IISAppPools` (other than `DefaultAppPool`): it must already exist | Warning |
| The same binding (protocol, IP address, port and host) on two sites of one machine | Error |
| An app pool account without `PasswordKey` | Warning |

Allowed values are matched without regard to case, as the scripts do (`"absent"` is accepted). Keys starting with `_` are ignored everywhere, so they can hold comments: `"_comment": "front-end servers"`.

To check a file **without applying it**, for example after editing it or in a build:

```powershell
.\Test-MachineConfiguration.ps1 -ConfigurationPath .\MachineConfiguration.json          # every block, every machine
.\Test-MachineConfiguration.ps1 -ConfigurationPath .\MachineConfiguration.json -MachineName WEB01
.\Test-MachineConfiguration.ps1 -MachineName WEB01 -Roles Web,Api      # as a run on WEB01 with those roles
.\Test-MachineConfiguration.ps1 -WarningsAsErrors                                         # stop on warnings too
```

It exits 1 if there are errors. It needs no administrator rights and does not resolve tokens: a value that still holds a `#{Name}#` token is not checked against the allowed values. The same checks then run again on the server, after the tokens are resolved.

If the validation reports a problem you are sure is wrong, `-SkipValidation` applies the configuration without it. Please report the case so the schema or rule can be fixed.

### 4.5 Restarts

Some changes need a restart to finish: today, installing or removing a Windows feature that reports `RestartNeeded`. WinDSC then:

- marks the resource in the summary (`restart needed to finish`) and in the `-ResultPath` report (`RestartNeeded` on the resource and for the run);
- ends with a warning that names the resources;
- in Azure DevOps, sets the variable `WinDSCRestartNeeded` to `true` for the job's later steps;
- with **`-AllowReboot`**, restarts the server `-RebootDelaySeconds` (default 60, at least 15) seconds after the run, so that the rest of the run and of the pipeline job can finish. The restart is logged as a planned restart for an application installation.

```powershell
.\Apply-DesiredStateConfiguration.ps1 -AllowReboot -RebootDelaySeconds 120
```

The restart happens even when another resource failed, because the restart may be what that resource needs. Under `-WhatIf` nothing restarts. A restart that was already pending before the run (from Windows servicing, Windows Update or pending file renames) is reported at the start, but does not trigger a restart.

---

## 5. Quick start (manual run)

1. Copy the repository (or the published artifact) to the server, for example `C:\WinDSC`.
2. Unblock the files if they were downloaded:
   ```powershell
   Get-ChildItem C:\WinDSC -Recurse | Unblock-File
   ```
3. Edit `MachineConfiguration.json`. Add the server's `COMPUTERNAME` to `TargetMachineNames` and remove resources you do not need. In Visual Studio Code, the schema gives completion and marks mistakes as you type. Check the file with `.\Test-MachineConfiguration.ps1` (see [4.4](#44-validation-before-anything-is-applied)).
4. Supply the token values, app pool passwords and certificate passwords as environment variables in the same session (see sections [7](#7-token-substitution) and [8](#8-secrets-service-accounts-and-certificates)), or store them with SecretManagement:
   ```powershell
   $env:SubstMachineKeyValidationKey = '<128 hex chars>'
   $env:SubstMachineKeyDecryptionKey = '<64 hex chars>'
   $env:SvcAccountPwd = Read-Host 'Service account password'   # a pool's PasswordKey
   ```
5. Place any PFX files referenced by `Certificates[].SecureFile` in `C:\WinDSC\Certificates\`.
6. From an **elevated** Windows PowerShell 5.1 prompt, run:
   ```powershell
   cd C:\WinDSC
   .\Apply-DesiredStateConfiguration.ps1 -Verbose
   ```
   To preview the changes first, run the same command with `-WhatIf` (see [4.3](#43-whatif-see-what-would-change)).
7. Delete the `Certificates` folder afterwards, and close the session (or remove the environment variables). The configuration file itself is never changed, so it holds no secrets.

---

## 6. Configuration file reference

### 6.1 File structure

The file is a **JSON array** of configuration blocks:

```json
[
  { "TargetMachineNames": ["WEB01", "WEB02"], "...": "..." },
  { "TargetMachineNames": ["APP01"],          "...": "..." }
]
```

Every key in a block is optional, except that a block needs `TargetMachineNames`, `TargetRoles` or both. A key that is omitted means "do not manage this resource type". It does **not** mean "remove everything of this type".

Escape backslashes in JSON strings: `"c:\\inetpub\\site1"`, `"DOMAIN\\user"`.

The structure is described by `MachineConfiguration.schema.json`. Visual Studio Code uses it for completion, hover help and error marks in files named `MachineConfiguration*.json` or `Config\*.json` (set in `.vscode\settings.json`; add your own file names there). Other editors that support JSON Schema can be pointed at the same file. Keys starting with `_` are ignored, so you can use them for comments.

### 6.2 The `Ensure` property

Supported on: app pools, websites, web apps, directories, NTFS permissions, shares, share permissions, hosts entries, event log sources and certificates.

| Value | Behaviour |
|---|---|
| `"Present"` (default) | Create the resource if missing and update it to match. |
| `"Absent"` | Remove the resource if it exists. Only the identifying property is needed (`Name`, `SiteName`, `Path`, `HostName`, `AccountName`, `Thumbprint`). |

> ⚠ `Absent` is destructive. A directory with `"Ensure": "Absent"` is deleted **recursively, with all its contents**. Drive roots, system folders and the folders that contain them are refused (see [4.4](#44-validation-before-anything-is-applied)), but any other folder is deleted. The shares listed on the folder (`Share`, `Shares`) are removed with it; other shares of the folder are left, pointing at a folder that no longer exists. A website with `Absent` is removed from IIS, but its content folder is left on disk.

### 6.3 `TargetMachineNames` and `TargetRoles` — *array of string*

A block needs one of them, or both. They choose the servers the block applies to.

**`TargetMachineNames`:** the NetBIOS computer names (`COMPUTERNAME`) the block applies to. Case is ignored. The wildcards `*` (any characters) and `?` (exactly one character) may be used; `[` and `]` are refused.

```jsonc
"TargetMachineNames": ["WEB01", "WEB02"]
"TargetMachineNames": ["WEB*"]          // WEB01, WEB02, WEB-API ...
"TargetMachineNames": ["PROD-WEB0?"]    // PROD-WEB01 to PROD-WEB09
"TargetMachineNames": ["*"]             // every server that runs this file
```

**`TargetRoles`:** the block applies to a server that has **at least one** of these roles. Case is ignored. A server's roles come from:

1. the orchestrator's `-Roles` parameter, e.g. `-Roles Web,Api`; or else
2. the environment variable **`WINDSC_ROLES`**, a comma-separated list: the process's, or else the machine's. Set it once when the server is built, in the bootstrap step (see [10.2](#102-recommended-workflow-azure-devops)):

   ```powershell
   [Environment]::SetEnvironmentVariable('WINDSC_ROLES', 'Web,Api', 'Machine')
   ```

   WinDSC reads the machine's value directly, so the pipeline agent does not need a restart to see it. A pipeline variable called `WINDSC_ROLES` would give every server of the run the same roles.

```json
{ "TargetRoles": ["Web"], "...": "..." }
{ "TargetMachineNames": ["PROD-*"], "TargetRoles": ["Web"], "...": "..." }
```

**With both**, a server must match a name **and** have one of the roles: the second example applies to the web servers of production only. For "either", use two blocks.

The run shows the server's roles on its first line (`Running configuration for machine: WEB01 (roles: Web, Api)`), and the `-ResultPath` report lists them under `Roles`.

### 6.4 `TimeZone` — *string*

A Windows time zone ID, as listed by `Get-TimeZone -ListAvailable | Select Id`.

```json
"TimeZone": "AUS Eastern Standard Time"
```

An invalid ID makes the time zone `Failed`; the rest of the configuration is still applied, and the run exits with code 1.

### 6.5 `EnabledFeatures` / `DisabledFeatures` — *array of string*

Windows feature names, as listed by `Get-WindowsFeature`.

```json
"EnabledFeatures":  ["Web-Server", "Web-Asp-Net45", "Web-Scripting-Tools"],
"DisabledFeatures": ["Web-Dir-Browsing"]
```

- Enabled features are installed with `-IncludeManagementTools`.
- Disabled features are uninstalled. Their files stay in the component store, so the feature can be installed again without media.
- `"RemoveFeatureFiles": true` on the block also deletes those files (`Uninstall-WindowsFeature -Remove`). Installing the feature again then needs installation media or Windows Update access. Use it only to reduce the attack surface or disk use on purpose.
- A feature that is installed (or uninstalled) and waiting for a restart is not installed again: it is reported `Unchanged`, with `restart needed to finish`.
- If a feature change needs a restart, the feature is marked in the summary (`restart needed to finish`) and in the `-ResultPath` report (`RestartNeeded`), and the run ends with a warning. WinDSC restarts the server only when run with **`-AllowReboot`** (see [4.5](#45-restarts)).
- A restart already pending before the run (Windows servicing, Windows Update, pending file renames) is reported at the start, because feature changes can fail until the server restarts.

### 6.6 `IISServerAdvancedSettings` — *object, or array of objects*

Server-wide settings written to the .NET **root `web.config`** (`MACHINE/WEBROOT`). They become the default inherited by every site. Each key must be a configuration path containing `/`. The path is split at the last `.` or `/`: everything before it is the section, and everything after it is the attribute.

```json
"IISServerAdvancedSettings": [
  {
    "system.web/machineKey/validation": "HMACSHA256",
    "system.web/machineKey/decryption": "AES",
    "system.web/machineKey/validationKey": "#{SubstGlobalMachineKeyValidationKey}#",
    "system.web/machineKey/decryptionKey": "#{SubstGlobalMachineKeyDecryptionKey}#"
  }
]
```

Keys without `/` are skipped and reported as `Failed`.

`MACHINE/WEBROOT` is the root `web.config` of the running PowerShell's bitness only: `Framework64\v4.0.30319\Config\web.config` from 64-bit PowerShell. App pools with `Enable32BitAppOnWin64` read the 32-bit one, `Framework\v4.0.30319\Config\web.config`. So the settings are written to **both**. The other file is edited as XML: it is compared first, backed up to `web.config.windsc.bak` before the first change, and saved once. Only element paths can be written to it. A path with a condition (`add[@name='x']`), a collection value or an encrypted section is reported as `Failed` for that file, and must be set there by hand.

### 6.7 `Directories` — *array of object*

| Property | Type | Description |
|---|---|---|
| `Path` | string | Absolute folder path (`D:\\Sites\\Shop` or `\\\\server\\share\\folder`). **Required.** Created if missing, including parent folders. |
| `Ensure` | string | `Absent` deletes the folder **recursively**. |
| `Attributes` | object | `ReadOnly`, `Hidden`, `System` (bool). Omitted keys are not changed. |
| `Permissions` | array | NTFS access rules (see below). |
| `InheritPermissions` | bool | `false` turns off inheritance from the parent folder; the inherited rules are kept as explicit rules, so nobody loses access. `true` turns it back on; explicit rules stay. Leave it out to keep the folder as it is. |
| `RemoveUnlistedPermissions` | bool | `true` removes explicit rules, *Allow* and *Deny*, for accounts not in `Permissions`. Default `false`. |
| `Shares` | array | SMB shares on this folder. A single object under `Share` is also accepted. |

**`Permissions[]` (NTFS)**

| Property | Type | Default | Description |
|---|---|---|---|
| `AccountName` | string | — | `Administrators`, `IIS_IUSRS`, `DOMAIN\\user`, `IIS AppPool\\Pool1`, … |
| `Access` | string | — | A `FileSystemRights` value: `FullControl`, `Modify`, `ReadAndExecute`, `ListDirectory`, `Read`, `Write`. Several values can be combined as a comma-separated list, e.g. `"Read, Write"`. |
| `Type` | string | `Allow` | `Allow` or `Deny`. |
| `Inheritance` | string | `ContainerInherit, ObjectInherit` | `InheritanceFlags`. |
| `Propagation` | string | `None` | `PropagationFlags`. |
| `Ensure` | string | `Present` | `Absent` removes the account's **explicit** rules. Inherited rules are not touched. |

Permissions are **additive**. A `Present` rule adds rights; it never takes away rights the account already has. To reduce an account's access, add an `Absent` entry for the account followed by a `Present` entry with the new rights.

To make a folder's permissions exactly what is listed, turn off inheritance and remove unlisted rules:

```json
{
    "Path": "D:\\Data\\Payroll",
    "InheritPermissions": false,
    "RemoveUnlistedPermissions": true,
    "Permissions": [
        { "AccountName": "SYSTEM", "Access": "FullControl" },
        { "AccountName": "Administrators", "Access": "FullControl" },
        { "AccountName": "DOMAIN\\PayrollApp", "Access": "Modify" }
    ]
}
```

- Inheritance is turned off first, keeping the inherited rules as explicit ones. The unlisted ones are then removed. Rules the parent folder passes down stay while inheritance is on.
- Rules are matched by account (SID), so `Administrators` matches `BUILTIN\Administrators`. A listed account keeps all its rules, even with more rights than listed.
- Accounts that were deleted appear as SIDs; they are removed unless listed. An account can be given as a SID, such as `S-1-5-32-545`.
- Nothing is removed, and the folder is reported as `Failed`, if no account is granted a permission or a listed account cannot be found.
- Validation warns if neither Administrators nor SYSTEM is listed while inheritance is turned off: they would lose access. The folder's owner can still change its permissions.
- `-WhatIf` lists every rule that would be removed, including inherited ones.

**`Shares[]` (SMB)**

| Property | Type | Description |
|---|---|---|
| `Name` | string | Share name. **Required.** |
| `Description` | string | Share description. Used only when the share is created. |
| `Ensure` | string | `Absent` removes the share (the folder is kept). |
| `Permissions` | array | `AccountName`, `Access` (`Full` / `FullControl`, `Change`, `Read`, `Custom`) and `Ensure`. |
| `RemoveUnlistedAccess` | bool | `true` removes share access for any account that is not in `Permissions`. Default `false`: such access is left in place, and listed with `-Verbose`. |

`Type` and `AdministrativeShare` are ignored. Older sample files had them; validation warns about them.

A **new share** gets exactly the access in `Permissions`. Without any permissions, only `BUILTIN\Administrators` gets Full access. Windows' default of **Everyone: Read** is not given. An **existing share** keeps access that is not configured, for example `Everyone: Read` on shares created by older versions of WinDSC, unless `RemoveUnlistedAccess` is `true`:

```json
"Share": {
    "Name": "Reports",
    "RemoveUnlistedAccess": true,
    "Permissions": [
        { "AccountName": "Administrators", "Access": "Full" },
        { "AccountName": "DOMAIN\\ReportReaders", "Access": "Read" }
    ]
}
```

`RemoveUnlistedAccess` needs at least one account with access; otherwise nothing is removed and the folder is reported as `Failed`. Only *Allow* entries are removed.

If a share already exists but points to a different folder, the script warns and leaves it unchanged.

### 6.8 `IISAppPools` — *array of object*

| Property | Type | Description |
|---|---|---|
| `Name` | string | Pool name. **Required.** |
| `Ensure` | string | `Absent` removes the pool. |
| `ManagedRuntimeVersion` | string | `"v4.0"`, `"v2.0"` or `""` (No Managed Code). If omitted, the current value is left unchanged (new pools get the IIS default, `v4.0`). |
| `ManagedPipelineMode` | string | `"Integrated"` or `"Classic"`. If omitted, the current value is left unchanged. |
| `Enable32BitAppOnWin64` | bool | If omitted, the current value is left unchanged. |
| `IdentityName` | string | Who the pool runs as: an account (`DOMAIN\\user`), or one of `ApplicationPoolIdentity`, `NetworkService`, `LocalService`, `LocalSystem`. If omitted, the identity is left unchanged. See [8.1](#81-application-pool-service-account). |
| `PasswordKey` | string | For an account: the name of the environment variable or SecretManagement secret that holds its password. Each pool can use a different account. |
| `AdvancedSettings` | object | Any app pool property (see below). |

**App pool `AdvancedSettings` key rules**

1. The first letter is lowercased, so `StartMode` becomes `startMode`.
2. A key **without** `/` is applied with `Set-ItemProperty IIS:\AppPools\<Name>`. Use dotted paths for nested elements: `processModel.idleTimeout`, `recycling.periodicRestart.time`, `cpu.limit`, `failure.rapidFailProtection`.
3. A JSON **array** of objects is written as an IIS collection, replacing the existing collection:
   ```json
   "recycling.periodicRestart.schedule": [ { "value": "02:00:00" }, { "value": "15:00:00" } ]
   ```
   A collection cannot be compared with what the server has, so it is written on **every** run and reported as a change, and a `-WhatIf` run or the nightly drift check always counts it as drift. Validation warns about it. Set such values by hand, or accept the warning.
4. A key **with** `/` is treated as a configuration path under this pool's `<add>` element. It must start with `system.applicationHost/applicationPools/add`, and it is split at the later of the last `.` or the last `/`. For example, `"system.applicationHost/applicationPools/add.autoStart": true` or `"system.applicationHost/applicationPools/add/processModel.idleTimeout": "00:00:00"`. Other paths are skipped and reported as `Failed`. Rule 2 is usually simpler.

Example:

```json
{
  "Name": "Pool2",
  "ManagedRuntimeVersion": "v4.0",
  "ManagedPipelineMode": "Integrated",
  "IdentityName": "#{SvcAccountDomain}#\\#{SvcAccountName}#",
  "PasswordKey": "SvcAccountPwd",
  "AdvancedSettings": {
    "StartMode": "AlwaysRunning",
    "QueueLength": 3000,
    "ProcessModel.idleTimeout": "00:00:00",
    "recycling.periodicRestart.time": "00:00:00"
  }
}
```

### 6.9 `IISWebSites` — *array of object*

| Property | Type | Description |
|---|---|---|
| `SiteName` | string | Site name. **Required.** |
| `Ensure` | string | `Absent` removes the site. |
| `ContentPath` | string | Physical path. **Required** for `Present`. Created if missing. |
| `AppPool` | string | Application pool. It should be defined in `IISAppPools` or already exist. Without it, a new site gets IIS's default pool, and an existing site keeps the pool it has. |
| `Bindings` | array | See **Bindings** below. |
| `RemoveUnlistedBindings` | bool | `true` removes bindings of the site that are not in `Bindings`. Default `false`: they are left in place. |
| `FailedRequestTracing` | object | `Enabled` (bool), `LogDirectory` (string), `MaxTraceFiles` (int). |
| `AdvancedSettings` | object or array of objects | See below. |
| `MachineKeys` | array | `{ "Section": "system.web/machineKey", "Property": "validationKey", "Value": "…" }`. You can usually use `AdvancedSettings` paths instead. |
| `VirtualDirectories` | array | Virtual directories of the site root (see below). |
| `WebApps` | array | Nested applications (see below). |

**Bindings**

| Property | Type | Description |
|---|---|---|
| `Protocol` | string | `http` or `https`. Others, such as `net.tcp`, are passed to IIS as they are. **Required.** |
| `Port` | int | 1–65535. **Required.** |
| `HostHeader` | string | Host name. Empty or omitted: all host names. |
| `IPAddress` | string | `*` (default) for all addresses, or an address of the server. Write IPv6 addresses in brackets: `[fe80::1]`. |
| `SslFlags` | int | `https` only. `0` none, `1` SNI (needs `HostHeader`), `2` central certificate store, `3` both. Omitted: left as it is (a new binding gets `0`). |
| `CertificateThumbprint` | string | `https` only. The certificate to bind, from `Cert:\LocalMachine\<CertificateStore>`. Spaces, and the invisible character copied from the certificate dialog, are ignored. |
| `CertificateSubject` | string | `https` only, instead of a thumbprint: e.g. `shop.contoso.com` (matches `CN=shop.contoso.com`) or the full subject. The **valid** certificate **with a private key** that expires last is used, so a renewed certificate is bound on the next run without changing the configuration. |
| `CertificateStore` | string | `https` only. `My` (default; where `Certificates` imports PFX files) or `WebHosting`. |

A binding is identified by protocol, IP address, port and host name. Missing bindings are **added**. Existing ones get the configured `SslFlags` and certificate if they differ. When a new site is created, it gets the first binding's protocol, IP address, port, host header and `SslFlags`. The remaining bindings are then added.

Bindings that are not in the configuration are **left in place**, and listed with `-Verbose`, unless `RemoveUnlistedBindings` is `true`. Then they are removed. The certificate registered in HTTP.sys for a removed `https` binding is left, because another binding on the same IP and port may use it. An empty `Bindings` list never removes anything.

```json
"Bindings": [
    { "Protocol": "http",  "Port": 80,  "HostHeader": "shop.contoso.com" },
    { "Protocol": "https", "Port": 443, "HostHeader": "shop.contoso.com",
      "SslFlags": 1, "CertificateSubject": "shop.contoso.com" }
],
"RemoveUnlistedBindings": true
```

If the certificate is not in the store, the site is reported as `Failed` (under `-WhatIf`, as a change, because `Certificates` may import it in a real run). Import it with [`Certificates`](#612-certificates--array-of-object) in the same block, or by any other means.

**Site `AdvancedSettings` key rules**

1. The first letter is lowercased.
2. `PhysicalPathCredential…` is rewritten to `virtualDirectoryDefaults.physicalPathCredential…`, and, for a site, `PreloadEnabled` to `applicationDefaults.preloadEnabled`. In an application's `AdvancedSettings`, `PreloadEnabled` sets the application's own `preloadEnabled`.
3. A key **without** `/` is applied with `Set-ItemProperty IIS:\Sites\<SiteName>`. Examples: `logFile.directory`, `logFile.logFormat`, `limits.connectionTimeout`, `serverAutoStart`.
4. A key **with** `/` is a configuration path applied **at the site's location** (`Set-WebConfigurationProperty -PSPath IIS:\ -Location <SiteName>`). It is split at the later of the last `.` or the last `/`:

| Key | Section | Attribute |
|---|---|---|
| `system.webServer/security/authentication/anonymousAuthentication.enabled` | `system.webServer/security/authentication/anonymousAuthentication` | `enabled` |
| `system.webServer/security/authentication/windowsAuthentication.enabled` | `…/windowsAuthentication` | `enabled` |
| `system.web/machineKey/validationKey` | `system.web/machineKey` | `validationKey` |

Common recipes:

```json
// Anonymous auth using the application pool identity
"system.webServer/security/authentication/anonymousAuthentication.enabled": true,
"system.webServer/security/authentication/anonymousAuthentication.userName": "",

// Anonymous auth as a specific user (password: use a token, never a literal)
"system.webServer/security/authentication/anonymousAuthentication.userName": "DOMAIN\\svc-anon",
"system.webServer/security/authentication/anonymousAuthentication.password": "#{AnonUserPassword}#",

// Site-specific machine key
"system.web/machineKey/validation": "HMACSHA256",
"system.web/machineKey/validationKey": "#{SubstMachineKeyValidationKey}#"
```

**`WebApps[]`**

| Property | Type | Description |
|---|---|---|
| `Name` | string | Application path under the site, e.g. `api` → `/api`. |
| `Ensure` | string | `Absent` removes the application. |
| `ContentPath` | string | Physical path. Created if missing. |
| `AppPool` | string | Application pool. Without it, a new application uses its site's pool, and an existing one keeps the pool it has. |
| `AdvancedSettings` | object or array | Same rules as for sites. Configuration paths apply at `<SiteName>/<Name>`, and other keys at `IIS:\Sites\<SiteName>\<Name>`. |
| `MachineKeys` | array | Same as for sites. |
| `VirtualDirectories` | array | Virtual directories of the application (see below). |

`Bindings` on a web app are ignored, because applications inherit their site's bindings. Validation warns about them.

**`VirtualDirectories[]`** (on a site or a web app)

| Property | Type | Description |
|---|---|---|
| `Name` | string | Path under the site or application, e.g. `images` → `/images` (or `/api/images` on the `api` application). **Required.** |
| `Ensure` | string | `Absent` removes the virtual directory. Its folder is kept. |
| `PhysicalPath` | string | Absolute folder path. **Required** for `Present`. Created if missing. |

A virtual directory is created if missing and its `PhysicalPath` corrected if it differs. A path that is an application cannot also be a virtual directory.

### 6.10 `Hosts` — *array of object*

| Property | Type | Description |
|---|---|---|
| `HostName` | string | **Required.** Letters, digits, `-`, `_` and `.`, in labels of up to 63 characters. A name with a space or `#` is refused, because it would add other names to the line or comment out the rest of it. |
| `IpAddress` | string | **Required for `Present`.** Must be a valid IPv4 or IPv6 address. Entries with a missing or invalid address are skipped and reported as `Failed`. |
| `Ensure` | string | `Absent` removes the name from every line it appears on. If a line has no names left, the line is removed. |

If the host name already exists with a different IP, it is taken off that line and added on a line of its own with the new IP. Other names on the old line keep their IP. If the name is on several lines, one line with the configured IP is left.

Before the first change of a run, the hosts file is copied to `hosts.windsc.bak` in the same folder (`%windir%\System32\drivers\etc`). It holds the file as it was before the latest run that changed it.

### 6.11 `EventLogs` — *object (dictionary)*

The keys are event **source** names. The values are objects:

| Property | Type | Description |
|---|---|---|
| `LogName` | string | Target log. Defaults to `Application`. A new log is created if needed. |
| `Ensure` | string | `Absent` deletes the source. |
| `EventId`, `Level` | — | Ignored: they belong to log entries, not sources. Validation warns about them. |

```json
"EventLogs": {
  "MyApp":        { "LogName": "Application" },
  "MyApp.Worker": { "LogName": "MyAppLog" },
  "LegacySource": { "Ensure": "Absent" }
}
```

A source that is already registered to a different log is reported but not moved.

### 6.12 `Certificates` — *array of object*

**Install (`Present`)**

| Property | Type | Description |
|---|---|---|
| `SecureFile` | string | PFX file name. It is read from `.\Certificates\<SecureFile>`. In the pipeline it is also the Azure DevOps secure file name. |
| `PasswordKey` | string | Name of the **environment variable**, or SecretManagement secret, that holds the PFX password. |
| `ManageForAccount` | string | `Computer` → `LocalMachine\My`; `User` → `CurrentUser\My` of the account running the script. |
| `ReadAccessAccounts` | array of string | Accounts given **Read** access to the private key. Machine store only. |
| `Accounts` | object | Optional map of `account → "Read"` or `"FullControl"` for private-key access, applied with `icacls`. Machine store only. |

**Remove (`Absent`)**

| Property | Type | Description |
|---|---|---|
| `Thumbprint` | string | Thumbprint to remove. Spaces are stripped. |
| `ManageForAccount` | string | Which store to remove it from. |
| `Name` | string | A label only. |

Private keys are persisted to the machine key store and are **not exportable**: they can be used on the server, but not copied off it. Add `"Exportable": true` to a certificate only if you need to export its key, for example to move it to another server. This applies when the certificate is installed. A certificate that is already in the store is not imported again, so to change it, remove the certificate and run again.

---

## 7. Token substitution

Tokens let you keep one configuration file for all environments and keep secrets out of source control. Write `#{Name}#` anywhere in a string value:

```json
"system.web/machineKey/validationKey": "#{SubstMachineKeyValidationKey}#",
"IdentityName": "#{SvcAccountDomain}#\\#{SvcAccountName}#"
```

### 7.1 How the orchestrator resolves tokens

- After reading the JSON, the orchestrator replaces every token in the configuration blocks for **this machine**. Blocks for other machines are not resolved, so their tokens need no value here.
- A token's value comes from the **environment variable** called `Name`. If there is none and the PowerShell **SecretManagement** module is installed with a registered vault, it comes from `Get-Secret -Name Name`.
- Tokens are replaced **in memory**. The configuration file is never changed, so no secret is written to disk.
- A value can contain any character, including `\` and `"`. It is put into the string after the JSON has been parsed, so no JSON escaping is needed.
- If **any** token has no value, nothing is applied: the run lists the missing names and exits with code 1. This also applies to `-WhatIf`.
- Tokens in `TargetMachineNames` are not supported: machines are matched before tokens are resolved.

To use SecretManagement on a server (no pipeline):

```powershell
Install-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore -Scope AllUsers
Register-SecretVault -Name WinDSC -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault
Set-Secret -Name SubstMachineKeyValidationKey -Secret '<128 hex chars>'
Set-Secret -Name SvcAccountPwd -Secret (Read-Host 'Service account password' -AsSecureString)
```

The vault must be readable by the account that runs WinDSC, without a prompt. A SecretStore vault is per user and asks for a password by default. For unattended runs, configure it for that account with `Set-SecretStoreConfiguration -Authentication None`, or use a vault extension for your enterprise store (for example Azure Key Vault, CyberArk or HashiCorp Vault).

Tokens used by the sample configuration:

| Token | Purpose |
|---|---|
| `SubstGlobalMachineKeyValidationKey`, `SubstGlobalMachineKeyDecryptionKey` | Server-wide machine key |
| `SubstMachineKeyValidationKey`, `SubstMachineKeyDecryptionKey` | Site-specific machine key |
| `AnonUserPassword` | Password of the anonymous-authentication user of `Site3` |
| `AbsentCertThumbprint_SomeOldCert` | Certificate to remove |
| `SvcAccountDomain`, `SvcAccountName` | Service account, used for `Pool2` and for private-key access |

### 7.2 `Convert-Tokens.ps1`

The orchestrator does not need this script, and the pipeline no longer runs it. It is kept for files other than the configuration, and for when a file must be resolved before it is copied somewhere.

```powershell
.\Convert-Tokens.ps1 -TargetPath <file-or-folder> [-TokenPrefix '#{'] [-TokenSuffix '}#'] [-Values @{ Name = 'value' }] [-FailOnMissing] [-NoJsonEscape]
```

- Every `#{Name}#` in the file (or in every file under a folder, recursively) is replaced. The value is looked up first in `-Values`, then in an environment variable called `Name`.
- By default, tokens without a value are left in place with a warning (`Missing Value for Token`). With **`-FailOnMissing`**, the script exits with code 1 and writes **no** files if any token is missing.
- The file is **overwritten in place**, as UTF-8 without a byte order mark, so the resolved file holds the secrets. Run it against a copy, and delete the copy afterwards. Name the copy `*.resolved.json`: `.gitignore` keeps such files out of the repository.
- In `.json` files, values are escaped for a JSON string, so a `\` or `"` in a value keeps the file valid. Use `-NoJsonEscape` only when a token stands for a JSON fragment.

---

## 8. Secrets, service accounts and certificates

### 8.1 Application pool service account

Each app pool names its own identity, so different pools can run as different accounts:

```json
{ "Name": "ShopPool", "IdentityName": "CONTOSO\\svc-shop", "PasswordKey": "SvcShopPwd" },
{ "Name": "ApiPool",  "IdentityName": "CONTOSO\\svc-api",  "PasswordKey": "SvcApiPwd" },
{ "Name": "WebPool",  "IdentityName": "ApplicationPoolIdentity" }
```

- An account needs `PasswordKey`: the name of the environment variable, or SecretManagement secret, that holds the password. The password is never written to the console, the summary or the `-ResultPath` report.
- `ApplicationPoolIdentity`, `NetworkService`, `LocalService` and `LocalSystem` need no password.
- A pool without `IdentityName` keeps its current identity, which is `ApplicationPoolIdentity` for new pools.
- An account without a password source, or a `PasswordKey` with no value, is reported as `Failed`, and the identity is left unchanged.
- The identity is only written when the account, the identity type or the password differs from what the pool has. Writing it recycles the pool, so an unchanged identity does not recycle the pool. A changed password is detected and applied.

```powershell
$env:SvcShopPwd = Read-Host 'svc-shop password'
$env:SvcApiPwd  = Read-Host 'svc-api password'
.\Apply-DesiredStateConfiguration.ps1
```

**Older configurations:** the `-SvcAccount` parameter (with the password in `$env:WINDSC_SVC_ACCOUNT_PWD` or `-SvcAccountPwd`) still works, for pools whose `IdentityName` equals it and that have no `PasswordKey`. It is deprecated. Move each such pool to a `PasswordKey`.

### 8.2 Certificate files and passwords

On each run the certificate step expects:

1. A file `<SecureFile>` in the `Certificates` folder next to the scripts, or in the folder given with `-CertificateFolder`.
2. An environment variable (or SecretManagement secret) whose **name** is the certificate's `PasswordKey` and whose **value** is the PFX password.

Manual example:

```powershell
cd C:\WinDSC                    # the folder that contains the scripts
New-Item .\Certificates -ItemType Directory -Force
Copy-Item \\fileserver\certs\TheApp_Dev.pfx .\Certificates\
$env:TheApp_Dev = Read-Host 'PFX password'   # PasswordKey = "TheApp_Dev"
.\Apply-DesiredStateConfiguration.ps1
Remove-Item .\Certificates -Recurse -Force
Remove-Item Env:\TheApp_Dev
```

### 8.3 What must never be committed

- PFX files. The repository's `.gitignore` excludes `*.pfx`, `*.p12`, `*.key` and `Certificates/`; keep it that way.
- Real passwords or machine keys. Always use tokens, or `PasswordKey` for app pools and certificates.
- Files resolved with `Convert-Tokens.ps1`.

---

## 9. Azure DevOps pipeline integration

> **Important:** the pipeline has been reviewed but not run end to end in this repository's tests. Queue a **whatIf** run against a test environment first.

### 9.1 What the pipeline does

| Stage / step | Action |
|---|---|
| **DeployArtifacts → Generate: tests** | Downloads Pester 5 and PSScriptAnalyzer into the agent's temp folder, runs `tests\Invoke-Tests.ps1`, and publishes the results to the run's *Tests* tab. Any failure stops the build, so nothing is deployed. |
| **DeployArtifacts → Generate: validate** | Runs `Test-MachineConfiguration.ps1` on the `configurationFile` (default `MachineConfiguration.json`), with `-CertificateFile` set to the `certificateFiles` parameter. An error, including a certificate whose file is not in `certificateFiles`, stops the build, so an invalid configuration never reaches a server. |
| **DeployArtifacts → Generate: package** | Copies the scripts, the schema and the `configurationFile`, renamed `MachineConfiguration.json`, into a folder and publishes them as the pipeline artifact `Server DSC Scripts`. It publishes on every branch. |
| **Deploy** (deployment job, `rolling`) | Runs on **every VM** in environment `<environment>-<serverGroup>`, `maxParallel` servers at a time (default one). Only for runs of `main`, **whatIf** runs included: a run executes its branch's scripts as Administrator on the servers, with the pipeline's secrets, so a run from another branch is not safe even under WhatIf. Other branches get the tests and the configuration check only: |
| 1. Download artifact | The artifact of the same run (`buildType: current`), into `$(Pipeline.Workspace)/$(Build.DefinitionName)`. |
| 2. Download secure files | One `DownloadSecureFile@1` task per file in the `certificateFiles` parameter. The task enforces the secure file's pipeline authorisation, saves the file in `$(Agent.TempDirectory)` and deletes it when the job ends. |
| 3. Choose WhatIf | WhatIf when the `whatIf` parameter is ticked, and on scheduled runs unless the variable `WinDSCScheduledApply` is `true` (see [9.6](#96-scheduled-drift-check)). |
| 4. Apply | Runs the orchestrator with `-CertificateFolder $(Agent.TempDirectory)`, `-ResultPath` in the same folder, and `-AllowReboot` when the `allowReboot` parameter is ticked. It resolves the tokens in memory. Token values, app pool passwords and certificate passwords come from pipeline variables, passed through the step's `env:` block, never on the command line. The step fails if a token has no value, the configuration is not valid, or any resource fails (exit code 1). A WhatIf run that finds differences ends *succeeded with issues*, with a warning naming the server. The log ends with the summary. |
| 5. Attach the report | Always, also when the apply step failed: adds the server's `-ResultPath` report, `WinDSC-<server>.json`, to the run's artifact **`WinDSC reports`**, which holds one report per server. |
| 6. Clean up | Always deletes the downloaded `MachineConfiguration.json` (which holds no secrets), and a `Certificates\` folder if there is one. |

### 9.2 Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `environment` | `Dev` | Selects the variable group and the ADO Environment. |
| `serverGroup` | `internal` | Selects the variable group and the ADO Environment. |
| `publishPath` | `$(Build.ArtifactStagingDirectory)/Publish` | Staging folder for the artifact. |
| `configurationFile` | `MachineConfiguration.json` | The configuration to validate and deploy, relative to the repository root. Keep one file per environment, e.g. `Config/Dev.json` and `Config/Production.json`, and choose it when queuing. Servers receive it as `MachineConfiguration.json`. |
| `maxParallel` | `1` | How many servers are changed at the same time: a number, or a percentage such as `25%`. With `1`, the other servers keep serving while one changes or restarts. Raise it for large environments. |
| `whatIf` | `false` | Plan run: every server reports what would change, and nothing is changed. Read the summary in each server's *Apply* log. Deploys only from `main`, like a normal run. |
| `allowReboot` | `false` | Restart a server 60 seconds after its apply step when a change needs it. Off: the need is reported in the log, and the job sets the variable `WinDSCRestartNeeded=true`. See [4.5](#45-restarts). |
| `certificateFiles` | `[TheApp_Dev.pfx]` | The secure files to download: every `SecureFile` of a certificate to install. All of them are downloaded to every server of the run, and deleted after the job. Set the default to your own list, or pass it when queuing. |

### 9.3 One-time setup

1. **Agent pool:** the build stage uses a self-hosted pool named `common`. Change `pool.name` to suit your setup.
2. **Environments:** create one environment per `<environment>-<serverGroup>` pair, e.g. `Dev-internal`, `Prod-extranet`. Register each server as a *Virtual machine* resource by running the registration script from *Environments → Add resource → Virtual machines* on the server, in an elevated prompt. The agent service must run with local Administrator rights.
3. **Variable groups** (*Pipelines → Library*):
   - `ServiceAccounts<environment><serverGroup>`, e.g. `ServiceAccountsDevinternal`:
     - `SvcAccountDomain`, `SvcAccountName`
     - `SvcAccountPwd` (secret), and one more per service account, named after each pool's `PasswordKey`
     - `AnonUserPassword` (secret), if you keep the sample's `Site3`
     - `SubstMachineKeyValidationKey`, `SubstMachineKeyDecryptionKey` (secret)
     - `SubstGlobalMachineKeyValidationKey`, `SubstGlobalMachineKeyDecryptionKey` (secret — see 9.4)
     - one variable per certificate `PasswordKey`, e.g. `TheApp_Dev` (secret)
   - `AbsentCertificate`: `AbsentCertThumbprint_<Name>` for each certificate to remove.
   - Authorise both groups for the pipeline.
4. **Secure files** (*Pipelines → Library → Secure files*): upload each PFX with the exact name used in `SecureFile`, and list it in the `certificateFiles` parameter. On the first run, Azure DevOps asks you to **authorise** the pipeline to use each file (or authorise it in the secure file's *Pipeline permissions*). Only authorised pipelines can download it.
5. **Branches and approvals:** the Deploy stage runs only for `main`, WhatIf runs included. Protect `main` with branch policies (required reviewers), and add a **Branch control** check (allowed branch `refs/heads/main`) to each environment, so another pipeline or a changed copy of this one cannot deploy a branch either. On each production environment, add an **approval** and an **exclusive lock** check (*Environments → … → Approvals and checks*), so changes are approved and two runs never deploy to the same servers at once. Approvals also apply to the scheduled run in [9.6](#96-scheduled-drift-check), so a nightly check would wait for one; to avoid that, run the check against environments without approvals, or remove the schedule.

### 9.4 Secret variables and environment mapping

Azure DevOps exposes **non-secret** variables to scripts as environment variables automatically. **Secret** variables are exposed only when they are mapped explicitly under the step's `env:` block. In practice:

All secrets go in the `env:` block of the *Apply Desired State Configuration* step:

- Every secret **token** used in the JSON, under the token's name. The machine-key tokens and `AnonUserPassword` from the sample are mapped already. If you forget one, the step fails before anything is applied and lists the missing token names.
- Every app pool **`PasswordKey`** and every certificate **`PasswordKey`**, under that name. The sample maps `SvcAccountPwd` and `TheApp_Dev`. Replace them with your own names.
- If a mapped variable is not defined, the agent passes the literal text `$(Name)` as its value. WinDSC treats such a value as missing: a token stops the run before anything is applied, naming it, and an app pool or certificate password is reported as not found.

### 9.5 Running

Queue the pipeline manually (`trigger: none`), choose `environment` and `serverGroup`, and approve any checks defined on the environment. Each VM in the environment runs the deployment and applies the configuration blocks that target it, by name or by role.

For a configuration change, consider queuing a run with **whatIf** ticked first, reviewing each server's summary, then queuing the real run.

After a run, the **`WinDSC reports`** artifact (*the run's summary → Related → published*) holds each server's JSON report: its `Outcome`, and every resource that changed or failed. Each server also keeps its own log file and a summary event (see [12.1](#121-logging)).

Servers are changed `maxParallel` at a time. A failing server fails the run. Azure DevOps does not say whether the remaining batches still deploy after a failure, so check this in a test environment before relying on it.

### 9.6 Scheduled drift check

The pipeline runs every night at 02:00 UTC on `main` (`schedules:` at the top of the file), with the parameters' default values: the default `environment`, `serverGroup` and `configurationFile`.

- By default the scheduled run is a **WhatIf** run: it changes nothing. A server that differs from the configuration, because someone changed it by hand for example, makes the run end *succeeded with issues*, with a warning naming the server. Each server's *Apply* log and its report in the `WinDSC reports` artifact list the differences. On the server, the run's event has ID **1001**, which a monitoring tool can alert on.
- To **correct** drift instead, set the pipeline variable `WinDSCScheduledApply` to `true` (*Edit → Variables*). The scheduled run then applies the configuration, and restarts servers only if `allowReboot` defaults to `true`.
- To check several environments, add a pipeline per environment that uses this file with other defaults, or change the defaults.
- To change the time, edit the `cron` line. To turn the schedule off, delete the `schedules:` block. Schedules set in the pipeline's settings UI replace the ones in the file.

---

## 10. Integrating into on-premises server provisioning

### 10.1 Where WinDSC fits

WinDSC is the **post-build configuration** layer. It assumes something else has already delivered a domain-joined Windows Server with the right name and network settings:

```
┌──────────────────────┐   ┌───────────────────────┐   ┌──────────────────────────┐   ┌───────────────────┐
│ 1. Build             │ → │ 2. Bootstrap          │ → │ 3. Configure (WinDSC)    │ → │ 4. Deploy apps    │
│ VM template / WDS /  │   │ rename, domain join,  │   │ features, IIS, folders,  │   │ web deploy /      │
│ SCCM / vSphere /     │   │ register ADO VM agent │   │ certs, hosts, event logs │   │ release pipeline  │
│ Hyper-V / Packer     │   │ (or copy WinDSC)      │   │                          │   │                   │
└──────────────────────┘   └───────────────────────┘   └──────────────────────────┘   └───────────────────┘
```

### 10.2 Recommended workflow (Azure DevOps)

1. **Build** the server from your standard Windows Server image.
2. **Bootstrap** it with your existing tooling (an unattend file, SCCM task sequence, vSphere customization spec, or a script):
   - set the computer name and join the domain;
   - run the ADO *Environment VM registration* script unattended, with a PAT that is scoped to agent registration and kept in your provisioning tool's secret store, adding tags such as `web` or `prod`;
   - if the configuration uses roles, set the server's roles: `[Environment]::SetEnvironmentVariable('WINDSC_ROLES', 'Web', 'Machine')`.
3. **Declare** the server, unless a pattern or role already covers it: add its name to `TargetMachineNames` in the right configuration block, and commit through a pull request.
4. **Configure:** queue the pipeline for that environment/server group. Each server picks its own blocks. With a naming convention (`WEB*`) or roles, a new server needs no change to the configuration at all.
5. **Re-run** the pipeline whenever the configuration changes, and on a schedule: the pipeline's nightly run checks for drift (see [9.6](#96-scheduled-drift-check)).

### 10.3 Alternative: without Azure DevOps

Any tool that can copy files and run an elevated command on the server can drive WinDSC, for example SCCM/MECM, Ansible (`win_shell`), PowerShell Remoting or a scheduled task. A minimal wrapper:

```powershell
# Run elevated on the target, from the WinDSC folder. The run writes its own log to
# C:\ProgramData\WinDSC\Logs and a summary event to the Application log (see 12.1).
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
try {
    # Tokens and passwords are read from SecretManagement (a vault registered for the
    # account this runs as, see 7.1), or from environment variables set here.
    .\Apply-DesiredStateConfiguration.ps1 -ResultPath "C:\ProgramData\WinDSC\last-run.json"
    if ($LASTEXITCODE -ne 0) { throw "WinDSC reported failed resources or missing tokens (exit code $LASTEXITCODE)." }
}
finally {
    Remove-Item .\Certificates -Recurse -Force -ErrorAction SilentlyContinue
}
```

### 10.4 Organising configuration

- **One file per environment** (`Config\Dev.json`, `Config\Prod.json`), chosen with the pipeline's `configurationFile` parameter (or `-ConfigurationPath` by hand).
- **One block per server role** inside each file (web front-end, API, batch): with `TargetRoles`, or with a naming pattern in `TargetMachineNames` (`WEB*`), so new servers need no change to the file. A baseline block for every server can use `"TargetMachineNames": ["*"]`.
- **Use tokens** for anything that differs by environment or is secret.
- **Review changes** through pull requests. An `Absent` entry, a `DisabledFeatures` entry or a directory removal can be destructive.
- **Check every configuration file in the build:** the pipeline checks the `configurationFile` it deploys. To catch mistakes in the other environments' files sooner, add a `Test-MachineConfiguration.ps1` call for each, or loop over `Config\*.json`.

### 10.5 Onboarding an existing server

1. Run `Export-IISConfiguration.ps1 -SiteName <site> -AsJson -OutputFile site.json` for each site (see [section 11](#11-exporting-an-existing-iis-site)), and act on its warnings.
2. Merge the blocks into your configuration file: set `TargetMachineNames`, replace paths and host names that differ by environment with tokens, and remove settings you do not want to manage.
3. Store the passwords the export names as secrets.
4. Run `Test-MachineConfiguration.ps1`, then apply with `-WhatIf` to the exported server: it should report no changes. Then apply to a non-production server and compare.

---

## 11. Exporting an existing IIS site

```powershell
.\Export-IISConfiguration.ps1 -SiteName "Site1"                                  # text dump to console
.\Export-IISConfiguration.ps1 -SiteName "Site1" -OutputFile C:\temp\site1.txt     # text dump to file
.\Export-IISConfiguration.ps1 -SiteName "Site1" -AsJson -OutputFile C:\temp\site1.json
```

With `-AsJson` the output is a **configuration that can be applied**: an array with one block whose `TargetMachineNames` is this server, holding:

| Exported | As |
|---|---|
| The site | `SiteName`, `ContentPath` and `AppPool` (from the root application), `Bindings` as `Protocol`, `Port`, `HostHeader`, `IPAddress`, and for https `SslFlags`, `CertificateThumbprint` and `CertificateStore` |
| Failed request tracing | `FailedRequestTracing` |
| Site settings | `AdvancedSettings`, e.g. `logFile.directory`, `limits.maxBandwidth`. The root application's settings become `applicationDefaults.*` and the root virtual directory's (e.g. a connect-as user) `virtualDirectoryDefaults.*`, the only places the configuration has for them. |
| Virtual directories | `VirtualDirectories` of the site and of each application (`Name`, `PhysicalPath`) |
| Applications | `WebApps`, nested ones too (`Name` such as `api/v2`), parents first, each with `ContentPath`, `AppPool` and `AdvancedSettings` |
| App pools used by the site and its applications | `IISAppPools` with `ManagedRuntimeVersion`, `ManagedPipelineMode`, `Enable32BitAppOnWin64`, `IdentityName` (and `PasswordKey`) and `AdvancedSettings`, e.g. `processModel.idleTimeout`, `recycling.periodicRestart.schedule` |

Only settings that differ from the IIS default are exported, so the file lists what was changed on the server. Without `-AsJson`, the same entries are written as text with every setting, defaults included, for reading.

The script checks the export against the schema and the configuration rules (as `Test-MachineConfiguration.ps1` does) and warns about any problem. It also warns about anything it left out:

- bindings that are not `IP:Port:Host`, such as `net.tcp`;
- virtual directory settings other than the physical path, such as a connect-as user on a virtual directory below the root;
- web.config sections of the site or its applications (`system.webServer/...`, `system.web/...`, such as authentication) are **not** exported and not warned about. Add them by hand as `AdvancedSettings` configuration paths;
- settings set in `applicationPoolDefaults` or `siteDefaults` rather than on the pool or site are treated as defaults and not exported;
- settings of the site's root application and root directory (such as `preloadEnabled`) are exported as the site's `applicationDefaults.*` and `virtualDirectoryDefaults.*`, because a configuration has no other place for them. Applied, they set the defaults, which every application of the site inherits unless it sets its own, and the first run reports them as a change where the defaults differed.

**Passwords are not exported.** An app pool that runs as an account gets `IdentityName` and a `PasswordKey` named `<pool>_password`. Every other setting whose name ends in `password`, such as a connect-as password, is replaced by a token named after where it was found, for example `#{Site1_AdvancedSettings_virtualDirectoryDefaults_password}#`. The script lists these names at the end. Store the real values as secrets under those names (see [section 7](#7-token-substitution)). With `-OutputFile`, the export is written only to the file, not to the console, so it does not end up in transcripts or pipeline logs.

Before committing the file:

- Replace values that differ between servers or environments (paths, host names, certificate thumbprints, user names) with tokens, and set `TargetMachineNames`.
- Other sensitive values, such as user names, are exported as they are. Review the file.
- Applied to the server it was exported from, with `-WhatIf`, the configuration should report no changes, except for collections such as a pool's `recycling.periodicRestart.schedule`, which are always reported (validation warns about them; see [6.8](#68-iisapppools--array-of-object)).

---

## 12. Operations and troubleshooting

### 12.1 Logging

Every run of the orchestrator, with or without `-WhatIf`, leaves three records on the server:

**A log file**, a transcript of everything the run showed, in `C:\ProgramData\WinDSC\Logs\WinDSC-<date>-<time>-<process>.log`. The run's last line names it.

- The folder is created readable only by SYSTEM, Administrators and the account running WinDSC, because the log shows the configuration's details. A folder that already exists keeps its permissions, but the run warns if anyone else can read it or owns it (someone could have created it before the first run): restrict it, or delete it so the next run creates it.
- Logs older than 30 days are deleted at the start of each run: `-LogRetentionDays <days>`, or `0` to keep them all.
- `-LogFolder <folder>` writes them elsewhere. `-NoTranscript` writes none.
- If the log cannot be written, the run warns and carries on.

**A summary event** in the *Application* event log, source **`WinDSC`**. It lists the counts, every resource that changed or failed, and the log file.

| Event ID | Type | When |
|---|---|---|
| 1000 | Information | The configuration was applied, or a WhatIf run found nothing to change. |
| 1001 | Warning | A WhatIf run found differences (drift). |
| 1002 | Error | One or more resources failed. |
| 1003 | Error | Nothing was applied: the configuration could not be read or is not valid, or a token has no value. |
| 1004 | Warning | No block of the configuration targets this server. |

- The first run creates the source, which needs Administrator rights, as WinDSC does anyway. Without them the run warns and carries on; create the source once with `New-EventLog -LogName Application -Source WinDSC`.
- `-NoEventLog` writes no event.
- Read the last runs with `Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'WinDSC' } -MaxEvents 10 | Format-List TimeCreated, Id, Message`. Forward IDs 1001 to 1003 to your monitoring tool to be told about drift and failures.

**The JSON report**, with `-ResultPath` (see [4.2](#42-idempotency-results-and-exit-code)). The pipeline attaches every server's report to the run (see [9.1](#91-what-the-pipeline-does)).

The values of `#{Name}#` tokens are shown as `***` in all three, as Azure DevOps does in its own log. Values shorter than 4 characters are left as they are.

Use `-Verbose` for per-resource detail. To find out what happened, start with the **summary** at the end of the output and the exit code (see [4.2](#42-idempotency-results-and-exit-code)). Then check for:

- `WARNING:` lines. Each failure is shown as a warning when it happens, and again in the summary.
- `token(s) … have no value, so nothing was applied`. Set the listed environment variables or secrets.
- `No configuration found for machine`. The server name matches no `TargetMachineNames`, or the server has none of the `TargetRoles` (the line names its roles; check `WINDSC_ROLES`).

### 12.2 Common problems

| Symptom | Cause / fix |
|---|---|
| `… has N error(s), listed above, so nothing was applied` | The configuration is not valid. Fix the listed entries (see [4.4](#44-validation-before-anything-is-applied)); run `Test-MachineConfiguration.ps1` to check again. |
| `WARNING: Configuration [0]….X: is not a known property and is ignored` | A misspelt property name. It has no effect until the spelling is fixed. |
| `… stopped with an error: …` in the summary | A helper script stopped part-way. The resources it had finished are listed separately. The message names the cause. |
| `Failed to parse JSON configuration file` | A syntax error in the file, for example an unescaped `\` or `"`. Validate with `Get-Content file -Raw \| ConvertFrom-Json`. Token values cannot cause this. |
| `Failed to set … Check the property name and casing.` | The property does not exist at that path. Check its name in `%windir%\System32\inetsrv\config\schema\IIS_schema.xml`, or with `Get-ItemProperty IIS:\Sites\<site> \| fl *`. |
| `IdentityName '…' needs a PasswordKey` | The pool names an account but no password source. Add `PasswordKey`. |
| `no password found for '…'` (app pool) | The environment variable or secret named by the pool's `PasswordKey` does not exist in the process (see [9.4](#94-secret-variables-and-environment-mapping)). |
| `Certificate file not found` | The PFX is not in the certificate folder (`Certificates` next to the scripts, or `-CertificateFolder`). In the pipeline: the file is missing from `certificateFiles`. The certificate is reported as `Failed` and the run continues. |
| `'x.pfx' is not in the certificate files the deployment provides` (build) | Add the file to the pipeline's `certificateFiles` parameter, and upload it as a secure file. |
| A run waits with *This pipeline needs permission to access a resource* | The first use of a secure file must be authorised for the pipeline. Choose *Permit* (or set it in the secure file's *Pipeline permissions*). |
| `No certificate with thumbprint … in Cert:\LocalMachine\My for binding …` | The certificate is not in the store. Import it with `Certificates` in the same block (they run before sites), or check the thumbprint. With `CertificateSubject`, the certificate must also be valid now and have a private key. |
| `… has no private key` (binding) | The certificate was imported without its key, e.g. from a `.cer` file. Import the PFX. |
| `No password found for <file>.pfx` | The environment variable or secret named by the certificate's `PasswordKey` does not exist in the process (see [9.4](#94-secret-variables-and-environment-mapping)). |
| App pool fails to start with a logon failure | Wrong password for the account. |
| Feature installed but not working | A reboot is pending. Check `Get-WindowsFeature` and restart. |

### 12.3 Testing a configuration safely

Run with `-WhatIf` first (see [4.3](#43-whatif-see-what-would-change)), or queue the pipeline with **whatIf** ticked. `-WhatIf` cannot show the individual settings of a resource that does not exist yet, so still test large changes on a disposable VM or a snapshot.

### 12.4 Running the automated tests

The repository includes automated tests for the **scripts**, not for your configuration. Run them after changing any script. They need no IIS and no administrator rights: IIS cmdlets are mocked, and files are only written to a temporary folder.

| Test file | Covers |
|---|---|
| `WinDSC.Validation.Tests.ps1` | The schema and the validation rules: types, required and allowed values, unknown properties, protected folders, duplicates, bindings and pool references. The sample configuration has no issues. |
| `ScriptAnalyzer.Tests.ps1` | Every script parses. The product scripts pass PSScriptAnalyzer with `PSScriptAnalyzerSettings.psd1`. The sample JSON is valid. |
| `Apply-DesiredStateConfiguration.Tests.ps1` | The orchestrator end to end, on folders under the test folder: exit codes, summary, `-WhatIf`, `-ResultPath` and its `Outcome`, blocks targeted by pattern and by role (`-Roles` and `WINDSC_ROLES`), the log file and its hidden token values, running from another folder, tokens resolved in memory and missing tokens, validation errors and warnings, `-SkipValidation`. The order of the resources. |
| `WinDSC.Common.Tests.ps1` (restarts, root web.config) | The restart policy with the restart mocked (report, `-AllowReboot`, `-WhatIf`, pipeline variable), pending-restart detection, and writing settings to a copy of a root `web.config`. |
| `WinDSC.Common.Tests.ps1` (targeting) | Names with wildcards, roles, both, `[`/`]` not treated as wildcards, role lists and `WINDSC_ROLES`. |
| `WinDSC.Common.Tests.ps1` | Secret lookup (environment, SecretManagement), in-memory token resolution, hiding of password and key values. The run log: folder permissions, old logs deleted, token values hidden, the event ID for each outcome and the event source created when missing (the event log is mocked). |
| `Convert-Tokens.Tests.ps1` | Token replacement, `-Values` priority, `-FailOnMissing`, JSON escaping, UTF-8 without BOM. |
| `Ensure-Hosts.Tests.ps1` | Add, update, remove, idempotency and `-WhatIf`, run against a copy of a hosts file. |
| `Ensure-Directory.Tests.ps1` | Folder create and remove (a drive root is refused), attributes, NTFS grant and revoke, inheritance on and off, `RemoveUnlistedPermissions`, unknown accounts, results and `-WhatIf`. Shares, with the SMB cmdlets mocked: explicit access on creation, `RemoveUnlistedAccess`. |
| `Ensure-Server-Features.Tests.ps1` | Install and uninstall with the ServerManager cmdlets mocked; feature files kept unless `RemoveFeatureFiles` is set. |
| `Ensure-Certs.Tests.ps1` | Input validation, private-key file lookup, and a `-WhatIf` run on a throwaway PFX (nothing is imported). |
| `Ensure-AppPool.Tests.ps1`, `Ensure-Website.Tests.ps1` | App pool and site logic, results and `-WhatIf`, with IIS cmdlets mocked: bindings by IP address, `SslFlags`, certificates by thumbprint or subject, `RemoveUnlistedBindings`, virtual directories. |
| `WinDSC.Export.Tests.ps1` | The export, on objects shaped like IIS configuration: defaults left out, bindings, pools and identities, nested applications and virtual directories, and an end-to-end run of `Export-IISConfiguration.ps1` whose output passes the configuration checks, with no passwords in the file or on the console. |

Run them with Windows PowerShell 5.1:

```powershell
# One-time: Pester 5 and PSScriptAnalyzer for the current user
# (Windows ships Pester 3.4, which cannot run these tests)
Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck
Install-Module PSScriptAnalyzer -Scope CurrentUser

.\tests\Invoke-Tests.ps1        # exit code 0 = all passed
```

To lint without running the tests: `Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1`.

**Integration tests** run the real scripts against real IIS, certificates, shares, the hosts file and the event log: a first run, a second run that must change nothing, drift found by `-WhatIf`, an exported site applied again, and removal. They change the server, so they run only on a disposable test server, with `.\tests\Invoke-Tests.ps1 -Integration`. [docs/INTEGRATION_TESTS.md](INTEGRATION_TESTS.md) explains how to set one up.

In the pipeline the tools are downloaded from the PowerShell Gallery on every build. If your build agents have no internet access, pre-install both modules on the agents (or publish them to an internal feed). Then remove the *Get test tools* step and the `-ModulePath` argument.

---

## 13. Known limitations

These were found in a code review of commit `46752c3`. See `docs/CODE_REVIEW.md` for details and suggested fixes.

**Functional**

- NTFS rules for accounts not in the configuration are removed only with `RemoveUnlistedPermissions`, and a listed account keeps rights beyond those listed. Bindings are removed only with `RemoveUnlistedBindings`.
- The scheduled drift check covers one environment, the defaults. Whether a rolling deployment stops after a failed server is not documented by Azure DevOps.
- Names of app pools, sites, applications and virtual directories cannot contain `[` or `]`; validation refuses them.
- A server's roles are set on the server (`WINDSC_ROLES`) or per run (`-Roles`). Azure DevOps environment tags are not read: they only choose which servers a run deploys to, if you add `tags:` to the pipeline's `environment`.
- Without `-MachineName`, the configuration check cannot know which servers a pattern or role covers. It checks for conflicts between blocks with the same name, pattern or role, not between different patterns or for servers with several roles.
- Restarts are handled for Windows features only. The pipeline's restart happens after a fixed delay. It does not wait for the server to come back, so later steps or stages that need the server must wait for it themselves.
- `-WhatIf` cannot show the individual settings of a resource that does not exist yet.
- Every token value of 4 or more characters is shown as `***` in the log file, the event and the report, wherever it appears, including where it is not secret (a folder path from a token, for example).

---

## 14. Security considerations

- **Run with the least exposure you can:** the scripts need local Administrator rights. Restrict who can edit the configuration repository and who can queue the pipeline, because a configuration change is effectively administrator code execution on every target server.
- **Secrets on disk:** tokens are resolved in memory, so the configuration file never holds secrets. The PFX files do: the pipeline's clean-up step deletes them. If you run WinDSC by other means, do the same (see the wrapper in [10.3](#103-alternative-without-azure-devops)). `Convert-Tokens.ps1` does write secrets into the file it resolves.
- **Secrets on the command line:** pass passwords through environment variables or SecretManagement (`PasswordKey`), never as parameters. `-SvcAccountPwd` is deprecated.
- **Secrets in logs:** passwords and the values of properties whose name ends in `password` or `key` (for example machine keys) are shown as `(hidden)`. In the server's log file, the event and the JSON report, the value of every `#{Name}#` token is replaced by `***`; the pipeline log hides secret variables itself. On the console of a run outside a pipeline, token values other than passwords and keys are shown. While a run is in progress its log file holds them too, until the run ends; the log folder is readable only by SYSTEM, Administrators and the account running WinDSC. A run killed part-way leaves them in its log.
- **Private keys** are not exportable unless a certificate sets `"Exportable": true`.
- **Shares** are created with the configured access only, never `Everyone: Read`. Existing shares keep extra access unless `RemoveUnlistedAccess` is set.
- **Folder permissions** are additive by default. For sensitive folders, set `InheritPermissions: false` and `RemoveUnlistedPermissions: true` so the configuration is the whole list of who has access.
- **Destructive operations:** `Absent` directories are deleted recursively. Drive roots, system folders and the WinDSC folder are refused, but any other folder is deleted, with everything in it. Feature files are deleted only with `RemoveFeatureFiles`. Protect these through code review.
- **Hosts file:** host names and IP addresses are checked before they are written, and the file is backed up to `hosts.windsc.bak` before each run that changes it.
- **Validation is not a security boundary:** it catches mistakes, not malice. Anyone who can change the configuration can still make any change the scripts support.
- **Secure files** are downloaded with `DownloadSecureFile@1`, which enforces each file's pipeline authorisation. Authorise only the pipelines that need a certificate.
- **Exports** replace passwords by tokens, but can still hold other sensitive settings. Review them before committing.

---

## Appendix A: Complete example configuration

```json
[
  {
    "TargetMachineNames": ["WEB01", "WEB02"],
    "TimeZone": "AUS Eastern Standard Time",
    "EnabledFeatures": ["Web-Server", "Web-Asp-Net45", "Web-Scripting-Tools", "Web-Http-Tracing", "Web-Windows-Auth"],
    "DisabledFeatures": ["Web-Dir-Browsing"],
    "IISServerAdvancedSettings": [
      {
        "system.web/machineKey/validation": "HMACSHA256",
        "system.web/machineKey/decryption": "AES",
        "system.web/machineKey/validationKey": "#{SubstGlobalMachineKeyValidationKey}#",
        "system.web/machineKey/decryptionKey": "#{SubstGlobalMachineKeyDecryptionKey}#"
      }
    ],
    "Directories": [
      {
        "Path": "D:\\inetpub\\content\\shop",
        "Permissions": [
          { "AccountName": "IIS_IUSRS", "Access": "ReadAndExecute" },
          { "AccountName": "IIS AppPool\\ShopPool", "Access": "Modify" }
        ]
      },
      {
        "Path": "D:\\Exports",
        "Permissions": [ { "AccountName": "#{SvcAccountDomain}#\\#{SvcAccountName}#", "Access": "Modify" } ],
        "Shares": [
          {
            "Name": "Exports",
            "Description": "Shop export drop",
            "Permissions": [
              { "AccountName": "Everyone", "Ensure": "Absent" },
              { "AccountName": "#{SvcAccountDomain}#\\#{SvcAccountName}#", "Access": "Change" }
            ]
          }
        ]
      }
    ],
    "IISAppPools": [
      {
        "Name": "ShopPool",
        "ManagedRuntimeVersion": "v4.0",
        "ManagedPipelineMode": "Integrated",
        "Enable32BitAppOnWin64": false,
        "IdentityName": "#{SvcAccountDomain}#\\#{SvcAccountName}#",
        "PasswordKey": "SvcAccountPwd",
        "AdvancedSettings": {
          "StartMode": "AlwaysRunning",
          "ProcessModel.idleTimeout": "00:00:00",
          "recycling.periodicRestart.time": "00:00:00"
        }
      }
    ],
    "IISWebSites": [
      {
        "SiteName": "Shop",
        "ContentPath": "D:\\inetpub\\content\\shop",
        "AppPool": "ShopPool",
        "Bindings": [ { "Protocol": "http", "Port": 80, "HostHeader": "shop.corp.local" } ],
        "FailedRequestTracing": { "Enabled": true, "LogDirectory": "D:\\inetpub\\logs\\FailedReqLogFiles", "MaxTraceFiles": 50 },
        "AdvancedSettings": {
          "PreloadEnabled": true,
          "logFile.directory": "D:\\inetpub\\logs\\LogFiles",
          "system.webServer/security/authentication/anonymousAuthentication.enabled": true,
          "system.webServer/security/authentication/anonymousAuthentication.userName": "",
          "system.webServer/security/authentication/windowsAuthentication.enabled": false
        },
        "WebApps": [
          { "Name": "api", "ContentPath": "D:\\inetpub\\content\\shop-api", "AppPool": "ShopPool" }
        ]
      }
    ],
    "Hosts": [ { "HostName": "shop.corp.local", "IpAddress": "127.0.0.1" } ],
    "EventLogs": { "Shop": { "LogName": "Application" } },
    "Certificates": [
      {
        "SecureFile": "shop_corp_local.pfx",
        "PasswordKey": "ShopPfxPassword",
        "ManageForAccount": "Computer",
        "ReadAccessAccounts": [ "#{SvcAccountDomain}#\\#{SvcAccountName}#" ]
      }
    ]
  }
]
```

## Appendix B: Resource ordering and dependency rules

| Resource | Depends on | Satisfied because |
|---|---|---|
| IIS settings, pools, sites | `Web-Server`, `Web-Scripting-Tools` features | Features run first (0.5), and each IIS script imports `WebAdministration` again when it starts, so one run is normally enough. If a freshly installed IIS still needs a reboot, run again after restarting. |
| Websites | App pools | Pools (1) run before sites (4). |
| Websites | Content folders and ACLs | Directories (3) run before sites. Sites also create missing content folders and virtual directory folders themselves. |
| App pool identity ACLs (`IIS AppPool\<name>`) on folders and private keys | App pool exists | Pools (1) run before certificates (2) and directories (3). |
| Private-key ACLs | Certificate imported | Same step. |
| HTTPS binding certificate | Certificate imported | Certificates (2) run before sites (4). This holds within a block: put the certificate in the same block as the site, or in an earlier one. |
