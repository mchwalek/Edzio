<#
.SYNOPSIS
Runs one harness action inside the guest VM and writes a JSON result file.
.DESCRIPTION
Runs in the guest, in Windows PowerShell 5.1. The host writes
C:\Users\vboxuser\EdzioHarness\requests\<RequestId>.json as
{ "action": "...", ...arguments } and starts this script. The script writes
results\<RequestId>.json as { "ok": true|false, "error": "...", ...data }.
It writes a temporary file first and renames it, so the host never reads a
partial file. It also writes one line for each step to results\<RequestId>.log.
The script catches every error into the result file. It never reads input.

Actions that drive the UI must run in the session of the logged-in user
(scheduled task, Start-GuestInteractive):
- StartApp: starts the guest app. Data: { pid }.
- DownloadLocation: reads the download folder from the Settings page of the
  running app. Data: { path }.
- Receive: (with restartApp = true it first starts the app and reads the
  download location) opens the Receive page, writes results\<id>.code.json
  { ok, code, downloadLocation } as soon as the code shows, then waits for
  "Transfer Complete!" (timeoutSec, default 300).
- Send: arguments folder, fileNames, code, timeoutSec and the optional
  folderName. Starts on the Home page of the running app, picks the files
  with the real file picker, picks folder\folderName with the real folder
  picker (when folderName is set) and waits for "Transfer complete!".
- PageSmoke: runs the Receive page check only (Invoke-EdzioPageSmoke
  -ReceiveOnly) and stops the app. Data: { checks, crashEvidence }.
Actions that need no desktop (guestcontrol run or start):
- HashFiles: arguments folder, fileNames. Data: { hashes }.
- HashTree: argument path (a file or a folder). Data: { hashes } in the form
  that a CLI receiver must have (Get-SourceHashMap).
- HashFolder: argument folder and the optional prefix. Data: { hashes } of
  every file below folder. With prefix, each key starts with "<prefix>/".
- ListDirs: argument folder and the optional prefix. Data: { dirs }, the
  sorted relative paths of folder and of every folder below it
  (Get-FolderTreeList).
- DeleteFiles: argument folder and at least one of fileNames and
  folderNames. Deletes each file, and each folder with all its contents.
  A folder name must be a plain name (no "\", "/" or "..").
- RunCli: arguments arguments (string array), timeoutSec. Runs
  Edzio.TransferCli and waits. Data: { exitCode, stdout, stderr, timedOut }.
  ok is true when the exit code is 0.
On an app exit in Receive, Send or PageSmoke, the script saves crash
evidence to results\<RequestId>-crash\ and sets crashEvidence.
.PARAMETER RequestId
The id of the request file, without .json.
.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Users\vboxuser\EdzioHarness\Invoke-GuestUia.ps1 -RequestId pagesmoke-20261219120000-ab12
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[a-z0-9-]+$')][string]$RequestId
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$harnessDir = 'C:\Users\vboxuser\EdzioHarness'
$guestExe = 'C:\Users\vboxuser\Desktop\Edzio.Desktop.exe'
$guestCli = 'C:\Users\vboxuser\EdzioHarness\cli\Edzio.TransferCli.exe'
$requestPath = Join-Path $harnessDir ('requests\{0}.json' -f $RequestId)
$resultsDir = Join-Path $harnessDir 'results'
$resultPath = Join-Path $resultsDir ('{0}.json' -f $RequestId)
$codePath = Join-Path $resultsDir ('{0}.code.json' -f $RequestId)
$logPath = Join-Path $resultsDir ('{0}.log' -f $RequestId)
$crashDir = Join-Path $resultsDir ('{0}-crash' -f $RequestId)
$startTime = Get-Date

if (-not (Test-Path -LiteralPath $resultsDir)) { New-Item -ItemType Directory -Path $resultsDir -Force | Out-Null }

function Write-GuestLog {
    param([string]$Text)
    $line = '{0:HH:mm:ss.fff} {1}' -f (Get-Date), $Text
    [System.IO.File]::AppendAllText($logPath, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Arg {
    # Returns a request property, or Default when the request does not have it.
    param($Request, [string]$Name, $Default = $null)
    $property = $Request.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-RequiredArg {
    param($Request, [string]$Name)
    $value = Get-Arg $Request $Name
    if ($null -eq $value -or ([string]$value).Length -eq 0) { throw ('The request has no "{0}" value.' -f $Name) }
    return $value
}

function Get-RunningApp {
    # Returns the guest app process and its window. Throws when the app does not run.
    $process = $null
    foreach ($candidate in @(Get-Process -Name 'Edzio.Desktop' -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $candidate.Path } catch { $path = $null }
        if ($null -ne $path -and [string]::Equals($path, $guestExe, [System.StringComparison]::OrdinalIgnoreCase)) { $process = $candidate }
    }
    if ($null -eq $process) { throw ('The guest app does not run ({0}). Send StartApp first.' -f $guestExe) }
    $window = Get-EdzioWindow -ProcessId $process.Id -TimeoutSec 30
    return @{ Process = $process; Window = $window }
}

function Start-GuestApp {
    $process = Start-EdzioApp -ExePath $guestExe
    $window = Get-EdzioWindow -ProcessId $process.Id -TimeoutSec 30
    Write-GuestLog ('app started, pid {0}' -f $process.Id)
    return @{ Process = $process; Window = $window }
}

function Test-AppExited {
    param($App)
    if ($null -eq $App) { return $false }
    $App.Process.Refresh()
    return $App.Process.HasExited
}

function Save-Crash {
    # Saves crash evidence and returns the folder path, or an error text.
    try {
        $path = Save-EdzioCrashEvidence -Since $startTime -OutDir $crashDir -WaitSec 30
        Write-GuestLog ('crash evidence: {0}' -f $path)
        return $path
    }
    catch {
        Write-GuestLog ('crash evidence could not be saved: {0}' -f $_.Exception.Message)
        return ('(crash evidence could not be saved: {0})' -f $_.Exception.Message)
    }
}

$data = [ordered]@{ ok = $false; error = $null; action = $null; requestId = $RequestId }

try {
    Import-Module (Join-Path $here 'HarnessCore.psm1') -Force
    Import-Module (Join-Path $here 'ScenarioCore.psm1') -Force
    Write-GuestLog ('start request {0}' -f $RequestId)

    $request = Get-Content -LiteralPath $requestPath -Raw | ConvertFrom-Json
    $action = [string](Get-RequiredArg $request 'action')
    $data.action = $action
    Write-GuestLog ('action {0}' -f $action)

    if (@('StartApp', 'DownloadLocation', 'Receive', 'Send', 'PageSmoke') -contains $action) {
        Import-Module (Join-Path $here 'EdzioUia.psm1') -Force
    }

    switch ($action) {
        'StartApp' {
            $app = Start-GuestApp
            $data['pid'] = $app.Process.Id
        }
        'DownloadLocation' {
            $app = Get-RunningApp
            $data['path'] = Get-EdzioDownloadLocation -Window $app.Window
        }
        'Receive' {
            $timeoutSec = [int](Get-Arg $request 'timeoutSec' 300)
            $app = $null
            try {
                if ([bool](Get-Arg $request 'restartApp' $false)) { $app = Start-GuestApp } else { $app = Get-RunningApp }
                $location = Get-EdzioDownloadLocation -Window $app.Window
                Write-GuestLog ('download location {0}' -f $location)
                $code = Start-EdzioReceive -Window $app.Window
                Write-GuestLog ('code {0}' -f $code)
                Write-JsonFile -InputObject ([pscustomobject][ordered]@{ ok = $true; code = $code; downloadLocation = $location }) -Path $codePath
                $data['code'] = $code
                $data['downloadLocation'] = $location
                Wait-EdzioReceiveComplete -Window $app.Window -TimeoutSec $timeoutSec
                Write-GuestLog 'receive complete'
            }
            catch {
                if (Test-AppExited $app) { $data['crashEvidence'] = Save-Crash }
                if (-not (Test-Path -LiteralPath $codePath)) {
                    Write-JsonFile -InputObject ([pscustomobject][ordered]@{ ok = $false; error = $_.Exception.Message }) -Path $codePath
                }
                throw
            }
        }
        'Send' {
            $folder = [string](Get-RequiredArg $request 'folder')
            $fileNames = @(Get-RequiredArg $request 'fileNames' | ForEach-Object { [string]$_ })
            $code = [string](Get-RequiredArg $request 'code')
            $folderName = [string](Get-Arg $request 'folderName' '')
            $timeoutSec = [int](Get-Arg $request 'timeoutSec' 300)
            $app = $null
            try {
                $app = Get-RunningApp
                Start-EdzioSend -ProcessId $app.Process.Id -Window $app.Window -Folder $folder -FileNames $fileNames -FolderName $folderName -Code $code
                Write-GuestLog 'send started'
                Wait-EdzioSendComplete -Window $app.Window -TimeoutSec $timeoutSec
                Write-GuestLog 'send complete'
            }
            catch {
                if (Test-AppExited $app) {
                    $data['crashEvidence'] = Save-Crash
                    throw 'app exited after the file picker (see #28)'
                }
                throw
            }
        }
        'PageSmoke' {
            $app = $null
            try {
                $app = Start-GuestApp
                $checks = @(Invoke-EdzioPageSmoke -Process $app.Process -Window $app.Window -ReceiveOnly)
                foreach ($check in $checks) { Write-GuestLog ('{0} {1}: {2} - {3}' -f $(if ($check.Ok) { 'PASS' } else { 'FAIL' }), $check.Page, $check.Check, $check.Detail) }
                $data['checks'] = $checks
                $crashed = @(Get-CrashedCheck -Checks $checks)
                if ($crashed.Count -gt 0 -or (Test-AppExited $app)) { $data['crashEvidence'] = Save-Crash }
            }
            finally {
                try { Stop-EdzioApp -ExePath $guestExe } catch { Write-GuestLog ('stop app failed: {0}' -f $_.Exception.Message) }
            }
        }
        'HashFiles' {
            $folder = [string](Get-RequiredArg $request 'folder')
            $fileNames = @(Get-RequiredArg $request 'fileNames' | ForEach-Object { [string]$_ })
            $data['hashes'] = Get-FileHashMap -Folder $folder -FileNames $fileNames
        }
        'HashTree' {
            $data['hashes'] = Get-SourceHashMap -Path ([string](Get-RequiredArg $request 'path'))
        }
        'HashFolder' {
            $data['hashes'] = Get-FileTreeHashMap -Root ([string](Get-RequiredArg $request 'folder')) -Prefix ([string](Get-Arg $request 'prefix' ''))
        }
        'ListDirs' {
            $data['dirs'] = [string[]]@(Get-FolderTreeList -Root ([string](Get-RequiredArg $request 'folder')) -Prefix ([string](Get-Arg $request 'prefix' '')))
        }
        'DeleteFiles' {
            $folder = [string](Get-RequiredArg $request 'folder')
            $fileNames = @(Get-Arg $request 'fileNames' @())
            $folderNames = @(Get-Arg $request 'folderNames' @())
            if ($fileNames.Count + $folderNames.Count -eq 0) { throw 'The request has no "fileNames" or "folderNames" value.' }
            $deleted = 0
            foreach ($name in $fileNames) {
                $path = Join-Path $folder ([string]$name)
                if (Test-Path -LiteralPath $path -PathType Leaf) {
                    Remove-Item -LiteralPath $path -Force
                    $deleted++
                }
            }
            foreach ($name in $folderNames) {
                # Delete only a direct child folder of folder.
                $text = [string]$name
                if ([string]::IsNullOrEmpty($text) -or $text -match '[\\/]' -or $text -match '\.\.') {
                    throw ('The folder name "{0}" is not a plain name.' -f $text)
                }
                $path = Join-Path $folder $text
                if (Test-Path -LiteralPath $path -PathType Container) {
                    Remove-Item -LiteralPath $path -Recurse -Force
                    $deleted++
                }
            }
            $data['deleted'] = $deleted
        }
        'RunCli' {
            $arguments = @(Get-RequiredArg $request 'arguments' | ForEach-Object { [string]$_ })
            $timeoutSec = [int](Get-Arg $request 'timeoutSec' 300)
            $stdOutPath = Join-Path $resultsDir ('{0}.stdout.txt' -f $RequestId)
            $stdErrPath = Join-Path $resultsDir ('{0}.stderr.txt' -f $RequestId)
            $quoted = @($arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } })
            $process = Start-Process -FilePath $guestCli -ArgumentList ($quoted -join ' ') -NoNewWindow -PassThru `
                -RedirectStandardOutput $stdOutPath -RedirectStandardError $stdErrPath
            # Read the handle now. Without it, ExitCode can be empty after the exit.
            $null = $process.Handle
            $timedOut = -not $process.WaitForExit(($timeoutSec + 30) * 1000)
            if ($timedOut) {
                try { $process.Kill() } catch { }
                [void]$process.WaitForExit(10000)
            }
            $exitCode = -1
            if ($process.HasExited) { $exitCode = $process.ExitCode }
            $data['exitCode'] = $exitCode
            $data['timedOut'] = $timedOut
            $data['stdout'] = ''
            $data['stderr'] = ''
            if (Test-Path -LiteralPath $stdOutPath) { $data['stdout'] = [System.IO.File]::ReadAllText($stdOutPath) }
            if (Test-Path -LiteralPath $stdErrPath) { $data['stderr'] = [System.IO.File]::ReadAllText($stdErrPath) }
            Write-GuestLog ('CLI exit {0}, timed out {1}' -f $exitCode, $timedOut)
            if ($exitCode -ne 0) { throw ('Edzio.TransferCli exit {0}' -f $exitCode) }
        }
        default {
            throw ('Unknown action "{0}".' -f $action)
        }
    }
    $data.ok = $true
}
catch {
    $data.ok = $false
    $data.error = $_.Exception.Message
    try { Write-GuestLog ('ERROR {0}' -f $_.Exception.Message) } catch { }
}

try {
    Write-JsonFile -InputObject ([pscustomobject]$data) -Path $resultPath
}
catch {
    # ScenarioCore did not load. Write the JSON without it.
    $json = ConvertTo-Json -InputObject ([pscustomobject]$data) -Depth 10
    [System.IO.File]::WriteAllText($resultPath + '.tmp', $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath ($resultPath + '.tmp') -Destination $resultPath -Force
}
try { Write-GuestLog ('end request, ok={0}' -f $data.ok) } catch { }
