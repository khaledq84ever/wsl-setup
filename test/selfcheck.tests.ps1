# selfcheck.tests.ps1 - run the real selfcheck.ps1 against a fake wsl.exe on
# PowerShell 7 and Windows PowerShell 5.1. One knob (FAIL_MATCH) makes any
# command containing that text fail, so every branch can be reached.
. (Join-Path $PSScriptRoot 'helpers.ps1')

$sc = Join-Path (Join-Path $PSScriptRoot '..') 'selfcheck.ps1'
$tmp = New-TestDir 'selfcheck'

# shellcheck disable=SC2016  # $FAIL_MATCH etc. belong to the fake, not to PS
$fakeBody = @'
all="$*"
echo "bash: no job control in this shell" >&2
if [ -n "$FAIL_MATCH" ]; then
  case "$all" in *"$FAIL_MATCH"*) exit "${FAIL_CODE:-1}";; esac
fi
case "$all" in
  *"whoami"*) printf '%s\n' "${WHOAMI_OUT:-dev}"; exit 0;;
  *"systemctl is-system-running"*) printf '%s\n' "${SYSTEMD_OUT:-running}"; exit 0;;
  *"bash -lc "*) exit 127;;   # .bashrc (nvm) is not read: nothing found
  *"bash -lic node"*) printf 'v20.11.0\n'; exit 0;;
  *"bash -lic docker"*) printf 'Docker version 27.0.1\n'; exit 0;;
  *"bash -lic gh"*) printf 'gh version 2.40.0\n'; exit 0;;
esac
exit 0
'@
$fake = New-Fake 'wsl' $fakeBody

function Test-Sc([string]$label, [string[]]$a, [int]$wantCode, [string[]]$want, [string[]]$unwanted) {
    $r = Invoke-Script $sc (@('-WslExe', $fake, '-RetrySec', '0') + $a)
    $out = $r.Out + $r.Err
    if ($r.Code -eq $wantCode) { Ok } else { Bad "${label}: exit $($r.Code), want $wantCode [$out]" }
    foreach ($w in $want) { if ($out.Contains($w)) { Ok } else { Bad "${label}: lacks [$w] [$out]" } }
    foreach ($u in $unwanted) { if (-not $out.Contains($u)) { Ok } else { Bad "${label}: has [$u] [$out]" } }
    if ($r.Err.Trim() -eq '') { Ok } else { Bad "${label}: stderr [$($r.Err)]" }
    if ($out -notmatch '[^\x00-\x7F]') { Ok } else { Bad "${label}: non-ASCII output" }
}
function Clear-Knobs { Remove-Item Env:FAIL_MATCH, Env:FAIL_CODE, Env:WHOAMI_OUT, Env:SYSTEMD_OUT -ErrorAction SilentlyContinue }
function With-Knobs([hashtable]$h) { Clear-Knobs; foreach ($k in $h.Keys) { Set-Item "Env:$k" $h[$k] } }

Write-Host '=== SELFCHECK: everything works ==='
Clear-Knobs
Test-Sc 'all good' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'yes') 0 @(
    'PASS|Dev answers',
    'PASS|the account dev exists',
    'PASS|wsl opens as dev',
    'PASS|passwordless sudo works for dev',
    'PASS|systemd is running',
    'PASS|node answers',
    'PASS|docker answers',
    'PASS|gh answers',
    'PASS|Docker can run a container',
    'SELFCHECK|9 passed, 0 warnings, 0 failed') @('[FAIL]', '[WARN]')

Write-Host '=== SELFCHECK: /tools no skips the dev tools ==='
Test-Sc 'tools no' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 0 @(
    'SELFCHECK|5 passed, 0 warnings, 0 failed') @('node answers', 'docker answers', 'gh answers', 'Docker can run')

Write-Host '=== SELFCHECK: the distro does not answer -> one FAIL, stop ==='
With-Knobs @{ FAIL_MATCH = '-- true' }
Test-Sc 'no answer' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'yes') 1 @(
    'FAIL|Dev does not answer - wsl -d Dev',
    'SELFCHECK|0 passed, 0 warnings, 1 failed') @('the account dev exists', 'node answers')
Clear-Knobs

Write-Host '=== SELFCHECK: the account is missing -> FAIL ==='
With-Knobs @{ FAIL_MATCH = 'id -u' }
Test-Sc 'no account' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 1 @(
    'FAIL|the account dev does not exist') @('PASS|the account dev exists')
Clear-Knobs

Write-Host '=== SELFCHECK: a dev tool is missing -> FAIL ==='
With-Knobs @{ FAIL_MATCH = 'node --version' }
Test-Sc 'no node' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'yes') 1 @(
    'FAIL|node is missing or does not start') @('PASS|node answers', 'FAIL|gh')
Clear-Knobs

Write-Host '=== SELFCHECK: sudo and the default user are warnings, not failures ==='
With-Knobs @{ FAIL_MATCH = 'sudo -n' }
Test-Sc 'sudo needs a password' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 0 @(
    'WARN|sudo asks for a password') @('FAIL|')

Test-Sc 'sudo asks, as chosen' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no', '-Sudo', 'password') 0 @(
    'PASS|sudo asks for the password, as chosen', '5 passed, 0 warnings') @('WARN|')
Clear-Knobs
foreach ($m in 'password', 'nopasswd') {
    With-Knobs @{ FAIL_MATCH = 'sudo -n'; FAIL_CODE = '127' }
    Test-Sc "no sudo at all, $m" @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no', '-Sudo', $m) 1 @(
        'FAIL|sudo is not installed') @('PASS|sudo', 'WARN|')
    Clear-Knobs
}
Test-Sc 'sudo does not ask although chosen' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no', '-Sudo', 'password') 0 @(
    'WARN|sudo does not ask for the password') @('FAIL|')

With-Knobs @{ WHOAMI_OUT = 'root' }
Test-Sc 'default user differs' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 0 @(
    'WARN|wsl opens as root, not dev') @('PASS|wsl opens as dev')

With-Knobs @{ SYSTEMD_OUT = 'offline' }
Test-Sc 'systemd offline' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'yes') 0 @(
    'WARN|systemd is not running') @('PASS|systemd is running')
Test-Sc 'systemd offline, no Docker asked for' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 0 @(
    'SELFCHECK|4 passed, 0 warnings, 0 failed') @('systemd')

With-Knobs @{ SYSTEMD_OUT = 'degraded' }
Test-Sc 'systemd degraded' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'no') 0 @(
    'WARN|systemd is running but degraded')
Clear-Knobs

Write-Host '=== SELFCHECK: Docker installed but cannot run -> WARN ==='
With-Knobs @{ FAIL_MATCH = 'timeout 180 docker run' }
Test-Sc 'docker cannot run' @('-Distro', 'Dev', '-User', 'dev', '-Tools', 'yes') 0 @(
    'PASS|docker answers',
    'WARN|Docker is installed but cannot run a container yet') @('[FAIL]')
Clear-Knobs

Remove-TestDir
Write-Host "SELFCHECK RESULTS: $script:pass passed, $script:fail failed"
exit ([int]($script:fail -ne 0))
