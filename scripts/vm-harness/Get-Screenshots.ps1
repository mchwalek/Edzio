<#
.SYNOPSIS
Saves host.png (the host screen) and vm.png (the VM screen) to a folder.
.DESCRIPTION
Needs no password. The script tries both screenshots. It exits with code 1
when one of them fails. With -WhatIf the script prints the steps and runs
nothing.
.PARAMETER OutDir
The folder for the PNG files. The script creates it when it does not exist.
.PARAMETER WhatIf
Prints the steps. Runs no step.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Get-Screenshots.ps1 -OutDir C:\run\shots
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'VmHarness.psm1') -Force

$outFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$hostPng = Join-Path $outFull 'host.png'
$vmPng = Join-Path $outFull 'vm.png'

if ($WhatIf) {
    Write-Output ('[screenshots] would save {0}' -f $hostPng)
    Write-Output ('[screenshots] would save {0}' -f $vmPng)
    return
}

$failed = 0
try {
    Save-HostScreenshot -Path $hostPng
    Write-Output ('[screenshots] saved {0}' -f $hostPng)
}
catch {
    $failed++
    Write-Output ('[screenshots] FAILED host screenshot: {0}' -f $_.Exception.Message)
}
try {
    Save-VmScreenshot -Path $vmPng
    Write-Output ('[screenshots] saved {0}' -f $vmPng)
}
catch {
    $failed++
    Write-Output ('[screenshots] FAILED VM screenshot: {0}' -f $_.Exception.Message)
}
if ($failed -gt 0) { exit 1 }
