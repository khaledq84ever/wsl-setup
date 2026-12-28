# wsl-setup

![wsl-setup](assets/banner.svg)

Fully automatic WSL setup for a Windows PC. Run one `.bat` file, pick any distro from a live numbered menu, and it does the rest — no interactive WSL setup wizard, no typing anything except a username/password once.

![WSL AUTO SETUP menu](assets/menu.svg)

## Usage

1. Clone or download this repo onto your Windows machine. Keep the files together: `wsl-setup.bat` needs `setup-user.sh`, `list-distros.ps1`, `install-distro.ps1`, `wait-distro.ps1`, `wsl-status.ps1`, `manage.ps1`, `diag.ps1`, `preflight.ps1`, `resume.ps1`, `selfcheck.ps1` and `start.bat` next to it. It checks for all of them at startup and tells you which are missing.
2. Run `wsl-setup.bat` (double-click it, or run from `cmd.exe`). With **no arguments** it starts in **one-click mode**: Ubuntu is shown first and preselected (Debian if Ubuntu isn't offered: the dev tools need one of the two), so pressing Enter, typing a username and a password, then pressing Enter at the summary installs that distro **with dev tools** and checks the result — no other questions. Type another number to pick a different distro, or `0` (or `?`) for the classic menu, which stays exactly as before. `wsl-setup.bat /menu` starts at the classic menu directly. It self-elevates to Administrator via UAC, and every script it runs (`.ps1`, and `.sh` inside the distro) runs from that elevated window. Before the menu it checks whether **WSL itself** is installed and shows the result at the top: `[OK] WSL is installed - version 2.x` (or the built-in Windows version), or `[INFO] WSL is not installed yet` / `WSL was just turned on - restart Windows` (`wsl-status.ps1`). That line is just information — `wsl --install` sets WSL up either way. The main menu has these entries: **1. Install a Linux distro**, **2. Start WSL**, **3. Save a diagnostics report**, **4. Manage installed distros** and **0. Exit**. *Start WSL* installs nothing: it opens the distro you already have (it runs `start.bat`) and brings the menu back when you leave the shell. *Save a diagnostics report* is for asking for help, and *Manage installed distros* backs up, removes or updates them (see below for both).
3. Choose **1**, then pick a distro from the numbered list (`0` goes back) — built live from `wsl.exe --list --online`, so it's whatever Microsoft currently offers (Ubuntu, Debian, Fedora, Arch, openSUSE, Kali, AlmaLinux, Oracle Linux, and more), never a hardcoded list that goes stale. The list is read by `list-distros.ps1`, which handles both the UTF-16 output of older wsl.exe builds and the UTF-8 output of newer ones, any intro text, and localized headers. If the list can't be fetched at all (e.g. no network yet), you get the **full cached catalog** from when this tool was built (Ubuntu first, 26 entries, with the date shown in a `[offline list, cached ...]` note) instead of a two-entry stopgap, and the reason is shown before the menu. Distros already installed are marked `[installed]` in both the live and the offline list, and `/list` marks them too. See [Full WSL distro catalog](#full-wsl-distro-catalog-cached) below.
4. Before it asks anything else, it checks whether the distro is already installed. If it isn't, `preflight.ps1` checks whether this PC can run WSL 2, and you're told in plain words if:
   - **Virtualization is off in the BIOS/UEFI** (and no hypervisor is running): you get the steps to turn on Intel VT-x / AMD-V (SVM), or nested virtualization in a VM. New distros can't start without it.
   - **Virtual Machine Platform was just turned on** and Windows hasn't restarted since: restart first.
   - **Virtual Machine Platform is off** (the first WSL install on this PC): it is turned on right away and you're offered the restart, before you type a username or password.

   For the first two you're asked **Continue anyway? [y/n]**. Answering `n` goes back to the main menu with nothing typed and nothing installed. Nothing is ever blocked, and if a value can't be read, nothing is shown.
5. Enter a new Linux username and password when prompted. Password input is masked and asked twice, so a typo can't lock you out. Any characters are fine, including `!`, `^`, `%`, quotes and spaces. The username is validated up front against Linux rules — lowercase letters, digits, hyphen and underscore, starting with a letter or underscore, max 32 chars — so an invalid name is rejected immediately (and you're asked again) instead of failing cryptically mid-install.
6. The script installs the distro (`wsl --install -d <name> --no-launch --web-download`, via `install-distro.ps1` with a progress bar) and checks that it is really registered: on a PC's first WSL install, `wsl.exe` only turns the Windows features on and still reports success, so the tool goes straight to the restart offer. Oracle Linux and SUSE 15 SP6, which Microsoft ships as app packages, are registered through their own launcher. It then waits for it to become ready (`wait-distro.ps1`), then runs `setup-user.sh` inside it to create the Linux user — `useradd`, `chpasswd`, adds to `sudo` (or `wheel` on Fedora/Arch/openSUSE), installs `sudo` itself first if the image ships without it, and grants **passwordless sudo** (`/etc/sudoers.d/<user>`) so system commands run without a prompt. It also sets the default user in `/etc/wsl.conf` **without clobbering** any existing section (e.g. a `[boot] systemd=true` added by `setup-dev-tools.sh`).
7. It sets that user as the distro's default user, sets the distro as the **machine's** default (`wsl --set-default`), and verifies that typing plain `wsl` in any terminal drops straight into that user with no prompts. The distro's own first-run script (Ubuntu's asks about sending metrics, others ask for an account again) is marked as done, so it doesn't start; nothing is opted in.
8. It prints what WSL itself now reports — `wsl --status` and `wsl --list --verbose` (the `*` marks the default distro) — so you can see the install really happened.
9. `start.bat` (shipped next to it) opens your default distro **as Administrator** (or a named one: `start.bat Debian`): it requests UAC like `wsl-setup.bat`, then starts `wsl.exe` in its own folder. If WSL can't start, the window stays open and says why — no distro installed for this Windows account (a restart is still pending, or the distro was installed under another account), or WSL's own error with the usual fixes (restart, virtualization, `wsl --update`) plus `wsl --status` and `wsl -l -v`. Distros are per Windows account, so approve the UAC prompt with the same account you set WSL up with.
10. When setup is done it asks what next: **1 Start WSL now** (opens the distro you just set up, by name, via `start.bat`; type `exit` to come back), **2 Install another distro**, **0 Exit**.
11. The window never closes itself — every path, success or error, ends with a pause so you can read the output.

## Full WSL distro catalog (cached)

The installer fetches the live distro list at runtime with `wsl.exe --list --online`. When the live list is unavailable, it uses the cached catalog below. Refresh it with:

```bat
wsl.exe --list --online
```

Check installed distros with:

```bat
wsl.exe --list --verbose
```

| Name | Friendly name |
|---|---|
| Ubuntu | Ubuntu |
| Ubuntu-26.04 | Ubuntu 26.04 LTS |
| Ubuntu-24.04 | Ubuntu 24.04 LTS |
| Ubuntu-22.04 | Ubuntu 22.04 LTS |
| Ubuntu-20.04 | Ubuntu 20.04 LTS |
| openSUSE-Tumbleweed | openSUSE Tumbleweed |
| openSUSE-Leap-16.1 | openSUSE Leap 16.1 |
| RLCPlus-9 | Rocky Linux Plus 9 (CIQ) |
| RLCPlus-10 | Rocky Linux Plus 10 (CIQ) |
| SUSE-Linux-Enterprise-15-SP7 | SUSE Linux Enterprise 15 SP7 |
| SUSE-Linux-Enterprise-16.1 | SUSE Linux Enterprise 16.1 |
| kali-linux | Kali Linux Rolling |
| Debian | Debian GNU/Linux |
| AlmaLinux-8 | AlmaLinux OS 8 |
| AlmaLinux-9 | AlmaLinux OS 9 |
| AlmaLinux-Kitten-10 | AlmaLinux OS Kitten 10 |
| AlmaLinux-10 | AlmaLinux OS 10 |
| archlinux | Arch Linux |
| FedoraLinux-45 | Fedora Linux 45 |
| FedoraLinux-44 | Fedora Linux 44 |
| eLxr | eLxr 12.12.0.0 GNU/Linux |
| AzureLinux-4 | Azure Linux 4 |
| OracleLinux_7_9 | Oracle Linux 7.9 |
| OracleLinux_8_10 | Oracle Linux 8.10 |
| OracleLinux_9_5 | Oracle Linux 9.5 |
| SUSE-Linux-Enterprise-15-SP6 | SUSE Linux Enterprise 15 SP6 |

Catalog source: `test/fixtures/wsl-list-online.txt` (from Microsoft's published `DistributionInfo.json`, 2026-12-28).

### Unattended setup and the distro list (`/auto`, `/list`)

`wsl-setup.bat` also takes arguments, so the whole setup can run without a single prompt (a provisioning script, a helpdesk runbook, `Start-Process`):

```
wsl-setup.bat /auto Ubuntu-24.04 /user dev /tools yes
wsl-setup.bat /list
```

- **`/auto <Distro>`** installs that distro, creates the account, installs the dev tools when asked, then runs `selfcheck.ps1` and prints one `PASS`/`WARN`/`FAIL` line per check: the distro answers, the account exists, plain `wsl` opens as that user, sudo behaves as chosen, systemd is running (only a warning if it isn't, and only when Docker was asked for), and Node/Docker/gh exist when `/tools yes` asked for them. The distro is restarted first, so systemd and the Docker service are really up. The distro name is checked against the live list first, so a typo stops before anything is installed.
- **`/user <name>`** is the Linux account (same rules as the prompt: lowercase letters, digits, `-`, `_`). Names of system accounts such as `root` or `daemon` are refused.
- **`/tools yes|no`** runs `setup-dev-tools.sh` without asking (`yes` is the default). **`/no-restart-prompt`** reports a needed restart and exits instead of offering to schedule one.
- The password comes from `WSL_SETUP_PASS_B64` when it is set — the same base64 text the masked prompt produces, e.g. `[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('...'))` — so an unattended run types nothing. It is checked before anything is installed: a plain password or base64 of UTF-16 text is refused. Without it, `/auto` asks once with the usual masked prompt. It is never stored or logged.
- **`/list`** prints the live list with the exact names `/auto` takes, and exits. It doesn't elevate and changes nothing.
- **`/help`** (or `/?`) prints the options and exits. An unknown option stops with an error before anything is changed.

`/auto` exits with **0** when every check passed, **3** when it passed with warnings, **2** when Windows must restart first (it says whether the restart is scheduled or yours to do), and **1** on a failure. The `.bat` never closes itself in a normal run, but an `/auto` run ends and returns that code to the caller. Start it from an administrator terminal if you need the exit code or `WSL_SETUP_PASS_B64`: otherwise Windows opens a separate elevated window, and the caller does not get its result.

### Asking for help: the diagnostics report

If WSL won't install or won't start, choose **3. Save a diagnostics report** in the main menu. The errors for a failed install, a distro that won't start (or needs a restart) and a failed account setup point you there, and so does every error in `start.bat`. `diag.ps1` collects what Windows and `wsl.exe` say about WSL on this PC and writes it to `wsl-setup-report-<date>-<time>.txt` next to the script. If that folder can't be written to, the file goes to your temp folder. It then opens the file in Notepad, so you can read it before you attach it or paste it when you ask for help. It changes nothing on the PC.

The report contains:

- the Windows edition and build, the account and whether the window is elevated;
- the state of the *Windows Subsystem for Linux* and *Virtual Machine Platform* features;
- whether a hypervisor is running and whether virtualization is on in the BIOS/UEFI;
- whether Windows is waiting for a restart;
- the distros registered for your account (name, WSL version and state only, no install paths);
- what `wsl --version`, `wsl --status` and `wsl --list --verbose` print, and WSL's own error when it tries to start your default distro (`wsl -- true`).

**No password ever goes into it.** The menu clears the credentials before it comes back. `diag.ps1` also takes them out of its own environment and out of `WSLENV` before it runs `wsl.exe`, and it removes the password from the text before saving. The report doesn't include environment variables. It does show your Windows account name and the names of your distros.

### Managing installed distros

Choose **4. Manage installed distros** in the main menu. It lists the distros of your Windows account. Pick one to open it, make it the default, back it up or remove it. From the same screen you can update WSL (`u`) or shut it down (`s`).

- **Back up** saves everything in the distro to one `.tar` file, by default in `wsl-backups` in your user folder. It stops the distro first, warns when the drive may be too full, never overwrites a file and keeps no half-finished one. It then prints the `wsl --import` command that restores the backup. The file also holds private keys and saved logins, so keep it safe.
- **Remove** permanently deletes the distro and everything in it. You must type its exact name, and nothing else counts as a yes.
- Distros that belong to Docker Desktop, Rancher Desktop or Podman are listed but can't be changed here. The same goes for names with spaces or other unusual characters.

## What it does differently from the built-in `wsl --install` wizard

- **No plaintext credentials anywhere.** The password is read via PowerShell's masked `Read-Host` and base64-encoded *inside PowerShell*. Only the base64 text comes back to the batch script, so cmd never sees the raw password and can't mangle it (cmd silently drops `!` when delayed expansion is on). It's forwarded into the distro through `WSLENV`, never written to a log, temp file or disk, and never spliced into a shell command line. As soon as the account is created the forwarding is removed and your original `WSLENV` is restored, so later steps (including the dev-tools installer) never see it.
- **Bypasses two documented first-install pitfalls:** uses `--web-download` (Microsoft's own fix for installs hanging at 0.0%) and checks the Windows build number up front (WSL needs build 19041+), instead of failing partway with a confusing error.
- **No predictable temp files.** `setup-user.sh` runs as root, so it is copied into a file that `mktemp` has just created (random name, mode 0600, owned by root) rather than a fixed `/tmp` path that another user of an existing distro could create first and rewrite.
- **Re-runs reliably.** Whether a distro is already installed is read from the registry (`HKCU\...\Lxss`), not by parsing `wsl -l -q`, whose UTF-16 output on older wsl.exe builds made the check fail and the re-run try to install it again.
- **Survives the reboot.** A first-ever WSL install on a machine can require a Windows restart partway through. The script says so, offers **Restart now and continue automatically? [y/n]**, and after the restart continues the same install by itself, still in one-click mode if that is how you started (registered through `RunOnce`, removed before it starts) and tells you if you answered `n`. `/auto` uses the same mechanism and returns exit code 2 instead of waiting when `/no-restart-prompt` was given.

### Dev tools (Node, Docker, GitHub CLI)

`setup-dev-tools.sh` installs nvm/Node (LTS), Docker Engine, and the GitHub CLI inside a **Debian/Ubuntu-based** WSL distro. The nvm installer is pinned and only runs if its SHA-256 matches; Docker comes from Docker's own apt repository (Kali and others it doesn't publish for get the distro's `docker.io`), so `apt upgrade` keeps it current. Nothing is piped from the internet into a shell. On other distros it stops right away with a clear message instead of failing halfway. Two ways to run it:

- **During `wsl-setup.bat`** — after a distro is set up, the script offers to run it for you inside that distro (`[y/n]` prompt). Pick `y` and it runs unattended (the passwordless sudo set up above lets `apt`/Docker install without prompts).
- **Manually, anytime** — from inside a WSL shell:

  ```bash
  bash setup-dev-tools.sh
  ```

It is safe to re-run: Node is skipped if already installed, Docker/gh are skipped if present, and systemd is only enabled once (an existing `systemd=false` is flipped in place, not duplicated). After it adds you to the `docker` group you must open a new shell (or run `newgrp docker`) before `docker` works without `sudo`, and because it enables systemd you'll be told to run `wsl --shutdown` once for Docker to start automatically.

## Clean-machine test checklist (Windows 10/11)

- [ ] Run `wsl-setup.bat` on a clean Windows 10 22H2/Windows 11 VM or PC.
- [ ] Confirm UAC elevation prompt appears and script continues after approval.
- [ ] Verify `wsl --list --online` is fetched and full distro menu is displayed.
- [ ] Select default recommended distro and complete install + account creation.
- [ ] Confirm reboot/resume path when WSL features were just enabled.
- [ ] Rerun `wsl-setup.bat` and confirm idempotent behavior (no destructive reinstall).
- [ ] Run `wsl-setup.bat /list` and confirm it exits without elevation.
- [ ] Run unattended: `wsl-setup.bat /auto Ubuntu-24.04 /user dev /tools no` with `WSL_SETUP_PASS_B64` set.
- [ ] Confirm self-check reports PASS/WARN/FAIL and exit code matches.
- [ ] Save diagnostics report from menu 3 and confirm no password/secret appears.

## Testing

The in-distro shell logic is covered by a harness that needs neither Windows nor a real WSL distro:

```bash
bash test/run-tests.sh
```

It runs the real `setup-user.sh` (with `useradd`/`chpasswd`/`usermod` stubbed and `/etc` paths redirected) 100 times per scenario. The scenarios are: fresh machine, preserving an existing `[boot] systemd=true` (also when its last line has no newline), idempotent re-run, `[user]` without `default=`, a hand-edited `default = old`, sudo missing from the image (installed with apt-get, dnf, pacman or zypper; a failing or missing package manager only warns), and the admin group (`sudo`, else `wheel`, else carry on). The stubs record their arguments, so the tests also check that the account is created once, with a home directory and bash. Every run also checks that `chpasswd` got the exact password, using one full of shell- and cmd-special characters. It then sources `setup-dev-tools.sh` and runs its real `enable_systemd` across eight wsl.conf states. If PowerShell 7 (`pwsh`) is installed, `test/list-distros.tests.ps1` runs the real `list-distros.ps1` against a fake `wsl.exe`. It covers UTF-16 with/without BOM, UTF-8 with/without BOM, CRLF/LF/CR-CR-LF line endings, 0–3 intro lines, a localized header, network errors, a missing wsl.exe and a hang. Also with `pwsh` (it runs on Linux too; point `PWSH=` at it if it isn't on `PATH`), `test/bat-powershell.ps1` also runs. It pulls every PowerShell snippet out of `wsl-setup.bat` and `start.bat` and parses each one, along with the shipped `.ps1` files. It then runs the real username/menu validation against hostile input (`dev&calc`, `dEv`, `1&calc`, …) and the real password step, checking that the returned base64 decodes to exactly the password typed.

`test/install-wait.tests.ps1` runs `install-distro.ps1` and `wait-distro.ps1` against fake `wsl.exe` scripts. It checks the arguments passed, success, failure (with UTF-16 error output), a missing `wsl.exe`, network errors that are tried again (and others that are not), a success that installed nothing (restart needed), the launcher of an app-package distro (missing, failing, registering nothing, working), ready-after-retries, timeout and a pending reboot. `test/wsl-status.tests.ps1` does the same for `wsl-status.ps1`. `test/preflight.tests.ps1` runs `preflight.ps1` for every combination of feature state, hypervisor and firmware flag that matters, including values it can't read and the env hooks the end-to-end tests use. `test/resume.tests.ps1` runs `resume.ps1` (the `RunOnce` entry and the `shutdown` call) for both the menu's restart offer and `/auto`: the exact command it writes, refused sizes, values with `%` and quotes, the extra arguments, and that a restart exit code is reported and not hidden. `test/manage.tests.ps1` runs `manage.ps1` against a fake `wsl.exe`: which distros can be picked, a removal only with the exact name, failed, empty and oversized backups, and every other action. `test/selfcheck.tests.ps1` runs the real `selfcheck.ps1` against fake commands: a good distro, a missing account, the wrong default user, sudo that needs a password, systemd not running, missing or broken tools and a docker that can't run `hello-world`; it checks every `KIND|message` line, the summary count and the exit code. `test/diag.tests.ps1` runs `diag.ps1` against fake `wsl.exe` scripts: UTF-16 output, an error on stderr, a hang, no `wsl.exe`, a folder it can't write to (falls back to temp) and nowhere to write at all. Credentials stay in the environment throughout, and a fake prints the password back, so the tests check that the password (plain and base64) never reaches the report and that `wsl.exe` never receives it. On Windows the distro list is read from a test registry key, and the tests check that install paths aren't included.

`python3 test/mutation/mutate.py` is a mutation run for the nine PowerShell helpers and the two shell scripts: it plants one bug at a time (a wrong exit code, an inverted check, a dropped argument, a removed cleanup or safety step, a broken timeout, an account that is never created, a clobbered `wsl.conf`) and checks that the script's tests notice each one. A surviving mutant is a gap in the tests. Pass `wait`, `install`, `list`, `status`, `diag`, `preflight`, `resume`, `selfcheck`, `manage`, `user` or `devtools` to run one only. In `setup-dev-tools.sh` only the `wsl.conf` logic is mutated; the installers themselves are only run for real, in the real-WSL CI jobs. `--check` only tests, in an instant, that every planted bug still fits its script; `test/run-tests.sh` runs it first.

### End-to-end (opt-in)

```bash
E2E=1 WINE=wine MINGW_CC=x86_64-w64-mingw32-gcc PWSH=pwsh bash test/run-tests.sh
```

`test/e2e/run-e2e.sh` runs the **real `wsl-setup.bat` under Wine's `cmd.exe`**. `test/e2e/driver.py` types answers one prompt at a time, like a person would. These scenarios are covered:

- **Live list:** UTF-16 live list → invalid number → injection attempt → menu number → bad username → password mismatch → install → account setup → verification.
- **Re-run:** a re-run on an already-installed distro.
- **Offline:** offline fallback menu.
- **Install another:** a second distro in the same run.
- **Copy failure:** the script can't be copied into the distro → clean stop, no account touched, credentials never forwarded.
- **Distro never answers:** the install works but the distro can't start → *restart pending* when Windows says so, otherwise *did not become ready*; either way nothing runs in it and the menu's WSL status is re-read.
- **Pre-flight:** virtualization off → warned before any question; `n` → back to the main menu, nothing installed.
- **Diagnostics report:** an install fails after the password was typed, then menu 3 → the report is written next to the `.bat`, has the fake `wsl.exe` output in it, and contains neither the password nor its base64.
- **Restart and resume:** a first-ever install that needs a restart → `y` writes the `RunOnce` entry and calls `shutdown /r /t 30`, then the exact command line `RunOnce` holds is run and continues the setup; `/resume <Distro>` skips the distro list and the install for a distro that is already registered; a bad `/resume` name is refused before anything runs.
- **First WSL install on a PC:** `wsl.exe` reports success without installing the distro → the restart is offered at once, in the menu and with `/auto`.
- **Reboot not yet done:** the distro never becomes ready → the wait-timeout path and exit code 2, with the restart notice.
- **Unattended:** `/auto ... /tools no` with a password in the environment runs with no prompt, and the self-check's lines, summary and exit code 0 are checked; `/auto` against a distro that isn't in the live list, or with a bad `/user`, or without `/user`, is refused with a clear message; `/auto` with a pending restart and `/no-restart-prompt` reports it and exits 2 without scheduling anything; without that option it schedules the restart, and the `RunOnce` entry repeats the same command without the password. Started without administrator rights, `/auto` passes all its options to the elevated copy.
- **List without the menu:** `/list` prints the rows and exits; the menu never appears.

It checks that each menu number installs the right distro, `chpasswd` receives the exact password, `wsl.conf` and sudoers are written, and the credentials are forwarded into *only* the one `wsl.exe` call that needs them.

What's faked: `wsl.exe` (`test/e2e/fake_windows.py`), the registry lookup, the Windows build number and the admin check. `test/e2e/proxy.c` bridges `cmd.exe` to them, because Wine drops the exit code of Linux programs. Wine's `cmd.exe` is a reimplementation with a few gaps, and it can't print the menu entries themselves (see the note in `run-e2e.sh`).

### Continuous integration

Every pull request runs `.github/workflows/test.yml`:

- **Linux:** shellcheck, plus the whole suite above including the Wine end-to-end test, then the mutation run for the two shell scripts.
- **Linux, real distro images:** `test/distro-image.sh` runs the real `setup-user.sh` inside containers of Debian, Kali, Fedora, AlmaLinux, Oracle Linux, Arch and openSUSE (Tumbleweed and Leap), and checks the account and both sudo modes with each distro's own `sudo`.
- **Windows (real `cmd.exe` + Windows PowerShell 5.1):** every `.ps1` is parsed with 5.1. Then `test/e2e/windows/run_e2e_windows.py` runs the real `wsl-setup.bat` in a real console (ConPTY via `pywinpty`) through the same scenarios, and more that need real `cmd.exe`: the menu shown after setup (bad input, **Start WSL now**, back to the menu), `wsl.exe` itself failing with exit code -1 at the install and at each script-copy step, `start.bat` on its own (no distro, a distro that can't start, a working one, a named one, a bad name), and **Start WSL** from the main menu, and `/list` (the real rows, then exit) and `/auto ... /tools no` (the real Windows PowerShell 5.1 self-check runs and reports five passing checks, no prompt waits for a key). Pre-flight is covered too: a bad answer is asked again, `n` goes back to the main menu, `y` installs as usual, it's skipped for a distro that's already installed, and on the runner (where WSL 2 works) the real lookups give no warning. It also covers **Save a diagnostics report** after a failed install: a real elevated PowerShell 5.1 reads the real feature states and registry, and the test checks the report's contents and that the password is in none of it. Every scenario runs from a folder named `wsl-setup-main (1) & co!` (spaces, brackets, an ampersand and an exclamation mark). It types into the real masked `Read-Host` prompts, and the real registry lookup, `fltmc` and build check all run. Only `wsl.exe` is faked, by `WslShim.cs` → `fake_windows.py`. This job also checks the menu text itself, which Wine can't print.

- **Windows PowerShell 5.1, unit tests + mutation runs:** the unit tests of all nine PowerShell helpers run again on 5.1 (their fake `wsl.exe` scripts go through Git's `sh.exe` there), followed by the mutation run for each helper (including `resume` and `selfcheck`).

- **Windows, no fakes at all:** `Vampire/setup-wsl` makes sure WSL works on the hosted runner. Then `test/e2e/windows/run_real_wsl.py` drives the real `wsl-setup.bat` against Microsoft's `wsl.exe`, twice. Round 1 picks Debian from the live menu, so the `.bat` really runs `wsl --install -d Debian --web-download` and waits for the distro to boot. Round 2 re-runs on the now-installed distro and answers `y` to the dev-tools prompt, so `setup-dev-tools.sh` really installs nvm/Node, Docker and gh (all checked afterwards, plus the `docker` group and that `wsl.conf` keeps both `default=` and `systemd=true`). Finally it saves a diagnostics report and checks that it shows the real `wsl --version`, Debian as the default WSL 2 distro, a clean start of it, and no password. It also tries both sudo modes, a refused system account, and a full backup, removal and restore through **Manage installed distros**. In round 1 it also picks **Start WSL now** after setup and checks that a real shell opens as the new user and that `exit` returns to the menu. After each round it checks inside the real distro that the account exists, its password hash matches exactly what was typed, `sudo -n` works, the user is the distro's and the machine's default, and nothing is left in `/tmp`. Two more jobs run on their own machines: one installs Oracle Linux 9.5, which comes as an app package; the other starts the tool without options, accepts the recommended Ubuntu, and checks that the first plain `wsl` afterwards opens a shell with no questions.

What is still not covered: a first-ever WSL install on a PC where WSL isn't enabled yet (the real restart-needed path). The restart-and-continue code is exercised with a stand-in `shutdown.exe` and a test registry key, but CI runners already have WSL enabled and cannot really reboot; a real reboot has not been tested.

## Notes

- By default the Linux user has **passwordless sudo** — convenient for a personal dev machine, but any process running as that user can act as root. The classic menu asks which you want; `/auto` takes `/sudo password` (with `/tools no`, since an unattended install cannot type a password). Pick the password on a shared or security-sensitive machine. Running the setup again switches the mode. One-click uses the default.
- The folder the files sit in may have spaces, brackets, `&` and `!` in its path.
- Re-running the script against a distro that's already installed is safe — user creation is idempotent (`id -u ... || useradd ...`).
