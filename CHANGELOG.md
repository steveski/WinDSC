# Changelog

All notable changes to WinDSC. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Review item numbers (B = bug, V = vulnerability, I = improvement) refer to [docs/CODE_REVIEW.md](docs/CODE_REVIEW.md).

## [Unreleased]

The changes from the code review, December 2026 (commits `d3b5fa2` to the present).

### Upgrading: what behaves differently

- **Configurations are validated before anything is applied.** An error in this machine's blocks stops the run with exit code 1 and changes nothing. Check a file with `Test-MachineConfiguration.ps1`. `-SkipValidation` turns the check off.
- **Tokens are resolved in memory.** `#{Name}#` values come from environment variables or SecretManagement. A token without a value stops the run before anything is applied. The configuration file is never rewritten.
- **Service accounts are set per app pool** with `IdentityName` and `PasswordKey`. `-SvcAccount` and `-SvcAccountPwd` still work but are deprecated. Pass passwords through environment variables, never on the command line.
- **The exit code is 1 when any resource fails.** Other resources are still applied, and a summary lists every change and failure.
- **New shares give access only as configured.** Windows' default *Everyone: Read* is no longer granted. Existing shares keep extra access unless `RemoveUnlistedAccess` is set.
- **Private keys are not exportable** unless a certificate sets `"Exportable": true`.
- **Feature files are deleted** for `DisabledFeatures` only with `"RemoveFeatureFiles": true`.
- **App pool runtime settings** (`ManagedRuntimeVersion`, `ManagedPipelineMode`, `Enable32BitAppOnWin64`) are changed only when configured. Before, omitting them reset the pool.
- **Unchanged settings are not written again**, so a second run reports *Unchanged*.
- **Pipeline:**
  - It deploys only for runs of `main`, WhatIf runs included: a run executes its branch's scripts as Administrator with the pipeline's secrets. Other branches get the tests and the configuration check.
  - It deploys to one server at a time by default (`maxParallel`).
  - A nightly scheduled WhatIf run reports drift.
  - Certificates are downloaded with `DownloadSecureFile@1`, so each secure file must be authorised for the pipeline and listed in `certificateFiles`.
- **Ignored properties are reported.** `EventId` and `Level` on event sources, `Type` and `AdministrativeShare` on shares, and `Bindings` on applications now produce validation warnings. Remove them.
- **Some names and paths are refused.** IIS names containing `[` or `]`, relative folder paths, and deleting drive roots, system folders or the WinDSC folder are refused.
- **Every run leaves a log file and an event on the server.** The orchestrator writes a transcript to `C:\ProgramData\WinDSC\Logs` (deleted after 30 days) and a summary event to the Application log, source `WinDSC`, which it creates on the first run. Turn them off with `-NoTranscript` and `-NoEventLog`.
- **Pipeline variables that are not defined** (passed as the literal text `$(Name)`) count as missing: a token using one stops the run before anything is applied.
- **Collections in `AdvancedSettings`** (such as `recycling.periodicRestart.schedule`) produce a validation warning: they are rewritten and reported as a change on every run, so a drift check always shows them. The sample no longer uses one.
- **A restart with `-AllowReboot` comes at least 15 seconds after the run**, so its log, report and event are complete first.
- **A block may target roles instead of names** (`TargetRoles`), so `TargetMachineNames` is no longer required; a block needs one of them. `TargetMachineNames` entries with `*` or `?` are now wildcards, and `[` or `]` are refused.
- **The `-ResultPath` report** is written also when nothing was applied, has new fields `Outcome`, `Message` and `TranscriptPath`, and shows the values of `#{Name}#` tokens as `***`.

### Added

- `-WhatIf` on every script, a per-resource summary, and a JSON report with `-ResultPath` (I1).
- JSON schema (`MachineConfiguration.schema.json`) with editor completion in VS Code, and `Test-MachineConfiguration.ps1` (I4).
- SecretManagement support, per-pool identities and the built-in identities `ApplicationPoolIdentity`, `NetworkService`, `LocalService` and `LocalSystem` (I3).
- HTTPS bindings:
  - `IPAddress` and `SslFlags` (SNI);
  - the certificate by `CertificateThumbprint` or by `CertificateSubject`, which picks up renewals;
  - `RemoveUnlistedBindings`;
  - virtual directories on sites and applications (I5).
- Export that can be applied again: `Export-IISConfiguration.ps1 -AsJson` writes a valid configuration, with passwords replaced by tokens (B25).
- Restart handling:
  - results carry `RestartNeeded`;
  - `-AllowReboot` and `-RebootDelaySeconds`, and the pipeline parameter `allowReboot`;
  - a restart already pending is reported at the start (I7).
- Folder permissions: `InheritPermissions` and `RemoveUnlistedPermissions`; accounts may be given as SIDs (I6).
- Pipeline:
  - a tests stage (Pester and PSScriptAnalyzer) and a configuration check;
  - the parameters `whatIf`, `allowReboot`, `certificateFiles`, `configurationFile` and `maxParallel`;
  - the nightly drift check (I8, I9).
- A Pester test suite and PSScriptAnalyzer rules; `tests\Invoke-Tests.ps1` runs them (I8).
- Run records on each server (I11):
  - a log file per run, in a folder only administrators can read, with `-LogFolder` and `-LogRetentionDays`;
  - a summary event: 1000 applied, 1001 drift found by a WhatIf run, 1002 a resource failed, 1003 nothing applied, 1004 no configuration for the server;
  - in the pipeline, each server's report in the run's artifact `WinDSC reports`.
- An unexpected error now ends the run with its report, event and log, and exit code 1.
- Machine targeting (I10):
  - wildcards in `TargetMachineNames` (`WEB*`, `WEB0?`);
  - `TargetRoles`, with the server's roles from `-Roles` or the `WINDSC_ROLES` environment variable;
  - `Test-MachineConfiguration.ps1 -Roles`;
  - the run's roles shown and in the report (`Roles`).
- Integration tests against a real server: `tests\Invoke-Tests.ps1 -Integration`, set up as in `docs/INTEGRATION_TESTS.md` (I8).
- The hosts file is backed up to `hosts.windsc.bak`, and a root `web.config` to `web.config.windsc.bak`, before they are changed.
- Server-wide settings are also written to the 32-bit root `web.config` (B22).

### Fixed

- `Ensure-Directory.ps1` failed to load, which stopped every configuration with `Directories` (B1).
- The pipeline could not run: missing files, variable syntax, invalid keys, and certificate passwords replaced by literal text (B2–B6, B24).
- App pools, websites, certificates, folders and the hosts file: B7–B15 and B27–B33. Highlights:
  - a single hosts entry was ignored;
  - clearing one folder attribute cleared all of them;
  - hidden folders failed on later runs;
  - private key files were left behind;
  - non-ASCII text in the configuration was mangled;
  - pools could get an empty identity;
  - `"Path": "C:"` with `Ensure: Absent` could delete the current folder;
  - a folder removed with `Ensure: Absent` left its listed shares behind;
  - a site or application without `AppPool` was reported as changed on every run;
  - `[` and `]` in a folder path were wildcards: an `Absent` folder could delete a look-alike folder;
  - changing the IP of a host name moved the other names on its line too;
  - a certificate thumbprint to remove, pasted from the certificate dialog, matched nothing;
  - private key `Accounts` given without a domain (`Users`, `NETWORK SERVICE`) were granted again on every run;
  - a Windows feature waiting for a restart was installed again on every run;
  - a restart that could not be scheduled left a report and event saying the run succeeded.

### Security

- Passwords are no longer written to logs (V1) or passed on the command line (V2). Resolved configurations are not left on servers (V3), and the sample has no literal password (V4).
- Secure files are downloaded with their pipeline authorisation enforced (V6).
- Token values are shown as `***` in the server's log file, its events and the report (I11), and so is the deprecated `-SvcAccountPwd`.
- The run warns when its existing log folder can be read, or is owned, by anyone other than SYSTEM, Administrators and the account running it.
- The pipeline deploys only from `main`, WhatIf runs included (see *Upgrading*).
- Share defaults (V7), protected folders (V8), export redaction (V10), host-name checks (V11) and feature-file removal (V12): see *Upgrading* above.

## Before the review (February to July 2026, up to `46752c3`)

The first version:

- a JSON-driven orchestrator;
- scripts for Windows features, folders with NTFS permissions and SMB shares, app pools, websites with nested applications and advanced settings, failed request tracing, machine keys, the hosts file, event sources, the time zone and certificates;
- `Ensure` (`Present`/`Absent`) on each item;
- token substitution with `Convert-Tokens.ps1`;
- an IIS export script;
- an Azure DevOps pipeline.
