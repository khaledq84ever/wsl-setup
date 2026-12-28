#!/usr/bin/env python3
"""mutate.py - mutation run for the helper scripts wsl-setup.bat ships: the
eight PowerShell helpers and the two shell scripts that run inside the distro.

For each helper it plants one deliberate bug at a time (wrong exit code,
inverted check, a dropped argument, a removed safety step ...), runs that
helper's unit tests and reports whether they noticed. The file is restored
afterwards, also on Ctrl-C. Exit code 1 if a mutant survives - that is a gap
in the tests, not in the helper.

  python3 test/mutation/mutate.py                 all helpers
  python3 test/mutation/mutate.py wait install    only these (wait, install, list, status,
                                                  diag, preflight, resume, selfcheck, user, devtools)

  python3 test/mutation/mutate.py --check         only check that every mutant still fits its
                                                  script (instant; part of test/run-tests.sh)

PWSH=... picks the PowerShell (default pwsh); PWSH=powershell runs it on
Windows PowerShell 5.1, as the CI "mutation" job does. Mutants marked PS51
only show on 5.1 (they undo a 5.1 workaround) and are skipped elsewhere;
mutants marked WIN need the Windows registry and are skipped off Windows.

The shell scripts (user, devtools) are tested by test/run-tests.sh, run here
with ITER=2 and without its PowerShell and end-to-end parts. Only
enable_systemd is mutated in setup-dev-tools.sh: the rest of that script
installs packages and is only run for real, by the real-WSL CI job.

The run itself is not part of test/run-tests.sh: it takes several minutes, because a mutant
that makes a helper wait forever is only caught by its tests hanging.
"""
import os, signal, subprocess, sys
HANG = int(os.environ.get("MUTATION_HANG_SEC", "90"))   # a run of the tests takes a few seconds
repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
pwsh = os.environ.get("PWSH", "pwsh")
PS51 = os.path.basename(pwsh).lower().replace(".exe", "") == "powershell"

PROBE = "    if (Test-Ready ([Math]::Max(1, $TimeoutSec - $elapsed) * 1000)) { Write-Progress -Activity done -Completed; exit 0 }\n"
REBOOT = ("    foreach ($k in $RebootKeys) {\n        if (Test-Path -LiteralPath $k -ErrorAction SilentlyContinue) {\n"
          "            Write-Progress -Activity done -Completed\n            exit 2\n        }\n    }\n")
WAIT = [
 ("A ready: exit 0 -> exit 1", "-Completed; exit 0 }", "-Completed; exit 1 }"),
 ("B restart pending: exit 2 -> exit 1", "            exit 2\n", "            exit 1\n"),
 ("C restart pending: exit 2 -> exit 0", "            exit 2\n", "            exit 0\n"),
 ("D gave up: exit 1 -> exit 0", "-Completed\nexit 1\n", "-Completed\nexit 0\n"),
 ("E gave up: exit 1 -> exit 2", "-Completed\nexit 1\n", "-Completed\nexit 2\n"),
 ("F probe result inverted (-eq 0 -> -ne 0)", "$p.ExitCode -eq 0", "$p.ExitCode -ne 0"),
 ("WIN: G negative probe result counts as ready (-eq 0 -> -le 0)", "$p.ExitCode -eq 0", "$p.ExitCode -le 0"),
 ("H restart check before the probe (ready distro + pending key -> 2)", PROBE + REBOOT, REBOOT + PROBE),
 ("I restart check removed", REBOOT, ""),
 ("J never gives up (timeout break removed)", "    if (((Get-Date) - $started).TotalSeconds -ge $TimeoutSec) { break }\n", ""),
 ("K gives up at once (-ge -> -lt)", ".TotalSeconds -ge $TimeoutSec", ".TotalSeconds -lt $TimeoutSec"),
 ("L a hanging wsl.exe is waited for", "$p.WaitForExit($Ms)", "$p.WaitForExit(-1)"),
]

INSTALL = [
 ("download never tried again", "\"Downloading $Friendly\" 2", "\"Downloading $Friendly\""),
 ("every error tried again", "$Retries -gt 0 -and $details -match $Transient", "$Retries -gt 0"),
 ("one try too many", "\"Downloading $Friendly\" 2", "\"Downloading $Friendly\" 3"),
 ("--web-download dropped", "'--no-launch', '--web-download')", "'--no-launch')"),
 ("--no-launch dropped", "'-d', $Distro, '--no-launch', ", "'-d', $Distro, "),
 ("missing distro reported as installed", "    } else {\n        $code = 4\n", "    } else {\n        $code = 0\n"),
 ("registration never checked", "return ($names -contains $Distro)", "return $true"),
 ("registration check case-sensitive", "$names -contains $Distro", "$names -ccontains $Distro"),
 ("wsl.exe's own 4 taken for a restart", "if ($code -eq 4) { $code = 1 }", ""),
 ("legacy launcher opened interactively", "@('install', '--root')", "@('install')"),
 ("legacy launcher not checked afterwards", "if ($code -eq 0 -and -not (Test-Registered)) {\n        Write-Host", "if ($false) {\n        Write-Host"),
 ("legacy failure hidden", "is not registered.\"\n        return 1\n    }\n    return $code", "is not registered.\"\n        return 1\n    }\n    return 0"),
 ("legacy without a package runs the launcher anyway", " -and (Test-Path -LiteralPath (Join-Path $AppsDir $Legacy[$Distro]))", ""),
 ("exit code replaced by 0", "exit $code\n", "exit 0\n"),
 ("failure details shown on success instead of failure", "if ($code -ne 0) {", "if ($code -eq 0) {"),
 ("UTF-16 log not cleaned of NULs", "return ([string]$text) -replace \"`0\", ''", "return ([string]$text)"),
 ("wsl.exe cannot be started: exit 1 -> exit 0", "$($_.Exception.Message)\"\n        return 1\n", "$($_.Exception.Message)\"\n        return 0\n"),
 ("log files left behind after a run", "Remove-Item -LiteralPath $outLog, $errLog -ErrorAction SilentlyContinue\nexit $code", "exit $code"),
 ("PS51: .Handle not touched (exit code lost)", "    $null = $proc.Handle\n", ""),
 # Three guards cover the same 5.1 quirk (Get-Content -Raw of an empty file
 # is $null); removing any one alone changes nothing, so all three go.
 ("PS51: empty log handled as $null (all three guards removed)", [
     ("    if ($null -eq $text) { return '' }\n", ""),
     ("return ([string]$text) -replace", "return $text -replace"),
     ("[regex]::Matches([string](Read-WslLog $outLog),", "[regex]::Matches((Read-WslLog $outLog),")], None),
]

LIST = [
 ("list never tried again", "$try -ge 3", "$try -ge 1"),
 ("list tried again after any error", " -or $text -notmatch $Transient", ""),
 ("one space is enough for a row (prose becomes distros)", "[A-Za-z0-9._-]*)\\s{2,}(\\S.*)$'", "[A-Za-z0-9._-]*)\\s{1,}(\\S.*)$'"),
 ("column header not skipped", "            if ($name -cnotmatch '[a-z]') { continue }   # the column header\n", ""),
 ("every all-caps name skipped, not just the header", "            $first = $false\n", ""),
 ("duplicates kept", "        if ($seen.ContainsKey($name)) { continue }\n", ""),
 ("cmd-special characters left in the friendly name", " -replace '[!^|%\"]', '').Trim()", ").Trim()"),
 ("empty friendly name not replaced by the name", "        if (-not $friendly) { $friendly = $name }\n", ""),
 ("fields swapped", "'{0}|{1}{2}' -f", "'{1}|{0}{2}' -f"),
 ("cannot run wsl.exe: exit 2 -> exit 0", "$($_.Exception.Message)\")\n            exit 2\n", "$($_.Exception.Message)\")\n            exit 0\n"),
 ("no rows: exit 1 -> exit 0", ".Trim())\n        exit 1\n", ".Trim())\n        exit 0\n"),
 ("rows printed: exit 0 -> exit 1", "$r.Friendly, $mark\n}\nexit 0\n", "$r.Friendly, $mark\n}\nexit 1\n"),
 ("what wsl.exe said is not shown when there are no rows", "    [Console]::Error.WriteLine(($text -replace \"`0\", '').Trim())\n", ""),
 ("stderr of wsl.exe dropped", " + \"`n\" + (ConvertFrom-WslBytes $err.ToArray())", ""),
 ("timeout 100x longer", "$p.WaitForExit($TimeoutSec * 1000)", "$p.WaitForExit($TimeoutSec * 100000)"),
 # The offline catalog and the installed marks also feed the one-click menu.
 ("fallback branch disabled", "if ($Fallback) {", "if ($false) {"),
 ("a cached catalog entry removed", "    'Ubuntu|Ubuntu',\n", ""),
 ("recommended distro not moved", "if ($best) {", "if ($false) {"),
 ("oldest Ubuntu recommended", "Sort-Object Name -Descending", "Sort-Object Name"),
 ("no Debian when there is no Ubuntu", "$_.Name -eq 'Debian'", "$_.Name -eq 'NoSuchDistro'"),
 ("installed lookup dropped", "if ($MarkInstalled) { $installed = @(Get-InstalledNames) }", "if ($false) { $installed = @(Get-InstalledNames) }"),
 ("installed match made case-sensitive", "$installed -contains $r.Name", "$installed -ccontains $r.Name"),
 ("every distro marked installed", "if ($installed.Count -gt 0 -and ($installed -contains $r.Name))", "if ($true)"),
]

STATUS = [
 ("version taken from the last line, not the first", "Select-Object -First 1)", "Select-Object -Last 1)"),
 ("a failed --version is still trusted", "    if ($p.ExitCode -ne 0) { return $null }\n", ""),
 ("store WSL: exit 0 -> exit 1", "'OK|WSL is installed - version ' + $ver\n        exit 0", "'OK|WSL is installed - version ' + $ver\n        exit 1"),
 ("built-in WSL: exit 0 -> exit 1", "built-in Windows version'\n    exit 0", "built-in Windows version'\n    exit 1"),
 ("feature on counts as installed even without wsl.exe", "if ($haveExe -and $state -eq 'Enabled') {", "if ($state -eq 'Enabled') {"),
 ("restart pending: exit 1 -> exit 0", "then run this tool again.'\n    exit 1", "then run this tool again.'\n    exit 0"),
 ("restart pending not recognised", "if ($state -eq 'EnablePending') {", "if ($state -eq 'NoSuchState') {"),
 ("missing wsl.exe not treated as not installed", "if (-not $haveExe -or $state -eq 'Disabled'", "if ($state -eq 'Disabled'"),
 ("feature Disabled not treated as not installed", "-or $state -eq 'Disabled' -or", "-or"),
 ("feature DisablePending not treated as not installed", " -or $state -eq 'DisablePending') {", ") {"),
 ("not installed: exit 1 -> exit 0", "Windows may need a restart.'\n    exit 1", "Windows may need a restart.'\n    exit 0"),
 ("unknown: exit 2 -> exit 0", "continuing anyway.'\nexit 2", "continuing anyway.'\nexit 0"),
 ("timeout 100x longer", "$p.WaitForExit($TimeoutSec * 1000)", "$p.WaitForExit($TimeoutSec * 100000)"),
]

USER = [
 ("user name not base64-decoded", "u=$(printf '%s' \"$USER_B64\" | base64 -d)", "u=$USER_B64"),
 ("password not base64-decoded", "p=$(printf '%s' \"$PASS_B64\" | base64 -d)", "p=$PASS_B64"),
 ("account never created", "    useradd -m -s /bin/bash \"$u\"\n", "    :\n"),
 ("account created even if it exists", "        exit 1\n    fi\nelse\n", "        exit 1\n    fi\nfi\nif true; then\n"),
 ("system accounts accepted", "-lt 1000 ]", "-lt 0 ]"),
 ("uid 999 accepted", "-lt 1000 ]", "-lt 999 ]"),
 ("uid 1000 refused", "-lt 1000 ]", "-le 1000 ]"),
 ("nobody accepted", " || [ \"$uid\" -eq 65534 ]", ""),
 ("no home directory (-m dropped)", "useradd -m -s /bin/bash", "useradd -s /bin/bash"),
 ("login shell not bash", "useradd -m -s /bin/bash", "useradd -m -s /bin/sh"),
 ("password set to the user name", "printf '%s:%s\\n' \"$u\" \"$p\" | chpasswd", "printf '%s:%s\\n' \"$u\" \"$u\" | chpasswd"),
 ("password never set", "printf '%s:%s\\n' \"$u\" \"$p\" | chpasswd\n", ""),
 ("not added to the sudo group", "usermod -aG sudo \"$u\" 2>/dev/null || usermod", "usermod"),
 ("no wheel fallback", "|| usermod -aG wheel \"$u\" 2>/dev/null || true", "|| true"),
 ("a missing admin group aborts the script", "usermod -aG wheel \"$u\" 2>/dev/null || true", "usermod -aG wheel \"$u\" 2>/dev/null"),
 ("sudoers.d not created", "mkdir -p \"$SUDOERS_DIR\"\n", ""),
 ("sudo still asks for a password", "ALL=(ALL) NOPASSWD:ALL\\n'", "ALL=(ALL) ALL\\n'"),
 ("password mode ignored", "= password ]; then", "= never ]; then"),
 ("openSUSE: root's password asked for", "!targetpw", "targetpw"),
 ("sudoers file world-readable", "chmod 0440", "chmod 0644"),
 ("sudo not installed with apt-get", "DEBIAN_FRONTEND=noninteractive apt-get install -y sudo; }", "true; }"),
 ("sudo not installed with dnf", "dnf install -y sudo ||", "true ||"),
 ("sudo not installed with pacman", "pacman -Syu --noconfirm --needed sudo ||", "true ||"),
 ("sudo not installed with zypper", "zypper --non-interactive install sudo ||", "true ||"),
 ("a failed sudo install aborts account creation", "|| echo \"WARN: could not install sudo via dnf\" >&2", ""),
 ("no package manager aborts account creation", "        echo \"WARN: no known package manager found - install sudo manually\" >&2\n", "        exit 1\n"),
 ("indented [user] section not recognised", "grep -Eq '^[[:space:]]*\\[user\\]'", "grep -q '^\\[user\\]'"),
 ("spaced default = not recognised", "grep -Eq '^[[:space:]]*default[[:space:]]*='", "grep -q '^default='"),
 ("existing default not replaced", "sed -i -E \"s/^[[:space:]]*default[[:space:]]*=.*/default=$u/\"", "sed -i -E \"s/^nothing$/default=$u/\""),
 ("default not added under an existing [user]", "sed -i -E \"/^[[:space:]]*\\[user\\]/a default=$u\"", "sed -i -E \"/^nothing$/a default=$u\""),
 ("existing wsl.conf overwritten", "printf '\\n[user]\\ndefault=%s\\n' \"$u\" >> \"$CONF_FILE\"", "printf '\\n[user]\\ndefault=%s\\n' \"$u\" > \"$CONF_FILE\""),
 ("[user] glued onto an unterminated last line", "printf '\\n[user]\\ndefault=%s\\n' \"$u\" >>", "printf '[user]\\ndefault=%s\\n' \"$u\" >>"),
 ("no wsl.conf written on a fresh distro", "    printf '[user]\\ndefault=%s\\n' \"$u\" > \"$CONF_FILE\"\n", "    :\n"),
]

DEVTOOLS = [
 ("already enabled: return 1 -> 0", "*true[[:space:]]*$' \"$conf\"; then\n        return 1", "*true[[:space:]]*$' \"$conf\"; then\n        return 0"),
 ("changed: return 0 -> 1", "    fi\n    return 0\n}", "    fi\n    return 1\n}"),
 ("any systemd= line counts as enabled", "systemd[[:space:]]*=[[:space:]]*true[[:space:]]*$' \"$conf\"; then", "systemd[[:space:]]*=' \"$conf\"; then"),
 ("systemd=false not flipped", "s/^[[:space:]]*systemd[[:space:]]*=.*/systemd=true/'", "s/^[[:space:]]*systemd[[:space:]]*=.*/systemd=false/'"),
 ("existing systemd= line ignored (second one added)", "if [ -f \"$conf\" ] && grep -Eq '^[[:space:]]*systemd[[:space:]]*=' \"$conf\"; then", "if false; then"),
 ("existing [boot] ignored (second one added)", "elif [ -f \"$conf\" ] && grep -Eq '^[[:space:]]*\\[boot\\]' \"$conf\"; then", "elif false; then"),
 ("[boot] glued onto an unterminated last line", "nl=$'\\n'", "nl=''"),
 ("wsl.conf overwritten instead of appended", "| $SUDO tee -a \"$conf\" >/dev/null", "| $SUDO tee \"$conf\" >/dev/null"),
 ("nvm installer run without the checksum", "elif ! sha256_ok \"$tmp\" \"$NVM_SHA256\"; then", "elif false; then"),
 ("failed nvm download ignored", "    if ! fetch \"https://raw.githubusercontent.com", "    if fetch \"https://raw.githubusercontent.com"),
 ("Docker repository not checked for this release", "if [ \"$code\" = 200 ]; then", "if true; then"),
 ("no answer treated as no repository", "elif [ \"$code\" != 404 ]; then", "elif false; then"),
 ("missing Docker key ignored", "Docker's signing key.\" >&2\n            return 1", "Docker's signing key.\" >&2"),
]

DIAG = [
 ("password (base64) not removed from the text", "foreach ($s in $secrets) { if ($s) { $text = $text.Replace($s, '[removed]') } }\n", ""),
 ("plain password not removed from the text", "        if ($plain.Length -ge 4) { $secrets += $plain }\n", ""),
 ("PASS_B64/USER_B64 left in the environment of wsl.exe", "Remove-Item Env:PASS_B64, Env:USER_B64 -ErrorAction SilentlyContinue\n", ""),
 ("credentials left in WSLENV", "if ($env:WSLENV) {\n    $keep", "if ($false) {\n    $keep"),
 ("the rest of WSLENV dropped too", "if ($keep.Count) { $env:WSLENV = $keep -join ':' }", "if ($false) { }"),
 ("no temp-folder fallback", "foreach ($dir in @($OutDir, [IO.Path]::GetTempPath())) {", "foreach ($dir in @($OutDir)) {"),
 ("not saved: exit 1 -> exit 0", "anywhere. Copy the folder to C:\\ and try again.'\n    exit 1", "anywhere. Copy the folder to C:\\ and try again.'\n    exit 0"),
 ("saved: exit 0 -> exit 1", "catch { }\n}\nexit 0\n", "catch { }\n}\nexit 1\n"),
 ("no timeout on wsl.exe", "if (-not $p.WaitForExit($Seconds * 1000)) {", "if (-not $p.WaitForExit(-1)) {"),
 ("stderr of wsl.exe dropped", ' + "`n" + (ConvertFrom-WslBytes $err.ToArray())', ""),
 ("UTF-16 output not decoded", [
     ("        return [Text.Encoding]::Unicode.GetString($Bytes)\n    }\n    return [Text.Encoding]::UTF8", "        return [Text.Encoding]::UTF8.GetString($Bytes)\n    }\n    return [Text.Encoding]::UTF8"),
     (".ToArray())) -replace \"`0\", ''", ".ToArray()))")], None),
 ("exit code of wsl.exe not shown", "(exit code $($p.ExitCode))", "(exit code 0)"),
 ("default distro start not tried", "    Add (Invoke-Wsl '-- true' ($TimeoutSec * 2))\n", ""),
 ("restart-pending check inverted", "Where-Object { $_ -and (Test-Path", "Where-Object { $_ -and -not (Test-Path"),
 ("restart-pending keys not listed", '    Add (@($pending | ForEach-Object { "  $_" }))\n', ""),
 ("firmware advice shown although a hypervisor runs", "} elseif ((YesNo $fw) -eq 'no') {", "}\nif ((YesNo $fw) -eq 'no') {"),
 ("firmware advice never shown", "} elseif ((YesNo $fw) -eq 'no') {", "} elseif ((YesNo $fw) -eq 'never') {"),
 ("feature state not reported", "('Virtual Machine Platform: ' + (Get-Feature $VmpFeature 'VirtualMachinePlatform'))", "('Virtual Machine Platform: ' + 'unknown')"),
 ("WIN: distro install path written to the report", "$extra = if ($info.Count)", "$info += [string]$s.GetValue('BasePath'); $extra = if ($info.Count)"),
 ("WIN: default distro not marked", "if ($def -and $s.PSChildName -eq $def)", "if ($def -and $s.PSChildName -ne $def)"),
]

PREFLIGHT = [
 ("a running hypervisor no longer overrides the firmware flag", "if ($hv -ne 'True' -and $fw -eq 'False') {", "if ($fw -eq 'False') {"),
 ("an unreadable firmware flag counts as off", "if ($hv -ne 'True' -and $fw -eq 'False') {", "if ($hv -ne 'True' -and $fw -ne 'True') {"),
 ("virtualization off is no warning", "    $warn = $true\n    Say '[WARN]' Yellow @(\n        'Virtualization", "    Say '[WARN]' Yellow @(\n        'Virtualization"),
 ("restart due not recognised", "if ($vmp -eq 'EnablePending') {", "if ($vmp -eq 'NoSuchState') {"),
 ("DisablePending not treated as off", " -or $vmp -eq 'DisablePending') {", ") {"),
 ("VMP off not explained", "} elseif ($vmp -eq 'Disabled' -or", "} elseif ($vmp -eq 'NoSuchState' -or"),
 ("warning exits 1 (looks like a script failure)", "if ($warn) { exit 3 }", "if ($warn) { exit 1 }"),
 ("warning exits 0", "if ($warn) { exit 3 }", "if ($warn) { exit 0 }"),
 ("no warning still exits 3", "{ exit 5 }\nexit 0", "{ exit 5 }\nexit 3"),
 ("VMP off not reported to the .bat", "{ exit 5 }", "{ exit 0 }"),
 ("features first although virtualization is off", "if ($warn) { exit 3 }\nif ($vmp -eq 'Disabled') { exit 5 }", "if ($vmp -eq 'Disabled') { exit 5 }\nif ($warn) { exit 3 }"),
 ("env hook for the firmware flag ignored", "[string]$FirmwareVirt = $env:WSL_SETUP_PREFLIGHT_FW", "[string]$FirmwareVirt = ''"),
 ("env hook for VMP ignored", "[string]$VmpFeature = $env:WSL_SETUP_PREFLIGHT_VMP,", "[string]$VmpFeature = '',"),
 ("first line of each message dropped", "    Write-Host (' ' + $lines[0])\n", "    Write-Host ''\n"),
 ("rest of each message dropped", "@($lines | Select-Object -Skip 1)", "@($lines | Select-Object -Skip 99)"),
 ("header dropped", "Write-Host 'Checking that this PC can run WSL 2 ...'\n", ""),
 ("restart due exits 3 (no restart offered)", "if ($restartDue) { exit 4 }", "if ($restartDue) { exit 3 }"),
 ("restart due never set", "    $restartDue = $true\n", ""),
 ("restart due checked after the plain warning", "if ($restartDue) { exit 4 }\nif ($warn) { exit 3 }", "if ($warn) { exit 3 }\nif ($restartDue) { exit 4 }"),
]

RESUME = [
 ("distro name not checked", "if ($Distro -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {", "if ($false) {"),
 ("distro name check not anchored", "'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'", "'[A-Za-z0-9][A-Za-z0-9._-]{0,63}'"),
 ("distro name check case-insensitive dash rule loosened", "'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'", "'^[A-Za-z0-9._-]{1,64}$'"),
 ("other account never mentioned", "$ThisUser -ne $SignedInUser", "$false"),
 ("same account warned about", "$ThisUser -ne $SignedInUser", "$true"),
 ("% in path allowed", " -or $BatPath.Contains('%')", ""),
 ("relative path allowed", " -or -not ($BatPath -match '^[A-Za-z]:\\\\|^\\\\\\\\')", ""),
 ("no 260-character limit", "if ($cmd.Length -gt 260) {", "if ($false) {"),
 ("limit off by one", "if ($cmd.Length -gt 260) {", "if ($cmd.Length -ge 260) {"),
 ("outer quotes for cmd /c dropped", "+ '\" /c \"\"' + $BatPath", "+ '\" /c \"' + $BatPath"),
 ("verb dropped from the entry", "$verb + $Distro + $ExtraArgs", "$Distro + $ExtraArgs"),
 ("entry not removed when the restart fails", "if (-not $started) {\n    try { Remove-Entry } catch { }\n", "if (-not $started) {\n"),
 ("failed restart exits 0", "'yourself, then run this tool again and pick the same distro.')\n    exit 1", "'yourself, then run this tool again and pick the same distro.')\n    exit 0"),
 ("shutdown exit code ignored", "$started = ($LASTEXITCODE -eq 0)", "$started = $true"),
 ("restart delay not passed", "/r /t $DelaySec /c", "/r /c"),
 ("refusal exits 0", "                               'tool again and pick the same distro.'))\n    exit 1", "                               'tool again and pick the same distro.'))\n    exit 0"),
 ("Clear does nothing", "if ($Action -eq 'Clear') {\n    try { Remove-Entry } catch { }", "if ($Action -eq 'Clear') {"),
 ("WIN: Clear leaves the registry entry", "    Remove-ItemProperty -LiteralPath $RunOnceKey -Name $ValueName -ErrorAction SilentlyContinue\n", "\n"),
 ("env hook for the store file ignored", "[string]$StoreFile = $env:WSL_SETUP_RUNONCE_FILE,", "[string]$StoreFile = '',"),
 ("WIN: value written as ExpandString", "-PropertyType String -Force", "-PropertyType ExpandString -Force"),
 ("WIN: entry written to the wrong key", "        'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\RunOnce' }),", "        'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run' }),"),
 ("OK message dropped", "Say '[OK]' Green @(", "$null = @("),
 ("WIN: Auto mode writes /resume", "$verb = if ($Mode -eq 'Auto') { '/auto ' } else { '/resume ' }", "$verb = '/resume '"),
 ("extra args dropped from the entry", "$Distro + $ExtraArgs + '\"'", "$Distro + '\"'"),
 ("extra args not validated", "if ($ExtraArgs -and $ExtraArgs -notmatch '^( [A-Za-z0-9_./-]+)*$') {", "if ($false) {"),
]

SELFCHECK = [
 ("distro answer not checked", "if ($r.Code -eq 0) { Show 'PASS' \"$Distro answers\" }", "if ($true) { Show 'PASS' \"$Distro answers\" }"),
 ("account check not a failure", "else { Show 'FAIL' \"the account $User does not exist\" }", "else { Show 'WARN' \"the account $User does not exist\" }"),
 ("node looked up in a non-interactive shell", "'bash', '-lic'", "'bash', '-lc'"),
 ("PS51: stderr of a check is fatal", "    $ErrorActionPreference = 'Continue'\n", ""),
 ("default user not compared", "if ($r.Code -eq 0 -and $r.Out -ceq $User) {", "if ($r.Code -eq 0) {"),
 ("password mode not checked", "elseif ($Sudo -eq 'password') {", "elseif ($false) {"),
 ("missing sudo taken for a password prompt", "if ($r.Code -eq 127) {", "if ($false) {"),
 ("sudo failure is a failure", "else { Show 'WARN' \"sudo asks for a password", "else { Show 'FAIL' \"sudo asks for a password"),
 ("no systemd warned about without Docker", "elseif ($Tools -eq 'yes') { Show 'WARN' 'systemd is not", "else { Show 'WARN' 'systemd is not"),
 ("systemd running not recognised", "$r.Out -ceq 'running'", "$r.Out -ceq 'no-such-state'"),
 ("degraded ignored", "elseif ($r.Out -ceq 'degraded') {", "elseif ($false) {"),
 ("/tools no still checks tools", "\nif ($Tools -eq 'yes') {", "\nif ($true) {"),
 ("missing tool is only a warning", "else { Show 'FAIL' \"$name is missing or does not start\" }", "else { Show 'WARN' \"$name is missing or does not start\" }"),
 ("docker run failure is a failure", "else { Show 'WARN' 'Docker is installed", "else { Show 'FAIL' 'Docker is installed"),
 ("warnings counted as failures", "        'WARN' { $script:warned++ }", "        'WARN' { $script:failed++ }"),
 ("failures counted as passes", "        default { $script:failed++ }", "        default { $script:passed++ }"),
 ("summary hides failures", "+ $script:warned + ' warnings, ' + $script:failed + ' failed')\nif ($script:failed -gt 0)", "+ $script:warned + ' warnings, ' + $script:passed + ' failed')\nif ($script:failed -gt 0)"),
 ("failed checks still exit 0", "if ($script:failed -gt 0) { exit 1 }", "if ($false) { exit 1 }"),
 ("no-answer path does not stop", "    Write-Output (\"SELFCHECK|\" + $script:passed + ' passed, ' + $script:warned + ' warnings, ' + $script:failed + ' failed')\n    exit 1", "    Write-Output (\"SELFCHECK|\" + $script:passed + ' passed, ' + $script:warned + ' warnings, ' + $script:failed + ' failed')"),
 ("docker hello-world skipped", "$r = Run @('-d', $Distro, '-u', $User, '--', 'timeout', '180', 'docker', 'run', '--rm', 'hello-world')", "$r = @{ Code = 0; Out = '' }"),
]

MANAGE = [
 ("removal not confirmed", "if ($env:WSL_SETUP_CONFIRM -cne $name) {", "if ($false) {"),
 ("confirmation ignores case", "$env:WSL_SETUP_CONFIRM -cne $name", "$env:WSL_SETUP_CONFIRM -ine $name"),
 ("removal not verified", "if ($left) { Fail", "if ($false) { Fail"),
 ("app-owned distros can be managed", "if ($Name -match '^(docker", "if ($false -and $Name -match '^(docker"),
 ("odd names can be managed", "if ($Name -cnotmatch '^[A-Za-z0-9]", "if ($false -and $Name -cnotmatch '^[A-Za-z0-9]"),
 ("lock not applied to actions", "if ($lock) { Fail", "if ($false) { Fail"),
 ("lock not applied to pick", "if (Get-Lock $name) { exit 1 }", ""),
 ("pick off by one", "[int]$env:WSL_SETUP_PICK - 1]", "[int]$env:WSL_SETUP_PICK - 2]"),
 ("list not sorted", "@($all | Sort-Object Name)", "@($all)"),
 ("distro looked up ignoring case", "$_.Name -ceq $env:WSL_SETUP_DISTRO", "$_.Name -ieq $env:WSL_SETUP_DISTRO"),
 ("wsl.exe exit code ignored", "return ($p.ExitCode -eq 0)", "return $true"),
 ("no free-space check", "$free -lt $size -and", "$false -and"),
 ("free-space limit off by one", "$free -lt $size -and", "$free -le $size -and"),
 ("free-space answer ignored", " -and $env:WSL_SETUP_EXPORT_FORCE -ne '1'", ""),
 ("half a backup looks finished", "$part = $file + '.partial'", "$part = $file"),
 ("empty backup accepted", " -and (Get-Item -LiteralPath $part).Length -gt 0", ""),
 ("failed backup left behind", "    Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue\n", ""),
 ("backup path not quoted", '--export $name `"$part`""', '--export $name $part"'),
 ("relative folder accepted", "if (-not [IO.Path]::IsPathRooted($dir)) {", "if ($false) {"),
 ("quotes in the folder kept", ".Replace('\"', '')", ""),
 ("distro not stopped before the backup", '[void](Invoke-Wsl "--terminate $name")\n', ""),
]
TARGETS = {
    "wait":    ("wait-distro.ps1",    "install-wait.tests.ps1", WAIT),
    "install": ("install-distro.ps1", "install-wait.tests.ps1", INSTALL),
    "list":    ("list-distros.ps1",   "list-distros.tests.ps1", LIST),
    "status":  ("wsl-status.ps1",     "wsl-status.tests.ps1",   STATUS),
    "diag":    ("diag.ps1",           "diag.tests.ps1",         DIAG),
    "preflight": ("preflight.ps1",    "preflight.tests.ps1",    PREFLIGHT),
    "resume":  ("resume.ps1",         "resume.tests.ps1",       RESUME),
    "selfcheck": ("selfcheck.ps1",   "selfcheck.tests.ps1",    SELFCHECK),
    "manage":  ("manage.ps1",         "manage.tests.ps1",       MANAGE),
    "user":     ("setup-user.sh",      "run-tests.sh", USER),
    "devtools": ("setup-dev-tools.sh", "run-tests.sh", DEVTOOLS),
}


def run_tests(test, fail_fast=True):
    """-> (killed, detail). Stops the whole process tree if the tests hang.
    With a mutant in place the tests stop at their first failure (see
    helpers.ps1): that is all a mutation run needs, and it is much faster."""
    env = dict(os.environ)
    if fail_fast:
        env["TEST_FAIL_FAST"] = "1"
    if test.endswith(".sh"):
        # The shell harness only: few iterations, no PowerShell tests (they do
        # not touch the shell scripts), no end-to-end run.
        env.update({"ITER": "2", "PWSH": "no-such-pwsh-for-mutation"})
        env.pop("E2E", None)
        cmd = ["bash", os.path.join(repo, "test", test)]
    else:
        cmd = [pwsh, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", os.path.join(repo, "test", test)]
    p = subprocess.Popen(cmd,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env,
                         start_new_session=(os.name != "nt"))
    try:
        out, _ = p.communicate(timeout=HANG)
    except subprocess.TimeoutExpired:
        # A mutant that never returns leaves the test's own child looping
        # forever: stop the whole tree, not just the test process.
        if os.name == "nt":
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(p.pid)], capture_output=True)
        else:
            os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return True, f"(tests hang > {HANG} s)"
    fails = [l.strip() for l in out.splitlines() if "FAIL" in l]
    return p.returncode != 0, (fails[0][:100] if fails else "")


def stale(key):
    """The mutants whose text is not in the script exactly once any more."""
    target, _, mutants = TARGETS[key]
    norm = open(os.path.join(repo, target), "rb").read().decode().replace("\r\n", "\n")
    return [f"{target}: mutant {name!r} matches {norm.count(o)} places - mutate.py is out of date"
            for name, old, new in mutants
            for o, _ in (old if isinstance(old, list) else [(old, new)]) if norm.count(o) != 1]


def mutate(key):
    target, test, mutants = TARGETS[key]
    path = os.path.join(repo, target)
    orig = open(path, "rb").read()
    norm = orig.decode().replace("\r\n", "\n")
    print(f"=== {target}  (tests: {test}) ===", flush=True)
    killed, detail = run_tests(test, fail_fast=False)
    if killed:
        sys.exit(f"the tests fail without any mutant: {detail} - fix that first")
    ran = survived = 0
    try:
        for name, old, new in mutants:
            edits = old if isinstance(old, list) else [(old, new)]   # a mutant may need several edits
            if name.startswith("WIN:") and os.name != "nt":
                print(f"skipped   {name}", flush=True)
                continue
            if name.startswith("PS51:") and not PS51:
                print(f"skipped   {name}", flush=True)
                continue
            text = norm
            for o, n in edits:
                text = text.replace(o, n)
            open(path, "w", newline="\n").write(text)
            killed, detail = run_tests(test)
            ran += 1
            survived += not killed
            print(f"{'KILLED  ' if killed else 'SURVIVED'}  {name}   {detail}", flush=True)
    finally:
        open(path, "wb").write(orig)
    print(f"{ran - survived}/{ran} mutants killed, {survived} survived\n", flush=True)
    return survived


# --check: only that every mutant still fits its script (test/run-tests.sh).
check_only = "--check" in sys.argv[1:]
keys = [a for a in sys.argv[1:] if a != "--check"] or list(TARGETS)
for k in keys:
    if k not in TARGETS:
        sys.exit(f"unknown helper {k!r} - choose from {', '.join(TARGETS)}")
problems = [m for k in keys for m in stale(k)]
if problems or check_only:
    print("\n".join(problems) or "every mutant fits its script")
    sys.exit(1 if problems else 0)
total = sum(mutate(k) for k in keys)
print(f"TOTAL: {total} mutant(s) survived" if total else "TOTAL: every mutant was killed")
sys.exit(1 if total else 0)
