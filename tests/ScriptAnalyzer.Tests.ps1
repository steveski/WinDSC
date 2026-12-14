# Syntax and static-analysis checks.
# The parse test alone would have caught review item B1 (Ensure-Directory.ps1 not loading).
#
# Every .ps1 file (tests included) must parse. PSScriptAnalyzer runs on the product
# scripts only: Pester's scoping (BeforeAll/It) and the mock stand-in functions in
# the tests produce false positives for the unused-variable/parameter rules.

BeforeDiscovery {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $allScripts = Get-ChildItem -Path $repoRoot -Filter *.ps1 -Recurse |
        Where-Object { $_.FullName -notmatch '\\TestResults\\' } |
        ForEach-Object { @{ Name = $_.FullName.Substring($repoRoot.Length + 1); Path = $_.FullName } }
    $productScripts = $allScripts | Where-Object { $_.Name -notmatch '^tests\\' }
}

BeforeAll {
    Import-Module PSScriptAnalyzer
}

Describe 'Syntax: <Name>' -ForEach $allScripts {

    It 'parses without syntax errors' {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        ($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
    }
}

Describe 'PSScriptAnalyzer: <Name>' -ForEach $productScripts {

    It 'has no errors or warnings' {
        $settings = Join-Path (Split-Path $PSScriptRoot -Parent) 'PSScriptAnalyzerSettings.psd1'
        $findings = Invoke-ScriptAnalyzer -Path $Path -Settings $settings
        ($findings | ForEach-Object { "line $($_.Line) [$($_.RuleName)] $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
    }
}

Describe 'Sample configuration' {
    It 'MachineConfiguration.json is valid JSON' {
        $sample = Join-Path (Split-Path $PSScriptRoot -Parent) 'MachineConfiguration.json'
        { Get-Content $sample -Raw | ConvertFrom-Json } | Should -Not -Throw
    }
}
