#!/usr/bin/env bash
# `check && ok || bad` is safe throughout this file: ok and bad always return 0.
# shellcheck disable=SC2015
#
# run-e2e.sh - run the REAL wsl-setup.bat end to end under Wine's cmd.exe:
# distro list -> menu number -> install -> username/password -> account setup
# -> default user -> verification, with typed input fed in like a user would.
#
# What is real: wsl-setup.bat (run by Wine's cmd.exe), list-distros.ps1, every
# inline PowerShell snippet that can run on Linux (run by pwsh), and
# setup-user.sh (run by bash, with useradd/chpasswd stubbed).
# What is faked: wsl.exe (fake_windows.py keeps a tiny model of distros, users
# and /etc/wsl.conf), the registry "is it installed" lookup, the Windows build
# number, and fltmc's "you are admin". proxy.c bridges cmd.exe to those fakes
# because Wine drops the exit code of Linux programs it launches.
#
# Caveat: Wine's cmd.exe is a reimplementation, not Microsoft's. This proves
# the flow and the logic; a real Windows smoke test is still the final word.
#
# Needs: wine (WINE=...), a MinGW gcc (MINGW_CC=...), pwsh (PWSH=...), python3.
# Exits 0 with "SKIPPED" when any of them is missing.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WINE="${WINE:-wine}"
MINGW_CC="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
PWSH="${PWSH:-pwsh}"
for t in "$WINE" "$MINGW_CC" "$PWSH" python3; do
    command -v "$t" >/dev/null 2>&1 || { echo "=== E2E SKIPPED: $t not found ==="; exit 0; }
done
export PWSH

WORK=$(mktemp -d)
DAEMON=""
cleanup() { [ -n "$DAEMON" ] && kill "$DAEMON" 2>/dev/null; [ -n "${E2E_KEEP:-}" ] && echo "kept $WORK" || rm -rf "$WORK"; }
trap cleanup EXIT

export WINEPREFIX="${E2E_WINEPREFIX:-$WORK/prefix}"
if [ ! -d "$WINEPREFIX/drive_c" ]; then
    echo "--- creating Wine prefix (first run only, slow) ---"
    "$WINE" wineboot -i >/dev/null 2>&1 || true
fi
# Ubuntu's PE user32.dll imports zlib1.dll, which Wine only loads from the
# prefix's system32 - copy it there if the distro ships it elsewhere.
for z in /usr/x86_64-w64-mingw32/lib/zlib1.dll "$HOME/opt/wine/usr/x86_64-w64-mingw32/lib/zlib1.dll"; do
    if [ -f "$z" ] && [ -d "$WINEPREFIX/drive_c/windows/system32" ] && [ ! -f "$WINEPREFIX/drive_c/windows/system32/zlib1.dll" ]; then
        cp "$z" "$WINEPREFIX/drive_c/windows/system32/"
    fi
done

# shellcheck disable=SC1003  # '\\' is a literal backslash for tr, not an escape attempt
winpath() { printf 'Z:%s' "$1" | tr / '\\'; }

# One proxy binary, three names.
mkdir -p "$WORK/bin"
"$MINGW_CC" -municode -O2 -o "$WORK/bin/wsl.exe" "$HERE/proxy.c"
cp "$WORK/bin/wsl.exe" "$WORK/bin/powershell.exe"
cp "$WORK/bin/wsl.exe" "$WORK/bin/fltmc.exe"

pass=0; fail=0; FAIL_BEFORE=0
APP=""   # set by each scenario; empty when E2E_ONLY skips them
ok()  { pass=$((pass + 1)); }
bad() { [ "${SKIPPED:-0}" = 1 ] && return 0; fail=$((fail + 1)); echo "  FAIL [$SCEN]: $1"; }

# run_scenario NAME STATE_JSON STEPS_JSON
# STEPS_JSON: [[console text to wait for, answer], ...] - see driver.py.
# Leaves the console output in $OUT and the fake's state in $ST.
run_scenario() {
    SCEN=$1
    if [ -n "${E2E_ONLY:-}" ] && [ "$SCEN" != "$E2E_ONLY" ]; then OUT=/dev/null; ST=/nonexistent; SKIPPED=1; return 0; fi
    SKIPPED=0
    ST="$WORK/$SCEN"; APP="$ST/app (1) & co"   # an awkward folder name; no "!": Wine drops it from every "!SELF_DIR!..." line
    mkdir -p "$ST/req" "$ST/pwsh-cwd" "$APP"
    cp "$REPO"/*.bat "$REPO"/*.sh "$REPO"/*.ps1 "$APP/"
    printf '%s' "$2" > "$ST/state.json"
    : > "$ST/calls.jsonl"
    E2E_STATE="$ST" python3 "$HERE/fake_windows.py" serve "$ST/req" &
    DAEMON=$!
    OUT="$ST/out.txt"
    # E2E_ARGS: the .bat's own arguments, e.g. "/resume Debian". Every
    # scenario drives the classic menu unless it says otherwise: /menu keeps
    # the no-argument one-click flow out of the way. E2E_NOARGS=1 really
    # starts it with no arguments (the one-click scenarios).
    local EARGS=()
    if [ -z "${E2E_NOARGS:-}" ]; then read -ra EARGS <<< "${E2E_ARGS-/menu}"; fi
    # Started by name from its own folder: `cmd /c "<full path>"` drops the
    # quotes when the path has an & in it (a double-click does not).
    ( cd "$APP"
      E2E_STATE="$ST" E2E_REQDIR="$(winpath "$ST/req")" WINEPATH="$(winpath "$WORK/bin")" \
        python3 "$HERE/driver.py" "$OUT" "$ST/req" "$3" -- "$WINE" cmd /c wsl-setup.bat "${EARGS[@]}" ) \
        || bad "driver: script did not follow the expected prompts (see console below)"
    kill "$DAEMON" 2>/dev/null; wait "$DAEMON" 2>/dev/null || true; DAEMON=""
    # strip ANSI colour codes and CRs for matching
    sed -i -e 's/\x1b\[[0-9;]*[A-Za-z]//g' -e 's/\r//g' "$OUT"
    [ -n "${E2E_SHOW:-}" ] && { echo "----- $SCEN console -----"; cat "$OUT"; echo "-----"; }
    return 0
}
# Call after a scenario's assertions: dump its console only if one failed.
end_scenario() {
    if [ "${SKIPPED:-0}" != 1 ] && [ "$fail" -gt "$FAIL_BEFORE" ] && [ -z "${E2E_SHOW:-}" ]; then
        echo "----- $SCEN console -----"; cat "$OUT"; echo "-----"
    fi
    FAIL_BEFORE=$fail
}
has()    { grep -qF -- "$1" "$OUT" && ok || bad "console lacks: $1"; }
hasnt()  { grep -qxF -- "$1" "$OUT" && bad "console has line: $1" || ok; }
calls()  {
    [ -f "$ST/calls.jsonl" ] || { echo skipped; return 0; }
    python3 - "$ST/calls.jsonl" "$@" <<'PY'
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
what = sys.argv[2]
if what == "installs":
    print(" ".join(c["argv"][c["argv"].index("-d") + 1] for c in calls if c["argv"][:2] == ["--install", "-d"]))
elif what == "leak":
    # Credentials may only be forwarded up to and including the setup-user.sh run.
    idx = [i for i, c in enumerate(calls) if c["argv"][-2:-1] == ["bash"] and c["argv"][-1].startswith("/tmp/wsl_setup_user.")]
    if not idx: print("NO-SETUP-CALL"); sys.exit()
    # Exactly the setup-user.sh run(s) may see the credentials - no other call.
    others = [c for i, c in enumerate(calls) if i not in idx
              and ("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"])]
    seen = all("PASS_B64" in calls[i]["forwarded"] for i in idx)
    print("ok" if seen and not others else f"LEAK {others[:1]}" if others else "NOT-FORWARDED")
elif what == "fwdcount":
    print(sum(1 for c in calls if "PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"]))
elif what == "tmpnames":
    # Every script the .bat ran from /tmp: must be a random mktemp name, never
    # a fixed one another user could have created first.
    import re
    ran = [c["argv"][-1] for c in calls if c["argv"][-2:-1] == ["bash"]]
    bad = [r for r in ran if not re.fullmatch(r"/tmp/wsl_setup_(user|devtools)\.[A-Za-z0-9]{8}", r)]
    print("ok" if ran and not bad and len(set(ran)) == len(ran) else f"BAD {ran}")
elif what == "setdefault":
    print(" ".join(c["argv"][1] for c in calls if c["argv"][:1] == ["--set-default"]))
PY
}

PW='P@ss!w^rd %x% "q"'
# JSON-quote the password once for the step lists.
PWJ=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]+"\n"+sys.argv[1]))' "$PW")
PW_B64=$(printf '%s' "$PW" | base64 -w0)
MENU='"Choose an option: "'; USER='"New Linux username: "'; KEY='"Press any key"'; SUDOQ='"sudo mode [1]: "'
DEV='"[y/n]: "'
OFFER='"Restart now and continue automatically? [y/n]: "'
# resume.ps1's stand-ins: a file for the RunOnce entry, and a shutdown.exe
# that records its arguments and exits with $E2E_SD_RC.
FAKE_SD="$WORK/fake-shutdown"
cat > "$FAKE_SD" <<'SD'
#!/bin/sh
printf '%s\n' "$@" > "$E2E_SD_LOG"
exit "${E2E_SD_RC:-0}"
SD
chmod +x "$FAKE_SD"

# NOTE: Wine's cmd.exe cannot print the menu entries themselves (it fails the
# standard `for /l ... (1,1,!N!)` and `!NAME_%%i!` idioms that real cmd.exe
# supports), so the menu is checked by what each number actually installs.
# The list parsing itself is covered by test/list-distros.tests.ps1.

echo "=== E2E 1: live list (UTF-16), bad input first, then menu 6 -> Ubuntu-24.04 ==="
run_scenario happy '{"installed":[],"online":"utf16"}' "[
  [$MENU, \"1\"], [$MENU, \"99\"], [$KEY, \"\"],
  [$MENU, \"1&echo INJECTED\"], [$KEY, \"\"],
  [$MENU, \"6\"],
  [$USER, \"Dev\"], [$USER, \"dev\"],
  [\"@PASSWORD\", \"abc\nabd\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"y\"],
  [\"Dev-tools setup finished.\", null], [$KEY, \"\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has '"99" is not a valid option.'
has '"1&echo INJECTED" is not a valid option.'
hasnt 'INJECTED'
has 'Selected: Ubuntu 24.04 LTS   [wsl.exe --install -d Ubuntu-24.04]'
has '"Dev" is not a valid Linux username.'
has 'The passwords did not match'
has 'Installing Ubuntu 24.04 LTS'
[ "$(calls installs)" = "Ubuntu-24.04" ] && ok || bad "installed [$(calls installs)], want Ubuntu-24.04"
[ "$(cat "$ST/root-Ubuntu-24.04/chpasswd.log" 2>/dev/null)" = "dev:$PW" ] && ok || bad "chpasswd got [$(cat "$ST/root-Ubuntu-24.04/chpasswd.log" 2>/dev/null)]"
grep -qx 'default=dev' "$ST/root-Ubuntu-24.04/etc/wsl.conf" 2>/dev/null && ok || bad "wsl.conf default=dev missing"
grep -qxF 'dev ALL=(ALL) NOPASSWD:ALL' "$ST/root-Ubuntu-24.04/etc/sudoers.d/dev" 2>/dev/null && ok || bad "sudoers rule missing"
[ "$(calls setdefault)" = "Ubuntu-24.04" ] && ok || bad "set-default [$(calls setdefault)]"
[ "$(calls leak)" = "ok" ] && ok || bad "credential forwarding: $(calls leak)"
has '[OK] User "dev" is registered in Ubuntu 24.04 LTS.'
has '[OK] "dev" is set as the default user'
has '[OK] Typing "wsl" in any cmd/PowerShell window now logs straight'
has 'Registration complete.'
# Dev tools: same script arrived intact and ran as the new user, not root.
DT=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["user"], d["same"])' "$ST/devtools.json" 2>/dev/null || echo missing)
[ "$DT" = "dev True" ] && ok || bad "dev tools run: [$DT], want 'dev True'"
has '[OK] Dev-tools setup finished.'
# WSL itself: checked before the menu, and its state shown after setup.
has '[OK] WSL is installed - version 2.6.1.0'
has 'Default Distribution: Ubuntu-24.04'
has '* Ubuntu-24.04'
has 'To open Ubuntu 24.04 LTS later as Administrator, run start.bat next to'
# start.bat is shipped, never rewritten by the .bat.
cmp -s "$REPO/start.bat" "$APP/start.bat" && ok || bad "start.bat was modified"
[ "$(calls tmpnames)" = "ok" ] && ok || bad "temp script names: $(calls tmpnames)"
[ -z "$(ls -A "$ST/root-Ubuntu-24.04/tmp")" ] && ok || bad "left behind in /tmp: $(ls -A "$ST/root-Ubuntu-24.04/tmp")"

end_scenario

echo "=== E2E 2: re-run on an already-installed distro (menu 2 -> Debian) ==="
run_scenario rerun '{"installed":["Debian"],"online":"utf16"}' "[
  [$MENU, \"1\"], [$MENU, \"2\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"y\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has 'Setup finished. What next?'
has '"y" is not a valid option.'
has 'Debian GNU/Linux is already installed - skipping install,'
[ -z "$(calls installs)" ] && ok || bad "re-run tried to install [$(calls installs)]"
[ "$(cat "$ST/root-Debian/chpasswd.log" 2>/dev/null)" = "dev:$PW" ] && ok || bad "re-run chpasswd [$(cat "$ST/root-Debian/chpasswd.log" 2>/dev/null)]"
has 'Registration complete.'

end_scenario

echo "=== E2E 3: online list unavailable -> fallback menu, 1 -> Ubuntu ==="
run_scenario offline '{"installed":[],"online":"fail","no_store_wsl":true}' "[
  [$MENU, \"1\"], [\"Could not read the live distro list\", null], [$KEY, \"\"],
  [$MENU, \"1\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has 'WININET_E_NAME_NOT_RESOLVED'
# No Store WSL answering --version, and Linux pwsh cannot ask Windows about
# the WSL feature -> an honest "could not check", not a wrong claim.
has '[INFO] Could not check whether WSL is installed - continuing anyway.'
# The shipped catalog, not a two-entry stopgap: the note says it is cached.
has '[offline list, cached 2026-12-28]'
has 'Selected: Ubuntu   [wsl.exe --install -d Ubuntu]'
[ "$(calls installs)" = "Ubuntu" ] && ok || bad "installed [$(calls installs)], want Ubuntu"
has 'Registration complete.'

end_scenario

echo "=== E2E 4: install another - second distro, list fetched only once ==="
run_scenario another '{"installed":[],"online":"utf8"}' "[
  [$MENU, \"1\"], [$MENU, \"4\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"2\"],
  [$MENU, \"2\"], [$USER, \"ops\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
[ "$(calls installs)" = "Ubuntu Debian" ] && ok || bad "installed [$(calls installs)], want 'Ubuntu Debian'"
n=$(grep -c '"--list", "--online"' "$ST/calls.jsonl" || true)
[ "$n" = "1" ] && ok || bad "online list fetched $n times, want 1"
grep -qx 'default=ops' "$ST/root-Debian/etc/wsl.conf" 2>/dev/null && ok || bad "second distro default user not ops"
[ "$(grep -c 'Registration complete.' "$OUT")" = "2" ] && ok || bad "expected two completed registrations"

end_scenario

echo "=== E2E 5: script cannot be copied into the distro -> clean stop, nothing run ==="
run_scenario copyfail '{"installed":["Debian"],"online":"utf16","mktemp_fail":true}' "[
  [$MENU, \"1\"], [$MENU, \"2\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Could not copy setup-user.sh\", null], [$KEY, \"\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has 'Could not copy setup-user.sh into Debian GNU/Linux - no account'
[ ! -e "$ST/root-Debian/chpasswd.log" ] && ok || bad "an account was touched although the copy failed"
[ "$(calls fwdcount)" = "0" ] && ok || bad "credentials forwarded to $(calls fwdcount) call(s) although nothing should run"
[ "$(grep -c 'Registration complete.' "$OUT")" = "0" ] && ok || bad "reported success after a failed copy"

end_scenario

# The distro installs but never answers. wait-distro.ps1's real 5-minute wait
# and the Windows servicing key are replaced through its env hooks; a plain
# file stands in for the registry key (Test-Path does not care).
for kind in reboot notready; do
    echo "=== E2E 6-$kind: installed distro never answers ($kind) ==="
    KEYFILE="$WORK/reboot-pending-$kind"
    if [ "$kind" = reboot ]; then
        : > "$KEYFILE"; WANT='Windows needs a restart to finish enabling WSL.'; UNWANTED='did not become ready'
        # Offered to restart and continue automatically: declined here.
        THEN="[$OFFER, \"n\"],"
    else
        WANT='Ubuntu 24.04 LTS did not become ready in time.'; UNWANTED='Windows needs a restart'
        THEN=""
    fi
    WSL_SETUP_WAIT_TIMEOUT=3 WSL_SETUP_WAIT_INTERVAL=1 WSL_SETUP_REBOOT_KEYS="$KEYFILE" \
    WSL_SETUP_RUNONCE_FILE="$WORK/runonce-$kind" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-$kind" \
    run_scenario "wait-$kind" '{"installed":[],"online":"utf16","never_ready":true}' "[
      [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
      [\"$WANT\", null], $THEN [$KEY, \"\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
    has "$WANT"
    if [ "$kind" = reboot ]; then
        [ ! -e "$WORK/runonce-$kind" ] && ok || bad "declined restart left a RunOnce entry"
        [ ! -e "$WORK/sd-$kind" ] && ok || bad "declined restart ran shutdown"
    else
        grep -qF 'Restart now and continue automatically' "$OUT" && bad "restart offered although no restart is pending" || ok
    fi
    grep -qF -- "$UNWANTED" "$OUT" && bad "console wrongly says: $UNWANTED" || ok
    [ "$(calls installs)" = "Ubuntu-24.04" ] && ok || bad "installed [$(calls installs)], want Ubuntu-24.04"
    [ "$(calls fwdcount)" = "0" ] && ok || bad "credentials forwarded to $(calls fwdcount) call(s) although the distro never started"
    [ "$(grep -c 'Registration complete.' "$OUT")" = "0" ] && ok || bad "reported success for a distro that never started"
    n=$(grep -c '"--version"' "$ST/calls.jsonl" || true)
    [ "$n" = "2" ] && ok || bad "WSL status checked $n times, want 2"
    end_scenario
done

# Main menu 3 saves a diagnostics report. Run after a failed install, so a
# password has been typed in this window: it must not reach the report, nor
# any wsl.exe call that diag.ps1 makes.
echo "=== E2E 7-diag: install fails, then menu 3 saves a diagnostics report ==="
WSL_SETUP_DIAG_NO_OPEN=1 \
run_scenario "diag" '{"installed":[],"online":"utf16","install_fail":true,"default":"Gone"}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"wsl.exe --install failed\", null], [$KEY, \"\"],
  [$MENU, \"3\"], [\"Report saved: \", null], [$KEY, \"\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'For help, choose 3 in the main menu: it saves a report you can send.'
    has 'Report saved: '
    REPORTS=("$APP"/wsl-setup-report-*.txt)
    [ "${#REPORTS[@]}" = 1 ] && [ -f "${REPORTS[0]}" ] && ok || bad "want 1 report next to the .bat, found: ${REPORTS[*]}"
    R=${REPORTS[0]}
    for want in 'wsl-setup diagnostics report' '--- wsl --version (exit code 0) ---' 'WSL version: 2.6.1.0' \
                'Default Distribution: Gone' 'There is no distribution with the supplied name.' '== Linux distros for this account =='; do
        grep -qF -- "$want" "$R" && ok || bad "report lacks: $want"
    done
    grep -qF -- "$PW" "$R" && bad "the password is in the report" || ok
    grep -qF -- "$(printf '%s' "$PW" | base64 -w0)" "$R" && bad "the base64 password is in the report" || ok
    [ "$(calls fwdcount)" = "0" ] && ok || bad "credentials forwarded to $(calls fwdcount) call(s)"
    n=$(grep -c '"--status"' "$ST/calls.jsonl" || true)
    [ "$n" = "1" ] && ok || bad "wsl --status asked $n times, want 1 (by diag.ps1)"
fi
end_scenario

echo "=== E2E 7-manage: menu 4 -> default, backup, wrong name, remove, update, shut down ==="
YN='"[y/n]: "'; SAVE='"Save the backup in: "'; DEL='"or press Enter to cancel: "'
run_scenario "manage" '{"installed":["Debian","Ubuntu","docker-desktop"],"online":"utf16","default":"Ubuntu"}' "[
  [$MENU, \"4\"], [$MENU, \"2\"], [\"is not a distro you can manage here\", null], [$KEY, \"\"],
  [$MENU, \"1&echo INJECTED\"], [$KEY, \"\"],
  [$MENU, \"1\"], [$MENU, \"9\"], [$MENU, \"2\"], [\"Debian is now the default\", null], [$KEY, \"\"],
  [$MENU, \"1\"], [$MENU, \"3\"], [$SAVE, \"0\"],
  [$MENU, \"1\"], [$MENU, \"3\"], [$SAVE, \"$WORK/my backups\"], [\"Backup saved: \", null], [$KEY, \"\"],
  [$MENU, \"1\"], [$MENU, \"4\"], [$DEL, \"\"],
  [$MENU, \"1\"], [$MENU, \"4\"], [$DEL, \"debian\"], [\"nothing was removed\", null], [$KEY, \"\"],
  [$MENU, \"3\"], [$MENU, \"4\"], [$DEL, \"Ubuntu\"], [\"Ubuntu and everything in it was removed\", null], [$KEY, \"\"],
  [$MENU, \"u\"], [$YN, \"n\"], [$MENU, \"u\"], [$YN, \"x\"], [$YN, \"y\"], [\"WSL is up to date\", null], [$KEY, \"\"],
  [$MENU, \"s\"], [$YN, \"y\"], [\"WSL is shut down\", null], [$KEY, \"\"],
  [$MENU, \"0\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    hasnt 'INJECTED'
    ACTS=$(python3 -c '
import json, sys
print(" ".join("%s:%s" % (a[0], a[1] if len(a) > 1 else "") for a in (json.loads(l)["argv"] for l in open(sys.argv[1]))
      if a and a[0] in ("--set-default", "--export", "--unregister", "--update", "--shutdown")))' "$ST/calls.jsonl")
    [ "$ACTS" = "--set-default:Debian --export:Debian --unregister:Ubuntu --update: --shutdown:" ] && ok || bad "wsl was asked [$ACTS]"
    TARS=("$WORK/my backups"/*)
    [ "${#TARS[@]}" = 1 ] && [ "$(cat "${TARS[0]}")" = "fake tar of Debian" ] && ok || bad "backup files: ${TARS[*]}"
fi
end_scenario

# Before anything is typed: preflight.ps1 warns that virtualization is off
# (its lookups replaced by env hooks - Wine has none of them) and the user
# answers n -> back to the main menu, nothing asked, nothing installed.
echo "=== E2E 8-preflight: virtualization off -> warned, n goes back to the menu ==="
WSL_SETUP_PREFLIGHT_VMP=Disabled WSL_SETUP_PREFLIGHT_HV=False WSL_SETUP_PREFLIGHT_FW=False \
run_scenario "preflight" '{"installed":[],"online":"utf16"}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [\"Continue anyway? [y/n]: \", \"n\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has "[WARN] Virtualization is turned off in this PC's BIOS/UEFI setup."
    has '[INFO] Virtual Machine Platform is not turned on yet.'
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username after n" || ok
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)] after n"
fi
end_scenario

# ---- Continue after a restart (resume.ps1 + /resume) ----
APPW() { winpath "$APP/wsl-setup.bat"; }

echo "=== E2E 9-restart: restart pending -> y -> RunOnce entry + restart, nothing kept ==="
WSL_SETUP_WAIT_TIMEOUT=3 WSL_SETUP_WAIT_INTERVAL=1 WSL_SETUP_REBOOT_KEYS="$WORK/reboot-pending-reboot" \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-y" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-y" \
run_scenario "restart-y" '{"installed":[],"online":"utf16","never_ready":true}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Windows needs a restart\", null], [$OFFER, \"x\"], [$OFFER, \"y\"],
  [\"Windows restarts in 30 seconds.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'The Linux username'
    has '[OK] Windows restarts in 30 seconds. Save your open work now.'
    has 'it continues with Ubuntu-24.04.'
    [ "$(grep -o 'Restart now and continue automatically' "$OUT" | wc -l)" = 2 ] && ok || bad "a bad answer did not ask again"
    WANT_ENTRY="\"C:\\windows\\System32\\cmd.exe\" /c \"\"$(APPW)\" /resume Ubuntu-24.04\""
    GOT_ENTRY=$(cat "$WORK/runonce-y" 2>/dev/null || echo missing)
    [ "$(printf '%s' "$GOT_ENTRY" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$WANT_ENTRY" | tr '[:upper:]' '[:lower:]')" ] && ok || bad "RunOnce entry [$GOT_ENTRY], want [$WANT_ENTRY]"
    [ "$(tr '\n' '|' < "$WORK/sd-y" 2>/dev/null)" = "/r|/t|30|/c|WSL Setup will continue after the restart. Save your open work now.|" ] && ok || bad "shutdown got [$(tr '\n' '|' < "$WORK/sd-y" 2>/dev/null)]"
    grep -qF -- "$PW" "$WORK/runonce-y" && bad "the password is in the RunOnce entry" || ok
    [ "$(calls fwdcount)" = "0" ] && ok || bad "credentials forwarded to $(calls fwdcount) call(s)"
    grep -qF 'Done.' "$OUT" && bad "went on to the menu instead of waiting for the restart" || ok
fi
end_scenario

echo "=== E2E 9-first-ever: wsl.exe only turns the features on (exit 0) -> restart offered at once ==="
# No restart key and no short wait: only the missing registration can tell.
WSL_SETUP_REBOOT_KEYS="$WORK/no-such-key" \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-first" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-first" \
run_scenario "first-ever" '{"installed":[],"online":"utf16","features_only":true}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Windows needs a restart\", null], [$OFFER, \"y\"],
  [\"Windows restarts in 30 seconds.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    grep -qF 'to finish initializing' "$OUT" && bad "waited for a distro that is not there" || ok
    grep -qF '/resume Ubuntu-24.04' "$WORK/runonce-first" 2>/dev/null && ok || bad "no RunOnce entry"
    [ "$(calls fwdcount)" = "0" ] && ok || bad "credentials forwarded to $(calls fwdcount) call(s)"
fi
end_scenario

echo "=== E2E 9-restart-fail: Windows refuses the restart -> entry removed, menu back ==="
WSL_SETUP_WAIT_TIMEOUT=3 WSL_SETUP_WAIT_INTERVAL=1 WSL_SETUP_REBOOT_KEYS="$WORK/reboot-pending-reboot" \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-fail" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-fail" E2E_SD_RC=1 \
run_scenario "restart-fail" '{"installed":[],"online":"utf16","never_ready":true}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [$OFFER, \"y\"], [\"Windows did not accept the restart\", null], [$KEY, \"\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    [ -e "$WORK/sd-fail" ] && ok || bad "shutdown was not tried"
    [ ! -e "$WORK/runonce-fail" ] && ok || bad "failed restart left the RunOnce entry"
    grep -qF 'Windows restarts in' "$OUT" && bad "claimed a restart that did not happen" || ok
fi
end_scenario

echo "=== E2E 9-preflight: VMP waits for a restart -> offered; n, then n -> menu ==="
WSL_SETUP_PREFLIGHT_VMP=EnablePending WSL_SETUP_PREFLIGHT_HV=True WSL_SETUP_PREFLIGHT_FW=True \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-pre" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-pre" \
run_scenario "preflight-restart" '{"installed":[],"online":"utf16"}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$OFFER, \"n\"], [\"Continue anyway? [y/n]: \", \"n\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '[WARN] Virtual Machine Platform was just turned on, and Windows has not'
    has 'with Ubuntu 24.04 LTS. The Linux username'
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username after n" || ok
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)] after n"
    [ ! -e "$WORK/sd-pre" ] && ok || bad "shutdown run although declined"
fi
end_scenario

# After the restart: RunOnce starts "wsl-setup.bat /resume <Distro>".
echo "=== E2E 10-resume: /resume Debian (registered) -> straight on, entry removed ==="
printf 'stale entry' > "$WORK/runonce-res"
E2E_ARGS="/resume Debian" WSL_SETUP_RUNONCE_FILE="$WORK/runonce-res" \
run_scenario "resume" '{"installed":["Debian"],"online":"utf16"}' "[
  [\"Continue setting up Debian now? [y/n]: \", \"maybe\"], [\"Continue setting up Debian now? [y/n]: \", \"y\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Continuing the setup after the restart.'
    has '[OK] WSL is installed - version 2.6.1.0'
    has 'Debian is already installed - skipping install,'
    [ ! -e "$WORK/runonce-res" ] && ok || bad "the RunOnce entry was not removed at start"
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
    [ "$(cat "$ST/root-Debian/chpasswd.log" 2>/dev/null)" = "dev:$PW" ] && ok || bad "chpasswd [$(cat "$ST/root-Debian/chpasswd.log" 2>/dev/null)]"
    n=$(grep -c '"--list", "--online"' "$ST/calls.jsonl" || true)
    [ "$n" = "0" ] && ok || bad "online list fetched $n times for a registered distro"
    [ "$(calls leak)" = "ok" ] && ok || bad "credential forwarding: $(calls leak)"
fi
end_scenario

echo "=== E2E 10-resume-new: /resume Ubuntu-24.04 (not registered) -> name from the list, installs ==="
E2E_ARGS="/resume ubuntu-24.04" \
run_scenario "resume-new" '{"installed":[],"online":"utf16"}' "[
  [\"Continue setting up Ubuntu 24.04 LTS now? [y/n]: \", \"y\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Selected: Ubuntu 24.04 LTS   [wsl.exe --install -d Ubuntu-24.04]'
    has 'Checking that this PC can run WSL 2 ...'
    [ "$(calls installs)" = "Ubuntu-24.04" ] && ok || bad "installed [$(calls installs)], want Ubuntu-24.04 (list spelling)"
fi
end_scenario

echo "=== E2E 10-resume-n: /resume Debian, n -> main menu, nothing asked ==="
E2E_ARGS="/resume Debian" \
run_scenario "resume-n" '{"installed":["Debian"],"online":"utf16"}' "[
  [\"Continue setting up Debian now? [y/n]: \", \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username after n" || ok
    [ ! -e "$ST/root-Debian/chpasswd.log" ] && ok || bad "account touched after n"
fi
end_scenario

for kind in unknown badname; do
    if [ "$kind" = unknown ]; then A="/resume NoSuchDistro"; WANT='is not installed and not in the list of distros'
    else A="/resume no/such"; WANT='The restart did not leave a distro name to continue with'; fi
    echo "=== E2E 10-resume-$kind: $A -> says so, distro list instead ==="
    E2E_ARGS="$A" \
    run_scenario "resume-$kind" '{"installed":[],"online":"utf16"}' "[
      [\"$WANT\", null], [$KEY, \"\"], [$MENU, \"0\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
    if [ "${SKIPPED:-0}" != 1 ]; then
        has "$WANT"
        [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
        grep -qF 'Continue setting up' "$OUT" && bad "offered to continue with a bad name" || ok
        # Only ever a plain name reaches wsl.exe or the registry lookup.
        grep -qF 'no/such' "$ST/calls.jsonl" && bad "the bad name reached wsl.exe" || ok
    fi
    end_scenario
done

# Not elevated: RunOnce starts the tool without admin rights. /resume and a
# plain distro name go along to the elevated copy; anything else does not.
for kind in plain resume resume-one badname auto auto-bad; do
    case $kind in
        plain)   A="";                 WANT_ARGS="[]" ;;
        resume)  A="/resume Debian";   WANT_ARGS='["/resume", "Debian"]' ;;
        resume-one) A="/resume Debian /oneclick"; WANT_ARGS='["/resume", "Debian", "/oneclick"]' ;;
        badname) A="/resume no/such";  WANT_ARGS='["/resume"]' ;;
        auto)    A="/auto Debian /user dev /tools no /no-restart-prompt"
                 WANT_ARGS='["/auto", "Debian", "/user", "dev", "/tools", "no", "/no-restart-prompt"]' ;;
        auto-bad) A="/auto Debian /user Bad.Name /tools maybe"
                 WANT_ARGS='["/auto", "Debian", "/tools", "invalid"]' ;;
    esac
    echo "=== E2E 11-elevate-$kind: not admin, args [$A] -> elevated copy gets $WANT_ARGS ==="
    E2E_ARGS="$A" run_scenario "elevate-$kind" '{"installed":[],"not_admin":true}' "[]"
    if [ "${SKIPPED:-0}" != 1 ]; then
        has 'This tool needs Administrator rights. Requesting elevation...'
        GOT=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d["args"]; a=a if isinstance(a,list) else [a]; print(d["verb"], d["file"].lower().endswith("wsl-setup.bat"), json.dumps(a))' "$ST/elevate.json" 2>/dev/null || echo missing)
        [ "$GOT" = "RunAs True $WANT_ARGS" ] && ok || bad "elevation got [$GOT], want [RunAs True $WANT_ARGS]"
        grep -qF 'Administrator rights were not granted' "$OUT" && bad "reported elevation as refused" || ok
    fi
    end_scenario
done

# ---- /list and /auto: no menus, no prompts ----
echo "=== E2E 12-help: /help prints the options once and exits ==="
E2E_ARGS="/help" run_scenario "help" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Linux account for /auto (required)'
    has 'install Node, Docker and GitHub CLI (default yes)'
    has 'a Windows restart is needed, 1 something failed.'
    grep -qF 'Choose an option' "$OUT" && bad "opened the menu instead of exiting" || ok
fi
end_scenario

echo "=== E2E 12-list: /list prints the live distro list and exits ==="
E2E_ARGS="/list" run_scenario "list" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Distros "wsl --list --online" offers:'
    has 'Ubuntu-24.04   Ubuntu 24.04 LTS'
    has 'Debian   Debian GNU/Linux'
    grep -qF 'Choose an option' "$OUT" && bad "opened the menu instead of exiting" || ok
fi
end_scenario

echo "=== E2E 12-auto: /auto Ubuntu-24.04 /user dev /tools no -> setup + self-check ==="
E2E_ARGS="/auto Ubuntu-24.04 /user dev /tools no" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Automatic setup: Ubuntu-24.04'
    has 'Selected: Ubuntu 24.04 LTS (Ubuntu-24.04)'
    [ "$(calls installs)" = "Ubuntu-24.04" ] && ok || bad "installed [$(calls installs)]"
    [ "$(cat "$ST/root-Ubuntu-24.04/chpasswd.log" 2>/dev/null)" = "dev:$PW" ] && ok || bad "chpasswd got [$(cat "$ST/root-Ubuntu-24.04/chpasswd.log" 2>/dev/null)]"
    grep -qx 'default=dev' "$ST/root-Ubuntu-24.04/etc/wsl.conf" 2>/dev/null && ok || bad "wsl.conf default=dev missing"
    has 'Verifying the setup'
    has '[OK] Ubuntu-24.04 answers'
    has '[OK] the account dev exists'
    has '[OK] wsl opens as dev'
    has '[OK] passwordless sudo works for dev'
    has '[OK] systemd is running'
    has '5 passed, 0 warnings, 0 failed'
    has 'Automatic setup finished and every check passed.'
    grep -qF 'Press any key' "$OUT" && bad "auto mode waited for a key" || ok
    grep -qF 'Node, Docker, GitHub CLI?' "$OUT" && bad "auto mode asked about dev tools" || ok
    [ "$(calls leak)" = "ok" ] && ok || bad "credential forwarding: $(calls leak)"
fi
end_scenario

echo "=== E2E 12-sudo-password: menu, sudo mode 2 -> sudoers rule without NOPASSWD ==="
run_scenario "sudo-password" '{"installed":["Debian"],"online":"utf16"}' "[
  [$MENU, \"1\"], [$MENU, \"2\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"x\"], [$SUDOQ, \"2\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [\"[y/n]: \", \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    [ "$(cat "$ST/root-Debian/etc/sudoers.d/dev" 2>/dev/null)" = 'Defaults:dev !targetpw'$'\n''dev ALL=(ALL) ALL' ] && ok || bad "sudoers got [$(cat "$ST/root-Debian/etc/sudoers.d/dev" 2>/dev/null)]"
    [ "$(calls leak)" = "ok" ] && ok || bad "credential forwarding: $(calls leak)"
fi
end_scenario

echo "=== E2E 12-auto-sudo: /auto /tools no /sudo password -> rule and self-check follow ==="
E2E_ARGS="/auto Debian /user dev /tools no /sudo password" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-sudo" '{"installed":["Debian"],"online":"utf16","sudo_needs_password":true}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '[OK] sudo asks for the password, as chosen'
    has 'Automatic setup finished and every check passed.'
    [ "$(cat "$ST/root-Debian/etc/sudoers.d/dev" 2>/dev/null)" = 'Defaults:dev !targetpw'$'\n''dev ALL=(ALL) ALL' ] && ok || bad "sudoers got [$(cat "$ST/root-Debian/etc/sudoers.d/dev" 2>/dev/null)]"
fi
end_scenario

echo "=== E2E 12-auto-sudo-tools: /sudo password with dev tools -> refused, nothing changed ==="
E2E_ARGS="/auto Debian /user dev /sudo password" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-sudo-tools" '{"installed":["Debian"],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '/sudo password needs /tools no'
    [ "$(calls fwdcount)" = "0" ] && ok || bad "went on to the account setup"
fi
end_scenario

echo "=== E2E 12-auto-tools: /auto with dev tools (default) -> node, docker, gh checked ==="
E2E_ARGS="/auto Ubuntu-24.04 /user dev" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-tools" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '[OK] Dev-tools setup finished.'
    has '[OK] node answers'
    has '[OK] docker answers'
    has '[OK] gh answers'
    has '[OK] Docker can run a container'
    has '9 passed, 0 warnings, 0 failed'
    DT=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["user"], d["same"])' "$ST/devtools.json" 2>/dev/null || echo missing)
    [ "$DT" = "dev True" ] && ok || bad "dev tools run: [$DT]"
fi
end_scenario

echo "=== E2E 12-badopt: a mistyped option -> refused, nothing done ==="
E2E_ARGS="/auto Debian /user dev /tool no" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "badopt" '{"installed":["Debian"],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '"/tool" is not an option of this tool.'
    [ ! -s "$ST/calls.jsonl" ] && ok || bad "went on and called wsl.exe"
fi
end_scenario

echo "=== E2E 12-auto-novalue: /auto without a distro name -> says so ==="
E2E_ARGS="/auto /user dev" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-novalue" '{"installed":["Debian"],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then has '/auto needs a distro name'; fi
end_scenario

echo "=== E2E 12-auto-root: /user root -> refused before anything is installed ==="
E2E_ARGS="/auto Ubuntu-24.04 /user root" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-root" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'root already exists in every distro'
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
fi
end_scenario

echo "=== E2E 12-auto-nocheck: selfcheck.ps1 crashes -> an error, never 'every check passed' ==="
E2E_ARGS="/auto Debian /user dev /tools no" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-nocheck" '{"installed":["Debian"],"online":"utf16","ps_crash":"selfcheck.ps1"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'The self-check did not finish'
    grep -qF 'every check passed' "$OUT" && bad "claims every check passed" || ok
fi
end_scenario

echo "=== E2E 12-auto-missing-tool: node missing -> [FAIL] and not a success message ==="
E2E_ARGS="/auto Ubuntu-24.04 /user dev" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-missing" '{"installed":[],"online":"utf16","tools_missing":["node"]}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '[FAIL] node is missing or does not start'
    has 'The self-check found problems'
    grep -qF 'every check passed' "$OUT" && bad "claimed success with a failed check" || ok
fi
end_scenario

echo "=== E2E 12-auto-warn: Docker cannot run a container -> warnings, not 'every check passed' ==="
E2E_ARGS="/auto Ubuntu-24.04 /user dev" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-warn" '{"installed":[],"online":"utf16","docker_broken":true}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '8 passed, 1 warnings, 0 failed'
    has '[WARN] Every check passed, with the warnings above.'
    grep -qF 'Automatic setup finished and every check passed' "$OUT" && bad "claimed a clean result despite a warning" || ok
fi
end_scenario

echo "=== E2E 12-auto-restart: restart pending, /no-restart-prompt -> says so, no restart ==="
: > "$WORK/reboot-pending-auto"
WSL_SETUP_WAIT_TIMEOUT=3 WSL_SETUP_WAIT_INTERVAL=1 WSL_SETUP_REBOOT_KEYS="$WORK/reboot-pending-auto" \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-auto" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-auto" \
E2E_ARGS="/auto Ubuntu-24.04 /user dev /tools no /no-restart-prompt" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-restart" '{"installed":[],"online":"utf16","never_ready":true}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Restart Windows, then run the same /auto command again.'
    [ ! -e "$WORK/runonce-auto" ] && ok || bad "scheduled a restart despite /no-restart-prompt"
    [ ! -e "$WORK/sd-auto" ] && ok || bad "ran shutdown despite /no-restart-prompt"
    grep -qF 'Verifying the setup' "$OUT" && bad "ran the self-check without a distro" || ok
    grep -qF 'Press any key' "$OUT" && bad "auto mode waited for a key" || ok
fi
end_scenario

echo "=== E2E 12-auto-reboot: restart pending -> RunOnce entry with the same /auto command + restart ==="
WSL_SETUP_WAIT_TIMEOUT=3 WSL_SETUP_WAIT_INTERVAL=1 WSL_SETUP_REBOOT_KEYS="$WORK/reboot-pending-auto" \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-auto-y" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-auto-y" \
E2E_ARGS="/auto Ubuntu-24.04 /user dev /tools no" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-reboot" '{"installed":[],"online":"utf16","never_ready":true}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '[OK] Windows restarts in 30 seconds. Save your open work now.'
    grep -qF 'Could not schedule the restart' "$OUT" && bad "could not schedule its own restart" || ok
    GOT_ENTRY=$(cat "$WORK/runonce-auto-y" 2>/dev/null || echo missing)
    case "$GOT_ENTRY" in *'" /auto Ubuntu-24.04 /user dev /tools no"') ok ;; *) bad "RunOnce entry [$GOT_ENTRY] does not repeat the /auto command" ;; esac
    grep -qF -e "$PW" -e "$PW_B64" "$WORK/runonce-auto-y" 2>/dev/null && bad "the password is in the RunOnce entry" || ok
    [ -s "$WORK/sd-auto-y" ] && ok || bad "shutdown was not run"
    grep -qF 'Press any key' "$OUT" && bad "auto mode waited for a key" || ok
fi
end_scenario

echo "=== E2E 12-auto-first-ever: the same with /auto /no-restart-prompt -> says so ==="
WSL_SETUP_REBOOT_KEYS="$WORK/no-such-key" WSL_SETUP_RUNONCE_FILE="$WORK/runonce-afirst" \
E2E_ARGS="/auto Ubuntu-24.04 /user dev /tools no /no-restart-prompt" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-first-ever" '{"installed":[],"online":"utf16","features_only":true}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Restart Windows, then run the same /auto command again.'
    grep -qF 'to finish initializing' "$OUT" && bad "waited for a distro that is not there" || ok
    grep -qF 'install failed' "$OUT" && bad "called it a failure" || ok
fi
end_scenario

echo "=== E2E 12-auto-badpass: WSL_SETUP_PASS_B64 is not base64 of UTF-8 -> refused before the install ==="
E2E_ARGS="/auto Ubuntu-24.04 /user dev /tools no" WSL_SETUP_PASS_B64='my plain pass!' \
run_scenario "auto-badpass" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'WSL_SETUP_PASS_B64 is not the base64 of a UTF-8 password.'
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
fi
end_scenario

echo "=== E2E 12-auto-badname: /auto Nope-42 -> clear error, nothing installed ==="
E2E_ARGS="/auto Nope-42 /user dev /tools no" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-badname" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Nope-42 is not offered by wsl --list --online'
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
fi
end_scenario

echo "=== E2E 12-auto-nouser: /auto without /user -> clear error ==="
E2E_ARGS="/auto Debian" WSL_SETUP_PASS_B64="$PW_B64" \
run_scenario "auto-nouser" '{"installed":[],"online":"utf16"}' "[]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has '/auto needs /user'
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)]"
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username" || ok
fi
end_scenario

echo "=== E2E 13-oneclick: no args = the one-click flow (Enter, user, password, done) ==="
E2E_NOARGS=1 run_scenario oneclick '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ],
  [\"Press Enter to start, or type n to cancel: \", \"\"],
  [\"Registration complete.\", null], [\"Running setup-dev-tools.sh\", null],
  [\"Dev-tools setup finished.\", null], [\"Setup finished and every check passed.\", null],
  [\"Setup finished. What next?\", null], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has 'This takes a Windows PC from nothing to a working WSL dev box'
has 'Recommended: 1.  Ubuntu'
has 'Installing Ubuntu with dev tools for user "dev"'
has 'Press Enter to accept it, type another number, or 0 for the'
has 'classic menu.'
has 'Setup finished and every check passed.'
has '[OK] User "dev" is registered in Ubuntu'
has '[OK] Dev-tools setup finished.'
has 'Default Distribution: Ubuntu'
[ "$(calls installs)" = "Ubuntu" ] && ok || bad "installed [$(calls installs)], want Ubuntu"
[ "$(calls setdefault)" = "Ubuntu" ] && ok || bad "default [$(calls setdefault)]"
# Ubuntu's own first-run script is marked as done before the distro restarts.
if [ "${SKIPPED:-0}" != 1 ]; then
    got=$(python3 -c 'import json, sys; print(" ".join(a[1] if a[0] == "FIRSTRUN" else a[0] for a in (json.loads(l)["argv"] for l in open(sys.argv[1])) if a[0] in ("FIRSTRUN", "--terminate")))' "$ST/calls.jsonl")
    case "$got" in "Ubuntu --terminate"*) ok;; *) bad "first-run mark and restart: [$got]";; esac
fi
end_scenario

echo "=== E2E 13-oneclick-another: one-click, then another distro -> asks about dev tools again ==="
E2E_NOARGS=1 \
run_scenario "oneclick-another" '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [\"or type n to cancel: \", \"\"],
  [\"every check passed\", null], [$MENU, \"2\"], [$MENU, \"3\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"2\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    [ "$(grep -c 'Granting passwordless sudo' "$OUT")" = 1 ] && ok || bad "says passwordless sudo in password mode"
fi
end_scenario

echo "=== E2E 13-oneclick-toolfail: dev tools fail -> not 'every check passed' ==="
E2E_NOARGS=1 \
run_scenario "oneclick-toolfail" '{"installed":[],"online":"utf16","devtools_fail":true}' "[
  [\"Install which distro [1]: \", \"\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [\"or type n to cancel: \", \"\"],
  [\"Dev-tools setup reported an error\", null], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    grep -qF 'every check passed' "$OUT" && bad "claims every check passed" || ok
    has 'Setup finished, with the warnings above.'
fi
end_scenario

echo "=== E2E 13-oneclick-menu: typing 0 at the distro prompt returns to the classic menu ==="
E2E_NOARGS=1 run_scenario oneclick-menu '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"0\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has '1.  Install a Linux distro'
has '0.  Exit'
[ -z "$(calls installs)" ] && ok || bad "typing 0 installed [$(calls installs)]"
end_scenario

echo "=== E2E 13-oneclick-offline: no live list -> full fallback catalog, still works ==="
E2E_NOARGS=1 run_scenario oneclick-offline '{"installed":[],"online":"fail"}' "[
  [\"Install which distro [1]: \", \"\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ],
  [\"Press Enter to start, or type n to cancel: \", \"\"],
  [\"Registration complete.\", null], [\"Running setup-dev-tools.sh\", null],
  [\"Dev-tools setup finished.\", null], [\"Setup finished and every check passed.\", null],
  [\"Setup finished. What next?\", null], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has '[offline list, cached 2026-12-28]'
has 'Recommended: 1.  Ubuntu'
has '1.  Ubuntu'
[ "$(calls installs)" = "Ubuntu" ] && ok || bad "installed [$(calls installs)], want Ubuntu"
end_scenario

echo "=== E2E 13-oneclick-cancel: n at the summary -> nothing installed ==="
E2E_NOARGS=1 run_scenario oneclick-cancel '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ],
  [\"Press Enter to start, or type n to cancel: \", \"n\"],
  [\"Nothing was installed.\", null], [$KEY, \"\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has 'Nothing was installed.'
[ -z "$(calls installs)" ] && ok || bad "cancel installed [$(calls installs)]"
[ "$(calls fwdcount)" = "0" ] && ok || bad "cancel still forwarded credentials to $(calls fwdcount) call(s)"
end_scenario

echo "=== E2E 13-oneclick-warn: preflight warning prints and continues, no question ==="
WSL_SETUP_PREFLIGHT_VMP=Disabled WSL_SETUP_PREFLIGHT_HV=False WSL_SETUP_PREFLIGHT_FW=False E2E_NOARGS=1 \
run_scenario oneclick-warn '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"],
  [$USER, \"dev\"], [\"@PASSWORD\", $PWJ],
  [\"Press Enter to start, or type n to cancel: \", \"\"],
  [\"Registration complete.\", null], [\"Running setup-dev-tools.sh\", null],
  [\"Setup finished. What next?\", null], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
has "[WARN] Virtualization is turned off in this PC's BIOS/UEFI setup."
grep -qF 'Continue anyway?' "$OUT" && bad "one-click asked the preflight question" || ok
[ "$(calls installs)" = "Ubuntu" ] && ok || bad "installed [$(calls installs)] after a warning"
end_scenario

echo "=== E2E 13-oneclick-restart: first WSL install -> features on, restart, nothing typed yet ==="
WSL_SETUP_PREFLIGHT_VMP=Disabled WSL_SETUP_PREFLIGHT_HV=False WSL_SETUP_PREFLIGHT_FW=True E2E_NOARGS=1 \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-one" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-one" \
run_scenario oneclick-restart '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"], [$OFFER, \"y\"],
  [\"Windows restarts in 30 seconds.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    has 'Turning on the Windows features WSL needs ...'
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username before the restart" || ok
    [ -z "$(calls installs)" ] && ok || bad "installed [$(calls installs)] before the restart"
    grep -qF '" /resume Ubuntu /oneclick"' "$WORK/runonce-one" 2>/dev/null && ok || bad "RunOnce entry [$(cat "$WORK/runonce-one" 2>/dev/null)]"
fi
end_scenario

echo "=== E2E 13-oneclick-pending: restart already due -> offered before the account; n -> classic menu ==="
WSL_SETUP_PREFLIGHT_VMP=EnablePending WSL_SETUP_PREFLIGHT_HV=True WSL_SETUP_PREFLIGHT_FW=True E2E_NOARGS=1 \
WSL_SETUP_RUNONCE_FILE="$WORK/runonce-pend" WSL_SETUP_SHUTDOWN_EXE="$FAKE_SD" E2E_SD_LOG="$WORK/sd-pend" \
run_scenario oneclick-pending '{"installed":[],"online":"utf16"}' "[
  [\"Install which distro [1]: \", \"\"], [$OFFER, \"n\"], [$KEY, \"\"],
  [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    grep -qF 'New Linux username' "$OUT" && bad "asked for a username before the restart" || ok
    [ ! -e "$WORK/sd-pend" ] && ok || bad "shutdown run although declined"
fi
end_scenario

echo "=== E2E 13-oneclick-resume: /resume Ubuntu /oneclick -> one-click to the end, features not tried again ==="
E2E_ARGS="/resume Ubuntu /oneclick" WSL_SETUP_PREFLIGHT_VMP=Disabled WSL_SETUP_PREFLIGHT_HV=True WSL_SETUP_PREFLIGHT_FW=True \
run_scenario oneclick-resume '{"installed":[],"online":"utf16"}' "[
  [\"now? [y/n]: \", \"y\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ],
  [\"Press Enter to start, or type n to cancel: \", \"\"],
  [\"Registration complete.\", null], [\"Running setup-dev-tools.sh\", null],
  [\"Setup finished. What next?\", null], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
if [ "${SKIPPED:-0}" != 1 ]; then
    grep -qF 'Turning on the Windows features' "$OUT" && bad "features tried again after the restart" || ok
    has 'Setup finished and every check passed.'
    [ "$(calls installs)" = "Ubuntu" ] && ok || bad "installed [$(calls installs)]"
fi
end_scenario

echo "=== E2E 13-features-old: old wsl.exe without --no-distribution -> the usual install ==="
WSL_SETUP_PREFLIGHT_VMP=Disabled WSL_SETUP_PREFLIGHT_HV=False WSL_SETUP_PREFLIGHT_FW=True \
run_scenario features-old '{"installed":[],"online":"utf16","old_wsl":true}' "[
  [$MENU, \"1\"], [$MENU, \"6\"], [$USER, \"dev\"], [\"@PASSWORD\", $PWJ], [$SUDOQ, \"\"],
  [\"Registration complete.\", null], [$KEY, \"\"], [$DEV, \"n\"], [$MENU, \"0\"], [\"Done.\", null], [$KEY, \"\"]]"
[ "$(calls installs)" = "Ubuntu-24.04" ] && ok || bad "installed [$(calls installs)]"
end_scenario

echo
echo "============================================"
echo " E2E RESULTS: $pass passed, $fail failed"
echo "============================================"
[ "$fail" -eq 0 ]
