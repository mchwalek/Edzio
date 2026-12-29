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

function New-TestFolderTree {
    <#
    .SYNOPSIS
    Writes a nested test folder "edzio-<RunId>-tree" with random files and empty subfolders, and returns its name.
    .DESCRIPTION
    The tree has these items:
      a.bin (1 KB), sub\b.bin (300 KB), sub\deeper\c.bin (1 KB),
      and the empty folders empty and sub\empty-too.
    .EXAMPLE
    $treeName = New-TestFolderTree -Folder C:\Temp\send -RunId (New-RunId)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string]$RunId
    )

    if (-not (Test-Path -LiteralPath $Folder)) {
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
    }
    $Folder = (Resolve-Path -LiteralPath $Folder).ProviderPath
    $name = 'edzio-{0}-tree' -f $RunId
    $root = Join-Path $Folder $name
    foreach ($dir in @('sub\deeper', 'empty', 'sub\empty-too')) {
        New-Item -ItemType Directory -Path (Join-Path $root $dir) -Force | Out-Null
    }
    $files = [ordered]@{ 'a.bin' = 1024; 'sub\b.bin' = 307200; 'sub\deeper\c.bin' = 1024 }
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        foreach ($entry in $files.GetEnumerator()) {
            $bytes = New-Object byte[] $entry.Value
            $rng.GetBytes($bytes)
            [System.IO.File]::WriteAllBytes((Join-Path $root $entry.Key), $bytes)
        }
    }
    finally {
        $rng.Dispose()
    }
    return $name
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

    Initialize-LogMasker
    return [Edzio.Harness.LogMasker]::Mask($Text)
}

# Compiles the masking helper once per session. A script block per match was too slow for MB-size logs.
function Initialize-LogMasker {
    if ('Edzio.Harness.LogMasker' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Text.RegularExpressions;

namespace Edzio.Harness
{
    public static class LogMasker
    {
        // An address can start directly after a JSON escape: \n, \r, \t or \uXXXX.
        private const string AfterEscape = @"(?<=\x5C[nrt])|(?<=\x5Cu[0-9A-Fa-f]{4})";

        // IPv6 candidate: hex groups and at least two colons, not inside a word.
        // It can start after a "word:" prefix. TryParse rejects text such as "candidate:123".
        private static readonly Regex V6 = new Regex(
            "(?:" + AfterEscape + @"|(?<=[A-Za-z]:)|(?<![0-9A-Za-z:.]))(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Za-z:])",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        // IPv4: four dotted numbers, not part of a longer dotted number or word.
        private static readonly Regex V4 = new Regex(
            "(?:" + AfterEscape + @"|(?<![\w.]))(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\w|\.\d)",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly MatchEvaluator V6Eval = MaskV6;
        private static readonly MatchEvaluator V4Eval = MaskV4;

        public static string Mask(string text)
        {
            if (string.IsNullOrEmpty(text)) { return text; }
            return V4.Replace(V6.Replace(text, V6Eval), V4Eval);
        }

        private static string MaskV6(Match m)
        {
            IPAddress address;
            if (!IPAddress.TryParse(m.Value, out address) || address.AddressFamily != AddressFamily.InterNetworkV6)
            {
                return m.Value;
            }
            byte[] bytes = address.GetAddressBytes();
            int first = (bytes[0] << 8) | bytes[1];
            // Global unicast is 2000::/3, so the first hextet is 2000 to 3fff.
            return (first >= 0x2000 && first <= 0x3fff) ? "x:x:x:x:x:x:x:x" : m.Value;
        }

        private static string MaskV4(Match m)
        {
            int[] o = new int[4];
            bool allZero = true, allFull = true;
            for (int i = 0; i < 4; i++)
            {
                o[i] = int.Parse(m.Groups[i + 1].Value, System.Globalization.CultureInfo.InvariantCulture);
                if (o[i] > 255) { return m.Value; }
                if (o[i] != 0) { allZero = false; }
                if (o[i] != 255) { allFull = false; }
            }
            int a = o[0], b = o[1];
            bool keep = a == 10 || a == 127
                || (a == 172 && b >= 16 && b <= 31)
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)
                || (a >= 224 && a <= 239)
                || allZero || allFull;
            return keep ? m.Value : "x.x.x.x";
        }
    }
}
'@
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
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            # Keep the encoding of the file: a BOM selects UTF-8 with BOM, UTF-16 LE or UTF-16 BE.
            $encoding = $utf8
            $skip = 0
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $encoding = New-Object System.Text.UTF8Encoding($true); $skip = 3
            }
            elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
                $encoding = New-Object System.Text.UnicodeEncoding($false, $true); $skip = 2
            }
            elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
                $encoding = New-Object System.Text.UnicodeEncoding($true, $true); $skip = 2
            }
            $text = $encoding.GetString($bytes, $skip, $bytes.Length - $skip)
            $bytes = $null
            $masked = Protect-LogText -Text $text
            if (-not [string]::Equals($masked, $text, [System.StringComparison]::Ordinal)) {
                $text = $null
                $out = $masked
                $body = $encoding.GetBytes($out)
                $out = $null; $masked = $null
                $preamble = $encoding.GetPreamble()
                $all = New-Object byte[] ($preamble.Length + $body.Length)
                [System.Buffer]::BlockCopy($preamble, 0, $all, 0, $preamble.Length)
                [System.Buffer]::BlockCopy($body, 0, $all, $preamble.Length, $body.Length)
                [System.IO.File]::WriteAllBytes($file.FullName, $all)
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

Export-ModuleMember -Function New-TestFileSet, New-TestFolderTree, Get-FileHashMap, Compare-FileHashMap, Get-LaunchSection, Get-ChannelType, Protect-LogText, Protect-TextFileTree, New-RunId
