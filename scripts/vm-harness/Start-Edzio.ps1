<#
.SYNOPSIS
Starts the harness copy of the desktop app on the host, in the VM, or on both.
.DESCRIPTION
Host: Start-EdzioApp on %LOCALAPPDATA%\EdzioHarness\app\Edzio.Desktop.exe. It
stops an earlier harness instance first, and it stops with an error when
another copy of the app runs.
VM: stops the guest app, then starts C:\Users\vboxuser\Desktop\Edzio.Desktop.exe
in the session of the logged-in user through a scheduled task. Needs
$env:VM_PASS. With -WhatIf the script prints the steps and runs nothing.
.PARAMETER Target
Host, Vm or Both.
.PARAMETER WhatIf
Prints the steps. Runs no step.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Start-Edzio.ps1 -Target Both
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Host', 'Vm', 'Both')][string]$Target,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'VmHarness.psm1') -Force

function Write-Step {
    param([string]$Text)
    if ($WhatIf) { Write-Output ('[start] would {0}' -f $Text) }
    else { Write-Output ('[start] {0}' -f $Text) }
}

$useVm = ($Target -eq 'Vm' -or $Target -eq 'Both')
if ($useVm -and -not $WhatIf) { Assert-VmPassword }

if ($Target -eq 'Host' -or $Target -eq 'Both') {
    Write-Step ('start {0} on the host (without VM_PASS in its environment) and wait for its window' -f $HostExePath)
    if (-not $WhatIf) {
        Import-Module (Join-Path $here 'EdzioUia.psm1') -Force
        $process = Invoke-WithoutVmPassword { Start-EdzioApp -ExePath $HostExePath }
        Write-Output ('[start] host app runs (process {0})' -f $process.Id)
    }
}

if ($useVm) {
    Write-Step 'stop Edzio.Desktop.exe in the guest'
    if (-not $WhatIf) { Stop-GuestEdzioApp }
    Write-Step ('start {0} in the guest user session (scheduled task EdzioHarnessApp)' -f $GuestExePath)
    if (-not $WhatIf) {
        Start-GuestInteractive -CommandLine $GuestExePath -TaskName 'EdzioHarnessApp'
        Write-Output '[start] guest app started'
    }
}
