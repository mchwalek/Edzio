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
