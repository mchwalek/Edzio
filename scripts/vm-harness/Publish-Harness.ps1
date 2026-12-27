<#
.SYNOPSIS
Publishes the desktop app and copies it and the harness scripts to the host harness folder and to the VM.
.DESCRIPTION
Steps:
1. Runs scripts/publish-desktop.ps1 -SkipTests (not with -SkipPublish).
   Then, without -CliDir, it publishes tools/Edzio.TransferCli to
   %LOCALAPPDATA%\EdzioHarness\cli-publish and uses that folder as -CliDir.
2. Stops the host harness app and copies the exe to
   %LOCALAPPDATA%\EdzioHarness\app\Edzio.Desktop.exe.
3. Stops the guest app and copies the exe to the guest desktop.
4. Copies the guest scripts that exist to C:\Users\vboxuser\EdzioHarness\.
5. With -CliDir: copies the whole CLI publish folder to
   %LOCALAPPDATA%\EdzioHarness\cli and to C:\Users\vboxuser\EdzioHarness\cli.
Steps 3 to 5 need $env:VM_PASS. The script checks it first, before the
publish. The publish step runs without VM_PASS in its environment. With
-WhatIf the script prints the steps and runs nothing.
.PARAMETER SkipPublish
Uses the exe from the last publish. Does not run publish-desktop.ps1.
Without -CliDir, it copies the last CLI publish folder
(%LOCALAPPDATA%\EdzioHarness\cli-publish) when that folder exists, and prints a line about it.
.PARAMETER CliDir
The publish folder of tools/Edzio.TransferCli. Without -SkipPublish, the
script publishes the CLI itself when this parameter is not set.
.PARAMETER WhatIf
Prints the steps. Runs no step.
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Publish-Harness.ps1 -SkipPublish -WhatIf
#>
[CmdletBinding()]
param(
    [switch]$SkipPublish,
    [string]$CliDir,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)
Import-Module (Join-Path $here 'VmHarness.psm1') -Force
Import-Module (Join-Path $here 'EdzioUia.psm1') -Force

# Scripts that run in the guest. The script copies the ones that exist.
$GuestScripts = @('HarnessCore.psm1', 'EdzioUia.psm1', 'ScenarioCore.psm1', 'Invoke-GuestUia.ps1')

$publishScript = Join-Path $repoRoot 'scripts\publish-desktop.ps1'
$publishedExe = Join-Path $repoRoot 'src\Edzio.Desktop\bin\Release\net10.0-windows10.0.19041.0\win-x64\publish\Edzio.Desktop.exe'
$guestDesktop = Split-Path -Parent $GuestExePath

function Write-Step {
    param([string]$Text)
    if ($WhatIf) { Write-Output ('[publish] would {0}' -f $Text) }
    else { Write-Output ('[publish] {0}' -f $Text) }
}

if ($PSBoundParameters.ContainsKey('CliDir') -and -not (Test-Path -LiteralPath $CliDir -PathType Container)) {
    throw ('The CLI folder does not exist: {0}' -f $CliDir)
}

# Fail fast: the guest steps need the password, and the publish takes minutes.
if (-not $WhatIf) { Assert-VmPassword }

if ($SkipPublish) {
    Write-Output '[publish] skip publish-desktop.ps1 (-SkipPublish)'
    if (-not $PSBoundParameters.ContainsKey('CliDir')) {
        $lastCliDir = Join-Path $HostHarnessDir 'cli-publish'
        if (Test-Path -LiteralPath $lastCliDir -PathType Container) {
            Write-Output ('[publish] -SkipPublish without -CliDir: use the last CLI publish folder {0}' -f $lastCliDir)
            $CliDir = $lastCliDir
            $PSBoundParameters['CliDir'] = $lastCliDir
        }
    }
}
else {
    Write-Step ('run {0} -SkipTests (without VM_PASS in its environment)' -f $publishScript)
    if (-not $WhatIf) {
        # dotnet, MSBuild nodes and the compiler server can outlive this script. They must not get the password.
        Invoke-WithoutVmPassword { & $publishScript -SkipTests }
    }

    # Publish the transfer CLI too. An explicit -CliDir replaces this folder.
    $cliProject = Join-Path $repoRoot 'tools\Edzio.TransferCli\Edzio.TransferCli.csproj'
    $cliPublishDir = Join-Path $HostHarnessDir 'cli-publish'
    if ($PSBoundParameters.ContainsKey('CliDir')) {
        Write-Output ('[publish] skip the CLI publish (-CliDir {0})' -f $CliDir)
    }
    else {
        # The guest has no .NET runtime. Live evidence: a framework-dependent CLI exited 126 in the guest.
        Write-Step ('run dotnet publish {0} -c Release -r win-x64 --self-contained true -o {1} (without VM_PASS in its environment)' -f $cliProject, $cliPublishDir)
        if (-not $WhatIf) {
            if (Test-Path -LiteralPath $cliPublishDir) { Remove-Item -LiteralPath $cliPublishDir -Recurse -Force }
            Invoke-WithoutVmPassword {
                & dotnet publish $cliProject -c Release -r win-x64 --self-contained true -o $cliPublishDir
                if ($LASTEXITCODE -ne 0) { throw ('dotnet publish of Edzio.TransferCli failed (exit {0}).' -f $LASTEXITCODE) }
            }
        }
        $CliDir = $cliPublishDir
        $PSBoundParameters['CliDir'] = $cliPublishDir
    }
}

if (-not $WhatIf -and -not (Test-Path -LiteralPath $publishedExe -PathType Leaf)) {
    throw ('The published exe does not exist: {0}. Run without -SkipPublish.' -f $publishedExe)
}

Write-Step ('stop the host harness app at {0}' -f $HostExePath)
if (-not $WhatIf) { Stop-EdzioApp -ExePath $HostExePath }

Write-Step ('copy {0} to {1}' -f $publishedExe, $HostExePath)
if (-not $WhatIf) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $HostExePath) -Force | Out-Null
    Copy-Item -LiteralPath $publishedExe -Destination $HostExePath -Force
}

Write-Step 'stop Edzio.Desktop.exe in the guest (taskkill /IM Edzio.Desktop.exe /F)'
if (-not $WhatIf) {
    Stop-GuestEdzioApp
    # Give Windows time to release the exe file.
    Start-Sleep -Seconds 1
}

Write-Step ('copy the exe to the guest folder {0}' -f $guestDesktop)
if (-not $WhatIf) { Copy-ToGuest -Source $publishedExe -GuestDirectory $guestDesktop }

$scriptPaths = @($GuestScripts | ForEach-Object { Join-Path $here $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
$missing = @($GuestScripts | Where-Object { -not (Test-Path -LiteralPath (Join-Path $here $_) -PathType Leaf) })
if ($missing.Count -gt 0) {
    Write-Output ('[publish] skip guest scripts that do not exist: {0}' -f ($missing -join ', '))
}
if ($scriptPaths.Count -gt 0) {
    Write-Step ('copy {0} to the guest folder {1}' -f ((@($scriptPaths | ForEach-Object { Split-Path -Leaf $_ })) -join ', '), $GuestHarnessDir)
    if (-not $WhatIf) { Copy-ToGuest -Source $scriptPaths -GuestDirectory $GuestHarnessDir }
}

if ($PSBoundParameters.ContainsKey('CliDir')) {
    # With -WhatIf the CLI publish did not run, so the folder can be missing.
    $cliFull = $CliDir
    if (Test-Path -LiteralPath $CliDir) { $cliFull = (Resolve-Path -LiteralPath $CliDir).ProviderPath }

    Write-Step ('replace {0} with the contents of {1}' -f $HostCliDir, $cliFull)
    if (-not $WhatIf) {
        if (Test-Path -LiteralPath $HostCliDir) { Remove-Item -LiteralPath $HostCliDir -Recurse -Force }
        New-Item -ItemType Directory -Path $HostCliDir -Force | Out-Null
        # -LiteralPath: a folder name with [ or ] must not act as a wildcard.
        Get-ChildItem -LiteralPath $cliFull | Copy-Item -Destination $HostCliDir -Recurse -Force
    }

    Write-Step ('replace the guest folder {0} with the contents of {1}' -f $GuestCliDir, $cliFull)
    if (-not $WhatIf) {
        Remove-GuestDirectory -GuestDirectory $GuestCliDir
        $files = @(Get-ChildItem -LiteralPath $cliFull -File | ForEach-Object { $_.FullName })
        $folders = @(Get-ChildItem -LiteralPath $cliFull -Directory | ForEach-Object { $_.FullName })
        if ($files.Count -gt 0) { Copy-ToGuest -Source $files -GuestDirectory $GuestCliDir }
        # A host subfolder becomes a subfolder of the guest CLI folder with the same name.
        if ($folders.Count -gt 0) { Copy-ToGuest -Source $folders -GuestDirectory $GuestCliDir -Recurse }
    }
}
else {
    Write-Output '[publish] skip the CLI copy (no -CliDir)'
}

Write-Step 'finish'
