<#
selfcheck.ps1 - verify a distro that wsl-setup.bat has just set up.

Prints one line per check,  KIND|message  (KIND = PASS, WARN or FAIL), then a
last line  SELFCHECK|n passed, n warnings, n failed . wsl-setup.bat's /auto
mode runs this and fails the whole run if any check is FAIL.

Checks, in order:
  PASS  the distro answers as root
  PASS  the Linux account exists
  PASS  plain "wsl" logs in as that account (the default user)
  WARN  sudo asks for a password or not, as chosen (-Sudo); FAIL if there is
        no sudo at all
  WARN  systemd is running (Docker's service needs it: without -Tools yes, a
        distro that does not use systemd is fine and gets no line)
  FAIL  each requested dev tool starts: node, docker, gh
  WARN  the Docker daemon answers and can run hello-world (network/systemd)

Exit codes: 0 = no FAIL, 1 = at least one FAIL.

-WslExe / -RetrySec exist for the test harness (test/selfcheck.tests.ps1); wsl-setup.bat
uses the default. ASCII only: Windows PowerShell 5.1 reads this file.
#>
param(
    [Parameter(Mandatory)] [string]$Distro,
    [Parameter(Mandatory)] [string]$User,
    [ValidateSet('yes', 'no')] [string]$Tools = 'yes',
    [ValidateSet('nopasswd', 'password')] [string]$Sudo = 'nopasswd',
    [string]$WslExe = 'wsl.exe',
    [double]$RetrySec = 2
)
$ErrorActionPreference = 'Stop'

$script:passed = 0
$script:warned = 0
$script:failed = 0

function Show([string]$kind, [string]$message) {
    switch ($kind) {
        'PASS' { $script:passed++ }
        'WARN' { $script:warned++ }
        default { $script:failed++ }
    }
    Write-Output ($kind + '|' + $message)
}

# Run one wsl.exe command. Returns its exit code and output.
function Run([string[]]$Arguments) {
    # Windows PowerShell 5.1 turns redirected stderr of a program into an
    # error, which 'Stop' would make fatal - and bash -i always writes some.
    $ErrorActionPreference = 'Continue'
    $out = (& $WslExe @Arguments 2>$null | Out-String).Trim()
    return @{ Code = $LASTEXITCODE; Out = $out }
}

# Right after wsl --terminate the distro can briefly be "not found": retry.
for ($try = 1; $try -le 5; $try++) {
    $r = Run @('-d', $Distro, '-u', 'root', '--', 'true')
    if ($r.Code -eq 0) { break }
    if ($try -lt 5) { Start-Sleep -Milliseconds ([int]($RetrySec * 1000)) }
}
if ($r.Code -eq 0) { Show 'PASS' "$Distro answers" }
else {
    Show 'FAIL' "$Distro does not answer - wsl -d $Distro"
    # Nothing else can be checked; still print the summary line.
    Write-Output ("SELFCHECK|" + $script:passed + ' passed, ' + $script:warned + ' warnings, ' + $script:failed + ' failed')
    exit 1
}

$r = Run @('-d', $Distro, '-u', 'root', '--', 'id', '-u', $User)
if ($r.Code -eq 0) { Show 'PASS' "the account $User exists" }
else { Show 'FAIL' "the account $User does not exist" }

$r = Run @('-d', $Distro, '--', 'whoami')
if ($r.Code -eq 0 -and $r.Out -ceq $User) { Show 'PASS' "wsl opens as $User" }
else {
    $got = if ($r.Out) { $r.Out } else { 'nothing' }
    Show 'WARN' "wsl opens as $got, not $User (wsl --terminate $Distro, then try again)"
}

$r = Run @('-d', $Distro, '-u', $User, '--', 'sudo', '-n', 'true')
# 127 = the shell did not find it: setup-user.sh could not install sudo.
if ($r.Code -eq 127) { Show 'FAIL' 'sudo is not installed - check the internet connection, then set this distro up again' }
elseif ($Sudo -eq 'password') {
    if ($r.Code -ne 0) { Show 'PASS' 'sudo asks for the password, as chosen' }
    else { Show 'WARN' 'sudo does not ask for the password, although that was chosen' }
}
elseif ($r.Code -eq 0) { Show 'PASS' "passwordless sudo works for $User" }
else { Show 'WARN' "sudo asks for a password (safe, just less convenient)" }

# --wait: the distro has just started, so give systemd time to finish.
$r = Run @('-d', $Distro, '-u', 'root', '--', 'timeout', '60', 'systemctl', 'is-system-running', '--wait')
if ($r.Code -eq 0 -and $r.Out -ceq 'running') { Show 'PASS' 'systemd is running' }
elseif ($r.Out -ceq 'degraded') { Show 'WARN' 'systemd is running but degraded' }
elseif ($Tools -eq 'yes') { Show 'WARN' 'systemd is not running (Docker may need it)' }

if ($Tools -eq 'yes') {
    foreach ($t in @(
            @('node', 'node --version'),
            @('docker', 'docker --version'),
            @('gh', 'gh --version'))) {
        $name = $t[0]
        # -i: nvm adds node to .bashrc, which Ubuntu and Debian skip in a
        # shell that is not interactive.
        $r = Run @('-d', $Distro, '-u', $User, '--', 'bash', '-lic', $t[1])
        if ($r.Code -eq 0) { Show 'PASS' "$name answers" }
        else { Show 'FAIL' "$name is missing or does not start" }
    }
    # timeout: a stalled download must not hang an unattended run.
    $r = Run @('-d', $Distro, '-u', $User, '--', 'timeout', '180', 'docker', 'run', '--rm', 'hello-world')
    if ($r.Code -eq 0) { Show 'PASS' 'Docker can run a container' }
    else { Show 'WARN' 'Docker is installed but cannot run a container yet (network, or systemd not up)' }
}

Write-Output ("SELFCHECK|" + $script:passed + ' passed, ' + $script:warned + ' warnings, ' + $script:failed + ' failed')
if ($script:failed -gt 0) { exit 1 }
exit 0
