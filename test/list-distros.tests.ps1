# list-distros.tests.ps1 - run the real list-distros.ps1 against a fake wsl.exe
# that prints prepared bytes, covering every encoding and layout wsl.exe has
# been seen to produce, plus the failure modes. Runs on PowerShell 7 and on
# Windows PowerShell 5.1 (see helpers.ps1).
. (Join-Path $PSScriptRoot 'helpers.ps1')

$lister = Join-Path (Join-Path $PSScriptRoot '..') 'list-distros.ps1'
$tmp = New-TestDir 'listdistros'
$fake = New-Fake 'fake-wsl' 'cat "$1"'

$intro3 = @(
    'The following is a list of valid distributions that can be installed.',
    "Install using 'wsl.exe --install <Distro>'.",
    '')
$table = @(
    'NAME                            FRIENDLY NAME',
    'AlmaLinux-9                     AlmaLinux OS 9',
    'Debian                          Debian GNU/Linux',
    'FedoraLinux-42                  Fedora Linux 42',
    'SUSE-Linux-Enterprise-15-SP6    SUSE Linux Enterprise 15 SP6',
    'Ubuntu                          Ubuntu',
    'Ubuntu-24.04                    Ubuntu 24.04 LTS',
    'archlinux                       Arch Linux',
    'kali-linux                      Kali Linux Rolling',
    'openSUSE-Tumbleweed             openSUSE Tumbleweed',
    'OracleLinux_9_5                 Oracle Linux 9.5',
    'nameless-os                     Starts with "name" - must survive')
$want = @(
    'AlmaLinux-9|AlmaLinux OS 9', 'Debian|Debian GNU/Linux', 'FedoraLinux-42|Fedora Linux 42',
    'SUSE-Linux-Enterprise-15-SP6|SUSE Linux Enterprise 15 SP6', 'Ubuntu|Ubuntu',
    'Ubuntu-24.04|Ubuntu 24.04 LTS', 'archlinux|Arch Linux', 'kali-linux|Kali Linux Rolling',
    'openSUSE-Tumbleweed|openSUSE Tumbleweed', 'OracleLinux_9_5|Oracle Linux 9.5',
    'nameless-os|Starts with name - must survive')

function Write-Case([string]$name, [string[]]$lines, [string]$eol, [string]$enc) {
    $text = ($lines -join $eol) + $eol
    $bytes = switch ($enc) {
        'utf16bom' { [byte[]](0xFF, 0xFE) + [Text.Encoding]::Unicode.GetBytes($text) }
        'utf16'    { [Text.Encoding]::Unicode.GetBytes($text) }
        'utf8bom'  { [byte[]](0xEF, 0xBB, 0xBF) + [Text.Encoding]::UTF8.GetBytes($text) }
        'utf8'     { [Text.Encoding]::UTF8.GetBytes($text) }
    }
    if ($null -eq $bytes) { $bytes = [byte[]]::new(0) }   # empty output case
    $f = "$tmp/$name"
    [IO.File]::WriteAllBytes($f, [byte[]]$bytes)
    $f
}
function Invoke-Lister([string[]]$extra) {
    $r = Invoke-Script $lister $extra
    [pscustomobject]@{ Rows = @(($r.Out -split "`r?`n") | Where-Object { $_ }); Code = $r.Code; Err = $r.Err }
}
function Test-List([string]$label, [string]$file, [string[]]$expect, [int]$code) {
    $r = Invoke-Lister @('-WslExe', $fake, '-WslArgs', $file, '-RetrySec', '0.1')
    if ($r.Code -ne $code) { Bad "$label`: exit $($r.Code), want $code"; return }
    $got = $r.Rows -join "`n"; $exp = $expect -join "`n"
    if ($got -ceq $exp) { Ok } else { Bad "$label`: rows differ`n    got: $($r.Rows -join ' / ')`n   want: $($expect -join ' / ')" }
}

Write-Host '=== LIST-DISTROS: encodings x line endings x intro lengths ==='
$intros = @{ 'intro3' = $intro3; 'intro1' = @("Install using 'wsl.exe --install <Distro>'."); 'intro0' = @() }
foreach ($enc in 'utf16bom', 'utf16', 'utf8bom', 'utf8') {
    foreach ($eol in "`r`n", "`n", "`r`r`n") {
        foreach ($ik in $intros.Keys) {
            $label = "$enc/$(($eol -replace "`r",'CR') -replace "`n",'LF')/$ik"
            $f = Write-Case "$enc-$($eol.Length)-$ik" ($intros[$ik] + $table) $eol $enc
            Test-List $label $f $want 0
        }
    }
}

Write-Host '=== LIST-DISTROS: localized header, cleanup, failure modes ==='
# Localized column header (no lowercase) is still skipped.
$fr = @('Voici la liste des distributions valides.', '', 'NOM                 NOM CONVIVIAL') + $table[1..2]
Test-List 'french header' (Write-Case 'fr' $fr "`r`n" 'utf16') @('AlmaLinux-9|AlmaLinux OS 9', 'Debian|Debian GNU/Linux') 0
# No header at all: the first real row must NOT be dropped.
Test-List 'no header' (Write-Case 'nohdr' $table[1..2] "`r`n" 'utf8') @('AlmaLinux-9|AlmaLinux OS 9', 'Debian|Debian GNU/Linux') 0
# cmd-hostile characters stripped from friendly names; duplicates removed.
$dirty = @('NAME    FRIENDLY NAME', 'Weird-1    Bang! ^Caret| 100%', 'Weird-1    duplicate', 'Plain-2    Plain')
Test-List 'sanitize+dedupe' (Write-Case 'dirty' $dirty "`r`n" 'utf16bom') @('Weird-1|Bang Caret 100', 'Plain-2|Plain') 0
# Only the column header may be dropped for having no lowercase letter: a
# distro whose name is all capitals, further down the list, is a distro.
$caps = @('NAME    FRIENDLY NAME', 'RHEL-9    Red Hat Enterprise Linux 9', 'SLES    SUSE Linux Enterprise Server')
Test-List 'all-caps names' (Write-Case 'caps' $caps "`r`n" 'utf16') @('RHEL-9|Red Hat Enterprise Linux 9', 'SLES|SUSE Linux Enterprise Server') 0
# A friendly name made only of stripped characters would leave the .bat with
# an empty menu line: fall back to the name.
$blank = @('NAME    FRIENDLY NAME', 'Odd-1    !!! ^^^', 'Plain-2    Plain')
Test-List 'friendly name stripped to nothing' (Write-Case 'blank' $blank "`r`n" 'utf8') @('Odd-1|Odd-1', 'Plain-2|Plain') 0
# A genuine wsl.exe failure (no network) -> no rows, exit 1.
$errText = @('Failed to fetch the list distribution from ''https://raw.githubusercontent.com/microsoft/WSL/master/distributions/DistributionInfo.json''.',
             'The server name or address could not be resolved', 'Error code: Wsl/WININET_E_NAME_NOT_RESOLVED')
Test-List 'network error utf16' (Write-Case 'err16' $errText "`r`n" 'utf16') @() 1
Test-List 'network error utf8' (Write-Case 'err8' $errText "`r`n" 'utf8') @() 1
Test-List 'empty output' (Write-Case 'empty' @() '' 'utf8') @() 1
# The error text must reach stderr so the user sees why.
$r = Invoke-Lister @('-WslExe', $fake, '-WslArgs', "$tmp/err16", '-RetrySec', '0.1')
if ($r.Err -match 'WININET_E_NAME_NOT_RESOLVED') { Ok } else { Bad "error text not shown on stderr: [$($r.Err)]" }
# Same when wsl.exe wrote its error to its own stderr, not stdout.
$fakeErr = New-Fake 'fake-wsl-stderr' 'cat "$1" >&2'
$r = Invoke-Lister @('-WslExe', $fakeErr, '-WslArgs', "$tmp/err8", '-RetrySec', '0.1')
if ($r.Code -eq 1) { Ok } else { Bad "error on stderr only: exit $($r.Code), want 1" }
if ($r.Err -match 'WININET_E_NAME_NOT_RESOLVED') { Ok } else { Bad "wsl.exe's own stderr not shown: [$($r.Err)]" }
# A temporary network error is tried again (3 tries in all), another is not.
$tries = "$tmp/tries"
foreach ($c in @(@('HTTP_E_STATUS_SERVICE_UNAVAIL', 3, 0, 3), @('WININET_E_NAME_NOT_RESOLVED', 9, 1, 3), @('WSL_E_WSL_OPTIONAL_COMPONENT_REQUIRED', 9, 1, 1))) {
    Set-Content -Path $tries -Value ''
    $net = New-Fake 'wsl-net' "echo x >> '$tries'; if [ `$(grep -c x '$tries') -ge $($c[1]) ]; then echo 'NAME    FRIENDLY NAME'; echo 'Debian  Debian GNU/Linux'; else echo 'Error code: Wsl/$($c[0])'; fi"
    $r = Invoke-Lister @('-WslExe', $net, '-RetrySec', '0.1')
    $n = @(Get-Content $tries | Where-Object { $_ -eq 'x' }).Count
    if ($r.Code -eq $c[2] -and $n -eq $c[3]) { Ok } else { Bad "retry $($c[0]): exit $($r.Code) after $n tries, want $($c[2]) after $($c[3])" }
}
# Both scripts must know the same temporary errors.
$rx = @('list-distros.ps1', 'install-distro.ps1' | ForEach-Object { Select-String -LiteralPath (Join-Path (Split-Path $lister) $_) -Pattern '^\$Transient = ' | ForEach-Object Line })
if ($rx.Count -eq 2 -and $rx[0] -ceq $rx[1]) { Ok } else { Bad 'the $Transient lines of list-distros.ps1 and install-distro.ps1 differ' }
# wsl.exe missing -> exit 2; wsl.exe hanging -> killed, exit 2, promptly.
$r = Invoke-Lister @('-WslExe', "$tmp/does-not-exist")
if ($r.Code -eq 2 -and $r.Rows.Count -eq 0) { Ok } else { Bad "missing exe: exit $($r.Code)" }
$sw = [Diagnostics.Stopwatch]::StartNew()
$hang = New-Fake 'wsl-hang' 'sleep 30'
$r = Invoke-Lister @('-WslExe', $hang, '-TimeoutSec', '2')
$sw.Stop()
if ($r.Code -eq 2 -and $sw.Elapsed.TotalSeconds -lt 15) { Ok } else { Bad "hang: exit $($r.Code) after $([int]$sw.Elapsed.TotalSeconds)s" }

Write-Host '=== LIST-DISTROS: full offline catalog (fixture) ==='
# The cached catalog exists for the no-network case. It is captured from
# `wsl --list --online`; the fixture is that capture, so this test fails if
# the catalog and the fixture ever disagree.
$fixture = Join-Path $PSScriptRoot 'fixtures/wsl-list-online.txt'
$ftext = [IO.File]::ReadAllText($fixture)
$frows = @()
$first = $true
foreach ($raw in ($ftext -split "`r?`n")) {
    $m = [regex]::Match($raw.TrimEnd(), '^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s{2,}(\S.*)$')
    if (-not $m.Success) { continue }
    $n = $m.Groups[1].Value
    if ($first) {
        $first = $false
        if ($n -cnotmatch '[a-z]') { continue }   # the column header
    }
    $fr = ($m.Groups[2].Value -replace '[!^|%"]', '').Trim()
    if (-not $fr) { $fr = $n }
    $frows += "$n|$fr"
}
$r = Invoke-Lister @('-Fallback')
if ($r.Code -eq 0 -and ($r.Rows -join "`n") -ceq ($frows -join "`n")) { Ok }
else { Bad "fallback catalog differs from the fixture`n    got: $($r.Rows -join ' / ')`n   want: $($frows -join ' / ')" }
$fnames = @($r.Rows | ForEach-Object { ($_ -split '\|')[0] })
if ($fnames.Count -ge 20) { Ok } else { Bad "fallback catalog has only $($fnames.Count) entries" }
if (($fnames | Sort-Object -Unique).Count -eq $fnames.Count) { Ok } else { Bad 'fallback catalog has duplicate names' }
if ($r.Out -notmatch '[^\x00-\x7F]') { Ok } else { Bad 'fallback catalog is not ASCII' }

Write-Host '=== LIST-DISTROS: installed marks ==='
# The third field marks a distro `wsl --list --quiet` reports. The fake
# answers --list --online from the file and --list --quiet from its own
# list, like two different wsl.exe calls.
$fakeInst = New-Fake 'fake-wsl-installed' 'if [ "$1" = "--list" ]; then printf "Debian\r\nubuntu-24.04\r\n"; else cat "$1"; fi'
$f = Write-Case 'marks' $table "`r`n" 'utf16'
$r = Invoke-Lister @('-WslExe', $fakeInst, '-WslArgs', $f, '-MarkInstalled')
$marked = @($r.Rows | Where-Object { $_ -like '*|installed' })
if ($r.Code -eq 0 -and ($marked -join "`n") -ceq "Debian|Debian GNU/Linux|installed`nUbuntu-24.04|Ubuntu 24.04 LTS|installed") { Ok }
else { Bad "installed marks wrong (case-insensitive match): $($r.Rows -join ' / ')" }
# A lookup failure is not an error: the list still prints, with no marks.
$fakeNo = New-Fake 'fake-wsl-noinstalled' 'if [ "$1" = "--list" ]; then exit 1; fi; cat "$1"'
$r = Invoke-Lister @('-WslExe', $fakeNo, '-WslArgs', $f, '-MarkInstalled')
if ($r.Code -eq 0 -and -not ($r.Rows -match '\|installed')) { Ok }
else { Bad "a failed --list --quiet changed the list: $($r.Rows -join ' / ')" }

Write-Host '=== LIST-DISTROS: the recommended distro first ==='
function Test-First([string]$label, [string[]]$names, [string]$want) {
    $f = Write-Case $label ("NAME            FRIENDLY NAME`n" + (($names | ForEach-Object { "$_            Friendly $_" }) -join "`n") + "`n") "`r`n" 'utf16'
    $r = Invoke-Lister @('-WslExe', $fakeNo, '-WslArgs', $f, '-RecommendedFirst')
    $got = @($r.Rows | ForEach-Object { ($_ -split '\|')[0] }) -join ' '
    if ($r.Code -eq 0 -and $got -ceq $want) { Ok } else { Bad "${label}: [$got], want [$want]" }
}
Test-First 'rec-ubuntu'  @('AlmaLinux-9', 'Debian', 'Ubuntu-26.04', 'Ubuntu', 'archlinux') 'Ubuntu AlmaLinux-9 Debian Ubuntu-26.04 archlinux'
Test-First 'rec-version' @('AlmaLinux-9', 'Debian', 'Ubuntu-24.04', 'Ubuntu-26.04') 'Ubuntu-26.04 AlmaLinux-9 Debian Ubuntu-24.04'
Test-First 'rec-debian'  @('AlmaLinux-9', 'Debian', 'archlinux') 'Debian AlmaLinux-9 archlinux'
Test-First 'rec-none'    @('AlmaLinux-9', 'archlinux') 'AlmaLinux-9 archlinux'

Remove-TestDir
Write-Host "LIST-DISTROS RESULTS: $script:pass passed, $script:fail failed"
exit ([int]($script:fail -ne 0))
