# Pester 3.4 tests for VmHarness.psm1.
# The tests do not need the VM or VM_PASS. They mock Invoke-VBoxManage, except
# one test that runs the real VBoxManage against a VM name that does not exist.
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'VmHarness.psm1'
Import-Module $modulePath -Force

Describe 'Get-VBoxManagePath' {
    $saved = $env:VBOX_MSI_INSTALL_PATH
    try {
        It 'uses VBOX_MSI_INSTALL_PATH when it is set' {
            $env:VBOX_MSI_INSTALL_PATH = 'D:\VBox\'
            Get-VBoxManagePath | Should Be 'D:\VBox\VBoxManage.exe'
        }

        It 'uses the default path when VBOX_MSI_INSTALL_PATH is not set' {
            $env:VBOX_MSI_INSTALL_PATH = $null
            Get-VBoxManagePath | Should Be 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
        }
    }
    finally {
        $env:VBOX_MSI_INSTALL_PATH = $saved
    }
}

Describe 'ConvertTo-ProcessArgumentString' {
    It 'keeps simple arguments as they are' {
        ConvertTo-ProcessArgumentString -Arguments @('showvminfo', 'Win10', '--machinereadable') |
            Should Be 'showvminfo Win10 --machinereadable'
    }

    It 'quotes an argument with spaces' {
        ConvertTo-ProcessArgumentString -Arguments @('nic1', 'bridged', 'Intel(R) Wi-Fi 6E AX211 160MHz') |
            Should Be 'nic1 bridged "Intel(R) Wi-Fi 6E AX211 160MHz"'
    }

    It 'escapes quotes and trailing backslashes' {
        ConvertTo-ProcessArgumentString -Arguments @('a"b', 'C:\dir with space\', '') |
            Should Be '"a\"b" "C:\dir with space\\" ""'
    }
}

Describe 'ConvertFrom-GuestProperty' {
    It 'returns the value from "Value: x"' {
        ConvertFrom-GuestProperty -Text "Value: 192.168.1.21`r`n" | Should Be '192.168.1.21'
    }

    It 'returns $null for "No value set!"' {
        ConvertFrom-GuestProperty -Text "No value set!`r`n" | Should BeNullOrEmpty
    }
}

Describe 'ConvertFrom-VmInfo' {
    $sample = @(
        'name="Win10"',
        'memory=4096',
        'VMState="running"',
        'nic1="bridged"',
        'bridgeadapter1="Intel(R) Wi-Fi 6E AX211 160MHz"',
        '"SharedFolderNameMachineMapping1"="share"'
    ) -join "`r`n"

    $info = ConvertFrom-VmInfo -Text $sample

    It 'reads quoted values' {
        $info['nic1'] | Should Be 'bridged'
        $info['bridgeadapter1'] | Should Be 'Intel(R) Wi-Fi 6E AX211 160MHz'
        $info['VMState'] | Should Be 'running'
    }

    It 'reads unquoted values' {
        $info['memory'] | Should Be '4096'
    }

    It 'reads quoted keys' {
        $info['SharedFolderNameMachineMapping1'] | Should Be 'share'
    }
}

Describe 'Assert-VmPassword' {
    $saved = $env:VM_PASS
    try {
        It 'throws a message that names VM_PASS when it is empty' {
            $env:VM_PASS = $null
            { Assert-VmPassword } | Should Throw 'VM_PASS is not set'
        }

        It 'does not throw when VM_PASS is set' {
            $env:VM_PASS = 'x'
            { Assert-VmPassword } | Should Not Throw
        }
    }
    finally {
        $env:VM_PASS = $saved
    }
}

Describe 'Invoke-WithoutVmPassword' {
    $saved = $env:VM_PASS
    try {
        It 'removes VM_PASS inside the block and puts it back after' {
            $env:VM_PASS = 's3cr3t-test'
            $inside = Invoke-WithoutVmPassword { [string]$env:VM_PASS }
            $inside | Should Be ''
            $env:VM_PASS | Should Be 's3cr3t-test'
        }

        It 'puts VM_PASS back when the block throws' {
            $env:VM_PASS = 's3cr3t-test'
            { Invoke-WithoutVmPassword { throw 'boom' } } | Should Throw 'boom'
            $env:VM_PASS | Should Be 's3cr3t-test'
        }

        It 'does not give VM_PASS to a child process started in the block' {
            $env:VM_PASS = 's3cr3t-test'
            $childValue = Invoke-WithoutVmPassword { & cmd.exe /c 'echo [%VM_PASS%]' }
            $childValue | Should Be '[%VM_PASS%]'
        }
    }
    finally {
        $env:VM_PASS = $saved
    }
}

Describe 'Invoke-VBoxManage password safety' {
    $saved = $env:VM_PASS
    try {
        It 'does not put the password in the error of a real failing call' {
            $env:VM_PASS = 's3cr3t-test'
            $message = $null
            try {
                Invoke-VBoxManage -Arguments @('guestcontrol', 'EdzioNoSuchVm-7f3a', 'run', '--exe', 'C:\Windows\System32\cmd.exe') -UsePassword
            }
            catch {
                $message = $_.Exception.Message
            }
            $message | Should Not BeNullOrEmpty
            $message | Should Match '^VBoxManage guestcontrol EdzioNoSuchVm-7f3a failed \(exit \d+\)'
            $message.Contains('s3cr3t-test') | Should Be $false
        }

        It 'does not give VM_PASS to the VBoxManage process environment' {
            # A copy of cmd.exe named VBoxManage.exe prints the variable as the child sees it.
            $fakeDir = Join-Path $TestDrive 'fakevbox'
            New-Item -ItemType Directory -Path $fakeDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\cmd.exe') -Destination (Join-Path $fakeDir 'VBoxManage.exe')
            $savedVbox = $env:VBOX_MSI_INSTALL_PATH
            $env:VBOX_MSI_INSTALL_PATH = $fakeDir
            $env:VM_PASS = 's3cr3t-test'
            try {
                $result = Invoke-VBoxManage -Arguments @('/c', 'echo [%VM_PASS%]')
            }
            finally {
                $env:VBOX_MSI_INSTALL_PATH = $savedVbox
            }
            $result.StdOut.Trim() | Should Be '[%VM_PASS%]'
            $env:VM_PASS | Should Be 's3cr3t-test'
        }

        It 'masks the password when the child writes it to stderr' {
            $env:VM_PASS = 's3cr3t-test'
            Mock -ModuleName VmHarness Invoke-VBoxManageProcess {
                [pscustomobject]@{ ExitCode = 1; StdOut = 'out s3cr3t-test'; StdErr = 'bad password s3cr3t-test' }
            }
            $message = $null
            try {
                Invoke-VBoxManage -Arguments @('guestcontrol', 'Win10', 'stat', 'C:\x') -UsePassword
            }
            catch {
                $message = $_.Exception.Message
            }
            $message | Should Be 'VBoxManage guestcontrol Win10 failed (exit 1): bad password ***'
        }

        It 'passes --passwordfile stdin after the subcommand and never the password' {
            $env:VM_PASS = 's3cr3t-test'
            Mock -ModuleName VmHarness Invoke-VBoxManageProcess {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-VBoxManage -Arguments @('guestcontrol', 'Win10', 'stat', 'C:\x') -UsePassword | Out-Null
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManageProcess -Times 1 -Exactly -ParameterFilter {
                ($Arguments -join ' ') -eq 'guestcontrol Win10 stat --username vboxuser --passwordfile stdin C:\x' -and
                $Password -eq 's3cr3t-test' -and
                -not (($Arguments -join ' ').Contains('s3cr3t-test'))
            }
        }

        It 'returns the result without throwing with -AllowFailure' {
            Mock -ModuleName VmHarness Invoke-VBoxManageProcess {
                [pscustomobject]@{ ExitCode = 3; StdOut = ''; StdErr = 'nope' }
            }
            $result = Invoke-VBoxManage -Arguments @('showvminfo', 'Win10') -AllowFailure
            $result.ExitCode | Should Be 3
            $result.StdErr | Should Be 'nope'
        }

        It 'throws before it starts VBoxManage when -UsePassword is set and VM_PASS is empty' {
            $env:VM_PASS = $null
            Mock -ModuleName VmHarness Invoke-VBoxManageProcess {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            { Invoke-VBoxManage -Arguments @('guestcontrol', 'Win10', 'stat', 'C:\x') -UsePassword } | Should Throw 'VM_PASS is not set'
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManageProcess -Times 0 -Exactly
        }
    }
    finally {
        $env:VM_PASS = $saved
    }
}

Describe 'Invoke-GuestProcess' {
    It 'builds a guestcontrol run command with the password and the timeout in ms' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'hi'; StdErr = '' }
        }
        $result = Invoke-GuestProcess -Exe 'C:\Windows\System32\cmd.exe' -Arguments @('/c', 'echo hi') -TimeoutSec 5
        $result.StdOut | Should Be 'hi'
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and $AllowFailure -and
            (($Arguments -join '|') -eq 'guestcontrol|Win10|run|--exe|C:\Windows\System32\cmd.exe|--wait-stdout|--wait-stderr|--timeout|5000|--|/c|echo hi')
        }
    }

    It 'passes only the real arguments after the double dash, not the program path again' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Invoke-GuestProcess -Exe 'C:\Windows\System32\taskkill.exe' -Arguments @('/IM', 'Edzio.Desktop.exe', '/F') -TimeoutSec 30 | Out-Null
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            (($Arguments -join '|') -eq 'guestcontrol|Win10|run|--exe|C:\Windows\System32\taskkill.exe|--wait-stdout|--wait-stderr|--timeout|30000|--|/IM|Edzio.Desktop.exe|/F')
        }
    }
}

Describe 'Get-VmIPv4' {
    Mock -ModuleName VmHarness Start-Sleep {}

    It 'returns the first address with no Expect switch' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 192.168.1.21'; StdErr = '' }
        }
        Get-VmIPv4 | Should Be '192.168.1.21'
    }

    It 'waits for a 10.0.2.* address with -ExpectNat' {
        $global:VmHarnessTestValues = New-Object System.Collections.Queue
        $global:VmHarnessTestValues.Enqueue('No value set!')
        $global:VmHarnessTestValues.Enqueue('Value: 192.168.1.21')
        $global:VmHarnessTestValues.Enqueue('Value: 10.0.2.15')
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = $global:VmHarnessTestValues.Dequeue(); StdErr = '' }
        }
        Get-VmIPv4 -ExpectNat -TimeoutSec 30 | Should Be '10.0.2.15'
        Remove-Variable -Name VmHarnessTestValues -Scope Global
    }

    It 'waits for a non-NAT address with -ExpectBridged' {
        $global:VmHarnessTestValues = New-Object System.Collections.Queue
        $global:VmHarnessTestValues.Enqueue('Value: 10.0.2.15')
        $global:VmHarnessTestValues.Enqueue('Value: 192.168.1.21')
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = $global:VmHarnessTestValues.Dequeue(); StdErr = '' }
        }
        Get-VmIPv4 -ExpectBridged -TimeoutSec 30 | Should Be '192.168.1.21'
        Remove-Variable -Name VmHarnessTestValues -Scope Global
    }

    It 'throws on timeout and names the last value' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 192.168.1.21'; StdErr = '' }
        }
        { Get-VmIPv4 -ExpectNat -TimeoutSec 0 } | Should Throw '192.168.1.21'
    }
}

Describe 'NIC switching' {
    $savedLocal = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'local'
        $statePath = Join-Path $env:LOCALAPPDATA 'EdzioHarness\nic-state.json'
        Mock -ModuleName VmHarness Start-Sleep {}

        It 'Get-VmNicState reads nic1 and bridgeadapter1' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "nic1=`"bridged`"`r`nbridgeadapter1=`"Intel(R) Wi-Fi 6E AX211 160MHz`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            $state = Get-VmNicState
            $state.Mode | Should Be 'bridged'
            $state.BridgeAdapter | Should Be 'Intel(R) Wi-Fi 6E AX211 160MHz'
        }

        It 'Set-VmNicNat saves the bridged state, switches to NAT, toggles the link and waits for a NAT address' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "nic1=`"bridged`"`r`nbridgeadapter1=`"Intel(R) Wi-Fi 6E AX211 160MHz`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'controlvm' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 10.0.2.15'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'guestproperty' }

            Set-VmNicNat

            Test-Path $statePath | Should Be $true
            $saved = Get-Content $statePath -Raw | ConvertFrom-Json
            $saved.BridgeAdapter | Should Be 'Intel(R) Wi-Fi 6E AX211 160MHz'
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 nic1 nat' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 off' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 on' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter { $UsePassword }
        }

        It 'Restore-VmNic switches back to the saved adapter and deletes the state file' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'nic1="nat"'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'controlvm' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 192.168.1.21'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'guestproperty' }

            Restore-VmNic

            Test-Path $statePath | Should Be $false
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
                ($Arguments -join '|') -eq 'controlvm|Win10|nic1|bridged|Intel(R) Wi-Fi 6E AX211 160MHz'
            }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 on' }
        }

        It 'Restore-VmNic does nothing when the NIC is bridged and no state file exists' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "nic1=`"bridged`"`r`nbridgeadapter1=`"Intel(R) Wi-Fi 6E AX211 160MHz`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'controlvm' }

            Restore-VmNic

            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'controlvm' }
        }

        It 'Get-VmNicState reads cableconnected1 and VMState' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "VMState=`"running`"`r`nnic1=`"bridged`"`r`ncableconnected1=`"off`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            $state = Get-VmNicState
            $state.CableConnected | Should Be 'off'
            $state.VmState | Should Be 'running'
        }

        It 'Restore-VmNic sets the link on and waits when the NIC is bridged with the cable off and no state file exists' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "VMState=`"running`"`r`nnic1=`"bridged`"`r`nbridgeadapter1=`"Intel(R) Wi-Fi 6E AX211 160MHz`"`r`ncableconnected1=`"off`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'controlvm' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 192.168.1.21'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'guestproperty' }

            Restore-VmNic

            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 on' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 off' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'controlvm' -and $Arguments[2] -eq 'nic1' }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -ParameterFilter { $Arguments[0] -eq 'guestproperty' }
        }

        It 'Restore-VmNic sets the link on and deletes the state file when the adapter is right but the cable is off' {
            New-Item -ItemType Directory -Path (Split-Path -Parent $statePath) -Force | Out-Null
            Set-Content -LiteralPath $statePath -Value '{ "Mode": "bridged", "BridgeAdapter": "Intel(R) Wi-Fi 6E AX211 160MHz" }'
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "VMState=`"running`"`r`nnic1=`"bridged`"`r`nbridgeadapter1=`"Intel(R) Wi-Fi 6E AX211 160MHz`"`r`ncableconnected1=`"off`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'controlvm' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'Value: 192.168.1.21'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'guestproperty' }

            Restore-VmNic

            Test-Path $statePath | Should Be $false
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'controlvm Win10 setlinkstate1 on' }
        }

        It 'Restore-VmNic uses modifyvm and does not wait when the VM is powered off' {
            New-Item -ItemType Directory -Path (Split-Path -Parent $statePath) -Force | Out-Null
            Set-Content -LiteralPath $statePath -Value '{ "Mode": "bridged", "BridgeAdapter": "Intel(R) Wi-Fi 6E AX211 160MHz" }'
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = "VMState=`"poweroff`"`r`nnic1=`"nat`"`r`ncableconnected1=`"on`""; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -ne 'showvminfo' }

            Restore-VmNic

            Test-Path $statePath | Should Be $false
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
                ($Arguments -join '|') -eq 'modifyvm|Win10|--nic1|bridged|--bridgeadapter1|Intel(R) Wi-Fi 6E AX211 160MHz|--cableconnected1|on'
            }
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'controlvm' -or $Arguments[0] -eq 'guestproperty' }
        }

        It 'Restore-VmNic throws when the NIC is NAT and no state file exists' {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'nic1="nat"'; StdErr = '' }
            } -ParameterFilter { $Arguments[0] -eq 'showvminfo' }
            { Restore-VmNic } | Should Throw 'nic-state.json'
        }
    }
    finally {
        $env:LOCALAPPDATA = $savedLocal
    }
}

Describe 'Start-GuestInteractive' {
    It 'throws for a command line longer than 261 characters before it calls VBoxManage' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        { Start-GuestInteractive -CommandLine ('x' * 300) -TaskName 'EdzioTest' } | Should Throw '261'
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly
    }

    It 'creates, runs and deletes the scheduled task' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'SUCCESS'; StdErr = '' }
        }
        Start-GuestInteractive -CommandLine 'C:\Users\vboxuser\Desktop\Edzio.Desktop.exe' -TaskName 'EdzioTest'
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $s = $Arguments -join '|'
            $s.Contains('|--|/Create|/TN|EdzioTest|/TR|C:\Users\vboxuser\Desktop\Edzio.Desktop.exe|/SC|ONCE|/ST|00:00|/IT|/F')
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 0 -Exactly -ParameterFilter {
            ($Arguments -join '|').Contains('|/SD|')
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join '|').EndsWith('|/Run|/TN|EdzioTest')
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join '|').EndsWith('|/Delete|/TN|EdzioTest|/F')
        }
    }

    It 'accepts the "start time is earlier" warning when schtasks exits with 0' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'SUCCESS: The scheduled task "EdzioTest" has successfully been created.'; StdErr = 'WARNING: Task may not run because /ST is earlier than current time.' }
        }
        { Start-GuestInteractive -CommandLine 'C:\a.exe' -TaskName 'EdzioTest' } | Should Not Throw
    }

    It 'throws with the schtasks output when the create step fails' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'ERROR: Access is denied.' }
        }
        { Start-GuestInteractive -CommandLine 'C:\a.exe' -TaskName 'EdzioTest' } | Should Throw 'Access is denied'
    }
}

Describe 'Wait-GuestFile' {
    Mock -ModuleName VmHarness Start-Sleep {}

    It 'returns $true when guestcontrol stat succeeds' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Wait-GuestFile -GuestPath 'C:\x.json' -TimeoutSec 5 | Should Be $true
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -ParameterFilter {
            $UsePassword -and $AllowFailure -and (($Arguments -join '|') -eq 'guestcontrol|Win10|stat|C:\x.json')
        }
    }

    It 'returns $false when the time runs out' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'not found' }
        }
        Wait-GuestFile -GuestPath 'C:\x.json' -TimeoutSec 0 | Should Be $false
    }

    It 'throws the error text at once on a login error, without the password' {
        $env:VM_PASS = 'S3cretPw'
        try {
            Mock -ModuleName VmHarness Invoke-VBoxManage {
                [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'The specified user was not able to logon on guest (password S3cretPw)' }
            }
            $message = $null
            try { Wait-GuestFile -GuestPath 'C:\x.json' -TimeoutSec 300 | Out-Null } catch { $message = $_.Exception.Message }
            $message | Should Match 'not able to logon'
            $message | Should Not Match 'S3cretPw'
            Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly
        }
        finally { Remove-Item Env:\VM_PASS -ErrorAction SilentlyContinue }
    }
}

Describe 'Copy-ToGuest and Copy-FromGuest' {
    It 'Copy-ToGuest copies a single file to the full guest file path' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Copy-ToGuest -Source 'C:\build\Edzio.Desktop.exe' -GuestDirectory 'C:\Users\vboxuser\Desktop'
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq 'guestcontrol|Win10|copyto|C:\build\Edzio.Desktop.exe|C:\Users\vboxuser\Desktop\Edzio.Desktop.exe')
        }
    }

    It 'Copy-ToGuest with -Recurse keeps --target-directory for folders' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Copy-ToGuest -Source 'C:\cli\native' -GuestDirectory 'C:\Users\vboxuser\EdzioHarness\cli' -Recurse
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq 'guestcontrol|Win10|copyto|--recursive|--target-directory|C:\Users\vboxuser\EdzioHarness\cli|C:\cli\native')
        }
    }

    It 'Copy-ToGuest creates the guest folder and copies each file to its own guest path' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Copy-ToGuest -Source @('C:\a.txt', 'C:\b.txt') -GuestDirectory 'C:\Users\vboxuser\EdzioHarness'
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq 'guestcontrol|Win10|mkdir|--parents|C:\Users\vboxuser\EdzioHarness')
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq 'guestcontrol|Win10|copyto|C:\a.txt|C:\Users\vboxuser\EdzioHarness\a.txt')
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq 'guestcontrol|Win10|copyto|C:\b.txt|C:\Users\vboxuser\EdzioHarness\b.txt')
        }
    }

    It 'Copy-FromGuest copies a single file to the full host file path' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        $global:VmHarnessTestTarget = Join-Path $TestDrive 'one'
        Copy-FromGuest -GuestPath 'C:\Users\vboxuser\x\code.txt' -HostDirectory $global:VmHarnessTestTarget
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq ('guestcontrol|Win10|copyfrom|C:\Users\vboxuser\x\code.txt|' + (Join-Path $global:VmHarnessTestTarget 'code.txt')))
        }
        Remove-Variable -Name VmHarnessTestTarget -Scope Global
    }

    It 'Copy-FromGuest adds --recursive with -Recurse' {
        Mock -ModuleName VmHarness Invoke-VBoxManage {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        $global:VmHarnessTestTarget = Join-Path $TestDrive 'from'
        Copy-FromGuest -GuestPath @('C:\Users\vboxuser\AppData\Local\Edzio\logs') -HostDirectory $global:VmHarnessTestTarget -Recurse
        Test-Path $global:VmHarnessTestTarget | Should Be $true
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-VBoxManage -Times 1 -Exactly -ParameterFilter {
            $UsePassword -and (($Arguments -join '|') -eq ('guestcontrol|Win10|copyfrom|--recursive|--target-directory|' + $global:VmHarnessTestTarget + '|C:\Users\vboxuser\AppData\Local\Edzio\logs'))
        }
        Remove-Variable -Name VmHarnessTestTarget -Scope Global
    }
}

Describe 'Module constants' {
    It 'exports the guest and host folders' {
        $GuestHarnessDir | Should Be 'C:\Users\vboxuser\EdzioHarness'
        $GuestCliDir | Should Be 'C:\Users\vboxuser\EdzioHarness\cli'
        $HostCliDir | Should Be (Join-Path $env:LOCALAPPDATA 'EdzioHarness\cli')
    }
}

Describe 'Get-ClockOffsetSeconds' {
    It 'is negative when the guest clock is behind and uses the midpoint of the host readings' {
        $before = [datetime]'2026-12-20 15:10:38.000'
        $after = [datetime]'2026-12-20 15:10:40.000'
        Get-ClockOffsetSeconds -HostBefore $before -HostAfter $after -Guest ([datetime]'2026-12-20 15:10:18.000') | Should Be -21
    }

    It 'is positive when the guest clock is ahead' {
        $t = [datetime]'2026-12-20 10:00:00'
        Get-ClockOffsetSeconds -HostBefore $t -HostAfter $t -Guest $t.AddSeconds(7.5) | Should Be 7.5
    }
}

Describe 'Move-GuestLogsToArchive' {
    It 'archives the log files outside the log folder and returns $true when no log file is left' {
        Mock -ModuleName VmHarness Invoke-GuestProcess {
            $code = 0
            if ($Arguments -contains 'dir') { $code = 1 }
            [pscustomobject]@{ ExitCode = $code; StdOut = ''; StdErr = '' }
        }
        (Move-GuestLogsToArchive -RunId 'r1') | Should Be $true
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-GuestProcess -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join '|') -eq '/c|mkdir|C:\Users\vboxuser\AppData\Local\Edzio\archive\r1'
        }
        Assert-MockCalled -Scope It -ModuleName VmHarness Invoke-GuestProcess -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join '|') -eq '/c|move|/Y|C:\Users\vboxuser\AppData\Local\Edzio\logs\*.log|C:\Users\vboxuser\AppData\Local\Edzio\archive\r1\'
        }
    }

    It 'returns $false when a log file is still there' {
        Mock -ModuleName VmHarness Invoke-GuestProcess {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'edzio-2026-12-20.log'; StdErr = '' }
        }
        (Move-GuestLogsToArchive -RunId 'r2') | Should Be $false
    }
}
