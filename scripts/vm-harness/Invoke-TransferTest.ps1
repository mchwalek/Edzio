<#
.SYNOPSIS
Runs one transfer scenario between the host and the VM and writes result.json.
.DESCRIPTION
The receiver is always the desktop app (UI). By default the sender is
Edzio.TransferCli: on the host it runs as a host process, in the guest it runs
through "guestcontrol run". The sender --transport is "auto" for Lan and for
WebRtc HostToVm, and "webrtc" for WebRtc VmToHost. With -UiSender the sender
is the desktop Send page with the real file picker.

Steps: hash the source files; restart the receiver app, read its download
folder and get a pairing code; run the sender; wait for the sender and the
receiver; hash the received files and compare; stop both apps; collect the
logs (Get-EdzioLogs.ps1 -Since); check "Channel established: <type>" in both
run logs (TcpTransferChannel for Lan, MultiWebRtcChannel for WebRtc) and the
CLI DONE line. On a failure during the transfer the script saves host.png and
vm.png to OutDir.

The script does not switch the NIC. Invoke-RoundTrip.ps1 does that. The
script does not delete the received files: the caller does that.
Console output: one "[transfer] ..." line per step, and a final PASS or FAIL
line with the problems and the path of result.json. Exit code 0 or 1 (no exit
with -PassThru).
Needs $env:VM_PASS, except with -WhatIf.
.PARAMETER Transport
Lan or WebRtc. Selects the expected channel type and the CLI --transport.
.PARAMETER Direction
HostToVm or VmToHost.
.PARAMETER SourceFolder
The folder of the files to send. A guest path for VmToHost.
.PARAMETER FileNames
The names of the files in SourceFolder.
.PARAMETER SendFolder
The optional name of a folder in SourceFolder. The sender sends it with the
files, as one folder item (CLI path, or the folder picker of the Send page).
The script then also compares the hashes of every file in the received tree
and checks that each folder of the source tree, empty folders included, is
in the received tree.
.PARAMETER OutDir
The folder for result.json, the logs, the CLI output and the screenshots.
.PARAMETER TimeoutSec
The CLI --timeout and the base of every wait. Default: 120 for Lan, 300 for WebRtc.
.PARAMETER UiSender
Send with the desktop Send page and the real file picker, not with the CLI.
.PARAMETER Redact
Mask public IP addresses in the collected logs.
.PARAMETER PassThru
Return the result object and do not exit. Invoke-RoundTrip.ps1 and
Invoke-UiSmoke.ps1 use it.
.PARAMETER RestoreNicFirst
For a WebRtc scenario that Invoke-RoundTrip.ps1 runs with the VM NIC on NAT.
When the script is stopped (Ctrl+C), the finally block restores the NIC to
bridged before the slow cleanup. A normal end or a failure does not touch the NIC.
.PARAMETER WhatIf
Print the plan and the prerequisites. Run nothing that needs VM_PASS.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-TransferTest.ps1 -Transport Lan -Direction HostToVm -SourceFolder C:\work\src -FileNames a.bin,b.bin -OutDir C:\run\lan-HostToVm
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string]$Transport,
    [Parameter(Mandatory = $true)][ValidateSet('HostToVm', 'VmToHost')][string]$Direction,
    [Parameter(Mandatory = $true)][string]$SourceFolder,
    [Parameter(Mandatory = $true)][string[]]$FileNames,
    [string]$SendFolder = '',
    [Parameter(Mandatory = $true)][string]$OutDir,
    [int]$TimeoutSec = 0,
    [switch]$UiSender,
    [switch]$Redact,
    [switch]$PassThru,
    [switch]$RestoreNicFirst,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'HarnessCore.psm1')
Import-Module (Join-Path $here 'VmHarness.psm1')
Import-Module (Join-Path $here 'ScenarioCore.psm1')
Import-Module (Join-Path $here 'ScenarioHost.psm1')
Import-Module (Join-Path $here 'EdzioUia.psm1')

# FileNames can arrive as one comma-separated string through powershell.exe -File.
$FileNames = @($FileNames | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })

if ($TimeoutSec -le 0) {
    if ($Transport -eq 'Lan') { $TimeoutSec = 120 } else { $TimeoutSec = 300 }
}
$scenario = Get-ScenarioName -Transport $Transport -Direction $Direction
$expected = Get-ExpectedChannelType -Transport $Transport
$senderMode = 'cli'
$transportArg = Get-CliTransportArg -Transport $Transport -Direction $Direction
if ($UiSender) {
    $senderMode = 'ui'
    $transportArg = ''
}
$senderSide = 'host'
$receiverSide = 'vm'
if ($Direction -eq 'VmToHost') {
    $senderSide = 'vm'
    $receiverSide = 'host'
}
$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$resultPath = Join-Path $outFull 'result.json'
$grace = Get-CliGraceSec

function Write-Step {
    param([string]$Text)
    Write-Host ('[transfer] {0}: {1}' -f $scenario, $Text)
}

$senderText = 'CLI --transport {0}' -f $transportArg
if ($UiSender) { $senderText = 'desktop Send page with the file picker' }
$folderText = ''
if (-not [string]::IsNullOrEmpty($SendFolder)) { $folderText = (' and folder {0}' -f $SendFolder) }
Write-Step ('sender {0} ({1}), receiver {2} (desktop Receive page), expect {3}, timeout {4} s, {5} files{6} from {7}' -f $senderSide, $senderText, $receiverSide, $expected, $TimeoutSec, $FileNames.Count, $folderText, $SourceFolder)

if ($WhatIf) {
    $checks = @(Test-ScenarioPrerequisite -NeedHostCli:(-not $UiSender -and $Direction -eq 'HostToVm'))
    foreach ($check in $checks) {
        $state = 'FAIL'
        if ($check.Ok) { $state = 'OK' }
        Write-Step ('prerequisite {0} {1}: {2}' -f $state, $check.Name, $check.Detail)
    }
    Write-Step ('would write {0}' -f $resultPath)
    if (@($checks | Where-Object { -not $_.Ok }).Count -gt 0) { exit 1 }
    exit 0
}

$problems = New-Object System.Collections.Generic.List[string]
$extra = [ordered]@{
    scenario        = $scenario
    outDir          = $outFull
    fileNames       = [string[]]$FileNames
    sendFolder      = $SendFolder
    sourceFolder    = $SourceFolder
    receivedOn      = $receiverSide
    receivedFolder  = $null
    expectedChannel = $expected
    cliExitCode     = $null
    cliDone         = $null
    crashEvidence   = $null
    crashMachine    = $null
    logCollection   = $null
}
$startTime = Get-Date
# The guest clock can differ a little from the host clock. Cut the logs from 5 s before the start.
$since = $startTime.AddSeconds(-5)
$watch = [System.Diagnostics.Stopwatch]::StartNew()
$durationSec = 0
$hostApp = $null
$hostWindow = $null
$vmLogsFresh = $false
$step = 'setup'
# True until the try block ends or fails with an exception. Still true in the finally block after Ctrl+C.
$interrupted = $true
$senderFailed = $false

function Add-Problem {
    param([string]$Text)
    $problems.Add($Text)
    Write-Step ('PROBLEM {0}' -f $Text)
}

function Save-HostCrash {
    # Saves host crash evidence to OutDir and records it. A failed save is recorded as "(not saved: ...)".
    $path = Invoke-CrashEvidenceSave -Save { Save-EdzioCrashEvidence -Since $startTime -OutDir $outFull -WaitSec 30 }
    $extra.crashEvidence = $path
    $extra.crashMachine = 'host'
    Write-Host ('[transfer] CRASH host evidence: {0} (see #28)' -f $path)
}

function Save-GuestCrash {
    param([string]$RequestId)
    $path = Invoke-CrashEvidenceSave -Save { Copy-GuestCrashEvidence -RequestId $RequestId -HostDirectory (Join-Path $outFull 'vm-crash') }
    $extra.crashEvidence = $path
    $extra.crashMachine = 'vm'
    Write-Host ('[transfer] CRASH vm evidence: {0} (see #28)' -f $path)
}

function Test-HostAppExited {
    if ($null -eq $hostApp) { return $false }
    $hostApp.Refresh()
    return $hostApp.HasExited
}

try {
    Assert-VmPassword
    New-Item -ItemType Directory -Path $outFull -Force | Out-Null

    # 1. Source hashes.
    $step = 'source hashes'
    if ($Direction -eq 'HostToVm') {
        $sourceHashes = Get-FileHashMap -Folder $SourceFolder -FileNames $FileNames
    }
    else {
        $hashResult = Invoke-GuestUiaAction -Action HashFiles -Data @{ folder = $SourceFolder; fileNames = $FileNames } -Mode Hidden
        $sourceHashes = ConvertTo-HashMap -InputObject $hashResult.hashes
    }
    $missing = @($sourceHashes.Keys | Where-Object { $null -eq $sourceHashes[$_] })
    if ($missing.Count -gt 0) { throw ('source files missing on the {0}: {1}' -f $senderSide, ($missing -join ', ')) }
    $sourceDirs = @()
    if (-not [string]::IsNullOrEmpty($SendFolder)) {
        if ($Direction -eq 'HostToVm') {
            $treePath = Join-Path $SourceFolder $SendFolder
            if (-not (Test-Path -LiteralPath $treePath -PathType Container)) { throw ('source folder missing on the host: {0}' -f $treePath) }
            $treeHashes = Get-SourceHashMap -Path $treePath
            $sourceDirs = @(Get-FolderTreeList -Root $treePath -Prefix $SendFolder)
        }
        else {
            $treePath = '{0}\{1}' -f $SourceFolder.TrimEnd('\'), $SendFolder
            $treeResult = Invoke-GuestUiaAction -Action HashTree -Data @{ path = $treePath } -Mode Hidden
            $treeHashes = ConvertTo-HashMap -InputObject $treeResult.hashes
            $dirResult = Invoke-GuestUiaAction -Action ListDirs -Data @{ folder = $treePath; prefix = $SendFolder } -Mode Hidden
            $sourceDirs = @($dirResult.dirs | ForEach-Object { [string]$_ })
        }
        if ($sourceDirs.Count -eq 0) { throw ('source folder missing on the {0}: {1}' -f $senderSide, $treePath) }
        foreach ($key in @($treeHashes.Keys)) { $sourceHashes[$key] = $treeHashes[$key] }
    }
    Write-Step ('hashed {0} source files and listed {1} source folders on the {2}' -f $sourceHashes.Count, $sourceDirs.Count, $senderSide)

    # 2. Receiver: fresh app launch, download folder, pairing code.
    $step = 'receiver start'
    $receiveRequest = $null
    Write-Step 'stop the guest app'
    Stop-GuestEdzioApp
    # Earlier scenarios wrote to the same guest log folder. Archive those logs, so that none of their lines get into this run.
    $vmLogsFresh = Move-GuestLogsToArchive -RunId ('{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $Scenario)
    Write-Step ('guest logs archived, log folder empty: {0}' -f $vmLogsFresh)
    if ($Direction -eq 'HostToVm') {
        Write-Step 'start the VM receiver (scheduled task, Receive action)'
        $receiveRequest = Send-GuestUiaRequest -Action Receive -Data @{ restartApp = $true; timeoutSec = $TimeoutSec + 60 } -Mode Interactive
        $codeResult = Wait-GuestUiaResult -Request $receiveRequest -Kind code -TimeoutSec 180
        if (-not $codeResult.ok) { throw ('VM receiver: {0}' -f $codeResult.error) }
        $code = [string]$codeResult.code
        $extra.receivedFolder = [string]$codeResult.downloadLocation
    }
    else {
        Write-Step ('start the host receiver app {0}' -f $HostExePath)
        $hostApp = Invoke-WithoutVmPassword { Start-EdzioApp -ExePath $HostExePath }
        $hostWindow = Get-EdzioWindow -ProcessId $hostApp.Id -TimeoutSec 10
        $extra.receivedFolder = Get-EdzioDownloadLocation -Window $hostWindow
        $code = Start-EdzioReceive -Window $hostWindow
    }
    Write-Step ('receiver code {0}, download folder {1}' -f $code, $extra.receivedFolder)

    # 3. Sender.
    $step = 'sender'
    if (-not $UiSender) {
        if ($Direction -eq 'HostToVm') {
            $paths = @($FileNames | ForEach-Object { Join-Path $SourceFolder $_ })
            if (-not [string]::IsNullOrEmpty($SendFolder)) { $paths += (Join-Path $SourceFolder $SendFolder) }
            $cliArguments = New-CliSendArgumentList -Path $paths -Code $code -Transport $transportArg -TimeoutSec $TimeoutSec
            Write-Step ('run the host CLI: send {0} paths --transport {1} --timeout {2}' -f $paths.Count, $transportArg, $TimeoutSec)
            $cli = Invoke-HostCli -Arguments $cliArguments -Name 'cli-send' -OutDir $outFull -TimeoutSec ($TimeoutSec + $grace)
        }
        else {
            $paths = @($FileNames | ForEach-Object { '{0}\{1}' -f $SourceFolder.TrimEnd('\'), $_ })
            if (-not [string]::IsNullOrEmpty($SendFolder)) { $paths += ('{0}\{1}' -f $SourceFolder.TrimEnd('\'), $SendFolder) }
            $cliArguments = New-CliSendArgumentList -Path $paths -Code $code -Transport $transportArg -TimeoutSec $TimeoutSec
            Write-Step ('run the guest CLI: send {0} paths --transport {1} --timeout {2}' -f $paths.Count, $transportArg, $TimeoutSec)
            $cli = Invoke-GuestCli -Arguments $cliArguments -Name 'cli-send' -OutDir $outFull -TimeoutSec $TimeoutSec
        }
        $parsed = ConvertFrom-CliOutput -StdOut $cli.StdOut -StdErr $cli.StdErr
        $extra.cliExitCode = $cli.ExitCode
        if ($null -ne $parsed.ChannelType) { $extra.cliDone = ('DONE {0} {1} {2}' -f $parsed.ChannelType, $parsed.Files, $parsed.Bytes) }
        $doneText = 'no DONE line'
        if ($null -ne $extra.cliDone) { $doneText = $extra.cliDone }
        Write-Step ('sender CLI exit {0} ({1}), {2}; output in {3}' -f $cli.ExitCode, (Get-CliExitCodeName -ExitCode $cli.ExitCode), $doneText, (Join-Path $outFull 'cli-send.stdout.txt'))
        foreach ($problem in @(Get-CliProblem -Role 'sender' -ExitCode $cli.ExitCode -StdOut $cli.StdOut -StdErr $cli.StdErr -ExpectedChannel $expected -ExpectedFiles $sourceHashes.Count -TimedOut:$cli.TimedOut)) {
            Add-Problem $problem
        }
    }
    elseif ($Direction -eq 'HostToVm') {
        Write-Step 'start the host sender app and send with the file picker'
        try {
            $hostApp = Invoke-WithoutVmPassword { Start-EdzioApp -ExePath $HostExePath }
            $hostWindow = Get-EdzioWindow -ProcessId $hostApp.Id -TimeoutSec 10
            Start-EdzioSend -ProcessId $hostApp.Id -Window $hostWindow -Folder $SourceFolder -FileNames $FileNames -FolderName $SendFolder -Code $code
            Wait-EdzioSendComplete -Window $hostWindow -TimeoutSec $TimeoutSec
            Write-Step 'host Send page shows "Transfer complete!"'
        }
        catch {
            if (Test-HostAppExited) {
                Add-Problem 'app exited during the send (see #28 if it followed the file picker)'
                Save-HostCrash
            }
            else {
                Add-Problem ('host UI sender: {0}' -f $_.Exception.Message)
            }
            $senderFailed = $true
        }
    }
    else {
        Write-Step 'start the VM sender app and send with the file picker'
        Invoke-GuestUiaAction -Action StartApp -Mode Interactive -TimeoutSec 120 | Out-Null
        $send = Invoke-GuestUiaAction -Action Send -Data @{ folder = $SourceFolder; fileNames = $FileNames; folderName = $SendFolder; code = $code; timeoutSec = $TimeoutSec } -Mode Interactive -TimeoutSec ($TimeoutSec + 180) -NoThrow
        if (-not $send.ok) {
            $crash = $send.PSObject.Properties['crashEvidence']
            if ($null -ne $crash -and $null -ne $crash.Value) {
                Add-Problem 'app exited during the send (see #28 if it followed the file picker)'
                Save-GuestCrash -RequestId $send.requestId
            }
            else {
                Add-Problem ('VM UI sender: {0}' -f $send.error)
            }
            $senderFailed = $true
        }
        else {
            Write-Step 'VM Send page shows "Transfer complete!"'
        }
    }

    # 4. Receiver completion.
    $step = 'receiver completion'
    if ($problems.Count -gt 0) { $senderFailed = $true }
    # When the sender already failed, the receiver gets a short wait only.
    $failedWaitSec = 15
    $receiverWaitSec = $TimeoutSec + 30
    $guestWaitSec = $TimeoutSec + 90
    if ($senderFailed) {
        $receiverWaitSec = $failedWaitSec
        $guestWaitSec = $failedWaitSec
        Write-Step ('the sender failed, so the receiver wait is {0} s' -f $failedWaitSec)
    }
    if ($Direction -eq 'HostToVm') {
        $final = Wait-GuestUiaResult -Request $receiveRequest -Kind result -TimeoutSec $guestWaitSec
        if ($final.ok) {
            Write-Step 'VM Receive page shows "Transfer Complete!"'
        }
        else {
            $crash = $final.PSObject.Properties['crashEvidence']
            if ($null -ne $crash -and $null -ne $crash.Value) {
                Add-Problem ('VM receiver app exited: {0}' -f $final.error)
                Save-GuestCrash -RequestId $receiveRequest.RequestId
            }
            else {
                Add-Problem ('VM UI receiver: {0}' -f $final.error)
            }
        }
    }
    else {
        try {
            Wait-EdzioReceiveComplete -Window $hostWindow -TimeoutSec $receiverWaitSec
            Write-Step 'host Receive page shows "Transfer Complete!"'
        }
        catch {
            Add-Problem ('host UI receiver: {0}' -f $_.Exception.Message)
            if (Test-HostAppExited) { Save-HostCrash }
        }
    }
    $durationSec = $watch.Elapsed.TotalSeconds

    # 5. Compare the received files with the source.
    $step = 'hash compare'
    if ($Direction -eq 'HostToVm') {
        $hashResult = Invoke-GuestUiaAction -Action HashFiles -Data @{ folder = $extra.receivedFolder; fileNames = $FileNames } -Mode Hidden
        $actual = ConvertTo-HashMap -InputObject $hashResult.hashes
    }
    else {
        $actual = Get-FileHashMap -Folder $extra.receivedFolder -FileNames $FileNames
    }
    $receivedDirs = @()
    if (-not [string]::IsNullOrEmpty($SendFolder)) {
        if ($Direction -eq 'HostToVm') {
            $receivedTree = '{0}\{1}' -f ([string]$extra.receivedFolder).TrimEnd('\'), $SendFolder
            $treeResult = Invoke-GuestUiaAction -Action HashFolder -Data @{ folder = $receivedTree; prefix = $SendFolder } -Mode Hidden
            $treeActual = ConvertTo-HashMap -InputObject $treeResult.hashes
            $dirResult = Invoke-GuestUiaAction -Action ListDirs -Data @{ folder = $receivedTree; prefix = $SendFolder } -Mode Hidden
            $receivedDirs = @($dirResult.dirs | ForEach-Object { [string]$_ })
        }
        else {
            $receivedTree = Join-Path $extra.receivedFolder $SendFolder
            $treeActual = Get-FileTreeHashMap -Root $receivedTree -Prefix $SendFolder
            $receivedDirs = @(Get-FolderTreeList -Root $receivedTree -Prefix $SendFolder)
        }
        foreach ($key in @($treeActual.Keys)) { $actual[$key] = $treeActual[$key] }
    }
    $hashProblems = @(Compare-FileHashMap -Expected $sourceHashes -Actual $actual)
    foreach ($problem in $hashProblems) { Add-Problem ('received files on the {0}: {1}' -f $receiverSide, $problem) }
    if ($hashProblems.Count -eq 0) { Write-Step ('all {0} received files match the source hashes' -f $sourceHashes.Count) }
    if (-not [string]::IsNullOrEmpty($SendFolder)) {
        $dirProblems = @(Compare-FolderList -Expected $sourceDirs -Actual $receivedDirs)
        foreach ($problem in $dirProblems) { Add-Problem ('received tree on the {0}: {1}' -f $receiverSide, $problem) }
        if ($dirProblems.Count -eq 0) { Write-Step ('all {0} source folders, empty folders included, are in the received tree' -f $sourceDirs.Count) }
    }
    $interrupted = $false
}
catch {
    $interrupted = $false
    Add-Problem ('{0} failed: {1}' -f $step, $_.Exception.Message)
}
finally {
    if ($interrupted -and $RestoreNicFirst) {
        # Ctrl+C: the NIC comes before screenshots and the guest app stop, which are slow.
        Write-Step 'interrupted: restore the VM NIC to bridged first'
        $nicResult = Invoke-NicRestoreFirst
        if ($nicResult.NicRestored) { Write-Step ('the VM NIC is bridged again, guest IP {0}' -f $nicResult.Ip) }
        else { Write-Step ('FAILED to restore the VM NIC: {0}. Run Set-VmNetworkMode.ps1 -Mode Bridged.' -f $nicResult.Error) }
    }
    if ($durationSec -eq 0) { $durationSec = $watch.Elapsed.TotalSeconds }
    if ($problems.Count -gt 0) {
        foreach ($line in @(Save-ScenarioScreenshot -OutDir $outFull)) { Write-Step $line }
    }
    try {
        if ($null -ne $hostApp) { Stop-EdzioApp -ExePath $HostExePath }
    }
    catch {
        Add-Problem ('stop the host app failed: {0}' -f $_.Exception.Message)
    }
    try {
        if (-not [string]::IsNullOrEmpty($env:VM_PASS)) { Stop-GuestEdzioApp }
    }
    catch {
        Add-Problem ('stop the guest app failed: {0}' -f $_.Exception.Message)
    }
    Write-Step 'stopped both apps'
}

# 6. Logs.
$channelSender = $null
$channelReceiver = $null
try {
    $logs = Invoke-EdzioLogCollection -OutDir $outFull -Since $since -VmLogsAreFresh:$vmLogsFresh -Redact:$Redact
    foreach ($line in $logs.Lines) { Write-Step $line }
    $extra.logCollection = ('exit {0}' -f $logs.ExitCode)
    if ($logs.ExitCode -ne 0) { Add-Problem ('Get-EdzioLogs.ps1 exit {0}: a log copy failed (see the [logs] lines)' -f $logs.ExitCode) }

    # 7. Channel type in both run logs.
    $senderLog = Read-RunLog -OutDir $outFull -Name ('{0}-run.log' -f $senderSide)
    $receiverLog = Read-RunLog -OutDir $outFull -Name ('{0}-run.log' -f $receiverSide)
    $senderCheck = Test-ChannelType -Side ('sender log ({0}-run.log)' -f $senderSide) -LogText $senderLog -Expected $expected
    $receiverCheck = Test-ChannelType -Side ('receiver log ({0}-run.log)' -f $receiverSide) -LogText $receiverLog -Expected $expected
    $channelSender = $senderCheck.Observed
    $channelReceiver = $receiverCheck.Observed
    foreach ($problem in @($senderCheck.Problems) + @($receiverCheck.Problems)) { Add-Problem $problem }
    Write-Step ('channel in logs: sender {0}, receiver {1}, expected {2}' -f $channelSender, $channelReceiver, $expected)
}
catch {
    Add-Problem ('log check failed: {0}' -f $_.Exception.Message)
}

$result = New-TransferResult -Transport $Transport -Direction $Direction -SenderMode $senderMode -ReceiverMode 'ui' `
    -SenderTransportArg $transportArg -ChannelSender $channelSender -ChannelReceiver $channelReceiver `
    -DurationSec $durationSec -Problems $problems.ToArray() -Extra $extra
try {
    Write-JsonFile -InputObject $result -Path $resultPath
}
catch {
    Write-Step ('could not write {0}: {1}' -f $resultPath, $_.Exception.Message)
}
foreach ($line in @(Format-ScenarioLine -Prefix 'transfer' -Name $scenario -Result $result -ResultPath $resultPath)) { Write-Host $line }

if ($PassThru) { return $result }
if ($result.ok) { exit 0 }
exit 1
