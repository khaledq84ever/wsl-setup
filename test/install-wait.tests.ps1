# install-wait.tests.ps1 - run the real install-distro.ps1 and wait-distro.ps1
# against fake wsl.exe scripts (see helpers.ps1). Runs on PowerShell 7 and on
# Windows PowerShell 5.1, which is what really runs the shipped scripts.
. (Join-Path $PSScriptRoot 'helpers.ps1')

$root = Join-Path $PSScriptRoot '..'
$install = Join-Path $root 'install-distro.ps1'
$wait = Join-Path $root 'wait-distro.ps1'
$tmp = New-TestDir 'instwait'

function Run([string]$script, [string[]]$a) {
    # Bypass: the -1 fake below is a .ps1, which a default Windows policy blocks.
    $out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $script @a 2>&1 | Out-String
    [pscustomobject]@{ Out = $out; Code = $LASTEXITCODE }
}

Write-Host '=== INSTALL-DISTRO ==='
# install-distro.ps1 keeps wsl.exe's output in two temp files while it runs;
# none may be left behind, on success or failure (checked after its tests).
function Get-InstallLogs { @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'wsl_setup_install_*' -ErrorAction SilentlyContinue | ForEach-Object Name) }
$logsBefore = Get-InstallLogs
$argsFile = "$tmp/install-args"
# Stands in for the registry: which distros are registered.
$lxss = "$tmp/lxss.txt"
$env:WSL_SETUP_LXSS_FILE = $lxss
Set-Content -Path $lxss -Value @('Other|2||default', 'ubuntu-24.04|2||', 'X|2||')
$ok = New-Fake 'wsl-ok' "echo `"`$*`" > '$argsFile'; for p in 10.0 55.5 100.0; do echo `"Downloading: `$p%`"; sleep 0.2; done; exit 0"
$r = Run $install @('-Distro', 'Ubuntu-24.04', '-Friendly', "Ubuntu 24.04 LTS (it's fine)", '-WslExe', $ok, '-PollMs', '50')
if ($r.Code -eq 0) { Ok } else { Bad "success case: exit $($r.Code) [$($r.Out)]" }
$got = (Get-Content -Raw $argsFile).Trim()
if ($got -ceq '--install -d Ubuntu-24.04 --no-launch --web-download') { Ok } else { Bad "wsl.exe got [$got]" }

# Failure, with the error written as UTF-16LE like an old wsl.exe would.
$errFile = "$tmp/err-utf16"
[IO.File]::WriteAllBytes($errFile, [Text.Encoding]::Unicode.GetBytes("There is no distribution with the supplied name.`r`nError code: Wsl/InstallDistro/WSL_E_DISTRO_NOT_FOUND`r`n"))
$bad = New-Fake 'wsl-bad' "cat '$errFile'; exit 5"
$r = Run $install @('-Distro', 'Nope', '-WslExe', $bad, '-PollMs', '50')
if ($r.Code -eq 5) { Ok } else { Bad "failure case: exit $($r.Code), want 5" }
if ($r.Out -match 'WSL_E_DISTRO_NOT_FOUND') { Ok } else { Bad "failure output not shown/decoded: [$($r.Out)]" }

# A temporary network error is tried again (3 tries in all), another error or
# a legacy launcher's failure is not.
$tries = "$tmp/tries"
function Test-Retry([string]$label, [string]$err, [int]$okAt, [int]$wantCode, [int]$wantTries) {
    Set-Content -Path $tries -Value ''
    $net = New-Fake 'wsl-net' "echo x >> '$tries'; if [ `$(grep -c x '$tries') -ge $okAt ]; then exit 0; fi; echo 'Error code: Wsl/InstallDistro/$err'; exit 7"
    $r = Run $install @('-Distro', 'X', '-WslExe', $net, '-PollMs', '50', '-RetrySec', '0.1')
    $n = @(Get-Content $tries | Where-Object { $_ -eq 'x' }).Count
    if ($r.Code -eq $wantCode -and $n -eq $wantTries) { Ok } else { Bad "retry, ${label}: exit $($r.Code) after $n tries, want $wantCode after $wantTries [$($r.Out)]" }
    if (($r.Out -match 'trying again') -eq ($wantTries -gt 1)) { Ok } else { Bad "retry, ${label}: message [$($r.Out)]" }
    if (($r.Out -match 'Error code:') -eq ($wantCode -ne 0)) { Ok } else { Bad "retry, ${label}: wsl.exe's text [$($r.Out)]" }
}
Test-Retry 'works at the 3rd try' 'HTTP_E_STATUS_SERVICE_UNAVAIL' 3 0 3
Test-Retry 'never works' 'WININET_E_CONNECTION_RESET' 9 7 3
Test-Retry 'hex code' '0x801901f8' 2 0 2
Test-Retry 'not a network error' 'WSL_E_DISTRO_NOT_FOUND' 9 7 1
Test-Retry 'not found on the server' 'HTTP_E_STATUS_NOT_FOUND' 9 7 1

# Exits before the first progress poll - must still report its real code.
$fast = New-Fake 'wsl-fast' 'exit 3'
$r = Run $install @('-Distro', 'X', '-WslExe', $fast, '-PollMs', '50')
if ($r.Code -eq 3) { Ok } else { Bad "fast-exit case: exit $($r.Code), want 3" }

# Silent at first: the first progress polls see an empty log. On Windows
# PowerShell 5.1 that once crashed the script (Get-Content -Raw -> $null).
$slow = New-Fake 'wsl-slow' 'sleep 1; echo "Downloading: 100.0%"; exit 0'
$r = Run $install @('-Distro', 'X', '-WslExe', $slow, '-PollMs', '50')
if ($r.Code -eq 0 -and $r.Out -notmatch 'Exception') { Ok } else { Bad "empty-log-at-first case: exit $($r.Code) [$($r.Out)]" }

$r = Run $install @('-Distro', 'X', '-WslExe', (Join-Path $tmp 'missing'))
if ($r.Code -eq 1) { Ok } else { Bad "missing wsl.exe: exit $($r.Code), want 1" }

# wsl.exe says success, but the distro is not registered: only the Windows
# features were turned on (first WSL install on a PC). Not a success, not a
# failure: 4 = restart first.
$features = New-Fake 'wsl-features' 'echo "The requested operation is successful. Changes will not be effective until the system is rebooted."; exit 0'
$noApps = "$tmp/no-apps"
foreach ($d in 'Debian', 'OracleLinux_9_5') {
    $r = Run $install @('-Distro', $d, '-WslExe', $features, '-PollMs', '50', '-AppsDir', $noApps)
    if ($r.Code -eq 4) { Ok } else { Bad "features only, ${d}: exit $($r.Code), want 4 [$($r.Out)]" }
}
$four = New-Fake 'wsl-four' 'echo "real error"; exit 4'
$r = Run $install @('-Distro', 'Debian', '-WslExe', $four, '-PollMs', '50')
if ($r.Code -eq 1 -and $r.Out -match 'real error') { Ok } else { Bad "wsl.exe's own 4: exit $($r.Code), want 1 [$($r.Out)]" }

# Legacy distro: wsl.exe has installed the app package only, and its launcher
# must register the distro. The launcher has to be a real .exe on Windows.
$apps = "$tmp/apps"
$pkg = "$apps/3810OracleAmericaInc.OracleLinux9.5_dm28ctvqnhe9g"
New-Item -ItemType Directory $pkg | Out-Null
$legacy = @('-Distro', 'OracleLinux_9_5', '-WslExe', $features, '-PollMs', '50', '-AppsDir', $apps)
$r = Run $install $legacy
if ($r.Code -eq 1 -and $r.Out -match 'launcher was not found') { Ok } else { Bad "legacy, no launcher: exit $($r.Code) [$($r.Out)]" }
$env:LAUNCH_ARGS = "$tmp/launch-args"
if ($onWindows) {
    Add-Type -OutputType ConsoleApplication -OutputAssembly ($pkg + '/oraclelinux95.exe') -TypeDefinition @'
using System; using System.IO;
class P { static int Main(string[] a) {
    File.WriteAllText(Environment.GetEnvironmentVariable("LAUNCH_ARGS"), string.Join(" ", a));
    string n = Environment.GetEnvironmentVariable("LAUNCH_REGISTERS");
    if (n != null) File.AppendAllText(Environment.GetEnvironmentVariable("WSL_SETUP_LXSS_FILE"), n + "|2||\n");
    Console.WriteLine("launcher says hello");
    return int.Parse(Environment.GetEnvironmentVariable("LAUNCH_RC") ?? "0");
} }
'@
} else {
    Set-Content -Path "$pkg/oraclelinux95.exe" -Value "#!/bin/sh`nprintf '%s' `"`$*`" > `"`$LAUNCH_ARGS`"`n[ -z `"`$LAUNCH_REGISTERS`" ] || printf '%s|2||\n' `"`$LAUNCH_REGISTERS`" >> `"`$WSL_SETUP_LXSS_FILE`"`necho launcher says hello`nexit `${LAUNCH_RC:-0}"
    chmod +x "$pkg/oraclelinux95.exe"
}
$r = Run $install $legacy
if ($r.Code -eq 1 -and $r.Out -match 'is not registered') { Ok } else { Bad "legacy, launcher registers nothing: exit $($r.Code) [$($r.Out)]" }
$env:LAUNCH_RC = '7'
$r = Run $install $legacy
if ($r.Code -eq 7 -and $r.Out -match 'launcher says hello') { Ok } else { Bad "legacy, launcher fails: exit $($r.Code) [$($r.Out)]" }
$env:LAUNCH_RC = '0'; $env:LAUNCH_REGISTERS = 'OracleLinux_9_5'
$r = Run $install $legacy
if ($r.Code -eq 0) { Ok } else { Bad "legacy: exit $($r.Code), want 0 [$($r.Out)]" }
if ((Get-Content -Raw "$tmp/launch-args").Trim() -ceq 'install --root') { Ok } else { Bad "launcher got [$(Get-Content -Raw "$tmp/launch-args")]" }
Remove-Item "$tmp/launch-args"
$r = Run $install $legacy
if ($r.Code -eq 0 -and -not (Test-Path "$tmp/launch-args")) { Ok } else { Bad "legacy, already registered: exit $($r.Code), or the launcher ran again" }
Remove-Item Env:WSL_SETUP_LXSS_FILE, Env:LAUNCH_ARGS, Env:LAUNCH_RC, Env:LAUNCH_REGISTERS

$left = @(Get-InstallLogs | Where-Object { $logsBefore -notcontains $_ })
if ($left.Count -eq 0) { Ok } else { Bad "install-distro.ps1 left log files behind: $($left -join ', ')" }

Write-Host '=== WAIT-DISTRO ==='
$count = "$tmp/count"
$waitArgs = "$tmp/wait-args"
$third = New-Fake 'wsl-third' "echo `"`$*`" > '$waitArgs'; n=`$(cat '$count' 2>/dev/null || echo 0); n=`$((n+1)); echo `$n > '$count'; [ `$n -ge 3 ]"
$r = Run $wait @('-Distro', 'Debian', '-WslExe', $third, '-IntervalSec', '0.1', '-RebootKeys', (Join-Path $tmp 'no-such-key'))
if ($r.Code -eq 0) { Ok } else { Bad "ready on 3rd try: exit $($r.Code)" }
if ((Get-Content $count).Trim() -eq '3') { Ok } else { Bad "expected 3 attempts, got $(Get-Content $count)" }
if ((Get-Content -Raw $waitArgs).Trim() -ceq '-d Debian -u root -- true') { Ok } else { Bad "wait args [$(Get-Content -Raw $waitArgs)]" }

$never = New-Fake 'wsl-never' 'exit 1'
$sw = [Diagnostics.Stopwatch]::StartNew()
$r = Run $wait @('-Distro', 'Debian', '-WslExe', $never, '-TimeoutSec', '1', '-IntervalSec', '0.2', '-RebootKeys', (Join-Path $tmp 'no-such-key'))
$sw.Stop()
if ($r.Code -eq 1 -and $sw.Elapsed.TotalSeconds -lt 15) { Ok } else { Bad "timeout: exit $($r.Code) after $([int]$sw.Elapsed.TotalSeconds)s" }

$key = Join-Path $tmp 'reboot-pending'; New-Item -ItemType File $key | Out-Null
# -TimeoutSec so that a lost restart check fails here in seconds, not after
# the default five minutes.
$r = Run $wait @('-Distro', 'Debian', '-WslExe', $never, '-TimeoutSec', '2', '-IntervalSec', '0.1', '-RebootKeys', $key)
if ($r.Code -eq 2) { Ok } else { Bad "reboot pending: exit $($r.Code), want 2" }

# wsl.exe exits with -1 for its own errors (distro not found, service
# failure). Only Windows has negative exit codes, a .cmd can
# return one: -1 is a failed probe, never "ready".
if ($onWindows) {
$minus1 = Join-Path $tmp 'wsl-minus1.cmd'
Set-Content -LiteralPath $minus1 -Value '@exit /b -1'
$r = Run $wait @('-Distro', 'Debian', '-WslExe', $minus1, '-TimeoutSec', '1', '-IntervalSec', '0.2', '-RebootKeys', (Join-Path $tmp 'no-such-key'))
if ($r.Code -eq 1) { Ok } else { Bad "probe exits -1: exit $($r.Code), want 1 (not ready)" }
}

# WSL itself hangs: give up in time, and still see a pending restart.
$hangs = New-Fake 'wsl-hangs' 'exec sleep 40'
foreach ($c in @(@('hang', (Join-Path $tmp 'no-such-key'), 1), @('hang, restart pending', $key, 2))) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # Not Run: its pipe stays open until the fake's leftover sleep ends.
    $r = Invoke-Script $wait @('-Distro', 'Debian', '-WslExe', $hangs, '-TimeoutSec', '2', '-IntervalSec', '0.2', '-RebootKeys', $c[1])
    if ($r.Code -eq $c[2] -and $sw.Elapsed.TotalSeconds -lt 20) { Ok } else { Bad "$($c[0]): exit $($r.Code) after $([int]$sw.Elapsed.TotalSeconds)s, want $($c[2])" }
}

# A distro that answers is ready, whatever Windows says about a restart: the
# pending-restart key (set by any unrelated Windows update) must only be
# consulted after a failed probe.
$ready = New-Fake 'wsl-ready' 'exit 0'
$r = Run $wait @('-Distro', 'Debian', '-WslExe', $ready, '-IntervalSec', '0.1', '-RebootKeys', $key)
if ($r.Code -eq 0) { Ok } else { Bad "ready distro with a restart pending: exit $($r.Code), want 0" }

Remove-TestDir
Write-Host "INSTALL-WAIT RESULTS: $script:pass passed, $script:fail failed"
exit ([int]($script:fail -ne 0))
