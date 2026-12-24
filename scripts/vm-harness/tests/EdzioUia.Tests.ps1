# Pester 3.4 tests for the parts of EdzioUia.psm1 that need no desktop.
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'EdzioUia.psm1'
Import-Module $modulePath -Force

Describe 'Save-EdzioCrashEvidence' {
    $since = (Get-Date).AddMinutes(-10)

    $root = Join-Path $TestDrive 'wer'
    $newDir = Join-Path $root 'AppCrash_Edzio.Desktop.ex_new'
    $oldDir = Join-Path $root 'AppCrash_Edzio.Desktop.ex_old'
    $otherDir = Join-Path $root 'AppCrash_Other.exe_new'
    foreach ($dir in @($newDir, $oldDir, $otherDir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'Report.wer') -Value ('report ' + (Split-Path -Leaf $dir))
    }
    $old = (Get-Date).AddDays(-2)
    (Get-Item -LiteralPath (Join-Path $oldDir 'Report.wer')).LastWriteTime = $old
    (Get-Item -LiteralPath $oldDir).LastWriteTime = $old

    Mock -ModuleName EdzioUia Get-WinEvent {
        @(
            [pscustomobject]@{ TimeCreated = (Get-Date); ProviderName = 'Application Error'; Id = 1000; Message = 'Faulting application name: Edzio.Desktop.exe' },
            [pscustomobject]@{ TimeCreated = (Get-Date); ProviderName = 'Application Error'; Id = 1000; Message = 'Faulting application name: notepad.exe' }
        )
    }

    $outDir = Join-Path $TestDrive 'out'
    $path = Save-EdzioCrashEvidence -Since $since -OutDir $outDir -WerRoot @($root, (Join-Path $TestDrive 'missing'))

    It 'returns a new folder below OutDir' {
        Test-Path -LiteralPath $path -PathType Container | Should Be $true
        (Split-Path -Parent $path) | Should Be $outDir
    }

    It 'writes only the events that name Edzio.Desktop to events.txt' {
        $text = [System.IO.File]::ReadAllText((Join-Path $path 'events.txt'))
        $text | Should Match 'Edzio\.Desktop\.exe'
        $text | Should Not Match 'notepad'
    }

    It 'copies Report.wer of new Edzio.Desktop crash folders only' {
        Test-Path -LiteralPath (Join-Path $path 'AppCrash_Edzio.Desktop.ex_new\Report.wer') | Should Be $true
        Test-Path -LiteralPath (Join-Path $path 'AppCrash_Edzio.Desktop.ex_old') | Should Be $false
        Test-Path -LiteralPath (Join-Path $path 'AppCrash_Other.exe_new') | Should Be $false
    }

    It 'keeps the original evidence' {
        Test-Path -LiteralPath (Join-Path $newDir 'Report.wer') | Should Be $true
    }

    It 'writes a "copy failed" line when a report cannot be copied' {
        Mock -ModuleName EdzioUia Copy-Item { throw 'access denied (test)' }
        $path3 = Save-EdzioCrashEvidence -Since $since -OutDir (Join-Path $TestDrive 'out3') -WerRoot @($root)
        $text = [System.IO.File]::ReadAllText((Join-Path $path3 'events.txt'))
        $text | Should Match 'copy failed: access denied \(test\)'
    }

    It 'writes "none found" when there is no report and no event' {
        Mock -ModuleName EdzioUia Get-WinEvent { }
        $empty = Join-Path $TestDrive 'empty'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $path2 = Save-EdzioCrashEvidence -Since $since -OutDir (Join-Path $TestDrive 'out2') -WerRoot @($empty)
        $text = [System.IO.File]::ReadAllText((Join-Path $path2 'events.txt'))
        $text | Should Match 'none found'
        $text | Should Match 'No matching Application event log entries'
    }
}
