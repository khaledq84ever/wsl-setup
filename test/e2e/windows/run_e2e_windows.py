#!/usr/bin/env python3
"""run_e2e_windows.py - run the REAL wsl-setup.bat on REAL Windows: Microsoft's
cmd.exe and Windows PowerShell 5.1, inside a real console (ConPTY via
pywinpty), typing answers when each prompt appears. Only wsl.exe is faked
(WslShim.cs -> ../fake_windows.py); the registry check, fltmc, Read-Host,
the build-number check and every PowerShell script run for real.

This is the counterpart of ../run-e2e.sh (Wine). Unlike Wine it can also
check the menu text itself.

It hides C:\\Windows\\System32\\wsl.exe for the duration (so nothing can reach
the real one) and therefore refuses to run unless E2E_WINDOWS_CI=1 - meant
for throwaway CI machines, not your PC.

Needs: Windows, Python 3 with pywinpty, Git for Windows (bash).
"""
import base64, glob, json, os, re, shutil, subprocess, sys, tempfile, threading, time, uuid, winreg

if os.environ.get("E2E_WINDOWS_CI") != "1":
    sys.exit("refusing to run: set E2E_WINDOWS_CI=1 (this test hides System32\\wsl.exe; CI machines only)")

from winpty import PTY, PtyProcess  # pip install pywinpty

HERE = os.path.dirname(os.path.abspath(__file__))
E2E = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(E2E))
FAKE = os.path.join(E2E, "fake_windows.py")
SYS_WSL = os.path.join(os.environ["SystemRoot"], "System32", "wsl.exe")
LXSS = r"Software\Microsoft\Windows\CurrentVersion\Lxss"
STEP_TIMEOUT = float(os.environ.get("E2E_STEP_TIMEOUT", "180"))
# An OSC (window title etc.) ends at BEL or at ST (ESC \\) and never spans
# another ESC: matching "up to the next BEL" let one ST-terminated title
# swallow all console text up to the BEL in a later bash prompt.
ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[=>()][0-9A-Za-z]?")

# The .bat runs from a folder named the way a second download of the repo zip
# is, plus an ampersand and an exclamation mark: spaces, brackets and & are
# special to cmd outside quotes, and ! is dropped by delayed expansion.
APPDIR = "wsl-setup-main (1) & co!"

passed = failed = 0
SCEN = ""


def ok():
    global passed
    passed += 1


def bad(msg):
    global failed
    failed += 1
    print(f"  FAIL [{SCEN}]: {msg}", flush=True)


def find_bash():
    for c in (os.environ.get("E2E_BASH"), r"C:\Program Files\Git\bin\bash.exe"):
        if c and os.path.exists(c):
            return c
    sys.exit("Git Bash not found (set E2E_BASH)")


def build_shim(bindir):
    csc = os.path.join(os.environ["SystemRoot"], r"Microsoft.NET\Framework64\v4.0.30319\csc.exe")
    subprocess.run([csc, "/nologo", "/out:" + os.path.join(bindir, "wsl.exe"),
                    os.path.join(HERE, "WslShim.cs")], check=True)


def hide_system_wsl():
    """Rename System32\\wsl.exe away so every lookup lands on the fake.
    Returns the hidden path (or None if there was nothing to hide)."""
    if not os.path.exists(SYS_WSL):
        return None
    hidden = SYS_WSL + ".e2e-hidden"
    subprocess.run(["takeown", "/f", SYS_WSL], check=True, capture_output=True)
    subprocess.run(["icacls", SYS_WSL, "/grant", "Administrators:F"], check=True, capture_output=True)
    os.replace(SYS_WSL, hidden)
    return hidden


def clear_fake_lxss():
    try:
        k = winreg.OpenKey(winreg.HKEY_CURRENT_USER, LXSS, 0, winreg.KEY_ALL_ACCESS)
    except OSError:
        return
    subs = []
    i = 0
    while True:
        try:
            subs.append(winreg.EnumKey(k, i)); i += 1
        except OSError:
            break
    for sname in subs:
        sk = winreg.OpenKey(k, sname)
        try:
            fake = winreg.QueryValueEx(sk, "E2EFake")[0] == 1
        except OSError:
            fake = False
        winreg.CloseKey(sk)
        if fake:
            winreg.DeleteKey(k, sname)
    winreg.CloseKey(k)


def pre_register(name):
    k = winreg.CreateKey(winreg.HKEY_CURRENT_USER, LXSS + "\\{" + str(uuid.uuid4()) + "}")
    winreg.SetValueEx(k, "DistributionName", 0, winreg.REG_SZ, name)
    winreg.SetValueEx(k, "E2EFake", 0, winreg.REG_DWORD, 1)
    winreg.SetValueEx(k, "RunOOBE", 0, winreg.REG_DWORD, 1)
    winreg.CloseKey(k)


def run_oobe():
    """{distro: RunOOBE} of the fake registrations: 1 = its own first-run script is still due."""
    got = {}
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, LXSS) as k:
        for i in range(winreg.QueryInfoKey(k)[0]):
            with winreg.OpenKey(k, winreg.EnumKey(k, i)) as sk:
                try:
                    got[winreg.QueryValueEx(sk, "DistributionName")[0]] = winreg.QueryValueEx(sk, "RunOOBE")[0]
                except OSError:
                    pass
    return got


class Console:
    """The .bat in a real console. text() is everything shown, ANSI stripped."""

    def __init__(self, cmdline, cwd, env):
        if isinstance(cmdline, str):
            # Exactly this command line (a RunOnce entry): PtyProcess.spawn
            # would split it and quote it again. "<exe>" <rest, untouched>
            exe, rest = cmdline[1:].split('"', 1)
            pty = PTY(220, 60)
            pty.spawn(exe, cwd=cwd, env="".join(f"{k}={v}\0" for k, v in env.items()), cmdline=rest)
            self.p = PtyProcess(pty)
        else:
            self.p = PtyProcess.spawn(cmdline, cwd=cwd, env=env, dimensions=(60, 220))
        self.raw = []
        self.lock = threading.Lock()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while True:
            try:
                chunk = self.p.read(4096)
            except EOFError:
                return
            except Exception:
                if not self.p.isalive():
                    return
                time.sleep(0.05); continue
            with self.lock:
                self.raw.append(chunk)

    def text(self):
        with self.lock:
            t = "".join(self.raw)
        return ANSI.sub("", t).replace("\r", "")

    def drive(self, steps):
        pos = 0
        for expect, answer, *limit in steps:   # optional 3rd item: this step's own timeout
            deadline = time.time() + (limit[0] if limit else STEP_TIMEOUT)
            while True:
                t = self.text()
                i = t.find(expect, pos)
                if i >= 0:
                    pos = i + len(expect)
                    break
                if not self.p.isalive():
                    time.sleep(0.5)
                    return f"script exited while waiting for {expect!r}"
                if time.time() > deadline:
                    self.p.terminate(force=True)   # never leave a console running behind a failed step
                    return f"timed out waiting for {expect!r}"
                time.sleep(0.05)
            if answer is None:
                continue
            time.sleep(0.3)
            self.p.write(answer + "\r")
        deadline = time.time() + STEP_TIMEOUT
        while self.p.isalive() and time.time() < deadline:
            time.sleep(0.2)
        if self.p.isalive():
            self.p.terminate(force=True)
            return "script did not exit after the last answer"
        time.sleep(0.5)
        return None


def run_scenario(name, state, steps, work, bindir, bash, bat="wsl-setup.bat", args=None, extra_env=None, appdir=APPDIR):
    # Every scenario drives the classic menu unless it passes args itself;
    # args=() really starts the .bat with none (the one-click scenarios).
    if args is None:
        args = ("/menu",) if bat == "wsl-setup.bat" else ()
    global SCEN
    SCEN = name
    st = os.path.join(work, name)
    app = os.path.join(st, appdir)
    os.makedirs(os.path.join(st, "req"))
    os.makedirs(app)
    for f in os.listdir(REPO):
        if f.endswith((".bat", ".sh", ".ps1")):
            shutil.copy(os.path.join(REPO, f), app)
    json.dump(state, open(os.path.join(st, "state.json"), "w"))
    open(os.path.join(st, "calls.jsonl"), "w").close()
    clear_fake_lxss()
    for d in state.get("installed", []):
        pre_register(d)
    env = dict(os.environ)
    env.update({"E2E_STATE": st, "E2E_PYTHON": sys.executable, "E2E_FAKE": FAKE, "E2E_BASH": bash,
                "PATH": bindir + os.pathsep + os.environ["PATH"]})
    env.update(extra_env or {})
    # A list, not a string: pywinpty quotes each argument itself. The .bat is
    # named without its folder (the console starts in it): `cmd /c "<path>"`
    # drops the quotes when the path has an & in it, which a double-click
    # (cmd /c ""<path>" ") does not do. %~dp0 is still the full path.
    con = Console(["cmd.exe", "/c", bat, *args], app, env)
    err = con.drive(steps)
    out = con.text()
    if err:
        print("  --- console output ---\n" + out[-3000:] + "\n  ---", flush=True)
    open(os.path.join(st, "out.txt"), "w", encoding="utf-8").write(out)
    if err:
        bad("driver: " + err)
    return st, out


def calls(st):
    return [json.loads(l) for l in open(os.path.join(st, "calls.jsonl"))]


def installs(st):
    return [c["argv"][c["argv"].index("-d") + 1] for c in calls(st) if c["argv"][:2] == ["--install", "-d"]]


def leak(st):
    cs = calls(st)
    idx = [i for i, c in enumerate(cs)
           if c["argv"][-2:-1] == ["bash"] and c["argv"][-1].startswith("/tmp/wsl_setup_user.")]
    if not idx:
        return "NO-SETUP-CALL"
    others = [c for i, c in enumerate(cs) if i not in idx
              and ("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"])]
    if others:
        return f"LEAK {others[:1]}"
    return "ok" if all("PASS_B64" in cs[i]["forwarded"] for i in idx) else "NOT-FORWARDED"


def read(path):
    try:
        return open(path, encoding="utf-8").read()
    except OSError:
        return ""


def check(cond, msg):
    ok() if cond else bad(msg)


def main():
    work = tempfile.mkdtemp(prefix="wsl-e2e-")
    bindir = os.path.join(work, "bin")
    os.makedirs(bindir)
    bash = find_bash()
    build_shim(bindir)
    hidden = hide_system_wsl()
    PW = 'P@ss!w^rd %x% "q"'
    MENU, USER, KEY = "Choose an option: ", "New Linux username: ", "Press any key"
    PWD1, PWD2 = "New Linux password", "Confirm password"
    SUDOQ = "sudo mode [1]: "
    DEV = "[y/n]: "
    GO = "Continue anyway? [y/n]: "
    OFFER = "Restart now and continue automatically? [y/n]: "
    # resume.ps1's restart and RunOnce entry go to stand-ins: a shutdown.exe
    # that records its arguments, and a test key instead of the real RunOnce.
    fake_sd = os.path.join(work, "fake-shutdown.cmd")
    with open(fake_sd, "w") as f:
        f.write('@echo %*> "%E2E_SD_LOG%"\r\n@if "%E2E_SD_RC%"=="" (exit /b 0) else exit /b %E2E_SD_RC%\r\n')
    RUNONCE = r"Software\wsl-setup-e2e-runonce"
    def resume_env(tag, **more):
        e = {"WSL_SETUP_RUNONCE_KEY": "HKCU:\\" + RUNONCE, "WSL_SETUP_SHUTDOWN_EXE": fake_sd,
             "E2E_SD_LOG": os.path.join(work, f"sd-{tag}.txt")}
        e.update(more)
        return e
    def runonce_value():
        try:
            k = winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUNONCE)
        except OSError:
            return None
        try:
            return winreg.QueryValueEx(k, "WslSetupResume")
        except OSError:
            return None
        finally:
            winreg.CloseKey(k)
    def drop_runonce():
        try:
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, RUNONCE)
        except OSError:
            pass
    BAD_VIRT = {"WSL_SETUP_PREFLIGHT_VMP": "Disabled", "WSL_SETUP_PREFLIGHT_HV": "False", "WSL_SETUP_PREFLIGHT_FW": "False"}
    finish = [["Registration complete.", None], [KEY, ""], [DEV, "n"], [MENU, "0"], ["Done.", None], [KEY, ""]]
    shown = []
    try:
        print("=== WIN E2E 1: live list (UTF-16), bad input, menu 6 -> Ubuntu-24.04 ===", flush=True)
        st, out = run_scenario("happy", {"installed": [], "online": "utf16"}, [
            [MENU, "7"], [KEY, ""], [MENU, "1"], [MENU, "99"], [KEY, ""], [MENU, "1&echo INJECTED"], [KEY, ""], [MENU, "6"],
            [USER, "Dev"], [USER, "dev"],
            [PWD1, "abc"], [PWD2, "abd"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["Registration complete.", None], [KEY, ""], [DEV, "y"],
            ["Dev-tools setup finished.", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash)
        before = failed
        # Real cmd.exe can print the menu (Wine cannot) - check it exactly.
        for line in ("1.  AlmaLinux OS 9", "6.  Ubuntu 24.04 LTS", "8.  Kali Linux Rolling", "0.  Exit"):
            check(line in out, f"menu lacks {line!r}")
        check('"99" is not a valid option.' in out, "99 not rejected")
        check('"1&echo INJECTED" is not a valid option.' in out, "injection input not rejected")
        check(not re.search(r"(?m)^INJECTED\s*$", out), "INJECTED was executed")
        check("Selected: Ubuntu 24.04 LTS   [wsl.exe --install -d Ubuntu-24.04]" in out, "wrong selection")
        check('"Dev" is not a valid Linux username.' in out, "Dev not rejected")
        check("The passwords did not match" in out, "mismatch not reported")
        check(installs(st) == ["Ubuntu-24.04"], f"installed {installs(st)}")
        # The real lookups on the runner, where WSL 2 works: checked, no warning.
        check("Checking that this PC can run WSL 2 ..." in out, "preflight did not run")
        check("Continue anyway?" not in out and "[WARN] Virtualization" not in out, "preflight warned on a PC that runs WSL 2")
        root = os.path.join(st, "root-Ubuntu-24.04")
        check(read(os.path.join(root, "chpasswd.log")).strip("\n") == "dev:" + PW,
              f"chpasswd got {read(os.path.join(root, 'chpasswd.log'))!r}")
        check("default=dev" in read(os.path.join(root, "etc", "wsl.conf")).splitlines(), "wsl.conf default=dev missing")
        check(read(os.path.join(root, "etc", "sudoers.d", "dev")).strip() == "dev ALL=(ALL) NOPASSWD:ALL", "sudoers rule")
        check([c["argv"][1] for c in calls(st) if c["argv"][:1] == ["--set-default"]] == ["Ubuntu-24.04"], "set-default")
        check(leak(st) == "ok", "credential forwarding: " + leak(st))
        check('"7" is not a valid option.' in out, "bad main-menu choice not rejected")
        for s in ('[OK] User "dev" is registered in Ubuntu 24.04 LTS.', '[OK] "dev" is set as the default user',
                  '[OK] Typing "wsl" in any cmd/PowerShell window now logs straight'):
            check(s in out, f"console lacks {s!r}")
        dt = json.loads(read(os.path.join(st, "devtools.json")) or "{}")
        check(dt == {"user": "dev", "same": True}, f"dev tools run {dt}, want user dev + identical script")
        check("[OK] Dev-tools setup finished." in out, "dev tools OK line missing")
        for s in ("[OK] WSL is installed - version 2.6.1.0", "Default Distribution: Ubuntu-24.04",
                  "* Ubuntu-24.04", "To open Ubuntu 24.04 LTS later as Administrator, run start.bat next to"):
            check(s in out, f"console lacks {s!r}")
        check(open(os.path.join(REPO, "start.bat"), "rb").read()
              == open(os.path.join(st, APPDIR, "start.bat"), "rb").read(), "start.bat was modified")
        # Scripts run from /tmp must use random mktemp names and be removed.
        ran = [c["argv"][-1] for c in calls(st) if c["argv"][-2:-1] == ["bash"]]
        check(len(ran) == 2 and len(set(ran)) == 2
              and all(re.fullmatch(r"/tmp/wsl_setup_(user|devtools)\.[A-Za-z0-9]{8}", r) for r in ran),
              f"temp script names {ran}")
        check(os.listdir(os.path.join(root, "tmp")) == [], f"left in /tmp: {os.listdir(os.path.join(root, 'tmp'))}")
        if failed > before: shown.append(st)

        print("=== WIN E2E 2: re-run, Debian already registered (real registry lookup) ===", flush=True)
        st, out = run_scenario("rerun", {"installed": ["Debian"], "online": "utf16"}, [
            [MENU, "1"], [MENU, "2"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["Registration complete.", None], [KEY, ""], [DEV, "n"],
            # Post-install menu: bad input, then 1 = Start WSL now, back to the menu, 0 = Exit.
            [MENU, "y"], [MENU, "1"], ["fake shell as dev", None], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash, extra_env=BAD_VIRT)
        before = failed
        # Already installed: preflight is skipped, even with virtualization "off".
        check("Checking that this PC can run WSL 2" not in out and "Continue anyway?" not in out,
              "preflight ran for a distro that is already installed")
        for line in ("Setup finished. What next?", "1.  Start WSL now", "2.  Install another distro"):
            check(line in out, f"post-install menu lacks {line!r}")
        check('"y" is not a valid option.' in out, "bad post-install choice not rejected")
        check([c["argv"] for c in calls(st)][-2:] == [["-d", "Debian", "--", "true"], ["-d", "Debian"]],
              f"Start WSL now did not open the shell last: {[c['argv'] for c in calls(st)][-2:]}")
        check(out.count("Setup finished. What next?") == 3, "post-install menu did not come back after the shell")
        check("Debian GNU/Linux is already installed - skipping install," in out, "not detected as installed")
        check("2.  Debian GNU/Linux   [installed]" in out, "installed distro not marked in the menu")
        check(installs(st) == [], f"re-run installed {installs(st)}")
        check(read(os.path.join(st, "root-Debian", "chpasswd.log")).strip("\n") == "dev:" + PW, "re-run chpasswd")
        if failed > before: shown.append(st)

        print("=== WIN E2E 2b: virtualization off -> warned; bad answer, then n -> main menu ===", flush=True)
        st, out = run_scenario("preflight-stop", {"installed": [], "online": "utf16"}, [
            [MENU, "1"], [MENU, "6"], [GO, "x"], [GO, "n"], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash, extra_env=dict(BAD_VIRT, WSL_SETUP_PREFLIGHT_VMP="Enabled"))
        before = failed
        check("[WARN] Virtualization is turned off in this PC's BIOS/UEFI setup." in out, "no virtualization warning")
        check("Intel VT-x" in out and "AMD-V / SVM Mode" in out, "no BIOS hint")
        check("[INFO]" not in out, "VMP info shown although VMP is on")
        check(out.count(GO) == 2, "bad answer did not ask again")
        check(USER not in out, "asked for a username after n")
        check(installs(st) == [], f"installed {installs(st)} after n")
        check(out.count("1.  Install a Linux distro") == 2, "main menu did not come back after n")
        if failed > before: shown.append(st)

        print("=== WIN E2E 2c: virtualization + VMP off -> warned, y -> installs as usual ===", flush=True)
        st, out = run_scenario("preflight-go", {"installed": [], "online": "utf16"}, [
            [MENU, "1"], [MENU, "6"], [GO, "y"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""]] + finish,
            work, bindir, bash, extra_env=BAD_VIRT)
        before = failed
        check("[WARN] Virtualization is turned off" in out and "[INFO] Virtual Machine Platform is not turned on yet." in out,
              "warning or VMP info missing")
        check(out.find(GO) < out.find(USER), "account questions came before the warning")
        check(installs(st) == ["Ubuntu-24.04"], f"installed {installs(st)} after y")
        check("Registration complete." in out, "setup did not finish after y")
        if failed > before: shown.append(st)

        print("=== WIN E2E 3: online list unavailable -> fallback menu, 1 -> Ubuntu ===", flush=True)
        st, out = run_scenario("offline", {"installed": [], "online": "fail", "no_store_wsl": True}, [
            [MENU, "1"], ["Could not read the live distro list", None], [KEY, ""],
            [MENU, "1"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""]] + finish, work, bindir, bash)
        before = failed
        check("WININET_E_NAME_NOT_RESOLVED" in out, "wsl.exe error not shown")
        # No --version answer: real Windows then asks for the WSL feature,
        # which is on for the runner -> the built-in-WSL line.
        check("[OK] WSL is installed - built-in Windows version" in out, "feature-based WSL check not shown")
        check("[offline list, cached 2026-12-28]" in out, "offline catalog note missing")
        check("1.  Ubuntu" in out and "13.  Debian GNU/Linux" in out, "fallback menu not shown")
        check("Selected: Ubuntu   [wsl.exe --install -d Ubuntu]" in out, "wrong fallback selection")
        check(installs(st) == ["Ubuntu"], f"installed {installs(st)}")
        if failed > before: shown.append(st)

        print("=== WIN E2E 4: install another; list fetched once ===", flush=True)
        st, out = run_scenario("another", {"installed": [], "online": "utf8"}, [
            [MENU, "1"], [MENU, "4"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["Registration complete.", None], [KEY, ""], [DEV, "n"], [MENU, "2"],
            [MENU, "2"], [USER, "ops"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""]] + finish, work, bindir, bash)
        before = failed
        check(installs(st) == ["Ubuntu", "Debian"], f"installed {installs(st)}")
        n = sum(1 for c in calls(st) if c["argv"][:2] == ["--list", "--online"])
        check(n == 1, f"online list fetched {n} times")
        check("default=ops" in read(os.path.join(st, "root-Debian", "etc", "wsl.conf")).splitlines(), "second default user")
        check(out.count("Registration complete.") == 2, "two registrations expected")
        if failed > before: shown.append(st)

        print("=== WIN E2E 5: script cannot be copied into the distro -> clean stop ===", flush=True)
        st, out = run_scenario("copyfail", {"installed": ["Debian"], "online": "utf16", "mktemp_fail": True}, [
            [MENU, "1"], [MENU, "2"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["Could not copy setup-user.sh", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash)
        before = failed
        check("Could not copy setup-user.sh into Debian GNU/Linux - no account" in out, "copy failure not reported")
        check(not os.path.exists(os.path.join(st, "root-Debian", "chpasswd.log")), "account touched after failed copy")
        check(not any("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"] for c in calls(st)),
              "credentials forwarded although nothing should run")
        check("Registration complete." not in out, "reported success after a failed copy")
        if failed > before: shown.append(st)

        # wsl.exe itself failing (exit code -1, not a Linux exit code) at each
        # copy step: `if errorlevel 1` would miss -1 and carry on to run an
        # empty or half-copied script as root.
        for step, rule in (("cp", "cp:wsl_setup_user"), ("sed", "sed:wsl_setup_user")):
            print(f"=== WIN E2E 5-{step}: wsl.exe exits -1 at the {step} of setup-user.sh -> clean stop ===", flush=True)
            st, out = run_scenario(f"copyfail-{step}", {"installed": ["Debian"], "online": "utf16", "wsl_fail": [rule]}, [
                [MENU, "1"], [MENU, "2"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
                ["Could not copy setup-user.sh", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
                work, bindir, bash)
            before = failed
            check("Wsl/Service/E_UNEXPECTED" in out, "wsl.exe's own error not shown")
            check("Could not copy setup-user.sh into Debian GNU/Linux - no account" in out, "copy failure not reported")
            check(not any(c["argv"][-2:-1] == ["bash"] for c in calls(st)), "the script was run although the copy failed")
            check(not os.path.exists(os.path.join(st, "root-Debian", "chpasswd.log")), "account touched after failed copy")
            check(not any("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"] for c in calls(st)),
                  "credentials forwarded although nothing should run")
            check(os.listdir(os.path.join(st, "root-Debian", "tmp")) == [], "temp script left behind")
            check("Registration complete." not in out, "reported success after a failed copy")
            if failed > before: shown.append(st)

        for step, rule in (("cp", "cp:wsl_setup_devtools"), ("sed", "sed:wsl_setup_devtools")):
            print(f"=== WIN E2E 5-dev-{step}: wsl.exe exits -1 at the {step} of setup-dev-tools.sh -> warned, not run ===", flush=True)
            st, out = run_scenario(f"devcopyfail-{step}", {"installed": ["Debian"], "online": "utf16", "wsl_fail": [rule]}, [
                [MENU, "1"], [MENU, "2"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
                ["Registration complete.", None], [KEY, ""], [DEV, "y"],
                ["Could not copy setup-dev-tools.sh", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
                work, bindir, bash)
            before = failed
            check("were NOT installed" in out, "dev-tools copy failure not reported")
            check("Dev-tools setup finished." not in out, "reported dev tools as installed")
            check(not os.path.exists(os.path.join(st, "devtools.json")), "dev-tools script was run although the copy failed")
            check(read(os.path.join(st, "root-Debian", "chpasswd.log")).strip("\n") == "dev:" + PW, "account was not set up")
            check(os.listdir(os.path.join(st, "root-Debian", "tmp")) == [], "temp script left behind")
            if failed > before: shown.append(st)

        print("=== WIN E2E 5-install: wsl --install fails (-1) -> error shown, WSL status re-checked ===", flush=True)
        st, out = run_scenario("installfail", {"installed": [], "online": "utf16", "install_fail": True}, [
            [MENU, "1"], [MENU, "6"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["wsl.exe --install failed", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash)
        before = failed
        check("WININET_E_CANNOT_CONNECT" in out, "wsl.exe's own install error not shown")
        check('wsl.exe --install failed for "Ubuntu-24.04"' in out, "install failure not reported")
        check("Registration complete." not in out, "reported success after a failed install")
        check(not any("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"] for c in calls(st)),
              "credentials forwarded although nothing was installed")
        n = sum(1 for c in calls(st) if c["argv"] == ["--version"])
        check(n == 2, f"WSL status checked {n} times, want 2 (start, and again after the failed install)")
        if failed > before: shown.append(st)

        # The distro installs but never answers. wait-distro.ps1 then decides
        # between "restart pending" and "gave up"; its real 5-minute wait and
        # the machine-wide servicing key are replaced through its env hooks
        # (the key by one under HKCU that only this test creates).
        fake_key = r"Software\wsl-setup-e2e\RebootPending"
        waits = {"WSL_SETUP_WAIT_TIMEOUT": "3", "WSL_SETUP_WAIT_INTERVAL": "1",
                 "WSL_SETUP_REBOOT_KEYS": "HKCU:\\" + fake_key}
        for name, pending, want, unwanted in (
                ("reboot", True, "Windows needs a restart to finish enabling WSL.", "did not become ready"),
                ("notready", False, "Ubuntu 24.04 LTS did not become ready in time.", "Windows needs a restart")):
            print(f"=== WIN E2E 5-{name}: installed distro never answers, restart pending={pending} ===", flush=True)
            if pending:
                winreg.CloseKey(winreg.CreateKey(winreg.HKEY_CURRENT_USER, fake_key))
            try:
                st, out = run_scenario(f"wait-{name}", {"installed": [], "online": "utf16", "never_ready": True}, [
                    [MENU, "1"], [MENU, "6"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
                    [want, None]] + ([[OFFER, "n"]] if pending else []) + [[KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
                    work, bindir, bash, extra_env=dict(waits, **resume_env(name)))
            finally:
                if pending:
                    winreg.DeleteKey(winreg.HKEY_CURRENT_USER, fake_key)
                    winreg.DeleteKey(winreg.HKEY_CURRENT_USER, fake_key.rsplit("\\", 1)[0])
            before = failed
            check(installs(st) == ["Ubuntu-24.04"], f"installed {installs(st)}")
            check(want in out, f"console lacks {want!r}")
            check(unwanted not in out, f"console wrongly says {unwanted!r}")
            probes = sum(1 for c in calls(st) if c["argv"][-2:] == ["--", "true"])
            check(probes == 1 if pending else probes >= 2, f"{probes} readiness probes")
            check("Registration complete." not in out, "reported success for a distro that never started")
            check(not any(c["argv"][-2:-1] == ["bash"] for c in calls(st)), "a script was run in a distro that never started")
            check(not any("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"] for c in calls(st)),
                  "credentials forwarded although the distro never started")
            n = sum(1 for c in calls(st) if c["argv"] == ["--version"])
            check(n == 2, f"WSL status checked {n} times, want 2 (start, and again after the failed wait)")
            check((OFFER in out) == pending, "restart offer shown when it should not be, or missing")
            check(runonce_value() is None and not os.path.exists(os.path.join(work, f"sd-{name}.txt")),
                  "no restart was asked for, but a RunOnce entry or a shutdown call was made")
            if failed > before: shown.append(st)

        # Restart pending -> y: the RunOnce entry (real registry, test key)
        # and the restart. Then the entry's own command line is run the way
        # Windows runs it at sign-in, from another folder: that proves the
        # quoting for a folder with spaces, brackets, & and !, the /resume
        # argument, and that the entry is removed at once.
        print("=== WIN E2E 5-restart: restart pending -> y -> RunOnce entry + restart ===", flush=True)
        drop_runonce()
        winreg.CloseKey(winreg.CreateKey(winreg.HKEY_CURRENT_USER, fake_key))
        try:
            st, out = run_scenario("restart-y", {"installed": [], "online": "utf16", "never_ready": True}, [
                [MENU, "1"], [MENU, "6"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
                ["Windows needs a restart", None], [OFFER, "y"], ["Windows restarts in 30 seconds.", None], [KEY, ""]],
                work, bindir, bash, extra_env=dict(waits, **resume_env("y")))
        finally:
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, fake_key)
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, fake_key.rsplit("\\", 1)[0])
        before = failed
        bat_path = os.path.join(st, APPDIR, "wsl-setup.bat")
        want_entry = ('"' + os.path.join(os.environ["SystemRoot"], "System32", "cmd.exe") + '" /c ""'
                      + bat_path + '" /resume Ubuntu-24.04"')
        v = runonce_value()
        # %~f0 may spell the temp folder differently (8.3 short names, case):
        # compare the long form of the path, the rest exactly.
        def long_path(p):
            import ctypes
            buf = ctypes.create_unicode_buffer(1024)
            n = ctypes.windll.kernel32.GetLongPathNameW(p, buf, 1024)
            return (buf.value if n else p).lower()
        m = re.fullmatch(r'"(.+?)" /c ""(.+)" /resume Ubuntu-24\.04"', v[0]) if v else None
        check(bool(m) and m.group(1).lower() == want_entry[1:].split('"', 1)[0].lower()
              and long_path(m.group(2)) == long_path(bat_path), f"RunOnce entry {v!r}, want {want_entry!r}")
        check(v is not None and v[1] == winreg.REG_SZ, f"RunOnce value type {v and v[1]}, want REG_SZ")
        sd = read(os.path.join(work, "sd-y.txt"))
        check("/r /t 30 /c" in sd and "WSL Setup will continue after the restart." in sd, f"shutdown got {sd!r}")
        check(PW not in (v[0] if v else "") and "Done." not in out, "password in the entry, or went on after the restart")
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-resume-exact: the RunOnce command line itself -> resumes, entry removed ===", flush=True)
        before = failed
        if v:
            # Ready now (the restart "happened"): finish the setup. This is the
            # one scenario that starts in another folder, as RunOnce does, so
            # it fails if the .bat does not cd to its own (cp ./setup-user.sh).
            json.dump({"installed": ["Ubuntu-24.04"], "online": "utf16"}, open(os.path.join(st, "state.json"), "w"))
            env = dict(os.environ)
            env.update({"E2E_STATE": st, "E2E_PYTHON": sys.executable, "E2E_FAKE": FAKE, "E2E_BASH": bash,
                        "PATH": bindir + os.pathsep + os.environ["PATH"]})
            env.update(resume_env("exact"))
            # A string, not a list: CreateProcess gets exactly what RunOnce holds.
            # In a real console, like after a sign-in: with piped input the
            # PowerShell helpers eat the answers and the menu never ends.
            con = Console(v[0], os.environ["SystemRoot"], env)
            err = con.drive([["Continue setting up Ubuntu-24.04 now? [y/n]: ", "y"],
                             [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""]] + finish)
            exact = con.text()
            check(err is None, f"driver: {err}: {exact[-1500:]!r}")
            check("Continuing the setup after the restart." in exact, f"did not resume: {exact[-1500:]!r}")
            check("Continue setting up Ubuntu-24.04 now? [y/n]:" in exact, "resume question missing")
            check("These files are missing" not in exact, "the .bat did not find its own folder")
            check(runonce_value() is None, "the RunOnce entry was not removed at start")
            check(installs(st) == ["Ubuntu-24.04"], "resumed run installed the distro again")
            check(read(os.path.join(st, "root-Ubuntu-24.04", "etc", "sudoers.d", "dev")).strip() == "dev ALL=(ALL) NOPASSWD:ALL",
                  "the account was not set up when started from another folder")
        else:
            bad("no RunOnce entry to run")
        drop_runonce()
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-resume: /resume Ubuntu-24.04 (registered) -> y -> account set up ===", flush=True)
        st, out = run_scenario("resume", {"installed": ["Ubuntu-24.04"], "online": "utf16"}, [
            ["Continue setting up Ubuntu-24.04 now? [y/n]: ", "y"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""]] + finish,
            work, bindir, bash, args=("/resume", "Ubuntu-24.04"), extra_env=resume_env("res"))
        before = failed
        check("Continuing the setup after the restart." in out, "resume banner missing")
        check(installs(st) == [], f"resume installed {installs(st)}")
        check(read(os.path.join(st, "root-Ubuntu-24.04", "chpasswd.log")).strip("\n") == "dev:" + PW, "account not set up")
        check(not any(c["argv"][:2] == ["--list", "--online"] for c in calls(st)), "fetched the list for a registered distro")
        check(leak(st) == "ok", "credential forwarding: " + leak(st))
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-help: /help prints every option and exits ===", flush=True)
        st, out = run_scenario("help", {"installed": [], "online": "utf16"}, [], work, bindir, bash, args=("/help",))
        before = failed
        check("Linux account for /auto (required)" in out, "/help cut off at /user")
        check("a Windows restart is needed, 1 something failed." in out, "/help exit codes missing")
        check(MENU not in out, "opened the menu instead of exiting")
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-list: /list prints the live list and exits, no menu ===", flush=True)
        st, out = run_scenario("list", {"installed": ["Ubuntu-24.04"], "online": "utf16"}, [], work, bindir, bash, args=("/list",))
        before = failed
        check('Distros "wsl --list --online" offers:' in out, "list banner missing")
        check("Ubuntu-24.04   Ubuntu 24.04 LTS" in out, "list rows missing")
        check("Ubuntu-24.04   Ubuntu 24.04 LTS   [installed]" in out, "/list did not mark an installed distro")
        check(MENU not in out, "opened the menu instead of exiting")
        if failed > before: shown.append(st)

        ONE = "Install which distro [1]: "
        print("=== WIN E2E 13-oneclick: no arguments -> one press, user, password, dev tools, self-check ===", flush=True)
        st, out = run_scenario("oneclick", {"installed": [], "online": "utf16"}, [
            [ONE, ""], [USER, "dev"], [PWD1, PW], [PWD2, PW],
            ["Press Enter to start, or type n to cancel: ", ""],
            ["Running setup-dev-tools.sh", None], ["Dev-tools setup finished.", None],
            ["Setup finished and every check passed.", None],
            ["Setup finished. What next?", None], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash, args=())
        before = failed
        check("Recommended: 1.  Ubuntu" in out, "one-click recommendation missing")
        check('Installing Ubuntu with dev tools for user "dev"' in out, "one-click summary missing")
        check(installs(st) == ["Ubuntu"], f"installed {installs(st)}")
        check(read(os.path.join(st, "root-Ubuntu", "chpasswd.log")).strip("\n") == "dev:" + PW, "account not set up")
        check("[OK] User \"dev\" is registered in Ubuntu." in out, "account was not confirmed")
        check("[OK] node answers" in out, "dev tools not checked")
        check(run_oobe() == {"Ubuntu": 0}, f"first-run marks {run_oobe()}")
        check("Setup finished and every check passed." in out, "no success line")
        check(leak(st) == "ok", "credential forwarding: " + leak(st))
        if failed > before: shown.append(st)

        print("=== WIN E2E 13-oneclick-restart: first WSL install -> features on, restart, nothing typed yet ===", flush=True)
        drop_runonce()
        st, out = run_scenario("oneclick-restart", {"installed": [], "online": "utf16"}, [
            [ONE, ""], [OFFER, "y"], ["Windows restarts in 30 seconds.", None], [KEY, ""]], work, bindir, bash, args=(),
            extra_env=dict(resume_env("one"), WSL_SETUP_PREFLIGHT_VMP="Disabled",
                           WSL_SETUP_PREFLIGHT_HV="False", WSL_SETUP_PREFLIGHT_FW="True"))
        before = failed
        check(USER not in out and installs(st) == [], "asked for an account or installed before the restart")
        check(["--install", "--no-distribution"] in [c["argv"] for c in calls(st)], "features not turned on")
        entry = (runonce_value() or ("",))[0]
        check(entry.endswith('" /resume Ubuntu /oneclick"'), f"RunOnce entry [{entry}]")
        drop_runonce()
        if failed > before: shown.append(st)

        print("=== WIN E2E 13-oneclick-resume: /resume Ubuntu /oneclick -> one-click to the end ===", flush=True)
        st, out = run_scenario("oneclick-resume", {"installed": [], "online": "utf16"}, [
            ["now? [y/n]: ", "y"], [USER, "dev"], [PWD1, PW], [PWD2, PW],
            ["Press Enter to start, or type n to cancel: ", ""],
            ["Setup finished and every check passed.", None], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash, args=("/resume", "Ubuntu", "/oneclick"))
        before = failed
        check(SUDOQ not in out and installs(st) == ["Ubuntu"], f"not one-click any more, or installed {installs(st)}")
        if failed > before: shown.append(st)

        print("=== WIN E2E 13-oneclick-menu: 0 at the one-click prompt -> classic menu, nothing installed ===", flush=True)
        st, out = run_scenario("oneclick-menu", {"installed": [], "online": "utf16"}, [
            [ONE, "0"], [MENU, "0"], ["Done.", None], [KEY, ""]], work, bindir, bash, args=())
        before = failed
        check("1.  Install a Linux distro" in out, "classic menu not shown")
        check(installs(st) == [], f"typing 0 installed {installs(st)}")
        if failed > before: shown.append(st)

        PW_B64 = base64.b64encode(PW.encode()).decode()
        print("=== WIN E2E 5-auto: /auto ... /tools no -> unattended setup + self-check ===", flush=True)
        st, out = run_scenario("auto", {"installed": [], "online": "utf16"}, [], work, bindir, bash,
                               args=("/auto", "Ubuntu-24.04", "/user", "dev", "/tools", "no"),
                               extra_env={"WSL_SETUP_PASS_B64": PW_B64})
        before = failed
        check("Automatic setup: Ubuntu-24.04" in out, "auto banner missing")
        check(installs(st) == ["Ubuntu-24.04"], f"installed {installs(st)}")
        check(read(os.path.join(st, "root-Ubuntu-24.04", "chpasswd.log")).strip("\n") == "dev:" + PW, "account not set up")
        check("[OK] the account dev exists" in out, "self-check did not confirm the account")
        check("[OK] wsl opens as dev" in out, "self-check did not confirm the default user")
        check("5 passed, 0 warnings, 0 failed" in out, "self-check summary missing")
        check("Automatic setup finished and every check passed." in out, "no success line")
        check(KEY not in out, "auto mode waited for a key")
        check(leak(st) == "ok", "credential forwarding: " + leak(st))
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-auto-restart: restart pending, /no-restart-prompt -> says so, no restart ===", flush=True)
        drop_runonce()
        reboot_key = os.path.join(work, "reboot-pending-auto")
        open(reboot_key, "w").close()
        st, out = run_scenario("auto-restart", {"installed": [], "online": "utf16", "never_ready": True}, [],
                               work, bindir, bash,
                               args=("/auto", "Ubuntu-24.04", "/user", "dev", "/tools", "no", "/no-restart-prompt"),
                               extra_env={"WSL_SETUP_PASS_B64": PW_B64, "WSL_SETUP_WAIT_TIMEOUT": "3",
                                          "WSL_SETUP_WAIT_INTERVAL": "1", "WSL_SETUP_REBOOT_KEYS": reboot_key,
                                          "WSL_SETUP_RUNONCE_KEY": "HKCU:\\" + RUNONCE})
        before = failed
        check("Restart Windows, then run the same /auto command again." in out, "restart notice missing")
        check(runonce_value() is None, "scheduled a restart despite /no-restart-prompt")
        check("Verifying the setup" not in out, "ran the self-check without a distro")
        check(KEY not in out, "auto mode waited for a key")
        drop_runonce()
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-first-ever: features only, exit 0 -> /auto returns 'restart' without waiting ===", flush=True)
        st, out = run_scenario("auto-first-ever", {"installed": [], "online": "utf16", "features_only": True}, [],
                               work, bindir, bash,
                               args=("/auto", "Ubuntu-24.04", "/user", "dev", "/tools", "no", "/no-restart-prompt"),
                               extra_env=resume_env("first", WSL_SETUP_PASS_B64=PW_B64,
                                                    WSL_SETUP_REBOOT_KEYS=os.path.join(work, "no-such-key")))
        before = failed
        check("Windows needs a restart to finish enabling WSL." in out, "restart not reported")
        check("Restart Windows, then run the same /auto command again." in out, "restart notice missing")
        check("to finish initializing" not in out, "waited for a distro that is not there")
        check(runonce_value() is None, "scheduled a restart despite /no-restart-prompt")
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-auto-badpass: a plain or UTF-16 password -> refused before the install ===", flush=True)
        for bad_pw in ("my plain pass!", base64.b64encode("secret".encode("utf-16-le")).decode()):
            st, out = run_scenario("auto-badpass-" + str(len(bad_pw)), {"installed": [], "online": "utf16"}, [], work, bindir, bash,
                                   args=("/auto", "Ubuntu-24.04", "/user", "dev", "/tools", "no"),
                                   extra_env={"WSL_SETUP_PASS_B64": bad_pw})
            before = failed
            check("is not the base64 of a UTF-8 password" in out, "not refused")
            check(installs(st) == [] and bad_pw not in out, f"installed {installs(st)}, or showed the password")
            if failed > before: shown.append(st)

        print("=== WIN E2E 5-auto-reboot: restart pending -> RunOnce repeats the /auto command + restart ===", flush=True)
        drop_runonce()
        st, out = run_scenario("auto-reboot", {"installed": [], "online": "utf16", "never_ready": True}, [],
                               work, bindir, bash,
                               args=("/auto", "Ubuntu-24.04", "/user", "dev", "/tools", "no"),
                               extra_env=resume_env("auto-reboot", WSL_SETUP_PASS_B64=PW_B64, WSL_SETUP_WAIT_TIMEOUT="3",
                                                    WSL_SETUP_WAIT_INTERVAL="1", WSL_SETUP_REBOOT_KEYS=reboot_key))
        before = failed
        entry = (runonce_value() or ("",))[0]
        check(entry.endswith('" /auto Ubuntu-24.04 /user dev /tools no"'), f"RunOnce entry [{entry}]")
        check(PW_B64 not in entry and PW not in entry, "the password is in the RunOnce entry")
        check(os.path.exists(os.path.join(work, "sd-auto-reboot.txt")), "shutdown was not run")
        check("Could not schedule the restart" not in out, "could not schedule its own restart")
        check(KEY not in out, "auto mode waited for a key")
        drop_runonce()
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-preflight-restart: VMP waits for a restart -> y -> RunOnce + restart ===", flush=True)
        drop_runonce()
        st, out = run_scenario("preflight-restart", {"installed": [], "online": "utf16"}, [
            [MENU, "1"], [MENU, "6"], [OFFER, "y"], ["Windows restarts in 30 seconds.", None], [KEY, ""]],
            work, bindir, bash, extra_env=dict(resume_env("pre"), WSL_SETUP_PREFLIGHT_VMP="EnablePending",
                                               WSL_SETUP_PREFLIGHT_HV="True", WSL_SETUP_PREFLIGHT_FW="True"))
        before = failed
        check("[WARN] Virtual Machine Platform was just turned on" in out, "VMP warning missing")
        check(USER not in out and installs(st) == [], "asked or installed before the restart")
        v = runonce_value()
        check(v is not None and v[0].endswith('wsl-setup.bat" /resume Ubuntu-24.04"'), f"RunOnce entry {v!r}")
        check("/r /t 30" in read(os.path.join(work, "sd-pre.txt")), "restart not asked for")
        drop_runonce()
        if failed > before: shown.append(st)

        # Main menu 3 = diagnostics report, after a failed install: a password
        # has been typed in this window and must not reach the report or any
        # wsl.exe call. Debian is registered for real in HKCU (pre_register),
        # the default "Gone" does not exist, so starting it fails with
        # wsl.exe's own error - the case the report is for.
        print("=== WIN E2E 5-diag: install fails, then menu 3 saves a diagnostics report ===", flush=True)
        st, out = run_scenario("diag", {"installed": ["Debian"], "online": "utf16", "install_fail": True, "default": "Gone"}, [
            [MENU, "1"], [MENU, "6"], [USER, "dev"], [PWD1, PW], [PWD2, PW], [SUDOQ, ""],
            ["wsl.exe --install failed", None], [KEY, ""],
            [MENU, "3"], ["Report saved: ", None], [KEY, ""], [MENU, "0"], ["Done.", None], [KEY, ""]],
            work, bindir, bash, extra_env={"WSL_SETUP_DIAG_NO_OPEN": "1"})
        before = failed
        check("3.  Save a diagnostics report - to send when asking for help" in out, "main menu lacks entry 3")
        check("For help, choose 3 in the main menu: it saves a report you can send." in out, "install failure has no pointer to the report")
        reports = glob.glob(os.path.join(glob.escape(os.path.join(st, APPDIR)), "wsl-setup-report-*.txt"))
        check(len(reports) == 1, f"want 1 report next to the .bat (folder {APPDIR!r}), found {reports}")
        rep = open(reports[0], encoding="utf-8-sig").read() if reports else ""
        check(bool(reports) and os.path.basename(reports[0]) in out, "console does not show the report's path")
        for want in ("wsl-setup diagnostics report", "Administrator: yes", "Windows Subsystem for Linux: Enabled",
                     "--- wsl --version (exit code 0) ---", "WSL version: 2.6.1.0", "Default Distribution: Gone",
                     "There is no distribution with the supplied name.", "  Debian"):
            check(want in rep, f"report lacks {want!r}")
        for unwanted in ("Edition: unknown", "Virtual Machine Platform: unknown", "Hypervisor running: unknown", "\0"):
            check(unwanted not in rep, f"report has {unwanted!r}")
        check(PW not in rep, "the password is in the report")
        check(base64.b64encode(PW.encode()).decode() not in rep, "the base64 password is in the report")
        check(not any("PASS_B64" in c["forwarded"] or "USER_B64" in c["forwarded"] for c in calls(st)),
              "credentials forwarded to a wsl.exe call")
        check(sum(1 for c in calls(st) if c["argv"] == ["--status"]) == 1, "diag.ps1 did not ask wsl --status once")
        if failed > before: shown.append(st)

        print("=== WIN E2E 5-manage: menu 4 -> backup, wrong name, remove (real registry) ===", flush=True)
        YN, SAVE, DEL = "[y/n]: ", "Save the backup in: ", "or press Enter to cancel: "
        bdir = os.path.join(work, "my backups & co!")
        st, out = run_scenario("manage", {"installed": ["Debian", "Ubuntu", "docker-desktop"], "default": "Ubuntu", "online": "utf8"}, [
            [MENU, "4"], [MENU, "2"], ["is not a distro you can manage here", None], [KEY, ""],
            [MENU, "1"], [MENU, "1"], ["fake shell as root", None],
            [MENU, "1"], [MENU, "2"], ["Debian is now the default", None], [KEY, ""],
            [MENU, "1"], [MENU, "3"], [SAVE, bdir], ["Backup saved: ", None], [KEY, ""],
            [MENU, "3"], [MENU, "4"], [DEL, "ubuntu"], ["nothing was removed", None], [KEY, ""],
            [MENU, "3"], [MENU, "4"], [DEL, "Ubuntu"], ["Ubuntu and everything in it was removed", None], [KEY, ""],
            [MENU, "u"], [YN, "y"], ["WSL is up to date", None], [KEY, ""],
            [MENU, "s"], [YN, "n"], [MENU, "0"],
            [MENU, "1"], ["Ubuntu 24.04 LTS", None], [MENU, "0"], [MENU, "0"], ["Done.", None], [KEY, ""]], work, bindir, bash)
        before = failed
        check("4.  Manage installed distros" in out, "main menu lacks entry 4")
        check("docker-desktop   (belongs to another app" in out, "docker-desktop is not marked")
        acts = [c["argv"][:2] for c in calls(st) if c["argv"][:1] and c["argv"][0] in ("--set-default", "--export", "--unregister", "--update", "--shutdown")]
        check(acts == [["--set-default", "Debian"], ["--export", "Debian"], ["--unregister", "Ubuntu"], ["--update"]], f"wsl was asked {acts}")
        tars = os.listdir(bdir) if os.path.isdir(bdir) else []
        check(len(tars) == 1 and tars[0].endswith(".tar"), f"backup files {tars}")
        if failed > before: shown.append(st)

        print("=== WIN E2E 6: start.bat, no distro for this account -> says why, waits ===", flush=True)
        st, out = run_scenario("start-nodistro", {"installed": [], "default": ""}, [[KEY, ""]],
                               work, bindir, bash, bat="start.bat")
        before = failed
        check("[ERROR] No Linux distro is installed for this Windows account" in out, "no-distro case not explained")
        check("Restart Windows, run wsl-setup.bat again" in out, "restart hint missing")
        check("To ask for help: run wsl-setup.bat and choose 3." in out, "no pointer to the diagnostics report")
        check(not any(c["argv"] == [] for c in calls(st)), "opened a shell although no distro is registered")
        if failed > before: shown.append(st)

        print("=== WIN E2E 7: start.bat, distro registered but WSL cannot start it ===", flush=True)
        st, out = run_scenario("start-broken", {"installed": ["Debian"], "default": "Gone"}, [[KEY, ""]],
                               work, bindir, bash, bat="start.bat")
        before = failed
        check("There is no distribution with the supplied name." in out, "wsl.exe's own error not shown")
        check("[ERROR] WSL could not start" in out, "start failure not explained")
        check("Default Distribution: Gone" in out, "wsl --status not shown")
        check(not any(c["argv"] == [] for c in calls(st)), "opened a shell although WSL cannot start")
        if failed > before: shown.append(st)

        print("=== WIN E2E 8: start.bat, working distro -> opens the shell, no pause ===", flush=True)
        st, out = run_scenario("start-ok", {"installed": ["Debian"], "default": "Debian"}, [
            ["fake shell as root", None]], work, bindir, bash, bat="start.bat")
        before = failed
        check([c["argv"] for c in calls(st)] == [["--", "true"], []], f"wsl calls {[c['argv'] for c in calls(st)]}")
        check("[ERROR]" not in out and KEY not in out, "error or pause on the working path")
        if failed > before: shown.append(st)

        print("=== WIN E2E 8b: start.bat <distro> opens that distro, not the (broken) default ===", flush=True)
        st, out = run_scenario("start-named", {"installed": ["Debian"], "default": "Gone"}, [
            ["fake shell as root", None]], work, bindir, bash, bat="start.bat", args=("Debian",))
        before = failed
        check([c["argv"] for c in calls(st)] == [["-d", "Debian", "--", "true"], ["-d", "Debian"]],
              f"wsl calls {[c['argv'] for c in calls(st)]}")
        check("[ERROR]" not in out and KEY not in out, "error or pause on the named path")
        if failed > before: shown.append(st)

        print("=== WIN E2E 8c: start.bat with something that is not a distro name -> refused ===", flush=True)
        st, out = run_scenario("start-badname", {"installed": ["Debian"], "default": "Debian"}, [[KEY, ""]],
                               work, bindir, bash, bat="start.bat", args=("no/such",))
        before = failed
        check("[ERROR] That is not a distro name." in out, "bad distro name not refused")
        check(not os.path.exists(os.path.join(st, "calls.jsonl")) or calls(st) == [], "wsl.exe was run with a bad name")
        if failed > before: shown.append(st)

        print("=== WIN E2E 9: main menu 2 = Start WSL, then 1 -> distro list -> 0 Back -> 0 Exit ===", flush=True)
        st, out = run_scenario("menu-start", {"installed": ["Debian"], "default": "Debian", "online": "utf8"}, [
            [MENU, "2"], ["fake shell as root", None], [MENU, "1"], [MENU, "0"], [MENU, "0"], ["Done.", None], [KEY, ""]], work, bindir, bash)
        before = failed
        check("1.  Install a Linux distro" in out and "2.  Start WSL - open the distro you already installed" in out,
              "main menu entries missing")
        check("0.  Back" in out, "distro list has no Back entry")
        check([] in [c["argv"] for c in calls(st)], "Start WSL did not run plain wsl")
        check(installs(st) == [], f"Start WSL installed {installs(st)}")
        if failed > before: shown.append(st)
    finally:
        clear_fake_lxss()
        try:
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, r"Software\wsl-setup-e2e-runonce")
        except OSError:
            pass
        if hidden:
            os.replace(hidden, SYS_WSL)
    for st in shown:
        print(f"----- {os.path.basename(st)} console -----")
        print(read(os.path.join(st, "out.txt")))
        print("-----")
    print(f"\n WIN E2E RESULTS: {passed} passed, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
