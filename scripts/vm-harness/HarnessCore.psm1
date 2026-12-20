# Pure helper functions for the Edzio VM test harness.
# Windows PowerShell 5.1. The host and the guest VM import this module.

Set-StrictMode -Version 2.0

# The test files have these sizes, in bytes, in this order.
$script:TestFileSizes = @(1024, 307200, 1048576, 5242880)

function New-TestFileSet {
    <#
    .SYNOPSIS
    Writes 4 files of random bytes and returns their names.
    .EXAMPLE
    $names = @(New-TestFileSet -Folder C:\Temp\send -RunId (New-RunId))
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string]$RunId
    )

    if (-not (Test-Path -LiteralPath $Folder)) {
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
    }
    # .NET resolves a relative path against the process directory, not $PWD.
    # Use the full file system path.
    $Folder = (Resolve-Path -LiteralPath $Folder).ProviderPath

    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $names = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $script:TestFileSizes.Count; $i++) {
            $name = 'edzio-{0}-{1}.bin' -f $RunId, ($i + 1)
            $bytes = New-Object byte[] $script:TestFileSizes[$i]
            $rng.GetBytes($bytes)
            [System.IO.File]::WriteAllBytes((Join-Path $Folder $name), $bytes)
            $names.Add($name)
        }
        return $names.ToArray()
    }
    finally {
        $rng.Dispose()
    }
}

function Get-FileHashMap {
    <#
    .SYNOPSIS
    Returns a hashtable of file name to lowercase SHA-256 hex. A missing file maps to $null.
    .EXAMPLE
    $map = Get-FileHashMap -Folder C:\Temp\send -FileNames $names
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string[]]$FileNames
    )

    $map = @{}
    foreach ($name in $FileNames) {
        $path = Join-Path $Folder $name
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $map[$name] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        else {
            $map[$name] = $null
        }
    }
    return $map
}

function Compare-FileHashMap {
    <#
    .SYNOPSIS
    Compares two hash maps and returns one problem line for each difference. Returns nothing when the maps are equal.
    .EXAMPLE
    $problems = @(Compare-FileHashMap -Expected $sent -Actual $received)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Expected,
        [Parameter(Mandatory = $true)][hashtable]$Actual
    )

    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($name in ($Expected.Keys | Sort-Object)) {
        if (-not $Actual.ContainsKey($name) -or $null -eq $Actual[$name]) {
            $problems.Add("missing: $name")
        }
        elseif ($Actual[$name] -ne $Expected[$name]) {
            $problems.Add("hash mismatch: $name")
        }
    }
    foreach ($name in ($Actual.Keys | Sort-Object)) {
        # A key with a $null value is a file that is not there. It is not unexpected.
        if (-not $Expected.ContainsKey($name) -and $null -ne $Actual[$name]) {
            $problems.Add("unexpected: $name")
        }
    }
    return $problems.ToArray()
}

function Get-LaunchSection {
    <#
    .SYNOPSIS
    Returns the log text from the first launch header at or after Since to the end. Returns $null when there is no such header.
    .EXAMPLE
    $section = Get-LaunchSection -Text (Get-Content $log -Raw) -Since $startTime
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][datetime]$Since
    )

    $pattern = '(?m)^Edzio started at (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})'
    foreach ($match in [regex]::Matches($Text, $pattern)) {
        $started = [datetime]::ParseExact(
            $match.Groups[1].Value,
            'yyyy-MM-dd HH:mm:ss',
            [System.Globalization.CultureInfo]::InvariantCulture)
        if ($started -ge $Since) {
            return $Text.Substring($match.Index)
        }
    }
    return $null
}

function Get-ChannelType {
    <#
    .SYNOPSIS
    Returns the type name from each "Channel established: <type>" line, in order.
    .EXAMPLE
    $types = @(Get-ChannelType -LogText $section)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$LogText
    )

    $types = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($LogText, 'Channel established: (\w+)')) {
        $types.Add($match.Groups[1].Value)
    }
    return $types.ToArray()
}

# Returns $true when the IPv4 address is in a range that the log can show.
function Test-KeepIPv4 {
    param([int[]]$Octets)

    $a = $Octets[0]
    $b = $Octets[1]
    if ($a -eq 10) { return $true }
    if ($a -eq 127) { return $true }
    if ($a -eq 172 -and $b -ge 16 -and $b -le 31) { return $true }
    if ($a -eq 192 -and $b -eq 168) { return $true }
    if ($a -eq 169 -and $b -eq 254) { return $true }
    # Multicast 224.0.0.0/4, such as mDNS 224.0.0.251.
    if ($a -ge 224 -and $a -le 239) { return $true }
    if (@($Octets | Where-Object { $_ -ne 0 }).Count -eq 0) { return $true }
    if (@($Octets | Where-Object { $_ -ne 255 }).Count -eq 0) { return $true }
    return $false
}

function Protect-LogText {
    <#
    .SYNOPSIS
    Masks public IPv4 and global IPv6 addresses. Keeps private, loopback, link-local and IPv4 multicast addresses.
    .EXAMPLE
    Protect-LogText -Text (Get-Content $log -Raw) | Set-Content $safeLog
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    # An address can start directly after a JSON escape: \n, \r, \t or \uXXXX.
    # \x5C is the backslash character.
    $afterEscape = '(?<=\x5C[nrt])|(?<=\x5Cu[0-9A-Fa-f]{4})'

    # IPv6 first. A candidate has hex groups and at least two colons.
    # The candidate must not start inside a word. It can start after a "word:" prefix,
    # such as "addr:2a01::1". TryParse rejects other text, such as "candidate:123".
    $ipv6Start = '(?:' + $afterEscape + '|(?<=[A-Za-z]:)|(?<![0-9A-Za-z:.]))'
    $ipv6Pattern = $ipv6Start + '(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Za-z:])'
    $result = [regex]::Replace($Text, $ipv6Pattern, {
            param($match)
            $address = $null
            $ok = [System.Net.IPAddress]::TryParse($match.Value, [ref]$address)
            if (-not $ok -or $address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                return $match.Value
            }
            $bytes = $address.GetAddressBytes()
            $firstHextet = ([int]$bytes[0] -shl 8) -bor [int]$bytes[1]
            # Global unicast is 2000::/3, so the first hextet is 2000 to 3fff.
            if ($firstHextet -ge 0x2000 -and $firstHextet -le 0x3fff) {
                return 'x:x:x:x:x:x:x:x'
            }
            return $match.Value
        })

    # IPv4: four dotted numbers, not part of a longer dotted number or word.
    $ipv4Start = '(?:' + $afterEscape + '|(?<![\w.]))'
    $ipv4Pattern = $ipv4Start + '(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\w|\.\d)'
    $result = [regex]::Replace($result, $ipv4Pattern, {
            param($match)
            $octets = @(1..4 | ForEach-Object { [int]$match.Groups[$_].Value })
            if (@($octets | Where-Object { $_ -gt 255 }).Count -gt 0) {
                return $match.Value
            }
            if (Test-KeepIPv4 -Octets $octets) {
                return $match.Value
            }
            return 'x.x.x.x'
        })

    return $result
}

function Protect-TextFileTree {
    <#
    .SYNOPSIS
    Masks public IP addresses in place in every text file under a folder, recursively.
    .DESCRIPTION
    Text files: *.txt, *.log, *.json, *.md, *.csv, *.xml. Other files (images, binary, unknown extensions) are not touched.
    Returns the number of files that the function changed. Throws when a file cannot be masked, after it tried all files.
    .EXAMPLE
    Protect-TextFileTree -Folder C:\run\out
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder
    )

    if (-not (Test-Path -LiteralPath $Folder)) { return 0 }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $changed = 0
    $failures = New-Object System.Collections.Generic.List[string]
    $files = @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Force -ErrorAction Stop |
            Where-Object { @('.txt', '.log', '.json', '.md', '.csv', '.xml') -contains $_.Extension.ToLowerInvariant() })
    foreach ($file in $files) {
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            $masked = Protect-LogText -Text $text
            if ($masked -ne $text) {
                [System.IO.File]::WriteAllText($file.FullName, $masked, $utf8)
                $changed++
            }
        }
        catch {
            $failures.Add(('{0}: {1}' -f $file.FullName, $_.Exception.Message))
        }
    }
    if ($failures.Count -gt 0) { throw ('could not mask {0} file(s): {1}' -f $failures.Count, ($failures -join '; ')) }
    return $changed
}

function New-RunId {
    <#
    .SYNOPSIS
    Returns a run id: the local time as yyyyMMdd-HHmmss, a dash and 4 lowercase hex characters.
    .EXAMPLE
    $runId = New-RunId
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $suffix = '{0:x4}' -f (Get-Random -Minimum 0 -Maximum 65536)
    return '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $suffix
}

Export-ModuleMember -Function New-TestFileSet, Get-FileHashMap, Compare-FileHashMap, Get-LaunchSection, Get-ChannelType, Protect-LogText, Protect-TextFileTree, New-RunId
