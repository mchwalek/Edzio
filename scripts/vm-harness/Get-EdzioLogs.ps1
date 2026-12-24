<#
.SYNOPSIS
Copies the Edzio log folders of the host and the VM into one folder.
.DESCRIPTION
Copies %LOCALAPPDATA%\Edzio\logs of the host to <OutDir>\host\ and of the
guest user to <OutDir>\vm\. With -Since the script also writes host-run.log
and vm-run.log: the log text from the first launch header at or after Since
to the end. The desktop app and the transfer CLI both write launch headers.
With -Redact it masks public IP addresses in every file that it writes.
The VM copy needs $env:VM_PASS. When the VM copy fails, the script prints
FAILED, still does the -Since and -Redact steps for the files that exist, and
exits with code 1. With -WhatIf the script prints the steps and runs nothing.
.PARAMETER OutDir
The output folder. The script creates it when it does not exist.
.PARAMETER Since
The start time of the run.
.PARAMETER Redact
Masks public IPv4 and global IPv6 addresses (Protect-LogText).
.PARAMETER WhatIf
Prints the steps. Runs no step.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Get-EdzioLogs.ps1 -OutDir C:\run\logs -Since '2026-12-19 10:00:00' -Redact
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
    [datetime]$Since,
    [switch]$VmLogsAreFresh,
    [switch]$Redact,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'HarnessCore.psm1') -Force
Import-Module (Join-Path $here 'VmHarness.psm1') -Force

$hasSince = $PSBoundParameters.ContainsKey('Since')
$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$hostOut = Join-Path $outFull 'host'
$vmOut = Join-Path $outFull 'vm'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Step {
    param([string]$Text)
    if ($WhatIf) { Write-Output ('[logs] would {0}' -f $Text) }
    else { Write-Output ('[logs] {0}' -f $Text) }
}

function Get-RunSection {
    # Joins the daily log files from the day of Since onward and cuts the launch section.
    param([string]$Folder, [datetime]$From)
    $files = @(Get-ChildItem -LiteralPath $Folder -Filter 'edzio-*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name)
    $texts = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $match = [regex]::Match($file.Name, '^edzio-(\d{4}-\d{2}-\d{2})\.log$')
        if (-not $match.Success) { continue }
        $day = [datetime]::ParseExact($match.Groups[1].Value, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        if ($day -lt $From.Date) { continue }
        $texts.Add([System.IO.File]::ReadAllText($file.FullName))
    }
    if ($texts.Count -eq 0) { return $null }
    return (Get-LaunchSection -Text ($texts -join "`n") -Since $From)
}

function Write-RunLog {
    param([string]$Folder, [string]$Name, [string]$Side, [datetime]$From = $Since)
    $path = Join-Path $outFull $Name
    $from = $From
    $section = Get-RunSection -Folder $Folder -From $from
    if ($null -eq $section) {
        Write-Output ('[logs] WARNING no launch header at or after {0:yyyy-MM-dd HH:mm:ss} in the {1} logs; {2} not written' -f $from, $Side, $Name)
        return
    }
    [System.IO.File]::WriteAllText($path, $section, $utf8)
    Write-Output ('[logs] wrote {0}' -f $path)
}

$failed = 0

Write-Step ('copy {0} to {1}' -f $HostLogDir, $hostOut)
if (-not $WhatIf) {
    New-Item -ItemType Directory -Path $hostOut -Force | Out-Null
    if (Test-Path -LiteralPath $HostLogDir) {
        # A partial host copy must still go through -Redact.
        try {
            Get-ChildItem -LiteralPath $HostLogDir | Copy-Item -Destination $hostOut -Recurse -Force
        }
        catch {
            $failed++
            Write-Output ('[logs] FAILED host log copy: {0}' -f $_.Exception.Message)
        }
    }
    else {
        Write-Output ('[logs] WARNING the host log folder does not exist: {0}' -f $HostLogDir)
    }
}

Write-Step ('copy the guest folder {0} to {1}' -f $GuestLogDir, $vmOut)
if (-not $WhatIf) {
    New-Item -ItemType Directory -Path $vmOut -Force | Out-Null
    # A failed VM copy must not stop the script: -Redact must still mask the host logs.
    try {
        Assert-VmPassword
        Copy-FromGuest -GuestPath $GuestLogDir -HostDirectory $vmOut -Recurse
        # copyfrom can put the folder itself below the target. Move its files up to <OutDir>\vm.
        $nested = Join-Path $vmOut (Split-Path -Leaf $GuestLogDir)
        if (Test-Path -LiteralPath $nested -PathType Container) {
            Get-ChildItem -LiteralPath $nested | Move-Item -Destination $vmOut -Force
            Remove-Item -LiteralPath $nested -Recurse -Force
        }
    }
    catch {
        $failed++
        Write-Output ('[logs] FAILED VM log copy: {0}' -f $_.Exception.Message)
    }
}

if ($hasSince) {
    Write-Step ('write host-run.log and vm-run.log from the first launch at or after {0:yyyy-MM-dd HH:mm:ss}' -f $Since)
    if (-not $WhatIf) {
        Write-RunLog -Folder $hostOut -Name 'host-run.log' -Side 'host'
        if ($VmLogsAreFresh) {
            # The guest log folder held no log file at the start of the run (the caller archived them).
            # The guest clock is not needed: take the VM run log from its first launch header.
            Write-Output '[logs] the VM log folder was empty at the start: the VM run log starts at its first launch header'
            Write-RunLog -Folder $vmOut -Name 'vm-run.log' -Side 'VM' -From ([datetime]::MinValue)
        }
        else {
            $vmOffset = 0
            try {
                Assert-VmPassword
                $vmOffset = Get-GuestClockOffset
                Write-Output ('[logs] guest clock minus host clock: {0} s' -f $vmOffset)
            }
            catch {
                Write-Output ('[logs] WARNING guest clock not measured: {0}' -f $_.Exception.Message)
            }
            Write-RunLog -Folder $vmOut -Name 'vm-run.log' -Side 'VM' -From $Since.AddSeconds($vmOffset)
        }
    }
}

if ($Redact) {
    Write-Step ('mask public IP addresses in every file below {0}' -f $outFull)
    if (-not $WhatIf) {
        $written = @(Get-ChildItem -LiteralPath $hostOut, $vmOut -File -Recurse -ErrorAction SilentlyContinue)
        foreach ($name in @('host-run.log', 'vm-run.log')) {
            $path = Join-Path $outFull $name
            if (Test-Path -LiteralPath $path -PathType Leaf) { $written += Get-Item -LiteralPath $path }
        }
        foreach ($file in $written) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            [System.IO.File]::WriteAllText($file.FullName, (Protect-LogText -Text $text), $utf8)
        }
        Write-Output ('[logs] masked {0} files' -f $written.Count)
    }
}

if ($failed -gt 0) { exit 1 }
