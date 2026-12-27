<#
.SYNOPSIS
Runs the round trip: files go from the host to the VM and back, over LAN and over WebRTC.
.DESCRIPTION
For each transport (Lan first, then WebRtc):
1. WebRtc only: switch the VM NIC to NAT (Set-VmNicNat).
2. Make a new test file set and a nested test folder (New-TestFolderTree:
   3 files in 3 levels and 2 empty folders) on the host.
3. HostToVm: Invoke-TransferTest.ps1 sends the files and the folder to the VM.
4. VmToHost: Invoke-TransferTest.ps1 sends the files and the folder that the
   VM received back to the host. The script then compares the returned files
   and the returned folder tree, empty folders included, with the host
   originals.
5. Delete the received files and folders on both machines.
6. WebRtc only: switch the NIC back to bridged (Restore-VmNic, in a finally
   block, also after Ctrl+C), wait for a bridged address (not 10.0.2.*) and
   print it.
Scenario folders in OutDir: lan-HostToVm, lan-VmToHost, webrtc-HostToVm,
webrtc-VmToHost. Each has result.json, the logs and the CLI output.
Writes <OutDir>\summary.json { runId, startedAt, scenarios, ok, nicRestored }.
Console: one "[roundtrip] ..." line per step, one PASS or FAIL line per
scenario, and "RESULT: PASS" or "RESULT: FAIL (<n> of <m> scenarios failed)".
Exit code 0 or 1.
Needs $env:VM_PASS, except with -WhatIf.
.PARAMETER OutDir
The folder for the scenario folders and summary.json.
.PARAMETER Transport
The transports to run. Default: Lan and WebRtc.
.PARAMETER Redact
Mask public IP addresses in the collected logs.
.PARAMETER WhatIf
Check VBoxManage, the VM state, the host app and CLI and the NIC state, print
the plan and stop. Runs nothing that needs VM_PASS. Does not switch the NIC.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-RoundTrip.ps1 -OutDir C:\run\roundtrip -Redact
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
    [ValidateSet('Lan', 'WebRtc')][string[]]$Transport = @('Lan', 'WebRtc'),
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

# Transport can arrive as one comma-separated string through powershell.exe -File.
$Transport = @($Transport | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
$runId = New-RunId
$startTime = Get-Date
$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$summaryPath = Join-Path $outFull 'summary.json'
$plan = @(Get-RoundTripPlan -Transport $Transport)
$transferScript = Join-Path $here 'Invoke-TransferTest.ps1'

function Write-Step {
    param([string]$Text)
    Write-Host ('[roundtrip] {0}' -f $Text)
}

Write-Step ('run {0}, {1} scenarios: {2}' -f $runId, $plan.Count, (($plan | ForEach-Object { $_.Name }) -join ', '))
foreach ($item in $plan) {
    $network = 'bridged'
    if ($item.Transport -eq 'WebRtc') { $network = 'NAT' }
    Write-Step ('plan {0}: VM NIC {1}, sender CLI --transport {2}, receiver desktop app, expect {3}, folder {4}' -f $item.Name, $network, (Get-CliTransportArg -Transport $item.Transport -Direction $item.Direction), (Get-ExpectedChannelType -Transport $item.Transport), (Join-Path $outFull $item.Name))
}

if ($WhatIf) {
    $checks = @(Test-ScenarioPrerequisite -NeedHostCli -NeedBridged)
    foreach ($check in $checks) {
        $state = 'FAIL'
        if ($check.Ok) { $state = 'OK' }
        Write-Step ('prerequisite {0} {1}: {2}' -f $state, $check.Name, $check.Detail)
    }
    Write-Step ('would write {0}' -f $summaryPath)
    if (@($checks | Where-Object { -not $_.Ok }).Count -gt 0) { exit 1 }
    exit 0
}

$results = New-Object System.Collections.Generic.List[object]
$nicRestored = $true
$workDir = Join-Path $HostHarnessDir ('roundtrip\{0}' -f $runId)

function Add-ScenarioResult {
    param($Result)
    $results.Add($Result)
    $name = Get-ScenarioName -Transport $Result.transport -Direction $Result.direction
    $resultPath = Join-Path (Join-Path $outFull $name) 'result.json'
    foreach ($line in @(Format-ScenarioLine -Prefix 'roundtrip' -Name $name -Result $Result -ResultPath $resultPath)) { Write-Host $line }
}

function Invoke-Scenario {
    # Runs Invoke-TransferTest.ps1 -PassThru and returns its result object.
    param([string]$TransportName, [string]$Direction, [string]$SourceFolder, [string[]]$FileNames, [string]$SendFolder)
    $folder = Join-Path $outFull (Get-ScenarioName -Transport $TransportName -Direction $Direction)
    $result = @(& $transferScript -Transport $TransportName -Direction $Direction -SourceFolder $SourceFolder -FileNames $FileNames `
            -SendFolder $SendFolder -OutDir $folder -Redact:$Redact -RestoreNicFirst:($TransportName -eq 'WebRtc') -PassThru) | Select-Object -Last 1
    if ($null -eq $result) { throw 'Invoke-TransferTest.ps1 returned no result' }
    return $result
}

function Add-ResultProblem {
    # Adds problems to a scenario result and writes its result.json again.
    param($Result, [string[]]$Problems)
    if (@($Problems).Count -eq 0) { return }
    $Result.problems = [string[]](@($Result.problems) + @($Problems))
    $Result.ok = $false
    foreach ($problem in $Problems) { Write-Step ('PROBLEM {0}' -f $problem) }
    $folder = Join-Path $outFull (Get-ScenarioName -Transport $Result.transport -Direction $Result.direction)
    try { Write-JsonFile -InputObject $Result -Path (Join-Path $folder 'result.json') } catch { Write-Step ('could not update result.json: {0}' -f $_.Exception.Message) }
}

try {
    Assert-VmPassword
    New-Item -ItemType Directory -Path $outFull -Force | Out-Null
    $failedChecks = @(Test-ScenarioPrerequisite -NeedHostCli -NeedBridged -NeedPassword | Where-Object { -not $_.Ok })
    if ($failedChecks.Count -gt 0) {
        throw ('prerequisites failed: {0}' -f (($failedChecks | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Detail }) -join '; '))
    }

    foreach ($transportName in @($plan | ForEach-Object { $_.Transport } | Select-Object -Unique)) {
        $hostToVm = $null
        $vmToHost = $null
        $names = @()
        $treeName = ''
        $hostSource = Join-Path $workDir $transportName.ToLowerInvariant()
        try {
            if ($transportName -eq 'WebRtc') {
                Write-Step 'switch the VM NIC to NAT'
                Set-VmNicNat
                Write-Step 'the VM NIC is NAT'
            }
            $names = @(New-TestFileSet -Folder $hostSource -RunId $runId)
            $treeName = New-TestFolderTree -Folder $hostSource -RunId $runId
            $originals = Get-FileHashMap -Folder $hostSource -FileNames $names
            $treeOriginals = Get-SourceHashMap -Path (Join-Path $hostSource $treeName)
            Write-Step ('{0}: made {1} test files and the nested folder {2} ({3} files, 2 empty folders) in {4}' -f $transportName, $names.Count, $treeName, $treeOriginals.Count, $hostSource)

            $hostToVm = Invoke-Scenario -TransportName $transportName -Direction HostToVm -SourceFolder $hostSource -FileNames $names -SendFolder $treeName
            Add-ScenarioResult $hostToVm
            if (-not $hostToVm.ok) {
                $vmToHost = New-SkippedTransferResult -Transport $transportName -Direction VmToHost -Reason 'HostToVm failed, the VM has no files to send back'
            }
            else {
                $vmToHost = Invoke-Scenario -TransportName $transportName -Direction VmToHost -SourceFolder ([string]$hostToVm.receivedFolder) -FileNames $names -SendFolder $treeName
                # Compare the returned files and the returned tree with the host originals.
                if (-not [string]::IsNullOrEmpty([string]$vmToHost.receivedFolder)) {
                    $returned = Get-FileHashMap -Folder ([string]$vmToHost.receivedFolder) -FileNames $names
                    $returnedTree = Join-Path ([string]$vmToHost.receivedFolder) $treeName
                    $treeReturned = Get-FileTreeHashMap -Root $returnedTree -Prefix $treeName
                    foreach ($key in @($treeOriginals.Keys)) { $originals[$key] = $treeOriginals[$key] }
                    foreach ($key in @($treeReturned.Keys)) { $returned[$key] = $treeReturned[$key] }
                    $roundTripProblems = @(Compare-FileHashMap -Expected $originals -Actual $returned | ForEach-Object { 'returned file differs from the host original: {0}' -f $_ })
                    $originalDirs = @(Get-FolderTreeList -Root (Join-Path $hostSource $treeName) -Prefix $treeName)
                    $returnedDirs = @(Get-FolderTreeList -Root $returnedTree -Prefix $treeName)
                    $roundTripProblems += @(Compare-FolderList -Expected $originalDirs -Actual $returnedDirs | ForEach-Object { 'returned tree: {0}' -f $_ })
                    Add-ResultProblem -Result $vmToHost -Problems $roundTripProblems
                    if ($roundTripProblems.Count -eq 0) { Write-Step ('{0}: all {1} returned files and all {2} returned folders match the host originals' -f $transportName, $originals.Count, $originalDirs.Count) }
                }
            }
            Add-ScenarioResult $vmToHost
        }
        catch {
            $reason = $_.Exception.Message
            Write-Step ('{0}: FAILED {1}' -f $transportName, $reason)
            if ($null -eq $hostToVm) { Add-ScenarioResult (New-SkippedTransferResult -Transport $transportName -Direction HostToVm -Reason $reason) }
            if ($null -eq $vmToHost) { Add-ScenarioResult (New-SkippedTransferResult -Transport $transportName -Direction VmToHost -Reason $reason) }
        }
        finally {
            # The NIC comes first: the guest cleanup is slow, and a second Ctrl+C there must not leave the NIC on NAT.
            $cleanup = {
                # Delete the received files on both machines.
                if ($names.Count -gt 0) {
                    if ($null -ne $hostToVm -and -not [string]::IsNullOrEmpty([string]$hostToVm.receivedFolder)) {
                        try {
                            $deleteData = @{ folder = [string]$hostToVm.receivedFolder; fileNames = $names }
                            if (-not [string]::IsNullOrEmpty($treeName)) { $deleteData['folderNames'] = @($treeName) }
                            Invoke-GuestUiaAction -Action DeleteFiles -Data $deleteData -Mode Hidden | Out-Null
                            Write-Step ('{0}: deleted the received files in the guest folder {1}' -f $transportName, $hostToVm.receivedFolder)
                        }
                        catch {
                            Write-Step ('{0}: delete the received files in the guest failed: {1}' -f $transportName, $_.Exception.Message)
                        }
                    }
                    $returnedFolderProperty = $null
                    if ($null -ne $vmToHost) { $returnedFolderProperty = $vmToHost.PSObject.Properties['receivedFolder'] }
                    if ($null -ne $returnedFolderProperty -and -not [string]::IsNullOrEmpty([string]$returnedFolderProperty.Value)) {
                        foreach ($name in $names) {
                            Remove-Item -LiteralPath (Join-Path ([string]$returnedFolderProperty.Value) $name) -Force -ErrorAction SilentlyContinue
                        }
                        if (-not [string]::IsNullOrEmpty($treeName)) {
                            $returnedTreePath = Join-Path ([string]$returnedFolderProperty.Value) $treeName
                            if (Test-Path -LiteralPath $returnedTreePath -PathType Container) {
                                Remove-Item -LiteralPath $returnedTreePath -Recurse -Force -ErrorAction SilentlyContinue
                            }
                        }
                        Write-Step ('{0}: deleted the received files in the host folder {1}' -f $transportName, $returnedFolderProperty.Value)
                    }
                }
                if (Test-Path -LiteralPath $hostSource) { Remove-Item -LiteralPath $hostSource -Recurse -Force -ErrorAction SilentlyContinue }
            }
            if ($transportName -eq 'WebRtc') {
                Write-Step 'switch the VM NIC back to bridged'
                $nicResult = Invoke-NicRestoreFirst -Cleanup $cleanup
                if ($nicResult.NicRestored) {
                    Write-Step ('the VM NIC is bridged again, guest IP {0}' -f $nicResult.Ip)
                }
                else {
                    $nicRestored = $false
                    Write-Step ('FAILED to restore the VM NIC: {0}. Run Set-VmNetworkMode.ps1 -Mode Bridged.' -f $nicResult.Error)
                }
            }
            else {
                & $cleanup
            }
        }
    }
}
catch {
    Write-Step ('FAILED {0}' -f $_.Exception.Message)
}
finally {
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    # Check the final NIC state also when no WebRtc scenario ran.
    try {
        $nic = Get-VmNicState
        if ($nic.Mode -ne 'bridged') {
            $nicRestored = $false
            Write-Step ('the VM NIC is "{0}" at the end, not bridged. Run Set-VmNetworkMode.ps1 -Mode Bridged.' -f $nic.Mode)
        }
    }
    catch {
        $nicRestored = $false
        Write-Step ('could not read the VM NIC state: {0}' -f $_.Exception.Message)
    }
}

$summary = New-RoundTripSummary -RunId $runId -StartedAt $startTime -Scenarios $results.ToArray() -NicRestored $nicRestored
try {
    Write-JsonFile -InputObject $summary -Path $summaryPath
    Write-Step ('summary {0}' -f $summaryPath)
}
catch {
    Write-Step ('could not write {0}: {1}' -f $summaryPath, $_.Exception.Message)
}
$maskFailed = $false
if ($Redact) {
    # After the last write: summary.json and every scenario file are masked too.
    try {
        $maskedCount = Protect-TextFileTree -Folder $outFull
        Write-Step ('-Redact: masked public IP addresses in {0} text file(s) under {1}' -f $maskedCount, $outFull)
    }
    catch {
        $maskFailed = $true
        Write-Step ('FAIL -Redact: {0}' -f $_.Exception.Message)
    }
}
Write-Host (Format-RoundTripFinalLine -Scenarios $results.ToArray() -Planned $plan.Count -NicRestored $nicRestored)
if ($summary.ok -and -not $maskFailed) { exit 0 }
exit 1
