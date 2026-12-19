<#
.SYNOPSIS
Runs a smoke test of EdzioUia.psm1 against the real desktop app on this PC.
.DESCRIPTION
The script starts the app (check 1), reads the download location (check 2),
picks 4 files on the Send page (check 3), gets a pairing code on the Receive
page (check 4) and stops the app (check 5).
Check 3 runs only with -IncludePicker, because the native picker can crash the
app. Without the switch, the script skips check 3 and does not count it.
It writes one PASS or FAIL line for each check. It exits with code 1 when a
check fails. Check 4 needs the live signaling server.
.PARAMETER ExePath
The full path of Edzio.Desktop.exe. Do not use the path of your own copy of
the app: the script stops the app at this path.
.PARAMETER IncludePicker
Runs check 3 (the file-open dialog).
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Test-HostUia.ps1 -ExePath C:\build\Edzio.Desktop.exe
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [switch]$IncludePicker
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([int]$Number, [string]$Name, [bool]$Passed, [string]$Detail)
    $state = 'FAIL'
    if ($Passed) { $state = 'PASS' }
    $line = '[{0}] {1}. {2}: {3}' -f $state, $Number, $Name, $Detail
    Write-Output $line
    $results.Add([pscustomobject]@{ Number = $Number; Passed = $Passed; Line = $line })
}

$tempFolder = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-uia-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$process = $null
$window = $null

try {
    Import-Module (Join-Path $here 'HarnessCore.psm1') -Force
    Import-Module (Join-Path $here 'EdzioUia.psm1') -Force

    # Check 1: the app starts and UIA finds its main window.
    try {
        $process = Start-EdzioApp -ExePath $ExePath
        $window = Get-EdzioWindow -ProcessId $process.Id -TimeoutSec 10
        Add-Result 1 'Start-EdzioApp' ($null -ne $window) ('process {0}, window "{1}"' -f $process.Id, $window.Current.Name)
    }
    catch {
        Add-Result 1 'Start-EdzioApp' $false $_.Exception.Message
    }

    # Check 2: the download location is a folder that exists.
    if ($null -ne $window) {
        try {
            $location = Get-EdzioDownloadLocation -Window $window
            $ok = (-not [string]::IsNullOrWhiteSpace($location)) -and (Test-Path -LiteralPath $location -PathType Container)
            Add-Result 2 'Get-EdzioDownloadLocation' $ok $location
        }
        catch {
            Add-Result 2 'Get-EdzioDownloadLocation' $false $_.Exception.Message
        }
    }
    else {
        Add-Result 2 'Get-EdzioDownloadLocation' $false 'skipped: no window'
    }

    # Check 3: the file-open dialog selects 4 files on the Send page.
    # The native picker can crash the app, so this check is optional.
    if (-not $IncludePicker) {
        Write-Output 'SKIP picker check (use -IncludePicker)'
    }
    elseif ($null -ne $window) {
        try {
            $names = @(New-TestFileSet -Folder $tempFolder -RunId (New-RunId))
            Invoke-UiaButton -Root $window -AutomationId 'HomeSendButton'
            Invoke-UiaButton -Root $window -AutomationId 'SendPickFilesButton'
            Select-FilesInOpenDialog -ProcessId $process.Id -Folder $tempFolder -FileNames $names
            $count = Get-UiaListItemCount -Root $window -AutomationId 'SendSelectedFilesList' -ExpectedCount $names.Count
            Invoke-EdzioBack -Window $window
            Wait-UiaElement -Root $window -AutomationId 'HomeReceiveButton' -TimeoutSec 15 | Out-Null
            Add-Result 3 'Select-FilesInOpenDialog' ($count -eq $names.Count) ('{0} of {1} items in SendSelectedFilesList' -f $count, $names.Count)
        }
        catch {
            Add-Result 3 'Select-FilesInOpenDialog' $false $_.Exception.Message
        }
    }
    else {
        Add-Result 3 'Select-FilesInOpenDialog' $false 'skipped: no window'
    }

    # Check 4: the Receive page shows a pairing code.
    if ($null -ne $window) {
        try {
            $code = Start-EdzioReceive -Window $window
            Add-Result 4 'Start-EdzioReceive' ($code -match '^[A-HJ-NP-Z2-9]{6}$') ('code ' + $code)
        }
        catch {
            # The error text includes ConnectionStatusMessage when the app shows it.
            Add-Result 4 'Start-EdzioReceive' $false $_.Exception.Message
        }
    }
    else {
        Add-Result 4 'Start-EdzioReceive' $false 'skipped: no window'
    }

    # Check 5: the app stops.
    try {
        Stop-EdzioApp -ExePath $ExePath
        $gone = $true
        if ($null -ne $process) {
            $gone = $null -eq (Get-Process -Id $process.Id -ErrorAction SilentlyContinue)
        }
        Add-Result 5 'Stop-EdzioApp' $gone 'process gone'
    }
    catch {
        Add-Result 5 'Stop-EdzioApp' $false $_.Exception.Message
    }
}
catch {
    Add-Result 0 'setup' $false $_.Exception.Message
}
finally {
    if (Test-Path -LiteralPath $tempFolder) {
        Remove-Item -LiteralPath $tempFolder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$expected = 4
if ($IncludePicker) { $expected = 5 }
$failed = @($results | Where-Object { -not $_.Passed })
$missing = [Math]::Max(0, $expected - $results.Count)
if ($failed.Count -gt 0 -or $missing -gt 0) {
    Write-Output ('FAILED: {0} check(s) failed, {1} check(s) did not run.' -f $failed.Count, $missing)
    exit 1
}
Write-Output ('All {0} checks passed.' -f $expected)
exit 0
