<#
.SYNOPSIS
Runs the UI page checks against the real desktop app on this PC.
.DESCRIPTION
The script starts the app, runs Invoke-EdzioPageSmoke (Home, Settings, Send
with the real file picker, Receive) and stops the app. Every check is
required. There is no switch to skip a check.
It writes one PASS or FAIL line for each check and exits with code 1 when a
check fails. The Receive check needs the live signaling server.
The script always stops the app at ExePath at the end, also after an error.
When the app exits during the run (also during the start), the script saves
the crash evidence to OutDir and prints "CRASH evidence: <path> (see #28)".
.PARAMETER ExePath
The full path of Edzio.Desktop.exe. Do not use the path of your own copy of
the app: the script stops the app at this path.
.PARAMETER OutDir
The folder for crash evidence. Default: a new folder in the temp folder,
made only when the app crashes.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Test-HostUia.ps1 -ExePath C:\build\Edzio.Desktop.exe
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([string]$Page, [string]$Check, [bool]$Passed, [string]$Detail)
    $state = 'FAIL'
    if ($Passed) { $state = 'PASS' }
    $line = '[{0}] {1}: {2} - {3}' -f $state, $Page, $Check, $Detail
    Write-Output $line
    $results.Add([pscustomobject]@{ Passed = $Passed; Detail = $Detail; Line = $line })
}

$startTime = Get-Date
$fileFolder = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-uia-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$process = $null
$window = $null
$crashed = $false
$setupOk = $false

try {
    Import-Module (Join-Path $here 'HarnessCore.psm1') -Force
    Import-Module (Join-Path $here 'EdzioUia.psm1') -Force
    $setupOk = $true

    # Start the app.
    try {
        $process = Start-EdzioApp -ExePath $ExePath
        $window = Get-EdzioWindow -ProcessId $process.Id -TimeoutSec 10
        Add-Result 'App' 'starts' $true ('process {0}' -f $process.Id)
    }
    catch {
        Add-Result 'App' 'starts' $false $_.Exception.Message
    }

    # Page checks.
    if ($null -ne $window) {
        $names = @(New-TestFileSet -Folder $fileFolder -RunId (New-RunId))
        foreach ($result in @(Invoke-EdzioPageSmoke -Process $process -Window $window -Folder $fileFolder -FileNames $names)) {
            Add-Result $result.Page $result.Check $result.Ok $result.Detail
        }
    }
    else {
        Add-Result 'Pages' 'page checks' $false 'not run: the app did not start'
    }
}
catch {
    Add-Result 'Setup' 'setup' $false $_.Exception.Message
}
finally {
    # Stop the app. This step runs also after an error above.
    if ($setupOk) {
        if ($null -ne $process) {
            $process.Refresh()
            if ($process.HasExited) { $crashed = $true }
        }
        try {
            if ($crashed) {
                Add-Result 'App' 'stops' $false ('app exited before the stop (exit code {0})' -f $process.ExitCode)
            }
            else {
                Stop-EdzioApp -ExePath $ExePath
                $gone = $true
                if ($null -ne $process) {
                    $gone = $null -eq (Get-Process -Id $process.Id -ErrorAction SilentlyContinue)
                }
                Add-Result 'App' 'stops' $gone 'process gone'
            }
        }
        catch {
            Add-Result 'App' 'stops' $false $_.Exception.Message
        }
    }
    if (Test-Path -LiteralPath $fileFolder) {
        Remove-Item -LiteralPath $fileFolder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# A crash during the start leaves $process empty. The detail of a check then
# starts with "app exited".
foreach ($result in $results) {
    if ($result.Detail -like 'app exited*') { $crashed = $true }
}

if ($crashed -and $setupOk) {
    if ([string]::IsNullOrEmpty($OutDir)) {
        $OutDir = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-uia-crash-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    }
    try {
        $evidence = Save-EdzioCrashEvidence -Since $startTime -OutDir $OutDir -WaitSec 30
        Write-Output ('CRASH evidence: {0} (see #28)' -f $evidence)
    }
    catch {
        Write-Output ('CRASH evidence could not be saved: {0} (see #28)' -f $_.Exception.Message)
    }
}

$failed = @($results | Where-Object { -not $_.Passed })
if ($failed.Count -gt 0 -or $results.Count -eq 0) {
    Write-Output ('FAILED: {0} of {1} check(s) failed.' -f $failed.Count, $results.Count)
    exit 1
}
Write-Output ('All {0} checks passed.' -f $results.Count)
exit 0
