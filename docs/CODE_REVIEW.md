# WinDSC — Code Review: Bugs, Vulnerabilities and Improvements

Reviewed: commit `46752c3` (`main`), 14 December 2026. All 14 tracked files were read in full. Every script was run through the PowerShell 5.1 parser, and the sample JSON was parsed. Items marked **(verified)** were reproduced on Windows PowerShell 5.1. The others come from reading the code.

Severity: **Critical**: broken or unsafe now · **High**: wrong result or significant exposure in normal use · **Medium**: wrong result in specific cases · **Low**: robustness or quality.

---

## 1. Bugs

### Critical

| # | Location | Issue | Fix |
|---|---|---|---|
| B1 | `Ensure-Directory.ps1:136, 195, 208` | ✅ **Fixed.** **Parse error (verified).** In `"…for $acc: $_"`, PowerShell reads `$acc:` as a scope-qualified variable, so the whole script fails to load. Any configuration that includes `Directories` (the sample does) stops the run at step 1, before app pools, sites, hosts, event logs and certificates. | Use `"${acc}: $_"` in all three places. |
| B2 | `Apply-DesiredStateConfiguration.yml:44-47` | `Convert-Tokens.ps1` is **not copied** into the artifact, but the Deploy stage runs `$(workingDirectory)/Convert-Tokens.ps1`. | ✅ **Fixed.** Add `Copy-Item …/Convert-Tokens.ps1`, or copy `*.ps1`. |
| B3 | `Apply-DesiredStateConfiguration.yml:59` | `- workingDirectory: '…'` is not valid syntax in a variables **list**, which accepts only `name`/`value`, `group` or `template`. The pipeline fails validation. | ✅ **Fixed.** `- name: workingDirectory` / `value: '$(Pipeline.Workspace)/$(Build.DefinitionName)'`. |
| B4 | `Apply-DesiredStateConfiguration.yml:65` | `conditions: succeeded()` is not a valid key on a deployment job; the key is `condition`. | ✅ **Fixed.** Rename it, or remove it, since `succeeded()` is the default. |
| B5 | `Apply-DesiredStateConfiguration.yml:131-135` + `Ensure-Certs.ps1:56` | **Certificate passwords never reach the apply step.** The logging command emits the literal text `$(TheApp_Dev)` as the new value **(verified)**. Logging commands are not macro-expanded, and secret variables are never auto-exported to later steps' environments. The apply step has no `env:` mapping for it either. Result: `Failed to resolve password variable` and every certificate is skipped. If the group variable is non-secret, this setvariable call *replaces* it with the literal text. | ✅ **Fixed.** Delete the setvariable call. Map each password on the apply step: `env: { TheApp_Dev: $(TheApp_Dev) }`. Or better, pass passwords explicitly (see I3). |
| B6 | `Apply-DesiredStateConfiguration.yml:101-112` | `Absent` certificate entries have no `SecureFile`. The download loop still runs for them with `namePattern=` (empty), takes the **first secure file in the project**, and writes it to `Join-Path Certificates ''` (the folder itself), which fails. With `$ErrorActionPreference = 'Stop'`, the sample configuration breaks this step. | ✅ **Fixed.** `if ($cert.Ensure -eq 'Absent' -or -not $cert.SecureFile) { continue }`. |

### High

| # | Location | Issue | Fix |
|---|---|---|---|
| B7 | `Ensure-AppPool.ps1:54-70` | ✅ **Fixed.** Basic properties are compared with `-ne` against values that may be missing. If `ManagedRuntimeVersion` is omitted, it is set to `$null`, which turns the pool into **No Managed Code** without warning. If `Enable32BitAppOnWin64` is omitted (it is in no example), it is rewritten on every run. `ManagedPipelineMode` behaves the same way. | Only compare and set a property when `$Config.PSObject.Properties[...]` exists. |
| B8 | `Ensure-Website.ps1:124-132` | ✅ **Fixed.** When a site is created, `$protocol` is calculated but **never used**. `New-Website` always creates an `http` binding, so a site whose first binding is `https:443` gets `http:443`. The bindings loop then adds `https:443`, leaving two bindings on one port. | Create the site with `-Port` and then add the bindings explicitly, or use `New-Website … -Ssl` when the protocol is `https`. |
| B9 | `Ensure-Certs.ps1:52-53` | ✅ **Fixed.** `Resolve-Path` on a missing file throws. With the inherited `Stop` preference, that **ends the whole run**. The friendly `Test-Path` check on line 63 can never be reached. | Run `Test-Path` before `Resolve-Path`, or use `Join-Path $PSScriptRoot …` without resolving. |
| B10 | `Ensure-Certs.ps1:146-174` | ✅ **Fixed.** The `Accounts` block runs for **every** certificate, even when `Accounts` is absent. It throws unless the key is a CNG RSA key under the hard-coded `C:\ProgramData\Microsoft\Crypto\Keys`. On Windows PowerShell 5.1, `X509Certificate2` usually imports PFXs into a CAPI CSP (`RSACryptoServiceProvider` has no `.Key`), and ECDSA certificates have no RSA key at all. Both cases throw, the `catch` turns it into `Write-Error`, and the run ends after the certificate was actually installed. The `ReadAccessAccounts` block (110-144) fails on the same CAPI keys, but only with a warning. | Wrap it in `if ($cert.Accounts)`. Resolve the key file for both CAPI (`$rsa.CspKeyContainerInfo.UniqueKeyContainerName` → `RSA\MachineKeys`) and CNG. Use `$env:ProgramData`. Merge the two ACL paths into one. |
| B11 | `Ensure-Directory.ps1:93-96` | ✅ **Fixed.** **(verified)** For `Absent`, `$acc` goes into a regex without escaping. `Domain\OldUser` throws `Unrecognized escape sequence \O`, which ends the run (this is the sample configuration). | `[regex]::Escape($acc)`, or compare `.Split('\')[-1]`. |
| B12 | `Ensure-Directory.ps1:55, 66, 77` | ✅ **Fixed.** **(verified)** `-band (-not [FileAttributes]::X)` evaluates to `-band $false`, which is `0`, so clearing *one* attribute tries to clear **all** of them. | Use `-band -bnot [FileAttributes]::X`. |
| B13 | Pipeline + `Convert-Tokens.ps1` | Secret tokens resolve only when they are mapped in `env:`. `SubstGlobalMachineKey*` (used by the sample) and any future secret tokens are not mapped. They stay as `#{…}#`, the step only warns, and IIS is then given the literal text as a machine key (also a warning). The run reports success. | ✅ **Fixed.** Add a `-FailOnMissing` switch to Convert-Tokens and use it in the pipeline. Map every secret. |
| B14 | `Ensure-Hosts.ps1:86` | ✅ **Fixed.** For `Present` without `IpAddress` where the host already exists, `$lineIp -ne $null` is true, so the line is rewritten **without an IP** (`\tsite1.local`), which corrupts the hosts file. | Check that `IpAddress` exists (and is a valid IP) before processing. |
| B15 | `Ensure-AppPool.ps1:115-121` | ✅ **Fixed.** Configuration-path keys split only at the last `.`, and `[@name='pool']` is attached to the *last* path element. `…/add/processModel.idleTimeout` becomes `processModel[@name='Pool']`, which matches nothing. The site version was fixed in `46752c3`, but this one was not. | Use the same split logic as `Ensure-Website.ps1`, and put the predicate on the `add` element. |
| B27 | `Ensure-Directory.ps1:47` | ✅ **Fixed.** **(verified)** `Get-Item` without `-Force` cannot see hidden items. Once a folder was set to `Hidden: true`, every later run failed with *Could not find item*, which ended the run. Found while testing the B12 fix. | Use `Get-Item -Force`. |
| B28 | `Ensure-Hosts.ps1:39` | ✅ **Fixed.** **(verified)** A `Hosts` list with exactly **one** entry was silently ignored. Assigning the `if/else` result unrolled the one-element array into a single `PSCustomObject`, which has no `.Count` in Windows PowerShell 5.1, so `$hostsArray.Count -gt 0` was false. Found by the new Pester tests. | `$hostsArray = @($Config.Hosts …)`. |
| B29 | `Ensure-Certs.ps1` (PFX load) | ✅ **Fixed.** **(verified)** Every run loaded the PFX with `PersistKeySet` just to read its thumbprint, which wrote a new private key file each time. For a certificate that was already installed, nothing used that key and it was never deleted, so every run left one more orphaned key file in `MachineKeys`/`Crypto\Keys`. Found while adding `-WhatIf`. | First load without `PersistKeySet` (the key is deleted on `Reset()`), and load with `PersistKeySet` only to install. |
| B30 | `Ensure-AppPool.ps1:151` | ✅ **Fixed.** With no `IdentityName` and no `-SvcAccount`, `$null -eq $null` was true, so every pool was given an **empty** `SpecificUser` identity. Found while adding `-WhatIf`. | Require `-SvcAccount` to be set. |
| B31 | `Apply-DesiredStateConfiguration.ps1` (JSON read), `Convert-Tokens.ps1` | ✅ **Fixed.** `Get-Content -Raw` without `-Encoding` reads a file that has no byte order mark in the ANSI code page under Windows PowerShell 5.1, so non-ASCII text in a UTF-8 configuration (a name such as `Zoë`, a non-English path) was mangled before it was applied. Found with I3. | Read with `-Encoding UTF8` / `[IO.File]::ReadAllText`. |
| B32 | `WinDSC.Common.ps1` (`Test-WinDSCProtectedPath`) | ✅ **Fixed.** A drive-relative or relative path (`C:`, `C:Sites`, `Sites\Old`) was resolved against the current folder before it was checked, so `Ensure: Absent` with `"Path": "C:"` deleted the folder the run started from, unless that folder happened to be protected. Validation rejects such paths, but not with `-SkipValidation`. The unit test passed only when run from the repository folder. Found with I6. | Refuse paths that are not absolute. |
| B33 | `Ensure-Directory.ps1` (grant) | ✅ **Fixed.** A `Present` permission for an account that does not exist threw from `AddAccessRule`, which stopped the folder's remaining permissions and its shares. Found with I6. | Report the account as a failure and carry on. |

### Medium

| # | Location | Issue |
|---|---|---|
| B16 | All scripts | ✅ **Fixed** (with I1). Helpers are called as `.\Ensure-*.ps1`, and certificates are read from `.\Certificates`. Running the script from any other folder fails. Use `& (Join-Path $PSScriptRoot 'Ensure-…ps1')`. |
| B17 | `Apply-DesiredStateConfiguration.ps1` | ✅ **Fixed** (with I1: one policy, every failure is recorded per resource and the run continues; exit code 1 if anything failed). Exit status does not reflect the result. Per-resource failures are warnings, so the pipeline step is green even when nothing was applied. Some failures end the run (B9–B11, time zone, event log), while near-identical ones only warn. Error handling is inconsistent. |
| B18 | `Ensure-Website.ps1:189-219` | ✅ **Fixed** (with I5): `"RemoveUnlistedBindings": true` on a site removes bindings that are not in the configuration; by default they are still only listed with `-Verbose`. An empty list never removes anything. Binding reconciliation does the comparison work, but removal is not enabled. Readme claims that extra bindings are removed. *Partly addressed:* bindings that are not in the configuration are now reported with `-Verbose`, but still not removed. |
| B19 | `Ensure-Website.ps1:100, 102` | ✅ **Fixed**, except documentation. Machine keys are now written with `-PSPath IIS:\ -Location <site or site/app>`, like `AdvancedSettings`, and their values are never shown. Still open: `MachineKeys` is undocumented and overlaps with `AdvancedSettings`. |
| B20 | `Ensure-Directory.ps1:131-142` | ✅ **Fixed** (with I1). `AddAccessRule` + `Set-Acl` run on every apply, so `$aclChanged` is always true. `Set-Acl` also re-writes the owner and can fail with *"The security identifier is not allowed to be the owner"*. Compare the existing rules first, and write with `(Get-Item $path).SetAccessControl($acl)` only when something actually changed. |
| B21 | `Ensure-AppPool.ps1:137-141` | ✅ **Fixed** (the single account with I3). The identity and password are rewritten on **every** run, even when nothing changed. A configuration change to `processModel` can recycle the pool. Only one service account is supported per run. |
| B22 | `Ensure-Website.ps1:56` | ✅ **Fixed.** The settings are also written to the other bitness's root `web.config` (`Get-WinDSCOtherRootWebConfigPath`), as XML: compared first, backed up to `web.config.windsc.bak`, saved once. Paths with `[@...]` conditions, collections and encrypted sections are reported as failures for that file. Global settings are written to `MACHINE/WEBROOT`, which is the root `web.config` for the **bitness of the running PowerShell** only (Framework64). Pools with `enable32BitAppOnWin64` read `Framework\v4.0.30319\Config\web.config` and do not get the machine key. |
| B23 | `Convert-Tokens.ps1:84` | ✅ **Fixed.** The orchestrator now resolves tokens in memory, after parsing (I3), so values need no escaping. `Convert-Tokens.ps1` JSON-escapes values in `.json` files and writes UTF-8 without a BOM. Values are inserted without JSON escaping, so a `\` or `"` in a secret corrupts the JSON. Values are written back as UTF-8 with a BOM, which is fine for `ConvertFrom-Json` but surprises other tools. |
| B24 | Pipeline `:45` and `:50` | ✅ **Fixed.** The artifact is published on every branch with `PublishPipelineArtifact@1`. The Deploy stage runs for `main`, or for a WhatIf run of any branch, and downloads the artifact of the same run (`buildType: current`, with `download: none` to stop the automatic download). The unused `DevOpsProjectname` and misspelt `buildDefinitionNmaeToDeploy` variables are gone. The artifact is published only on `main`, but Deploy always runs, so a run from any other branch fails at download. `DownloadPipelineArtifact` with `buildType: specific` + empty `definition` is fragile. For the same run, use `buildType: 'current'` (deployment jobs also auto-download). Check `PublishPipelineArtifact@2`: the published task version is `@1`. |
| B25 | `Export-IISConfiguration.ps1` | ✅ **Fixed.** `-AsJson` writes a configuration array that passes the schema and the configuration checks (the script runs them and warns). Bindings are in the `Protocol`/`Port`/`HostHeader`/`IPAddress`/`SslFlags`/`CertificateThumbprint` form, applications are exported at every depth with their virtual directories, attributes at their default are left out, pool identities become `IdentityName`/`PasswordKey`, and what cannot be exported is named in warnings. Found on the way: `PreloadEnabled` in an application's `AdvancedSettings` was rewritten to `applicationDefaults.preloadEnabled`, which applications do not have; it is now set on the application. The output does not round-trip. Bindings are written as `BindingInformation`, only first-level applications are included, virtual directories are missed, and every default and read-only attribute is dumped. |
| B26 | Orchestrator ordering | ✅ **Fixed** (with I5): the order is now app pools, certificates, directories, sites, hosts, event logs. A test reads the order from the script. Directories run before app pools, so ACLs for `IIS AppPool\<pool>` fail on a first build. Certificates run after sites, so a certificate binding (if added) could not be satisfied in one pass. |

### Low

- ~~`Readme.md` and the orchestrator's help text name the old `Apply-IISConfiguration.ps1`.~~ Corrected (the help text with B2, the Readme with I12). ~~`Ensure-AppPool.ps1` refers to a `AdvancancedSettings` typo that is not handled.~~ Gone with I1. ~~The variable name `buildDefinitionNmaeToDeploy` is misspelled.~~ Removed with B24.
- ~~`Ensure-Certs.ps1` has no comment-based help.~~ Added with I1. (The missing `finally` and the commented-out dead code were fixed with B10.)
- `Ensure-Server-Features.ps1` does not handle `RestartNeeded`. *Done with I7.*
- `IIS:\…` paths use `-Path`, not `-LiteralPath`, so site or pool names containing `[` `]` break. *Validation now refuses such names in pools, sites, applications and virtual directories; changing the IIS calls could not be tested without an elevated session.*
- ~~`.gitignore` is the Visual Studio template. It does not exclude `*.pfx`, `Certificates/` or `*.resolved.json`.~~ Replaced with I12.
- ~~`EventId` and `Level` in the event log configuration are accepted and ignored.~~
- ~~`Type` and `AdministrativeShare` on shares are ignored.~~ Both are still accepted, but marked `deprecated` in the schema, so validation warns about them (and about `Bindings` on applications).
- ~~The sample web app reuses the site's name (`Site1`) and has `Bindings` that are ignored.~~ Renamed `WebApp1`; the bindings and the ignored properties are gone from the sample.

---

## 2. Vulnerabilities

| # | Severity | Location | Issue | Recommendation |
|---|---|---|---|---|
| V1 | **Critical** | `Ensure-AppPool.ps1:139` | ✅ **Fixed.** `Write-Host "… $SvcAccount - $SvcAccountPwd …"` **prints the service account password** to the console, transcripts and the pipeline log. ADO masking applies only to exact matches of registered secrets, so this leaks for manual runs and other orchestrators, and in ADO whenever the value is transformed. | Remove the password from the message. |
| V2 | High | Pipeline `:150-152`, orchestrator params | ✅ **Fixed.** The password is passed **on the command line** as `[string]`. It is visible to any process on the host (`Win32_Process.CommandLine`) and recorded by command-line auditing (event 4688 / Sysmon 1). The PowerShell@2 wrapper also expands it: `$`, `` ` `` and `"` alter or break it. | Pass the password through the step's `env:` and read it from `$env:` inside the script, or use a `[pscredential]`/`SecureString`. |
| V3 | High | Pipeline Deploy stage | ✅ **Fixed**, and with I3 the configuration on the server no longer holds secrets at all. The **token-resolved `MachineConfiguration.json`** (machine keys, anonymous-user passwords) stays in `$(Pipeline.Workspace)` on every server after the run. Only `Certificates\` is cleaned up. | Delete it in the `always()` clean-up step, or resolve it into a temporary file with a restricted ACL. |
| V4 | High | `MachineConfiguration.json:119` | ✅ **Fixed** (the secret-scanning check is still to do). A literal password (`"SuperSecret123!"`) is committed in the sample. Even as an example, it teaches people to put real passwords there, and it stays in git history. | Replace it with `#{AnonUserPassword}#`. Add a secret-scanning check (e.g. gitleaks) to CI. |
| V5 | Medium | `Ensure-Certs.ps1:84` | ✅ **Fixed.** Private keys are imported without `Exportable` unless the certificate sets `"Exportable": true`. Certificates already in the store keep their flag. Private keys are imported with `X509KeyStorageFlags::Exportable`, so anyone with admin or key-read rights can export them. | Leave out `Exportable` by default and make it an opt-in setting per certificate. |
| V6 | Medium | Pipeline `:92-124` | ✅ **Fixed.** The pipeline uses one `DownloadSecureFile@1` task per file in a new `certificateFiles` parameter (an `each` loop), and passes `-CertificateFolder $(Agent.TempDirectory)`. The build checks that every installed `SecureFile` is in the list (`Test-MachineConfiguration.ps1 -CertificateFile`). The OAuth token is no longer used. Secure files are fetched through the REST API with `System.AccessToken`. This bypasses the secure file **pipeline authorisation** that `DownloadSecureFile@1` enforces, so any pipeline running as the project build identity can read any PFX the identity can see. | Use `DownloadSecureFile@1`, one task per certificate (you can generate them with a template `each` loop over a parameter). |
| V7 | Medium | `Ensure-Directory.ps1:176` | ✅ **Fixed.** New shares are created with `-FullAccess`/`-ChangeAccess`/`-ReadAccess` from `Permissions` (Administrators only if none), so Everyone gets nothing. `"RemoveUnlistedAccess": true` removes access that is not listed on existing shares; by default it is kept. `New-SmbShare` without `-FullAccess/-ChangeAccess/-ReadAccess` grants **Everyone: Read**. Configured permissions are only *added* to that. | Create shares with explicit access, and revoke `Everyone` unless it is listed. |
| V8 | Medium | `Ensure-Directory.ps1:30-34` | ✅ **Fixed** with I4: drive and share roots, the Windows folder and everything in it, Program Files, ProgramData, Users, the user profile, the WinDSC folder and any folder containing one of them are refused, both by the validation and by `Ensure-Directory.ps1` itself. Other folders are still deleted without a quarantine. `Ensure: Absent` runs `Remove-Item -Recurse -Force` on any path, including a token that resolved badly or a typo such as `C:\` or `C:\Windows`. | Refuse drive roots and system folders, require an extra `"Force": true`, or move the folder to a quarantine location. |
| V9 | Medium | Model-wide | Whoever can change the JSON (or a variable group) gets **administrator code execution on every target**, through IIS properties, ACLs, hosts entries and feature removal. There are no `-WhatIf`, no approvals in the YAML and no schema validation. *Partly addressed: `-WhatIf` (I1), and validation against a schema in the build and before every run (I4). Approvals and branch protection are still to set up.* | Branch protection plus required reviewers on the config. ADO *Environment* approvals and checks. JSON Schema validation in the build stage. A plan/what-if mode (I1). *Partly addressed: `-WhatIf` and the pipeline's `whatIf` parameter now exist (I1), so a change can be previewed before it is applied.* |
| V10 | Low | `Export-IISConfiguration.ps1` | ✅ **Fixed.** Values whose name ends in `password` are replaced by `#{Token}#` placeholders named after their place, and listed. With `-OutputFile`, nothing is written to the console. The round-trip (B25) is done too. Exports every attribute, which can include decrypted `processModel.password` and virtual-directory credentials, and writes them to the console and a plain file. | Remove attributes named `password` and mark the output as sensitive. |
| V11 | Low | `Ensure-Hosts.ps1` | ✅ **Fixed.** `Ensure-Hosts.ps1` refuses invalid host names (the IP was already checked), and copies the file to `hosts.windsc.bak` before the first change of a run. Validation checks host names too. Hosts entries are written without validating IP or host name, and the file is not backed up. A bad value can redirect traffic. | Validate with `[ipaddress]::TryParse` and a host name regex, and keep a `hosts.bak`. |
| V12 | Low | `Ensure-Server-Features.ps1:60` | ✅ **Fixed.** `-Remove` is used only when the block sets `"RemoveFeatureFiles": true`. `Uninstall-WindowsFeature -Remove` deletes the payload, which turns a reversible configuration choice into a permanent one. | Make `-Remove` opt-in. |

---

## 3. Improvement opportunities

Ordered by value for effort.

### I1. Plan / WhatIf mode and a result summary
✅ **Done.** Every script supports `-WhatIf` (the orchestrator passes it on) and reports one result per resource (`Unchanged`/`Changed`/`Failed`) through `WinDSC.Common.ps1`. The orchestrator prints a summary, can write it as JSON (`-ResultPath`), and exits 1 if anything failed. Properties are compared before they are set, so a second run reports `Unchanged`. The pipeline has a `whatIf` parameter. This also fixed B16, B17, B20, B21 and most of B19, and turned up B29 and B30.

Original proposal: add `[CmdletBinding(SupportsShouldProcess)]` to every script and wrap each change in `$PSCmdlet.ShouldProcess()`. Count *changed / unchanged / failed* for each resource, print a summary table, and `exit 1` if anything failed. This gives a safe "plan" (`-WhatIf`), a meaningful pipeline status, and drift reporting from scheduled runs.

### I2. Turn the scripts into a module with a resource interface
Combine the `Ensure-*.ps1` files into a `WinDSC` module where each resource has `Test-` and `Set-` functions. This removes four copies of `Convert-ToHashtable` and three copies of the advanced-settings loop in `Ensure-Website.ps1`. It also gives one shared implementation of the configuration-path key split (which would have prevented B15), path handling based on `$PSScriptRoot` (B16), and one error-handling policy (B17).

*Partly done with I1:* `WinDSC.Common.ps1` now holds the single copy of `Convert-ToHashtable`, the configuration-path split, compare-then-set for IIS properties, and the result/error policy. The site and application advanced-settings loops share one function.

*Deferred (December 2026):* the scripts stay as scripts. The pipeline runs them from the artifact it downloads to the agent's working folder on each server, which needs no installation, and the helpers they share are loaded from `$PSScriptRoot`. Revisit if WinDSC is to be published as a module or used from other tools.

### I3. Proper secrets handling
✅ **Done.** Each app pool has its own `IdentityName` and `PasswordKey` (built-in identities need no password). `PasswordKey` and `#{Name}#` tokens are read from an environment variable, or from SecretManagement (`Get-Secret`). The orchestrator resolves tokens in memory, only in this machine's blocks, and exits 1 before applying anything if one has no value. The pipeline no longer runs `Convert-Tokens.ps1`. `-SvcAccount`/`-SvcAccountPwd` are kept, deprecated, for older configurations. Values of properties named `*password*` or `*key` are hidden in messages.

Original proposal:
- Remove `-SvcAccount`/`-SvcAccountPwd`. Make `IdentityName` + `PasswordKey` a **per-pool** setting resolved from the environment or the PowerShell **SecretManagement** module. This supports more than one service account and keeps secrets off the command line.
- Write the resolved configuration to memory only: resolve tokens in the orchestrator after `ConvertFrom-Json`, on each string value, which also fixes JSON escaping (B23), instead of rewriting the file.
- Fail on unresolved tokens.

### I4. JSON Schema and validation
✅ **Done.** `MachineConfiguration.schema.json` describes the file; `.vscode\settings.json` links it to configuration files, so VS Code gives completion and error marks. Windows PowerShell 5.1 has no `Test-Json`, so `WinDSC.Validation.ps1` reads the schema with a small interpreter (only the keywords the schema uses; a test fails if an unsupported one is added) and adds rules a schema cannot express: NTFS rights, IP addresses, absolute paths, protected folders (V8), duplicates, the same binding on two sites, sites using removed or undefined pools. The orchestrator validates this machine's blocks after resolving tokens and stops on errors; `Test-MachineConfiguration.ps1` checks a whole file, and runs in the build stage. Unknown properties are warnings, not errors, so existing files with extra keys still run.

One change from the proposal: the same machine in several blocks is not an error, because applying several blocks to one machine is a documented feature (baseline + role). Instead, a resource defined in more than one of those blocks gives a warning.

Original proposal:
Publish `MachineConfiguration.schema.json` and reference it with `"$schema"` so editors such as VS Code give autocompletion. Validate it in the build stage (`Test-Json -Schema` in PS 7 on the build agent). Also check before applying: duplicate machine names across blocks, sites pointing to pools that are not defined, and `Absent` entries without identifiers.

### I5. Complete the IIS model
✅ **Mostly done.** Bindings are identified by protocol, IP address, port and host name, and take `IPAddress`, `SslFlags` and, for `https`, `CertificateThumbprint` or `CertificateSubject` (the valid certificate with a private key that expires last, so renewals are picked up) and `CertificateStore`. Certificates run before sites (B26). `RemoveUnlistedBindings` removes bindings not in the configuration (B18). Sites and applications take `VirtualDirectories`. Validation checks the new properties. App-pool `IdentityType` was done with I3, and per-site `system.webServer` sections already work as `AdvancedSettings` configuration paths. The export (B25) now writes this format.

Original proposal:
- HTTPS bindings with `CertificateThumbprint`/`CertificateSubject`, `SslFlags` (SNI), and `IPAddress`. Process certificates **before** sites.
- Optional strict mode for bindings (`"RemoveUnlisted": true`) that uses the existing dead code.
- Virtual directories, per-site `system.webServer` sections (rewrite, headers, `requestFiltering`), and app-pool-level `IdentityType` (`ApplicationPoolIdentity`, `NetworkService`).
- Make the export round-trip: write bindings as `Protocol/Port/HostHeader` and write only attributes that differ from the schema defaults.

### I6. Declarative ACLs
✅ **Done.** Folders take `InheritPermissions` (`false` turns inheritance off, keeping the inherited rules as explicit ones, written on its own first; `true` turns it back on) and `RemoveUnlistedPermissions` (removes explicit rules, matched by SID, for accounts not in `Permissions`). Nothing is removed if no account is granted a permission or a listed account cannot be resolved; validation reports the first as an error and warns when inheritance is off and neither Administrators nor SYSTEM is listed. Rules were already compared before writing (B20). A listed account's extra rights are kept. This also found B32 and B33.

Support `"Purge": true` or `"Exact": true` on a folder's `Permissions`, so explicit rules not listed are removed, along with an option to disable inheritance. Compare before writing so `Set-Acl` runs only when something changed.

### I7. Reboots and ordering
✅ **Done.** Results carry `RestartNeeded`; features set it. The orchestrator shows it in the summary and the `-ResultPath` report, sets the pipeline variable `WinDSCRestartNeeded`, and with `-AllowReboot` restarts after `-RebootDelaySeconds` (pipeline parameter `allowReboot`). A restart pending before the run is reported at the start. The order was already features, server settings, app pools, certificates, directories, sites, hosts, event logs (B26); no dependency graph was needed.

Collect `RestartNeeded` from feature changes, report it, and optionally reboot (`-AllowReboot`) or set a pipeline variable. Reorder: Features → Certificates → App pools → Directories → Sites → the rest. Alternatively, build a small dependency graph.

### I8. Testing and CI
✅ **Done.** Integration tests are in `tests\Integration`, run with `tests\Invoke-Tests.ps1 -Integration` on a disposable server (`docs/INTEGRATION_TESTS.md`): create, second run unchanged, drift with `-WhatIf`, export applied again, removal. They have **not been run yet**: no test server was available. Writing them found that a folder removed with `Absent` left its listed shares behind; fixed. `tests\` holds a Pester 5 suite of 80 tests plus PSScriptAnalyzer checks, run by `tests\Invoke-Tests.ps1` and by the build stage of the pipeline. It found B28 on its first run. Reintroducing B1 or B12 makes the suite fail.

- **PSScriptAnalyzer** in the build stage. It would have caught B1 at once.
- **Pester** unit tests with mocked `WebAdministration` and `SmbShare` cmdlets for key parsing, binding diffing and hosts-file rewriting. Pure-function tests need no IIS.
- Integration tests on a disposable Windows Server agent: apply the sample configuration twice, and assert *zero changes* on the second run (an idempotency test).

### I9. Pipeline hardening
✅ **Done.** `maxParallel` is a parameter, default one server at a time. A nightly `schedules:` run on `main` is a WhatIf drift check (or corrects drift with the variable `WinDSCScheduledApply=true`); a WhatIf run that finds differences ends *succeeded with issues*. `configurationFile` chooses the configuration, so each environment can have its own file. Approvals and exclusive locks are environment settings, documented in the user guide (9.3). Also: `Ensure-Directory.ps1` refuses relative paths even with `-SkipValidation`.

- ~~Fix B2–B6 and B24.~~ Done.
- Use `DownloadSecureFile@1` (V6), environment approvals and checks, and `maxParallel` below 100% for production, so a bad configuration does not hit every server at once.
- Clean up the resolved JSON (V3).
- Add a `schedules:` trigger to the pipeline for regular drift correction.
- Keep each environment's JSON in a `Config\` folder and choose it by parameter.

### I10. Machine targeting
✅ **Done.** `TargetMachineNames` entries may use the wildcards `*` and `?` (not regular expressions: they are easy to get wrong, and `[`/`]` are refused). New `TargetRoles`: a server's roles come from `-Roles` or the `WINDSC_ROLES` environment variable (process, else machine). A block needs one or both; with both, both must match. One function (`Test-WinDSCBlockTarget`) decides for the orchestrator, the validation and the certificate list check. Azure DevOps environment tags are not used: the agent does not pass them to the job.

Allow matching by wildcard or regex (`WEB*`), by ADO environment tag, or by a `Roles` property with a separate `Machines → Roles` map. Lists of individual names grow hard to maintain once you have more than a few servers.

### I11. Observability
✅ **Done.** Each run writes a transcript to `C:\ProgramData\WinDSC\Logs` (a new folder readable only by SYSTEM, Administrators and the running account; logs deleted after `-LogRetentionDays`, default 30) and a summary event to the Application log, source `WinDSC`, IDs 1000–1004 by outcome. The `-ResultPath` report is written on every exit, including the early ones, with `Outcome` and `Message`. The pipeline attaches each server's report to the artifact `WinDSC reports`. Token values are replaced by `***` in all three. All exits go through one function, and a `trap` routes unexpected errors through it as well.

Use `Start-Transcript` to a fixed folder (`C:\ProgramData\WinDSC\Logs`), write a summary event to the Windows Event Log (the event log support already exists), and optionally write a JSON run report as a pipeline artifact. *The JSON report exists now (`-ResultPath`, I1); publishing it as an artifact, the transcript and the event-log entry are still to do.*

### I12. Documentation and repository hygiene
✅ **Mostly done.** The Readme names the right script, lists every script and links to the user guide, the review and the new `CHANGELOG.md`. `.gitignore` is a short WinDSC one: certificates and keys, `*.resolved.json`, test results, editor files. Left to the owner: a LICENSE (the choice of license is theirs) and version tags.

Correct the script name in `Readme.md` and point it to `docs/USER_GUIDE.md`. Add a `CHANGELOG`, version tags and a LICENSE. Replace the Visual Studio `.gitignore` with a PowerShell-specific one that excludes certificates and resolved configuration files.

---

## 4. Suggested fix order

1. ~~**V1, B1**~~ — done.
2. ~~**B2–B6, B13, V2, V3**~~ — done.
3. ~~**B7–B12, B14, B15** (and B27)~~ — done.
4. ~~**I8 (ScriptAnalyzer + Pester)**~~ — done (integration tests: step 16).
5. ~~**I1**~~ — done (with B16, B17, B19–B21, B29, B30).
6. ~~**I3**~~ — done (with B23, B31, V4).
7. ~~**I4**~~ — done (with V8).
8. ~~**I5**~~ — done (with B18, B26, and B25 for the export).
9. ~~**V5, V6, V7, V10, V11, V12**~~ — done. Only V9 (approvals and branch protection, outside the code) remains of the V items. ~~B25 (export round-trip)~~ — done.
10. ~~**B22, B24, I7**~~ — done.
11. ~~**I6**~~ — done (with B32, B33).
12. ~~**I9**~~ — done.
13. ~~**Low findings, I12**~~ — done, except a LICENSE and version tags.
14. ~~**I11**~~ — done.
15. ~~**I10**~~ — done.
16. ~~**I8 integration tests**~~ — written; run them on a test server (`docs/INTEGRATION_TESTS.md`). Left: a LICENSE and version tags. I2 is deferred (see I2).
17. ~~**Second review**~~ — done (section 5).

---

## 5. Second review (December 2026)

A fresh review of the whole repository after I2–I12, looking for new bugs, inconsistencies between scripts, documentation and schema, and leftovers. Every finding below is fixed, with a unit test where one can run without a server, unless marked otherwise.

### Resources

| # | Finding | Status |
|---|---|---|
| R1 | A site or application without `AppPool` was compared with an empty pool: reported `Changed` on every run, and could clear the pool. | Fixed: without `AppPool`, a new site or application gets IIS's default, and an existing one keeps its pool. |
| R2 | `Ensure-Directory` passed the folder path to `Test-Path`, `Remove-Item`, `Get-Item` and `Get-Acl` as a wildcard path. `[` and `]` matched other folders: an `Absent` folder `D:\App[1]` could delete `D:\App1`. | Fixed: `-LiteralPath`. |
| R3 | Changing a host name's IP rewrote its whole line, moving the other names on it; a name on several lines was duplicated. | Fixed: the name leaves the old line (which keeps its other names and comment), and one line with the configured IP is left. |
| R4 | A thumbprint to remove was not cleaned like one to install: pasted from the certificate dialog (invisible mark, spaces, lower case) it matched nothing, silently. | Fixed: cleaned with `ConvertTo-WinDSCThumbprint`; a value that is not 40 hexadecimal digits is `Failed`. |
| R5 | Private key `Accounts` without a domain (`NETWORK SERVICE`) never matched their rule (`NT AUTHORITY\NETWORK SERVICE`), so they were granted again, and reported `Changed`, on every run. | Fixed: matched with or without the domain, and rights from several rules are combined. |
| R6 | A feature in `InstallPending` (or `UninstallPending`) state was installed (or uninstalled) again on every run until the restart. | Fixed: reported `Unchanged` with *restart needed to finish*. |
| R7 | The export writes the root application's own settings as the site's `applicationDefaults.*`, which every application inherits. | Documented as a limitation (User Guide section 11): a configuration has no other place for them. |

### Orchestrator and validation

| # | Finding | Status |
|---|---|---|
| C1 | Secrets in the log: the deprecated `-SvcAccountPwd` was not hidden; an existing log folder kept whatever permissions it had; with `-AllowReboot` and a short delay, the server could restart before the log was redacted. | Fixed: the password is hidden like token values; a warning names anyone else who can read or owns the folder; the restart comes at least 15 seconds after the run. |
| C2 | The report and the event were written before the restart was scheduled: a restart that failed left them saying *Succeeded*, with exit code 1. | Fixed: the restart is scheduled first; a failure makes the run `Failed`, with the reason in the report. |
| C3 | A target that can never match (`[`/`]` in a name, a `#{Token}#` in a target) was only checked for the machine's own blocks; on other servers they silently found no configuration. | Fixed: tokens in targets are errors; on a server, such targets in other blocks are warnings that name the block. |
| C4 | `-Help` listed only some causes of exit code 1. | Fixed. |
| C5 | An undefined Azure DevOps variable reaches the script as the text `$(Name)`, which became the token's value or the password. | Fixed: such a value counts as missing. |

### Pipeline and documentation

| # | Finding | Status |
|---|---|---|
| D1 | **Security.** The Deploy stage ran WhatIf runs from any branch. A run executes its branch's scripts as Administrator on every server with the pipeline's secrets, and a branch's code need not respect `-WhatIf`. | Fixed: deploys only from `main`. The User Guide adds a Branch control check per environment. **Behaviour change.** |
| D2 | The integration test checked `.PrivateKey`, which is null for CNG keys. | Fixed: `.HasPrivateKey`. |
| D3 | Collections in `AdvancedSettings` (the sample's `recycling.periodicRestart.schedule`) cannot be compared, so every run, and every nightly drift check, reported them as changed. | Validation warning; removed from the sample and examples; documented. Comparing collections is left for later. |
| D4–D12 | Stale or wrong statements: a broken anchor in `INTEGRATION_TESTS.md`; the time zone "stops the run"; the OAuth token requirement; `.gitignore` and PFX files; schedules and per-environment files; the exit-code table; an error message; application bindings in the Readme; the commit the guide applies to. | Fixed. |

The integration tests now also exercise R4 (the `Absent` certificate uses a pasted-style thumbprint) and R5 (`NETWORK SERVICE` without a domain, checked by the second run), and remove the HTTP.sys certificate binding at the end. They have not been run yet: run them on a test server (`docs/INTEGRATION_TESTS.md`).
