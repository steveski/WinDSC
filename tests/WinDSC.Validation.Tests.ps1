# Validation of configurations against MachineConfiguration.schema.json and the extra
# rules (review I4). Pure functions: nothing on the machine is read or changed.

BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    . (Join-Path $root 'WinDSC.Common.ps1')
    . (Join-Path $root 'WinDSC.Validation.ps1')
    $schemaPath = Join-Path $root 'MachineConfiguration.schema.json'

    # Validates a configuration given as JSON text; returns the issues.
    function Get-Issue {
        param ([string]$Json, [string]$MachineName)
        $parsed = $Json | ConvertFrom-Json
        @(Test-WinDSCConfiguration -Configuration $parsed -SchemaPath $schemaPath -MachineName $MachineName)
    }

    # One block for WEB01 with the given JSON members, e.g. '"Hosts": [...]'.
    function Get-BlockIssue {
        param ([string]$Members)
        Get-Issue -Json "[{ `"TargetMachineNames`": [`"WEB01`"], $Members }]"
    }

    function Get-ErrorText { param($Issues) ($Issues | Where-Object Severity -eq 'Error' | ForEach-Object { "$($_.Path): $($_.Message)" }) -join "`n" }
    function Get-WarningText { param($Issues) ($Issues | Where-Object Severity -eq 'Warning' | ForEach-Object { "$($_.Path): $($_.Message)" }) -join "`n" }
}

Describe 'Test-WinDSCConfiguration' {

    It 'finds nothing wrong with the sample configuration' {
        $issues = Get-Issue -Json (Get-Content (Join-Path $root 'MachineConfiguration.json') -Raw)
        ($issues | ForEach-Object { "$($_.Severity) $($_.Path): $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
    }

    It 'accepts a configuration that is a single block rather than an array' {
        Get-Issue -Json '{ "TargetMachineNames": ["WEB01"] }' | Should -BeNullOrEmpty
    }

    It 'reports a missing schema file as an error' {
        $issues = @(Test-WinDSCConfiguration -Configuration @() -SchemaPath (Join-Path $TestDrive 'none.json'))
        $issues[0].Severity | Should -Be 'Error'
        $issues[0].Message | Should -Match 'schema'
    }

    Context 'structure (schema)' {

        It 'requires TargetMachineNames or TargetRoles (review I10)' {
            Get-ErrorText (Get-Issue -Json '[{ "TimeZone": "UTC" }]') | Should -Match "\[0\]: needs TargetMachineNames, TargetRoles or both"
        }

        It 'reports a wrong type with its path' {
            Get-ErrorText (Get-BlockIssue '"IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "Bindings": [ { "Protocol": "http", "Port": "80" } ] } ]') |
                Should -Match ([regex]::Escape('[0].IISWebSites[0].Bindings[0].Port: must be integer, but is string'))
        }

        It 'checks number ranges' {
            Get-ErrorText (Get-BlockIssue '"IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "Bindings": [ { "Protocol": "http", "Port": 70000 } ] } ]') |
                Should -Match '70000 is more than 65535'
        }

        It 'reports a value that is not allowed, and lists the allowed ones' {
            Get-ErrorText (Get-BlockIssue '"IISAppPools": [ { "Name": "P", "ManagedPipelineMode": "Clasic" } ]') |
                Should -Match "'Clasic' is not allowed; use one of: Integrated, Classic"
        }

        It 'matches allowed values without regard to case, as the scripts do' {
            Get-BlockIssue '"IISAppPools": [ { "Name": "P", "Ensure": "absent", "ManagedPipelineMode": "integrated" } ]' | Should -BeNullOrEmpty
        }

        It 'warns about an unknown (misspelt) property, without failing' {
            $issues = Get-BlockIssue '"IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "AppPol": "P" } ]'
            Get-ErrorText $issues | Should -BeNullOrEmpty
            Get-WarningText $issues | Should -Match ([regex]::Escape('[0].IISWebSites[0].AppPol: is not a known property'))
        }

        It 'ignores properties starting with _, so they can hold comments' {
            Get-BlockIssue '"_comment": "web servers", "Hosts": [ { "_note": "x", "HostName": "a", "IpAddress": "10.0.0.1" } ]' | Should -BeNullOrEmpty
        }

        It 'requires ContentPath for a Present site, but not for an Absent one' {
            Get-ErrorText (Get-BlockIssue '"IISWebSites": [ { "SiteName": "S" } ]') | Should -Match "missing the required property 'ContentPath'"
            Get-BlockIssue '"IISWebSites": [ { "SiteName": "S", "Ensure": "Absent" } ]' | Should -BeNullOrEmpty
        }

        It 'requires a Thumbprint to remove a certificate, and SecureFile and PasswordKey to install one' {
            Get-ErrorText (Get-BlockIssue '"Certificates": [ { "Ensure": "Absent", "ManageForAccount": "Computer" } ]') | Should -Match "'Thumbprint'"
            $install = Get-ErrorText (Get-BlockIssue '"Certificates": [ { "ManageForAccount": "Computer" } ]')
            $install | Should -Match "'SecureFile'"
            $install | Should -Match "'PasswordKey'"
        }

        It 'accepts IISServerAdvancedSettings as an object or an array, but not as a string' {
            Get-BlockIssue '"IISServerAdvancedSettings": { "system.web/machineKey/validation": "AES" }' | Should -BeNullOrEmpty
            Get-BlockIssue '"IISServerAdvancedSettings": [ { "system.web/machineKey/validation": "AES" } ]' | Should -BeNullOrEmpty
            Get-ErrorText (Get-BlockIssue '"IISServerAdvancedSettings": "x"') | Should -Match 'IISServerAdvancedSettings'
        }

        It 'does not check allowed values in a string that holds a token' {
            Get-BlockIssue '"Certificates": [ { "SecureFile": "a.pfx", "PasswordKey": "K", "ManageForAccount": "#{CertStore}#" } ]' | Should -BeNullOrEmpty
        }

        It 'only uses keywords the interpreter supports' {
            $supported = @('$schema', '$id', '$ref', 'title', 'description', 'definitions', 'type', 'properties',
                'required', 'additionalProperties', 'patternProperties', 'items', 'enum', 'minItems', 'minimum',
                'maximum', 'minLength', 'pattern', 'anyOf', 'if', 'then', 'else', 'deprecated')
            $unsupported = New-Object System.Collections.Generic.List[string]
            function Find-Keyword {
                param ($Node, [bool]$IsSchema)
                if ($Node -is [array]) { foreach ($item in $Node) { Find-Keyword $item $IsSchema }; return }
                if ($Node -isnot [System.Management.Automation.PSCustomObject]) { return }
                foreach ($property in $Node.PSObject.Properties) {
                    if ($IsSchema -and $supported -notcontains $property.Name) { $unsupported.Add($property.Name) }
                    # Children of these hold names mapped to schemas, not keywords.
                    if ($property.Name -in 'properties', 'patternProperties', 'definitions') {
                        foreach ($child in $property.Value.PSObject.Properties) { Find-Keyword $child.Value $true }
                    } elseif ($property.Name -in 'items', 'additionalProperties', 'anyOf', 'if', 'then', 'else') {
                        Find-Keyword $property.Value $true
                    }
                }
            }
            Find-Keyword (Get-Content $schemaPath -Raw | ConvertFrom-Json) $true
            $unsupported | Should -BeNullOrEmpty
        }
    }

    Context 'rules a schema cannot express' {

        It 'refuses to delete a drive root or a system folder (review V8)' {
            $errors = Get-ErrorText (Get-BlockIssue ('"Directories": [ {{ "Path": "C:\\", "Ensure": "Absent" }}, {{ "Path": "{0}", "Ensure": "Absent" }} ]' -f ($env:ProgramFiles -replace '\\', '\\')))
            $errors | Should -Match 'drive root'
            $errors | Should -Match 'protected folder'
        }

        It 'allows deleting an ordinary folder' {
            Get-BlockIssue '"Directories": [ { "Path": "D:\\Old\\Site", "Ensure": "Absent" } ]' | Should -BeNullOrEmpty
        }

        It 'requires an absolute folder path' {
            Get-ErrorText (Get-BlockIssue '"Directories": [ { "Path": "Sites\\Shop" } ]') | Should -Match 'must be an absolute path'
        }

        It 'checks NTFS rights, inheritance and propagation' {
            $errors = Get-ErrorText (Get-BlockIssue '"Directories": [ { "Path": "D:\\x", "Permissions": [
                { "AccountName": "Users", "Access": "Read, Write" },
                { "AccountName": "Users", "Access": "Reed" },
                { "AccountName": "Users", "Access": "Read", "Inheritance": "Containers" } ] } ]')
            $errors | Should -Not -Match 'Permissions\[0\]'
            $errors | Should -Match "Permissions\[1\].Access: 'Reed' is not valid"
            $errors | Should -Match "Permissions\[2\].Inheritance: 'Containers' is not valid"
        }

        It 'checks IP addresses of hosts entries' {
            $errors = Get-ErrorText (Get-BlockIssue '"Hosts": [ { "HostName": "a", "IpAddress": "10.0.0.256" }, { "HostName": "b", "IpAddress": "::1" } ]')
            $errors | Should -Match "Hosts\[0\].IpAddress: '10.0.0.256' is not a valid"
            $errors | Should -Not -Match 'Hosts\[1\]'
        }

        It 'requires configuration paths in IISServerAdvancedSettings' {
            Get-ErrorText (Get-BlockIssue '"IISServerAdvancedSettings": { "validation": "AES" }') | Should -Match "must be a configuration path"
        }

        It 'reports duplicates in one block as errors, ignoring case' {
            $errors = Get-ErrorText (Get-BlockIssue '"IISAppPools": [ { "Name": "Pool1" }, { "Name": "POOL1" } ], "Hosts": [ { "HostName": "a", "IpAddress": "10.0.0.1" }, { "HostName": "A", "IpAddress": "10.0.0.2" } ]')
            $errors | Should -Match "App pool 'POOL1' is already defined at \[0\].IISAppPools\[0\].Name"
            $errors | Should -Match "Hosts entry 'A' is already defined"
        }

        It 'reports a binding used twice on one site' {
            Get-ErrorText (Get-BlockIssue '"IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "Bindings": [ { "Protocol": "http", "Port": 80 }, { "Protocol": "http", "Port": 80 } ] } ]') |
                Should -Match "Binding 'http :80' is already defined"
        }

        It 'warns about an account identity without a PasswordKey' {
            Get-WarningText (Get-BlockIssue '"IISAppPools": [ { "Name": "P", "IdentityName": "DOMAIN\\svc" } ]') | Should -Match 'no PasswordKey'
            Get-BlockIssue '"IISAppPools": [ { "Name": "P", "IdentityName": "NetworkService" } ]' | Should -BeNullOrEmpty
        }
    }

    Context 'bindings and virtual directories (review I5)' {

        BeforeAll {
            # A block with one site for WEB01, with the given bindings (JSON array text).
            function Get-BindingIssue {
                param ([string]$Bindings, [string]$Extra = '')
                Get-BlockIssue ('"IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "Bindings": ' + $Bindings + $Extra + ' } ]')
            }
        }

        It 'accepts an https binding with a certificate thumbprint copied with spaces' {
            Get-BindingIssue '[ { "Protocol": "https", "Port": 443, "HostHeader": "shop.example.com", "SslFlags": 1, "CertificateThumbprint": "a9 09 50 2d d8 2a e4 14 33 e6 f8 38 86 b0 0d 42 77 a3 2a 7b" } ]' |
                Should -BeNullOrEmpty
        }

        It 'reports a thumbprint that is not 40 hexadecimal digits' {
            Get-ErrorText (Get-BindingIssue '[ { "Protocol": "https", "Port": 443, "CertificateThumbprint": "ABC123" } ]') |
                Should -Match "CertificateThumbprint: 'ABC123' is not a certificate thumbprint"
        }

        It 'reports both a thumbprint and a subject' {
            Get-ErrorText (Get-BindingIssue '[ { "Protocol": "https", "Port": 443, "CertificateSubject": "x", "CertificateThumbprint": "A909502DD82AE41433E6F83886B00D4277A32A7B" } ]') |
                Should -Match 'has both CertificateThumbprint and CertificateSubject'
        }

        It 'warns about an https binding without a certificate' {
            $issues = Get-BindingIssue '[ { "Protocol": "https", "Port": 443 } ]'
            Get-ErrorText $issues | Should -BeNullOrEmpty
            Get-WarningText $issues | Should -Match 'without CertificateThumbprint or CertificateSubject'
        }

        It 'reports https settings on an http binding' {
            $errors = Get-ErrorText (Get-BindingIssue '[ { "Protocol": "http", "Port": 80, "SslFlags": 1, "CertificateSubject": "x" } ]')
            $errors | Should -Match 'Bindings\[0\].SslFlags: only applies to https bindings'
            $errors | Should -Match 'Bindings\[0\].CertificateSubject: only applies to https bindings'
        }

        It 'requires a host name for SNI' {
            Get-ErrorText (Get-BindingIssue '[ { "Protocol": "https", "Port": 443, "SslFlags": 1, "CertificateSubject": "x" } ]') |
                Should -Match 'SNI \(SslFlags 1\) needs a HostHeader'
        }

        It 'checks the IP address of a binding' {
            $errors = Get-ErrorText (Get-BindingIssue '[ { "Protocol": "http", "Port": 80, "IPAddress": "10.0.0.300" }, { "Protocol": "http", "Port": 81, "IPAddress": "[::1]" }, { "Protocol": "http", "Port": 82, "IPAddress": "*" } ]')
            $errors | Should -Match "Bindings\[0\].IPAddress: '10.0.0.300' is not"
            $errors | Should -Not -Match 'Bindings\[1\]'
            $errors | Should -Not -Match 'Bindings\[2\]'
        }

        It 'treats bindings on different IP addresses as different, and * as 0.0.0.0' {
            Get-BindingIssue '[ { "Protocol": "http", "Port": 80, "IPAddress": "10.0.0.1" }, { "Protocol": "http", "Port": 80 } ]' | Should -BeNullOrEmpty
            Get-ErrorText (Get-BindingIssue '[ { "Protocol": "http", "Port": 80, "IPAddress": "0.0.0.0" }, { "Protocol": "http", "Port": 80 } ]') |
                Should -Match 'is already defined'
        }

        It 'requires bindings when RemoveUnlistedBindings is set' {
            Get-ErrorText (Get-BindingIssue '[]' ', "RemoveUnlistedBindings": true') | Should -Match 'RemoveUnlistedBindings: is true but the site has no Bindings'
            Get-BindingIssue '[ { "Protocol": "http", "Port": 80 } ]' ', "RemoveUnlistedBindings": true' | Should -BeNullOrEmpty
        }

        It 'checks virtual directories of sites and applications' {
            $extra = ', "VirtualDirectories": [ { "Name": "img", "PhysicalPath": "images" }, { "Name": "IMG", "PhysicalPath": "C:\\i" }, { "Name": "api", "PhysicalPath": "C:\\x" }, { "Name": "old", "Ensure": "Absent" } ],' +
                ' "WebApps": [ { "Name": "api", "ContentPath": "C:\\a", "VirtualDirectories": [ { "Name": "docs" } ] } ]'
            $errors = Get-ErrorText (Get-BindingIssue '[]' $extra)
            $errors | Should -Match "VirtualDirectories\[0\].PhysicalPath: 'images' must be an absolute path"
            $errors | Should -Match "Virtual directory 'IMG' is already defined"
            $errors | Should -Match "VirtualDirectories\[2\].Name: 'api' is also an application"
            $errors | Should -Match "WebApps\[0\].VirtualDirectories\[0\]: is missing the required property 'PhysicalPath'"
            $errors | Should -Not -Match 'VirtualDirectories\[3\]'
        }
    }

    Context 'security settings (review V5, V7, V11, V12)' {

        It 'accepts Exportable, RemoveFeatureFiles and RemoveUnlistedAccess' {
            Get-BlockIssue ('"RemoveFeatureFiles": true, "DisabledFeatures": ["Telnet-Client"],' +
                ' "Certificates": [ { "SecureFile": "a.pfx", "PasswordKey": "A", "ManageForAccount": "Computer", "Exportable": true } ],' +
                ' "Directories": [ { "Path": "D:\\Data", "Share": { "Name": "Data", "RemoveUnlistedAccess": true, "Permissions": [ { "AccountName": "Administrators", "Access": "Full" } ] } } ]') |
                Should -BeNullOrEmpty
        }

        It 'requires an account with access when RemoveUnlistedAccess is set' {
            $errors = Get-ErrorText (Get-BlockIssue ('"Directories": [ { "Path": "D:\\Data", "Share": { "Name": "A", "RemoveUnlistedAccess": true },' +
                ' "Shares": [ { "Name": "B" }, { "Name": "C", "RemoveUnlistedAccess": true, "Permissions": [ { "AccountName": "Everyone", "Ensure": "Absent" } ] } ] } ]'))
            $errors | Should -Match 'Directories\[0\].Share.RemoveUnlistedAccess: is true but no account is granted access'
            $errors | Should -Match 'Directories\[0\].Shares\[1\].RemoveUnlistedAccess: is true'
            $errors | Should -Not -Match 'Shares\[0\]'
        }

        It 'accepts InheritPermissions and RemoveUnlistedPermissions (review I6)' {
            Get-BlockIssue ('"Directories": [ { "Path": "D:\\Data", "InheritPermissions": false, "RemoveUnlistedPermissions": true,' +
                ' "Permissions": [ { "AccountName": "BUILTIN\\Administrators", "Access": "FullControl" }, { "AccountName": "DOMAIN\\App", "Access": "Modify" } ] } ]') |
                Should -BeNullOrEmpty
        }

        It 'requires an account with a permission when RemoveUnlistedPermissions is set' {
            $errors = Get-ErrorText (Get-BlockIssue ('"Directories": [ { "Path": "D:\\A", "RemoveUnlistedPermissions": true },' +
                ' { "Path": "D:\\B", "RemoveUnlistedPermissions": true, "Permissions": [ { "AccountName": "Everyone", "Ensure": "Absent" } ] },' +
                ' { "Path": "D:\\C", "RemoveUnlistedPermissions": false } ]'))
            $errors | Should -Match 'Directories\[0\].RemoveUnlistedPermissions: is true but no account is granted a permission'
            $errors | Should -Match 'Directories\[1\].RemoveUnlistedPermissions: is true'
            $errors | Should -Not -Match 'Directories\[2\]'
        }

        It 'warns when turning off inheritance and removing unlisted rules would lock out Administrators and SYSTEM' {
            $issues = Get-BlockIssue ('"Directories": [' +
                ' { "Path": "D:\\A", "InheritPermissions": false, "RemoveUnlistedPermissions": true, "Permissions": [ { "AccountName": "DOMAIN\\App", "Access": "Modify" } ] },' +
                ' { "Path": "D:\\B", "InheritPermissions": false, "RemoveUnlistedPermissions": true, "Permissions": [ { "AccountName": "SYSTEM", "Access": "FullControl" } ] },' +
                ' { "Path": "D:\\C", "RemoveUnlistedPermissions": true, "Permissions": [ { "AccountName": "DOMAIN\\App", "Access": "Modify" } ] } ]')
            $warnings = Get-WarningText $issues
            $warnings | Should -Match 'Directories\[0\].RemoveUnlistedPermissions: .*neither Administrators nor SYSTEM'
            $warnings | Should -Not -Match 'Directories\[[12]\]'
            Get-ErrorText $issues | Should -BeNullOrEmpty
        }

        It 'rejects InheritPermissions that is not true or false' {
            Get-ErrorText (Get-BlockIssue '"Directories": [ { "Path": "D:\\A", "InheritPermissions": "no" } ]') |
                Should -Match 'Directories\[0\].InheritPermissions'
        }

        It 'warns about properties that are accepted but ignored' {
            $issues = Get-BlockIssue ('"EventLogs": { "Src": { "LogName": "Application", "EventId": 3000, "Level": "Information" } },' +
                ' "Directories": [ { "Path": "D:\\Data", "Shares": [ { "Name": "Data", "Type": "Folder", "AdministrativeShare": false } ] } ],' +
                ' "IISWebSites": [ { "SiteName": "Shop", "ContentPath": "D:\\Shop", "WebApps": [ { "Name": "api", "ContentPath": "D:\\Api", "Bindings": [] } ] } ]')
            Get-ErrorText $issues | Should -BeNullOrEmpty
            $warnings = Get-WarningText $issues
            $warnings | Should -Match 'EventLogs.Src.EventId: is ignored: event IDs belong to log entries'
            $warnings | Should -Match 'EventLogs.Src.Level: is ignored'
            $warnings | Should -Match 'Shares\[0\].Type: is ignored'
            $warnings | Should -Match 'Shares\[0\].AdministrativeShare: is ignored'
            $warnings | Should -Match "WebApps\[0\].Bindings: is ignored: applications use their site's bindings"
            $warnings | Should -Not -Match 'LogName|ContentPath'
        }

        It 'rejects [ and ] in IIS names' {
            $errors = Get-ErrorText (Get-BlockIssue ('"IISAppPools": [ { "Name": "Pool [1]" } ],' +
                ' "IISWebSites": [ { "SiteName": "Shop [EU]", "ContentPath": "D:\\Shop",' +
                ' "WebApps": [ { "Name": "api[v2]", "ContentPath": "D:\\Api" }, { "Name": "ok", "ContentPath": "D:\\Ok" } ],' +
                ' "VirtualDirectories": [ { "Name": "img]", "PhysicalPath": "D:\\Img" } ] } ]'))
            $errors | Should -Match "IISAppPools\[0\].Name: 'Pool \[1\]' contains \[ or \]"
            $errors | Should -Match 'IISWebSites\[0\].SiteName: .*contains'
            $errors | Should -Match 'WebApps\[0\].Name: .*contains'
            $errors | Should -Match 'VirtualDirectories\[0\].Name: .*contains'
            $errors | Should -Not -Match 'WebApps\[1\]'
        }

        It 'checks host names in Hosts' {
            $errors = Get-ErrorText (Get-BlockIssue '"Hosts": [ { "HostName": "a#b", "IpAddress": "10.0.0.1" }, { "HostName": "ok.local", "IpAddress": "10.0.0.2" } ]')
            $errors | Should -Match "Hosts\[0\].HostName: 'a#b' is not a valid host name"
            $errors | Should -Not -Match 'Hosts\[1\]'
        }
    }

    It 'warns about collection settings, which are reported as a change on every run' {
        $issues = Get-BlockIssue '"IISAppPools": [ { "Name": "P", "AdvancedSettings": { "recycling.periodicRestart.schedule": [ { "value": "02:00:00" } ], "startMode": "AlwaysRunning" } } ],
            "IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "AdvancedSettings": [ { "x.list": [ 1 ] } ],
                "WebApps": [ { "Name": "a", "ContentPath": "C:\\a", "AdvancedSettings": [ { "y.list": [ 1 ] } ] } ] } ]'
        $warnings = Get-WarningText $issues
        $warnings | Should -Match ([regex]::Escape("IISAppPools[0].AdvancedSettings['recycling.periodicRestart.schedule']: is a collection"))
        $warnings | Should -Match ([regex]::Escape("IISWebSites[0].AdvancedSettings[0]['x.list']: is a collection"))
        $warnings | Should -Match ([regex]::Escape("IISWebSites[0].WebApps[0].AdvancedSettings[0]['y.list']: is a collection"))
        $warnings | Should -Not -Match 'startMode'
    }

    Context 'rules across the blocks for one machine' {

        It 'warns when a resource is defined in two blocks for the same machine' {
            $issues = Get-Issue -Json '[
                { "TargetMachineNames": ["WEB01", "WEB02"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["WEB01"], "IISAppPools": [ { "Name": "P" } ] } ]'
            Get-ErrorText $issues | Should -BeNullOrEmpty
            Get-WarningText $issues | Should -Match "App pool 'P' is defined in blocks \[0\], \[1\]"
            @($issues).Count | Should -Be 1
        }

        It 'does not warn when the blocks are for different machines' {
            Get-Issue -Json '[
                { "TargetMachineNames": ["WEB01"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["WEB02"], "IISAppPools": [ { "Name": "P" } ] } ]' | Should -BeNullOrEmpty
        }

        It 'reports a site that uses a pool the configuration removes' {
            $issues = Get-Issue -Json '[
                { "TargetMachineNames": ["WEB01"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["WEB01"], "IISAppPools": [ { "Name": "P", "Ensure": "Absent" } ],
                  "IISWebSites": [ { "SiteName": "S", "ContentPath": "C:\\s", "AppPool": "P" } ] } ]'
            Get-ErrorText $issues | Should -Match "Website 'S' uses app pool 'P', which the configuration removes"
        }

        It 'warns about a pool that is not defined, except DefaultAppPool' {
            $issues = Get-BlockIssue '"IISWebSites": [
                { "SiteName": "S1", "ContentPath": "C:\\s", "AppPool": "Other", "WebApps": [ { "Name": "api", "ContentPath": "C:\\a", "AppPool": "Missing" } ] },
                { "SiteName": "S2", "ContentPath": "C:\\s", "AppPool": "DefaultAppPool" } ]'
            $warnings = Get-WarningText $issues
            $warnings | Should -Match "Website 'S1' uses app pool 'Other'"
            $warnings | Should -Match "Application 'api' uses app pool 'Missing'"
            $warnings | Should -Not -Match 'DefaultAppPool'
        }

        It 'reports the same binding on two sites of one machine' {
            $issues = Get-Issue -Json '[
                { "TargetMachineNames": ["WEB01"], "IISWebSites": [ { "SiteName": "A", "ContentPath": "C:\\a", "Bindings": [ { "Protocol": "http", "Port": 80, "HostHeader": "x" } ] } ] },
                { "TargetMachineNames": ["WEB01"], "IISWebSites": [ { "SiteName": "B", "ContentPath": "C:\\b", "Bindings": [ { "Protocol": "http", "Port": 80, "HostHeader": "X" } ] } ] } ]'
            Get-ErrorText $issues | Should -Match "binding 'http X:80' is also used by website 'A'"
        }

        It 'allows the same port and host name on two sites with different IP addresses' {
            Get-Issue -Json '[
                { "TargetMachineNames": ["WEB01"], "IISWebSites": [ { "SiteName": "A", "ContentPath": "C:\\a", "Bindings": [ { "Protocol": "http", "Port": 80, "HostHeader": "x", "IPAddress": "10.0.0.1" } ] } ] },
                { "TargetMachineNames": ["WEB01"], "IISWebSites": [ { "SiteName": "B", "ContentPath": "C:\\b", "Bindings": [ { "Protocol": "http", "Port": 80, "HostHeader": "x", "IPAddress": "10.0.0.2" } ] } ] } ]' |
                Should -BeNullOrEmpty
        }

        It 'treats a pattern and the names it matches as the same machine (review I10)' {
            $issues = Get-Issue -Json '[
                { "TargetMachineNames": ["WEB*"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["WEB01"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["APP01"], "IISAppPools": [ { "Name": "Q" } ] },
                { "TargetMachineNames": ["APP*"], "IISAppPools": [ { "Name": "Q" } ] } ]'
            $warnings = Get-WarningText $issues
            $warnings | Should -Match "App pool 'P' is defined in blocks \[0\], \[1\]"
            $warnings | Should -Match "App pool 'Q' is defined in blocks \[2\], \[3\]"
        }

        It 'checks blocks for the same role together, and blocks for different roles apart (review I10)' {
            $issues = Get-Issue -Json '[
                { "TargetRoles": ["Web"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetMachineNames": ["*"], "TargetRoles": ["web"], "IISAppPools": [ { "Name": "P" } ] },
                { "TargetRoles": ["Batch"], "IISAppPools": [ { "Name": "R" } ] },
                { "TargetRoles": ["Api"], "IISAppPools": [ { "Name": "R" } ] } ]'
            Get-ErrorText $issues | Should -BeNullOrEmpty
            $warnings = Get-WarningText $issues
            $warnings | Should -Match "App pool 'P' is defined in blocks \[0\], \[1\]"
            $warnings | Should -Not -Match "'R'"
        }

        It 'refuses [ and ] in names, and warns about repeated roles (review I10)' {
            $issues = Get-Issue -Json '[ { "TargetMachineNames": ["WEB0[1-3]"], "TargetRoles": ["Web", "Web"] } ]'
            Get-ErrorText $issues | Should -Match "\[0\].TargetMachineNames\[0\]: 'WEB0\[1-3\]' contains \[ or \]"
            Get-WarningText $issues | Should -Match "\[0\].TargetRoles: 'Web' is listed more than once"
        }

        It 'refuses tokens in targets, and warns on a server about targets that match nothing' {
            $json = '[ { "TargetMachineNames": ["WEB01"] },
                       { "TargetRoles": ["#{Role}#"] },
                       { "TargetMachineNames": ["WEB[02]"] } ]'
            Get-ErrorText (Get-Issue -Json $json) | Should -Match "\[1\].TargetRoles\[0\]: '#\{Role\}#' is a token"

            $issues = Get-Issue -Json $json -MachineName 'WEB01'
            Get-ErrorText $issues | Should -BeNullOrEmpty
            $warnings = Get-WarningText $issues
            $warnings | Should -Match "\[1\].TargetRoles\[0\]: .*so this block applies to no server"
            $warnings | Should -Match "\[2\].TargetMachineNames\[0\]: .*so this block applies to no server"
        }

        It 'with -MachineName and -Roles checks the blocks for that machine and its roles (review I10)' {
            $json = '[ { "TargetMachineNames": ["WEB*"] },
                       { "TargetRoles": ["Api"], "Hosts": [ { "HostName": "a", "IpAddress": "bad" } ] } ]' | ConvertFrom-Json
            @(Test-WinDSCConfiguration -Configuration $json -SchemaPath $schemaPath -MachineName 'WEB01' -Roles 'Web') | Should -BeNullOrEmpty
            Get-ErrorText @(Test-WinDSCConfiguration -Configuration $json -SchemaPath $schemaPath -MachineName 'WEB01' -Roles 'Web,Api') |
                Should -Match "\[1\].Hosts\[0\].IpAddress"
        }

        It 'with -MachineName checks only that machine''s blocks' {
            $json = '[ { "TargetMachineNames": ["WEB01"] }, { "TargetMachineNames": ["WEB02"], "Hosts": [ { "HostName": "a", "IpAddress": "bad" } ] } ]'
            Get-Issue -Json $json -MachineName 'WEB01' | Should -BeNullOrEmpty
            Get-ErrorText (Get-Issue -Json $json -MachineName 'WEB02') | Should -Match "\[1\].Hosts\[0\].IpAddress"
        }
    }
}

Describe 'Test-WinDSCCertificateFileList (review V6)' {

    BeforeAll {
        $config = '[
            { "TargetMachineNames": ["WEB01"], "Certificates": [
                { "SecureFile": "a.pfx", "PasswordKey": "A", "ManageForAccount": "Computer" },
                { "Thumbprint": "X", "Ensure": "Absent", "ManageForAccount": "Computer" } ] },
            { "TargetMachineNames": ["WEB02"], "Certificates": [ { "SecureFile": "b.pfx", "PasswordKey": "B", "ManageForAccount": "Computer" } ] } ]' | ConvertFrom-Json
    }

    It 'reports an installed certificate file that the deployment does not provide' {
        $issues = @(Test-WinDSCCertificateFileList -Configuration $config -FileName @('a.pfx'))
        $issues.Count | Should -Be 1
        $issues[0].Path | Should -Be '[1].Certificates[0].SecureFile'
        $issues[0].Message | Should -Match "'b.pfx' is not in the certificate files the deployment provides \(a.pfx\)"
    }

    It 'accepts a complete list, and ignores certificates being removed' {
        Test-WinDSCCertificateFileList -Configuration $config -FileName @('a.pfx', 'b.pfx') | Should -BeNullOrEmpty
    }

    It 'treats an empty list (from an empty pipeline parameter) as no files' {
        @(Test-WinDSCCertificateFileList -Configuration $config -FileName @('')).Count | Should -Be 2
    }

    It 'checks only one machine with -MachineName' {
        Test-WinDSCCertificateFileList -Configuration $config -FileName @('a.pfx') -MachineName 'WEB01' | Should -BeNullOrEmpty
    }

    It 'checks the blocks for a machine''s roles with -Roles (review I10)' {
        $byRole = '[ { "TargetRoles": ["Web"], "Certificates": [ { "SecureFile": "w.pfx", "PasswordKey": "W", "ManageForAccount": "Computer" } ] } ]' | ConvertFrom-Json
        @(Test-WinDSCCertificateFileList -Configuration $byRole -FileName @() -MachineName 'WEB01').Count | Should -Be 0
        @(Test-WinDSCCertificateFileList -Configuration $byRole -FileName @() -MachineName 'WEB01' -Roles 'Web').Count | Should -Be 1
    }
}

Describe 'Test-WinDSCProtectedPath (review V8)' {

    It 'protects <path>' -TestCases @(
        @{ Path = 'C:\' }
        @{ Path = 'C:' }
        @{ Path = 'C:Sites' }
        @{ Path = 'Sites\Old' }
        @{ Path = '\Sites' }
        @{ Path = '\\server\share' }
        @{ Path = $env:SystemRoot }
        @{ Path = (Join-Path $env:SystemRoot 'Temp\x') }
        @{ Path = $env:ProgramFiles }
        @{ Path = $env:ProgramData }
        @{ Path = (Join-Path $env:SystemDrive 'Users') }
        @{ Path = $env:USERPROFILE }
        @{ Path = "$env:ProgramFiles\" }
    ) {
        Test-WinDSCProtectedPath -Path $Path | Should -Not -BeNullOrEmpty
    }

    It 'protects the folder that holds the WinDSC scripts' {
        Test-WinDSCProtectedPath -Path $root | Should -Not -BeNullOrEmpty
    }

    It 'protects a folder that contains a protected folder' {
        # The parent of the scripts folder is neither a drive root nor a system folder.
        $parent = Split-Path $root -Parent
        Test-WinDSCProtectedPath -Path $parent | Should -Match 'contains the protected folder'
    }

    It 'allows <path>' -TestCases @(
        @{ Path = 'D:\Sites\Old' }
        @{ Path = (Join-Path $env:ProgramFiles 'MyApp\Cache') }
        @{ Path = '\\server\share\folder' }
        @{ Path = (Join-Path $env:USERPROFILE 'old-folder') }
    ) {
        Test-WinDSCProtectedPath -Path $Path | Should -BeNullOrEmpty
    }
}
