# VirtualBox helpers for the Edzio VM test harness. Host side only.
# Windows PowerShell 5.1.
#
# The VM password comes only from $env:VM_PASS. The module gives it to
# VBoxManage on stdin (--passwordfile stdin). It never writes the password to
# the console, to a file, to an argument list or to an error message.
# The module sends the password as UTF-8. VBoxManage reads redirected stdin as
# raw bytes and IPRT uses UTF-8 strings.
# Child processes that do not need the password must not inherit it. Use
# Invoke-WithoutVmPassword to start them.

Set-StrictMode -Version 2.0

$script:VmName = 'Win10'
$script:GuestUser = 'vboxuser'
$script:LinkTogglePauseSec = 3

# Folders and files. Other scripts use these exported variables.
$GuestHarnessDir = 'C:\Users\vboxuser\EdzioHarness'
$GuestCliDir = 'C:\Users\vboxuser\EdzioHarness\cli'
$GuestExePath = 'C:\Users\vboxuser\Desktop\Edzio.Desktop.exe'
$GuestLogDir = 'C:\Users\vboxuser\AppData\Local\Edzio\logs'
$HostHarnessDir = Join-Path $env:LOCALAPPDATA 'EdzioHarness'
$HostCliDir = Join-Path $env:LOCALAPPDATA 'EdzioHarness\cli'
$HostExePath = Join-Path $env:LOCALAPPDATA 'EdzioHarness\app\Edzio.Desktop.exe'
$HostLogDir = Join-Path $env:LOCALAPPDATA 'Edzio\logs'

$script:GuestSchtasks = 'C:\Windows\System32\schtasks.exe'
$script:GuestTaskkill = 'C:\Windows\System32\taskkill.exe'

function Get-VBoxManagePath {
    <#
    .SYNOPSIS
    Returns the path of VBoxManage.exe.
    .DESCRIPTION
    Uses $env:VBOX_MSI_INSTALL_PATH when it is set. Else uses the default
    install folder.
    .EXAMPLE
    & (Get-VBoxManagePath) list runningvms
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not [string]::IsNullOrEmpty($env:VBOX_MSI_INSTALL_PATH)) {
        return (Join-Path $env:VBOX_MSI_INSTALL_PATH 'VBoxManage.exe')
    }
    return 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
}

function Assert-VmPassword {
    <#
    .SYNOPSIS
    Throws when $env:VM_PASS is empty.
    .EXAMPLE
    Assert-VmPassword
    #>
    [CmdletBinding()]
    param()

    if ([string]::IsNullOrEmpty($env:VM_PASS)) {
        throw "VM_PASS is not set. Run the harness through OpenChamber's secret tool (env var VM_PASS)."
    }
}

function Invoke-WithoutVmPassword {
    <#
    .SYNOPSIS
    Runs a script block with $env:VM_PASS removed, then puts it back.
    .DESCRIPTION
    Child processes that the script block starts (dotnet, the desktop app, the
    transfer CLI) do not inherit the password. The function puts the value back
    also when the script block throws.
    .EXAMPLE
    Invoke-WithoutVmPassword { & .\scripts\publish-desktop.ps1 -SkipTests }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][scriptblock]$ScriptBlock
    )

    $saved = $env:VM_PASS
    Remove-Item -Path 'env:VM_PASS' -ErrorAction SilentlyContinue
    try {
        & $ScriptBlock
    }
    finally {
        if (-not [string]::IsNullOrEmpty($saved)) { $env:VM_PASS = $saved }
    }
}

function ConvertTo-ProcessArgumentString {
    <#
    .SYNOPSIS
    Joins arguments into one command line with the Windows quoting rules.
    .DESCRIPTION
    An argument without spaces or quotes stays as it is. Other arguments get
    quotes, and the function escapes quotes and the backslashes before them.
    .EXAMPLE
    ConvertTo-ProcessArgumentString -Arguments @('nic1', 'bridged', 'My Adapter')
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Arguments
    )

    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($argument in $Arguments) {
        if ($argument.Length -gt 0 -and $argument -notmatch '[\s"]') {
            $parts.Add($argument)
            continue
        }
        $builder = New-Object System.Text.StringBuilder
        [void]$builder.Append('"')
        $backslashes = 0
        foreach ($c in $argument.ToCharArray()) {
            if ($c -eq [char]'\') {
                $backslashes++
                continue
            }
            if ($c -eq [char]'"') {
                [void]$builder.Append([char]'\', (2 * $backslashes) + 1)
                [void]$builder.Append('"')
                $backslashes = 0
                continue
            }
            if ($backslashes -gt 0) {
                [void]$builder.Append([char]'\', $backslashes)
                $backslashes = 0
            }
            [void]$builder.Append($c)
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append([char]'\', 2 * $backslashes)
        }
        [void]$builder.Append('"')
        $parts.Add($builder.ToString())
    }
    return ($parts -join ' ')
}

function Invoke-VBoxManageProcess {
    # Starts VBoxManage and waits for it. Writes Password to stdin when it is
    # not empty, then closes stdin. Internal: Invoke-VBoxManage is the public
    # entry point. Tests mock this function.
    param(
        [string[]]$Arguments,
        [string]$Password
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-VBoxManagePath
    $psi.Arguments = ConvertTo-ProcessArgumentString -Arguments $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # VBoxManage gets the password on stdin only. It does not get it in its environment.
    $psi.EnvironmentVariables.Remove('VM_PASS')

    $process = [System.Diagnostics.Process]::Start($psi)
    try {
        # Read both streams at the same time, so that a full pipe cannot block the child.
        $stdOutTask = $process.StandardOutput.ReadToEndAsync()
        $stdErrTask = $process.StandardError.ReadToEndAsync()
        try {
            if (-not [string]::IsNullOrEmpty($Password)) {
                # VBoxManage reads stdin to the end and keeps the text before the first control character.
                $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Password + "`n")
                $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
                $process.StandardInput.BaseStream.Flush()
            }
            $process.StandardInput.Close()
        }
        catch [System.IO.IOException] {
            # VBoxManage exited before it read stdin. Its exit code and stderr tell why.
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdOutTask.Result
            StdErr   = $stdErrTask.Result
        }
    }
    finally {
        $process.Dispose()
    }
}

function Hide-VmPassword {
    # Replaces the password with *** in a text.
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($env:VM_PASS)) { return $Text }
    return $Text.Replace($env:VM_PASS, '***')
}

function Invoke-VBoxManage {
    <#
    .SYNOPSIS
    Runs VBoxManage and returns { ExitCode; StdOut; StdErr }.
    .DESCRIPTION
    With -UsePassword the function adds "--username vboxuser --passwordfile
    stdin" after the guestcontrol subcommand, and writes $env:VM_PASS to the
    stdin of VBoxManage. On a non-zero exit code the function throws, unless
    -AllowFailure is set. The error names only the first two arguments and
    shows *** in place of the password.
    .EXAMPLE
    Invoke-VBoxManage -Arguments @('showvminfo', 'Win10', '--machinereadable')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$UsePassword,
        [switch]$AllowFailure
    )

    $finalArguments = @($Arguments)
    $password = $null
    if ($UsePassword) {
        Assert-VmPassword
        $credentialArguments = @('--username', $script:GuestUser, '--passwordfile', 'stdin')
        # guestcontrol <vm> <subcommand> [options]: the options go after the subcommand.
        if ($finalArguments.Count -ge 3) {
            $finalArguments = @($finalArguments[0..2]) + $credentialArguments + @($finalArguments | Select-Object -Skip 3)
        }
        else {
            $finalArguments = $finalArguments + $credentialArguments
        }
        $password = $env:VM_PASS
    }

    $raw = Invoke-VBoxManageProcess -Arguments $finalArguments -Password $password
    $result = [pscustomobject]@{
        ExitCode = $raw.ExitCode
        StdOut   = Hide-VmPassword $raw.StdOut
        StdErr   = Hide-VmPassword $raw.StdErr
    }

    if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
        $name = @($Arguments | Select-Object -First 2) -join ' '
        $stderr = ''
        if ($null -ne $result.StdErr) { $stderr = $result.StdErr.Trim() }
        throw (Hide-VmPassword ('VBoxManage {0} failed (exit {1}): {2}' -f $name, $result.ExitCode, $stderr))
    }
    return $result
}

function Invoke-GuestProcess {
    <#
    .SYNOPSIS
    Runs a program in the guest and waits for it. Returns { ExitCode; StdOut; StdErr }.
    .DESCRIPTION
    Uses "guestcontrol Win10 run". The program runs in a hidden session: its
    windows do not show on the guest desktop. The function does not throw on a
    non-zero exit code. Check ExitCode.
    .EXAMPLE
    Invoke-GuestProcess -Exe C:\Windows\System32\cmd.exe -Arguments @('/c', 'ver')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [AllowEmptyCollection()][string[]]$Arguments = @(),
        [int]$TimeoutSec = 120
    )

    # VBoxManage 7.2 sets argument 0 from --exe. Arguments after "--" are the real program arguments.
    # Live evidence: with $Exe after "--", taskkill reported its own path as an invalid argument.
    $vboxArguments = @('guestcontrol', $script:VmName, 'run', '--exe', $Exe, '--wait-stdout', '--wait-stderr',
        '--timeout', ([string]($TimeoutSec * 1000)), '--') + @($Arguments)
    return (Invoke-VBoxManage -Arguments $vboxArguments -UsePassword -AllowFailure)
}

function Get-ClockOffsetSeconds {
    <#
    .SYNOPSIS
    Returns guest clock minus host clock in seconds. The host time is the midpoint of the two host readings that surround the guest reading.
    .EXAMPLE
    Get-ClockOffsetSeconds -HostBefore $a -HostAfter $b -Guest $g
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [Parameter(Mandatory = $true)][datetime]$HostBefore,
        [Parameter(Mandatory = $true)][datetime]$HostAfter,
        [Parameter(Mandatory = $true)][datetime]$Guest
    )

    $middle = $HostBefore.AddTicks([long](($HostAfter - $HostBefore).Ticks / 2))
    return [math]::Round(($Guest - $middle).TotalSeconds, 1)
}

function Get-GuestClockOffset {
    <#
    .SYNOPSIS
    Measures guest clock minus host clock in seconds (negative: the guest is behind). Returns 0 and warns when the guest does not answer.
    .DESCRIPTION
    The guest clock is not synced with the host clock. Launch headers in the guest logs use the guest clock.
    .EXAMPLE
    $offset = Get-GuestClockOffset
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param()

    $before = Get-Date
    $result = Invoke-GuestProcess -Exe 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -Arguments @(
        '-NoProfile', '-Command', 'Get-Date -Format yyyy-MM-ddTHH:mm:ss.fff') -TimeoutSec 60
    $after = Get-Date
    $parsed = [datetime]::MinValue
    $text = ([string]$result.StdOut).Trim()
    $format = 'yyyy-MM-ddTHH:mm:ss.fff'
    if ($result.ExitCode -ne 0 -or -not [datetime]::TryParseExact($text, $format, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        Write-Warning ('could not read the guest clock (exit {0}); the VM logs are cut with the host clock' -f $result.ExitCode)
        return 0
    }
    return (Get-ClockOffsetSeconds -HostBefore $before -HostAfter $after -Guest $parsed)
}

function Move-GuestLogsToArchive {
    <#
    .SYNOPSIS
    Moves the guest Edzio log files to a new archive folder, so that the next run starts with an empty log folder. Returns $true when no log file is left.
    .DESCRIPTION
    Stop the guest app and the guest CLI first. A log of an earlier scenario must not
    appear in the run log of a later scenario. The guest clock is not synced with the host clock,
    so a time cut alone can not exclude it.
    .EXAMPLE
    $fresh = Move-GuestLogsToArchive -RunId 20261220-153000
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$RunId
    )

    $cmd = 'C:\Windows\System32\cmd.exe'
    $archive = '{0}\archive\{1}' -f (Split-Path -Parent $GuestLogDir), $RunId
    Invoke-GuestProcess -Exe $cmd -Arguments @('/c', 'mkdir', $archive) -TimeoutSec 30 | Out-Null
    Invoke-GuestProcess -Exe $cmd -Arguments @('/c', 'move', '/Y', ('{0}\*.log' -f $GuestLogDir), ('{0}\' -f $archive)) -TimeoutSec 60 | Out-Null
    # "dir /b" exits with 1 when no file matches.
    $left = Invoke-GuestProcess -Exe $cmd -Arguments @('/c', 'dir', '/b', ('{0}\*.log' -f $GuestLogDir)) -TimeoutSec 30
    return ($left.ExitCode -ne 0)
}

function New-GuestDirectory {
    <#
    .SYNOPSIS
    Creates a folder in the guest, with its parent folders.
    .EXAMPLE
    New-GuestDirectory -GuestDirectory C:\Users\vboxuser\EdzioHarness\results
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$GuestDirectory
    )
    Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'mkdir', '--parents', $GuestDirectory) -UsePassword | Out-Null
}

function Remove-GuestDirectory {
    <#
    .SYNOPSIS
    Deletes a folder and its contents in the guest. Does nothing when the folder does not exist.
    .EXAMPLE
    Remove-GuestDirectory -GuestDirectory C:\Users\vboxuser\EdzioHarness\cli
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$GuestDirectory
    )
    $stat = Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'stat', $GuestDirectory) -UsePassword -AllowFailure
    if ($stat.ExitCode -ne 0) { return }
    Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'rmdir', '--recursive', $GuestDirectory) -UsePassword | Out-Null
}

function Copy-ToGuest {
    <#
    .SYNOPSIS
    Copies host files (or folders with -Recurse) into a guest folder.
    .DESCRIPTION
    Creates the guest folder first. With -Recurse, a host folder becomes a
    subfolder of GuestDirectory with the same name.
    .EXAMPLE
    Copy-ToGuest -Source C:\build\Edzio.Desktop.exe -GuestDirectory C:\Users\vboxuser\Desktop
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Source,
        [Parameter(Mandatory = $true)][string]$GuestDirectory,
        [switch]$Recurse
    )

    New-GuestDirectory -GuestDirectory $GuestDirectory
    if (-not $Recurse) {
        # Live evidence: "--target-directory" with a file failed ("Destination ... already exists and is a
        # directory"). A file copy gets the full destination file path.
        foreach ($file in $Source) {
            $guestFile = '{0}\{1}' -f $GuestDirectory.TrimEnd('\'), (Split-Path -Leaf $file)
            Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'copyto', $file, $guestFile) -UsePassword | Out-Null
        }
        return
    }
    $vboxArguments = @('guestcontrol', $script:VmName, 'copyto', '--recursive')
    $vboxArguments += @('--target-directory', $GuestDirectory) + @($Source)
    Invoke-VBoxManage -Arguments $vboxArguments -UsePassword | Out-Null
}

function Copy-FromGuest {
    <#
    .SYNOPSIS
    Copies guest files (or folders with -Recurse) into a host folder.
    .DESCRIPTION
    Creates the host folder first.
    .EXAMPLE
    Copy-FromGuest -GuestPath C:\Users\vboxuser\AppData\Local\Edzio\logs -HostDirectory C:\run\vm -Recurse
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$GuestPath,
        [Parameter(Mandatory = $true)][string]$HostDirectory,
        [switch]$Recurse
    )

    if (-not (Test-Path -LiteralPath $HostDirectory)) {
        New-Item -ItemType Directory -Path $HostDirectory -Force | Out-Null
    }
    $fullHostDirectory = (Resolve-Path -LiteralPath $HostDirectory).ProviderPath
    if (-not $Recurse) {
        foreach ($path in $GuestPath) {
            $hostFile = Join-Path $fullHostDirectory (($path -split '[\\/]')[-1])
            Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'copyfrom', $path, $hostFile) -UsePassword | Out-Null
        }
        return
    }
    $vboxArguments = @('guestcontrol', $script:VmName, 'copyfrom', '--recursive')
    $vboxArguments += @('--target-directory', $fullHostDirectory) + @($GuestPath)
    Invoke-VBoxManage -Arguments $vboxArguments -UsePassword | Out-Null
}

function ConvertFrom-GuestProperty {
    <#
    .SYNOPSIS
    Returns the value from "guestproperty get" output, or $null for "No value set!".
    .EXAMPLE
    ConvertFrom-GuestProperty -Text 'Value: 192.168.1.21'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    $match = [regex]::Match($Text, '(?m)^Value:\s*(.*?)\s*$')
    if ($match.Success) { return $match.Groups[1].Value }
    return $null
}

function Get-VmIPv4 {
    <#
    .SYNOPSIS
    Returns the IPv4 address of the guest NIC 0, from the Guest Additions.
    .DESCRIPTION
    Polls /VirtualBox/GuestInfo/Net/0/V4/IP once per second. -ExpectNat waits
    for a 10.0.2.* address. -ExpectBridged waits for any other address. Throws
    when the time runs out.
    .EXAMPLE
    $ip = Get-VmIPv4 -ExpectBridged -TimeoutSec 90
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [int]$TimeoutSec = 60,
        [switch]$ExpectNat,
        [switch]$ExpectBridged
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $last = $null
    while ($true) {
        $result = Invoke-VBoxManage -Arguments @('guestproperty', 'get', $script:VmName, '/VirtualBox/GuestInfo/Net/0/V4/IP') -AllowFailure
        $value = $null
        if ($result.ExitCode -eq 0) { $value = ConvertFrom-GuestProperty -Text ([string]$result.StdOut) }
        if (-not [string]::IsNullOrEmpty($value)) {
            $last = $value
            $isNat = $value.StartsWith('10.0.2.')
            if ($ExpectNat) {
                if ($isNat) { return $value }
            }
            elseif ($ExpectBridged) {
                if (-not $isNat) { return $value }
            }
            else {
                return $value
            }
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) {
            $expected = 'any address'
            if ($ExpectNat) { $expected = 'a NAT address (10.0.2.*)' }
            if ($ExpectBridged) { $expected = 'a bridged address (not 10.0.2.*)' }
            throw ('Timed out after {0} s waiting for {1} on VM {2} (last value "{3}").' -f $TimeoutSec, $expected, $script:VmName, $last)
        }
        Start-Sleep -Seconds 1
    }
}

function ConvertFrom-VmInfo {
    <#
    .SYNOPSIS
    Returns a hashtable from "showvminfo --machinereadable" output.
    .DESCRIPTION
    Reads lines of the forms key="value" and key=value. A key can also have quotes.
    .EXAMPLE
    $info = ConvertFrom-VmInfo -Text $text; $info['nic1']
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    $info = @{}
    foreach ($line in ($Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^(?:"([^"]*)"|([^=]+))=(.*)$')
        if (-not $match.Success) { continue }
        $key = $match.Groups[1].Value
        if (-not $match.Groups[1].Success) { $key = $match.Groups[2].Value }
        $value = $match.Groups[3].Value
        if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $info[$key] = $value
    }
    return $info
}

function Get-VmInfo {
    <#
    .SYNOPSIS
    Returns the "showvminfo --machinereadable" values of the VM as a hashtable.
    .EXAMPLE
    (Get-VmInfo)['VMState']
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $result = Invoke-VBoxManage -Arguments @('showvminfo', $script:VmName, '--machinereadable')
    return (ConvertFrom-VmInfo -Text ([string]$result.StdOut))
}

function Get-VmNicState {
    <#
    .SYNOPSIS
    Returns { Mode; BridgeAdapter; CableConnected; VmState } of the VM NIC 1.
    .DESCRIPTION
    Mode is nic1 (for example "bridged" or "nat"), BridgeAdapter is
    bridgeadapter1, CableConnected is cableconnected1 ("on" or "off") and
    VmState is VMState (for example "running" or "poweroff"). A value that the
    VM info does not have is $null.
    .EXAMPLE
    (Get-VmNicState).Mode
    #>
    [CmdletBinding()]
    param()

    $info = Get-VmInfo
    $values = @{}
    foreach ($key in @('nic1', 'bridgeadapter1', 'cableconnected1', 'VMState')) {
        $values[$key] = $null
        if ($info.ContainsKey($key)) { $values[$key] = $info[$key] }
    }
    return [pscustomobject]@{
        Mode           = $values['nic1']
        BridgeAdapter  = $values['bridgeadapter1']
        CableConnected = $values['cableconnected1']
        VmState        = $values['VMState']
    }
}

function Get-NicStatePath {
    <#
    .SYNOPSIS
    Returns the path of the file that keeps the bridged adapter while the NIC is NAT.
    .EXAMPLE
    Test-Path (Get-NicStatePath)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return (Join-Path $env:LOCALAPPDATA 'EdzioHarness\nic-state.json')
}

function Test-VmStopped {
    # Returns $true when the VM state lets modifyvm change the NIC (controlvm cannot).
    param($State)
    return ($State.VmState -eq 'poweroff' -or $State.VmState -eq 'aborted')
}

function Reset-VmLink {
    # Turns the link off and on, so that the guest gets a new DHCP lease. Needs no password.
    Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'setlinkstate1', 'off') | Out-Null
    Start-Sleep -Seconds $script:LinkTogglePauseSec
    Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'setlinkstate1', 'on') | Out-Null
}

function Set-VmNicNat {
    <#
    .SYNOPSIS
    Switches the VM NIC 1 to NAT and waits for a NAT address.
    .DESCRIPTION
    When the NIC is bridged now, the function first saves the adapter to
    %LOCALAPPDATA%\EdzioHarness\nic-state.json. Restore-VmNic reads this file.
    Call Restore-VmNic in a finally block.
    .EXAMPLE
    try { Set-VmNicNat; Invoke-MyTest } finally { Restore-VmNic }
    #>
    [CmdletBinding()]
    param(
        [int]$TimeoutSec = 60
    )

    $state = Get-VmNicState
    $statePath = Get-NicStatePath
    if ($state.Mode -eq 'bridged') {
        $folder = Split-Path -Parent $statePath
        if (-not (Test-Path -LiteralPath $folder)) {
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
        }
        $json = $state | ConvertTo-Json
        [System.IO.File]::WriteAllText($statePath, $json, (New-Object System.Text.UTF8Encoding($false)))
    }
    elseif (-not (Test-Path -LiteralPath $statePath)) {
        Write-Warning ('NIC 1 is "{0}", not bridged, and {1} does not exist. Restore-VmNic cannot restore a bridged adapter.' -f $state.Mode, $statePath)
    }

    Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'nic1', 'nat') | Out-Null
    Reset-VmLink
    Get-VmIPv4 -ExpectNat -TimeoutSec $TimeoutSec | Out-Null
}

function Restore-VmNic {
    <#
    .SYNOPSIS
    Switches the VM NIC 1 back to the bridged adapter that Set-VmNicNat saved.
    .DESCRIPTION
    Reads %LOCALAPPDATA%\EdzioHarness\nic-state.json, switches to bridged,
    waits for a bridged address and deletes the file.
    When the NIC is bridged with the right adapter but the cable is off (for
    example after a crash during a link toggle), the function sets the link on
    and waits for a bridged address.
    When the VM is powered off, the function uses modifyvm and does not wait
    for an address.
    When the NIC is bridged and the file does not exist, the function only
    makes sure that the cable is on. Throws when the NIC is not bridged and the
    file does not exist.
    .EXAMPLE
    Restore-VmNic
    #>
    [CmdletBinding()]
    param(
        [int]$TimeoutSec = 90
    )

    $statePath = Get-NicStatePath
    $current = Get-VmNicState
    $hasFile = Test-Path -LiteralPath $statePath
    if ($hasFile) {
        $saved = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        $adapter = [string]$saved.BridgeAdapter
        if ([string]::IsNullOrEmpty($adapter)) {
            throw ('{0} has no BridgeAdapter value.' -f $statePath)
        }
    }
    elseif ($current.Mode -eq 'bridged') {
        $adapter = [string]$current.BridgeAdapter
    }
    else {
        throw ('NIC 1 is "{0}" and {1} does not exist. Run: VBoxManage controlvm {2} nic1 bridged "<host adapter name>"' -f $current.Mode, $statePath, $script:VmName)
    }

    $rightAdapter = ($current.Mode -eq 'bridged' -and $current.BridgeAdapter -eq $adapter)
    $cableOff = ($current.CableConnected -eq 'off')

    if (Test-VmStopped $current) {
        if (-not $rightAdapter) {
            Invoke-VBoxManage -Arguments @('modifyvm', $script:VmName, '--nic1', 'bridged', '--bridgeadapter1', $adapter, '--cableconnected1', 'on') | Out-Null
        }
        elseif ($cableOff) {
            Invoke-VBoxManage -Arguments @('modifyvm', $script:VmName, '--cableconnected1', 'on') | Out-Null
        }
    }
    elseif ($rightAdapter) {
        if ($cableOff) {
            Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'setlinkstate1', 'on') | Out-Null
            Get-VmIPv4 -ExpectBridged -TimeoutSec $TimeoutSec | Out-Null
        }
    }
    else {
        Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'nic1', 'bridged', $adapter) | Out-Null
        Reset-VmLink
        Get-VmIPv4 -ExpectBridged -TimeoutSec $TimeoutSec | Out-Null
    }

    if ($hasFile) { Remove-Item -LiteralPath $statePath -Force }
}

function Get-GuestFailureText {
    param($Result)
    $text = ([string]$Result.StdErr).Trim()
    if ([string]::IsNullOrEmpty($text)) { $text = ([string]$Result.StdOut).Trim() }
    return $text
}

function Start-GuestInteractive {
    <#
    .SYNOPSIS
    Starts a command line in the session of the logged-in guest user.
    .DESCRIPTION
    "guestcontrol run" starts programs in a hidden session. This function
    creates a scheduled task with /IT, runs it and deletes it. The task then
    runs on the visible guest desktop. schtasks limits /TR to 261 characters.
    The task has no /SD, so the guest date format does not matter. schtasks
    then warns that the start time is in the past and still exits with 0. The
    trigger never fires: the function starts the task with /Run.
    .EXAMPLE
    Start-GuestInteractive -CommandLine C:\Users\vboxuser\Desktop\Edzio.Desktop.exe -TaskName EdzioHarnessApp
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CommandLine,
        [Parameter(Mandatory = $true)][string]$TaskName
    )

    if ($CommandLine.Length -gt 261) {
        throw ('The command line has {0} characters. schtasks /TR allows 261 or fewer.' -f $CommandLine.Length)
    }

    $create = Invoke-GuestProcess -Exe $script:GuestSchtasks -Arguments @(
        '/Create', '/TN', $TaskName, '/TR', $CommandLine, '/SC', 'ONCE', '/ST', '00:00', '/IT', '/F')
    # Only the exit code counts. The "start time is earlier" warning on stdout or stderr is expected.
    if ($create.ExitCode -ne 0) {
        throw ('schtasks /Create for task "{0}" failed (exit {1}): {2}' -f $TaskName, $create.ExitCode, (Get-GuestFailureText $create))
    }
    try {
        $run = Invoke-GuestProcess -Exe $script:GuestSchtasks -Arguments @('/Run', '/TN', $TaskName)
        if ($run.ExitCode -ne 0) {
            throw ('schtasks /Run for task "{0}" failed (exit {1}): {2}' -f $TaskName, $run.ExitCode, (Get-GuestFailureText $run))
        }
    }
    finally {
        # A running task continues after its definition is deleted.
        $delete = Invoke-GuestProcess -Exe $script:GuestSchtasks -Arguments @('/Delete', '/TN', $TaskName, '/F')
        if ($delete.ExitCode -ne 0) {
            Write-Warning ('schtasks /Delete for task "{0}" failed (exit {1}): {2}' -f $TaskName, $delete.ExitCode, (Get-GuestFailureText $delete))
        }
    }
}

function Stop-GuestEdzioApp {
    <#
    .SYNOPSIS
    Stops Edzio.Desktop.exe in the guest. Does nothing when it does not run.
    .DESCRIPTION
    Uses "taskkill /IM Edzio.Desktop.exe /F". The guest has one copy of the
    app: the harness copy on the guest desktop.
    .EXAMPLE
    Stop-GuestEdzioApp
    #>
    [CmdletBinding()]
    param()

    # Ruling (lead, Task 4 review M6): stopping by image name is accepted, because the VM is dedicated to the harness.
    $result = Invoke-GuestProcess -Exe $script:GuestTaskkill -Arguments @('/IM', 'Edzio.Desktop.exe', '/F') -TimeoutSec 30
    if ($result.ExitCode -eq 0) { return }
    $text = Get-GuestFailureText $result
    # taskkill exits with 128 when no such process exists.
    if ($result.ExitCode -eq 128 -or $text -match 'not found') { return }
    throw ('taskkill in the guest failed (exit {0}): {1}' -f $result.ExitCode, $text)
}

function Wait-GuestFile {
    <#
    .SYNOPSIS
    Waits until a guest file exists. Returns $true, or $false when the time runs out.
    Throws at once when guestcontrol reports a login or session error.
    .EXAMPLE
    if (-not (Wait-GuestFile -GuestPath C:\Users\vboxuser\EdzioHarness\results\r1.json -TimeoutSec 120)) { throw 'no result' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$GuestPath,
        [int]$TimeoutSec = 60
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $result = Invoke-VBoxManage -Arguments @('guestcontrol', $script:VmName, 'stat', $GuestPath) -UsePassword -AllowFailure
        if ($result.ExitCode -eq 0) { return $true }
        # A login or session error will not go away: show its text now, not after the timeout.
        $failureText = Hide-VmPassword (Get-GuestFailureText $result)
        if ($failureText -match '(?i)authenticat|logon|log on|login|credential|password|guest session|VERR_GSTCTL_(?!GUEST_ERROR)|VERR_ACCESS_DENIED') {
            throw ('guestcontrol stat failed with a login or session error (exit {0}): {1}' -f $result.ExitCode, $failureText)
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) { return $false }
        Start-Sleep -Seconds 1
    }
}

function Save-VmScreenshot {
    <#
    .SYNOPSIS
    Saves a PNG of the VM screen. Needs no password.
    .EXAMPLE
    Save-VmScreenshot -Path C:\run\vm.png
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $folder = Split-Path -Parent $fullPath
    if (-not (Test-Path -LiteralPath $folder)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }
    Invoke-VBoxManage -Arguments @('controlvm', $script:VmName, 'screenshotpng', $fullPath) | Out-Null
}

function Save-HostScreenshot {
    <#
    .SYNOPSIS
    Saves a PNG of the whole host virtual screen (all monitors).
    .EXAMPLE
    Save-HostScreenshot -Path C:\run\host.png
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    if (-not ('VmHarness.Dpi' -as [type])) {
        Add-Type -Namespace VmHarness -Name Dpi -MemberDefinition @'
[DllImport("user32.dll")]
public static extern bool SetProcessDPIAware();
'@
    }
    # Without DPI awareness, Windows gives scaled screen bounds and the image misses a part of the screen.
    [VmHarness.Dpi]::SetProcessDPIAware() | Out-Null

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $folder = Split-Path -Parent $fullPath
    if (-not (Test-Path -LiteralPath $folder)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }
    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, $bitmap.Size)
        }
        finally {
            $graphics.Dispose()
        }
        $bitmap.Save($fullPath, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

Export-ModuleMember -Function @(
    'Get-VBoxManagePath',
    'Assert-VmPassword',
    'Invoke-WithoutVmPassword',
    'ConvertTo-ProcessArgumentString',
    'Invoke-VBoxManage',
    'Invoke-GuestProcess',
    'Get-ClockOffsetSeconds',
    'Get-GuestClockOffset',
    'Move-GuestLogsToArchive',
    'New-GuestDirectory',
    'Remove-GuestDirectory',
    'Copy-ToGuest',
    'Copy-FromGuest',
    'ConvertFrom-GuestProperty',
    'Get-VmIPv4',
    'ConvertFrom-VmInfo',
    'Get-VmInfo',
    'Get-VmNicState',
    'Get-NicStatePath',
    'Set-VmNicNat',
    'Restore-VmNic',
    'Start-GuestInteractive',
    'Stop-GuestEdzioApp',
    'Wait-GuestFile',
    'Save-VmScreenshot',
    'Save-HostScreenshot'
) -Variable @(
    'GuestHarnessDir',
    'GuestCliDir',
    'GuestExePath',
    'GuestLogDir',
    'HostHarnessDir',
    'HostCliDir',
    'HostExePath',
    'HostLogDir'
)
