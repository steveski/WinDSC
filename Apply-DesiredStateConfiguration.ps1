<#
.SYNOPSIS
    Applies IIS Desired State Configuration based on a JSON configuration file.

.DESCRIPTION
    This script reads a JSON configuration file, identifies the configuration block
    targeted for the current machine, and applies the settings for Directories,
    AppPools, and Websites using helper scripts.

.PARAMETER ConfigurationPath
    Path to the JSON configuration file. Defaults to '.\MachineConfiguration.json'.

.PARAMETER SvcAccount
    Service account (DOMAIN\user) applied to app pools whose IdentityName matches it.

.PARAMETER SvcAccountPwd
    Password for SvcAccount. Prefer the WINDSC_SVC_ACCOUNT_PWD environment variable instead:
    a password passed on the command line is visible to other processes and to
    command-line auditing. The parameter, when given, takes precedence.

.PARAMETER Help
    Displays usage information.

.EXAMPLE
    .\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath ".\MyConfig.json"

.EXAMPLE
    $env:WINDSC_SVC_ACCOUNT_PWD = '<password>'
    .\Apply-DesiredStateConfiguration.ps1 -SvcAccount 'DOMAIN\svc-app'
#>
[CmdletBinding()]
param (
    [string]$ConfigurationPath = ".\MachineConfiguration.json",

    [Parameter(Mandatory = $false)]
    [string]$SvcAccount,

    [Parameter(Mandatory = $false)]
    [string]$SvcAccountPwd,

    [switch]$Help

)

function Show-Usage {
    Write-Host "Usage: .\Apply-DesiredStateConfiguration.ps1 [-ConfigurationPath <path>] [-SvcAccount <DOMAIN\user>] [-Help]"
    Write-Host ""
    Write-Host "Parameters:"
    Write-Host "  -ConfigurationPath  Path to the JSON configuration file. Default: .\MachineConfiguration.json"
    Write-Host "  -SvcAccount         Service account for app pools whose IdentityName matches."
    Write-Host "                      Its password is read from `$env:WINDSC_SVC_ACCOUNT_PWD."
    Write-Host "  -Help               Show this usage message."
    Write-Host ""
    Write-Host "Examples:"
    Write-Host "  .\Apply-DesiredStateConfiguration.ps1"
    Write-Host "  .\Apply-DesiredStateConfiguration.ps1 -ConfigurationPath .\Config\Prod.json"
}

if ($Help) {
    Show-Usage
    exit
}

# Read the service account password from the environment so it never has to
# appear on a command line. An explicit -SvcAccountPwd still wins, for compatibility.
if (-not $PSBoundParameters.ContainsKey('SvcAccountPwd') -and $env:WINDSC_SVC_ACCOUNT_PWD) {
    $SvcAccountPwd = $env:WINDSC_SVC_ACCOUNT_PWD
}

$ErrorActionPreference = "Stop"

# Validate Configuration File
if (-not (Test-Path $ConfigurationPath)) {
    Write-Error "Configuration file not found at: $ConfigurationPath"
    Show-Usage
    exit 1
}

try {
    $jsonContent = Get-Content -Path $ConfigurationPath -Raw
    $configData = $jsonContent | ConvertFrom-Json
} catch {
    Write-Error "Failed to parse JSON configuration file: $_"
    exit 1
}

$currentMachine = $env:COMPUTERNAME
Write-Host "Running configuration for machine: $currentMachine" -ForegroundColor Cyan

# Ensure WebAdministration module is loaded
if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
    Write-Warning "WebAdministration module is not installed. IIS configuration cannot proceed."
    # proceed to try anyway, likely fail on helpers
} else {
    Import-Module WebAdministration -ErrorAction SilentlyContinue
}

$matchFound = $false

foreach ($configBlock in $configData) {
    if ($configBlock.TargetMachineNames -contains $currentMachine) {
        $matchFound = $true
        Write-Host "Found configuration for $currentMachine" -ForegroundColor Green

        # 0. Set TimeZone
        if ($configBlock.TimeZone) {
            Write-Host "Checking TimeZone..." -ForegroundColor Cyan
            $currentTimeZone = (Get-TimeZone).Id
            if ($currentTimeZone -ne $configBlock.TimeZone) {
                try {
                    Write-Verbose "Changing TimeZone from '$currentTimeZone' to '$($configBlock.TimeZone)'"
                    Set-TimeZone -Id $configBlock.TimeZone -ErrorAction Stop
                    Write-Host "Set TimeZone to: $($configBlock.TimeZone)" -ForegroundColor Green
                } catch {
                    Write-Error "Failed to set TimeZone to '$($configBlock.TimeZone)'. Ensure the ID is valid and script runs as Administrator. Error: $_"
                }
            } else {
                Write-Verbose "TimeZone is already '$currentTimeZone'."
            }
        }

        # 0.5. Apply Windows Server Features
        if ($configBlock.EnabledFeatures -or $configBlock.DisabledFeatures) {
            Write-Host "Processing Windows Server Features..." -ForegroundColor Cyan
            .\Ensure-Server-Features.ps1 -Config $configBlock
        }

        # 0.75 Apply IIS Server Advanced Settings
        if ($configBlock.IISServerAdvancedSettings) {
            Write-Host "Processing IIS Server Advanced Settings..." -ForegroundColor Cyan
            .\Ensure-Website.ps1 -Config @{ IISServerAdvancedSettings = $configBlock.IISServerAdvancedSettings }
        }

        # 1. Apply Directories
        if ($configBlock.Directories) {
            Write-Host "Processing Directories..." -ForegroundColor Cyan
            foreach ($dir in $configBlock.Directories) {
                .\Ensure-Directory.ps1 -Config $dir
            }
        }

        # 2. Apply AppPools
        if ($configBlock.IISAppPools) {
            Write-Host "Processing AppPools..." -ForegroundColor Cyan
            foreach ($pool in $configBlock.IISAppPools) {
                .\Ensure-AppPool.ps1 -Config $pool -SvcAccount $SvcAccount -SvcAccountPwd $SvcAccountPwd
            }
        }

        # 3. Apply WebSites
        if ($configBlock.IISWebSites) {
             Write-Host "Processing WebSites..." -ForegroundColor Cyan
            foreach ($site in $configBlock.IISWebSites) {
                .\Ensure-Website.ps1 -Config $site
            }
        }

        # 4. Apply Hosts file entries
        if ($configBlock.Hosts) {
            Write-Host "Processing Hosts file entries..." -ForegroundColor Cyan
            .\Ensure-Hosts.ps1 -Config $configBlock
        }

        # 5. Apply Event Logs
        if ($configBlock.EventLogs) {
            Write-Host "Processing Event Logs..." -ForegroundColor Cyan
            .\Ensure-EventLog.ps1 -Config $configBlock.EventLogs
        }

        # 6. Apply Certificates
        if ($configBlock.Certificates) {
            Write-Host "Processing Certificates..." -ForegroundColor Cyan
            .\Ensure-Certs.ps1 -Config $configBlock.Certificates
        }
    }
}

if (-not $matchFound) {
    Write-Warning "No configuration found for machine: $currentMachine in $ConfigurationPath"
} else {
    Write-Host "Configuration applied successfully." -ForegroundColor Green
}
