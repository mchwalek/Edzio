# Pure helper functions for the transfer scenario scripts.
# Windows PowerShell 5.1. The host and the guest VM import this module.
# The module does not call VBoxManage and does not drive the UI.

Set-StrictMode -Version 2.0

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Exit codes of Edzio.TransferCli (plan Task 6).
$script:CliExitCodeNames = @{
    0 = 'ok'
    1 = 'unexpected failure'
    2 = 'bad arguments'
    3 = 'signaling failed'
    4 = 'join failed (invalid or expired code)'
    5 = 'channel failed'
    6 = 'transfer failed'
    7 = 'timeout'
}

function Get-ScenarioName {
    <#
    .SYNOPSIS
    Returns the scenario folder name, for example "lan-HostToVm".
    .EXAMPLE
    Get-ScenarioName -Transport WebRtc -Direction VmToHost
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string]$Transport,
        [Parameter(Mandatory = $true)][ValidateSet('HostToVm', 'VmToHost')][string]$Direction
    )
    return ('{0}-{1}' -f $Transport.ToLowerInvariant(), $Direction)
}

function Get-ExpectedChannelType {
    <#
    .SYNOPSIS
    Returns the channel type that a scenario must log: TcpTransferChannel for Lan, MultiWebRtcChannel for WebRtc.
    .EXAMPLE
    Get-ExpectedChannelType -Transport Lan
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string]$Transport
    )
    if ($Transport -eq 'Lan') { return 'TcpTransferChannel' }
    return 'MultiWebRtcChannel'
}

function Get-CliTransportArg {
    <#
    .SYNOPSIS
    Returns the --transport value of the CLI sender for a scenario.
    .DESCRIPTION
    Lan (both directions) and WebRtc HostToVm use "auto": the negotiator makes
    its own choice and the channel check tests it. WebRtc VmToHost uses
    "webrtc", because a NAT guest can still reach the LAN address of the host.
    .EXAMPLE
    Get-CliTransportArg -Transport WebRtc -Direction VmToHost
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string]$Transport,
        [Parameter(Mandatory = $true)][ValidateSet('HostToVm', 'VmToHost')][string]$Direction
    )
    if ($Transport -eq 'WebRtc' -and $Direction -eq 'VmToHost') { return 'webrtc' }
    return 'auto'
}

function Get-ExpectedChannelForCliTransport {
    <#
    .SYNOPSIS
    Returns the channel type for a CLI --transport value, or $null for "auto".
    .EXAMPLE
    Get-ExpectedChannelForCliTransport -Transport lan
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('auto', 'lan', 'webrtc')][string]$Transport
    )
    if ($Transport -eq 'lan') { return 'TcpTransferChannel' }
    if ($Transport -eq 'webrtc') { return 'MultiWebRtcChannel' }
    return $null
}

function New-CliSendArgumentList {
    <#
    .SYNOPSIS
    Returns the argument list for "Edzio.TransferCli send".
    .EXAMPLE
    New-CliSendArgumentList -Path C:\a.bin, C:\b.bin -Code ABC234 -Transport auto -TimeoutSec 120
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string[]]$Path,
        [Parameter(Mandatory = $true)][string]$Code,
        [Parameter(Mandatory = $true)][ValidateSet('auto', 'lan', 'webrtc')][string]$Transport,
        [Parameter(Mandatory = $true)][ValidateRange(1, 86400)][int]$TimeoutSec
    )
    return [string[]](@('send') + @($Path) + @('--code', $Code, '--transport', $Transport, '--timeout', [string]$TimeoutSec))
}

function New-CliReceiveArgumentList {
    <#
    .SYNOPSIS
    Returns the argument list for "Edzio.TransferCli receive".
    .EXAMPLE
    New-CliReceiveArgumentList -OutDir C:\in -Transport webrtc -TimeoutSec 300 -CodeFile C:\in.code.txt
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$OutDir,
        [Parameter(Mandatory = $true)][ValidateSet('auto', 'lan', 'webrtc')][string]$Transport,
        [Parameter(Mandatory = $true)][ValidateRange(1, 86400)][int]$TimeoutSec,
        [string]$CodeFile
    )
    $list = @('receive', '--out', $OutDir, '--transport', $Transport, '--timeout', [string]$TimeoutSec)
    if (-not [string]::IsNullOrEmpty($CodeFile)) { $list += @('--code-file', $CodeFile) }
    return [string[]]$list
}

function ConvertFrom-CliOutput {
    <#
    .SYNOPSIS
    Reads the CODE and DONE lines and the last ERROR line from the CLI output.
    .DESCRIPTION
    Returns { Code; ChannelType; Files; Bytes; Error }. A value that the output
    does not have is $null.
    .EXAMPLE
    ConvertFrom-CliOutput -StdOut "DONE TcpTransferChannel 4 6599680" -StdErr ''
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$StdOut,
        [AllowNull()][AllowEmptyString()][string]$StdErr
    )
    if ($null -eq $StdOut) { $StdOut = '' }
    if ($null -eq $StdErr) { $StdErr = '' }
    $result = [ordered]@{ Code = $null; ChannelType = $null; Files = $null; Bytes = $null; Error = $null }
    $code = [regex]::Match($StdOut, '(?m)^CODE\s+(\S+)\s*$')
    if ($code.Success) { $result.Code = $code.Groups[1].Value }
    $done = [regex]::Match($StdOut, '(?m)^DONE\s+(\w+)\s+(\d+)\s+(\d+)\s*$')
    if ($done.Success) {
        $result.ChannelType = $done.Groups[1].Value
        $result.Files = [int]$done.Groups[2].Value
        $result.Bytes = [long]$done.Groups[3].Value
    }
    $errors = [regex]::Matches($StdErr, '(?m)^ERROR\s+.*?\s*$')
    if ($errors.Count -gt 0) { $result.Error = $errors[$errors.Count - 1].Value.Trim() }
    return [pscustomobject]$result
}

function Resolve-GuestCliExitCode {
    <#
    .SYNOPSIS
    Returns the exit code of the CLI itself, from the exit code that VBoxManage guestcontrol reported.
    .DESCRIPTION
    VBoxManage adds 32 to a non-zero exit code of the guest process (live evidence: the CLI printed
    "ERROR 7" and VBoxManage exited with 39). The CLI prints "ERROR <code> <message>" on stderr.
    The function removes the 32 only when that stderr line confirms the result. Any other value is returned unchanged.
    .EXAMPLE
    Resolve-GuestCliExitCode -ExitCode 39 -StdErr 'ERROR 7 timed out after 120 s'
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [AllowEmptyString()][string]$StdErr = ''
    )

    if ($ExitCode -gt 32) {
        $match = [regex]::Match($StdErr, '(?m)^ERROR (\d+) ')
        if ($match.Success -and ([int]$match.Groups[1].Value + 32) -eq $ExitCode) { return [int]$match.Groups[1].Value }
    }
    return $ExitCode
}

function Get-CliExitCodeName {
    <#
    .SYNOPSIS
    Returns the meaning of a CLI exit code, for example "channel failed".
    .EXAMPLE
    Get-CliExitCodeName -ExitCode 7
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode
    )
    if ($script:CliExitCodeNames.ContainsKey($ExitCode)) { return $script:CliExitCodeNames[$ExitCode] }
    return 'unknown exit code'
}

function Get-CliProblem {
    <#
    .SYNOPSIS
    Returns the problem lines for one CLI run. Returns nothing when the run is good.
    .DESCRIPTION
    A run is good when it did not time out on the host, the exit code is 0,
    the output has a DONE line, and (with ExpectedChannel) the DONE type is
    ExpectedChannel. With ExpectedFiles the DONE file count must be equal.
    .EXAMPLE
    $problems = @(Get-CliProblem -Role sender -ExitCode 0 -StdOut $out -StdErr $err -ExpectedChannel TcpTransferChannel)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Role,
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [AllowNull()][AllowEmptyString()][string]$StdOut,
        [AllowNull()][AllowEmptyString()][string]$StdErr,
        [AllowNull()][AllowEmptyString()][string]$ExpectedChannel,
        [int]$ExpectedFiles = -1,
        [switch]$TimedOut
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $parsed = ConvertFrom-CliOutput -StdOut $StdOut -StdErr $StdErr
    if ($TimedOut) {
        $problems.Add(('{0} CLI did not exit before the host timeout; the harness stopped it' -f $Role))
    }
    elseif ($ExitCode -ne 0) {
        $text = ('{0} CLI exit {1} ({2})' -f $Role, $ExitCode, (Get-CliExitCodeName -ExitCode $ExitCode))
        if ($null -ne $parsed.Error) { $text += (': ' + $parsed.Error) }
        $problems.Add($text)
    }
    if ($null -eq $parsed.ChannelType) {
        if (-not $TimedOut -and $ExitCode -eq 0) { $problems.Add(('{0} CLI exit 0 but no DONE line on stdout' -f $Role)) }
    }
    else {
        if (-not [string]::IsNullOrEmpty($ExpectedChannel) -and $parsed.ChannelType -ne $ExpectedChannel) {
            $problems.Add(('{0} CLI DONE shows {1}, expected {2}' -f $Role, $parsed.ChannelType, $ExpectedChannel))
        }
        if ($ExpectedFiles -ge 0 -and $parsed.Files -ne $ExpectedFiles) {
            $problems.Add(('{0} CLI DONE shows {1} files, expected {2}' -f $Role, $parsed.Files, $ExpectedFiles))
        }
    }
    return $problems.ToArray()
}

function Test-ChannelType {
    <#
    .SYNOPSIS
    Checks the "Channel established" lines of one run log.
    .DESCRIPTION
    Returns { Observed; Problems }. Observed is the last channel type in the
    log, or $null. The log must have at least one such line. With Expected,
    every line must show Expected. LogText $null means that the run log does
    not exist.
    .EXAMPLE
    $check = Test-ChannelType -Side 'sender (host)' -LogText $text -Expected TcpTransferChannel
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Side,
        # No [string] type: it changes $null to '' and hides a missing log.
        [AllowNull()][AllowEmptyString()]$LogText,
        [AllowNull()][AllowEmptyString()][string]$Expected
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $observed = $null
    if ($null -eq $LogText) {
        $problems.Add(('{0}: no run log (no launch header after the scenario start)' -f $Side))
    }
    else {
        $types = @(Get-ChannelTypeFromText -Text ([string]$LogText))
        if ($types.Count -eq 0) {
            $problems.Add(('{0}: the run log has no "Channel established" line' -f $Side))
        }
        else {
            $observed = $types[$types.Count - 1]
            if (-not [string]::IsNullOrEmpty($Expected)) {
                $wrong = @($types | Where-Object { $_ -ne $Expected })
                if ($wrong.Count -gt 0) {
                    $problems.Add(('{0}: channel {1}, expected {2}' -f $Side, ($types -join ', '), $Expected))
                }
            }
        }
    }
    return [pscustomobject]@{ Observed = $observed; Problems = $problems.ToArray() }
}

function Get-ChannelTypeFromText {
    # Same rule as Get-ChannelType in HarnessCore.psm1. This module does not import HarnessCore.
    param([string]$Text)
    $types = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($Text, 'Channel established: (\w+)')) {
        $types.Add($match.Groups[1].Value)
    }
    return $types.ToArray()
}

function New-TransferResult {
    <#
    .SYNOPSIS
    Returns one scenario result object. Ok is true when Problems is empty.
    .DESCRIPTION
    The properties are in this order: transport, direction, ok,
    channelSender, channelReceiver, durationSec, problems, senderMode,
    receiverMode, senderTransportArg, then the keys of Extra.
    .EXAMPLE
    New-TransferResult -Transport Lan -Direction HostToVm -SenderMode cli -ReceiverMode ui -SenderTransportArg auto -Problems @()
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Transport,
        [Parameter(Mandatory = $true)][string]$Direction,
        [Parameter(Mandatory = $true)][string]$SenderMode,
        [Parameter(Mandatory = $true)][string]$ReceiverMode,
        [AllowEmptyString()][string]$SenderTransportArg = '',
        # No [string] type: JSON must show null for a channel that the log does not show.
        [AllowNull()]$ChannelSender,
        [AllowNull()]$ChannelReceiver,
        [double]$DurationSec = 0,
        [AllowEmptyCollection()][string[]]$Problems = @(),
        [hashtable]$Extra = @{}
    )
    $list = @($Problems | Where-Object { -not [string]::IsNullOrEmpty($_) })
    $result = [ordered]@{
        transport          = $Transport
        direction          = $Direction
        ok                 = ($list.Count -eq 0)
        channelSender      = $ChannelSender
        channelReceiver    = $ChannelReceiver
        durationSec        = [Math]::Round($DurationSec, 1)
        problems           = [string[]]$list
        senderMode         = $SenderMode
        receiverMode       = $ReceiverMode
        senderTransportArg = $SenderTransportArg
    }
    foreach ($key in ($Extra.Keys | Sort-Object)) { $result[$key] = $Extra[$key] }
    return [pscustomobject]$result
}

function New-RoundTripSummary {
    <#
    .SYNOPSIS
    Returns the summary.json object of Invoke-RoundTrip.ps1.
    .DESCRIPTION
    Ok is true when there is at least one scenario, every scenario is ok and
    the NIC is bridged again.
    .EXAMPLE
    New-RoundTripSummary -RunId $runId -StartedAt $start -Scenarios $results -NicRestored $true
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        [AllowEmptyCollection()][object[]]$Scenarios = @(),
        [Parameter(Mandatory = $true)][bool]$NicRestored
    )
    $all = @($Scenarios)
    $failed = @($all | Where-Object { -not $_.ok })
    return [pscustomobject][ordered]@{
        runId       = $RunId
        startedAt   = $StartedAt.ToString('yyyy-MM-ddTHH:mm:ss')
        scenarios   = $all
        ok          = ($all.Count -gt 0 -and $failed.Count -eq 0 -and $NicRestored)
        nicRestored = $NicRestored
    }
}

function Format-ScenarioLine {
    <#
    .SYNOPSIS
    Returns the console lines for one scenario result.
    .DESCRIPTION
    A pass gives one line. A failure gives one FAIL line with the path of the
    result file, and one line for each problem.
    .EXAMPLE
    Format-ScenarioLine -Prefix roundtrip -Name lan-HostToVm -Result $result -ResultPath C:\run\lan-HostToVm\result.json
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Prefix,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)]$Result,
        [AllowEmptyString()][string]$ResultPath = ''
    )
    $channels = 'sender={0} receiver={1}' -f (Format-Value $Result.channelSender), (Format-Value $Result.channelReceiver)
    if ($Result.ok) {
        # Invariant culture: the host culture can use a comma as the decimal mark.
        $seconds = ([double]$Result.durationSec).ToString([System.Globalization.CultureInfo]::InvariantCulture)
        return [string[]]@(('[{0}] PASS {1}: {2}, {3} s' -f $Prefix, $Name, $channels, $seconds))
    }
    $problems = @($Result.problems)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('[{0}] FAIL {1}: {2} problem(s), {3}, detail: {4}' -f $Prefix, $Name, $problems.Count, $channels, (Format-Value $ResultPath)))
    foreach ($problem in $problems) { $lines.Add(('[{0}]   {1}: {2}' -f $Prefix, $Name, $problem)) }
    return $lines.ToArray()
}

function Format-Value {
    param($Value)
    if ($null -eq $Value -or [string]::IsNullOrEmpty([string]$Value)) { return '(none)' }
    return [string]$Value
}

function Format-RoundTripFinalLine {
    <#
    .SYNOPSIS
    Returns "RESULT: PASS" or "RESULT: FAIL (<n> of <planned> scenarios failed)".
    .DESCRIPTION
    A scenario that did not run counts as failed. A NIC that is not bridged
    at the end also fails the run.
    .EXAMPLE
    Format-RoundTripFinalLine -Scenarios $results -Planned 4 -NicRestored $true
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()][object[]]$Scenarios = @(),
        [Parameter(Mandatory = $true)][int]$Planned,
        [Parameter(Mandatory = $true)][bool]$NicRestored
    )
    $all = @($Scenarios)
    $passed = @($all | Where-Object { $_.ok }).Count
    $failed = $Planned - $passed
    if ($failed -lt 0) { $failed = 0 }
    if ($failed -eq 0 -and $NicRestored -and $Planned -gt 0) { return 'RESULT: PASS' }
    $text = 'RESULT: FAIL ({0} of {1} scenarios failed' -f $failed, $Planned
    if (-not $NicRestored) { $text += '; the VM NIC is not bridged' }
    return ($text + ')')
}

function Format-UiSmokeCheckLine {
    <#
    .SYNOPSIS
    Returns "[ui-smoke] PASS|FAIL <machine> <page>: <check> <detail>".
    .EXAMPLE
    Format-UiSmokeCheckLine -Machine host -Check $check
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Machine,
        [Parameter(Mandatory = $true)]$Check
    )
    $state = 'FAIL'
    if ($Check.Ok) { $state = 'PASS' }
    return ('[ui-smoke] {0} {1} {2}: {3} - {4}' -f $state, $Machine, $Check.Page, $Check.Check, (Format-Value $Check.Detail))
}

function Get-CrashedCheck {
    <#
    .SYNOPSIS
    Returns the checks whose Detail shows that the app exited.
    .DESCRIPTION
    Invoke-EdzioPageSmoke writes "app exited ..." when the app process exits
    during a check. Later checks get "app not running"; the function does not
    return those.
    .EXAMPLE
    $crashed = @(Get-CrashedCheck -Checks $checks)
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][object[]]$Checks = @()
    )
    return @(@($Checks) | Where-Object { -not $_.Ok -and ([string]$_.Detail) -like 'app exited*' })
}

function New-UiSmokeSummary {
    <#
    .SYNOPSIS
    Returns the ui-smoke-summary.json object.
    .DESCRIPTION
    Ok is true when both check lists are not empty, every check passed, the
    transfer result exists and is ok, and there is no crash.
    .EXAMPLE
    New-UiSmokeSummary -RunId $runId -StartedAt $start -HostChecks $h -VmChecks $v -Transfer $t -Crashes @()
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        [AllowEmptyCollection()][object[]]$HostChecks = @(),
        [AllowEmptyCollection()][object[]]$VmChecks = @(),
        [AllowNull()]$Transfer,
        [AllowEmptyCollection()][object[]]$Crashes = @()
    )
    $failed = Get-UiSmokeFailureCount -HostChecks $HostChecks -VmChecks $VmChecks -Transfer $Transfer
    $ok = ($failed -eq 0 -and @($Crashes).Count -eq 0 -and @($HostChecks).Count -gt 0 -and @($VmChecks).Count -gt 0)
    return [pscustomobject][ordered]@{
        runId     = $RunId
        startedAt = $StartedAt.ToString('yyyy-MM-ddTHH:mm:ss')
        host      = @($HostChecks)
        vm        = @($VmChecks)
        transfer  = $Transfer
        crashes   = @($Crashes)
        ok        = $ok
    }
}

function Get-UiSmokeFailureCount {
    <#
    .SYNOPSIS
    Returns the number of failed UI smoke checks. A missing or failed transfer counts as one.
    .EXAMPLE
    Get-UiSmokeFailureCount -HostChecks $h -VmChecks $v -Transfer $t
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [AllowEmptyCollection()][object[]]$HostChecks = @(),
        [AllowEmptyCollection()][object[]]$VmChecks = @(),
        [AllowNull()]$Transfer
    )
    $count = @(@($HostChecks) + @($VmChecks) | Where-Object { $null -ne $_ -and -not $_.Ok }).Count
    if ($null -eq $Transfer -or -not $Transfer.ok) { $count++ }
    return $count
}

function Format-UiSmokeFinalLine {
    <#
    .SYNOPSIS
    Returns "UI SMOKE: PASS" or "UI SMOKE: FAIL (<n> checks failed)".
    .EXAMPLE
    Format-UiSmokeFinalLine -FailedCount 0 -CrashCount 0
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][int]$FailedCount,
        [int]$CrashCount = 0
    )
    if ($FailedCount -eq 0 -and $CrashCount -eq 0) { return 'UI SMOKE: PASS' }
    if ($FailedCount -eq 0) { return ('UI SMOKE: FAIL ({0} crash(es) recorded)' -f $CrashCount) }
    return ('UI SMOKE: FAIL ({0} checks failed)' -f $FailedCount)
}

function New-FailedCheck {
    <#
    .SYNOPSIS
    Returns one failed check object { Page; Check; Ok = $false; Detail }.
    .DESCRIPTION
    Use it when a check list could not run at all, so that the failure shows
    in the summary and on the console.
    .EXAMPLE
    New-FailedCheck -Page VM -Check 'page checks ran' -Detail $_.Exception.Message
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Page,
        [Parameter(Mandatory = $true)][string]$Check,
        [AllowEmptyString()][string]$Detail = ''
    )
    return [pscustomobject][ordered]@{ Page = $Page; Check = $Check; Ok = $false; Detail = $Detail }
}

function Write-JsonFile {
    <#
    .SYNOPSIS
    Writes an object as UTF-8 JSON (no BOM). Writes a temporary file first, then renames it.
    .DESCRIPTION
    A reader that polls for the file never sees a partial file. The function
    replaces an existing file. It creates the folder when it does not exist.
    .EXAMPLE
    Write-JsonFile -InputObject $result -Path C:\run\result.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$InputObject,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $folder = Split-Path -Parent $Path
    if (-not [string]::IsNullOrEmpty($folder) -and -not (Test-Path -LiteralPath $folder)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }
    $json = ConvertTo-Json -InputObject $InputObject -Depth 10
    $temp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temp, $json, $script:Utf8NoBom)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Read-JsonFile {
    <#
    .SYNOPSIS
    Reads a JSON file and returns the object.
    .EXAMPLE
    $result = Read-JsonFile -Path C:\run\result.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    $text = [System.IO.File]::ReadAllText($Path)
    return (ConvertFrom-Json -InputObject $text)
}

function ConvertTo-HashMap {
    <#
    .SYNOPSIS
    Converts the object that ConvertFrom-Json returns for a JSON map into a hashtable.
    .DESCRIPTION
    A JSON null value stays $null. A $null input gives an empty hashtable.
    .EXAMPLE
    $hashes = ConvertTo-HashMap -InputObject $result.hashes
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$InputObject
    )
    $map = @{}
    if ($null -eq $InputObject) { return $map }
    if ($InputObject -is [hashtable]) {
        foreach ($key in $InputObject.Keys) { $map[$key] = $InputObject[$key] }
        return $map
    }
    foreach ($property in $InputObject.PSObject.Properties) { $map[$property.Name] = $property.Value }
    return $map
}

function Get-FileTreeHashMap {
    <#
    .SYNOPSIS
    Returns a hashtable of relative path (with forward slashes) to lowercase SHA-256 for every file below a folder.
    .DESCRIPTION
    With Prefix, every key starts with "<Prefix>/". A folder that does not
    exist gives an empty hashtable.
    .EXAMPLE
    $map = Get-FileTreeHashMap -Root C:\in
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$Prefix = ''
    )
    $map = @{}
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $map }
    $full = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')
    foreach ($file in @(Get-ChildItem -LiteralPath $full -File -Recurse -Force)) {
        $relative = $file.FullName.Substring($full.Length + 1).Replace('\', '/')
        if (-not [string]::IsNullOrEmpty($Prefix)) { $relative = $Prefix + '/' + $relative }
        $map[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $map
}

function Get-SourceHashMap {
    <#
    .SYNOPSIS
    Returns the hash map that a receiver must have after a CLI send of Path.
    .DESCRIPTION
    A file maps its name to its hash. A folder maps "<folder name>/<relative
    path>" of each file below it, as TransferManifestBuilder names them.
    Throws when Path does not exist.
    .EXAMPLE
    $expected = Get-SourceHashMap -Path C:\src\nested
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $item = Get-Item -LiteralPath $Path
        return @{ ($item.Name) = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
    }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $item = Get-Item -LiteralPath $Path
        return (Get-FileTreeHashMap -Root $item.FullName -Prefix $item.Name)
    }
    throw ('The source path does not exist: {0}' -f $Path)
}

function Get-FolderTreeList {
    <#
    .SYNOPSIS
    Returns the sorted relative paths (with forward slashes) of Root and of every folder below it.
    .DESCRIPTION
    Root itself gives Prefix, or "." without Prefix. Every other path starts
    with "<Prefix>/" when Prefix is set. A folder that does not exist gives
    nothing. Empty folders are in the list, so a compare shows a lost empty
    folder.
    .EXAMPLE
    $dirs = @(Get-FolderTreeList -Root C:\in\tree -Prefix tree)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$Prefix = ''
    )
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return }
    $full = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')
    $list = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrEmpty($Prefix)) { $list.Add('.') } else { $list.Add($Prefix) }
    foreach ($dir in @(Get-ChildItem -LiteralPath $full -Directory -Recurse -Force)) {
        $relative = $dir.FullName.Substring($full.Length + 1).Replace('\', '/')
        if (-not [string]::IsNullOrEmpty($Prefix)) { $relative = $Prefix + '/' + $relative }
        $list.Add($relative)
    }
    $sorted = $list.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::OrdinalIgnoreCase)
    return $sorted
}

function Compare-FolderList {
    <#
    .SYNOPSIS
    Returns one "missing folder: <path>" line for each Expected path that is not in Actual.
    .DESCRIPTION
    The compare ignores case, as Windows does. Extra folders in Actual are not
    a problem. No output means that every expected folder is present.
    .EXAMPLE
    $problems = @(Compare-FolderList -Expected $sent -Actual $received)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()][string[]]$Expected = @(),
        [AllowEmptyCollection()][string[]]$Actual = @()
    )
    $present = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($Actual)) { [void]$present.Add($path) }
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($path in @($Expected)) {
        if (-not $present.Contains($path)) { $problems.Add(('missing folder: {0}' -f $path)) }
    }
    return $problems.ToArray()
}

function New-GuestRequestId {
    <#
    .SYNOPSIS
    Returns a request id for Invoke-GuestUia.ps1: "<action>-<yyyyMMddHHmmss>-<4 hex>", lowercase.
    .EXAMPLE
    New-GuestRequestId -Action Receive
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z]+$')][string]$Action
    )
    $suffix = '{0:x4}' -f (Get-Random -Minimum 0 -Maximum 65536)
    return ('{0}-{1}-{2}' -f $Action.ToLowerInvariant(), (Get-Date -Format 'yyyyMMddHHmmss'), $suffix)
}

function Get-GuestUiaCommandLine {
    <#
    .SYNOPSIS
    Returns the command line that runs Invoke-GuestUia.ps1 in the guest for one request.
    .DESCRIPTION
    Uses the full path of Windows PowerShell 5.1 and a hidden console window.
    The paths have no spaces, so the command line needs no quotes inside.
    .EXAMPLE
    Get-GuestUiaCommandLine -GuestHarnessDir C:\Users\vboxuser\EdzioHarness -RequestId receive-20261219120000-ab12
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$GuestHarnessDir,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-z0-9-]+$')][string]$RequestId
    )
    return ('{0} {1} -File {2}\Invoke-GuestUia.ps1 -RequestId {3}' -f (Get-GuestPowerShellPath), ((Get-GuestPowerShellArgument) -join ' '), $GuestHarnessDir, $RequestId)
}

function ConvertFrom-CodeFileText {
    <#
    .SYNOPSIS
    Returns the pairing code from the text of a CLI --code-file, or $null.
    .DESCRIPTION
    Accepts "ABC234" and "CODE ABC234", with or without a line end.
    .EXAMPLE
    ConvertFrom-CodeFileText -Text "CODE ABC234`r`n"
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Text
    )
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $match = [regex]::Match($Text.Trim(), '^(?:CODE\s+)?([A-Za-z0-9]+)$')
    if ($match.Success) { return $match.Groups[1].Value }
    return $null
}

function Get-RoundTripPlan {
    <#
    .SYNOPSIS
    Returns the scenarios of Invoke-RoundTrip.ps1 in run order: { Transport; Direction; Name }.
    .DESCRIPTION
    Lan comes before WebRtc. For each transport HostToVm comes before
    VmToHost, because VmToHost sends back the files that the VM received.
    .EXAMPLE
    Get-RoundTripPlan -Transport WebRtc, Lan
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string[]]$Transport
    )
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($name in @('Lan', 'WebRtc')) {
        if (@($Transport) -notcontains $name) { continue }
        foreach ($direction in @('HostToVm', 'VmToHost')) {
            $plan.Add([pscustomobject][ordered]@{
                    Transport = $name
                    Direction = $direction
                    Name      = (Get-ScenarioName -Transport $name -Direction $direction)
                })
        }
    }
    return $plan.ToArray()
}

function New-SkippedTransferResult {
    <#
    .SYNOPSIS
    Returns a failed scenario result for a scenario that did not run.
    .EXAMPLE
    New-SkippedTransferResult -Transport WebRtc -Direction VmToHost -Reason 'HostToVm failed'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Lan', 'WebRtc')][string]$Transport,
        [Parameter(Mandatory = $true)][ValidateSet('HostToVm', 'VmToHost')][string]$Direction,
        [Parameter(Mandatory = $true)][string]$Reason
    )
    return (New-TransferResult -Transport $Transport -Direction $Direction -SenderMode 'cli' -ReceiverMode 'ui' `
            -SenderTransportArg (Get-CliTransportArg -Transport $Transport -Direction $Direction) `
            -Problems @(('not run: {0}' -f $Reason)) -Extra @{ scenario = (Get-ScenarioName -Transport $Transport -Direction $Direction) })
}

function Get-GuestPowerShellPath {
    <#
    .SYNOPSIS
    Returns the full path of Windows PowerShell 5.1 in the guest.
    .EXAMPLE
    Get-GuestPowerShellPath
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
}

function Get-GuestPowerShellArgument {
    <#
    .SYNOPSIS
    Returns the PowerShell options that come before -File for a guest script.
    .EXAMPLE
    Get-GuestPowerShellArgument
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden')
}

Export-ModuleMember -Function @(
    'Get-ScenarioName',
    'Get-ExpectedChannelType',
    'Get-CliTransportArg',
    'Get-ExpectedChannelForCliTransport',
    'New-CliSendArgumentList',
    'New-CliReceiveArgumentList',
    'ConvertFrom-CliOutput',
    'Get-CliExitCodeName',
    'Resolve-GuestCliExitCode',
    'Get-CliProblem',
    'Test-ChannelType',
    'New-TransferResult',
    'New-RoundTripSummary',
    'Format-ScenarioLine',
    'Format-RoundTripFinalLine',
    'Format-UiSmokeCheckLine',
    'Get-CrashedCheck',
    'New-UiSmokeSummary',
    'Get-UiSmokeFailureCount',
    'Format-UiSmokeFinalLine',
    'New-FailedCheck',
    'Write-JsonFile',
    'Read-JsonFile',
    'ConvertTo-HashMap',
    'Get-FileTreeHashMap',
    'Get-SourceHashMap',
    'Get-FolderTreeList',
    'Compare-FolderList',
    'New-GuestRequestId',
    'Get-GuestUiaCommandLine',
    'ConvertFrom-CodeFileText',
    'Get-RoundTripPlan',
    'New-SkippedTransferResult',
    'Get-GuestPowerShellPath',
    'Get-GuestPowerShellArgument'
)
