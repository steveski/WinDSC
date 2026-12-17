# Windows & IIS Configuration as Code (DSC)

A modular, highly generic, JSON-driven PowerShell Configuration-as-Code suite for managing Windows Server infrastructure and deep IIS web server properties dynamically. 

This repository allows you to define complex Server Features, Directories, Networking (Hosts), Event Logs, Application Pools, Websites, and Nested Web Applications entirely through a single JSON configuration file. It implements idempotency, automatically preventing configuration drift and safely executing across clustered Node environments based on targeting logic.

**Documentation:** the [user guide](docs/USER_GUIDE.md) covers installation, the full configuration reference, secrets, the Azure DevOps pipeline and troubleshooting. The [code review](docs/CODE_REVIEW.md) lists the bugs found and fixed, and the open ideas. Changes are listed in the [changelog](CHANGELOG.md). [Integration tests](docs/INTEGRATION_TESTS.md) explains how to set up a test server and run the tests against real IIS.

## Overview

The engine relies on a main orchestrator script `Apply-DesiredStateConfiguration.ps1` that ingests `MachineConfiguration.json` and evaluates if the current server's hostname matches the target array. If it matches, it delegates provisioning actions down to specialized execution scripts:
- `Ensure-Server-Features.ps1`: Syncs Windows Features/Roles.
- `Ensure-Directory.ps1`: Ensures physical directories exist, apply NTFS ACLs, and configures concurrent SMB Shares.
- `Ensure-AppPool.ps1`: Provisions IIS application pools with support for dynamic schema routing.
- `Ensure-Website.ps1`: Provisions Websites, bindings, trace logging, nested WebApps, and applies advanced IIS configurations including Authentication routing.
- `Ensure-Hosts.ps1`: Syncs custom DNS mappings in the Windows `hosts` file.
- `Ensure-EventLog.ps1`: Creates custom Application Windows Event Sources.
- `Ensure-Certs.ps1`: Installs certificates from PFX files and removes certificates by thumbprint.

Supporting files: `MachineConfiguration.schema.json` and `Test-MachineConfiguration.ps1` check a configuration before it is applied; `Export-IISConfiguration.ps1` writes an existing site as a configuration; `Convert-Tokens.ps1` resolves `#{Name}#` tokens in other files; `tests\` holds the Pester tests.

## Features

- **Generic Schema-Agnostic IIS Property Engine**: Unlike standard IIS management scripts, you are not strictly limited to top-level configured properties. Any key passed in an `AdvancedSettings` dictionary will be automatically passed down to the COM Object.
  - It automatically formats JSON arrays into PowerShell hashtables required for IIS collection lists (like scheduled recycling times).
  - It automatically maps `PascalCase` bindings in the JSON to the strict `camelCase` schema IIS expects.
  - It detects explicit root schema XPath overrides (e.g., `system.webServer/security/authentication/...`) via forward slashes and routes them away from standard Site configuration logic down into `Set-WebConfigurationProperty` dynamically.

---

## Example Usage

Execute the generic orchestrator locally:
```powershell
# Open an Elevated (Administrator) PowerShell prompt
.\Apply-DesiredStateConfiguration.ps1

# See what would change, without changing anything
.\Apply-DesiredStateConfiguration.ps1 -WhatIf
```

Each run keeps a log in `C:\ProgramData\WinDSC\Logs` and writes a summary event to the Application event log (source `WinDSC`). See [Logging](docs/USER_GUIDE.md#121-logging) in the user guide.

Or pass a specific JSON environment file:
```powershell
.\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath ".\Config\ProductionExtranet.json"
```

---

## Exporting Existing Configurations

To bring an existing IIS website under WinDSC, export it as a configuration: the site, its bindings, virtual directories and applications (nested ones too), and their app pools, with only the settings that differ from the IIS defaults. Passwords are replaced by secret names, and the export is checked against the schema:

```powershell
# Open an Elevated PowerShell prompt
.\Export-IISConfiguration.ps1 -SiteName "Site1" -AsJson -OutputFile "C:\ExportedSite.json"
```

Omit the `-AsJson` flag to generate a readable text dump, defaults included, instead. See the user guide, section 11, for what is and is not exported.

---

## Configuration File Schema Specification

The `MachineConfiguration.json` is fundamentally a JSON Array containing configuration objects. The script applies, in order, every object that targets the executing server: by name in `TargetMachineNames`, by role in `TargetRoles`, or both.

*Below is a comprehensive schema definition of all configurable elements available inside a configuration object.*

### `Ensure` (String) Pattern
Throughout the schema, many top-level objects (e.g., AppPools, Websites, Directories, EventLogs, Certificates) and sub-items (like Hosts or Permissions) support an `"Ensure"` property.
- `"Present"` (default) ensures the resource is created or updated to match the desired state.
- `"Absent"` ensures the resource is actively removed from the system. When `"Ensure": "Absent"`, only identifying properties (like `Name` or `Thumbprint`) are typically required.

### `TargetMachineNames` (Array of Strings)
List of hostnames where this configuration block should apply. The wildcards `*` and `?` may be used.
- e.g., `["Server01Prod", "Server02Prod"]`, or `["WEB*"]`

### `TargetRoles` (Array of Strings)
The block applies to servers with at least one of these roles. A server's roles come from `-Roles`, or from its `WINDSC_ROLES` environment variable (e.g. `Web,Api`). A block needs `TargetMachineNames`, `TargetRoles` or both; with both, a server must match both.

### `TimeZone` (String)
Sets the Windows OS Time Zone.
- Must be a valid Windows Time Zone ID (e.g., `"AUS Eastern Standard Time"`, `"Pacific Standard Time"`).

### `EnabledFeatures` / `DisabledFeatures` (Array of Strings)
Manages ServerManager Windows Features/Roles actively.
- Valid values are canonical Windows Feature names (e.g., `"Web-Static-Content"`, `"DHCP"`, `"Web-WebServer"`).
- A change that needs a restart is reported at the end of the run. Add `-AllowReboot` to `Apply-DesiredStateConfiguration.ps1` (or tick `allowReboot` in the pipeline) to restart the server 60 seconds after the run.

### `Hosts` (Array of Objects)
Defines local DNS overrides appended to or removed from `%windir%\system32\drivers\etc\hosts`.
- `"HostName"` (String) - The Hostname (e.g., `"extranet.local.tv"`)
- `"IpAddress"` (String) - The IPv4 Address (e.g., `"127.0.0.1"`)
- `"Ensure"` (String) - `"Present"` (default) to add/update, `"Absent"` to actively rip out of the system `hosts` file.

### `EventLogs` (Object)
Creates custom Windows Event Log Sources primarily used by application backends.
- Key: Custom Source Name (e.g., `"MyCustomAppSource"`)
- Value (Object):
  - `"LogName"` (String) - Defaults to `"Application"` if omitted. The Event Log category.
  - `"Ensure"` (String) - `"Absent"` removes the source.
  - *`EventId` and `Level` are ignored: they belong to log entries, not sources. Validation warns about them.*

### `Directories` (Array of Objects)
Manages standard FileSystem folders, attributes, explicit NTFS Security ACLs, and SMB File Sharing configurations.
- `"Path"` (String) - Local physical path (e.g., `"c:\\BusinessObjects"`). Will be created if it does not exist.
- `"Attributes"` (Object):
  - `"ReadOnly"` (Bool)
  - `"Hidden"` (Bool)
  - `"System"` (Bool)
- `"Permissions"` (Array of Objects) - **NTFS Local File System Security:**
  - `"AccountName"` (String) - Example: `"Administrators"`, `"Domain\User"`, `"IUSR"`.
  - `"Access"` (String) - A standard FileSystemRights Enum. Valid Options:
    - `"FullControl"`
    - `"Modify"`
    - `"ReadAndExecute"`
    - `"ListDirectory"`
    - `"Read"`
    - `"Write"`
  - `"Ensure"` (String) - `"Present"` (default) to grant/update access, `"Absent"` to actively revoke access.
- `"InheritPermissions"` (Bool) - `false` turns off inheritance from the parent folder, keeping the inherited rules as explicit rules; `true` turns it back on. Omit to leave it as it is.
- `"RemoveUnlistedPermissions"` (Bool) - `true` removes explicit NTFS rules for accounts not in `Permissions`. Default false.
- `"Shares"` (Array of Objects) - **SMB File Sharing:**
  - Multiple shares can be hosted over the same directory.
  - `"Name"` (String) - The exposed network share name.
  - `"Description"` (String)
  - *`Type` and `AdministrativeShare` are ignored; validation warns about them.*
  - `"Permissions"` (Array of Objects) - **SMB Share Level Security:**
    - `"AccountName"` (String) - Identity definition.
    - `"Access"` (String) - SMB AccessRight Enum. Valid Options:
      - `"Full"` (or `"FullControl"` - automatically maps down to Full)
      - `"Change"` (Read/Write without ownership)
      - `"Read"` (Read-Only)
      - `"Custom"`
    - `"Ensure"` (String) - `"Present"` (default) to grant/update access, `"Absent"` to actively revoke access.

### `IISAppPools` (Array of Objects)
Dynamically manages discrete AppPools.
- `"Name"` (String) - Application pool name.
- `"ManagedRuntimeVersion"` (String) - Options: `"v4.0"`, `"v2.0"`, `""` (for No Managed Code).
- `"ManagedPipelineMode"` (String) - Options: `"Integrated"`, `"Classic"`.
- `"AdvancedSettings"` (Object/Dictionary) - Dynamic generic property ingestion. Example keys:
  - `"StartMode": "AlwaysRunning"`
  - `"ProcessModel.idleTimeout": "00:00:00"`
  - IIS Collections can be defined explicitly as JSON arrays natively. They cannot be compared with the server, so they are rewritten and reported as a change on every run (validation warns):
    ```json
    "recycling.periodicRestart.schedule": [
        { "value": "02:00:00" },
        { "value": "15:00:00" }
    ]
    ```

### `IISWebSites` (Array of Objects)
Manages Server Websites, their physical boundaries, traffic bindings, trace-logging, and nested application tiers.
- `"SiteName"` (String) - Display name in IIS.
- `"ContentPath"` (String) - Physical host directory mapping.
- `"AppPool"` (String) - Name of an existing or requested AppPool.
- `"FailedRequestTracing"` (Object)
  - `"Enabled"` (Bool)
  - `"LogDirectory"` (String) - Disk location for the trace XMLs.
  - `"MaxTraceFiles"` (Integer) - Maximum rolling trace caps.
- `"Bindings"` (Array of Objects)
  - `"Protocol"` (String) - Options: `"http"`, `"https"`, `"ftp"`.
  - `"Port"` (Integer) - Traffic port limitation length.
  - `"HostHeader"` (String) - DNS Binding request requirement.
  - `"IPAddress"` (String) - `*` (default) or an address of the server.
  - `"SslFlags"`, `"CertificateThumbprint"` or `"CertificateSubject"`, `"CertificateStore"` - https only: SNI and the certificate to bind. See `docs/USER_GUIDE.md` section 6.9.
- `"RemoveUnlistedBindings"` (Bool) - Remove bindings that are not listed. Default false.
- `"VirtualDirectories"` (Array of Objects) - `"Name"`, `"PhysicalPath"`, `"Ensure"`; also allowed on WebApps.
- `"AdvancedSettings"` (Object/Dictionary) - Dynamic Website property integration.
  - Implicit schema redirection automatically maps certain website constants down:
    - `"PhysicalPathCredential"` -> Resolves to `"virtualDirectoryDefaults.physicalPathCredential"`
    - `"PreloadEnabled"` -> Resolves to `"applicationDefaults.preloadEnabled"`
  - Explicit overriding natively unlocks deep WebConfiguration paths dynamically. E.g. Disabling Windows IIS authentication but keeping Anonymous authentication active against the pool identity:
    ```json
    "system.webServer/security/authentication/anonymousAuthentication.enabled": true,
    "system.webServer/security/authentication/anonymousAuthentication.userName": "",
    "system.webServer/security/authentication/windowsAuthentication.enabled": false
    ```
- `"WebApps"` (Array of Objects) - Nested IIS Applications provisioned underneath the parent hierarchy.
  - Takes `"Name"`, `"ContentPath"`, `"AppPool"`, `"AdvancedSettings"`, `"MachineKeys"` and `"VirtualDirectories"`, applied to the `"SiteName/WebAppName"` path. Applications use their site's bindings: `"Bindings"` on an application is ignored, and validation warns.
