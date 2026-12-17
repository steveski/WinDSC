# Runs the orchestrator end to end in a separate PowerShell process, so its exit code
# can be checked. The configurations only manage folders under TestDrive, so nothing
# outside the test folder is touched and no administrator rights are needed.

BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Apply-DesiredStateConfiguration.ps1'

    # Runs the orchestrator for this machine with the given configuration blocks.
    # Returns the exit code, the console output and the -ResultPath report. Logs go to
    # TestDrive\logs, and nothing is written to the event log.
    function Invoke-Orchestrator {
        param (
            [object[]]$Blocks,
            [switch]$WhatIf,
            [string]$RawJson,
            [string[]]$ExtraArguments
        )

        $configPath = Join-Path $TestDrive 'config.json'
        $resultPath = Join-Path $TestDrive 'result.json'
        Remove-Item -LiteralPath $resultPath -ErrorAction SilentlyContinue

        if ($RawJson) {
            Set-Content -LiteralPath $configPath -Value $RawJson
        } else {
            ConvertTo-Json -InputObject @($Blocks) -Depth 10 | Set-Content -LiteralPath $configPath
        }

        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script,
                       '-ConfigurationPath', $configPath, '-ResultPath', $resultPath,
                       '-LogFolder', (Join-Path $TestDrive 'logs'), '-NoEventLog')
        if ($WhatIf) { $arguments += '-WhatIf' }
        if ($ExtraArguments) { $arguments += $ExtraArguments }

        # Continue: the child's error output must be captured, not thrown here.
        $ErrorActionPreference = 'Continue'
        $output = & powershell.exe @arguments 2>&1 | Out-String
        $exitCode = $LASTEXITCODE

        [pscustomobject]@{
            ExitCode = $exitCode
            Output   = $output
            Report   = if (Test-Path -LiteralPath $resultPath) { Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json } else { $null }
        }
    }

    function New-Block {
        param([object[]]$Directories)
        [pscustomobject]@{
            TargetMachineNames = @($env:COMPUTERNAME)
            Directories        = @($Directories)
        }
    }

    # A drive letter that does not exist, to make a folder fail to be created.
    $missingDrive = [char[]](68..90) | Where-Object { -not (Test-Path "$($_):\") } | Select-Object -Last 1
}

Describe 'Apply-DesiredStateConfiguration.ps1' {

    BeforeEach {
        $dirA = Join-Path $TestDrive ('a' + [guid]::NewGuid().ToString('N'))
        $dirB = Join-Path $TestDrive ('b' + [guid]::NewGuid().ToString('N'))
    }

    It 'applies the configuration, exits 0 and reports Changed, then Unchanged on the next run' {
        $blocks = New-Block @([pscustomobject]@{ Path = $dirA })

        $run = Invoke-Orchestrator $blocks
        $run.ExitCode | Should -Be 0
        Test-Path -LiteralPath $dirA | Should -BeTrue
        $run.Report.Changed | Should -Be 1
        $run.Report.Results[0].Status | Should -Be 'Changed'
        $run.Output | Should -Match 'Summary'

        $second = Invoke-Orchestrator $blocks
        $second.ExitCode | Should -Be 0
        $second.Report.Unchanged | Should -Be 1
        $second.Report.Changed | Should -Be 0
    }

    It 'changes nothing with -WhatIf, exits 0 and lists what would change' {
        $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -WhatIf

        $run.ExitCode | Should -Be 0
        Test-Path -LiteralPath $dirA | Should -BeFalse
        $run.Report.WhatIf | Should -BeTrue
        $run.Report.Changed | Should -Be 1
        $run.Output | Should -Match 'would change'
    }

    It 'exits 1 when a resource fails, and still applies the others (review B17)' {
        $blocks = New-Block @(
            [pscustomobject]@{ Path = "$($missingDrive):\WinDSC-test" },
            [pscustomobject]@{ Path = $dirB }
        )

        $run = Invoke-Orchestrator $blocks
        $run.ExitCode | Should -Be 1
        $run.Report.Failed | Should -Be 1
        Test-Path -LiteralPath $dirB | Should -BeTrue
        $run.Output | Should -Match 'failed resource'
    }

    It 'runs from any working directory (review B16)' {
        Push-Location ([System.IO.Path]::GetTempPath())
        try {
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA }))
        } finally {
            Pop-Location
        }
        $run.ExitCode | Should -Be 0
        Test-Path -LiteralPath $dirA | Should -BeTrue
    }

    It 'exits 1 when the configuration is not valid JSON' {
        $run = Invoke-Orchestrator -RawJson '{ not json'
        $run.ExitCode | Should -Be 1
    }

    Context '#{Name}# tokens (review I3)' {

        AfterEach {
            Remove-Item Env:\WinDscTestDirToken -ErrorAction SilentlyContinue
        }

        It 'replaces tokens in memory and leaves the configuration file unchanged' {
            $env:WinDscTestDirToken = $dirA   # inherited by the child process
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = '#{WinDscTestDirToken}#' }))

            $run.ExitCode | Should -Be 0
            Test-Path -LiteralPath $dirA | Should -BeTrue
            Get-Content -LiteralPath (Join-Path $TestDrive 'config.json') -Raw | Should -Match ([regex]::Escape('#{WinDscTestDirToken}#'))
            Get-Content -LiteralPath (Join-Path $TestDrive 'config.json') -Raw | Should -Not -Match ([regex]::Escape($dirA.Replace('\', '\\')))
        }

        It 'exits 1 and applies nothing when a token has no value' {
            $blocks = New-Block @(
                [pscustomobject]@{ Path = $dirA },
                [pscustomobject]@{ Path = '#{WinDscTestDirToken}#' }
            )
            $run = Invoke-Orchestrator $blocks

            $run.ExitCode | Should -Be 1
            $run.Output | Should -Match 'WinDscTestDirToken'
            Test-Path -LiteralPath $dirA | Should -BeFalse
        }

        It 'ignores tokens in blocks for other machines' {
            $other = [pscustomobject]@{ TargetMachineNames = @('NOT-THIS-MACHINE'); Directories = @([pscustomobject]@{ Path = '#{WinDscTestDirToken}#' }) }
            $run = Invoke-Orchestrator @($other, (New-Block @([pscustomobject]@{ Path = $dirA })))

            $run.ExitCode | Should -Be 0
            Test-Path -LiteralPath $dirA | Should -BeTrue
        }
    }

    Context 'validation (review I4)' {

        It 'exits 1 and applies nothing when the configuration has an error' {
            $blocks = New-Block @(
                [pscustomobject]@{ Path = $dirA },
                [pscustomobject]@{ Path = $dirB; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Reed' }) }
            )
            $run = Invoke-Orchestrator $blocks

            $run.ExitCode | Should -Be 1
            $run.Output | Should -Match ([regex]::Escape("Directories[1].Permissions[0].Access: 'Reed' is not valid"))
            Test-Path -LiteralPath $dirA | Should -BeFalse
        }

        It 'shows warnings and still applies the configuration' {
            $blocks = New-Block @([pscustomobject]@{ Path = $dirA; Atributes = [pscustomobject]@{ Hidden = $false } })
            $run = Invoke-Orchestrator $blocks

            $run.ExitCode | Should -Be 0
            $run.Output | Should -Match 'Atributes: is not a known property'
            Test-Path -LiteralPath $dirA | Should -BeTrue
        }

        It 'with -SkipValidation applies the configuration without validating it' {
            $blocks = New-Block @([pscustomobject]@{ Path = $dirA; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Reed' }) })
            $run = Invoke-Orchestrator $blocks -ExtraArguments '-SkipValidation'

            $run.Output | Should -Match 'SkipValidation'
            # The folder is created; the bad permission then fails at run time.
            Test-Path -LiteralPath $dirA | Should -BeTrue
            $run.ExitCode | Should -Be 1
        }
    }

    Context 'Azure DevOps drift signal (review I9)' {

        BeforeEach { $env:TF_BUILD = 'True' }   # inherited by the child process
        AfterEach { Remove-Item Env:\TF_BUILD -ErrorAction SilentlyContinue }

        It 'marks a WhatIf run that finds differences as succeeded with issues' {
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -WhatIf
            $run.ExitCode | Should -Be 0
            $run.Output | Should -Match ([regex]::Escape('##vso[task.logissue type=warning]1 resource(s) on'))
            $run.Output | Should -Match ([regex]::Escape('##vso[task.complete result=SucceededWithIssues;]'))
        }

        It 'writes no Azure DevOps commands outside Azure DevOps' {
            Remove-Item Env:\TF_BUILD
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -WhatIf
            $run.Report.Changed | Should -Be 1
            $run.Output | Should -Not -Match '##vso'
        }

        It 'does not when nothing differs, or when changes are applied' {
            New-Item -ItemType Directory -Path $dirA | Out-Null
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -WhatIf
            $run.Output | Should -Not -Match 'SucceededWithIssues'

            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = (Join-Path $dirA 'sub') }))
            $run.ExitCode | Should -Be 0
            $run.Report.Changed | Should -Be 1
            $run.Output | Should -Not -Match 'SucceededWithIssues'
        }
    }

    It 'reports RestartNeeded, and does not restart with -AllowReboot when nothing needs it (review I7)' {
        $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -ExtraArguments @('-AllowReboot', '-RebootDelaySeconds', '600')

        $run.ExitCode | Should -Be 0
        $run.Report.RestartNeeded | Should -BeFalse
        $run.Report.Results[0].RestartNeeded | Should -BeFalse
        $run.Report.PSObject.Properties.Name | Should -Contain 'PendingRestartBefore'
        $run.Output | Should -Not -Match 'restarts in'
    }

    It 'warns and exits 0 when no block targets this machine' {
        $block = [pscustomobject]@{ TargetMachineNames = @('NOT-THIS-MACHINE'); Directories = @([pscustomobject]@{ Path = $dirA }) }
        $run = Invoke-Orchestrator $block

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'No configuration found'
        Test-Path -LiteralPath $dirA | Should -BeFalse
        $run.Report.Outcome | Should -Be 'NoConfiguration'
    }

    Context 'targeting by pattern and role (review I10)' {

        AfterEach {
            Remove-Item Env:\WINDSC_ROLES -ErrorAction SilentlyContinue
        }

        It 'applies a block whose pattern matches this machine' {
            $pattern = $env:COMPUTERNAME.Substring(0, 1) + '*'
            $block = [pscustomobject]@{ TargetMachineNames = @($pattern); Directories = @([pscustomobject]@{ Path = $dirA }) }
            $run = Invoke-Orchestrator $block
            $run.ExitCode | Should -Be 0
            Test-Path -LiteralPath $dirA | Should -BeTrue
        }

        It 'applies role blocks for the roles given with -Roles, and reports them' {
            $blocks = @(
                [pscustomobject]@{ TargetRoles = @('Web'); Directories = @([pscustomobject]@{ Path = $dirA }) },
                [pscustomobject]@{ TargetRoles = @('Batch'); Directories = @([pscustomobject]@{ Path = $dirB }) }
            )
            $run = Invoke-Orchestrator $blocks -ExtraArguments @('-Roles', 'Web,Api')
            $run.ExitCode | Should -Be 0
            Test-Path -LiteralPath $dirA | Should -BeTrue
            Test-Path -LiteralPath $dirB | Should -BeFalse
            $run.Report.Roles | Should -Be @('Web', 'Api')
            $run.Output | Should -Match 'roles: Web, Api'
        }

        It 'reads the roles from WINDSC_ROLES' {
            $env:WINDSC_ROLES = 'Batch'   # inherited by the child process
            $blocks = @(
                [pscustomobject]@{ TargetRoles = @('Web'); Directories = @([pscustomobject]@{ Path = $dirA }) },
                [pscustomobject]@{ TargetRoles = @('Batch'); Directories = @([pscustomobject]@{ Path = $dirB }) }
            )
            $run = Invoke-Orchestrator $blocks
            Test-Path -LiteralPath $dirA | Should -BeFalse
            Test-Path -LiteralPath $dirB | Should -BeTrue
        }

        It 'validates the role blocks before applying them' {
            $blocks = @(
                [pscustomobject]@{ TargetRoles = @('Web'); Directories = @([pscustomobject]@{ Path = $dirA }) },
                [pscustomobject]@{ TargetRoles = @('Web'); Directories = @([pscustomobject]@{ Path = $dirB; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Reed' }) }) }
            )
            $run = Invoke-Orchestrator $blocks -ExtraArguments @('-Roles', 'Web')
            $run.ExitCode | Should -Be 1
            $run.Report.Outcome | Should -Be 'NotApplied'
            Test-Path -LiteralPath $dirA | Should -BeFalse
        }

        It 'applies nothing when the server has none of the roles' {
            $block = [pscustomobject]@{ TargetMachineNames = @($env:COMPUTERNAME); TargetRoles = @('Web'); Directories = @([pscustomobject]@{ Path = $dirA }) }
            $run = Invoke-Orchestrator $block -ExtraArguments @('-Roles', 'Batch')
            $run.ExitCode | Should -Be 0
            $run.Report.Outcome | Should -Be 'NoConfiguration'
            Test-Path -LiteralPath $dirA | Should -BeFalse
        }
    }

    Context 'run log and report (review I11)' {

        AfterEach {
            Remove-Item Env:\WinDscTestDirToken -ErrorAction SilentlyContinue
        }

        It 'writes a log of the run, named in the report' {
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA }))

            $run.Report.Outcome | Should -Be 'Succeeded'
            $run.Report.TranscriptPath | Should -BeLike (Join-Path $TestDrive 'logs\WinDSC-*.log')
            $log = Get-Content -LiteralPath $run.Report.TranscriptPath -Raw
            $log | Should -Match 'Summary'
            $log | Should -Match 'Configuration applied successfully'
            $run.Output | Should -Match ([regex]::Escape("Log: $($run.Report.TranscriptPath)"))
        }

        It 'shows token values as *** in the log and the report' {
            $env:WinDscTestDirToken = $dirA
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = '#{WinDscTestDirToken}#' }))

            $run.ExitCode | Should -Be 0
            Test-Path -LiteralPath $dirA | Should -BeTrue
            $run.Report.Results[0].Name | Should -Be '***'
            $log = Get-Content -LiteralPath $run.Report.TranscriptPath -Raw
            $log | Should -Not -Match ([regex]::Escape($dirA))
            $log | Should -Match ([regex]::Escape("Directory '***': Changed"))
        }

        It 'writes the report and the log when nothing is applied, with the reason' {
            $blocks = New-Block @([pscustomobject]@{ Path = $dirA; Permissions = @([pscustomobject]@{ AccountName = 'Users'; Access = 'Reed' }) })
            $run = Invoke-Orchestrator $blocks

            $run.ExitCode | Should -Be 1
            $run.Report.Outcome | Should -Be 'NotApplied'
            $run.Report.Message | Should -Match ([regex]::Escape("Directories[0].Permissions[0].Access: 'Reed' is not valid"))
            Get-Content -LiteralPath $run.Report.TranscriptPath -Raw | Should -Match 'nothing was applied'

            $run = Invoke-Orchestrator -RawJson '{ not json'
            $run.ExitCode | Should -Be 1
            $run.Report.Outcome | Should -Be 'NotApplied'
            $run.Report.Message | Should -Match 'not valid JSON'
        }

        It 'reports Failed when a resource fails' {
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = "$($missingDrive):\WinDSC-test" }))
            $run.ExitCode | Should -Be 1
            $run.Report.Outcome | Should -Be 'Failed'
        }

        It 'writes the log under -WhatIf too' {
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -WhatIf
            Test-Path -LiteralPath $dirA | Should -BeFalse
            Get-Content -LiteralPath $run.Report.TranscriptPath -Raw | Should -Match 'would change'
        }

        It 'with -NoTranscript writes no log' {
            $countLogs = { @(Get-ChildItem -LiteralPath (Join-Path $TestDrive 'logs') -Filter 'WinDSC-*.log' -ErrorAction SilentlyContinue).Count }
            $before = & $countLogs
            $run = Invoke-Orchestrator (New-Block @([pscustomobject]@{ Path = $dirA })) -ExtraArguments '-NoTranscript'
            $run.ExitCode | Should -Be 0
            $run.Report.TranscriptPath | Should -BeNullOrEmpty
            & $countLogs | Should -Be $before
        }
    }
}

Describe 'order of the resources (review B26)' {

    It 'applies app pools, then certificates, then folders, then sites' {
        # Read the order of the steps from the script: running it needs IIS.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
        $steps = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-WinDSCStep'
                }, $true) | ForEach-Object {
                $index = [array]::IndexOf(@($_.CommandElements | ForEach-Object { "$_" }), '-ScriptName')
                $_.CommandElements[$index + 1].Value
            })
        # The first Ensure-Website.ps1 step is the server-wide settings; the last is the sites.
        $position = @{}
        for ($i = 0; $i -lt $steps.Count; $i++) { $position[$steps[$i]] = $i }

        $position['Ensure-AppPool.ps1'] | Should -BeLessThan $position['Ensure-Certs.ps1']
        $position['Ensure-Certs.ps1'] | Should -BeLessThan $position['Ensure-Directory.ps1']
        $position['Ensure-Directory.ps1'] | Should -BeLessThan $position['Ensure-Website.ps1']
    }
}
