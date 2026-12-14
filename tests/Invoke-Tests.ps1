<#
.SYNOPSIS
    Runs the WinDSC test suite: PSScriptAnalyzer checks and Pester tests.

.DESCRIPTION
    Requires Pester 5.x and PSScriptAnalyzer. The tests need no IIS and no
    administrator rights: IIS cmdlets are mocked, and files are only written
    under Pester's temporary TestDrive.

    Exit code 0 when everything passes, 1 otherwise.

.PARAMETER ModulePath
    Optional folder that contains Pester and PSScriptAnalyzer (e.g. created with
    Save-Module). It is put first on PSModulePath for this run only.

.PARAMETER CI
    Also write NUnit XML results to TestResults\, for publishing in a pipeline.

.EXAMPLE
    # One-time: install the tools for the current user
    Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck
    Install-Module PSScriptAnalyzer -Scope CurrentUser

    .\tests\Invoke-Tests.ps1

.EXAMPLE
    .\tests\Invoke-Tests.ps1 -ModulePath C:\Temp\PSModules -CI
#>
[CmdletBinding()]
param (
    [string]$ModulePath,
    [switch]$CI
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

$config = New-PesterConfiguration
$config.Run.Path = $PSScriptRoot
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
if ($CI) {
    $config.TestResult.Enabled = $true
    $config.TestResult.OutputFormat = 'NUnitXml'
    $config.TestResult.OutputPath = Join-Path $repoRoot 'TestResults\WinDSC.Tests.xml'
    New-Item -ItemType Directory -Path (Split-Path $config.TestResult.OutputPath.Value) -Force | Out-Null
}

$result = Invoke-Pester -Configuration $config

if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') {
    Write-Host "Tests failed: $($result.FailedCount) failed, $($result.PassedCount) passed." -ForegroundColor Red
    exit 1
}

Write-Host "All tests passed: $($result.PassedCount) passed." -ForegroundColor Green
exit 0
