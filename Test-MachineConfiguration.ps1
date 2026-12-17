<#
.SYNOPSIS
    Checks a WinDSC configuration file without applying it.

.DESCRIPTION
    Validates the file against MachineConfiguration.schema.json and the rules in
    WinDSC.Validation.ps1, the same checks Apply-DesiredStateConfiguration.ps1 runs before
    it changes anything. Run it in the build, before deploying, and after editing a
    configuration. It changes nothing and needs no administrator rights.

    Tokens (#{Name}#) are not resolved: values that contain a token are not checked
    against allowed values or formats.

.PARAMETER ConfigurationPath
    The configuration file. Default: .\MachineConfiguration.json

.PARAMETER MachineName
    Check only the blocks for this machine, as a run on that machine would. Without it,
    every block is checked. The checks across blocks are then made for each name or
    pattern in TargetMachineNames, without roles and with each single role.

.PARAMETER Roles
    With -MachineName: that machine's roles, for blocks with TargetRoles.

.PARAMETER CertificateFile
    The certificate files the deployment provides, e.g. the pipeline's certificateFiles
    parameter. Every SecureFile of a certificate that is installed (Ensure Present) must
    be in this list; one that is missing is an error, found here rather than on the
    servers. Without this parameter the check is skipped.

.PARAMETER WarningsAsErrors
    Exit 1 on warnings too, for example in a build that should stop on a misspelt property.

.NOTES
    Exit code: 0 when there are no errors, 1 otherwise.

.EXAMPLE
    .\Test-MachineConfiguration.ps1 -ConfigurationPath .\Config\Prod.json

.EXAMPLE
    .\Test-MachineConfiguration.ps1 -MachineName WEB01 -Roles Web,Api
    Checks what a run on WEB01, with the roles Web and Api, would apply.
#>
[CmdletBinding()]
param (
    [string]$ConfigurationPath = '.\MachineConfiguration.json',

    [string]$MachineName,

    [string[]]$Roles,

    [string[]]$CertificateFile,

    [switch]$WarningsAsErrors
)

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')
. (Join-Path $PSScriptRoot 'WinDSC.Validation.ps1')

if (-not (Test-Path -LiteralPath $ConfigurationPath)) {
    Write-Error "Configuration file not found: $ConfigurationPath" -ErrorAction Continue
    exit 1
}

try {
    $configData = Get-Content -LiteralPath $ConfigurationPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
} catch {
    Write-Error "$ConfigurationPath is not valid JSON: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

$issues = @(Test-WinDSCConfiguration -Configuration $configData -SchemaPath (Join-Path $PSScriptRoot 'MachineConfiguration.schema.json') -MachineName $MachineName -Roles $Roles)
if ($PSBoundParameters.ContainsKey('CertificateFile')) {
    $issues += @(Test-WinDSCCertificateFileList -Configuration $configData -FileName $CertificateFile -MachineName $MachineName -Roles $Roles)
}
$issues = @($issues | Sort-Object -Property Path)
$errors = @($issues | Where-Object { $_.Severity -eq 'Error' })
$warnings = @($issues | Where-Object { $_.Severity -eq 'Warning' })

foreach ($issue in $issues) {
    $colour = if ($issue.Severity -eq 'Error') { 'Red' } else { 'Yellow' }
    Write-Host ("{0,-7} {1}: {2}" -f $issue.Severity, $issue.Path, $issue.Message) -ForegroundColor $colour
}

$scope = if ($MachineName) { "for $MachineName" } else { 'for all machines' }
if ($MachineName -and $Roles) { $scope += " (roles: $(@(ConvertTo-WinDSCRoleList -Value $Roles) -join ', '))" }
Write-Host ("{0} {1}: {2} error(s), {3} warning(s)." -f $ConfigurationPath, $scope, $errors.Count, $warnings.Count)

if ($errors.Count -gt 0 -or ($WarningsAsErrors -and $warnings.Count -gt 0)) {
    exit 1
}
exit 0
