# resume.tests.ps1 - run the real resume.ps1 on PowerShell 7 and on Windows
# PowerShell 5.1. shutdown.exe is replaced by a fake that records its
# arguments (and can fail). The RunOnce entry goes to a plain file off
# Windows; on Windows it is also written to a test key, and once to the real
# RunOnce key, and removed again.
. (Join-Path $PSScriptRoot 'helpers.ps1')

$res = Join-Path (Join-Path $PSScriptRoot '..') 'resume.ps1'
$tmp = New-TestDir 'resume'
$store = "$tmp/runonce.txt"
$sdLog = "$tmp/shutdown.log"
# Records each argument on its own line; exits with the code in $tmp/sd-rc.
$fakeSd = New-Fake 'shutdown' ("rc=`$(cat '$tmp/sd-rc' 2>/dev/null || echo 0)`n" +
                               "for a in `"`$@`"; do printf '%s\n' `"`$a`"; done > '$sdLog'`nexit `$rc")
$cmdExe = $(if ($env:SystemRoot) { $env:SystemRoot.TrimEnd('\') } else { 'C:\Windows' }) + '\System32\cmd.exe'
$OKLINE = '[OK] Windows restarts in 30 seconds. Save your open work now.'

# Values go in through the env hooks: Invoke-Script cannot pass an argument
# with a space in it, and the .bat passes them the same way.
function Run-Res([string]$action, [string]$bat, [string]$distro, [int]$sdRc = 0, [string[]]$extra = @(), [switch]$NoStore) {
    Set-Content -LiteralPath "$tmp/sd-rc" -Value $sdRc -NoNewline
    Remove-Item -LiteralPath $sdLog -ErrorAction SilentlyContinue
    $env:WSL_SETUP_SELF = $bat; $env:WSL_SETUP_RESUME_DISTRO = $distro
    $env:WSL_SETUP_SHUTDOWN_EXE = $fakeSd
    if ($NoStore) { Remove-Item Env:WSL_SETUP_RUNONCE_FILE -ErrorAction SilentlyContinue } else { $env:WSL_SETUP_RUNONCE_FILE = $store }
    try { Invoke-Script $res (@('-Action', $action) + $extra) }
    finally { Remove-Item Env:WSL_SETUP_SELF, Env:WSL_SETUP_RESUME_DISTRO, Env:WSL_SETUP_SHUTDOWN_EXE, Env:WSL_SETUP_RUNONCE_FILE -ErrorAction SilentlyContinue }
}
function Entry { if (Test-Path -LiteralPath $store) { [IO.File]::ReadAllText($store) } else { $null } }
function Ascii([string]$label, [string]$t) { if ($t -notmatch '[^\x00-\x7F]') { Ok } else { Bad "${label}: non-ASCII output" } }
function Want-Cmd([string]$bat, [string]$distro) { '"' + $cmdExe + '" /c ""' + $bat + '" /resume ' + $distro + '"' }

Write-Host '=== RESUME: restart, entry written ==='
foreach ($case in @(
        @('plain',              'C:\Tools\wsl-setup\wsl-setup.bat',              'Ubuntu-24.04'),
        @('space and brackets', 'C:\Users\Al\Downloads\wsl-setup-main (1)\wsl-setup.bat', 'Debian'),
        @('& and !',            'C:\x\wsl-setup-main (1) & co!\wsl-setup.bat',   'kali-linux'),
        @('apostrophe',         "C:\Users\O'Neil\wsl-setup.bat",                 'FedoraLinux-42'),
        @('UNC share',          '\\server\share\wsl-setup.bat',                  'Ubuntu'))) {
    $label, $bat, $distro = $case
    Remove-Item -LiteralPath $store -ErrorAction SilentlyContinue
    $r = Run-Res Restart $bat $distro
    $out = $r.Out + $r.Err
    if ($r.Code -eq 0) { Ok } else { Bad "${label}: exit $($r.Code) [$out]" }
    $want = Want-Cmd $bat $distro
    if ((Entry) -ceq $want) { Ok } else { Bad "${label}: entry [$(Entry)], want [$want]" }
    $sd = @(Get-Content -LiteralPath $sdLog -ErrorAction SilentlyContinue)
    if (($sd -join '|') -ceq '/r|/t|30|/c|WSL Setup will continue after the restart. Save your open work now.') { Ok } else { Bad "${label}: shutdown got [$($sd -join '|')]" }
    if ($out.Contains($OKLINE) -and $out.Contains("it continues with $distro.") -and $out.Contains('shutdown /a')) { Ok } else { Bad "${label}: no OK message [$out]" }
    if ($out.Contains('they are never saved')) { Ok } else { Bad "${label}: does not say the credentials are asked again" }
    if ($r.Err.Trim() -eq '') { Ok } else { Bad "${label}: stderr [$($r.Err)]" }
    Ascii $label $out
}

Write-Host '=== RESUME: an old entry is replaced, not added to ==='
[IO.File]::WriteAllText($store, 'old entry')
$r = Run-Res Restart 'C:\a\wsl-setup.bat' 'Debian'
if ($r.Code -eq 0 -and (Entry) -ceq (Want-Cmd 'C:\a\wsl-setup.bat' 'Debian')) { Ok } else { Bad "old entry not replaced: [$(Entry)]" }

Write-Host '=== RESUME: another Windows account ==='
foreach ($c in @(@('PC\admin', 'PC\kid', $true), @('PC\Kid', 'PC\kid', $false))) {
    $env:WSL_SETUP_THIS_USER = $c[0]; $env:WSL_SETUP_SIGNED_IN_USER = $c[1]
    try { $r = Run-Res Restart 'C:\a\wsl-setup.bat' 'Debian' } finally { Remove-Item Env:WSL_SETUP_THIS_USER, Env:WSL_SETUP_SIGNED_IN_USER }
    $said = ($r.Out + $r.Err).Contains("only when $($c[0]) signs in")
    if ($r.Code -eq 0 -and $said -eq $c[2]) { Ok } else { Bad "accounts $($c[0]) / $($c[1]): exit $($r.Code), warned $said" }
}

Write-Host '=== RESUME: refused, nothing changed, no restart ==='
$long = 'C:\' + ('d' * 200) + '\wsl-setup.bat'
foreach ($case in @(
        @('empty distro',        'C:\a\wsl-setup.bat', '',           'is not a distro name'),
        @('& in distro',         'C:\a\wsl-setup.bat', 'Ubuntu&calc', 'is not a distro name'),
        @('space in distro',     'C:\a\wsl-setup.bat', 'Ubuntu 24',  'is not a distro name'),
        @('quote in distro',     'C:\a\wsl-setup.bat', 'Ub"untu',    'is not a distro name'),
        @('leading dash',        'C:\a\wsl-setup.bat', '-Ubuntu',    'is not a distro name'),
        @('65 characters',       'C:\a\wsl-setup.bat', ('a' * 65),   'is not a distro name'),
        @('no path',             '',                   'Debian',     'path is'),
        @('% in path',           'C:\100%\wsl-setup.bat', 'Debian',  'has a % in it'),
        @('quote in path',       'C:\a"b\wsl-setup.bat',  'Debian',  'path is'),
        @('relative path',       'wsl-setup.bat',      'Debian',     'path is'),
        @('too long',            $long,                'Debian',     'too long'))) {
    $label, $bat, $distro, $why = $case
    Remove-Item -LiteralPath $store -ErrorAction SilentlyContinue
    $r = Run-Res Restart $bat $distro
    $out = $r.Out + $r.Err
    if ($r.Code -eq 1) { Ok } else { Bad "${label}: exit $($r.Code), want 1 [$out]" }
    if ($out.Contains('[ERROR]') -and $out.Contains($why) -and $out.Contains('Nothing was changed.')) { Ok } else { Bad "${label}: message [$out]" }
    if ($null -eq (Entry)) { Ok } else { Bad "${label}: entry written [$(Entry)]" }
    if (-not (Test-Path -LiteralPath $sdLog)) { Ok } else { Bad "${label}: shutdown was run" }
    Ascii $label $out
}
# The longest name and a command line of exactly 260 characters still work.
$r = Run-Res Restart 'C:\a\wsl-setup.bat' ('a' * 64)
if ($r.Code -eq 0) { Ok } else { Bad "64-character distro name refused [$($r.Out)]" }
$fixed = (Want-Cmd 'C:\' 'Debian').Length + ('\wsl-setup.bat').Length
$edge = 'C:\' + ('e' * (260 - $fixed)) + '\wsl-setup.bat'
$r = Run-Res Restart $edge 'Debian'
if ($r.Code -eq 0 -and (Entry).Length -eq 260) { Ok } else { Bad "260-character command line refused (exit $($r.Code), length $((Entry).Length))" }
$r = Run-Res Restart ('C:\e' + $edge.Substring(3)) 'Debian'
if ($r.Code -eq 1) { Ok } else { Bad "261-character command line accepted" }

Write-Host '=== RESUME: the restart fails -> entry removed again ==='
Remove-Item -LiteralPath $store -ErrorAction SilentlyContinue
$r = Run-Res Restart 'C:\a\wsl-setup.bat' 'Debian' 1190
$out = $r.Out + $r.Err
if ($r.Code -eq 1) { Ok } else { Bad "failed shutdown: exit $($r.Code)" }
if ($null -eq (Entry)) { Ok } else { Bad "failed shutdown left the entry [$(Entry)]" }
if ($out.Contains('Windows did not accept the restart') -and -not $out.Contains($OKLINE)) { Ok } else { Bad "failed shutdown message [$out]" }
Ascii 'failed shutdown' $out
# shutdown.exe cannot be started at all.
$env:WSL_SETUP_SELF = 'C:\a\wsl-setup.bat'; $env:WSL_SETUP_RESUME_DISTRO = 'Debian'
$env:WSL_SETUP_RUNONCE_FILE = $store; $env:WSL_SETUP_SHUTDOWN_EXE = "$tmp/no-such-shutdown"
try { $r = Invoke-Script $res @('-Action', 'Restart') }
finally { Remove-Item Env:WSL_SETUP_SELF, Env:WSL_SETUP_RESUME_DISTRO, Env:WSL_SETUP_RUNONCE_FILE, Env:WSL_SETUP_SHUTDOWN_EXE -ErrorAction SilentlyContinue }
if ($r.Code -eq 1 -and $null -eq (Entry)) { Ok } else { Bad "missing shutdown.exe: exit $($r.Code), entry [$(Entry)]" }

Write-Host '=== RESUME: Show and Clear ==='
[IO.File]::WriteAllText($store, 'the entry')
$r = Run-Res Show '' ''
if ($r.Code -eq 0 -and $r.Out.Trim() -ceq 'the entry') { Ok } else { Bad "Show: [$($r.Out)]" }
$r = Run-Res Clear '' ''
if ($r.Code -eq 0 -and $null -eq (Entry)) { Ok } else { Bad "Clear: exit $($r.Code), entry [$(Entry)]" }
if (-not (Test-Path -LiteralPath $sdLog)) { Ok } else { Bad "Clear ran shutdown" }
$r = Run-Res Clear '' ''
if ($r.Code -eq 0 -and ($r.Out + $r.Err).Trim() -eq '') { Ok } else { Bad "Clear with no entry: exit $($r.Code) [$($r.Out)$($r.Err)]" }
$r = Run-Res Show '' ''
if ($r.Code -eq 0 -and $r.Out.Trim() -eq '') { Ok } else { Bad "Show with no entry: [$($r.Out)]" }
$r = Invoke-Script $res @('-Action', 'Nonsense')
if ($r.Code -ne 0) { Ok } else { Bad "unknown action accepted" }

Write-Host '=== RESUME: /auto mode and extra arguments ==='
function Run-Auto([string]$mode, [string]$extra, [string]$distro) {
    Remove-Item -LiteralPath $store -ErrorAction SilentlyContinue
    Set-Content -LiteralPath "$tmp/sd-rc" -Value 0 -NoNewline
    Remove-Item -LiteralPath $sdLog -ErrorAction SilentlyContinue
    $env:WSL_SETUP_SELF = 'C:\a\wsl-setup.bat'; $env:WSL_SETUP_RESUME_DISTRO = $distro
    $env:WSL_SETUP_RUNONCE_FILE = $store; $env:WSL_SETUP_SHUTDOWN_EXE = $fakeSd
    $env:WSL_SETUP_RESUME_MODE = $mode; $env:WSL_SETUP_RESUME_ARGS = $extra
    try { Invoke-Script $res @('-Action', 'Restart') }
    finally { Remove-Item Env:WSL_SETUP_SELF, Env:WSL_SETUP_RESUME_DISTRO, Env:WSL_SETUP_RUNONCE_FILE, Env:WSL_SETUP_SHUTDOWN_EXE, Env:WSL_SETUP_RESUME_MODE, Env:WSL_SETUP_RESUME_ARGS -ErrorAction SilentlyContinue }
}
$r = Run-Auto 'Auto' ' /user dev /tools no' 'Debian'
if ($r.Code -eq 0) { Ok } else { Bad "auto: exit $($r.Code) [$($r.Out)$($r.Err)]" }
$wantAuto = '"' + $cmdExe + '" /c ""C:\a\wsl-setup.bat" /auto Debian /user dev /tools no"'
if ((Entry) -ceq $wantAuto) { Ok } else { Bad "auto entry [$(Entry)], want [$wantAuto]" }
if ($r.Out.Contains('it continues with Debian.')) { Ok } else { Bad "auto message [$($r.Out)]" }
$r = Run-Auto 'Resume' '' 'Debian'
if ((Entry) -ceq (Want-Cmd 'C:\a\wsl-setup.bat' 'Debian')) { Ok } else { Bad "resume default entry [$(Entry)]" }
$r = Run-Auto 'Auto' ' /user dev & calc' 'Debian'
if ($r.Code -eq 1 -and $null -eq (Entry) -and ($r.Out + $r.Err).Contains('characters Windows would change')) { Ok } else { Bad "bad extra args: exit $($r.Code), entry [$(Entry)]" }
$r = Run-Auto 'Auto' ' /user dev;calc' 'Debian'
if ($r.Code -eq 1 -and $null -eq (Entry)) { Ok } else { Bad "semicolon extra args accepted" }
$r = Run-Auto 'Auto' (' /user ' + ('a' * 300)) 'Debian'
if ($r.Code -eq 1 -and ($r.Out + $r.Err).Contains('too long')) { Ok } else { Bad "too-long extra args: exit $($r.Code)" }

if ($onWindows) {
    Write-Host '=== RESUME: real registry (test key, then the real RunOnce key) ==='
    $key = 'HKCU:\Software\wsl-setup-tests\RunOnce'
    $bat = 'C:\x\wsl-setup-main (1) & co!\wsl-setup.bat'
    try {
        $r = Run-Res Restart $bat 'Debian' -NoStore -extra @('-RunOnceKey', $key)
        $v = (Get-ItemProperty -LiteralPath $key -Name WslSetupResume -ErrorAction SilentlyContinue).WslSetupResume
        if ($r.Code -eq 0 -and $v -ceq (Want-Cmd $bat 'Debian')) { Ok } else { Bad "test key: exit $($r.Code), value [$v]" }
        $kind = (Get-Item -LiteralPath $key).GetValueKind('WslSetupResume')
        if ([string]$kind -eq 'String') { Ok } else { Bad "value kind $kind, want String (REG_SZ)" }
        $r = Run-Res Show '' '' -NoStore -extra @('-RunOnceKey', $key)
        if ($r.Out.Trim() -ceq (Want-Cmd $bat 'Debian')) { Ok } else { Bad "Show from registry: [$($r.Out)]" }
        $r = Run-Res Restart $bat 'Debian' 5 -NoStore -extra @('-RunOnceKey', $key)
        $v = (Get-ItemProperty -LiteralPath $key -Name WslSetupResume -ErrorAction SilentlyContinue).WslSetupResume
        if ($r.Code -eq 1 -and $null -eq $v) { Ok } else { Bad "registry: failed shutdown left [$v]" }
    } finally { Remove-Item -LiteralPath 'HKCU:\Software\wsl-setup-tests' -Recurse -Force -ErrorAction SilentlyContinue }

    # The default key - what Windows really runs at sign-in. Removed at once.
    $real = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
    try {
        $r = Run-Res Restart $bat 'Debian' -NoStore
        $v = (Get-ItemProperty -LiteralPath $real -Name WslSetupResume -ErrorAction SilentlyContinue).WslSetupResume
        if ($r.Code -eq 0 -and $v -ceq (Want-Cmd $bat 'Debian')) { Ok } else { Bad "RunOnce: exit $($r.Code), value [$v]" }
        $r = Run-Res Clear '' '' -NoStore
        $v = (Get-ItemProperty -LiteralPath $real -Name WslSetupResume -ErrorAction SilentlyContinue).WslSetupResume
        if ($null -eq $v) { Ok } else { Bad "Clear left the RunOnce value [$v]" }
    } finally { Remove-ItemProperty -LiteralPath $real -Name WslSetupResume -ErrorAction SilentlyContinue }
}

Remove-TestDir
Write-Host "RESUME RESULTS: $script:pass passed, $script:fail failed"
exit ([int]($script:fail -ne 0))
