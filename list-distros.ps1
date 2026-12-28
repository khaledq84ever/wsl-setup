<#
list-distros.ps1 - print the distros `wsl.exe --list --online` offers, one per
line as  NAME|FRIENDLY NAME|installed , for wsl-setup.bat to read with `for /f`.

Why this is not done in cmd: wsl.exe writes UTF-16LE when its output is piped,
unless it is new enough to honour WSL_UTF8=1. cmd's `for /f`/findstr cannot
read UTF-16 (every other byte is NUL), so on older wsl.exe builds the list
always came back empty. Here the raw bytes are captured and decoded according
to what they actually are: UTF-16LE with or without a BOM, or UTF-8.

Parsing does not depend on how many intro lines wsl.exe prints (that has
changed between versions) or on their language. A distro row is
  <name><2+ spaces><friendly name>
where <name> is a plain identifier. The column header is the first such row
and is skipped only if it has no lowercase letter (NAME, NOM, NOMBRE, ...).
Intro and error prose never has a 2+ space gap, so a failure yields 0 rows.

-Fallback prints the cached catalog instead of asking wsl.exe. That is what
`wsl --list --online` last published (see test/fixtures/wsl-list-online.txt);
it exists because a brand-new PC may have no network exactly when this tool is
run. The unit test fails if the catalog and that fixture disagree, so the two
cannot drift apart silently.

-MarkInstalled adds a third field,  installed , to rows whose name also
appears in `wsl.exe --list --quiet` (case-insensitive, like WSL itself). A
failed lookup is not an error: it just means no marks, and the list still
works. /list and the menu both use this.

-RecommendedFirst moves the distro a beginner should get to the top, for the
one-click flow: Ubuntu, else the newest Ubuntu-xx.yy, else Debian (the dev
tools need apt). Microsoft's order is not a recommendation: it has started
with other distros. None of these offered: the order stays.

A temporary network error (a server that is briefly unavailable, Wi-Fi that is
not connected yet right after a restart) is tried again, twice.

Exit codes: 0 = rows printed, 1 = no rows found, 2 = wsl.exe could not be
run or timed out. On failure, what wsl.exe said goes to stderr, which
`for /f` does not capture, so it shows on the console for the user.

-WslExe / -WslArgs / -TimeoutSec / -RetrySec exist for the test harness
(test/list-distros.tests.ps1); wsl-setup.bat uses the defaults.
#>
param(
    [string]$WslExe = 'wsl.exe',
    [string]$WslArgs = '--list --online',
    [int]$TimeoutSec = 90,
    [double]$RetrySec = 3,
    [switch]$Fallback,
    [switch]$MarkInstalled,
    [switch]$RecommendedFirst
)
$ErrorActionPreference = 'Stop'

# wsl.exe's codes for network errors that often pass by themselves (hex: HTTP
# 408, 429, 500, 504). install-distro.ps1 has the same line.
$Transient = 'HTTP_E_STATUS_(BAD_GATEWAY|SERVICE_UNAVAIL)|WININET_E_(TIMEOUT|CANNOT_CONNECT|NAME_NOT_RESOLVED|CONNECTION_ABORTED|CONNECTION_RESET|INVALID_SERVER_RESPONSE)|0x801901(98|ad|f4|f8)'

# The cached catalog: `wsl --list --online` when this file was last updated.
# Ubuntu first, like Microsoft's own output, so the one-click flow's
# recommended entry is Ubuntu.
$CachedCatalog = @(
    'Ubuntu|Ubuntu',
    'Ubuntu-26.04|Ubuntu 26.04 LTS',
    'Ubuntu-24.04|Ubuntu 24.04 LTS',
    'Ubuntu-22.04|Ubuntu 22.04 LTS',
    'Ubuntu-20.04|Ubuntu 20.04 LTS',
    'openSUSE-Tumbleweed|openSUSE Tumbleweed',
    'openSUSE-Leap-16.1|openSUSE Leap 16.1',
    'RLCPlus-9|Rocky Linux Plus 9 (CIQ)',
    'RLCPlus-10|Rocky Linux Plus 10 (CIQ)',
    'SUSE-Linux-Enterprise-15-SP7|SUSE Linux Enterprise 15 SP7',
    'SUSE-Linux-Enterprise-16.1|SUSE Linux Enterprise 16.1',
    'kali-linux|Kali Linux Rolling',
    'Debian|Debian GNU/Linux',
    'AlmaLinux-8|AlmaLinux OS 8',
    'AlmaLinux-9|AlmaLinux OS 9',
    'AlmaLinux-Kitten-10|AlmaLinux OS Kitten 10',
    'AlmaLinux-10|AlmaLinux OS 10',
    'archlinux|Arch Linux',
    'FedoraLinux-45|Fedora Linux 45',
    'FedoraLinux-44|Fedora Linux 44',
    'eLxr|eLxr 12.12.0.0 GNU/Linux',
    'AzureLinux-4|Azure Linux 4',
    'OracleLinux_7_9|Oracle Linux 7.9',
    'OracleLinux_8_10|Oracle Linux 8.10',
    'OracleLinux_9_5|Oracle Linux 9.5',
    'SUSE-Linux-Enterprise-15-SP6|SUSE Linux Enterprise 15 SP6'
)

function ConvertFrom-WslBytes([byte[]]$Bytes) {
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return [Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return [Text.Encoding]::UTF8.GetString($Bytes, 3, $Bytes.Length - 3)
    }
    # No BOM: ASCII-range text encoded as UTF-16LE has a NUL in every other
    # byte. Real UTF-8 text has none.
    $zeros = 0
    foreach ($b in $Bytes) { if ($b -eq 0) { $zeros++ } }
    if ($Bytes.Length -gt 0 -and ($zeros * 4) -gt $Bytes.Length) {
        return [Text.Encoding]::Unicode.GetString($Bytes)
    }
    return [Text.Encoding]::UTF8.GetString($Bytes)
}

function Get-DistroRows([string]$Text) {
    $seen = @{}
    $first = $true
    foreach ($raw in (($Text -replace "`0", '') -split "`r*`n")) {
        $line = $raw.TrimEnd()
        $m = [regex]::Match($line, '^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s{2,}(\S.*)$')
        if (-not $m.Success) { continue }
        $name = $m.Groups[1].Value
        if ($first) {
            $first = $false
            if ($name -cnotmatch '[a-z]') { continue }   # the column header
        }
        if ($seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        # The .bat stores these with delayed expansion on, which would eat
        # "!" (and the carets around it); "|" is our field separator.
        $friendly = ($m.Groups[2].Value -replace '[!^|%"]', '').Trim()
        if (-not $friendly) { $friendly = $name }
        [pscustomobject]@{ Name = $name; Friendly = $friendly }
    }
}

function Get-CachedRows {
    foreach ($line in $CachedCatalog) {
        $name, $friendly = $line -split '\|', 2
        [pscustomobject]@{ Name = $name; Friendly = $friendly }
    }
}

function Invoke-WslCapture([string]$Exe, [string]$Arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    # Read both pipes asynchronously as raw bytes: no decoding guesses by
    # .NET, and no deadlock if one pipe fills while we wait on the other.
    $out = New-Object System.IO.MemoryStream
    $err = New-Object System.IO.MemoryStream
    $tasks = [System.Threading.Tasks.Task[]]@(
        $p.StandardOutput.BaseStream.CopyToAsync($out),
        $p.StandardError.BaseStream.CopyToAsync($err))
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        throw "wsl.exe did not answer within $TimeoutSec seconds"
    }
    [void][System.Threading.Tasks.Task]::WaitAll($tasks, 5000)
    (ConvertFrom-WslBytes $out.ToArray()) + "`n" + (ConvertFrom-WslBytes $err.ToArray())
}

# The names `wsl.exe --list --quiet` reports. A failure here is expected on a
# PC where WSL is not installed yet: no names, no marks, no error.
function Get-InstalledNames {
    try {
        $text = Invoke-WslCapture $WslExe '--list --quiet'
    } catch {
        return @()
    }
    $names = @()
    foreach ($raw in (($text -replace "`0", '') -split "`r*`n")) {
        $n = $raw.Trim()
        if ($n) { $names += $n }
    }
    return $names
}

if ($Fallback) {
    $rows = @(Get-CachedRows)
} else {
    for ($try = 1; ; $try++) {
        try {
            $text = Invoke-WslCapture $WslExe $WslArgs
        } catch {
            [Console]::Error.WriteLine("Could not run '$WslExe $WslArgs': $($_.Exception.Message)")
            exit 2
        }
        $rows = @(Get-DistroRows $text)
        if ($rows.Count -gt 0 -or $try -ge 3 -or $text -notmatch $Transient) { break }
        Start-Sleep -Milliseconds ([int]($RetrySec * 1000))
    }
    if ($rows.Count -eq 0) {
        [Console]::Error.WriteLine("wsl.exe returned no distro list. It said:")
        [Console]::Error.WriteLine(($text -replace "`0", '').Trim())
        exit 1
    }
}

if ($RecommendedFirst) {
    $best = @($rows | Where-Object { $_.Name -eq 'Ubuntu' }) +
            @($rows | Where-Object { $_.Name -match '^Ubuntu-\d+\.\d+$' } | Sort-Object Name -Descending) +
            @($rows | Where-Object { $_.Name -eq 'Debian' }) | Select-Object -First 1
    if ($best) { $rows = @($best) + @($rows | Where-Object { $_.Name -ne $best.Name }) }
}

$installed = @()
if ($MarkInstalled) { $installed = @(Get-InstalledNames) }
foreach ($r in $rows) {
    $mark = ''
    # -contains is case-insensitive for strings, which is what WSL does too.
    if ($installed.Count -gt 0 -and ($installed -contains $r.Name)) { $mark = '|installed' }
    '{0}|{1}{2}' -f $r.Name, $r.Friendly, $mark
}
exit 0
