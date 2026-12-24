<#
.SYNOPSIS
Runs one transfer with Edzio.TransferCli on both machines and writes result.json.
.DESCRIPTION
The sender and the receiver are both Edzio.TransferCli. No desktop app runs.
Source can be one file or a folder with subfolders. The CLI sends a folder
as "<folder name>/<relative path>".

HostToVm: the guest receiver starts with "guestcontrol start" (through
Invoke-GuestUia.ps1, action RunCli) and writes its code to --code-file. The
host polls for the code file with Wait-GuestFile, then runs the host sender.
VmToHost: the host receiver starts as a host process and writes its code to
--code-file. Then the guest sender runs with "guestcontrol run".

After the transfer the script compares the received tree with the source
hashes, checks the DONE lines of both CLIs (and with --transport lan or
webrtc, the channel type), collects the logs and deletes the received files.
Console output: one "[headless] ..." line per step and a final PASS or FAIL
line with the path of result.json. Exit code 0 or 1.
Needs $env:VM_PASS, except with -WhatIf.
.PARAMETER Direction
HostToVm or VmToHost.
.PARAMETER Transport
The --transport value of both CLIs: auto, lan or webrtc. The script does not
switch the NIC. For webrtc with a NAT guest, run Set-VmNetworkMode.ps1 first.
.PARAMETER Source
The file or folder to send. A host path for HostToVm, a guest path for VmToHost.
.PARAMETER OutDir
The folder for result.json, the CLI output and the logs.
.PARAMETER TimeoutSec
The CLI --timeout of both ends. The host waits 30 s more before it stops a CLI.
.PARAMETER Redact
Mask public IP addresses in the collected logs.
.PARAMETER WhatIf
Print the plan and the prerequisites. Run nothing that needs VM_PASS.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-HeadlessTransfer.ps1 -Direction HostToVm -Transport lan -Source C:\work\nested -OutDir C:\run\headless
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('HostToVm', 'VmToHost')][string]$Direction,
    [Parameter(Mandatory = $true)][ValidateSet('auto', 'lan', 'webrtc')][string]$Transport,
    [Parameter(Mandatory = $true)][string]$Source,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [ValidateRange(10, 3600)][int]$TimeoutSec = 300,
    [switch]$Redact,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'HarnessCore.psm1')
Import-Module (Join-Path $here 'VmHarness.psm1')
Import-Module (Join-Path $here 'ScenarioCore.psm1')
Import-Module (Join-Path $here 'ScenarioHost.psm1')

$runId = New-RunId
$name = 'headless-{0}-{1}' -f $Transport, $Direction
$expected = Get-ExpectedChannelForCliTransport -Transport $Transport
$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$resultPath = Join-Path $outFull 'result.json'
$grace = Get-CliGraceSec
$senderSide = 'host'
$receiverSide = 'vm'
if ($Direction -eq 'VmToHost') {
    $senderSide = 'vm'
    $receiverSide = 'host'
}
$guestWorkDir = '{0}\headless\{1}' -f $GuestHarnessDir, $runId
$guestInDir = $guestWorkDir + '\in'
$guestCodeFile = $guestWorkDir + '\code.txt'
$hostWorkDir = Join-Path $HostHarnessDir ('headless\{0}' -f $runId)
$hostInDir = Join-Path $hostWorkDir 'in'
$hostCodeFile = Join-Path $hostWorkDir 'code.txt'

function Write-Step {
    param([string]$Text)
    Write-Host ('[headless] {0}: {1}' -f $name, $Text)
}

$expectedText = 'any channel'
if ($null -ne $expected) { $expectedText = $expected }
Write-Step ('sender {0} CLI, receiver {1} CLI, --transport {2} (expect {3}), --timeout {4}, source {5}' -f $senderSide, $receiverSide, $Transport, $expectedText, $TimeoutSec, $Source)

if ($WhatIf) {
    $checks = @(Test-ScenarioPrerequisite -NeedHostCli -NoHostApp)
    if ($Direction -eq 'HostToVm') {
        $checks += [pscustomobject]@{ Name = 'host source exists'; Ok = (Test-Path -LiteralPath $Source); Detail = $Source }
    }
    foreach ($check in $checks) {
        $state = 'FAIL'
        if ($check.Ok) { $state = 'OK' }
        Write-Step ('prerequisite {0} {1}: {2}' -f $state, $check.Name, $check.Detail)
    }
    if ($Direction -eq 'HostToVm') { Write-Step ('would receive into guest {0}, code file {1}' -f $guestInDir, $guestCodeFile) }
    else { Write-Step ('would receive into host {0}, code file {1}' -f $hostInDir, $hostCodeFile) }
    Write-Step ('would write {0}' -f $resultPath)
    if (@($checks | Where-Object { -not $_.Ok }).Count -gt 0) { exit 1 }
    exit 0
}

$problems = New-Object System.Collections.Generic.List[string]
$extra = [ordered]@{
    scenario        = $name
    runId           = $runId
    outDir          = $outFull
    source          = $Source
    receivedOn      = $receiverSide
    expectedChannel = $expected
    senderExitCode  = $null
    receiverExitCode = $null
    senderDone      = $null
    receiverDone    = $null
    fileCount       = $null
    logCollection   = $null
}
$startTime = Get-Date
$since = $startTime.AddSeconds(-5)
$watch = [System.Diagnostics.Stopwatch]::StartNew()
$durationSec = 0
$vmLogsFresh = $false
$step = 'setup'
$receiverHandle = $null

function Add-Problem {
    param([string]$Text)
    $problems.Add($Text)
    Write-Step ('PROBLEM {0}' -f $Text)
}

function Add-CliResult {
    # Records one CLI run in the result and adds its problems.
    param([string]$Role, $Run, [string]$OutputName)
    $parsed = ConvertFrom-CliOutput -StdOut $Run.StdOut -StdErr $Run.StdErr
    $done = $null
    if ($null -ne $parsed.ChannelType) { $done = ('DONE {0} {1} {2}' -f $parsed.ChannelType, $parsed.Files, $parsed.Bytes) }
    $extra[$Role + 'ExitCode'] = $Run.ExitCode
    $extra[$Role + 'Done'] = $done
    $doneText = 'no DONE line'
    if ($null -ne $done) { $doneText = $done }
    Write-Step ('{0} CLI exit {1} ({2}), {3}; output in {4}' -f $Role, $Run.ExitCode, (Get-CliExitCodeName -ExitCode $Run.ExitCode), $doneText, (Join-Path $outFull ($OutputName + '.stdout.txt')))
    foreach ($problem in @(Get-CliProblem -Role $Role -ExitCode $Run.ExitCode -StdOut $Run.StdOut -StdErr $Run.StdErr -ExpectedChannel $expected -ExpectedFiles ([int]$extra.fileCount) -TimedOut:$Run.TimedOut)) {
        Add-Problem $problem
    }
    return $parsed
}

try {
    Assert-VmPassword
    New-Item -ItemType Directory -Path $outFull -Force | Out-Null
    # Earlier scenarios wrote to the same guest log folder. Archive those logs, so that none of their lines get into this run.
    Stop-GuestEdzioApp
    $vmLogsFresh = Move-GuestLogsToArchive -RunId ('{0}-headless' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Step ('guest logs archived, log folder empty: {0}' -f $vmLogsFresh)

    # 1. Source hashes, in the form that the receiver must have.
    $step = 'source hashes'
    if ($Direction -eq 'HostToVm') {
        $expectedHashes = Get-SourceHashMap -Path $Source
    }
    else {
        $hashResult = Invoke-GuestUiaAction -Action HashTree -Data @{ path = $Source } -Mode Hidden
        $expectedHashes = ConvertTo-HashMap -InputObject $hashResult.hashes
    }
    if ($expectedHashes.Count -eq 0) { throw ('the source has no files: {0}' -f $Source) }
    $extra.fileCount = $expectedHashes.Count
    Write-Step ('hashed {0} source files on the {1}' -f $expectedHashes.Count, $senderSide)

    if ($Direction -eq 'HostToVm') {
        # 2. Guest receiver, detached.
        $step = 'guest receiver start'
        New-GuestDirectory -GuestDirectory $guestInDir
        $receiveArguments = New-CliReceiveArgumentList -OutDir $guestInDir -Transport $Transport -TimeoutSec $TimeoutSec -CodeFile $guestCodeFile
        $receiveRequest = Send-GuestUiaRequest -Action RunCli -Data @{ arguments = $receiveArguments; timeoutSec = $TimeoutSec } -Mode Detached
        Write-Step ('guest receiver started (request {0})' -f $receiveRequest.RequestId)
        if (-not (Wait-GuestFile -GuestPath $guestCodeFile -TimeoutSec 90)) {
            throw ('the guest receiver wrote no code file in 90 s ({0})' -f $guestCodeFile)
        }
        $codeFolder = Join-Path $outFull 'guest-code'
        Copy-FromGuest -GuestPath $guestCodeFile -HostDirectory $codeFolder
        $code = ConvertFrom-CodeFileText -Text ([System.IO.File]::ReadAllText((Join-Path $codeFolder 'code.txt')))
        # The copy was only needed to read the code. Do not keep it in OutDir.
        Remove-Item -LiteralPath $codeFolder -Recurse -Force -ErrorAction SilentlyContinue
        if ($null -eq $code) { throw ('the guest code file has no code ({0})' -f $guestCodeFile) }
        Write-Step ('guest receiver code {0}' -f $code)

        # 3. Host sender.
        $step = 'host sender'
        $sendArguments = New-CliSendArgumentList -Path @($Source) -Code $code -Transport $Transport -TimeoutSec $TimeoutSec
        $send = Invoke-HostCli -Arguments $sendArguments -Name 'cli-send' -OutDir $outFull -TimeoutSec ($TimeoutSec + $grace)
        Add-CliResult -Role 'sender' -Run $send -OutputName 'cli-send' | Out-Null

        # 4. Guest receiver result.
        $step = 'guest receiver result'
        $receive = Wait-GuestUiaResult -Request $receiveRequest -Kind result -TimeoutSec ($TimeoutSec + $grace + 30)
        if ($null -eq $receive.PSObject.Properties['exitCode']) {
            throw ('guest RunCli failed before the CLI ran: {0}' -f $receive.error)
        }
        $receiveRun = [pscustomobject]@{ ExitCode = [int]$receive.exitCode; StdOut = [string]$receive.stdout; StdErr = [string]$receive.stderr; TimedOut = [bool]$receive.timedOut }
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $outFull 'cli-receive.stdout.txt'), $receiveRun.StdOut, $utf8)
        [System.IO.File]::WriteAllText((Join-Path $outFull 'cli-receive.stderr.txt'), $receiveRun.StdErr, $utf8)
        Add-CliResult -Role 'receiver' -Run $receiveRun -OutputName 'cli-receive' | Out-Null
        $durationSec = $watch.Elapsed.TotalSeconds

        # 5. Compare.
        $step = 'hash compare'
        $hashResult = Invoke-GuestUiaAction -Action HashFolder -Data @{ folder = $guestInDir } -Mode Hidden
        $actual = ConvertTo-HashMap -InputObject $hashResult.hashes
    }
    else {
        # 2. Host receiver.
        $step = 'host receiver start'
        New-Item -ItemType Directory -Path $hostInDir -Force | Out-Null
        $receiveArguments = New-CliReceiveArgumentList -OutDir $hostInDir -Transport $Transport -TimeoutSec $TimeoutSec -CodeFile $hostCodeFile
        $receiverHandle = Start-HostCli -Arguments $receiveArguments -Name 'cli-receive' -OutDir $outFull
        Write-Step ('host receiver started, pid {0}' -f $receiverHandle.Process.Id)
        if (-not (Wait-HostFile -Path $hostCodeFile -TimeoutSec 90 -Process $receiverHandle.Process)) {
            throw ('the host receiver wrote no code file ({0})' -f $hostCodeFile)
        }
        $code = ConvertFrom-CodeFileText -Text ([System.IO.File]::ReadAllText($hostCodeFile))
        if ($null -eq $code) { throw ('the host code file has no code ({0})' -f $hostCodeFile) }
        Write-Step ('host receiver code {0}' -f $code)

        # 3. Guest sender.
        $step = 'guest sender'
        $sendArguments = New-CliSendArgumentList -Path @($Source) -Code $code -Transport $Transport -TimeoutSec $TimeoutSec
        $send = Invoke-GuestCli -Arguments $sendArguments -Name 'cli-send' -OutDir $outFull -TimeoutSec $TimeoutSec
        Add-CliResult -Role 'sender' -Run $send -OutputName 'cli-send' | Out-Null

        # 4. Host receiver result.
        $step = 'host receiver result'
        $receiveRun = Wait-HostCli -Handle $receiverHandle -TimeoutSec ($TimeoutSec + $grace)
        $receiverHandle = $null
        Add-CliResult -Role 'receiver' -Run $receiveRun -OutputName 'cli-receive' | Out-Null
        $durationSec = $watch.Elapsed.TotalSeconds

        # 5. Compare.
        $step = 'hash compare'
        $actual = Get-FileTreeHashMap -Root $hostInDir
    }
    $hashProblems = @(Compare-FileHashMap -Expected $expectedHashes -Actual $actual)
    foreach ($problem in $hashProblems) { Add-Problem ('received files on the {0}: {1}' -f $receiverSide, $problem) }
    if ($hashProblems.Count -eq 0) { Write-Step ('all {0} received files match the source hashes' -f $expectedHashes.Count) }
}
catch {
    Add-Problem ('{0} failed: {1}' -f $step, $_.Exception.Message)
}
finally {
    if ($durationSec -eq 0) { $durationSec = $watch.Elapsed.TotalSeconds }
    if ($null -ne $receiverHandle) {
        # The host receiver still runs after a failure. Stop it and keep its output.
        try { Wait-HostCli -Handle $receiverHandle -TimeoutSec 1 | Out-Null } catch { }
    }
    # Delete the received files on both machines.
    try {
        if (-not [string]::IsNullOrEmpty($env:VM_PASS)) { Remove-GuestDirectory -GuestDirectory $guestWorkDir }
    }
    catch {
        Add-Problem ('delete the guest folder {0} failed: {1}' -f $guestWorkDir, $_.Exception.Message)
    }
    if (Test-Path -LiteralPath $hostWorkDir) {
        Remove-Item -LiteralPath $hostWorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Step 'deleted the received files'
}

# 6. Logs and channel type.
$channelSender = $null
$channelReceiver = $null
try {
    $logs = Invoke-EdzioLogCollection -OutDir $outFull -Since $since -VmLogsAreFresh:$vmLogsFresh -Redact:$Redact
    foreach ($line in $logs.Lines) { Write-Step $line }
    $extra.logCollection = ('exit {0}' -f $logs.ExitCode)
    if ($logs.ExitCode -ne 0) { Add-Problem ('Get-EdzioLogs.ps1 exit {0}: a log copy failed (see the [logs] lines)' -f $logs.ExitCode) }
    $senderCheck = Test-ChannelType -Side ('sender log ({0}-run.log)' -f $senderSide) -LogText (Read-RunLog -OutDir $outFull -Name ('{0}-run.log' -f $senderSide)) -Expected $expected
    $receiverCheck = Test-ChannelType -Side ('receiver log ({0}-run.log)' -f $receiverSide) -LogText (Read-RunLog -OutDir $outFull -Name ('{0}-run.log' -f $receiverSide)) -Expected $expected
    $channelSender = $senderCheck.Observed
    $channelReceiver = $receiverCheck.Observed
    foreach ($problem in @($senderCheck.Problems) + @($receiverCheck.Problems)) { Add-Problem $problem }
    if ($null -ne $channelSender -and $null -ne $channelReceiver -and $channelSender -ne $channelReceiver) {
        Add-Problem ('the sender log shows {0} but the receiver log shows {1}' -f $channelSender, $channelReceiver)
    }
    Write-Step ('channel in logs: sender {0}, receiver {1}, expected {2}' -f $channelSender, $channelReceiver, $expectedText)
}
catch {
    Add-Problem ('log check failed: {0}' -f $_.Exception.Message)
}

$transportName = 'auto'
if ($Transport -eq 'lan') { $transportName = 'Lan' }
if ($Transport -eq 'webrtc') { $transportName = 'WebRtc' }
$result = New-TransferResult -Transport $transportName -Direction $Direction -SenderMode 'cli' -ReceiverMode 'cli' `
    -SenderTransportArg $Transport -ChannelSender $channelSender -ChannelReceiver $channelReceiver `
    -DurationSec $durationSec -Problems $problems.ToArray() -Extra $extra
try {
    Write-JsonFile -InputObject $result -Path $resultPath
}
catch {
    Write-Step ('could not write {0}: {1}' -f $resultPath, $_.Exception.Message)
}
$maskFailed = $false
if ($Redact) {
    # After the last write: result.json and the cli-*.txt files are masked too.
    try {
        $maskedCount = Protect-TextFileTree -Folder $outFull
        Write-Step ('-Redact: masked public IP addresses in {0} text file(s) under {1}' -f $maskedCount, $outFull)
    }
    catch {
        $maskFailed = $true
        Write-Step ('FAIL -Redact: {0}' -f $_.Exception.Message)
    }
}
foreach ($line in @(Format-ScenarioLine -Prefix 'headless' -Name $name -Result $result -ResultPath $resultPath)) { Write-Host $line }
if ($result.ok -and -not $maskFailed) { exit 0 }
exit 1
