# Pester 3.4 tests for Get-EdzioLogs.ps1. The script runs in a child
# powershell.exe with LOCALAPPDATA in $TestDrive, VM_PASS unset and a
# VBoxManage path that does not exist. The test needs no VM.
$scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Get-EdzioLogs.ps1'

Describe 'Get-EdzioLogs.ps1 when the VM log copy fails' {
    $savedLocal = $env:LOCALAPPDATA
    $savedPass = $env:VM_PASS
    $savedVbox = $env:VBOX_MSI_INSTALL_PATH
    try {
        $local = Join-Path $TestDrive 'local'
        $logDir = Join-Path $local 'Edzio\logs'
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        $logText = @(
            'Edzio started at 2026-12-19 10:00:00',
            '10:00:01.000 [INF] [WebRtc] candidate:1 1 udp 1 203.0.113.7 5000 typ srflx',
            '10:00:02.000 [INF] [Lan] Racing TCP connect to 192.168.1.21'
        ) -join "`n"
        Set-Content -LiteralPath (Join-Path $logDir 'edzio-2026-12-19.log') -Value $logText

        $outDir = Join-Path $TestDrive 'out'
        $env:LOCALAPPDATA = $local
        $env:VM_PASS = $null
        $env:VBOX_MSI_INSTALL_PATH = Join-Path $TestDrive 'novbox'

        $output = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -OutDir $outDir -Since '2026-12-19 09:00:00' -Redact 2>&1 | ForEach-Object { [string]$_ })
        $exitCode = $LASTEXITCODE

        It 'exits with code 1 and reports the failed VM copy' {
            $exitCode | Should Be 1
            ($output -join "`n") | Should Match '\[logs\] FAILED VM log copy: VM_PASS is not set'
        }

        It 'still masks public addresses in the copied host log' {
            $copied = Get-Content -LiteralPath (Join-Path $outDir 'host\edzio-2026-12-19.log') -Raw
            $copied | Should Match 'x\.x\.x\.x'
            $copied | Should Not Match '203\.0\.113\.7'
            $copied | Should Match '192\.168\.1\.21'
        }

        It 'still writes and masks host-run.log' {
            $run = Get-Content -LiteralPath (Join-Path $outDir 'host-run.log') -Raw
            $run | Should Match '^Edzio started at 2026-12-19 10:00:00'
            $run | Should Not Match '203\.0\.113\.7'
        }

        It 'does not write vm-run.log' {
            Test-Path -LiteralPath (Join-Path $outDir 'vm-run.log') | Should Be $false
        }
    }
    finally {
        $env:LOCALAPPDATA = $savedLocal
        $env:VM_PASS = $savedPass
        $env:VBOX_MSI_INSTALL_PATH = $savedVbox
    }
}

Describe 'Get-EdzioLogs.ps1 VM run log with -VmLogsAreFresh' {
    $savedLocal = $env:LOCALAPPDATA
    $savedPass = $env:VM_PASS
    $savedVbox = $env:VBOX_MSI_INSTALL_PATH
    try {
        $local = Join-Path $TestDrive 'local2'
        New-Item -ItemType Directory -Path (Join-Path $local 'Edzio\logs') -Force | Out-Null
        $outDir = Join-Path $TestDrive 'out2'
        $vmDir = Join-Path $outDir 'vm'
        New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
        # The VM clock is behind the host clock: the header is older than Since.
        Set-Content -LiteralPath (Join-Path $vmDir 'edzio-2026-12-19.log') -Value "Edzio started at 2026-12-19 09:00:00`n09:00:01.000 [INF] [ReceiveVM] Channel established: MultiWebRtcChannel"
        $env:LOCALAPPDATA = $local
        $env:VM_PASS = $null
        $env:VBOX_MSI_INSTALL_PATH = Join-Path $TestDrive 'novbox'

        $fresh = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -OutDir $outDir -Since '2026-12-19 10:00:00' -VmLogsAreFresh 2>&1 | ForEach-Object { [string]$_ })

        It 'takes the VM run log from its first launch header, whatever the host clock says' {
            (Get-Content -LiteralPath (Join-Path $outDir 'vm-run.log') -Raw) | Should Match 'Channel established: MultiWebRtcChannel'
        }

        Remove-Item -LiteralPath (Join-Path $outDir 'vm-run.log')
        $stale = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -OutDir $outDir -Since '2026-12-19 10:00:00' 2>&1 | ForEach-Object { [string]$_ })

        It 'without -VmLogsAreFresh a header before the cut is not used and no vm-run.log is written' {
            Test-Path -LiteralPath (Join-Path $outDir 'vm-run.log') | Should Be $false
            ($stale -join "`n") | Should Match 'WARNING no launch header'
        }
    }
    finally {
        $env:LOCALAPPDATA = $savedLocal
        $env:VM_PASS = $savedPass
        $env:VBOX_MSI_INSTALL_PATH = $savedVbox
    }
}
