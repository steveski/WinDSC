<#
.SYNOPSIS
    Runs the WinDSC test suite: PSScriptAnalyzer checks and Pester tests.

.DESCRIPTION
    Requires Pester 5.x and PSScriptAnalyzer. The tests need no IIS and no
    administrator rights: IIS cmdlets are mocked, and files are only written
    under Pester's temporary TestDrive.

    The integration tests in tests\Integration are not run unless -Integration is
    given. They change the server: see docs\INTEGRATION_TESTS.md.

    Exit code 0 when everything passes, 1 otherwise.

.PARAMETER ModulePath
    Optional folder that contains Pester and PSScriptAnalyzer (e.g. created with
    Save-Module). It is put first on PSModulePath for this run only.

.PARAMETER CI
    Also write NUnit XML results to TestResults\, for publishing in a pipeline.

.PARAMETER Integration
    Run only the integration tests (tests\Integration), against this server's real IIS,
    certificate store, shares, hosts file and event log. Only on a disposable server:
    it needs Administrator rights, IIS, and the environment variable
    WINDSC_INTEGRATION=1 as confirmation. See docs\INTEGRATION_TESTS.md.

.EXAMPLE
    # One-time: install the tools for the current user
    Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck
    Install-Module PSScriptAnalyzer -Scope CurrentUser

    .\tests\Invoke-Tests.ps1

.EXAMPLE
    .\tests\Invoke-Tests.ps1 -ModulePath C:\Temp\PSModules -CI

.EXAMPLE
    # On a disposable test server, elevated
    $env:WINDSC_INTEGRATION = '1'
    .\tests\Invoke-Tests.ps1 -Integration
#>
[CmdletBinding()]
param (
    [string]$ModulePath,
    [switch]$CI,

    [switch]$Integration
)

$ErrorActionPreference = 'Stop'

if ($ModulePath) {
    $env:PSModulePath = "$ModulePath;$env:PSModulePath"
}

# Windows ships Pester 3.4, which cannot run these tests: insist on 5.x.
$pester = Get-Module Pester -ListAvailable |
    Where-Object { $_.Version.Major -eq 5 } |
    Sort-Object Version -Descending |
    Select-Object -First 1
if (-not $pester) {
    Write-Error "Pester 5.x is required. Install it with: Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck"
}
if (-not (Get-Module PSScriptAnalyzer -ListAvailable)) {
    Write-Error "PSScriptAnalyzer is required. Install it with: Install-Module PSScriptAnalyzer -Scope CurrentUser"
}

Import-Module $pester.Path -Force
Write-Host "Using Pester $($pester.Version)" -ForegroundColor Cyan

$repoRoot = Split-Path $PSScriptRoot -Parent

$integrationPath = Join-Path $PSScriptRoot 'Integration'
if ($Integration) {
    # Refuse rather than skip: an integration run that tests nothing must not pass.
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if ($env:WINDSC_INTEGRATION -ne '1') {
        Write-Error "The integration tests change this server. On a disposable server only, set `$env:WINDSC_INTEGRATION = '1' and run again. See docs\INTEGRATION_TESTS.md."
    }
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Error "The integration tests need an elevated (Run as Administrator) PowerShell."
    }
    if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
        Write-Error "The integration tests need IIS: Install-WindowsFeature Web-Server -IncludeManagementTools"
    }
}

$config = New-PesterConfiguration
if ($Integration) {
    $config.Run.Path = $integrationPath
} else {
    $config.Run.Path = $PSScriptRoot
    $config.Run.ExcludePath = @("$integrationPath\*")
}
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
if ($CI) {
    $config.TestResult.Enabled = $true
    $config.TestResult.OutputFormat = 'NUnitXml'
    $resultName = if ($Integration) { 'WinDSC.Integration.Tests.xml' } else { 'WinDSC.Tests.xml' }
    $config.TestResult.OutputPath = Join-Path $repoRoot "TestResults\$resultName"
    New-Item -ItemType Directory -Path (Split-Path $config.TestResult.OutputPath.Value) -Force | Out-Null
}

$result = Invoke-Pester -Configuration $config

if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed' -or ($Integration -and $result.PassedCount -eq 0)) {
    Write-Host "Tests failed: $($result.FailedCount) failed, $($result.PassedCount) passed." -ForegroundColor Red
    exit 1
}

Write-Host "All tests passed: $($result.PassedCount) passed." -ForegroundColor Green
exit 0
