<#
.SYNOPSIS
Runs the UI smoke test of the desktop app on the host and in the VM.
.DESCRIPTION
Every step is required. There is no switch to skip a step.
1. Host page checks: starts the host app and runs Invoke-EdzioPageSmoke
   (Home, Settings, Send with the real file picker, the real folder picker
   and the Clear button, Receive).
2. VM page check: only the Receive page (the pairing code shows), through
   Invoke-GuestUia.ps1 (action PageSmoke) in a scheduled task on the guest
   desktop. The UI transfer needs this page. The VM runs no Home, Settings or
   Send checks.
3. One UI transfer: Invoke-TransferTest.ps1 -Transport Lan -Direction
   HostToVm -UiSender -SendFolder into <OutDir>\ui-transfer. The host Send
   page sends 4 files and a nested folder with empty subfolders. The script first checks that
   the VM NIC is bridged.
When an app exits during a check (#28), the script saves the crash evidence
(host: <OutDir>\host-crash, VM: <OutDir>\vm-crash) and prints its path. It
does not retry.
Writes <OutDir>\ui-smoke-summary.json
{ runId, startedAt, host, vm, transfer, crashes: [{ machine, check, evidencePath }], ok }.
Console: "[ui-smoke] PASS|FAIL <machine> <page>: <check> - <detail>",
"[ui-smoke] CRASH <machine> evidence: <path> (see #28)", and a final line
"UI SMOKE: PASS" or "UI SMOKE: FAIL (<n> checks failed)". Exit code 0 or 1.
Needs $env:VM_PASS, except with -WhatIf.
.PARAMETER OutDir
The folder for the summary, the transfer result, the logs and the crash evidence.
.PARAMETER Redact
Mask public IP addresses in the collected logs.
.PARAMETER WhatIf
Print the plan and the prerequisites. Run nothing that needs VM_PASS.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-UiSmoke.ps1 -OutDir C:\run\ui-smoke
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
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
Import-Module (Join-Path $here 'EdzioUia.psm1')

$runId = New-RunId
$startTime = Get-Date
$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$summaryPath = Join-Path $outFull 'ui-smoke-summary.json'
$transferDir = Join-Path $outFull 'ui-transfer'

function Write-Step {
    param([string]$Text)
    Write-Host ('[ui-smoke] {0}' -f $Text)
}

Write-Step ('run {0}: 1. host page checks, 2. VM Receive page check, 3. UI transfer Lan HostToVm into {1}' -f $runId, $transferDir)

if ($WhatIf) {
    $checks = @(Test-ScenarioPrerequisite -NeedBridged)
    foreach ($check in $checks) {
        $state = 'FAIL'
        if ($check.Ok) { $state = 'OK' }
        Write-Step ('prerequisite {0} {1}: {2}' -f $state, $check.Name, $check.Detail)
    }
    Write-Step ('would write {0}' -f $summaryPath)
    if (@($checks | Where-Object { -not $_.Ok }).Count -gt 0) { exit 1 }
    exit 0
}

$hostChecks = New-Object System.Collections.Generic.List[object]
$vmChecks = New-Object System.Collections.Generic.List[object]
$crashes = New-Object System.Collections.Generic.List[object]
$transfer = $null

function Add-Check {
    param([string]$Machine, $Check)
    if ($Machine -eq 'host') { $hostChecks.Add($Check) } else { $vmChecks.Add($Check) }
    Write-Host (Format-UiSmokeCheckLine -Machine $Machine -Check $Check)
}

function Add-Crash {
    param([string]$Machine, [string]$CheckName, [string]$EvidencePath)
    $crashes.Add([pscustomobject][ordered]@{ machine = $Machine; check = $CheckName; evidencePath = $EvidencePath })
    Write-Host ('[ui-smoke] CRASH {0} evidence: {1} (see #28)' -f $Machine, $EvidencePath)
}

function Get-CrashCheckName {
    param([object[]]$Checks)
    $crashed = @(Get-CrashedCheck -Checks $Checks)
    if ($crashed.Count -gt 0) { return ('{0}: {1}' -f $crashed[0].Page, $crashed[0].Check) }
    return 'app process'
}

try {
    Assert-VmPassword
    New-Item -ItemType Directory -Path $outFull -Force | Out-Null
}
catch {
    Write-Step ('FAIL setup: {0}' -f $_.Exception.Message)
    Write-Host (Format-UiSmokeFinalLine -FailedCount 1)
    exit 1
}

# 1. Host page checks.
Write-Step ('1. host page checks ({0})' -f $HostExePath)
$hostFolder = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-smoke-' + $runId)
$hostProcess = $null
$hostStart = Get-Date
try {
    $hostProcess = Invoke-WithoutVmPassword { Start-EdzioApp -ExePath $HostExePath }
    $hostWindow = Get-EdzioWindow -ProcessId $hostProcess.Id -TimeoutSec 10
    $names = @(New-TestFileSet -Folder $hostFolder -RunId $runId)
    $treeName = New-TestFolderTree -Folder $hostFolder -RunId $runId
    foreach ($check in @(Invoke-EdzioPageSmoke -Process $hostProcess -Window $hostWindow -Folder $hostFolder -FileNames $names -FolderName $treeName)) {
        Add-Check -Machine 'host' -Check $check
    }
}
catch {
    Add-Check -Machine 'host' -Check (New-FailedCheck -Page 'App' -Check 'host page checks ran' -Detail $_.Exception.Message)
}
finally {
    $hostExited = $false
    if ($null -ne $hostProcess) {
        $hostProcess.Refresh()
        $hostExited = $hostProcess.HasExited
    }
    try { Stop-EdzioApp -ExePath $HostExePath } catch { Write-Step ('stop the host app failed: {0}' -f $_.Exception.Message) }
    if (Test-Path -LiteralPath $hostFolder) { Remove-Item -LiteralPath $hostFolder -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($hostExited -or @(Get-CrashedCheck -Checks $hostChecks.ToArray()).Count -gt 0) {
    if (-not $hostExited) {
        Add-Check -Machine 'host' -Check (New-FailedCheck -Page 'App' -Check 'stays running' -Detail 'app exited during the page checks')
    }
    try {
        $evidence = Save-EdzioCrashEvidence -Since $hostStart -OutDir (Join-Path $outFull 'host-crash') -WaitSec 30
        Add-Crash -Machine 'host' -CheckName (Get-CrashCheckName -Checks $hostChecks.ToArray()) -EvidencePath $evidence
    }
    catch {
        Add-Crash -Machine 'host' -CheckName (Get-CrashCheckName -Checks $hostChecks.ToArray()) -EvidencePath ('(not saved: {0})' -f $_.Exception.Message)
    }
}

# 2. VM page checks.
Write-Step '2. VM Receive page check (scheduled task on the guest desktop, PageSmoke action)'
try {
    Stop-GuestEdzioApp
    $request = Send-GuestUiaRequest -Action PageSmoke -Mode Interactive
    $smoke = Wait-GuestUiaResult -Request $request -Kind result -TimeoutSec 600
    $checksProperty = $smoke.PSObject.Properties['checks']
    if ($null -ne $checksProperty -and $null -ne $checksProperty.Value) {
        foreach ($check in @($checksProperty.Value)) { Add-Check -Machine 'vm' -Check $check }
    }
    if (-not $smoke.ok) {
        Add-Check -Machine 'vm' -Check (New-FailedCheck -Page 'App' -Check 'VM page checks ran' -Detail ([string]$smoke.error))
    }
    $crashProperty = $smoke.PSObject.Properties['crashEvidence']
    if ($null -ne $crashProperty -and $null -ne $crashProperty.Value) {
        $vmCrashDir = Join-Path $outFull 'vm-crash'
        try {
            Copy-GuestCrashEvidence -RequestId $request.RequestId -HostDirectory $vmCrashDir | Out-Null
            Add-Crash -Machine 'vm' -CheckName (Get-CrashCheckName -Checks $vmChecks.ToArray()) -EvidencePath $vmCrashDir
        }
        catch {
            Add-Crash -Machine 'vm' -CheckName (Get-CrashCheckName -Checks $vmChecks.ToArray()) -EvidencePath ('guest {0} (copy failed: {1})' -f $crashProperty.Value, $_.Exception.Message)
        }
    }
}
catch {
    Add-Check -Machine 'vm' -Check (New-FailedCheck -Page 'App' -Check 'VM page checks ran' -Detail $_.Exception.Message)
}
if ($vmChecks.Count -eq 0) {
    Add-Check -Machine 'vm' -Check (New-FailedCheck -Page 'App' -Check 'VM page checks ran' -Detail 'no checks came back from the guest')
}

# 3. One UI transfer, Lan HostToVm.
Write-Step '3. UI transfer Lan HostToVm (host Send page with the file picker, VM Receive page)'
$sendFolder = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-smoke-send-' + $runId)
try {
    $nic = Get-VmNicState
    if ($nic.Mode -ne 'bridged') {
        throw ('the VM NIC is "{0}", not bridged. Run Set-VmNetworkMode.ps1 -Mode Bridged.' -f $nic.Mode)
    }
    # The lease can be stale after an earlier switch to NAT: wait for a non-10.0.2.* address.
    $guestIp = Get-VmIPv4 -ExpectBridged -TimeoutSec 90
    Write-Step ('the VM NIC is bridged, guest IP {0}' -f $guestIp)
    $names = @(New-TestFileSet -Folder $sendFolder -RunId $runId)
    $treeName = New-TestFolderTree -Folder $sendFolder -RunId $runId
    # The result object is the last pipeline object of the script.
    $transfer = @(& (Join-Path $here 'Invoke-TransferTest.ps1') -Transport Lan -Direction HostToVm -SourceFolder $sendFolder `
            -FileNames $names -SendFolder $treeName -OutDir $transferDir -UiSender -Redact:$Redact -PassThru) | Select-Object -Last 1
    if ($null -eq $transfer) { throw 'Invoke-TransferTest.ps1 returned no result' }
    $crash = $transfer.PSObject.Properties['crashEvidence']
    if ($null -ne $crash -and $null -ne $crash.Value) {
        $machine = 'host'
        $machineProperty = $transfer.PSObject.Properties['crashMachine']
        if ($null -ne $machineProperty -and -not [string]::IsNullOrEmpty([string]$machineProperty.Value)) { $machine = [string]$machineProperty.Value }
        elseif (([string]$crash.Value) -like '*vm-crash*') { $machine = 'vm' }
        Write-Step ('CRASH {0} ui-transfer: {1}' -f $machine, [string]$crash.Value)
        Add-Crash -Machine $machine -CheckName 'ui-transfer' -EvidencePath ([string]$crash.Value)
    }
    # Delete the received files in the guest.
    if (-not [string]::IsNullOrEmpty([string]$transfer.receivedFolder)) {
        try {
            Invoke-GuestUiaAction -Action DeleteFiles -Data @{ folder = [string]$transfer.receivedFolder; fileNames = $names; folderNames = @($treeName) } -Mode Hidden | Out-Null
        }
        catch {
            Write-Step ('delete the received files in the guest failed: {0}' -f $_.Exception.Message)
        }
    }
}
catch {
    $transfer = New-TransferResult -Transport Lan -Direction HostToVm -SenderMode 'ui' -ReceiverMode 'ui' `
        -Problems @(('the UI transfer did not run: {0}' -f $_.Exception.Message)) -Extra @{ scenario = 'lan-HostToVm'; outDir = $transferDir }
    Write-Step ('FAIL ui-transfer: {0}' -f $_.Exception.Message)
}
finally {
    if (Test-Path -LiteralPath $sendFolder) { Remove-Item -LiteralPath $sendFolder -Recurse -Force -ErrorAction SilentlyContinue }
}
$transferState = 'FAIL'
if ($transfer.ok) { $transferState = 'PASS' }
Write-Step ('{0} ui-transfer lan-HostToVm: detail {1}' -f $transferState, (Join-Path $transferDir 'result.json'))

# Summary.
$summary = New-UiSmokeSummary -RunId $runId -StartedAt $startTime -HostChecks $hostChecks.ToArray() -VmChecks $vmChecks.ToArray() -Transfer $transfer -Crashes $crashes.ToArray()
try {
    Write-JsonFile -InputObject $summary -Path $summaryPath
    Write-Step ('summary {0}' -f $summaryPath)
}
catch {
    Write-Step ('could not write {0}: {1}' -f $summaryPath, $_.Exception.Message)
}
$failedCount = Get-UiSmokeFailureCount -HostChecks $hostChecks.ToArray() -VmChecks $vmChecks.ToArray() -Transfer $transfer
$maskFailed = $false
if ($Redact) {
    # After the last write: the summary, the transfer result and the crash evidence text files are masked too.
    try {
        $maskedCount = Protect-TextFileTree -Folder $outFull
        Write-Step ('-Redact: masked public IP addresses in {0} text file(s) under {1}' -f $maskedCount, $outFull)
    }
    catch {
        $maskFailed = $true
        Write-Step ('FAIL -Redact: {0}' -f $_.Exception.Message)
    }
}
Write-Host (Format-UiSmokeFinalLine -FailedCount $failedCount -CrashCount $crashes.Count)
if ($summary.ok -and -not $maskFailed) { exit 0 }
exit 1
