# Pester 3.4 tests for HarnessCore.psm1.
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'HarnessCore.psm1'
Import-Module $modulePath -Force

Describe 'New-TestFileSet' {
    It 'creates 4 files with the exact sizes and returns their names' {
        $folder = Join-Path $TestDrive 'set1'
        $names = @(New-TestFileSet -Folder $folder -RunId 'r1')
        $names.Count | Should Be 4
        $expectedSizes = @(1024, 307200, 1048576, 5242880)
        for ($i = 0; $i -lt 4; $i++) {
            $names[$i] | Should Be ("edzio-r1-{0}.bin" -f ($i + 1))
            (Get-Item (Join-Path $folder $names[$i])).Length | Should Be $expectedSizes[$i]
        }
    }

    It 'writes different contents on two calls' {
        $a = Join-Path $TestDrive 'setA'
        $b = Join-Path $TestDrive 'setB'
        $namesA = @(New-TestFileSet -Folder $a -RunId 'x')
        $namesB = @(New-TestFileSet -Folder $b -RunId 'x')
        $hashA = Get-FileHashMap -Folder $a -FileNames $namesA
        $hashB = Get-FileHashMap -Folder $b -FileNames $namesB
        foreach ($name in $namesA) {
            $hashA[$name] | Should Not Be $hashB[$name]
        }
    }
}

Describe 'Get-FileHashMap' {
    It 'maps names to lowercase SHA-256 hex and a missing file to null' {
        $folder = Join-Path $TestDrive 'hash'
        New-Item -ItemType Directory -Path $folder | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $folder 'abc.bin'), [byte[]](0x61, 0x62, 0x63))
        $map = Get-FileHashMap -Folder $folder -FileNames @('abc.bin', 'none.bin')
        $map['abc.bin'] | Should BeExactly 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
        $map.ContainsKey('none.bin') | Should Be $true
        $map['none.bin'] | Should BeNullOrEmpty
    }
}

Describe 'Compare-FileHashMap' {
    It 'returns empty for equal maps' {
        $result = Compare-FileHashMap -Expected @{ 'a.bin' = 'h1' } -Actual @{ 'a.bin' = 'h1' }
        $result | Should BeNullOrEmpty
    }

    It 'reports a missing file' {
        $result = @(Compare-FileHashMap -Expected @{ 'a.bin' = 'h1' } -Actual @{ 'a.bin' = $null })
        $result.Count | Should Be 1
        $result[0] | Should Be 'missing: a.bin'
    }

    It 'reports a hash mismatch' {
        $result = @(Compare-FileHashMap -Expected @{ 'a.bin' = 'h1' } -Actual @{ 'a.bin' = 'h2' })
        $result.Count | Should Be 1
        $result[0] | Should Be 'hash mismatch: a.bin'
    }

    It 'reports an unexpected extra file' {
        $result = @(Compare-FileHashMap -Expected @{ 'a.bin' = 'h1' } -Actual @{ 'a.bin' = 'h1'; 'b.bin' = 'h2' })
        $result.Count | Should Be 1
        $result[0] | Should Be 'unexpected: b.bin'
    }
}

Describe 'Get-LaunchSection' {
    $sep = '=' * 80
    $log = @(
        '',
        $sep,
        'Edzio started at 2026-12-19 10:00:00',
        'Log file: C:\x\edzio.log',
        $sep,
        '10:00:01.000 [INF] [App] first launch line',
        '',
        $sep,
        'Edzio started at 2026-12-19 10:05:00',
        'Log file: C:\x\edzio.log',
        $sep,
        '10:05:01.000 [INF] [App] second launch line'
    ) -join "`r`n"

    It 'returns text from the first header at or after Since' {
        $section = Get-LaunchSection -Text $log -Since ([datetime]'2026-12-19 10:03:00')
        $section.StartsWith('Edzio started at 2026-12-19 10:05:00') | Should Be $true
        $section | Should Match 'second launch line'
        $section | Should Not Match 'first launch line'
    }

    It 'includes a header whose time equals Since' {
        $section = Get-LaunchSection -Text $log -Since ([datetime]'2026-12-19 10:00:00')
        $section.StartsWith('Edzio started at 2026-12-19 10:00:00') | Should Be $true
    }

    It 'returns null when no header is at or after Since' {
        Get-LaunchSection -Text $log -Since ([datetime]'2026-12-19 10:06:00') | Should BeNullOrEmpty
    }
}

Describe 'Get-ChannelType' {
    It 'returns the type from one line' {
        $result = @(Get-ChannelType -LogText '12:00:01.000 [INF] [SendVM] Channel established: TcpTransferChannel')
        $result.Count | Should Be 1
        $result[0] | Should Be 'TcpTransferChannel'
    }

    It 'returns two items in order for two lines' {
        $text = "12:00:01.000 [INF] [SendVM] Channel established: TcpTransferChannel`r`n" +
            "12:00:02.000 [INF] [Recv] other line`r`n" +
            "12:00:03.000 [INF] [SendVM] Channel established: MultiWebRtcChannel"
        $result = @(Get-ChannelType -LogText $text)
        $result.Count | Should Be 2
        $result[0] | Should Be 'TcpTransferChannel'
        $result[1] | Should Be 'MultiWebRtcChannel'
    }

    It 'returns empty when no line matches' {
        Get-ChannelType -LogText 'nothing here' | Should BeNullOrEmpty
    }
}

Describe 'Protect-LogText' {
    It 'masks a public IPv4 in an ICE candidate' {
        $result = Protect-LogText -Text 'candidate:1 1 udp 1 203.0.113.7 5000 typ srflx'
        $result | Should Match 'x\.x\.x\.x'
        $result | Should Not Match '203\.0\.113\.7'
    }

    It 'keeps private, loopback and link-local IPv4' {
        foreach ($ip in @('192.168.1.21', '10.0.2.15', '172.20.1.1', '127.0.0.1', '169.254.3.4', '0.0.0.0', '255.255.255.255')) {
            Protect-LogText -Text "addr $ip end" | Should BeExactly "addr $ip end"
        }
    }

    It 'masks 172 addresses outside 172.16/12' {
        Protect-LogText -Text 'addr 172.32.0.1 end' | Should BeExactly 'addr x.x.x.x end'
    }

    It 'keeps version strings' {
        Protect-LogText -Text 'SIPSorcery 10.0.16' | Should BeExactly 'SIPSorcery 10.0.16'
    }

    It 'ignores dotted quads with an octet above 255' {
        Protect-LogText -Text 'value 300.1.1.1 end' | Should BeExactly 'value 300.1.1.1 end'
    }

    It 'masks carrier-grade NAT 100.64/10' {
        Protect-LogText -Text 'addr 100.72.1.1 end' | Should BeExactly 'addr x.x.x.x end'
    }

    It 'masks a compressed global IPv6' {
        $result = Protect-LogText -Text 'addr 2a02:1234:5678::1 end'
        $result | Should BeExactly 'addr x:x:x:x:x:x:x:x end'
    }

    It 'keeps link-local and ULA IPv6' {
        Protect-LogText -Text 'addr fe80::1 end' | Should BeExactly 'addr fe80::1 end'
        Protect-LogText -Text 'addr fd17:625c:f037:2::15 end' | Should BeExactly 'addr fd17:625c:f037:2::15 end'
    }

    It 'masks a global IPv6 inside a JSON string' {
        $json = '{"candidate":"candidate:1 1 udp 1 2a01:112f:4310:c700::fbca 5000 typ host"}'
        Protect-LogText -Text $json |
            Should BeExactly '{"candidate":"candidate:1 1 udp 1 x:x:x:x:x:x:x:x 5000 typ host"}'
    }

    It 'handles the real LanDirect log line' {
        $line = '21:02:27.442 [INF] [WebRtc.WebRtcChannel] [LanDirect] Racing TCP connect to 5 address(es): 2a01:112f:4310:c700:add5:1293:5c0d:fbca, 192.168.1.101, 172.28.64.1 (port 62225)'
        $expected = '21:02:27.442 [INF] [WebRtc.WebRtcChannel] [LanDirect] Racing TCP connect to 5 address(es): x:x:x:x:x:x:x:x, 192.168.1.101, 172.28.64.1 (port 62225)'
        Protect-LogText -Text $line | Should BeExactly $expected
    }

    It 'handles the real srflx candidate log line' {
        $line = '20:03:52.110 [INF] [WebRtc.WebRtcChannel] [Answerer] Local ICE candidate #3: 2370367150 1 udp 1677730047 178.43.239.81 58396 typ srflx raddr 0.0.0.0 rport 0 generation 0'
        $expected = '20:03:52.110 [INF] [WebRtc.WebRtcChannel] [Answerer] Local ICE candidate #3: 2370367150 1 udp 1677730047 x.x.x.x 58396 typ srflx raddr 0.0.0.0 rport 0 generation 0'
        Protect-LogText -Text $line | Should BeExactly $expected
    }
}

Describe 'New-RunId' {
    It 'returns a timestamp plus 4 lowercase hex characters' {
        New-RunId | Should MatchExactly '^\d{8}-\d{6}-[0-9a-f]{4}$'
    }
}
