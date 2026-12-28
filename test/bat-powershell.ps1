# bat-powershell.ps1 - test the PowerShell that wsl-setup.bat runs, without Windows.
#
# Runs under PowerShell 7 on Linux (pwsh). It:
#   1. extracts every `powershell -NoProfile -Command "..."` string from the .bat
#      (and any script it writes out with `echo`, undoing ^ escapes and %%),
#      plus the shipped *.ps1 files, and parses all of them;
#   2. runs the real :MATCHRE helper against valid/invalid usernames and menu
#      choices, including cmd-special characters;
#   3. runs the real password snippet (Read-Host swapped for a test SecureString)
#      and checks the base64 it returns decodes back to the exact password.
#
# Not covered: anything that needs Windows itself (UAC, registry, wsl.exe), and
# cmd.exe's own parsing of the .bat - that still needs a real Windows smoke test.
param([string]$Bat = (Join-Path $PSScriptRoot '..' 'wsl-setup.bat'))
$ErrorActionPreference = 'Stop'
$script:pass = 0; $script:fail = 0
function Ok   { $script:pass++ }
function Bad  { param($m) $script:fail++; Write-Host "  FAIL: $m" }

$lines = (Get-Content -Raw $Bat) -split "`r?`n"
# Stand-ins for the batch variables the snippets reference.
function Sub([string]$t) {
    $t.Replace('!selectedName!', 'Ubuntu').Replace('!selectedFriendly!', 'Ubuntu 24.04').
       Replace('!installLog!', '/tmp/i.log').Replace('!installErrLog!', '/tmp/e.log')
}

# ---- 1. extract ----
$snippets = [ordered]@{}
for ($i = 0; $i -lt $lines.Count; $i++) {
    $m = [regex]::Match($lines[$i], 'powershell -NoProfile -Command "(.*?)"(?:`\)|\s*$)')
    if ($m.Success) { $snippets["inline L$($i + 1)"] = Sub $m.Groups[1].Value }
}
for ($i = 0; $i -lt $lines.Count - 1; $i++) {
    if ($lines[$i].Trim() -eq '(' -and $lines[$i + 1].Trim().StartsWith('echo ')) {
        $body = @(); $j = $i + 1
        while (-not $lines[$j].Trim().StartsWith(')')) {
            $t = $lines[$j].Trim().Substring(5)
            $t = [regex]::Replace($t, '\^(.)', '$1').Replace('%%', '%')
            $body += Sub $t; $j++
        }
        if (($body -join '') -match '\$') { $snippets["generated L$($i + 1)"] = $body -join "`n" }
        $i = $j
    }
}

Write-Host "=== PS PARSE: $($snippets.Count) PowerShell snippets from wsl-setup.bat ==="
if ($snippets.Count -lt 6) { Bad "expected at least 6 snippets, found $($snippets.Count) - extractor out of date?" }
# ...the snippets in the shipped start.bat launcher...
$startBat = Join-Path (Split-Path $Bat) 'start.bat'
$startLines = (Get-Content -Raw $startBat) -split "`r?`n"
$n = 0
for ($i = 0; $i -lt $startLines.Count; $i++) {
    $m = [regex]::Match($startLines[$i], 'powershell -NoProfile -Command "(.*?)"\s*$')
    if ($m.Success) { $snippets["start.bat L$($i + 1)"] = $m.Groups[1].Value; $n++ }
}
if ($n -ne 2) { Bad "expected 2 PowerShell snippets in start.bat (elevation, distro-name check), found $n" }
# ...and the PowerShell files shipped next to the .bat.
foreach ($f in Get-ChildItem (Split-Path $Bat) -Filter *.ps1) { $snippets["file $($f.Name)"] = Get-Content -Raw $f.FullName }
foreach ($k in $snippets.Keys) {
    $err = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($snippets[$k], [ref]$null, [ref]$err)
    if ($err.Count) { Bad "$k does not parse: $($err[0].Message)" } else { Ok }
}

Write-Host '=== PS ASCII: shipped .ps1 files must be pure ASCII (PS 5.1 reads them as ANSI) ==='
foreach ($f in Get-ChildItem (Split-Path $Bat) -Filter *.ps1) {
    $hi = @([IO.File]::ReadAllBytes($f.FullName) | Where-Object { $_ -gt 0x7F }).Count
    if ($hi) { Bad "$($f.Name) has $hi non-ASCII bytes" } else { Ok }
}

function Find-Snippet([string]$needle) {
    $hit = @($snippets.Values | Where-Object { $_.Contains($needle) })
    if ($hit.Count -ne 1) { throw "expected exactly one snippet containing '$needle', found $($hit.Count)" }
    $hit[0]
}
$pwshExe = (Get-Process -Id $PID).Path
# Non-ASCII test values, built from char codes so this file stays pure ASCII
# (Windows PowerShell 5.1 reads BOM-less .ps1 files as ANSI, not UTF-8).
$dev_accent = 'd' + [char]0x00E9 + 'v'   # d, e-acute, v
$arabic     = 'ar:' + (-join [char[]](0x0643, 0x0644, 0x0645, 0x0629))   # Arabic word
$euro       = [string][char]0x00E9 + [char]0x20AC   # e-acute, euro sign

# ---- 2. :MATCHRE ----
Write-Host '=== PS MATCHRE: username and menu-choice validation ==='
$match = Find-Snippet '$env:CHK_VAL -cmatch $env:CHK_RE'
function Test-Match($re, $val, $want) {
    $env:CHK_RE = $re; $env:CHK_VAL = $val
    & $pwshExe -NoProfile -Command $match
    if ($LASTEXITCODE -eq $want) { Ok } else { Bad "re=$re val=[$val] exit=$LASTEXITCODE want=$want" }
}
# Patterns must be the ones the .bat actually sets.
$userRe   = ([regex]::Match(($lines -join "`n"), 'set "CHK_RE=(\^\[a-z_\][^"]*)"')).Groups[1].Value
$choiceRe = ([regex]::Match(($lines -join "`n"), 'set "CHK_RE=(\^\[1-9\][^"]*)"')).Groups[1].Value
if (-not $userRe -or -not $choiceRe) { Bad 'could not find the CHK_RE patterns in the .bat' }
foreach ($v in 'dev', 'my_user', '_x', 'a-b', 'x1', ('a' * 32)) { Test-Match $userRe $v 0 }
Test-Match $userRe ('a' * 33) 1   # Linux max is 32
foreach ($v in 'Dev', 'DEV', 'Zed', 'dEv', 'devX', '1abc', 'dev&calc', 'dev|x', '', $dev_accent, 'a b', 'dev!', 'de^v', '%x%', '"q"', "dev`nx") {
    Test-Match $userRe $v 1
}
foreach ($v in '1', '2', '12', '9999') { Test-Match $choiceRe $v 0 }
foreach ($v in '0', '01', '10000', '1&calc', '', ' 1', '1 ', '-1', '99999999999') { Test-Match $choiceRe $v 1 }

# ---- 3. password -> base64 ----
Write-Host '=== PS PASSWORD: confirm + base64 round-trip ==='
$pw = Find-Snippet 'ERR:MISMATCH'
$pw = $pw.Replace("Read-Host -AsSecureString '  New Linux password'", 'Get-TestSecret $env:T1').
          Replace("Read-Host -AsSecureString '  Confirm password'", 'Get-TestSecret $env:T2')
if ($pw.Contains('Read-Host')) { Bad 'password snippet changed shape - update the Read-Host substitution' }
$pw = 'function Get-TestSecret($s) { $x = [securestring]::new(); foreach ($c in $s.ToCharArray()) { $x.AppendChar($c) }; $x }; ' + $pw
function Test-Pw($t1, $t2, $wantMarker) {
    $env:T1 = $t1; $env:T2 = $t2
    $out = (& $pwshExe -NoProfile -Command $pw | Out-String).Trim()
    if ($wantMarker) {
        if ($out -eq $wantMarker) { Ok } else { Bad "[$t1]/[$t2] gave [$out], want $wantMarker" }
    } else {
        $back = try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($out)) } catch { "<not base64: $out>" }
        if ($back -ceq $t1) { Ok } else { Bad "round-trip [$t1] came back as [$back]" }
    }
}
foreach ($p in 'P@ss!word', 'a!b^c%d%e', 'with space', "quo'te`"dq", $arabic, $euro, '$(rm -rf /)', '!!', '&|<>()') {
    Test-Pw $p $p $null
}
Test-Pw 'abc' 'abd' 'ERR:MISMATCH'
Test-Pw 'Abc' 'abc' 'ERR:MISMATCH'
Test-Pw '' '' 'ERR:EMPTY'

# ---- 4. /resume after a restart ----
Write-Host '=== PS RESUME: distro-name check and /resume passed through elevation ==='
$resumeRe = ([regex]::Match(($lines -join "`n"), 'set "CHK_RE=(\^\[A-Za-z0-9\][^"]*)"')).Groups[1].Value
if (-not $resumeRe) { Bad 'could not find the /resume CHK_RE pattern in the .bat' }
foreach ($v in 'Ubuntu', 'Ubuntu-24.04', 'kali-linux', 'FedoraLinux-42', 'openSUSE-Tumbleweed', 'a', ('a' * 64)) { Test-Match $resumeRe $v 0 }
foreach ($v in '', '-x', '.x', 'a b', 'a&b', 'a|b', 'no/such', 'a"b', 'a!b', '%x%', ('a' * 65), "a`nb") { Test-Match $resumeRe $v 1 }
# The same rule inside the elevation snippet, which runs before :MATCHRE can.
# Start-Process is replaced by a function that prints what it was given.
$elev = Find-Snippet 'WSL_SETUP_RESUME_ASKED'
$stub = 'function Start-Process { param($FilePath, $Verb, $ErrorAction, $ArgumentList) ' +
        '"file=$FilePath|verb=$Verb|args=" + (@($ArgumentList) -join '','') }; '
function Test-Elev([string]$asked, [string]$distro, [string]$wantArgs, [string]$menu = '') {
    $env:WSL_SETUP_SELF = 'C:\x\a & b!\wsl-setup.bat'
    $env:WSL_SETUP_RESUME_ASKED = $asked; $env:WSL_SETUP_RESUME_DISTRO = $distro
    $env:WSL_SETUP_MENU = $menu
    $out = (& $pwshExe -NoProfile -Command ($stub + $elev) | Out-String).Trim()
    $want = "file=C:\x\a & b!\wsl-setup.bat|verb=RunAs|args=$wantArgs"
    if ($LASTEXITCODE -eq 0 -and $out -ceq $want) { Ok } else { Bad "elevation asked=[$asked] distro=[$distro]: [$out], want [$want]" }
}
Test-Elev ''  ''              ''
Test-Elev ''  'Debian'        ''
Test-Elev '1' 'Debian'        '/resume,Debian'
Test-Elev '1' 'Ubuntu-24.04'  '/resume,Ubuntu-24.04'
Test-Elev '1' ''              '/resume'
Test-Elev '1' 'a&calc'        '/resume'
Test-Elev '1' 'no such'       '/resume'
# /menu must survive the UAC hop: a double-click starts un-elevated, and the
# elevated copy must still open the classic menu instead of one-click.
Test-Elev ''  ''              '/menu'                   '1'
Test-Elev '1' 'Debian'        '/resume,Debian,/menu'    '1'
# /auto must survive it too, with every option: RunOnce starts it un-elevated.
$env:AUTO_SUDO = 'nopasswd'
function Test-ElevAuto([string]$distro, [string]$user, [string]$tools, [string]$noRestart, [string]$wantArgs) {
    $env:AUTO_MODE = '1'; $env:AUTO_DISTRO = $distro; $env:AUTO_USER = $user
    $env:AUTO_TOOLS = $tools; $env:AUTO_NORESTART = $noRestart
    Test-Elev '' '' $wantArgs
    Remove-Item Env:AUTO_MODE, Env:AUTO_DISTRO, Env:AUTO_USER, Env:AUTO_TOOLS, Env:AUTO_NORESTART -ErrorAction SilentlyContinue
}
Test-ElevAuto 'Debian' 'dev' 'yes' ''  '/auto,Debian,/user,dev,/tools,yes'
Test-ElevAuto 'Debian' 'dev' 'no'  '1' '/auto,Debian,/user,dev,/tools,no,/no-restart-prompt'
Test-ElevAuto 'a&calc' 'dev' 'yes' ''  '/auto,/user,dev,/tools,yes'
Test-ElevAuto 'Debian' 'a&b' 'yes' ''  '/auto,Debian,/tools,yes'
Test-ElevAuto 'Debian' 'dev' 'a&b' ''  '/auto,Debian,/user,dev,/tools,invalid'
$env:AUTO_SUDO = 'password'
Test-ElevAuto 'Debian' 'dev' 'no'  ''  '/auto,Debian,/user,dev,/tools,no,/sudo,password'
$env:AUTO_SUDO = 'a&b'
Test-ElevAuto 'Debian' 'dev' 'no'  ''  '/auto,Debian,/user,dev,/tools,no,/sudo,invalid'
Remove-Item Env:AUTO_SUDO
Remove-Item Env:WSL_SETUP_SELF, Env:WSL_SETUP_RESUME_ASKED, Env:WSL_SETUP_RESUME_DISTRO, Env:WSL_SETUP_MENU -ErrorAction SilentlyContinue

Write-Host "PS RESULTS: $script:pass passed, $script:fail failed"
exit ([int]($script:fail -ne 0))
