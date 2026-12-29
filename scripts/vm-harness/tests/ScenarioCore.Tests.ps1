# Pester 3.4 tests for ScenarioCore.psm1.
# The tests do not need the VM, VM_PASS or the CLI. Some tests write files to TestDrive.
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ScenarioCore.psm1'
Import-Module $modulePath -Force

Describe 'Get-ScenarioName' {
    It 'gives the folder name with a lowercase transport' {
        Get-ScenarioName -Transport Lan -Direction HostToVm | Should Be 'lan-HostToVm'
        Get-ScenarioName -Transport WebRtc -Direction VmToHost | Should Be 'webrtc-VmToHost'
    }
}

Describe 'Get-ExpectedChannelType' {
    It 'gives TcpTransferChannel for Lan and MultiWebRtcChannel for WebRtc' {
        Get-ExpectedChannelType -Transport Lan | Should Be 'TcpTransferChannel'
        Get-ExpectedChannelType -Transport WebRtc | Should Be 'MultiWebRtcChannel'
    }
}

Describe 'Get-CliTransportArg' {
    It 'gives auto for Lan in both directions' {
        Get-CliTransportArg -Transport Lan -Direction HostToVm | Should Be 'auto'
        Get-CliTransportArg -Transport Lan -Direction VmToHost | Should Be 'auto'
    }
    It 'gives auto for WebRtc HostToVm' {
        Get-CliTransportArg -Transport WebRtc -Direction HostToVm | Should Be 'auto'
    }
    It 'gives webrtc for WebRtc VmToHost' {
        Get-CliTransportArg -Transport WebRtc -Direction VmToHost | Should Be 'webrtc'
    }
}

Describe 'Get-ExpectedChannelForCliTransport' {
    It 'maps lan and webrtc to a channel type and auto to null' {
        Get-ExpectedChannelForCliTransport -Transport lan | Should Be 'TcpTransferChannel'
        Get-ExpectedChannelForCliTransport -Transport webrtc | Should Be 'MultiWebRtcChannel'
        Get-ExpectedChannelForCliTransport -Transport auto | Should BeNullOrEmpty
    }
}

Describe 'New-CliSendArgumentList' {
    It 'puts the paths after send and always adds --transport and --timeout' {
        $list = @(New-CliSendArgumentList -Path 'C:\a b\x.bin', 'C:\y.bin' -Code 'ABC234' -Transport auto -TimeoutSec 120)
        ($list -join '|') | Should Be 'send|C:\a b\x.bin|C:\y.bin|--code|ABC234|--transport|auto|--timeout|120'
    }
}

Describe 'New-CliReceiveArgumentList' {
    It 'adds --code-file only when it is given' {
        $without = @(New-CliReceiveArgumentList -OutDir 'C:\in' -Transport lan -TimeoutSec 60)
        ($without -join '|') | Should Be 'receive|--out|C:\in|--transport|lan|--timeout|60'
        $with = @(New-CliReceiveArgumentList -OutDir 'C:\in' -Transport webrtc -TimeoutSec 300 -CodeFile 'C:\code.txt')
        ($with -join '|') | Should Be 'receive|--out|C:\in|--transport|webrtc|--timeout|300|--code-file|C:\code.txt'
    }
}

Describe 'ConvertFrom-CliOutput' {
    It 'reads the CODE and DONE lines' {
        $parsed = ConvertFrom-CliOutput -StdOut "CODE ABC234`r`nDONE TcpTransferChannel 4 6599680`r`n" -StdErr ''
        $parsed.Code | Should Be 'ABC234'
        $parsed.ChannelType | Should Be 'TcpTransferChannel'
        $parsed.Files | Should Be 4
        $parsed.Bytes | Should Be 6599680
        $parsed.Error | Should BeNullOrEmpty
    }
    It 'keeps the last ERROR line from stderr' {
        $parsed = ConvertFrom-CliOutput -StdOut '' -StdErr "ERROR 3 first`nERROR 7 timed out after 120 s`n"
        $parsed.Error | Should Be 'ERROR 7 timed out after 120 s'
        $parsed.ChannelType | Should BeNullOrEmpty
    }
    It 'accepts null output' {
        $parsed = ConvertFrom-CliOutput -StdOut $null -StdErr $null
        $parsed.Code | Should BeNullOrEmpty
    }
}

Describe 'Get-CliExitCodeName' {
    It 'names the known exit codes' {
        Get-CliExitCodeName -ExitCode 4 | Should Be 'join failed (invalid or expired code)'
        Get-CliExitCodeName -ExitCode 7 | Should Be 'timeout'
    }
    It 'names exit code 1 as an unexpected failure' {
        Get-CliExitCodeName -ExitCode 1 | Should Be 'unexpected failure'
    }
    It 'names an unknown exit code' {
        Get-CliExitCodeName -ExitCode 99 | Should Be 'unknown exit code'
    }
}

Describe 'Get-CliProblem' {
    It 'gives nothing for a good run' {
        @(Get-CliProblem -Role sender -ExitCode 0 -StdOut 'DONE TcpTransferChannel 4 10' -StdErr '' -ExpectedChannel TcpTransferChannel -ExpectedFiles 4).Count | Should Be 0
    }
    It 'reports a non-zero exit code with the meaning and the ERROR line' {
        $problems = @(Get-CliProblem -Role sender -ExitCode 5 -StdOut '' -StdErr 'ERROR 5 no channel')
        $problems.Count | Should Be 1
        $problems[0] | Should Be 'sender CLI exit 5 (channel failed): ERROR 5 no channel'
    }
    It 'reports exit 0 without a DONE line' {
        $problems = @(Get-CliProblem -Role receiver -ExitCode 0 -StdOut 'CODE ABC234' -StdErr '')
        $problems[0] | Should Be 'receiver CLI exit 0 but no DONE line on stdout'
    }
    It 'reports a wrong channel type and a wrong file count' {
        $problems = @(Get-CliProblem -Role sender -ExitCode 0 -StdOut 'DONE MultiWebRtcChannel 3 10' -StdErr '' -ExpectedChannel TcpTransferChannel -ExpectedFiles 4)
        $problems.Count | Should Be 2
        $problems[0] | Should Be 'sender CLI DONE shows MultiWebRtcChannel, expected TcpTransferChannel'
        $problems[1] | Should Be 'sender CLI DONE shows 3 files, expected 4'
    }
    It 'accepts any channel when ExpectedChannel is empty' {
        @(Get-CliProblem -Role sender -ExitCode 0 -StdOut 'DONE MultiWebRtcChannel 1 10' -StdErr '' -ExpectedChannel $null).Count | Should Be 0
    }
    It 'reports a host timeout and not the exit code' {
        $problems = @(Get-CliProblem -Role sender -ExitCode -1 -StdOut '' -StdErr '' -TimedOut)
        $problems.Count | Should Be 1
        $problems[0] | Should Match 'did not exit before the host timeout'
    }
}

Describe 'Test-ChannelType' {
    It 'gives the last channel type and no problem when it is the expected one' {
        $check = Test-ChannelType -Side 'sender' -LogText "x Channel established: TcpTransferChannel`n" -Expected TcpTransferChannel
        $check.Observed | Should Be 'TcpTransferChannel'
        @($check.Problems).Count | Should Be 0
    }
    It 'reports a wrong channel type' {
        $check = Test-ChannelType -Side 'receiver' -LogText 'Channel established: MultiWebRtcChannel' -Expected TcpTransferChannel
        $check.Observed | Should Be 'MultiWebRtcChannel'
        @($check.Problems)[0] | Should Be 'receiver: channel MultiWebRtcChannel, expected TcpTransferChannel'
    }
    It 'reports a log without a channel line' {
        $check = Test-ChannelType -Side 'sender' -LogText 'nothing here' -Expected TcpTransferChannel
        $check.Observed | Should BeNullOrEmpty
        @($check.Problems)[0] | Should Match 'no "Channel established" line'
    }
    It 'reports a missing run log' {
        $check = Test-ChannelType -Side 'sender' -LogText $null -Expected TcpTransferChannel
        @($check.Problems)[0] | Should Match 'no run log'
    }
    It 'accepts any channel when Expected is empty' {
        $check = Test-ChannelType -Side 'sender' -LogText 'Channel established: MultiWebRtcChannel' -Expected ''
        @($check.Problems).Count | Should Be 0
    }
}

Describe 'New-TransferResult' {
    It 'is ok without problems and keeps the property order' {
        $result = New-TransferResult -Transport Lan -Direction HostToVm -SenderMode cli -ReceiverMode ui -SenderTransportArg auto `
            -ChannelSender TcpTransferChannel -ChannelReceiver TcpTransferChannel -DurationSec 12.345 -Problems @() -Extra @{ zeta = 1; alpha = 2 }
        $result.ok | Should Be $true
        $result.durationSec | Should Be 12.3
        $names = @($result.PSObject.Properties | ForEach-Object { $_.Name })
        ($names -join ',') | Should Be 'transport,direction,ok,channelSender,channelReceiver,durationSec,problems,senderMode,receiverMode,senderTransportArg,alpha,zeta'
    }
    It 'is not ok with a problem and ignores empty problem lines' {
        $result = New-TransferResult -Transport WebRtc -Direction VmToHost -SenderMode cli -ReceiverMode ui -Problems @('', 'hash mismatch: a.bin')
        $result.ok | Should Be $false
        @($result.problems).Count | Should Be 1
    }
}

Describe 'New-SkippedTransferResult' {
    It 'gives a failed result with the reason' {
        $result = New-SkippedTransferResult -Transport WebRtc -Direction VmToHost -Reason 'HostToVm failed'
        $result.ok | Should Be $false
        @($result.problems)[0] | Should Be 'not run: HostToVm failed'
        $result.senderTransportArg | Should Be 'webrtc'
        $result.scenario | Should Be 'webrtc-VmToHost'
    }
}

Describe 'Get-RoundTripPlan' {
    It 'runs Lan before WebRtc and HostToVm before VmToHost' {
        $plan = @(Get-RoundTripPlan -Transport WebRtc, Lan)
        ($plan | ForEach-Object { $_.Name }) -join ',' | Should Be 'lan-HostToVm,lan-VmToHost,webrtc-HostToVm,webrtc-VmToHost'
    }
    It 'gives only the selected transport' {
        $plan = @(Get-RoundTripPlan -Transport WebRtc)
        $plan.Count | Should Be 2
        $plan[0].Transport | Should Be 'WebRtc'
    }
}

Describe 'New-RoundTripSummary and Format-RoundTripFinalLine' {
    $start = Get-Date '2026-12-19T10:00:00'
    $pass = [pscustomobject]@{ ok = $true }
    $fail = [pscustomobject]@{ ok = $false }

    It 'is ok when every scenario passed and the NIC is bridged' {
        $summary = New-RoundTripSummary -RunId r1 -StartedAt $start -Scenarios @($pass, $pass) -NicRestored $true
        $summary.ok | Should Be $true
        $summary.startedAt | Should Be '2026-12-19T10:00:00'
        Format-RoundTripFinalLine -Scenarios @($pass, $pass, $pass, $pass) -Planned 4 -NicRestored $true | Should Be 'RESULT: PASS'
    }
    It 'fails when the NIC is not restored' {
        (New-RoundTripSummary -RunId r1 -StartedAt $start -Scenarios @($pass) -NicRestored $false).ok | Should Be $false
        Format-RoundTripFinalLine -Scenarios @($pass, $pass, $pass, $pass) -Planned 4 -NicRestored $false | Should Be 'RESULT: FAIL (0 of 4 scenarios failed; the VM NIC is not bridged)'
    }
    It 'fails without scenarios' {
        (New-RoundTripSummary -RunId r1 -StartedAt $start -Scenarios @() -NicRestored $true).ok | Should Be $false
    }
    It 'counts failed and missing scenarios' {
        Format-RoundTripFinalLine -Scenarios @($pass, $fail) -Planned 4 -NicRestored $true | Should Be 'RESULT: FAIL (3 of 4 scenarios failed)'
    }
}

Describe 'Format-ScenarioLine' {
    It 'gives one PASS line' {
        $result = [pscustomobject]@{ ok = $true; channelSender = 'TcpTransferChannel'; channelReceiver = 'TcpTransferChannel'; durationSec = 3.2; problems = @() }
        $lines = @(Format-ScenarioLine -Prefix roundtrip -Name lan-HostToVm -Result $result -ResultPath 'C:\r.json')
        $lines.Count | Should Be 1
        $lines[0] | Should Be '[roundtrip] PASS lan-HostToVm: sender=TcpTransferChannel receiver=TcpTransferChannel, 3.2 s'
    }
    It 'gives a FAIL line with the detail path and one line for each problem' {
        $result = [pscustomobject]@{ ok = $false; channelSender = $null; channelReceiver = 'TcpTransferChannel'; durationSec = 1; problems = @('p1', 'p2') }
        $lines = @(Format-ScenarioLine -Prefix transfer -Name lan-VmToHost -Result $result -ResultPath 'C:\r.json')
        $lines.Count | Should Be 3
        $lines[0] | Should Be '[transfer] FAIL lan-VmToHost: 2 problem(s), sender=(none) receiver=TcpTransferChannel, detail: C:\r.json'
        $lines[2] | Should Be '[transfer]   lan-VmToHost: p2'
    }
}

Describe 'UI smoke helpers' {
    $passCheck = [pscustomobject]@{ Page = 'Home'; Check = 'loads'; Ok = $true; Detail = 'ok' }
    $failCheck = [pscustomobject]@{ Page = 'Send'; Check = 'picker'; Ok = $false; Detail = 'app exited (exit code -1)' }
    $notRunning = [pscustomobject]@{ Page = 'Receive'; Check = 'code'; Ok = $false; Detail = 'app not running' }
    $goodTransfer = [pscustomobject]@{ ok = $true }

    It 'formats a check line' {
        Format-UiSmokeCheckLine -Machine host -Check $passCheck | Should Be '[ui-smoke] PASS host Home: loads - ok'
        Format-UiSmokeCheckLine -Machine vm -Check $failCheck | Should Be '[ui-smoke] FAIL vm Send: picker - app exited (exit code -1)'
    }
    It 'finds only the check where the app exited' {
        $crashed = @(Get-CrashedCheck -Checks @($passCheck, $failCheck, $notRunning))
        $crashed.Count | Should Be 1
        $crashed[0].Page | Should Be 'Send'
    }
    It 'counts failed checks and a failed or missing transfer' {
        Get-UiSmokeFailureCount -HostChecks @($passCheck) -VmChecks @($passCheck) -Transfer $goodTransfer | Should Be 0
        Get-UiSmokeFailureCount -HostChecks @($failCheck) -VmChecks @($notRunning) -Transfer $null | Should Be 3
    }
    It 'gives the final line' {
        Format-UiSmokeFinalLine -FailedCount 0 | Should Be 'UI SMOKE: PASS'
        Format-UiSmokeFinalLine -FailedCount 2 -CrashCount 1 | Should Be 'UI SMOKE: FAIL (2 checks failed)'
        Format-UiSmokeFinalLine -FailedCount 0 -CrashCount 1 | Should Be 'UI SMOKE: FAIL (1 crash(es) recorded)'
    }
    It 'makes a summary that is ok only without failures and crashes' {
        $start = Get-Date '2026-12-19T10:00:00'
        (New-UiSmokeSummary -RunId r -StartedAt $start -HostChecks @($passCheck) -VmChecks @($passCheck) -Transfer $goodTransfer -Crashes @()).ok | Should Be $true
        $crash = [pscustomobject]@{ machine = 'vm'; check = 'Send: picker'; evidencePath = 'C:\x' }
        (New-UiSmokeSummary -RunId r -StartedAt $start -HostChecks @($passCheck) -VmChecks @($passCheck) -Transfer $goodTransfer -Crashes @($crash)).ok | Should Be $false
        (New-UiSmokeSummary -RunId r -StartedAt $start -HostChecks @() -VmChecks @($passCheck) -Transfer $goodTransfer).ok | Should Be $false
    }
    It 'makes a failed check' {
        $check = New-FailedCheck -Page App -Check 'ran' -Detail 'boom'
        $check.Ok | Should Be $false
        Format-UiSmokeCheckLine -Machine vm -Check $check | Should Be '[ui-smoke] FAIL vm App: ran - boom'
    }
}

Describe 'ConvertFrom-CodeFileText' {
    It 'reads a bare code and a CODE line' {
        ConvertFrom-CodeFileText -Text "ABC234`r`n" | Should Be 'ABC234'
        ConvertFrom-CodeFileText -Text 'CODE XYZ789' | Should Be 'XYZ789'
    }
    It 'gives null for empty or other text' {
        ConvertFrom-CodeFileText -Text '' | Should BeNullOrEmpty
        ConvertFrom-CodeFileText -Text 'ERROR 3 failed' | Should BeNullOrEmpty
    }
}

Describe 'Write-JsonFile and Read-JsonFile' {
    It 'writes UTF-8 without BOM, leaves no temporary file and reads it back' {
        $path = Join-Path $TestDrive 'sub\r.json'
        # Non-ASCII text without non-ASCII characters in this source file.
        $text = 'za' + [char]0x017C + [char]0x00F3 + [char]0x0142 + [char]0x0107
        Write-JsonFile -InputObject ([pscustomobject]@{ ok = $true; name = $text }) -Path $path
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes[0] -eq 0xEF) | Should Be $false
        Test-Path ($path + '.tmp') | Should Be $false
        $read = Read-JsonFile -Path $path
        $read.ok | Should Be $true
        $read.name | Should Be $text
    }
    It 'replaces an existing file' {
        $path = Join-Path $TestDrive 'r2.json'
        Write-JsonFile -InputObject @{ v = 1 } -Path $path
        Write-JsonFile -InputObject @{ v = 2 } -Path $path
        (Read-JsonFile -Path $path).v | Should Be 2
    }
}

Describe 'ConvertTo-HashMap' {
    It 'converts a JSON object and keeps null values' {
        $map = ConvertTo-HashMap -InputObject (ConvertFrom-Json '{ "a.bin": "ab", "b.bin": null }')
        $map['a.bin'] | Should Be 'ab'
        $map.ContainsKey('b.bin') | Should Be $true
        $map['b.bin'] | Should BeNullOrEmpty
    }
    It 'gives an empty map for null' {
        (ConvertTo-HashMap -InputObject $null).Count | Should Be 0
    }
}

Describe 'Get-FileTreeHashMap and Get-SourceHashMap' {
    $root = Join-Path $TestDrive 'nested'
    New-Item -ItemType Directory -Path (Join-Path $root 'sub\deeper') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $root 'top.txt'), 'top')
    [System.IO.File]::WriteAllText((Join-Path $root 'sub\deeper\low.txt'), 'low')
    $topHash = (Get-FileHash -LiteralPath (Join-Path $root 'top.txt') -Algorithm SHA256).Hash.ToLowerInvariant()

    It 'maps relative paths with forward slashes to lowercase hashes' {
        $map = Get-FileTreeHashMap -Root $root
        $map.Count | Should Be 2
        $map['top.txt'] | Should Be $topHash
        $map.ContainsKey('sub/deeper/low.txt') | Should Be $true
    }
    It 'adds the prefix' {
        $map = Get-FileTreeHashMap -Root $root -Prefix 'nested'
        $map.ContainsKey('nested/sub/deeper/low.txt') | Should Be $true
    }
    It 'gives an empty map for a missing folder' {
        (Get-FileTreeHashMap -Root (Join-Path $TestDrive 'none')).Count | Should Be 0
    }
    It 'names folder files "<folder name>/<relative path>"' {
        $map = Get-SourceHashMap -Path $root
        $map['nested/top.txt'] | Should Be $topHash
    }
    It 'names a single file by its name' {
        $map = Get-SourceHashMap -Path (Join-Path $root 'top.txt')
        $map.Count | Should Be 1
        $map['top.txt'] | Should Be $topHash
    }
    It 'throws for a missing source' {
        { Get-SourceHashMap -Path (Join-Path $TestDrive 'missing') } | Should Throw 'does not exist'
    }
}

Describe 'Get-FolderTreeList' {
    $root = Join-Path $TestDrive 'dirs'
    New-Item -ItemType Directory -Path (Join-Path $root 'b\deeper') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'a-empty') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $root 'b\file.txt'), 'x')

    It 'lists the root and every folder below it, empty folders included, sorted' {
        $dirs = @(Get-FolderTreeList -Root $root -Prefix 'dirs')
        ($dirs -join '|') | Should Be 'dirs|dirs/a-empty|dirs/b|dirs/b/deeper'
    }
    It 'uses "." for the root without a prefix' {
        $dirs = @(Get-FolderTreeList -Root $root)
        ($dirs -join '|') | Should Be '.|a-empty|b|b/deeper'
    }
    It 'gives strings that @() does not wrap a second time' {
        $dirs = @(Get-FolderTreeList -Root $root)
        $dirs.Count | Should Be 4
        $dirs[0].GetType().Name | Should Be 'String'
    }
    It 'gives nothing for a missing folder' {
        @(Get-FolderTreeList -Root (Join-Path $TestDrive 'none')).Count | Should Be 0
    }
}

Describe 'Compare-FolderList' {
    It 'gives no problems when every expected folder is present' {
        @(Compare-FolderList -Expected @('t', 't/empty') -Actual @('t', 't/empty', 't/extra')).Count | Should Be 0
    }
    It 'names each missing folder' {
        $problems = @(Compare-FolderList -Expected @('t', 't/empty', 't/sub/empty-too') -Actual @('t'))
        ($problems -join '|') | Should Be 'missing folder: t/empty|missing folder: t/sub/empty-too'
    }
    It 'ignores case' {
        @(Compare-FolderList -Expected @('T/Empty') -Actual @('t/empty')).Count | Should Be 0
    }
    It 'reports every expected folder when the received tree is missing' {
        $problems = @(Compare-FolderList -Expected @('t') -Actual @())
        $problems.Count | Should Be 1
        $problems[0] | Should Be 'missing folder: t'
    }
}

Describe 'Guest command line helpers' {
    It 'makes a request id that the guest script accepts' {
        New-GuestRequestId -Action PageSmoke | Should Match '^pagesmoke-\d{14}-[0-9a-f]{4}$'
    }
    It 'makes a schtasks command line within 261 characters' {
        $id = New-GuestRequestId -Action PageSmoke
        $line = Get-GuestUiaCommandLine -GuestHarnessDir 'C:\Users\vboxuser\EdzioHarness' -RequestId $id
        $line | Should Be ('C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\Users\vboxuser\EdzioHarness\Invoke-GuestUia.ps1 -RequestId ' + $id)
        ($line.Length -le 261) | Should Be $true
    }
    It 'rejects a request id with other characters' {
        { Get-GuestUiaCommandLine -GuestHarnessDir 'C:\h' -RequestId 'a b' } | Should Throw
    }
}

Describe 'Resolve-GuestCliExitCode' {
    It 'removes the 32 that VBoxManage adds when the stderr line confirms it' {
        Resolve-GuestCliExitCode -ExitCode 39 -StdErr 'ERROR 7 timed out after 120 s while opening the transfer channel' | Should Be 7
    }
    It 'keeps a code that the stderr line does not confirm' {
        Resolve-GuestCliExitCode -ExitCode 39 -StdErr 'ERROR 5 channel failed' | Should Be 39
        Resolve-GuestCliExitCode -ExitCode 39 -StdErr '' | Should Be 39
    }
    It 'keeps 0 and small codes' {
        Resolve-GuestCliExitCode -ExitCode 0 -StdErr '' | Should Be 0
        Resolve-GuestCliExitCode -ExitCode 7 -StdErr 'ERROR 7 x' | Should Be 7
    }
}
