# Tests for WinDSC.Export.ps1 and Export-IISConfiguration.ps1 (review B25).
# IIS is not needed: configuration elements are plain objects with the members the
# export reads (Attributes, ChildElements, ElementTagName, Collection), and the IIS:\
# provider calls are mocked.

BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $repoRoot 'WinDSC.Common.ps1')
    . (Join-Path $repoRoot 'WinDSC.Export.ps1')
    . (Join-Path $repoRoot 'WinDSC.Validation.ps1')
    $schemaPath = Join-Path $repoRoot 'MachineConfiguration.schema.json'

    # An element: -Set attributes are set at this element, -Default ones are inherited
    # from the default value.
    function New-FakeElement {
        param (
            [string]$Tag,
            [System.Collections.IDictionary]$Set = @{},
            [System.Collections.IDictionary]$Default = @{},
            [object[]]$Children = @(),
            [object[]]$Collection = $null
        )
        $attributes = @()
        foreach ($key in $Set.Keys) { $attributes += [pscustomobject]@{ Name = $key; Value = $Set[$key]; IsInheritedFromDefaultValue = $false; Schema = $null } }
        foreach ($key in $Default.Keys) { $attributes += [pscustomobject]@{ Name = $key; Value = $Default[$key]; IsInheritedFromDefaultValue = $true; Schema = $null } }
        [pscustomobject]@{ ElementTagName = $Tag; Attributes = $attributes; ChildElements = $Children; Collection = $Collection }
    }

    function New-FakeBinding ([string]$Protocol, [string]$Information, [System.Collections.IDictionary]$Extra = @{}) {
        $set = [ordered]@{ protocol = $Protocol; bindingInformation = $Information }
        foreach ($key in $Extra.Keys) { $set[$key] = $Extra[$key] }
        New-FakeElement -Tag 'binding' -Set $set
    }

    function New-FakeDirectory ([string]$Path, [string]$PhysicalPath, [System.Collections.IDictionary]$Extra = @{}) {
        $set = [ordered]@{ path = $Path; physicalPath = $PhysicalPath }
        foreach ($key in $Extra.Keys) { $set[$key] = $Extra[$key] }
        New-FakeElement -Tag 'virtualDirectory' -Set $set -Default ([ordered]@{ logonMethod = 'ClearText' })
    }

    # Site1: three bindings (one net.tcp), tracing, a root virtual directory with a
    # connect-as user, /images, and applications /api (with /docs) and /api/v2, listed
    # child first.
    function New-FakeSite {
        $bindings = New-FakeElement -Tag 'bindings' -Collection @(
            (New-FakeBinding 'http' '*:80:site1.local'),
            (New-FakeBinding 'https' '10.0.0.5:443:site1.local' ([ordered]@{ sslFlags = 'Sni'; certificateHash = '0123456789abcdef0123456789abcdef01234567'; certificateStoreName = 'WebHosting' })),
            (New-FakeBinding 'net.tcp' '808:*')
        )
        $limits = New-FakeElement -Tag 'limits' -Set ([ordered]@{ maxBandwidth = 1000 }) -Default ([ordered]@{ connectionTimeout = [TimeSpan]'00:02:00' })
        $customFields = New-FakeElement -Tag 'customFields' -Collection @()
        $logFile = New-FakeElement -Tag 'logFile' -Set ([ordered]@{ directory = 'E:\logs' }) -Default ([ordered]@{ logFormat = 'W3C' }) -Children @($customFields)
        $tracing = New-FakeElement -Tag 'traceFailedRequestsLogging' -Set ([ordered]@{ enabled = $true; maxLogFiles = 50 }) -Default ([ordered]@{ directory = '%SystemDrive%\inetpub\logs\FailedReqLogFiles' })

        $rootApp = New-FakeElement -Tag 'application' -Set ([ordered]@{ path = '/'; applicationPool = 'Pool1'; preloadEnabled = $true }) -Collection @(
            (New-FakeDirectory '/' 'C:\inetpub\site1' ([ordered]@{ userName = 'DOM\content'; password = 'vdir-secret' })),
            (New-FakeDirectory '/images' 'D:\images')
        )
        $apiV2 = New-FakeElement -Tag 'application' -Set ([ordered]@{ path = '/api/v2'; applicationPool = 'Pool2' }) -Default ([ordered]@{ preloadEnabled = $false }) -Collection @(
            (New-FakeDirectory '/' 'C:\inetpub\site1\api\v2')
        )
        $api = New-FakeElement -Tag 'application' -Set ([ordered]@{ path = '/api'; applicationPool = 'Pool2'; enabledProtocols = 'http,net.pipe' }) -Collection @(
            (New-FakeDirectory '/' 'C:\inetpub\site1\api'),
            (New-FakeDirectory '/docs' 'D:\docs' ([ordered]@{ userName = 'DOM\docs' }))
        )

        New-FakeElement -Tag 'site' -Set ([ordered]@{ name = 'Site1'; id = 2 }) -Default ([ordered]@{ serverAutoStart = $true }) `
            -Children @($bindings, $limits, $logFile, $tracing) -Collection @($rootApp, $apiV2, $api)
    }

    function New-FakePool ([string]$Name, [System.Collections.IDictionary]$ProcessModel, [string]$Pipeline = 'Integrated') {
        $schedule = New-FakeElement -Tag 'schedule' -Collection @(
            (New-FakeElement -Tag 'add' -Set ([ordered]@{ value = [TimeSpan]'02:00:00' })),
            (New-FakeElement -Tag 'add' -Set ([ordered]@{ value = [TimeSpan]'15:00:00' }))
        )
        $periodicRestart = New-FakeElement -Tag 'periodicRestart' -Default ([ordered]@{ time = [TimeSpan]'1.05:00:00' }) -Children @($schedule)
        $recycling = New-FakeElement -Tag 'recycling' -Children @($periodicRestart)
        $processModelSet = [ordered]@{ idleTimeout = [TimeSpan]'00:25:00' }
        foreach ($key in $ProcessModel.Keys) { $processModelSet[$key] = $ProcessModel[$key] }
        $processModelElement = New-FakeElement -Tag 'processModel' -Set $processModelSet -Default ([ordered]@{ maxProcesses = 1 })
        New-FakeElement -Tag 'add' -Set ([ordered]@{ name = $Name; managedPipelineMode = $Pipeline; startMode = 'AlwaysRunning' }) `
            -Default ([ordered]@{ managedRuntimeVersion = 'v4.0'; enable32BitAppOnWin64 = $false; queueLength = 1000 }) `
            -Children @($processModelElement, $recycling)
    }
}

Describe 'Get-WinDSCExportSetting' {

    It 'exports changed attributes of the element and its children as dotted names, without defaults' {
        $pool = New-FakePool 'Pool1' ([ordered]@{ identityType = 'ApplicationPoolIdentity' })
        $settings = Get-WinDSCExportSetting -Element $pool
        $settings['startMode'] | Should -Be 'AlwaysRunning'
        $settings['processModel.idleTimeout'] | Should -Be '00:25:00'
        $settings.Contains('queueLength') | Should -BeFalse
        $settings.Contains('processModel.maxProcesses') | Should -BeFalse
        $settings.Contains('recycling.periodicRestart.time') | Should -BeFalse
    }

    It 'exports a child list as an array of items' {
        $settings = Get-WinDSCExportSetting -Element (New-FakePool 'Pool1' @{})
        $schedule = @($settings['recycling.periodicRestart.schedule'])
        $schedule.Count | Should -Be 2
        $schedule[0]['value'] | Should -Be '02:00:00'
        $schedule[1]['value'] | Should -Be '15:00:00'
    }

    It 'includes defaults with -IncludeDefaults, with days in time spans' {
        $settings = Get-WinDSCExportSetting -Element (New-FakePool 'Pool1' @{}) -IncludeDefaults
        $settings['queueLength'] | Should -Be 1000
        $settings['recycling.periodicRestart.time'] | Should -Be '1.05:00:00'
    }

    It 'leaves out excluded names and everything under them' {
        $settings = Get-WinDSCExportSetting -Element (New-FakePool 'Pool1' @{}) -Exclude @('name', 'recycling')
        $settings.Contains('name') | Should -BeFalse
        @($settings.Keys | Where-Object { $_ -like 'recycling*' }).Count | Should -Be 0
        $settings['startMode'] | Should -Be 'AlwaysRunning'
    }

    It 'treats an attribute set to its schema default as default' {
        $attribute = [pscustomobject]@{ Name = 'startMode'; Value = 'OnDemand'; IsInheritedFromDefaultValue = $false; Schema = [pscustomobject]@{ DefaultValue = 'OnDemand' } }
        Test-WinDSCExportDefault $attribute | Should -BeTrue
        $attribute.Value = 'AlwaysRunning'
        Test-WinDSCExportDefault $attribute | Should -BeFalse
    }
}

Describe 'ConvertTo-WinDSCExportBinding' {

    It 'splits bindingInformation into Port, HostHeader and IPAddress, leaving out * and empty values' {
        $entry = ConvertTo-WinDSCExportBinding -Binding (New-FakeBinding 'http' '*:8080:')
        $entry['Protocol'] | Should -Be 'http'
        $entry['Port'] | Should -Be 8080
        $entry['Port'] | Should -BeOfType [int]
        $entry.Contains('HostHeader') | Should -BeFalse
        $entry.Contains('IPAddress') | Should -BeFalse
    }

    It 'exports the https certificate and flags' {
        $entry = ConvertTo-WinDSCExportBinding -Binding (New-FakeBinding 'https' '10.0.0.5:443:a.local' ([ordered]@{ sslFlags = 'Sni'; certificateHash = 'ab12'; certificateStoreName = 'WebHosting' }))
        $entry['IPAddress'] | Should -Be '10.0.0.5'
        $entry['HostHeader'] | Should -Be 'a.local'
        $entry['SslFlags'] | Should -Be 1
        $entry['CertificateThumbprint'] | Should -Be 'AB12'
        $entry['CertificateStore'] | Should -Be 'WebHosting'
    }

    It 'converts a certificate hash given as bytes, and leaves out the My store and no flags' {
        $entry = ConvertTo-WinDSCExportBinding -Binding (New-FakeBinding 'https' '*:443:' ([ordered]@{ sslFlags = 0; certificateHash = [byte[]](0xAB, 0x01); certificateStoreName = 'My' }))
        $entry['CertificateThumbprint'] | Should -Be 'AB01'
        $entry.Contains('SslFlags') | Should -BeFalse
        $entry.Contains('CertificateStore') | Should -BeFalse
    }

    It 'skips a binding that is not ip:port:host, with a warning' {
        $warnings = New-Object System.Collections.Generic.List[string]
        ConvertTo-WinDSCExportBinding -Binding (New-FakeBinding 'net.tcp' '808:*') -SiteName 'Site1' -Warnings $warnings | Should -BeNullOrEmpty
        $warnings[0] | Should -Match "net.tcp '808:\*' is not exported"
    }
}

Describe 'ConvertTo-WinDSCExportAppPool' {

    It 'exports the basic properties and ApplicationPoolIdentity' {
        $pool = ConvertTo-WinDSCExportAppPool -Element (New-FakePool 'Pool1' ([ordered]@{ identityType = 'ApplicationPoolIdentity' }))
        $pool['Name'] | Should -Be 'Pool1'
        $pool['ManagedRuntimeVersion'] | Should -Be 'v4.0'
        $pool['ManagedPipelineMode'] | Should -Be 'Integrated'
        $pool['Enable32BitAppOnWin64'] | Should -BeFalse
        $pool['IdentityName'] | Should -Be 'ApplicationPoolIdentity'
        $pool.Contains('PasswordKey') | Should -BeFalse
        $pool['AdvancedSettings']['startMode'] | Should -Be 'AlwaysRunning'
        $pool['AdvancedSettings'].Contains('name') | Should -BeFalse
        $pool['AdvancedSettings'].Contains('managedPipelineMode') | Should -BeFalse
    }

    It 'gives an account a PasswordKey and does not export the password' {
        $secretNames = New-Object System.Collections.Generic.List[string]
        $pool = ConvertTo-WinDSCExportAppPool -Element (New-FakePool 'Pool 2' ([ordered]@{ identityType = 'SpecificUser'; userName = 'DOM\svc'; password = 'pool-secret' }) 'Classic') -SecretNames $secretNames
        $pool['IdentityName'] | Should -Be 'DOM\svc'
        $pool['PasswordKey'] | Should -Be 'Pool_2_password'
        @($secretNames) | Should -Be @('Pool_2_password')
        ($pool | ConvertTo-Json -Depth 10) | Should -Not -Match 'pool-secret|userName|identityType'
    }

    It 'maps numeric identity types and pipeline modes' {
        $pool = ConvertTo-WinDSCExportAppPool -Element (New-FakePool 'Pool3' ([ordered]@{ identityType = 2 }) '1')
        $pool['IdentityName'] | Should -Be 'NetworkService'
        $pool['ManagedPipelineMode'] | Should -Be 'Classic'
    }
}

Describe 'ConvertTo-WinDSCExportSite' {

    BeforeAll {
        $warnings = New-Object System.Collections.Generic.List[string]
        $site = ConvertTo-WinDSCExportSite -Element (New-FakeSite) -Warnings $warnings
    }

    It 'exports the content path and pool of the root application' {
        $site['SiteName'] | Should -Be 'Site1'
        $site['ContentPath'] | Should -Be 'C:\inetpub\site1'
        $site['AppPool'] | Should -Be 'Pool1'
    }

    It 'exports bindings in the configuration format, not BindingInformation' {
        $site['Bindings'].Count | Should -Be 2
        $site['Bindings'][0]['HostHeader'] | Should -Be 'site1.local'
        $site['Bindings'][1]['Protocol'] | Should -Be 'https'
        ($site | ConvertTo-Json -Depth 10) | Should -Not -Match 'BindingInformation'
        $warnings | Should -Contain "Site 'Site1': binding net.tcp '808:*' is not exported; the configuration has no format for it."
    }

    It 'exports failed request tracing as FailedRequestTracing, changed values only' {
        $site['FailedRequestTracing']['Enabled'] | Should -BeTrue
        $site['FailedRequestTracing']['MaxTraceFiles'] | Should -Be 50
        $site['FailedRequestTracing'].Contains('LogDirectory') | Should -BeFalse
        @($site['AdvancedSettings'].Keys | Where-Object { $_ -like 'traceFailedRequestsLogging*' }).Count | Should -Be 0
    }

    It 'exports changed site settings, the root application as applicationDefaults and the root directory as virtualDirectoryDefaults' {
        $settings = $site['AdvancedSettings']
        $settings['limits.maxBandwidth'] | Should -Be 1000
        $settings['logFile.directory'] | Should -Be 'E:\logs'
        $settings['applicationDefaults.preloadEnabled'] | Should -BeTrue
        $settings['virtualDirectoryDefaults.userName'] | Should -Be 'DOM\content'
        foreach ($name in 'name', 'id', 'serverAutoStart', 'limits.connectionTimeout', 'logFile.logFormat', 'applicationDefaults.path', 'applicationDefaults.applicationPool', 'virtualDirectoryDefaults.physicalPath', 'virtualDirectoryDefaults.logonMethod') {
            $settings.Contains($name) | Should -BeFalse -Because "$name is not a changed setting"
        }
    }

    It 'exports the site virtual directories' {
        @($site['VirtualDirectories']).Count | Should -Be 1
        $site['VirtualDirectories'][0]['Name'] | Should -Be 'images'
        $site['VirtualDirectories'][0]['PhysicalPath'] | Should -Be 'D:\images'
    }

    It 'exports every application, nested ones too, parents first' {
        @($site['WebApps'] | ForEach-Object { $_['Name'] }) | Should -Be @('api', 'api/v2')
        $api = $site['WebApps'][0]
        $api['ContentPath'] | Should -Be 'C:\inetpub\site1\api'
        $api['AppPool'] | Should -Be 'Pool2'
        $api['AdvancedSettings']['enabledProtocols'] | Should -Be 'http,net.pipe'
        $api['VirtualDirectories'][0]['Name'] | Should -Be 'docs'
        $site['WebApps'][1].Contains('AdvancedSettings') | Should -BeFalse
    }

    It 'warns about virtual directory settings the configuration cannot hold' {
        $warnings | Should -Contain "Virtual directory '/docs' of application 'Site1/api' has settings that are not exported: userName."
    }
}

Describe 'Export-IISConfiguration.ps1 (review B25)' {

    BeforeAll {
        $script = Join-Path $repoRoot 'Export-IISConfiguration.ps1'
        $exportFile = Join-Path $TestDrive 'Site1.json'
    }

    BeforeEach {
        Mock Get-Module { [pscustomobject]@{ Name = 'WebAdministration' } } -ParameterFilter { $Name -eq 'WebAdministration' }
        Mock Import-Module { } -ParameterFilter { $Name -eq 'WebAdministration' }
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'IIS:*' }
        Mock Get-ItemProperty { New-FakeSite } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1' }
        Mock Get-ItemProperty { New-FakePool 'Pool1' ([ordered]@{ identityType = 'ApplicationPoolIdentity' }) } -ParameterFilter { "$Path" -eq 'IIS:\AppPools\Pool1' }
        Mock Get-ItemProperty { New-FakePool 'Pool2' ([ordered]@{ identityType = 'SpecificUser'; userName = 'DOM\svc'; password = 'pool-secret' }) 'Classic' } -ParameterFilter { "$Path" -eq 'IIS:\AppPools\Pool2' }
        Mock Write-Host { }
        Remove-Item -Path $exportFile -ErrorAction SilentlyContinue
    }

    It 'writes a configuration that passes the schema and the configuration checks' {
        & $script -SiteName Site1 -AsJson -OutputFile $exportFile -WarningVariable warnings -WarningAction SilentlyContinue

        $configuration = Get-Content -Path $exportFile -Raw | ConvertFrom-Json
        @($configuration).Count | Should -Be 1
        $configuration[0].TargetMachineNames | Should -Be @($env:COMPUTERNAME)
        $issues = @(Test-WinDSCConfiguration -Configuration $configuration -SchemaPath $schemaPath -MachineName $env:COMPUTERNAME)
        # Collections, such as a pool's recycling schedule, are exported faithfully, with the
        # warning that it is rewritten on every run. Nothing else.
        $others = @($issues | Where-Object { -not ($_.Severity -eq 'Warning' -and $_.Message -like 'is a collection*') })
        ($others | ForEach-Object { "$($_.Severity) $($_.Path): $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
        @($issues | Where-Object { $_.Message -like 'is a collection*' }).Count | Should -BeGreaterThan 0
        @($warnings | Where-Object { "$_" -match 'Check the export' -and "$_" -notmatch 'is a collection' }).Count | Should -Be 0
    }

    It 'warns when the export does not pass the configuration checks' {
        $site = New-FakeSite
        ($site.ChildElements | Where-Object { $_.ElementTagName -eq 'bindings' }).Collection = @(New-FakeBinding 'http' '*:0:site1.local')
        Mock Get-ItemProperty { $site } -ParameterFilter { "$Path" -eq 'IIS:\Sites\Site1' }

        & $script -SiteName Site1 -AsJson -OutputFile $exportFile -WarningVariable warnings -WarningAction SilentlyContinue

        @($warnings | Where-Object { "$_" -match 'Check the export before applying it: Error at \[0\]\.IISWebSites\[0\]\.Bindings\[0\]\.Port' }).Count | Should -Be 1
    }

    It 'exports both pools and the applications' {
        & $script -SiteName Site1 -AsJson -OutputFile $exportFile -WarningAction SilentlyContinue

        $configuration = Get-Content -Path $exportFile -Raw | ConvertFrom-Json
        @($configuration[0].IISAppPools.Name) | Should -Be @('Pool1', 'Pool2')
        $configuration[0].IISAppPools[1].PasswordKey | Should -Be 'Pool2_password'
        $configuration[0].IISAppPools[1].AdvancedSettings.'recycling.periodicRestart.schedule'[0].value | Should -Be '02:00:00'
        @($configuration[0].IISWebSites[0].WebApps.Name) | Should -Be @('api', 'api/v2')
    }

    It 'does not write passwords, and names the secrets to store' {
        & $script -SiteName Site1 -AsJson -OutputFile $exportFile -WarningVariable warnings -WarningAction SilentlyContinue

        $text = Get-Content -Path $exportFile -Raw
        $text | Should -Not -Match 'pool-secret|vdir-secret'
        $text | Should -Match ([regex]::Escape('#{Site1_AdvancedSettings_virtualDirectoryDefaults_password}#'))
        "$warnings" | Should -Match 'Store them as secrets under these names before applying the configuration: Pool2_password, Site1_AdvancedSettings_virtualDirectoryDefaults_password'
    }

    It 'does not write the export to the console when it goes to a file' {
        & $script -SiteName Site1 -AsJson -OutputFile $exportFile -WarningAction SilentlyContinue
        Should -Invoke Write-Host -Times 0 -ParameterFilter { "$Object" -match 'IISWebSites' }
        Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match 'JSON exported to' }
    }

    It 'writes the text export with defaults to the console, without passwords' {
        & $script -SiteName Site1 -WarningAction SilentlyContinue
        Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match 'IIS EXPORT: Site1' -and "$Object" -match 'queueLength' -and "$Object" -notmatch 'pool-secret|vdir-secret' }
    }
}
