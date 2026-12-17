BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Ensure-Hosts.ps1'

    function Invoke-EnsureHosts {
        param([object[]]$Entries)
        & $script -Config ([pscustomobject]@{ Hosts = $Entries }) -HostsFilePath $hostsFile 3>$null 6>$null
    }

    function Get-HostsLines {
        @(Get-Content $hostsFile | Where-Object { $_.Trim() -ne '' })
    }
}

Describe 'Ensure-Hosts.ps1' {

    BeforeEach {
        $hostsFile = Join-Path $TestDrive 'hosts'
        Remove-Item -LiteralPath "$hostsFile.windsc.bak" -ErrorAction SilentlyContinue
        Set-Content -Path $hostsFile -Value @(
            '# sample hosts file',
            "127.0.0.1`tlocalhost",
            "10.0.0.5`tsite1.local`tsite1-alias.local # web farm"
        )
    }

    It 'processes a Hosts list with a single entry (review B28)' {
        # A one-entry list used to be unrolled to a single object with no .Count, and skipped.
        & $script -Config ([pscustomobject]@{ Hosts = @([pscustomobject]@{ HostName = 'only.local'; IpAddress = '10.2.2.2' }) }) -HostsFilePath $hostsFile 6>$null
        Get-HostsLines | Should -Contain "10.2.2.2`tonly.local"
    }

    It 'appends a new entry' {
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'new.local'; IpAddress = '10.1.1.1' })
        Get-HostsLines | Should -Contain "10.1.1.1`tnew.local"
    }

    It 'is idempotent: a second run changes nothing' {
        $entry = [pscustomobject]@{ HostName = 'new.local'; IpAddress = '10.1.1.1' }
        Invoke-EnsureHosts @($entry)
        $afterFirst = Get-Content $hostsFile -Raw
        Invoke-EnsureHosts @($entry)
        Get-Content $hostsFile -Raw | Should -Be $afterFirst
    }

    It 'moves only the configured name to the new IP; the other names on its line keep theirs' {
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.0.0.9' })
        $lines = Get-HostsLines
        $lines | Should -Contain "10.0.0.9`tsite1.local"
        $alias = $lines | Where-Object { $_ -match 'site1-alias\.local' }
        $alias | Should -Match '^10\.0\.0\.5\s+site1-alias\.local'
        $alias | Should -Match '# web farm'
        $alias | Should -Not -Match 'site1\.local\s'

        $before = Get-Content $hostsFile -Raw
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.0.0.9' })
        Get-Content $hostsFile -Raw | Should -Be $before
    }

    It 'leaves one line for a name that was on several lines with other IPs' {
        Add-Content -Path $hostsFile -Value "10.0.0.6`tsite1.local"
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.0.0.9' })
        @(Get-HostsLines | Where-Object { $_ -match '(^|\s)site1\.local(\s|$)' }) | Should -Be @("10.0.0.9`tsite1.local")
    }

    It 'removes only the named host from a shared line (Ensure = Absent)' {
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local'; Ensure = 'Absent' })
        $line = Get-HostsLines | Where-Object { $_ -match 'alias' }
        $line | Should -Match '^10\.0\.0\.5\s+site1-alias\.local'
        $line | Should -Not -Match '\bsite1\.local'
    }

    It 'removes the whole line when its last name is removed' {
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'localhost'; Ensure = 'Absent' })
        Get-HostsLines | Where-Object { $_ -match 'localhost' } | Should -BeNullOrEmpty
    }

    It 'skips a Present entry with no IP instead of corrupting the line (review B14)' {
        $before = Get-Content $hostsFile -Raw
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local' })
        Get-Content $hostsFile -Raw | Should -Be $before
    }

    It 'skips a Present entry with an invalid IP, and reports it as Failed' {
        $before = Get-Content $hostsFile -Raw
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'bad.local'; IpAddress = '999.1.1.1' })
        Get-Content $hostsFile -Raw | Should -Be $before
        $WinDSCRunResults[0].Status | Should -Be 'Failed'
    }

    It 'reports one result per entry: Changed, then Unchanged on the next run' {
        $entries = @([pscustomobject]@{ HostName = 'new.local'; IpAddress = '10.9.9.9' }, [pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.0.0.5' })
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureHosts $entries
        @($WinDSCRunResults | ForEach-Object Status) | Should -Be @('Changed', 'Unchanged')

        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        Invoke-EnsureHosts $entries
        @($WinDSCRunResults | ForEach-Object Status) | Should -Be @('Unchanged', 'Unchanged')
    }

    It 'leaves the file untouched under -WhatIf but lists the change (review I1)' {
        $before = Get-Content $hostsFile -Raw
        $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
        & $script -Config ([pscustomobject]@{ Hosts = @([pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.1.1.1' }) }) -HostsFilePath $hostsFile -WhatIf 6>$null

        Get-Content $hostsFile -Raw | Should -Be $before
        $WinDSCRunResults[0].Changes[0] | Should -Be 'Change the IP address of site1.local from 10.0.0.5 to 10.1.1.1'
    }

    Context 'host names and backup (review V11)' {

        It 'rejects a host name that would corrupt the line: <name>' -TestCases @(
            @{ name = 'evil.local other.local' }
            @{ name = 'evil.local#x' }
            @{ name = '-bad.local' }
            @{ name = ('a' * 64) + '.local' }
        ) {
            $before = Get-Content $hostsFile -Raw
            $WinDSCRunResults = New-Object System.Collections.Generic.List[object]
            Invoke-EnsureHosts @([pscustomobject]@{ HostName = $name; IpAddress = '10.1.1.1' })
            Get-Content $hostsFile -Raw | Should -Be $before
            $WinDSCRunResults[0].Status | Should -Be 'Failed'
        }

        It 'accepts ordinary host names' {
            Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'api_v2.site-1.local'; IpAddress = '10.1.1.1' })
            Get-HostsLines | Should -Contain "10.1.1.1`tapi_v2.site-1.local"
        }

        It 'copies the file to hosts.windsc.bak before the first change, once per run' {
            $before = Get-Content $hostsFile -Raw
            Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'a.local'; IpAddress = '10.1.1.1' }, [pscustomobject]@{ HostName = 'b.local'; IpAddress = '10.1.1.2' })

            Get-Content "$hostsFile.windsc.bak" -Raw | Should -Be $before
            Get-HostsLines | Should -Contain "10.1.1.2`tb.local"
        }

        It 'makes no backup when nothing changes, or under -WhatIf' {
            Invoke-EnsureHosts @([pscustomobject]@{ HostName = 'site1.local'; IpAddress = '10.0.0.5' })
            & $script -Config ([pscustomobject]@{ Hosts = @([pscustomobject]@{ HostName = 'x.local'; IpAddress = '10.1.1.1' }) }) -HostsFilePath $hostsFile -WhatIf 6>$null
            Test-Path "$hostsFile.windsc.bak" | Should -BeFalse
        }
    }
}
