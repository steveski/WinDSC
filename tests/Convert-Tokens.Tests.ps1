BeforeAll {
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Convert-Tokens.ps1'
}

Describe 'Convert-Tokens.ps1' {

    BeforeEach {
        $file = Join-Path $TestDrive 'config.json'
        Set-Content -Path $file -Value '{"a":"#{WinDscTestTokA}#","b":"#{WinDscTestTokB}#","a2":"#{WinDscTestTokA}#"}'
        $env:WinDscTestTokA = 'valueA'
        Remove-Item Env:\WinDscTestTokB -ErrorAction SilentlyContinue
    }

    AfterEach {
        Remove-Item Env:\WinDscTestTokA, Env:\WinDscTestTokB -ErrorAction SilentlyContinue
    }

    It 'replaces every occurrence of a token from an environment variable' {
        $env:WinDscTestTokB = 'valueB'
        & $script -TargetPath $file 6>$null

        $json = Get-Content $file -Raw | ConvertFrom-Json
        $json.a  | Should -Be 'valueA'
        $json.a2 | Should -Be 'valueA'
        $json.b  | Should -Be 'valueB'
    }

    It 'prefers -Values over environment variables' {
        $env:WinDscTestTokB = 'fromEnv'
        & $script -TargetPath $file -Values @{ WinDscTestTokB = 'fromValues' } 6>$null

        (Get-Content $file -Raw | ConvertFrom-Json).b | Should -Be 'fromValues'
    }

    It 'by default leaves a missing token in place and still writes the others' {
        & $script -TargetPath $file 3>$null 6>$null

        $json = Get-Content $file -Raw | ConvertFrom-Json
        $json.a | Should -Be 'valueA'
        $json.b | Should -Be '#{WinDscTestTokB}#'
    }

    It 'with -FailOnMissing exits 1 and changes no files (review B13)' {
        $before = Get-Content $file -Raw
        & $script -TargetPath $file -FailOnMissing 2>$null 3>$null 6>$null

        $LASTEXITCODE | Should -Be 1
        Get-Content $file -Raw | Should -Be $before
    }

    It 'with -FailOnMissing and every value present writes the file' {
        $env:WinDscTestTokB = 'valueB'
        & $script -TargetPath $file -FailOnMissing 6>$null

        (Get-Content $file -Raw | ConvertFrom-Json).b | Should -Be 'valueB'
    }

    It 'escapes \ and " in values so a .json file stays valid (review B23)' {
        $env:WinDscTestTokA = 'DOMAIN\svc'
        $env:WinDscTestTokB = 'pa"ss'
        & $script -TargetPath $file 6>$null

        $json = Get-Content $file -Raw | ConvertFrom-Json
        $json.a | Should -BeExactly 'DOMAIN\svc'
        $json.b | Should -BeExactly 'pa"ss'
    }

    It 'with -NoJsonEscape inserts values as they are' {
        $env:WinDscTestTokB = 'x\y'
        & $script -TargetPath $file -NoJsonEscape 6>$null

        [System.IO.File]::ReadAllText($file) | Should -Match ([regex]::Escape('"b":"x\y"'))
    }

    It 'writes UTF-8 without a byte order mark and keeps non-ASCII text' {
        [System.IO.File]::WriteAllText($file, ('{"a":"#{WinDscTestTokA}#","name":"Zo' + [char]0x00EB + '"}'), (New-Object System.Text.UTF8Encoding $false))
        & $script -TargetPath $file 6>$null

        $bytes = [System.IO.File]::ReadAllBytes($file)
        $bytes[0] | Should -Be ([byte][char]'{')
        ([System.IO.File]::ReadAllText($file) | ConvertFrom-Json).name | Should -BeExactly ('Zo' + [char]0x00EB)
    }

    It 'with -FailOnMissing on a folder writes nothing if any file has a missing token' {
        $folder = Join-Path $TestDrive 'folder'
        New-Item -ItemType Directory -Path $folder | Out-Null
        Set-Content -Path (Join-Path $folder 'good.json') -Value '{"a":"#{WinDscTestTokA}#"}'
        Set-Content -Path (Join-Path $folder 'bad.json')  -Value '{"b":"#{WinDscTestTokB}#"}'

        & $script -TargetPath $folder -FailOnMissing 2>$null 3>$null 6>$null

        $LASTEXITCODE | Should -Be 1
        Get-Content (Join-Path $folder 'good.json') -Raw | Should -Match ([regex]::Escape('#{WinDscTestTokA}#'))
    }
}
