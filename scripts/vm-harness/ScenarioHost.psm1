# Host-side helpers for the transfer scenario scripts.
# Windows PowerShell 5.1. Only the host imports this module.
#
# The guest request protocol: the host writes requests\<id>.json to the guest
# harness folder and starts Invoke-GuestUia.ps1 -RequestId <id> in the guest.
# The guest script writes results\<id>.json (and, for Receive,
# results\<id>.code.json first). The host polls for the file and copies it back.

Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot 'VmHarness.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScenarioCore.psm1')

$script:VmName = 'Win10'
$script:CliExeName = 'Edzio.TransferCli.exe'
$script:LocalWorkDir = Join-Path ([System.IO.Path]::GetTempPath()) 'edzio-harness'
# Extra seconds that the host waits after the CLI --timeout before it stops the CLI.
$script:CliGraceSec = 30

function Get-LocalWorkDir {
    if (-not (Test-Path -LiteralPath $script:LocalWorkDir)) {
        New-Item -ItemType Directory -Path $script:LocalWorkDir -Force | Out-Null
    }
    return $script:LocalWorkDir
}

function Get-GuestRequestPath {
    <#
    .SYNOPSIS
    Returns the guest path of a request or result file.
    .DESCRIPTION
    Kind "request" is requests\<id>.json. Kind "result" is results\<id>.json.
    Kind "code" is results\<id>.code.json. Kind "log" is results\<id>.log.
    Kind "crash" is the folder results\<id>-crash.
    .EXAMPLE
    Get-GuestRequestPath -RequestId receive-20261219120000-ab12 -Kind code
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$RequestId,
        [Parameter(Mandatory = $true)][ValidateSet('request', 'result', 'code', 'log', 'crash')][string]$Kind
    )
    switch ($Kind) {
        'request' { return ('{0}\requests\{1}.json' -f $GuestHarnessDir, $RequestId) }
        'result' { return ('{0}\results\{1}.json' -f $GuestHarnessDir, $RequestId) }
        'code' { return ('{0}\results\{1}.code.json' -f $GuestHarnessDir, $RequestId) }
        'log' { return ('{0}\results\{1}.log' -f $GuestHarnessDir, $RequestId) }
        'crash' { return ('{0}\results\{1}-crash' -f $GuestHarnessDir, $RequestId) }
    }
}

function Send-GuestUiaRequest {
    <#
    .SYNOPSIS
    Writes a request for Invoke-GuestUia.ps1 to the guest and starts the script.
    .DESCRIPTION
    Mode Interactive starts the script in the session of the logged-in guest
    user (scheduled task), for actions that drive the UI. Mode Hidden runs it
    with "guestcontrol run" and waits for it. Mode Detached starts it with
    "guestcontrol start" and does not wait.
    Returns { RequestId; Action; Mode; GuestProcess }. GuestProcess is the
    guestcontrol result for Mode Hidden, else $null.
    .EXAMPLE
    $request = Send-GuestUiaRequest -Action PageSmoke -Data @{} -Mode Interactive
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [hashtable]$Data = @{},
        [Parameter(Mandatory = $true)][ValidateSet('Interactive', 'Hidden', 'Detached')][string]$Mode,
        [int]$TimeoutSec = 120
    )
    $requestId = New-GuestRequestId -Action $Action
    $request = [ordered]@{ action = $Action }
    foreach ($key in ($Data.Keys | Sort-Object)) { $request[$key] = $Data[$key] }

    $localFile = Join-Path (Get-LocalWorkDir) ($requestId + '.json')
    Write-JsonFile -InputObject ([pscustomobject]$request) -Path $localFile
    try {
        Copy-ToGuest -Source $localFile -GuestDirectory ('{0}\requests' -f $GuestHarnessDir)
    }
    finally {
        Remove-Item -LiteralPath $localFile -Force -ErrorAction SilentlyContinue
    }

    $powershell = Get-GuestPowerShellPath
    $scriptArguments = @(Get-GuestPowerShellArgument) + @('-File', ('{0}\Invoke-GuestUia.ps1' -f $GuestHarnessDir), '-RequestId', $requestId)
    $guestProcess = $null
    switch ($Mode) {
        'Interactive' {
            $commandLine = Get-GuestUiaCommandLine -GuestHarnessDir $GuestHarnessDir -RequestId $requestId
            Start-GuestInteractive -CommandLine $commandLine -TaskName ('EdzioHarness-' + $requestId)
        }
        'Hidden' {
            $guestProcess = Invoke-GuestProcess -Exe $powershell -Arguments $scriptArguments -TimeoutSec $TimeoutSec
        }
        'Detached' {
            $vboxArguments = @('guestcontrol', $script:VmName, 'start', '--exe', $powershell, '--') + $scriptArguments
            Invoke-VBoxManage -Arguments $vboxArguments -UsePassword | Out-Null
        }
    }
    return [pscustomobject]@{ RequestId = $requestId; Action = $Action; Mode = $Mode; GuestProcess = $guestProcess }
}

function Get-GuestUiaLogTail {
    # Returns the last lines of results\<id>.log from the guest, or a short note.
    param([string]$RequestId, [int]$Lines = 5)
    $guestLog = Get-GuestRequestPath -RequestId $RequestId -Kind log
    $folder = Join-Path (Get-LocalWorkDir) ('log-' + $RequestId)
    try {
        Copy-FromGuest -GuestPath $guestLog -HostDirectory $folder
        $local = Join-Path $folder (Split-Path -Leaf $guestLog)
        if (-not (Test-Path -LiteralPath $local)) { return '(no guest log)' }
        $tail = @(Get-Content -LiteralPath $local | Select-Object -Last $Lines)
        return ($tail -join ' | ')
    }
    catch {
        return ('(no guest log: {0})' -f $_.Exception.Message)
    }
    finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Wait-GuestUiaResult {
    <#
    .SYNOPSIS
    Waits for a result file of Invoke-GuestUia.ps1, copies it to the host and returns the object.
    .DESCRIPTION
    Kind "result" is the final result. Kind "code" is the early code file of
    the Receive action. Throws when the time runs out. The error names the
    action, the guest path and the last lines of the guest log.
    .EXAMPLE
    $code = Wait-GuestUiaResult -Request $request -Kind code -TimeoutSec 180
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Request,
        [ValidateSet('result', 'code')][string]$Kind = 'result',
        [int]$TimeoutSec = 120
    )
    $guestPath = Get-GuestRequestPath -RequestId $Request.RequestId -Kind $Kind
    if (-not (Wait-GuestFile -GuestPath $guestPath -TimeoutSec $TimeoutSec)) {
        $tail = Get-GuestUiaLogTail -RequestId $Request.RequestId
        throw ('Timed out after {0} s waiting for the guest {1} file of action {2} ({3}). Guest log: {4}' -f $TimeoutSec, $Kind, $Request.Action, $guestPath, $tail)
    }
    $folder = Join-Path (Get-LocalWorkDir) ('result-' + $Request.RequestId + '-' + $Kind)
    try {
        Copy-FromGuest -GuestPath $guestPath -HostDirectory $folder
        $local = Join-Path $folder (Split-Path -Leaf $guestPath)
        return (Read-JsonFile -Path $local)
    }
    finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-GuestUiaAction {
    <#
    .SYNOPSIS
    Sends one request to Invoke-GuestUia.ps1, waits for the final result and returns it.
    .DESCRIPTION
    Throws when the result has ok = false. The error has the guest error text.
    With -NoThrow the function returns the result also when ok is false.
    .EXAMPLE
    $hashes = Invoke-GuestUiaAction -Action HashFiles -Data @{ folder = $f; fileNames = $n } -Mode Hidden
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [hashtable]$Data = @{},
        [Parameter(Mandatory = $true)][ValidateSet('Interactive', 'Hidden', 'Detached')][string]$Mode,
        [int]$TimeoutSec = 120,
        [switch]$NoThrow
    )
    $request = Send-GuestUiaRequest -Action $Action -Data $Data -Mode $Mode -TimeoutSec $TimeoutSec
    $wait = $TimeoutSec
    # A Hidden run has ended already. The file is there or it never comes.
    if ($Mode -eq 'Hidden') { $wait = 10 }
    $result = Wait-GuestUiaResult -Request $request -Kind result -TimeoutSec $wait
    if (-not $NoThrow -and -not $result.ok) {
        throw ('Guest action {0} failed: {1}' -f $Action, $result.error)
    }
    return $result
}

function Start-HostCli {
    <#
    .SYNOPSIS
    Starts Edzio.TransferCli on the host and returns a handle for Wait-HostCli.
    .DESCRIPTION
    The child process does not get VM_PASS in its environment. The function
    reads stdout and stderr in the background, so that a full pipe cannot
    block the child.
    .EXAMPLE
    $cli = Start-HostCli -Arguments $arguments -Name cli-send -OutDir C:\run\lan-HostToVm
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$OutDir,
        [string]$Exe = (Join-Path $HostCliDir $script:CliExeName)
    )
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
        throw ('The host CLI does not exist: {0}. Run Publish-Harness.ps1 first.' -f $Exe)
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ConvertTo-ProcessArgumentString -Arguments $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables.Remove('VM_PASS')
    $process = Invoke-WithoutVmPassword { [System.Diagnostics.Process]::Start($psi) }
    return [pscustomobject]@{
        Name       = $Name
        OutDir     = $OutDir
        Process    = $process
        StdOutTask = $process.StandardOutput.ReadToEndAsync()
        StdErrTask = $process.StandardError.ReadToEndAsync()
    }
}

function Wait-HostCli {
    <#
    .SYNOPSIS
    Waits for a CLI that Start-HostCli started. Returns { ExitCode; StdOut; StdErr; TimedOut }.
    .DESCRIPTION
    Stops the process when it runs longer than TimeoutSec. Writes
    <Name>.stdout.txt and <Name>.stderr.txt to OutDir.
    .EXAMPLE
    $run = Wait-HostCli -Handle $cli -TimeoutSec 150
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Handle,
        [Parameter(Mandatory = $true)][int]$TimeoutSec
    )
    $process = $Handle.Process
    $timedOut = $false
    try {
        if (-not $process.WaitForExit($TimeoutSec * 1000)) {
            $timedOut = $true
            try { $process.Kill() } catch { }
            [void]$process.WaitForExit(10000)
        }
        else {
            # The parameterless call waits until the stream readers finish.
            $process.WaitForExit()
        }
        $exitCode = -1
        if ($process.HasExited) { $exitCode = $process.ExitCode }
        $stdOut = ''
        $stdErr = ''
        if ($Handle.StdOutTask.Wait(10000)) { $stdOut = $Handle.StdOutTask.Result }
        if ($Handle.StdErrTask.Wait(10000)) { $stdErr = $Handle.StdErrTask.Result }
    }
    finally {
        $process.Dispose()
    }
    Save-CliOutput -OutDir $Handle.OutDir -Name $Handle.Name -StdOut $stdOut -StdErr $stdErr
    return [pscustomobject]@{ ExitCode = $exitCode; StdOut = $stdOut; StdErr = $stdErr; TimedOut = $timedOut }
}

function Save-CliOutput {
    param([string]$OutDir, [string]$Name, [string]$StdOut, [string]$StdErr)
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $OutDir ($Name + '.stdout.txt')), [string]$StdOut, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $OutDir ($Name + '.stderr.txt')), [string]$StdErr, $utf8)
}

function Invoke-HostCli {
    <#
    .SYNOPSIS
    Runs Edzio.TransferCli on the host and waits. Returns { ExitCode; StdOut; StdErr; TimedOut }.
    .EXAMPLE
    $run = Invoke-HostCli -Arguments $arguments -Name cli-send -OutDir C:\run\x -TimeoutSec 150
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$OutDir,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [string]$Exe = (Join-Path $HostCliDir $script:CliExeName)
    )
    $handle = Start-HostCli -Arguments $Arguments -Name $Name -OutDir $OutDir -Exe $Exe
    return (Wait-HostCli -Handle $handle -TimeoutSec $TimeoutSec)
}

function Invoke-GuestCli {
    <#
    .SYNOPSIS
    Runs Edzio.TransferCli in the guest (hidden session) and waits. Returns { ExitCode; StdOut; StdErr; TimedOut }.
    .DESCRIPTION
    The guestcontrol timeout is TimeoutSec plus a grace time. Writes
    <Name>.stdout.txt and <Name>.stderr.txt to OutDir.
    .EXAMPLE
    $run = Invoke-GuestCli -Arguments $arguments -Name cli-send -OutDir C:\run\x -TimeoutSec 300
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$OutDir,
        [Parameter(Mandatory = $true)][int]$TimeoutSec
    )
    $exe = '{0}\{1}' -f $GuestCliDir, $script:CliExeName
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $run = Invoke-GuestProcess -Exe $exe -Arguments $Arguments -TimeoutSec ($TimeoutSec + $script:CliGraceSec)
    $timedOut = ($run.ExitCode -ne 0 -and $watch.Elapsed.TotalSeconds -ge ($TimeoutSec + $script:CliGraceSec))
    Save-CliOutput -OutDir $OutDir -Name $Name -StdOut ([string]$run.StdOut) -StdErr ([string]$run.StdErr)
    # VBoxManage adds 32 to the guest exit code. Report the exit code of the CLI itself.
    $cliExit = Resolve-GuestCliExitCode -ExitCode ([int]$run.ExitCode) -StdErr ([string]$run.StdErr)
    return [pscustomobject]@{ ExitCode = $cliExit; StdOut = [string]$run.StdOut; StdErr = [string]$run.StdErr; TimedOut = $timedOut }
}

function Get-CliGraceSec {
    <#
    .SYNOPSIS
    Returns the seconds that the host waits after the CLI --timeout before it stops the CLI.
    .EXAMPLE
    Wait-HostCli -Handle $cli -TimeoutSec ($timeout + (Get-CliGraceSec))
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param()
    return $script:CliGraceSec
}

function Wait-HostFile {
    <#
    .SYNOPSIS
    Waits until a host file exists. Returns $true, or $false when the time runs out or the process exits first.
    .EXAMPLE
    Wait-HostFile -Path C:\work\code.txt -TimeoutSec 120 -Process $cli.Process
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [System.Diagnostics.Process]$Process
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        if ($null -ne $Process -and $Process.HasExited) { return (Test-Path -LiteralPath $Path -PathType Leaf) }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) { return $false }
        Start-Sleep -Milliseconds 500
    }
}

function Invoke-EdzioLogCollection {
    <#
    .SYNOPSIS
    Runs Get-EdzioLogs.ps1 in a child powershell.exe. Returns { ExitCode; Lines }.
    .DESCRIPTION
    Exit code 1 means that a log copy failed (for example the VM copy). The
    script still writes the files that it could get.
    .EXAMPLE
    $logs = Invoke-EdzioLogCollection -OutDir C:\run\lan-HostToVm -Since $start -Redact
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OutDir,
        [Parameter(Mandatory = $true)][datetime]$Since,
        [switch]$VmLogsAreFresh,
        [switch]$Redact
    )
    $script = Join-Path $PSScriptRoot 'Get-EdzioLogs.ps1'
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script, '-OutDir', $OutDir, '-Since', $Since.ToString('yyyy-MM-dd HH:mm:ss'))
    if ($VmLogsAreFresh) { $arguments += '-VmLogsAreFresh' }
    if ($Redact) { $arguments += '-Redact' }
    $lines = @(& powershell.exe @arguments 2>&1 | ForEach-Object { [string]$_ })
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Lines = $lines }
}

function Read-RunLog {
    <#
    .SYNOPSIS
    Returns the text of host-run.log or vm-run.log in OutDir, or $null when the file does not exist.
    .EXAMPLE
    $text = Read-RunLog -OutDir C:\run\lan-HostToVm -Name vm-run.log
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$OutDir,
        [Parameter(Mandatory = $true)][ValidateSet('host-run.log', 'vm-run.log')][string]$Name
    )
    $path = Join-Path $OutDir $Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($path)
}

function Save-ScenarioScreenshot {
    <#
    .SYNOPSIS
    Saves host.png and vm.png to OutDir. Returns one text line for each screenshot.
    .DESCRIPTION
    A failed screenshot gives a FAILED line. The function does not throw.
    .EXAMPLE
    Save-ScenarioScreenshot -OutDir C:\run\lan-HostToVm
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$OutDir
    )
    $lines = New-Object System.Collections.Generic.List[string]
    $hostPng = Join-Path $OutDir 'host.png'
    try {
        Save-HostScreenshot -Path $hostPng
        $lines.Add(('screenshot {0}' -f $hostPng))
    }
    catch {
        $lines.Add(('FAILED host screenshot: {0}' -f $_.Exception.Message))
    }
    $vmPng = Join-Path $OutDir 'vm.png'
    try {
        Save-VmScreenshot -Path $vmPng
        $lines.Add(('screenshot {0}' -f $vmPng))
    }
    catch {
        $lines.Add(('FAILED VM screenshot: {0}' -f $_.Exception.Message))
    }
    return $lines.ToArray()
}

function Copy-GuestCrashEvidence {
    <#
    .SYNOPSIS
    Copies the guest crash evidence folder of a request to a host folder. Returns the host path.
    .EXAMPLE
    Copy-GuestCrashEvidence -RequestId $request.RequestId -HostDirectory C:\run\vm-crash
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$RequestId,
        [Parameter(Mandatory = $true)][string]$HostDirectory
    )
    Copy-FromGuest -GuestPath (Get-GuestRequestPath -RequestId $RequestId -Kind crash) -HostDirectory $HostDirectory -Recurse
    return $HostDirectory
}

function Test-ScenarioPrerequisite {
    <#
    .SYNOPSIS
    Checks the prerequisites that need no VM password. Returns one { Name; Ok; Detail } per check.
    .DESCRIPTION
    Checks: VBoxManage exists, VM Win10 runs, NIC 1 state, the host app exe
    (not with -NoHostApp) and (with -NeedHostCli) the host CLI exe. Also reports whether VM_PASS is
    set, without the value; a missing VM_PASS fails the check only with
    -NeedPassword.
    .EXAMPLE
    Test-ScenarioPrerequisite -NeedHostCli
    #>
    [CmdletBinding()]
    param(
        [switch]$NeedHostCli,
        [switch]$NeedPassword,
        [switch]$NeedBridged,
        [switch]$NoHostApp
    )
    $checks = New-Object System.Collections.Generic.List[object]
    $vbox = Get-VBoxManagePath
    $hasVbox = Test-Path -LiteralPath $vbox -PathType Leaf
    $checks.Add([pscustomobject]@{ Name = 'VBoxManage found'; Ok = $hasVbox; Detail = $vbox })
    if ($hasVbox) {
        try {
            $nic = Get-VmNicState
            $checks.Add([pscustomobject]@{ Name = 'VM Win10 running'; Ok = ($nic.VmState -eq 'running'); Detail = ('VMState={0}' -f $nic.VmState) })
            $nicOk = $true
            if ($NeedBridged) { $nicOk = ($nic.Mode -eq 'bridged') }
            $checks.Add([pscustomobject]@{ Name = 'NIC 1 state'; Ok = $nicOk; Detail = ('mode={0} adapter="{1}" cable={2}' -f $nic.Mode, $nic.BridgeAdapter, $nic.CableConnected) })
        }
        catch {
            $checks.Add([pscustomobject]@{ Name = 'VM Win10 running'; Ok = $false; Detail = $_.Exception.Message })
        }
        $statePath = Get-NicStatePath
        if (Test-Path -LiteralPath $statePath) {
            $checks.Add([pscustomobject]@{ Name = 'no NIC state left from a crash'; Ok = $false; Detail = ('{0} exists. Run Set-VmNetworkMode.ps1 -Mode Bridged.' -f $statePath) })
        }
    }
    if (-not $NoHostApp) {
        $checks.Add([pscustomobject]@{ Name = 'host app exe'; Ok = (Test-Path -LiteralPath $HostExePath -PathType Leaf); Detail = $HostExePath })
    }
    if ($NeedHostCli) {
        $cli = Join-Path $HostCliDir $script:CliExeName
        $checks.Add([pscustomobject]@{ Name = 'host CLI exe'; Ok = (Test-Path -LiteralPath $cli -PathType Leaf); Detail = $cli })
    }
    $hasPassword = -not [string]::IsNullOrEmpty($env:VM_PASS)
    $passwordText = 'not set (the real run needs it)'
    if ($hasPassword) { $passwordText = 'set' }
    $checks.Add([pscustomobject]@{ Name = 'VM_PASS'; Ok = ($hasPassword -or -not $NeedPassword); Detail = $passwordText })
    return $checks.ToArray()
}

function Invoke-CrashEvidenceSave {
    <#
    .SYNOPSIS
    Runs a save or copy action for crash evidence and returns the evidence text.
    .DESCRIPTION
    Returns the path that the action returns. When the action throws, returns
    "(not saved: <error>)", so the caller still records the crash.
    .EXAMPLE
    Invoke-CrashEvidenceSave -Save { Save-EdzioCrashEvidence -Since $t -OutDir $d -WaitSec 30 }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][scriptblock]$Save)
    try {
        $path = @(& $Save) | Select-Object -Last 1
        if ([string]::IsNullOrEmpty([string]$path)) { return '(not saved: the save action returned no path)' }
        return [string]$path
    }
    catch {
        return ('(not saved: {0})' -f $_.Exception.Message)
    }
}

function Invoke-NicRestoreFirst {
    <#
    .SYNOPSIS
    Restores the VM NIC to bridged and waits for a bridged guest IP, then runs the slow cleanup.
    .DESCRIPTION
    The NIC comes first, so a second Ctrl+C during the cleanup cannot leave the
    NIC on NAT. Returns { NicRestored; Ip; Error }. A failed restore does not
    stop the cleanup. A failed cleanup is written as a warning and does not
    throw.
    .EXAMPLE
    $nic = Invoke-NicRestoreFirst -Cleanup { Remove-Item C:\x }
    #>
    [CmdletBinding()]
    param(
        [scriptblock]$Cleanup,
        [int]$TimeoutSec = 90
    )
    $restored = $true
    $ip = $null
    $failure = $null
    try {
        Restore-VmNic
        $ip = Get-VmIPv4 -ExpectBridged -TimeoutSec $TimeoutSec
    }
    catch {
        $restored = $false
        $failure = $_.Exception.Message
    }
    if ($null -ne $Cleanup) {
        try { & $Cleanup } catch { Write-Warning ('cleanup after the NIC restore failed: {0}' -f $_.Exception.Message) }
    }
    return [pscustomobject]@{ NicRestored = $restored; Ip = $ip; Error = $failure }
}

Export-ModuleMember -Function @(
    'Invoke-CrashEvidenceSave',
    'Invoke-NicRestoreFirst',
    'Get-GuestRequestPath',
    'Send-GuestUiaRequest',
    'Wait-GuestUiaResult',
    'Invoke-GuestUiaAction',
    'Start-HostCli',
    'Wait-HostCli',
    'Invoke-HostCli',
    'Invoke-GuestCli',
    'Get-CliGraceSec',
    'Wait-HostFile',
    'Invoke-EdzioLogCollection',
    'Read-RunLog',
    'Save-ScenarioScreenshot',
    'Copy-GuestCrashEvidence',
    'Test-ScenarioPrerequisite'
)
