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

Describe 'New-TestFolderTree' {
    It 'creates the nested tree with 3 files and 2 empty folders and returns its name' {
        $folder = Join-Path $TestDrive 'tree1'
        $name = New-TestFolderTree -Folder $folder -RunId 'r1'
        $name | Should Be 'edzio-r1-tree'
        $root = Join-Path $folder $name
        (Get-Item (Join-Path $root 'a.bin')).Length | Should Be 1024
        (Get-Item (Join-Path $root 'sub\b.bin')).Length | Should Be 307200
        (Get-Item (Join-Path $root 'sub\deeper\c.bin')).Length | Should Be 1024
        @(Get-ChildItem -LiteralPath (Join-Path $root 'empty') -Force).Count | Should Be 0
        @(Get-ChildItem -LiteralPath (Join-Path $root 'sub\empty-too') -Force).Count | Should Be 0
        @(Get-ChildItem -LiteralPath $root -File -Recurse).Count | Should Be 3
    }

    It 'writes different contents on two calls' {
        $a = Join-Path $TestDrive 'treeA'
        $b = Join-Path $TestDrive 'treeB'
        $nameA = New-TestFolderTree -Folder $a -RunId 'x'
        $nameB = New-TestFolderTree -Folder $b -RunId 'x'
        $hashA = (Get-FileHash -LiteralPath (Join-Path $a "$nameA\sub\b.bin") -Algorithm SHA256).Hash
        $hashB = (Get-FileHash -LiteralPath (Join-Path $b "$nameB\sub\b.bin") -Algorithm SHA256).Hash
        $hashA | Should Not Be $hashB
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

Describe 'Protect-LogText after JSON escapes and prefixes' {
    # [char]92 is the backslash. It keeps escape text such as \n literal in this file.
    $bs = [string][char]92
    $global6 = '2a01:112f:4310:c700:cd04:f1fd:90ca:5f18'

    It 'masks a public IPv4 in a JSON value' {
        Protect-LogText -Text '{"ip":"178.43.239.81"}' | Should BeExactly '{"ip":"x.x.x.x"}'
    }

    It 'masks a global IPv6 in a JSON string' {
        Protect-LogText -Text ('"' + $global6 + '"') | Should BeExactly '"x:x:x:x:x:x:x:x"'
    }

    It 'masks a public IPv4 after a \n escape' {
        Protect-LogText -Text ('x' + $bs + 'n178.43.239.81') | Should BeExactly ('x' + $bs + 'nx.x.x.x')
    }

    It 'masks public addresses after \r, \t and \uXXXX escapes' {
        $text = 'a' + $bs + 'r8.8.8.8 b' + $bs + 't' + $global6 + ' c' + $bs + 'u0022178.43.239.81' + $bs + 'u0022'
        $expected = 'a' + $bs + 'rx.x.x.x b' + $bs + 'tx:x:x:x:x:x:x:x c' + $bs + 'u0022x.x.x.x' + $bs + 'u0022'
        Protect-LogText -Text $text | Should BeExactly $expected
    }

    It 'masks a global IPv6 after a word: prefix' {
        Protect-LogText -Text ('addr:' + $global6) | Should BeExactly 'addr:x:x:x:x:x:x:x:x'
    }

    It 'keeps a private IPv4 and masks a global IPv6 in a JSON array' {
        $text = '["172.18.176.1","' + $global6 + '"]'
        Protect-LogText -Text $text | Should BeExactly '["172.18.176.1","x:x:x:x:x:x:x:x"]'
    }

    It 'keeps the private IPv4 and masks the global IPv6 in a double-serialised JSON array' {
        $text = '[' + $bs + '"172.18.176.1' + $bs + '",' + $bs + '"' + $global6 + $bs + '"]'
        $expected = '[' + $bs + '"172.18.176.1' + $bs + '",' + $bs + '"x:x:x:x:x:x:x:x' + $bs + '"]'
        Protect-LogText -Text $text | Should BeExactly $expected
    }

    It 'keeps timestamps, MACs, versions and ICE foundations' {
        $text = 'mac aa:bb:cc:dd:ee:ff time 23:59:59.123 SIPSorcery 10.0.16 ver 10.0.19041.0 candidate:2370367150 1'
        Protect-LogText -Text $text | Should BeExactly $text
    }

    It 'keeps IPv4 multicast' {
        Protect-LogText -Text 'mdns 224.0.0.251 ssdp 239.255.255.250' |
            Should BeExactly 'mdns 224.0.0.251 ssdp 239.255.255.250'
    }
}

Describe 'Protect-TextFileTree' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-mask-' + [guid]::NewGuid().ToString('N'))
    $nested = Join-Path $root 'a\b'
    New-Item -ItemType Directory -Path $nested -Force | Out-Null
    $jsonPath = Join-Path $root 'summary.json'
    $txtPath = Join-Path $nested 'cli-send.stdout.txt'
    $pngPath = Join-Path $root 'host.png'
    $unknownPath = Join-Path $root 'data.bin'
    [System.IO.File]::WriteAllText($jsonPath, '{"ip":"178.43.239.81","lan":"192.168.1.5"}')
    [System.IO.File]::WriteAllText($txtPath, 'peer 203.0.113.7 and 10.0.0.2 and 224.0.0.251')
    $binary = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x00, 0xB2, 0xCB, 0x00, 0x71, 0x07, 0xFF)
    [System.IO.File]::WriteAllBytes($pngPath, $binary)
    [System.IO.File]::WriteAllText($unknownPath, 'text 203.0.113.7 in an unknown extension')
    $count = Protect-TextFileTree -Folder $root

    It 'masks a public IP in a json file' {
        [System.IO.File]::ReadAllText($jsonPath) | Should BeExactly '{"ip":"x.x.x.x","lan":"192.168.1.5"}'
    }
    It 'masks a public IP in a nested txt file and keeps private and multicast addresses' {
        [System.IO.File]::ReadAllText($txtPath) | Should BeExactly 'peer x.x.x.x and 10.0.0.2 and 224.0.0.251'
    }
    It 'does not touch a binary file' {
        $after = [System.IO.File]::ReadAllBytes($pngPath)
        ($after -join ',') | Should BeExactly ($binary -join ',')
    }
    It 'does not touch a file with an unknown extension' {
        [System.IO.File]::ReadAllText($unknownPath) | Should BeExactly 'text 203.0.113.7 in an unknown extension'
    }
    It 'returns the number of changed files' {
        $count | Should Be 2
    }
    It 'returns 0 for a folder that does not exist' {
        Protect-TextFileTree -Folder (Join-Path $root 'missing') | Should Be 0
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Protect-TextFileTree encoding and speed' {
    $root2 = Join-Path ([System.IO.Path]::GetTempPath()) ('edzio-mask2-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root2 -Force | Out-Null
    $line = 'peer 203.0.113.7 and 10.0.0.2'
    $want = 'peer x.x.x.x and 10.0.0.2'
    $bomPath = Join-Path $root2 'bom.txt'
    $lePath = Join-Path $root2 'le.log'
    $bePath = Join-Path $root2 'be.log'
    $plainPath = Join-Path $root2 'plain.txt'
    [System.IO.File]::WriteAllText($bomPath, $line, (New-Object System.Text.UTF8Encoding($true)))
    [System.IO.File]::WriteAllText($lePath, $line, (New-Object System.Text.UnicodeEncoding($false, $true)))
    [System.IO.File]::WriteAllText($bePath, $line, (New-Object System.Text.UnicodeEncoding($true, $true)))
    [System.IO.File]::WriteAllText($plainPath, $line, (New-Object System.Text.UTF8Encoding($false)))
    Protect-TextFileTree -Folder $root2 | Out-Null

    It 'keeps the UTF-8 BOM' {
        $b = [System.IO.File]::ReadAllBytes($bomPath)
        ($b[0..2] -join ',') | Should Be '239,187,191'
        [System.IO.File]::ReadAllText($bomPath) | Should BeExactly $want
    }
    It 'keeps UTF-16 LE' {
        $b = [System.IO.File]::ReadAllBytes($lePath)
        ($b[0..1] -join ',') | Should Be '255,254'
        [System.IO.File]::ReadAllText($lePath) | Should BeExactly $want
    }
    It 'keeps UTF-16 BE' {
        $b = [System.IO.File]::ReadAllBytes($bePath)
        ($b[0..1] -join ',') | Should Be '254,255'
        [System.IO.File]::ReadAllText($bePath) | Should BeExactly $want
    }
    It 'writes no BOM for a file without one' {
        $b = [System.IO.File]::ReadAllBytes($plainPath)
        $b[0] | Should Be ([byte][char]'p')
        [System.IO.File]::ReadAllText($plainPath) | Should BeExactly $want
    }
    It 'masks a 20000-line log in under 10 seconds' {
        $big = Join-Path $root2 'big.log'
        $sb = New-Object System.Text.StringBuilder
        foreach ($i in 1..20000) {
            [void]$sb.AppendLine("12:00:00.123 [INF] [Ch] candidate:1 udp 2130706431 192.168.1.5 5000 typ host 8.8.8.$($i % 200) added 1.2.3.4")
        }
        [System.IO.File]::WriteAllText($big, $sb.ToString())
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Protect-TextFileTree -Folder $root2 | Should Be 1
        $sw.Elapsed.TotalSeconds | Should BeLessThan 10
        $first = (Get-Content -LiteralPath $big -TotalCount 1)
        $first | Should BeExactly '12:00:00.123 [INF] [Ch] candidate:1 udp 2130706431 192.168.1.5 5000 typ host x.x.x.x added x.x.x.x'
    }
    Remove-Item -LiteralPath $root2 -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'New-TestFileSet with a relative folder' {
    It 'writes the files under the current location' {
        Push-Location $TestDrive
        try {
            $names = @(New-TestFileSet -Folder 'relset' -RunId 'rel')
            $names.Count | Should Be 4
            foreach ($name in $names) {
                Test-Path -LiteralPath (Join-Path (Join-Path $TestDrive 'relset') $name) | Should Be $true
            }
        }
        finally {
            Pop-Location
        }
    }
}

Describe 'New-RunId' {
    It 'returns a timestamp plus 4 lowercase hex characters' {
        New-RunId | Should MatchExactly '^\d{8}-\d{6}-[0-9a-f]{4}$'
    }
}

Describe 'Get-LaunchSection with a guest clock that is behind the host' {
    It 'finds the guest launch header only when Since is shifted by the clock offset' {
        $text = "Edzio started at 2026-12-20 15:10:03
old
Edzio started at 2026-12-20 15:10:18
new"
        $hostSince = [datetime]'2026-12-20 15:10:33'
        (Get-LaunchSection -Text $text -Since $hostSince) | Should BeNullOrEmpty
        (Get-LaunchSection -Text $text -Since $hostSince.AddSeconds(-21)) | Should Be "Edzio started at 2026-12-20 15:10:18
new"
    }
}
