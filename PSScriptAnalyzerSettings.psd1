# PSScriptAnalyzer settings for WinDSC.
# Used by tests/ScriptAnalyzer.Tests.ps1 (and therefore by the build pipeline):
# any Error or Warning finding fails the build.
#
# Run by hand:
#   Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # The scripts deliberately write coloured progress output for pipeline logs.
        'PSAvoidUsingWriteHost'
    )
}
