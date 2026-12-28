#!/usr/bin/env python3
"""run_real_wsl.py - run the REAL wsl-setup.bat against REAL WSL: Microsoft's
wsl.exe and a real Linux distro. Nothing is faked. Round 1 picks WSL_DISTRO
(default Debian) from the live menu, so the .bat really runs
`wsl --install -d Debian --no-launch --web-download` and waits for it; round 2
runs the .bat again and takes the "already installed" path. The CI job uses
Vampire/setup-wsl first, to make sure WSL itself works on the runner and so
another distro is registered (the .bat must take over the machine default).

Checked inside the distro afterwards: the account exists, its password hash
matches exactly what was typed (cmd/PowerShell special characters included),
passwordless sudo works, wsl.conf makes it the default user, the distro is
the machine default, and no temp script is left in /tmp. Then the .bat runs a
second time on the same distro (idempotent re-run), this time answering "y"
to the dev-tools prompt, so setup-dev-tools.sh really installs nvm/Node,
Docker and gh; those, the docker group and wsl.conf are checked as well.

Reuses the real-console driver from run_e2e_windows.py. Like that script it
refuses to run unless E2E_WINDOWS_CI=1: it creates a sudo-enabled account in
whichever distro WSL_DISTRO names - CI machines only.
"""
import base64, glob, os, re, subprocess, sys, tempfile, winreg

import run_e2e_windows as base  # exits unless E2E_WINDOWS_CI=1
from run_e2e_windows import Console, REPO, LXSS

USER = "dev"
PW = 'P@ss!w^rd %x% "q"'
MENU, UPROMPT, KEY = "Choose an option: ", "New Linux username: ", "Press any key"
PWD1, PWD2 = "New Linux password", "Confirm password"
DEV = "[y/n]: "

passed = failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"  FAIL: {msg}", flush=True)


def registered():
    names = []
    try:
        k = winreg.OpenKey(winreg.HKEY_CURRENT_USER, LXSS)
    except OSError:
        return names
    i = 0
    while True:
        try:
            sub = winreg.EnumKey(k, i); i += 1
        except OSError:
            break
        with winreg.OpenKey(k, sub) as sk:
            try:
                names.append(winreg.QueryValueEx(sk, "DistributionName")[0])
            except OSError:
                pass
    return names


def wsl(distro, user, *argv, env=None):
    """wsl.exe --exec: argv goes to the program directly, no Linux shell."""
    e = dict(os.environ)
    e.update(env or {})
    e["WSL_UTF8"] = "1"
    r = subprocess.run(["wsl.exe", "-d", distro, "-u", user, "--exec", *argv],
                       capture_output=True, env=e, timeout=120)
    return r.returncode, r.stdout.decode("utf-8", "replace").replace("\0", "").strip()


def menu_number(distro):
    """The menu shows friendly names only; map them back via list-distros.ps1,
    which is what the .bat itself parsed."""
    r = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                        os.path.join(REPO, "list-distros.ps1")], capture_output=True, text=True, timeout=120)
    rows = [l.split("|", 1) for l in r.stdout.splitlines() if "|" in l]
    if not rows:  # the .bat would have shown its fixed fallback menu
        rows = [["Ubuntu", "Ubuntu - latest LTS"], ["Debian", "Debian"]]
    for i, (name, _friendly) in enumerate(rows, 1):
        if name.lower() == distro.lower():
            return str(i)
    sys.exit(f"{distro} is not in the menu {rows} - pick a distribution that wsl --list --online offers")


def run_bat(distro, round_name, dev_tools=False):
    was_installed = distro.lower() in [n.lower() for n in registered()]
    print(f"=== REAL WSL {round_name}: wsl-setup.bat, {distro} "
          f"{'already registered' if was_installed else 'not installed yet'} ===", flush=True)
    num = menu_number(distro)
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/menu"], REPO, dict(os.environ))
    dev = ([[DEV, "y"], ["Dev-tools setup finished.", None], [KEY, ""]] if dev_tools else [[DEV, "n"]])
    err = con.drive([
        [MENU, "1"], [MENU, num], [UPROMPT, USER], [PWD1, PW], [PWD2, PW], ["sudo mode [1]: ", ""],
        ["Registration complete.", None], [KEY, ""]] + dev + [
        # Post-install menu, 1 = Start WSL now: a real shell as the new user;
        # after `exit` the menu is back and 0 leaves.
        [MENU, "1"], ["$ ", "echo MARK-$((6*7))-$(id -un)", 180], [f"MARK-42-{USER}", "exit", 60],
        [MENU, "0", 60], ["Done.", None, 60], [KEY, "", 60]])
    out = con.text()
    log = os.path.join(tempfile.gettempdir(), f"real-wsl-{round_name}.txt")
    open(log, "w", encoding="utf-8").write(out)
    before = failed
    check(err is None, f"driver: {err}")
    if err:
        print(f"----- {round_name} console tail -----\n{out[-3000:]}\n-----", flush=True)
    check(f"MARK-42-{USER}" in out, f"'Start WSL now' did not open a shell as {USER}")
    check(out.count("Setup finished. What next?") == 2, "post-install menu did not come back after the shell")
    if was_installed:
        check("is already installed - skipping install," in out, "not detected as already installed")
    else:
        check("Installing " in out and "already installed - skipping install" not in out, "did not run the install")
        # Real lookups on a PC where WSL 2 works: checked, and no warning.
        check("Checking that this PC can run WSL 2 ..." in out, "preflight did not run before the install")
        check("Continue anyway?" not in out, "preflight warned on a PC that runs WSL 2")
        check(distro.lower() in [n.lower() for n in registered()], f"{distro} not registered after the install")
    for s in (f'[OK] User "{USER}" is registered in', f'[OK] "{USER}" is set as the default user',
              '[OK] Typing "wsl" in any cmd/PowerShell window now logs straight'):
        check(s in out, f"console lacks {s!r}")
    check("[ERROR]" not in out and "[WARN]" not in out, "console shows an [ERROR] or [WARN]")
    # WSL itself is reported before the menu, and its state shown after setup:
    # the * in `wsl --list --verbose` marks the machine default.
    check("[OK] WSL is installed - " in out, "startup WSL check did not report WSL as installed")
    check("WSL status after setup" in out and re.search(r"(?m)^\*\s+" + re.escape(distro) + r"\s", out),
          f"post-setup summary does not show {distro} as the default distro")
    return failed > before, out


def check_distro(distro):
    rc, o = wsl(distro, "root", "getent", "passwd", USER)
    check(rc == 0 and o.startswith(USER + ":"), f"getent passwd {USER}: rc={rc} {o!r}")
    # The stored hash must verify against exactly the typed password.
    perl = ("my @p = getpwnam($ENV{U}); my $h = $p[1]; "
            "exit((length($h) > 1 && crypt($ENV{PWCHK}, $h) eq $h) ? 0 : 1)")
    rc, o = wsl(distro, "root", "perl", "-e", perl,
                env={"U": USER, "PWCHK": PW, "WSLENV": "U:PWCHK"})
    check(rc == 0, f"password hash does not match the typed password (rc={rc} {o!r})")
    rc, o = wsl(distro, USER, "sudo", "-n", "id", "-u")
    check(rc == 0 and o == "0", f"passwordless sudo: rc={rc} {o!r}")
    rc, o = wsl(distro, "root", "cat", "/etc/sudoers.d/" + USER)
    check(o == f"{USER} ALL=(ALL) NOPASSWD:ALL", f"sudoers file: {o!r}")
    rc, o = wsl(distro, "root", "sh", "-c", "ls -A /tmp | grep '^wsl_setup_' || true")
    check(o == "", f"temp scripts left in /tmp: {o!r}")
    r = subprocess.run(["wsl.exe", "-d", distro, "--exec", "whoami"], capture_output=True,
                       env=dict(os.environ, WSL_UTF8="1"), timeout=120)
    check(r.stdout.decode("utf-8", "replace").replace("\0", "").strip() == USER, f"default user is not {USER}")
    r = subprocess.run(["wsl.exe", "--exec", "whoami"], capture_output=True,
                       env=dict(os.environ, WSL_UTF8="1"), timeout=120)
    check(r.stdout.decode("utf-8", "replace").replace("\0", "").strip() == USER, "plain `wsl` does not open as the new user")


def check_dev_tools(distro):
    """setup-dev-tools.sh really ran in the distro, as the new user."""
    rc, o = wsl(distro, USER, "bash", "-c", ". ~/.nvm/nvm.sh && node -v")
    check(rc == 0 and o.startswith("v"), f"node via nvm: rc={rc} {o!r}")
    for tool in ("gh", "docker"):
        rc, o = wsl(distro, USER, tool, "--version")
        check(rc == 0, f"{tool} --version: rc={rc} {o!r}")
    rc, o = wsl(distro, "root", "id", "-nG", USER)
    check("docker" in o.split(), f"{USER} not in the docker group: {o!r}")
    # Both scripts write wsl.conf; neither may clobber the other's key.
    rc, o = wsl(distro, "root", "cat", "/etc/wsl.conf")
    lines = [l.strip() for l in o.splitlines()]
    check(f"default={USER}" in lines and "systemd=true" in lines, f"wsl.conf lost a key: {o!r}")


def check_auto(distro):
    """/auto on the distro set up above: the real self-check, with real tools."""
    print(f"=== REAL WSL auto: /auto {distro} /user {USER}, then the self-check ===", flush=True)
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/auto", distro, "/user", USER],
                  REPO, dict(os.environ, WSL_SETUP_PASS_B64=base64.b64encode(PW.encode()).decode()))
    err = con.drive([["Verifying the setup", None, 900]])
    out = con.text()
    tail = out[out.find("Verifying the setup"):] if err is None else out[-3000:]
    print(tail, flush=True)   # always: which checks only warn on a real PC
    check(err is None, f"driver: {err}")
    for s in ("[OK] node answers", "[OK] docker answers", "[OK] gh answers", f"[OK] wsl opens as {USER}"):
        check(s in tail, f"self-check lacks {s!r}")
    check("[FAIL]" not in tail and "[ERROR]" not in tail, "the self-check failed a working distro")
    check(KEY not in out, "auto mode waited for a key")
    return out


def check_sudo_password(distro):
    """/sudo password: real sudo refuses without the password, accepts it, and
    a re-run switches back."""
    print("=== REAL WSL sudo: /auto ... /sudo password, then back ===", flush=True)
    for extra, want in ((("/sudo", "password"), "[OK] sudo asks for the password, as chosen"),
                        ((), f"[OK] passwordless sudo works for {USER}")):
        con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/auto", distro, "/user", USER,
                       "/tools", "no", *extra], REPO,
                      dict(os.environ, WSL_SETUP_PASS_B64=base64.b64encode(PW.encode()).decode()))
        err = con.drive([["Verifying the setup", None, 300]])
        out = con.text()
        check(err is None and want in out and "[FAIL]" not in out, f"{extra}: {err} {out[-1500:]}")
        rc, o = wsl(distro, USER, "sudo", "-n", "id", "-u")
        check((rc != 0) if extra else (rc == 0 and o == "0"), f"sudo -n after {extra}: rc={rc} {o!r}")
        rc, o = wsl(distro, USER, "sh", "-c", 'printf "%s\\n" "$P" | sudo -S -k id -u', env={"P": PW, "WSLENV": "P"})
        check(rc == 0 and o.endswith("0"), f"sudo with the password after {extra}: rc={rc} {o!r}")


def check_system_account(distro):
    """A system account as /user is refused and stays exactly as it was."""
    print("=== REAL WSL system account: /user daemon ===", flush=True)
    state = lambda: [wsl(distro, "root", "sh", "-c", c)[1] for c in ("grep ^daemon: /etc/shadow", "cat /etc/wsl.conf", "ls /etc/sudoers.d")]
    before = state()
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/auto", distro, "/user", "daemon", "/tools", "no"], REPO,
                  dict(os.environ, WSL_SETUP_PASS_B64=base64.b64encode(PW.encode()).decode()))
    err = con.drive([["Creating the Linux user failed", None, 300]])
    out = con.text()
    check(err is None and '"daemon" is a system account' in out, f"not refused: {err} {out[-1500:]}")
    check(before[0].startswith("daemon:") and state() == before, f"something changed: {before} -> {state()}")


def check_launcher():
    """The shipped start.bat opens the default distro as the new user.
    (The runner is already admin, so its UAC branch is not exercised here.)"""
    print("=== REAL WSL launcher: start.bat ===", flush=True)
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "start.bat")], REPO, dict(os.environ))
    err = con.drive([["$ ", "id -un; echo MARK-$((6*7))"], ["MARK-42", "exit"]])
    out = con.text()
    check(err is None, f"launcher driver: {err}")
    lines = [l.strip() for l in out.splitlines()]
    check(USER in lines, f"start.bat did not open a shell as {USER}: {out[-400:]!r}")
    check("[ERROR]" not in out, f"start.bat reported an error: {out[-400:]!r}")


def check_diag(distro):
    """Main menu 3 against real WSL: the report shows the real version, the
    distro as the default, and a clean start of it - and no password."""
    print("=== REAL WSL diagnostics report: menu 3 ===", flush=True)
    for old in glob.glob(os.path.join(REPO, "wsl-setup-report-*.txt")):
        os.remove(old)
    env = dict(os.environ, WSL_SETUP_DIAG_NO_OPEN="1")
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/menu"], REPO, env)
    err = con.drive([[MENU, "3"], ["Report saved: ", None, 300], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]])
    out = con.text()
    check(err is None, f"diag driver: {err}")
    reports = glob.glob(os.path.join(REPO, "wsl-setup-report-*.txt"))
    check(len(reports) == 1, f"want 1 report next to the .bat, found {reports}")
    rep = open(reports[0], encoding="utf-8-sig").read() if reports else ""
    for r in reports:
        os.remove(r)
    if err or len(reports) != 1:
        print(f"----- diag console tail -----\n{out[-3000:]}\n-----", flush=True)
    for want in ("--- wsl --version (exit code 0) ---", "--- wsl --status (exit code 0) ---",
                 "--- wsl -- true (exit code 0) ---", "Administrator: yes", "Windows Subsystem for Linux: Enabled"):
        check(want in rep, f"report lacks {want!r}")
    check(re.search(r"(?m)^\* " + re.escape(distro) + r"   \(WSL 2, state \d+\)", rep) is not None,
          f"report does not list {distro} as the default WSL 2 distro")
    check(re.search(r"\d+\.\d+\.\d+", rep.split("--- wsl --version", 1)[-1][:200]) is not None,
          "no version number after wsl --version (output not decoded?)")
    check("\0" not in rep, "NUL characters in the report")
    check(PW not in rep and base64.b64encode(PW.encode()).decode() not in rep, "the password is in the report")


def check_manage(distro):
    """Main menu 4 against real WSL: back up, remove, then restore the backup
    with the command the tool prints. The account and files must survive."""
    print("=== REAL WSL manage: menu 4, backup -> remove -> wsl --import ===", flush=True)
    folder = tempfile.mkdtemp(prefix="wsl backup ")
    rc, _ = wsl(distro, USER, "sh", "-c", "echo keep-me > ~/marker")
    check(rc == 0, "could not write the marker file")
    r = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", os.path.join(REPO, "manage.ps1"),
                        "-Action", "List"], capture_output=True, text=True, timeout=120)
    m = re.search(r"(?m)^\s*(\d+)\.  " + re.escape(distro) + r"   \(WSL 2, default\)", r.stdout)
    check(m is not None, f"{distro} is not listed as the default: {r.stdout!r}")
    if not m:
        return
    num, delete = m.group(1), "or press Enter to cancel: "
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/menu"], REPO, dict(os.environ))
    err = con.drive([
        [MENU, "4"], [MENU, num], [MENU, "2"], ["is now the default", None], [KEY, ""],
        [MENU, num], [MENU, "3"], ["Save the backup in: ", folder], ["Backup saved: ", None, 900], [KEY, ""],
        [MENU, num], [MENU, "4"], [delete, distro.upper()], ["nothing was removed", None], [KEY, ""],
        [MENU, num], [MENU, "4"], [delete, distro], ["everything in it was removed", None, 300], [KEY, ""],
        [MENU, "0"], [MENU, "0"], ["Done.", None], [KEY, ""]])
    out = con.text()
    check(err is None, f"manage driver: {err} {out[-2500:]}")
    check(distro not in registered(), f"{distro} is still registered")
    tars = glob.glob(os.path.join(folder, "*.tar"))
    check(len(tars) == 1 and os.path.getsize(tars[0]) > 50_000_000, f"backup files {os.listdir(folder)}")
    if err or len(tars) != 1:
        return
    r = subprocess.run(["wsl.exe", "--import", distro, os.path.join(folder, distro), tars[0]], capture_output=True, timeout=900)
    check(r.returncode == 0, f"wsl --import: {r.returncode} {r.stdout!r} {r.stderr!r}")
    r = subprocess.run(["wsl.exe", "-d", distro, "--exec", "sh", "-c", "id -un; cat ~/marker"], capture_output=True, timeout=300)
    check(r.stdout.decode("utf-8", "replace").split() == [USER, "keep-me"], f"restored distro: {r.stdout!r} {r.stderr!r}")


def check_legacy(distro):
    """A distro Microsoft offers only as an app package: wsl.exe --no-launch
    does not register it, install-distro.ps1 has to."""
    print(f"=== REAL WSL legacy: /auto {distro} ===", flush=True)
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat"), "/auto", distro, "/user", USER, "/tools", "no"], REPO,
                  dict(os.environ, WSL_SETUP_PASS_B64=base64.b64encode(PW.encode()).decode()))
    err = con.drive([["Verifying the setup", None, 900]])
    out = con.text()
    check(err is None and "[FAIL]" not in out and "[ERROR]" not in out, f"{distro}: {err} {out[-3000:]}")
    check(distro in registered(), f"{distro} is not registered: {registered()}")
    rc, o = wsl(distro, USER, "id", "-un")
    check(rc == 0 and o == USER, f"{distro}: id -un: rc={rc} {o!r}")


def check_oneclick(distro):
    """No arguments, Enter for the recommended distro, a username, a password:
    then the first `wsl` must be a plain shell. Ubuntu ships a first-run script
    that WSL starts at that moment (provisioning text, a metrics question)."""
    print(f"=== REAL WSL one-click: {distro} ===", flush=True)
    con = Console(["cmd.exe", "/c", os.path.join(REPO, "wsl-setup.bat")], REPO, dict(os.environ))
    err = con.drive([
        ["Install which distro [1]: ", ""], [UPROMPT, USER], [PWD1, PW], [PWD2, PW],
        ["Press Enter to start, or type n to cancel: ", ""], ["Dev-tools setup finished.", None],
        ["Setup finished", None, 300], [MENU, "0"], ["Done.", None], [KEY, ""]])
    out = con.text()
    print(out[out.find("Verifying the setup"):] if err is None else out[-4000:], flush=True)
    check(err is None, f"driver: {err}")
    check("[ERROR]" not in out and "[FAIL]" not in out, "console shows an [ERROR] or [FAIL]")
    check(distro in registered(), f"{distro} is not registered: {registered()}")
    check_distro(distro)
    check_dev_tools(distro)
    print("=== REAL WSL one-click: the first wsl ===", flush=True)
    con = Console(["wsl.exe"], REPO, dict(os.environ))
    err = con.drive([["$ ", "id -un; echo MARK-$((6*7))", 180], ["MARK-42", "exit", 60]])
    out = con.text()
    print(out[-2500:], flush=True)
    check(err is None and USER in [l.strip() for l in out.splitlines()], f"no shell as {USER}: {err}")
    for s in ("Provisioning", "opt-in", "Create a default"):
        check(s not in out, f"the first wsl shows {s!r}")


def main():
    distro = os.environ.get("WSL_DISTRO", "Debian")
    print(f"registered before the test: {registered()}", flush=True)
    # WSL_ONECLICK_DISTRO: only this check, in its own CI job too.
    oneclick = os.environ.get("WSL_ONECLICK_DISTRO")
    if oneclick:
        check(oneclick not in registered(), f"{oneclick} is there already - nothing would be tested")
        check_oneclick(oneclick)
        print(f"\n REAL WSL RESULTS: {passed} passed, {failed} failed", flush=True)
        sys.exit(1 if failed else 0)
    # WSL_LEGACY_DISTRO: only this check, in its own CI job (see test.yml).
    legacy = os.environ.get("WSL_LEGACY_DISTRO")
    if legacy:
        check(legacy not in registered(), f"{legacy} is there already - nothing would be tested")
        # What the .bat runs on a PC without WSL. Here the features are on
        # already: this only proves that the real wsl.exe takes the command.
        r = subprocess.run(["wsl.exe", "--install", "--no-distribution"], capture_output=True, timeout=300)
        check(r.returncode == 0, f"wsl --install --no-distribution: {r.returncode} {r.stdout!r}")
        check_legacy(legacy)
        print(f"\n REAL WSL RESULTS: {passed} passed, {failed} failed", flush=True)
        sys.exit(1 if failed else 0)
    shown = []
    for rnd in ("first-run", "re-run"):
        dev_tools = rnd == "re-run"   # round 2 also installs the dev tools for real
        broke, out = run_bat(distro, rnd, dev_tools)
        check_distro(distro)
        if dev_tools:
            before = failed
            check_dev_tools(distro)
            broke = broke or failed > before
        if broke:
            shown.append((rnd, out))
    check_auto(distro)
    check_sudo_password(distro)
    check_system_account(distro)
    check_launcher()
    check_diag(distro)
    check_manage(distro)
    for rnd, out in shown:
        print(f"----- {rnd} console -----\n{out}\n-----")
    print(f"\n REAL WSL RESULTS: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
