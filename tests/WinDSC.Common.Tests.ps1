BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'WinDSC.Common.ps1')

    # Stand-in for SecretManagement's Get-Secret, so it can be mocked where the module
    # is not installed.
    function Get-Secret { param($Name, [switch]$AsPlainText) }

    function New-MissingSet {
        New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    }
}

Describe 'Get-WinDSCSecret (review I3)' {

    BeforeEach {
        Mock Get-Secret { throw 'not found' }
    }

    AfterEach {
        Remove-Item Env:\WinDscTestSecret -ErrorAction SilentlyContinue
    }

    It 'reads an environment variable' {
        $env:WinDscTestSecret = 'from-env'
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -Be 'from-env'
        Should -Invoke Get-Secret -Times 0 -Exactly
    }

    It 'falls back to SecretManagement when there is no environment variable' {
        Mock Get-Secret { 'from-vault' } -ParameterFilter { $Name -eq 'WinDscTestSecret' -and $AsPlainText }
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -Be 'from-vault'
    }

    It 'returns $null when neither has it' {
        Get-WinDSCSecret -Name 'WinDscTestSecret' | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-WinDSCToken (review I3, B23)' {

    BeforeEach {
        Mock Get-Secret { throw 'not found' }
        $env:WinDscTestTokA = 'valueA'
        $env:WinDscTestTokQuote = 'pa"ss\word'
    }

    AfterEach {
        Remove-Item Env:\WinDscTestTokA, Env:\WinDscTestTokQuote -ErrorAction SilentlyContinue
    }

    It 'replaces tokens in nested objects and arrays, in place' {
        $config = '{"a":"#{WinDscTestTokA}#","inner":{"b":"x-#{WinDscTestTokA}#-#{WinDscTestTokA}#"},"list":["#{WinDscTestTokA}#",{"c":"#{ WinDscTestTokA }#"}],"n":5,"t":true,"z":null}' | ConvertFrom-Json
        $missing = New-MissingSet

        $null = Resolve-WinDSCToken -Value $config -Missing $missing

        $config.a | Should -Be 'valueA'
        $config.inner.b | Should -Be 'x-valueA-valueA'
        $config.list[0] | Should -Be 'valueA'
        $config.list[1].c | Should -Be 'valueA'
        $config.n | Should -Be 5
        $config.t | Should -BeTrue
        $config.z | Should -BeNullOrEmpty
        $missing.Count | Should -Be 0
    }

    It 'keeps \ and " in a value intact (review B23)' {
        $config = '{"p":"#{WinDscTestTokQuote}#"}' | ConvertFrom-Json
        $null = Resolve-WinDSCToken -Value $config -Missing (New-MissingSet)

        $config.p | Should -BeExactly 'pa"ss\word'
    }

    It 'leaves a token without a value in place and reports its name' {
        $config = '{"a":"#{WinDscTestTokA}#","b":"#{WinDscTestTokNone}#","c":["#{WinDscTestTokNone}#"]}' | ConvertFrom-Json
        $missing = New-MissingSet

        $null = Resolve-WinDSCToken -Value $config -Missing $missing

        $config.a | Should -Be 'valueA'
        $config.b | Should -Be '#{WinDscTestTokNone}#'
        @($missing) | Should -Be @('WinDscTestTokNone')
    }

    It 'reads a token from SecretManagement when there is no environment variable' {
        Mock Get-Secret { 'from-vault' } -ParameterFilter { $Name -eq 'WinDscTestTokVault' }
        $config = '{"a":"#{WinDscTestTokVault}#"}' | ConvertFrom-Json

        $null = Resolve-WinDSCToken -Value $config -Missing (New-MissingSet)

        $config.a | Should -Be 'from-vault'
    }

    It 'returns the resolved value for a plain string' {
        Resolve-WinDSCToken -Value 'pre #{WinDscTestTokA}#' -Missing (New-MissingSet) | Should -Be 'pre valueA'
    }
}

Describe 'Set-WinDSCIISProperty hides secret values' {

    BeforeAll {
        function Get-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Location) }
        function Set-WebConfigurationProperty { param($PSPath, $Filter, $Name, $Value, $Location) }
    }

    BeforeEach {
        Mock Get-WebConfigurationProperty { 'old' }
        Mock Set-WebConfigurationProperty {}
    }

    It 'does not show the value of a <name> property' -TestCases @(
        @{ Name = 'password' }
        @{ Name = 'validationKey' }
    ) {
        $result = New-WinDSCResult -Resource 'Website' -Name 'Site1'
        Set-WinDSCIISProperty -Result $result -Location @{ PSPath = 'IIS:\'; Filter = 'system.webServer/x'; Name = $Name } -Value 'Sup3rSecret' -Description $Name

        ($result.Changes -join "`n") | Should -Not -Match 'Sup3rSecret'
        ($result.Changes -join "`n") | Should -Match 'hidden'
    }

    It 'shows the value of other properties' {
        $result = New-WinDSCResult -Resource 'Website' -Name 'Site1'
        Set-WinDSCIISProperty -Result $result -Location @{ PSPath = 'IIS:\'; Filter = 'system.webServer/x'; Name = 'enabled' } -Value 'True' -Description 'enabled'

        ($result.Changes -join "`n") | Should -Match "'True'"
    }
}
