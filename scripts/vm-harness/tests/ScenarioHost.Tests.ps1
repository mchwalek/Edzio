# Pester 3.4 tests for the NIC-first cleanup and the crash evidence helper in ScenarioHost.psm1.
# No VM and no VM_PASS needed: every VM call is mocked.
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ScenarioHost.psm1'
Import-Module $modulePath -Force

Describe 'Invoke-NicRestoreFirst' {
    $global:nicOrder = New-Object System.Collections.Generic.List[string]

    It 'restores the NIC and gets the bridged IP before the cleanup runs' {
        $global:nicOrder.Clear()
        Mock -ModuleName ScenarioHost Restore-VmNic { $global:nicOrder.Add('restore') }
        Mock -ModuleName ScenarioHost Get-VmIPv4 { $global:nicOrder.Add('ip'); '192.168.1.50' }
        $result = Invoke-NicRestoreFirst -Cleanup { $global:nicOrder.Add('cleanup') }
        ($global:nicOrder -join ',') | Should Be 'restore,ip,cleanup'
        $result.NicRestored | Should Be $true
        $result.Ip | Should Be '192.168.1.50'
    }

    It 'still runs the cleanup when the restore fails and reports the error' {
        $global:nicOrder.Clear()
        Mock -ModuleName ScenarioHost Restore-VmNic { throw 'no VBoxManage' }
        Mock -ModuleName ScenarioHost Get-VmIPv4 { '192.168.1.50' }
        $result = Invoke-NicRestoreFirst -Cleanup { $global:nicOrder.Add('cleanup') }
        $global:nicOrder.Count | Should Be 1
        $result.NicRestored | Should Be $false
        $result.Error | Should Match 'no VBoxManage'
    }

    It 'does not throw when the cleanup fails' {
        Mock -ModuleName ScenarioHost Restore-VmNic {}
        Mock -ModuleName ScenarioHost Get-VmIPv4 { '192.168.1.50' }
        $result = Invoke-NicRestoreFirst -Cleanup { throw 'guest gone' } 3>$null
        $result.NicRestored | Should Be $true
    }
}

Describe 'Invoke-CrashEvidenceSave' {
    It 'returns the path of the save action' {
        Invoke-CrashEvidenceSave -Save { 'C:\out\crash' } | Should Be 'C:\out\crash'
    }

    It 'returns (not saved: <error>) when the save fails, so the crash is still recorded' {
        $text = Invoke-CrashEvidenceSave -Save { throw 'no event log access' }
        $text | Should Be '(not saved: no event log access)'
    }

    It 'returns (not saved: ...) when the save returns no path' {
        (Invoke-CrashEvidenceSave -Save { }) | Should Match '^\(not saved: '
    }
}

