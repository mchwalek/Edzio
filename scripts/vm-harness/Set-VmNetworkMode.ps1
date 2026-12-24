<#
.SYNOPSIS
Switches the VM NIC 1 to NAT, or back to the saved bridged adapter.
.DESCRIPTION
Nat: Set-VmNicNat. It saves the bridged adapter to
%LOCALAPPDATA%\EdzioHarness\nic-state.json and waits for a 10.0.2.* address.
Bridged: Restore-VmNic. It reads the saved adapter, also after a crash, sets
the cable on and waits for a bridged address. When the VM is powered off, it
changes the NIC with modifyvm. Needs no password. With -WhatIf the script prints
the current NIC state and the steps, and changes nothing.
.PARAMETER Mode
Nat or Bridged.
.PARAMETER WhatIf
Prints the steps. Changes nothing.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Set-VmNetworkMode.ps1 -Mode Bridged
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Nat', 'Bridged')][string]$Mode,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'VmHarness.psm1') -Force

$statePath = Get-NicStatePath
$state = Get-VmNicState
Write-Output ('[network] VM is "{0}"; NIC 1 is "{1}" (bridge adapter "{2}", cable "{3}"); saved state file exists: {4}' -f $state.VmState, $state.Mode, $state.BridgeAdapter, $state.CableConnected, (Test-Path -LiteralPath $statePath))

if ($Mode -eq 'Nat') {
    if ($WhatIf) {
        Write-Output ('[network] would save the bridged adapter to {0}, switch NIC 1 to NAT, toggle the link and wait for a 10.0.2.* address' -f $statePath)
        return
    }
    try {
        Set-VmNicNat
    }
    catch {
        Write-Output '[network] FAILED to switch to NAT. To restore the bridged adapter, run this script with -Mode Bridged.'
        throw
    }
}
else {
    if ($WhatIf) {
        Write-Output ('[network] would read {0}, switch NIC 1 to the saved bridged adapter (modifyvm when the VM is off), set the cable on and wait for a bridged address when the VM runs (only the cable check when NIC 1 is bridged and the file does not exist)' -f $statePath)
        return
    }
    Restore-VmNic
}

$after = Get-VmNicState
# The address is information only. The switch functions already waited for the right address.
$ip = 'unknown'
try { $ip = Get-VmIPv4 -TimeoutSec 5 } catch { $ip = 'unknown (no address from the Guest Additions)' }
Write-Output ('[network] NIC 1 is "{0}" (cable "{1}"); guest IPv4 {2}' -f $after.Mode, $after.CableConnected, $ip)
