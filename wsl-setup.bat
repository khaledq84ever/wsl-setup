@echo off
REM  This script's own folder and path are read while delayed expansion is
REM  still off: with it on, cmd drops every "!" from %~dp0 and %~f0, and a
REM  folder named e.g. "New!" could not be found again. From here on they are
REM  only used as !SELF_DIR! and !SELF_PATH!, which keeps the value intact.
setlocal DisableDelayedExpansion
set "SELF_DIR=%~dp0"
set "SELF_PATH=%~f0"
REM  "wsl-setup.bat /resume <Distro>": written by resume.ps1 into RunOnce
REM  when the user lets this tool restart Windows, so the setup continues
REM  after the next sign-in. Read here, with delayed expansion off, inside
REM  quotes; the name is checked with :MATCHRE before it is used anywhere.
set "RESUME_ASKED="
set "RESUME_DISTRO="
if /i "%~1"=="/resume" set "RESUME_ASKED=1"
if defined RESUME_ASKED set "RESUME_DISTRO=%~2"

REM  Command-line options, all read here with delayed expansion off:
REM    /auto <Distro>       unattended setup, then run the self-check
REM    /user <name>         the Linux account (required by /auto)
REM    /tools yes^|no       install the dev tools (default yes in /auto)
REM    /sudo password       /auto: sudo asks for the password (needs /tools no)
REM    /no-restart-prompt   /auto: never offer or schedule a restart
REM    /list                print the live distro list and exit
REM    /help                print this help and exit
REM    /menu                skip one-click and show the classic menu
REM    /oneclick            with /resume: go on in one-click mode
REM  No options at all means one-click (see :ONECLICKSTART). Values are
REM  validated before use; an unknown option stops with an error.
set "AUTO_MODE="
set "AUTO_DISTRO="
set "AUTO_USER="
set "AUTO_TOOLS=yes"
set "AUTO_SUDO=nopasswd"
set "AUTO_NORESTART="
set "LIST_ONLY="
set "HELP_ONLY="
set "MENU_ONLY="
set "ONECLICK="
set "ONECLICK_FINISH="
set "RESUME_ONECLICK="
set "FEATURESTRIED="
set "BADARG="
:PARSEARGS
if "%~1"=="" goto ARGSEND
REM  A word starting with / is the next option, never this one's value.
set "argVal=%~2"
set "argHasVal="
if defined argVal set "argHasVal=1"
if "%argVal:~0,1%"=="/" set "argHasVal="
if /i "%~1"=="/list" set "LIST_ONLY=1"
if /i "%~1"=="/list" goto NEXTARG
if /i "%~1"=="/help" set "HELP_ONLY=1"
if /i "%~1"=="/help" goto NEXTARG
if /i "%~1"=="/?" set "HELP_ONLY=1"
if /i "%~1"=="/?" goto NEXTARG
if /i "%~1"=="/menu" set "MENU_ONLY=1"
if /i "%~1"=="/menu" goto NEXTARG
if /i "%~1"=="/oneclick" set "RESUME_ONECLICK=1"
if /i "%~1"=="/oneclick" goto NEXTARG
if /i "%~1"=="/no-restart-prompt" set "AUTO_NORESTART=1"
if /i "%~1"=="/no-restart-prompt" goto NEXTARG
if /i "%~1"=="/resume" goto TAKEVAL
if /i "%~1"=="/auto" set "AUTO_MODE=1"
if /i "%~1"=="/auto" if defined argHasVal set "AUTO_DISTRO=%~2"
if /i "%~1"=="/auto" goto TAKEVAL
if /i "%~1"=="/user" if defined argHasVal set "AUTO_USER=%~2"
if /i "%~1"=="/user" goto TAKEVAL
REM  No value here is an error, not the default: it is refused further down.
if /i "%~1"=="/tools" set "AUTO_TOOLS=%~2"
if /i "%~1"=="/tools" goto TAKEVAL
if /i "%~1"=="/sudo" set "AUTO_SUDO=%~2"
if /i "%~1"=="/sudo" goto TAKEVAL
set "BADARG=%~1"
goto ARGSEND
:TAKEVAL
if defined argHasVal shift
:NEXTARG
shift
goto PARSEARGS
:ARGSEND
setlocal EnableDelayedExpansion
REM  No options at all -> one-click. /menu (or 0 / ? at a prompt) brings back
REM  the classic menu; /auto, /list and /help keep their own modes.
if not defined RESUME_ASKED if not defined AUTO_MODE if not defined LIST_ONLY if not defined HELP_ONLY if not defined MENU_ONLY set "ONECLICK=1"
REM  The self-check runs with the tools question answered for this run.
set "SELFCHECK_TOOLS=yes"
set "SUDO_MODE=nopasswd"
title WSL Setup

REM =====================================================================
REM  wsl-setup.bat
REM  WSL installer: pick a distro from a live list, the Linux account is
REM  created automatically; can also open the distro that is installed.
REM =====================================================================

REM WSL_UTF8=1 makes wsl.exe emit UTF-8 instead of UTF-16 when its output
REM is piped/redirected (which it always is under `for /f`) - without this,
REM parsing wsl.exe output in batch silently returns garbage.
set "WSL_UTF8=1"

REM  Remember any WSLENV the user already had, so the credential forwarding
REM  below can be added on top of it and then removed again cleanly.
set "origWSLENV=%WSLENV%"

REM --- ANSI colors (modern Windows Terminal / conhost both support this
REM     natively - no registry tweak needed on Win10 1909+/Win11). Falls
REM     back to harmless raw escape-looking text on truly ancient consoles.
for /f %%E in ('echo prompt $E^|cmd') do set "ESC=%%E"
set "CLR_RESET=%ESC%[0m"
set "CLR_CYAN=%ESC%[96m"
set "CLR_GREEN=%ESC%[92m"
set "CLR_YELLOW=%ESC%[93m"
set "CLR_RED=%ESC%[91m"
set "CLR_BOLD=%ESC%[1m"

REM  A typo must not quietly do something else: "/tool no" would otherwise
REM  install the tools.
if defined BADARG (
    echo %CLR_RED%[ERROR]%CLR_RESET% "!BADARG!" is not an option of this tool. Nothing was changed.
    echo         Run  wsl-setup.bat /help  to see the options.
    exit /b 1
)

REM --- Read-only options: no Administrator rights needed -----------------
if defined HELP_ONLY (
    echo Usage: wsl-setup.bat [options]
    echo.
    echo   No options             one-click: recommended distro, account, dev
    echo                         tools, then verify it all
    echo   /menu                  the classic menu ^(install, start, diagnostics^)
    echo   /list                  print every distro "wsl --list --online" offers
    echo   /auto ^<Distro^>         unattended: install, create the account, dev
    echo                         tools, then verify it all and report
    echo   /user ^<name^>           Linux account for /auto ^(required^)
    echo   /tools yes^|no          install Node, Docker and GitHub CLI ^(default yes^)
    echo   /sudo password         /auto: sudo asks for the password ^(needs /tools no^)
    echo   /no-restart-prompt     /auto: report a needed restart, never schedule one
    echo   /resume ^<Distro^>       continue after a restart ^(used by the tool itself^)
    echo.
    echo Exit codes for /auto: 0 all checks passed, 3 passed with warnings,
    echo                        2 a Windows restart is needed, 1 something failed.
    exit /b 0
)
if defined LIST_ONLY (
    if not exist "!SELF_DIR!list-distros.ps1" (
        echo %CLR_RED%[ERROR]%CLR_RESET% list-distros.ps1 is missing next to wsl-setup.bat.
        echo         Download the whole repo, not just the .bat.
        exit /b 1
    )
    echo.
    echo   Distros "wsl --list --online" offers:
    echo.
    set "listCount=0"
    for /f "usebackq tokens=1,2,3 delims=|" %%D in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!list-distros.ps1" -MarkInstalled`) do (
        set /a listCount+=1
        if "%%F"=="installed" (
            echo   %%D   %%E   [installed]
        ) else (
            echo   %%D   %%E
        )
    )
    if "!listCount!"=="0" (
        echo.
        echo %CLR_YELLOW%[WARN]%CLR_RESET% Could not read the live list. Check the internet
        echo         connection and run /list again.
        exit /b 1
    )
    echo.
    exit /b 0
)

REM --- Self-elevate to Administrator ---
REM  fltmc only succeeds elevated and, unlike `net session`, does not depend on
REM  the Server service - with that service stopped, `net session` always
REM  fails and the script would re-launch itself elevated forever.
REM  The script path goes to PowerShell via an env var, not spliced into the
REM  command string, so a folder name containing an apostrophe still works.
fltmc >nul 2>&1
if not "%errorlevel%"=="0" (
    echo This tool needs Administrator rights. Requesting elevation...
    set "WSL_SETUP_SELF=!SELF_PATH!"
    REM  /resume is passed on to the elevated copy: after a restart, RunOnce
    REM  starts this tool without admin rights. The distro name only goes
    REM  along if it is a plain name; otherwise just /resume, and the elevated
    REM  copy says the name is missing.
    set "WSL_SETUP_RESUME_ASKED=!RESUME_ASKED!"
    set "WSL_SETUP_RESUME_DISTRO=!RESUME_DISTRO!"
    set "WSL_SETUP_ONECLICK=!RESUME_ONECLICK!"
    set "WSL_SETUP_MENU=!MENU_ONLY!"
    REM  /auto goes along with all its options (RunOnce uses it too). The
    REM  snippet reads the AUTO_ variables set above and passes on only plain
    REM  values: a bad name is left out and a bad /tools becomes "invalid", so
    REM  the elevated copy stops with its usual message.
    powershell -NoProfile -Command "try { $a = @(); if ($env:WSL_SETUP_RESUME_ASKED) { $a += '/resume'; if ($env:WSL_SETUP_RESUME_DISTRO -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { $a += $env:WSL_SETUP_RESUME_DISTRO }; if ($env:WSL_SETUP_ONECLICK) { $a += '/oneclick' } }; if ($env:WSL_SETUP_MENU) { $a += '/menu' }; if ($env:AUTO_MODE) { $a += '/auto'; if ($env:AUTO_DISTRO -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { $a += $env:AUTO_DISTRO }; if ($env:AUTO_USER -cmatch '^[a-z_][a-z0-9_-]{0,31}$') { $a += '/user', $env:AUTO_USER }; $a += '/tools'; if ($env:AUTO_TOOLS -in 'yes', 'no') { $a += $env:AUTO_TOOLS } else { $a += 'invalid' }; if ($env:AUTO_SUDO -eq 'password') { $a += '/sudo', 'password' } elseif ($env:AUTO_SUDO -ne 'nopasswd') { $a += '/sudo', 'invalid' }; if ($env:AUTO_NORESTART) { $a += '/no-restart-prompt' } }; $p = @{ FilePath = $env:WSL_SETUP_SELF; Verb = 'RunAs'; ErrorAction = 'Stop' }; if ($a.Count) { $p.ArgumentList = $a }; Start-Process @p } catch { exit 1 }"
    if errorlevel 1 (
        echo.
        echo %CLR_RED%[ERROR]%CLR_RESET% Administrator rights were not granted - nothing was changed.
        echo         Re-run it and click "Yes" on the UAC prompt, or right-click
        echo         wsl-setup.bat and choose "Run as administrator".
        echo.
        if not defined AUTO_MODE pause
        exit /b 1
    )
    exit /b
)

REM --- Work from this script's own folder (an elevated window starts in
REM     System32). wsl.exe starts each Linux command in the current Windows
REM     folder, so the shipped .sh files can be copied into the distro by
REM     their plain name. That needs no wslpath call - and no Linux path
REM     coming back through `for /f`, which would lose a "!" in it.
cd /d "!SELF_DIR!"

REM --- Check Windows version supports WSL (needs Win10 build 19041+ or Win11) ---
for /f "usebackq delims=" %%b in (`powershell -NoProfile -Command "[System.Environment]::OSVersion.Version.Build"`) do set "winBuild=%%b"
REM  If PowerShell returned nothing, skip the check rather than crash on a
REM  malformed `if  LSS 19041` - wsl.exe will report a too-old build itself.
if not defined winBuild set "winBuild=99999"
if !winBuild! LSS 19041 (
    cls
    echo %CLR_CYAN%=========================================================%CLR_RESET%
    echo   %CLR_RED%[ERROR]%CLR_RESET% Windows build !winBuild! is too old for WSL.
    echo %CLR_CYAN%=========================================================%CLR_RESET%
    echo.
    echo   WSL needs Windows 10 build 19041 or higher, or Windows 11.
    echo   Update Windows first, then run this tool again. See:
    echo   https://learn.microsoft.com/windows/wsl/install-manual
    echo.
    if not defined AUTO_MODE pause
    exit /b 1
)

REM --- The helper files must sit next to this script. Check them all up
REM     front, so a partial download fails here with a clear list instead of
REM     halfway through an install.
set "missing="
for %%F in (setup-user.sh list-distros.ps1 install-distro.ps1 wait-distro.ps1 wsl-status.ps1 diag.ps1 preflight.ps1 resume.ps1 selfcheck.ps1 manage.ps1 start.bat) do (
    if not exist "!SELF_DIR!%%F" set "missing=!missing! %%F"
)
if defined missing (
    echo %CLR_RED%[ERROR]%CLR_RESET% These files are missing next to wsl-setup.bat:!missing!
    echo         Download the whole repo - not just the .bat - and run it again.
    echo.
    if not defined AUTO_MODE pause
    exit /b 1
)

REM --- A "continue after restart" entry is only ever used once: remove it
REM     at every start, whether this run came from it or not (a restart that
REM     was cancelled with shutdown /a would otherwise open the tool again
REM     at some later sign-in).
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!resume.ps1" -Action Clear >nul 2>&1
if defined RESUME_ASKED goto RESUME
if defined AUTO_MODE goto AUTOSTART
if defined ONECLICK goto ONECLICKSTART
goto MENUFRESH

REM --- One-click (no arguments): the whole setup with two typed answers ----
REM  The recommended distro is entry 1 (list-distros.ps1 -RecommendedFirst
REM  puts Ubuntu there), preselected, so pressing Enter is a complete choice.
REM  0 or ? still reaches the classic menu. Everything else - account,
REM  install, wait, dev tools, self-check - is the same engine the menu and
REM  /auto use; there is no second install path to drift.
:ONECLICKSTART
call :WSLSTATUS
cls
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo                 %CLR_BOLD%%CLR_CYAN%WSL AUTO SETUP%CLR_RESET%
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
if "!WSLSTATE!"=="OK" echo   %CLR_GREEN%[OK]%CLR_RESET% !WSLSTATUS!
if "!WSLSTATE!"=="INFO" echo   %CLR_YELLOW%[INFO]%CLR_RESET% !WSLSTATUS!
echo.
echo   This takes a Windows PC from nothing to a working WSL dev box:
echo   a Linux distro, your account, and the usual dev tools. You type
echo   only a username and a password.
echo.
call :FETCHLIST
goto SHOWMENU

REM --- Is WSL itself installed? (separate from any distro) ---
REM  A failed install attempt comes back here rather than to :MENU: it may
REM  have changed WSL's own state (just turned on, restart pending), and the
REM  line at the top of the menu should say so instead of what was true
REM  when the tool started.
:MENUFRESH
call :WSLSTATUS

REM --- Main menu: install a distro, or open the one already installed ---
:MENU
cls
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo                 %CLR_BOLD%%CLR_CYAN%WSL AUTO SETUP%CLR_RESET%
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
if "!WSLSTATE!"=="OK" echo   %CLR_GREEN%[OK]%CLR_RESET% !WSLSTATUS!
if "!WSLSTATE!"=="INFO" echo   %CLR_YELLOW%[INFO]%CLR_RESET% !WSLSTATUS!
echo.
echo   1.  Install a Linux distro
echo   2.  Start WSL - open the distro you already installed
echo   3.  Save a diagnostics report - to send when asking for help
echo   4.  Manage installed distros - back up, remove, set default, update
echo   0.  Exit
echo.
echo   First time installing WSL on this PC? A restart may be
echo   needed partway through - if this tool stops and says so,
echo   just restart and run it again; it will continue safely.
echo.

REM  Compared with delayed expansion only, never percent-expanded into a
REM  parsed line: a typed "1&something" must not run as a command in this
REM  elevated window.
set "choice="
set /p choice="Choose an option: "
if "!choice!"=="0" goto END
if "!choice!"=="1" goto DISTROMENU
if "!choice!"=="2" goto STARTWSL
if "!choice!"=="3" goto DIAG
if "!choice!"=="4" goto MANAGE
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% "!choice!" is not a valid option.
echo.
pause
goto MENU

REM --- Leaving one-click (0 / ? / q at its distro prompt): the classic menu
REM     stays classic from here on.
:MENUCLEAR
set "ONECLICK="
goto MENU

REM  Cancelled at the one-click summary: nothing was installed, so drop the
REM  credentials and the one-click mode.
:ONECLICKCANCEL
call :CLEARCREDS
set "wslUser="
set "ONECLICK="
echo.
echo   Nothing was installed.
echo.
pause
goto MENU

REM --- Menu entry "Start WSL": the shipped start.bat opens the default
REM     distro in this (already elevated) window. If WSL cannot start it
REM     says why and waits for a key itself; either way the menu comes back.
:STARTWSL
echo.
call "!SELF_DIR!start.bat"
title WSL Setup
goto MENU

REM --- Menu entry "Save a diagnostics report": diag.ps1 writes what Windows
REM     and wsl.exe say about WSL into a text file next to this script (or
REM     the temp folder) and opens it in Notepad. It prints the path itself:
REM     a path read back through `for /f` would lose a "!" in it. Credentials
REM     are cleared first; diag.ps1 also keeps them from wsl.exe and out of
REM     the report on its own.
:DIAG
call :CLEARCREDS
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!diag.ps1"
echo.
pause
goto MENU

REM --- Menu entry "Manage installed distros": manage.ps1 lists them and does
REM     the work, this part only asks. Everything typed reaches it as an
REM     environment variable. A name comes back from -Action Pick, which only
REM     ever prints plain ones (letters, digits, dot, dash, underscore).
:MANAGE
call :CLEARCREDS
cls
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   %CLR_BOLD%%CLR_CYAN%Manage installed distros%CLR_RESET%
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action List
echo.
echo   Type a number to manage that distro, or:
echo   u.  Update WSL
echo   s.  Shut down WSL - stops every distro
echo   0.  Back
echo.
set "choice="
set /p choice="Choose an option: "
if "!choice!"=="0" goto MENUFRESH
if /i "!choice!"=="u" goto MANAGEUPDATE
if /i "!choice!"=="s" goto MANAGESHUTDOWN
set "WSL_SETUP_PICK=!choice!"
set "manageName="
for /f "usebackq delims=" %%N in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Pick`) do set "manageName=%%N"
set "WSL_SETUP_PICK="
if defined manageName goto MANAGEONE
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% "!choice!" is not a distro you can manage here.
echo.
pause
goto MANAGE

:MANAGEUPDATE
echo.
echo   Updating can stop running distros. Save your work in them first.
call :ASKYES "Update WSL now? [y/n]: "
if not defined saidYes goto MANAGE
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Update
goto MANAGEDONE

:MANAGESHUTDOWN
echo.
echo   This stops every running distro, and Docker Desktop if it uses WSL.
echo   Save your work in them first.
call :ASKYES "Shut down WSL now? [y/n]: "
if not defined saidYes goto MANAGE
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Shutdown

:MANAGEDONE
echo.
pause
goto MANAGE

:MANAGEONE
set "WSL_SETUP_DISTRO=!manageName!"
echo.
echo   !manageName!
echo   1.  Open it
echo   2.  Make it the default - the one that "wsl" opens
echo   3.  Back it up to a file
echo   4.  Remove it - deletes everything in it
echo   0.  Back
echo.
set "choice="
set /p choice="Choose an option: "
if "!choice!"=="0" goto MANAGE
if "!choice!"=="1" goto MANAGEOPEN
if "!choice!"=="2" goto MANAGEDEFAULT
if "!choice!"=="3" goto MANAGEEXPORT
if "!choice!"=="4" goto MANAGEREMOVE
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% "!choice!" is not a valid option.
goto MANAGEONE

:MANAGEOPEN
echo.
call "!SELF_DIR!start.bat" !manageName!
title WSL Setup
goto MANAGE

:MANAGEDEFAULT
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Default
goto MANAGEDONE

:MANAGEEXPORT
echo.
echo   The backup is one .tar file with everything in !manageName!.
echo   Programs running in it are stopped first.
echo   Press Enter for the folder wsl-backups in your user folder, type
echo   another folder like D:\backups, or 0 to cancel.
echo.
set "WSL_SETUP_EXPORT_DIR="
set "WSL_SETUP_EXPORT_FORCE="
set /p WSL_SETUP_EXPORT_DIR="Save the backup in: "
if "!WSL_SETUP_EXPORT_DIR!"=="0" goto MANAGE
echo.
:MANAGEEXPORTRUN
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Export
if not "!errorlevel!"=="3" goto MANAGEDONE
if defined WSL_SETUP_EXPORT_FORCE goto MANAGEDONE
call :ASKYES "Try anyway? [y/n]: "
if not defined saidYes goto MANAGE
set "WSL_SETUP_EXPORT_FORCE=1"
goto MANAGEEXPORTRUN

REM  The typed name is compared in manage.ps1, not here: that way there is
REM  no path to "wsl --unregister" that skips the check.
:MANAGEREMOVE
echo.
echo %CLR_YELLOW%[WARN]%CLR_RESET% This permanently deletes !manageName!: every file, program
echo        and account in it. It cannot be undone. To keep a copy, press
echo        Enter now and back it up first.
echo.
set "WSL_SETUP_CONFIRM="
set /p WSL_SETUP_CONFIRM="Type the distro's name to delete it, or press Enter to cancel: "
if not defined WSL_SETUP_CONFIRM goto MANAGE
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!manage.ps1" -Action Remove
set "removeResult=!errorlevel!"
set "WSL_SETUP_CONFIRM="
if not "!removeResult!"=="0" goto MANAGEDONE
REM  The install list is fetched once per run: drop its [installed] mark.
if defined DISTROCOUNT for /l %%i in (1,1,!DISTROCOUNT!) do if /i "!DISTRONAME_%%i!"=="!manageName!" set "DISTROINSTALLED_%%i="
goto MANAGEDONE

REM --- Distro list (main menu entry 1, and "install another") ---
:DISTROMENU
call :FETCHLIST
goto SHOWMENU

REM --- Fetch the distro list into DISTRONAME_n / DISTROFRIENDLY_n ---
REM  The distro list only needs fetching once per run - a bad choice and
REM  "install another" come back here, and wsl.exe --list --online is slow.
:FETCHLIST
if defined DISTROCOUNT exit /b
echo.
echo   Fetching the list of available distros ...

REM  Parsing happens in list-distros.ps1, not here: wsl.exe prints UTF-16 when
REM  piped unless it is new enough to honour WSL_UTF8, and cmd cannot read
REM  UTF-16, so on older builds the list always came back empty. The script
REM  decodes the raw bytes, copes with any intro length or language, and
REM  prints NAME^|FRIENDLY lines. If it finds nothing, it shows what wsl.exe
REM  said on stderr, which for /f does not capture.
set "DISTROCOUNT=0"
REM  One-click recommends entry 1, so it asks for Ubuntu at the top.
set "LISTARGS=-MarkInstalled"
if defined ONECLICK set "LISTARGS=-MarkInstalled -RecommendedFirst"
for /f "usebackq tokens=1,2,3 delims=|" %%D in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!list-distros.ps1" !LISTARGS!`) do (
    set /a DISTROCOUNT+=1
    set "DISTRONAME_!DISTROCOUNT!=%%D"
    set "DISTROFRIENDLY_!DISTROCOUNT!=%%E"
    set "DISTROINSTALLED_!DISTROCOUNT!=%%F"
)

REM  The live list can legitimately fail (no internet/DNS, or wsl.exe not
REM  fully initialized yet on a brand-new machine - exactly when this tool
REM  is most likely to be run). Rather than dying here, fall back to a
REM  known-good fixed menu so the tool always reaches a working install
REM  path. The pause matters: the menu below starts with cls, which would
REM  otherwise wipe this warning and wsl.exe's own error before anyone
REM  could read them.
if "!DISTROCOUNT!"=="0" (
    echo.
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Could not read the live distro list from 'wsl.exe --list --online'.
    echo         Using the list Microsoft published when this tool was built
    echo         ^([offline list, cached 2026-12-28]^) - it needs no network.
    echo.
    set "fallbackCount=0"
    for /f "usebackq tokens=1,2,3 delims=|" %%D in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!list-distros.ps1" -Fallback !LISTARGS!`) do (
        set /a fallbackCount+=1
        set "DISTRONAME_!fallbackCount!=%%D"
        set "DISTROFRIENDLY_!fallbackCount!=%%E"
        set "DISTROINSTALLED_!fallbackCount!=%%F"
    )
    set "DISTROCOUNT=!fallbackCount!"
    if not defined AUTO_MODE if not defined ONECLICK pause
)
REM  If even the shipped catalog cannot be read (a broken download), keep one
REM  known-good entry rather than a menu with nothing to choose.
if "!DISTROCOUNT!"=="0" (
    set "DISTRONAME_1=Ubuntu"
    set "DISTROFRIENDLY_1=Ubuntu - latest LTS"
    set "DISTROCOUNT=1"
    if not defined AUTO_MODE if not defined ONECLICK pause
)
exit /b

:SHOWMENU
cls
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo                 %CLR_BOLD%%CLR_CYAN%WSL AUTO SETUP%CLR_RESET%
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
if "!WSLSTATE!"=="OK" echo   %CLR_GREEN%[OK]%CLR_RESET% !WSLSTATUS!
if "!WSLSTATE!"=="INFO" echo   %CLR_YELLOW%[INFO]%CLR_RESET% !WSLSTATUS!
echo.
if defined ONECLICK (
    echo   Recommended: 1.  !DISTROFRIENDLY_1!
    echo.
    echo   Press Enter to accept it, type another number, or 0 for the
    echo   classic menu.
) else (
    echo   Choose a distro to install:
)
echo.
for /l %%i in (1,1,!DISTROCOUNT!) do (
    if "!DISTROINSTALLED_%%i!"=="installed" (
        echo   %%i.  !DISTROFRIENDLY_%%i!   [installed]
    ) else (
        echo   %%i.  !DISTROFRIENDLY_%%i!
    )
)
echo   0.  Back
echo.

set "choice="
if defined ONECLICK (
    set /p choice="Install which distro [1]: "
    if "!choice!"=="" set "choice=1"
) else (
    set /p choice="Choose an option: "
)

if "!choice!"=="0" goto MENUCLEAR
if "!choice!"=="?" goto MENUCLEAR
if /i "!choice!"=="q" goto MENUCLEAR

REM  Validated without percent-expanding the choice into a parsed line: a typed
REM  "1&something" would otherwise run as a command in this elevated window.
set "CHK_VAL=!choice!"
set "CHK_RE=^[1-9][0-9]{0,3}$"
call :MATCHRE
if errorlevel 1 goto BADCHOICE
REM  Digits only from here on. A number past the end of the list simply has no
REM  DISTRONAME_n, which also covers the old GTR check, including numbers
REM  too big for cmd's 32-bit compare.
if not defined DISTRONAME_!choice! goto BADCHOICE
set "selectedName=!DISTRONAME_%choice%!"
set "selectedFriendly=!DISTROFRIENDLY_%choice%!"
goto GOTCHOICE

:BADCHOICE
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% "!choice!" is not a valid option.
echo.
pause
goto DISTROMENU

:GOTCHOICE
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Selected: !selectedFriendly!   [wsl.exe --install -d !selectedName!]
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
echo Checking whether !selectedFriendly! is already installed ...
REM  Ask the registry instead of parsing `wsl.exe -l -q`: older wsl.exe builds
REM  ignore WSL_UTF8 and print UTF-16, which `for /f` reads as garbage, so the
REM  check silently said "not installed" and a re-run then died trying to
REM  install a distro that already exists. Every registered distro has a
REM  DistributionName value under this key; the lookup is case-insensitive.
REM  The name reaches PowerShell as an env var, never spliced into the command.
call :ISINSTALLED

REM  Before anything is typed or installed: can this PC run WSL 2 at all?
REM  preflight.ps1 prints its own advice (virtualization off in the firmware,
REM  Virtual Machine Platform off or waiting for a restart) and exits 1 when
REM  the user should decide whether to go on (3, not 1: PowerShell itself
REM  exits 1 when a script fails, and that must not look like a warning).
REM  It never blocks: the install may still work, and wsl.exe reports real
REM  problems itself. The advice is about installing, so a distro that is
REM  already installed is not checked.
if "!alreadyInstalled!"=="1" (
    echo !selectedFriendly! is already installed - skipping install,
    echo continuing straight to account setup.
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!preflight.ps1"
    set "preResult=!errorlevel!"
)
if "!alreadyInstalled!"=="0" if "!preResult!"=="5" if not defined FEATURESTRIED goto FEATURESFIRST
REM  One-click asks no "Continue anyway?": a restart that is due comes first
REM  (the install could not work before it), a warning is only shown.
if "!alreadyInstalled!"=="0" if "!preResult!"=="4" if defined ONECLICK goto WAITREBOOT
if "!alreadyInstalled!"=="0" if "!preResult!"=="4" goto PREFLIGHTRESTART
if "!alreadyInstalled!"=="0" if "!preResult!"=="3" if defined ONECLICK goto ACCOUNT
if "!alreadyInstalled!"=="0" if "!preResult!"=="3" goto PREFLIGHTWARN
goto ACCOUNT

REM  Exit 5: the first WSL install on this PC. The features need a restart
REM  before any distro can be installed, so turn them on now and restart before
REM  asking for an account that would have to be typed again. Tried once per
REM  run and not after a restart, so it can never go round in circles. If it
REM  fails (an old wsl.exe does not know the option), the usual install follows.
:FEATURESFIRST
set "FEATURESTRIED=1"
echo Turning on the Windows features WSL needs ...
wsl.exe --install --no-distribution
if "!errorlevel!"=="0" goto WAITREBOOT
goto ACCOUNT

REM  Exit 4: Virtual Machine Platform was just turned on and Windows has not
REM  restarted since - a restart is the fix, so offer to do it and continue
REM  by itself. Declined: the usual "Continue anyway?".
:PREFLIGHTRESTART
call :OFFERRESTART
if "!errorlevel!"=="0" goto RESTARTING

REM  Compared with delayed expansion only, like the menus.
:PREFLIGHTWARN
set "goOn="
set /p goOn="Continue anyway? [y/n]: "
if /i "!goOn!"=="y" goto ACCOUNT
if /i "!goOn!"=="n" goto MENU
goto PREFLIGHTWARN

:ACCOUNT
echo.
echo   Set up the Linux account now - it will be created
echo   automatically, no need to type anything during install.
echo.

:ASKUSER
set "wslUser="
set /p wslUser="  New Linux username: "
if "!wslUser!"=="?" goto MENUCLEAR
if "!wslUser!"=="" (
    echo %CLR_RED%[ERROR]%CLR_RESET% Username cannot be empty.
    goto ASKUSER
)
if /i "!wslUser!"=="root" (
    echo %CLR_RED%[ERROR]%CLR_RESET% "root" already exists in every distro - pick a different,
    echo         new username so a real account actually gets created.
    goto ASKUSER
)

REM  Validate the username against Linux useradd rules BEFORE installing a whole
REM  distro, so an invalid name fails fast here with a clear message instead of
REM  blowing up cryptically mid-setup when `useradd` rejects it. Rules: start
REM  with a lowercase letter or underscore, then lowercase letters/digits/hyphen/
REM  underscore, max 32 chars. The check runs in PowerShell on an env var
REM  (see :MATCHRE) - not `echo ... | findstr`: findstr's [a-z] also matches
REM  most UPPERCASE letters, and the left side of a cmd pipe runs with delayed
REM  expansion off, so the value may not even reach findstr intact.
set "CHK_VAL=!wslUser!"
set "CHK_RE=^[a-z_][a-z0-9_-]{0,31}$"
call :MATCHRE
if errorlevel 1 (
    echo %CLR_RED%[ERROR]%CLR_RESET% "!wslUser!" is not a valid Linux username.
    echo         Use only lowercase letters, digits, hyphen and underscore, and
    echo         start with a lowercase letter or underscore, max 32 characters
    echo         ^(e.g. "dev", "my_user"^).
    goto ASKUSER
)

REM  The password is read, confirmed and base64-encoded entirely inside
REM  PowerShell - only the base64 text ever comes back into this script.
REM  Passing the raw password through `set` would corrupt it: with delayed
REM  expansion on, cmd silently strips every "!" (and carets next to it), so
REM  a password like "Pass!word" would end up as something the user never
REM  typed. Base64 has no cmd-special characters. "ERR:" can never be valid
REM  base64 output, so it is safe to use as an error marker.
:ASKPASS
set "PASS_B64="
for /f "usebackq delims=" %%p in (`powershell -NoProfile -Command "$a = Read-Host -AsSecureString '  New Linux password'; $b = Read-Host -AsSecureString '  Confirm password'; $p1 = [Net.NetworkCredential]::new('', $a).Password; $p2 = [Net.NetworkCredential]::new('', $b).Password; if ($p1.Length -eq 0) { 'ERR:EMPTY' } elseif ($p1 -cne $p2) { 'ERR:MISMATCH' } else { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($p1)) }"`) do set "PASS_B64=%%p"

if "!PASS_B64!"=="ERR:EMPTY" (
    echo %CLR_RED%[ERROR]%CLR_RESET% Password cannot be empty.
    goto ASKPASS
)
if "!PASS_B64!"=="ERR:MISMATCH" (
    echo %CLR_RED%[ERROR]%CLR_RESET% The passwords did not match - try again.
    goto ASKPASS
)
if "!PASS_B64!"=="" (
    echo %CLR_RED%[ERROR]%CLR_RESET% Could not read the password via PowerShell.
    pause
    goto MENU
)

REM  One-click keeps the default: it promises no other questions, and its dev
REM  tools install without prompts. Only an exact 2 picks the safer mode.
set "SUDO_MODE=nopasswd"
if defined ONECLICK goto SUDODONE
:ASKSUDO
echo.
echo   sudo runs commands as administrator inside Linux:
echo     1  No password needed - convenient
echo     2  Ask for my password - safer
set "sudoChoice="
set /p sudoChoice="  sudo mode [1]: "
if "!sudoChoice!"=="" set "sudoChoice=1"
if "!sudoChoice!"=="2" set "SUDO_MODE=password"
if not "!sudoChoice!"=="1" if not "!sudoChoice!"=="2" goto ASKSUDO
:SUDODONE

REM  One-click: everything is decided now, so show one summary line and ask a
REM  single question that defaults to yes. The dev tools are installed without
REM  a second question further down.
if defined ONECLICK (
    echo.
    echo %CLR_CYAN%=========================================================%CLR_RESET%
    echo   Installing !selectedFriendly! with dev tools for user "!wslUser!"
    echo %CLR_CYAN%=========================================================%CLR_RESET%
    echo.
    set "startNow="
    set /p startNow="Press Enter to start, or type n to cancel: "
    if /i "!startNow!"=="n" goto ONECLICKCANCEL
    if "!startNow!"=="?" goto ONECLICKCANCEL
)

echo.
if "!alreadyInstalled!"=="0" (
    echo Installing !selectedFriendly! ...
    echo ^(--web-download is used to avoid a known WSL bug where install
    echo   can hang at 0.0%% - see Microsoft's WSL install docs^)

    REM  install-distro.ps1 shows a progress bar, returns wsl.exe's exit
    REM  code, and prints wsl.exe's output itself if the install fails.
    powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!install-distro.ps1" -Distro "!selectedName!" -Friendly "!selectedFriendly!"
    set "installResult=!errorlevel!"
    REM  4: only the Windows features were turned on, the distro comes after
    REM  the restart. Waiting for it now would be pointless.
    if "!installResult!"=="4" goto WAITREBOOT

    if not "!installResult!"=="0" (
        echo %CLR_RED%[ERROR]%CLR_RESET% wsl.exe --install failed for "!selectedName!" - output above.
        echo         If this is the very first WSL install on this PC, Windows
        echo         may need a restart to finish enabling WSL. Restart, then
        echo         run this tool again.
        echo         For help, choose 3 in the main menu: it saves a report you can send.
        call :CLEARCREDS
        pause
        goto MENUFRESH
    )
)

echo.
echo Waiting for !selectedFriendly! to finish initializing ...
echo ^(a first-ever WSL launch on this PC can take several minutes -
echo   it is extracting and booting the distro for the first time^)

powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!wait-distro.ps1" -Distro "!selectedName!"
set "waitResult=!errorlevel!"

if "!waitResult!"=="0" goto READY

if "!waitResult!"=="2" goto WAITREBOOT

echo %CLR_RED%[ERROR]%CLR_RESET% !selectedFriendly! did not become ready in time.
echo         Try launching it manually first: wsl -d !selectedName!
echo         If that also hangs, Windows may need a restart to finish
echo         enabling WSL. Restart your PC, then run this tool again
echo         and pick the same option - it will pick up where it left off.
echo         For help, choose 3 in the main menu: it saves a report you can send.
call :CLEARCREDS
pause
goto MENUFRESH

REM  Restart pending: offer to restart now and continue by itself after the
REM  next sign-in. The credentials are cleared first - they are never kept
REM  for after the restart, the user types them again.
:WAITREBOOT
echo %CLR_YELLOW%[RESTART]%CLR_RESET% Windows needs a restart to finish enabling WSL.
echo         This is normal the first time WSL is set up on a PC.
echo         !selectedFriendly! cannot start before that. After the
echo         restart, run this tool again and pick the same option - it
echo         will pick up where it left off.
call :CLEARCREDS
if defined AUTO_MODE goto AUTORESTART
call :OFFERRESTART
if "!errorlevel!"=="0" goto RESTARTING
set "ONECLICK="
pause
goto MENUFRESH

REM  /auto and a restart is needed: with /no-restart-prompt only say so (exit
REM  2, the caller restarts and runs the same command again). Otherwise write
REM  the RunOnce entry and restart, so the same command continues by itself.
:AUTORESTART
if defined AUTO_NORESTART (
    echo.
    echo Restart Windows, then run the same /auto command again. It picks up
    echo where it left off.
    exit /b 2
)
echo.
echo Scheduling the restart; the same /auto command continues automatically
echo after the next sign-in.
call :SCHEDULERESTART
if "!errorlevel!"=="0" exit /b 2
echo %CLR_RED%[ERROR]%CLR_RESET% Could not schedule the restart -
echo         restart Windows yourself, then run the same command again.
exit /b 1

REM  resume.ps1 has written the RunOnce entry and scheduled the restart, and
REM  said so. Nothing is left to do here.
:RESTARTING
echo.
pause
exit /b

:READY
echo Creating user "!wslUser!" automatically ...
if not "!SUDO_MODE!"=="password" echo Granting passwordless sudo so system commands run without a prompt ...

REM  cmd.exe treats a literal |, ||, &&, or > as ITS OWN operator even
REM  inside double quotes - a single-line `bash -c "... | chpasswd ..."`
REM  with several of those gets silently chopped into multiple cmd-level
REM  commands and never reaches bash intact. The username/password are
REM  also never spliced as raw text into any parsed command line: they're
REM  base64-encoded and forwarded through WSLENV, then decoded inside the
REM  shipped setup-user.sh, which is executed as `bash <path>` instead.

set "WSL_SETUP_USER_RAW=!wslUser!"
set "USER_B64="
for /f "usebackq delims=" %%B in (`powershell -NoProfile -Command "[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($env:WSL_SETUP_USER_RAW))"`) do set "USER_B64=%%B"
set "WSL_SETUP_USER_RAW="

REM  Copy the shipped setup-user.sh into the distro, strip any CR (a CRLF
REM  checkout on Windows would otherwise break bash parsing), and run it as
REM  root. It reads USER_B64/PASS_B64 from the environment, forwarded via
REM  WSLENV for that one call only. Running `bash <path>` with no shell metacharacters on the command
REM  line avoids cmd.exe mangling a pipe, redirect, or && even inside quotes.
REM  Every value captured with `for /f` below is cleared first: when nothing
REM  comes back, `for /f` leaves the variable untouched, and on a second
REM  "install another" round a stale value from the first distro would be
REM  silently reused - e.g. reporting [OK] for a user check that failed.
REM  The copy goes into a file that root's own mktemp just created: a random
REM  name, owned by root, mode 0600. A fixed /tmp name could be created first
REM  by another user of an already-installed distro, who would then own the
REM  file and could rewrite it before it runs here as root.
REM  Results are compared with 0, not `if errorlevel 1`: wsl.exe exits with
REM  -1 for its own errors, which `if errorlevel 1` treats as success.
set "TMPSCRIPT="
for /f "usebackq delims=" %%T in (`wsl.exe -d !selectedName! -u root -- mktemp /tmp/wsl_setup_user.XXXXXXXX`) do set "TMPSCRIPT=%%T"
if not defined TMPSCRIPT goto COPYFAIL
wsl.exe -d !selectedName! -u root -- cp ./setup-user.sh "!TMPSCRIPT!"
if not "!errorlevel!"=="0" goto COPYFAIL
wsl.exe -d !selectedName! -u root -- sed -i "s/\r$//" "!TMPSCRIPT!"
if not "!errorlevel!"=="0" goto COPYFAIL
REM  Forward the credentials into exactly this one call, then stop at once.
REM  Otherwise every later wsl.exe call in this window - including
REM  setup-dev-tools.sh, which runs installers from the internet - would
REM  still receive PASS_B64 in its environment.
if defined origWSLENV (
    set "WSLENV=USER_B64:PASS_B64:SUDO_MODE:!origWSLENV!"
) else (
    set "WSLENV=USER_B64:PASS_B64:SUDO_MODE"
)
wsl.exe -d !selectedName! -u root -- bash "!TMPSCRIPT!"
set "userScriptResult=!errorlevel!"
call :CLEARCREDS
wsl.exe -d !selectedName! -u root -- rm -f "!TMPSCRIPT!" >nul 2>&1

if not "!userScriptResult!"=="0" (
    echo %CLR_RED%[ERROR]%CLR_RESET% Creating the Linux user failed inside !selectedFriendly!. See output above.
    echo         For help, choose 3 in the main menu: it saves a report you can send.
    if defined AUTO_MODE (
        set "AUTOREASON=Creating the Linux user failed inside !selectedFriendly!."
        goto AUTOFAIL
    )
    set "wslUser="
    pause
    goto MENU
)

REM  Some distros (Ubuntu, Fedora, openSUSE ...) have a first-run script that WSL
REM  starts at the first plain `wsl`: it asks for an account, or on Ubuntu about
REM  sending metrics. The account exists now, so mark that script as done, like
REM  WSL does itself after it ran. WSL reads the mark when the distro starts.
set "WSL_SETUP_DISTRO=!selectedName!"
powershell -NoProfile -Command "try { Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction Stop | Where-Object { $_.GetValue('DistributionName') -eq $env:WSL_SETUP_DISTRO -and $_.GetValue('RunOOBE') } | ForEach-Object { Set-ItemProperty -LiteralPath $_.PSPath -Name RunOOBE -Value 0 } } catch { }"

echo Restarting !selectedFriendly! so the new default user takes effect ...
wsl.exe --terminate !selectedName! >nul 2>&1

echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Verifying registration
echo %CLR_CYAN%=========================================================%CLR_RESET%
REM --- Right after --terminate the WSL service can briefly report
REM     WSL_E_DISTRO_NOT_FOUND even though the distro is fine - retry
REM     instead of failing on the first check.
set "verifyOk=0"
for /l %%i in (1,1,10) do (
    if "!verifyOk!"=="0" (
        wsl.exe -d !selectedName! -u !wslUser! -- id -un >nul 2>&1
        if "!errorlevel!"=="0" (
            set "verifyOk=1"
        ) else (
            timeout /t 2 >nul
        )
    )
)

if "!verifyOk!"=="1" (
    echo %CLR_GREEN%[OK]%CLR_RESET% User "!wslUser!" is registered in !selectedFriendly!.
) else (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Could not confirm user "!wslUser!". Check manually with:
    echo        wsl -d !selectedName! cat /etc/passwd
    if defined AUTO_MODE (
        set "AUTOREASON=Could not confirm user !wslUser! in !selectedFriendly!."
        goto AUTOFAIL
    )
    pause
    goto ASKAGAIN
)

set "defUser="
for /f "usebackq delims=" %%w in (`wsl.exe -d !selectedName! -- whoami 2^>nul`) do set "defUser=%%w"
if /i "!defUser!"=="!wslUser!" (
    echo %CLR_GREEN%[OK]%CLR_RESET% "!wslUser!" is set as the default user in !selectedFriendly!.
) else (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Default user may not be applied yet ^(got "!defUser!"^). Try:
    echo        wsl --terminate !selectedName!  then  wsl -d !selectedName!
)

echo Making !selectedFriendly! the default so plain "wsl" opens it ...
wsl.exe --set-default !selectedName! >nul 2>&1

set "cleanCheck="
for /f "usebackq delims=" %%c in (`wsl.exe -- whoami 2^>nul`) do set "cleanCheck=%%c"
if /i "!cleanCheck!"=="!wslUser!" (
    echo %CLR_GREEN%[OK]%CLR_RESET% Typing "wsl" in any cmd/PowerShell window now logs straight
    echo      into !selectedFriendly! as "!wslUser!" - no prompts, no errors.
) else (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% "wsl" did not come up clean as "!wslUser!" ^(got "!cleanCheck!"^).
    echo        Check with: wsl --status  and  wsl -l -v
)

REM  The self-check needs the account name after the prompts are done.
set "SETUP_USER=!wslUser!"
set "wslUser="
REM  From here on the install is done: finish the one-click promises (dev
REM  tools and self-check) under a separate flag, and drop one-click mode so
REM  any later menu or retry is an ordinary classic run.
if defined ONECLICK (
    set "ONECLICK_FINISH=1"
    set "TOOLSFAILED="
    set "ONECLICK="
)

REM --- Show what WSL itself now reports, so the result is visible, not
REM     just claimed: WSL version/default distro, then every distro with its
REM     WSL version. Printed straight to the console, not parsed.
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   WSL status after setup
echo %CLR_CYAN%=========================================================%CLR_RESET%
wsl.exe --status
echo.
wsl.exe --list --verbose
echo.
echo To open !selectedFriendly! later as Administrator, run start.bat next to
echo this script, or pick "Start WSL" in the main menu. If WSL cannot start,
echo it tells you why. Or just type "wsl" in any terminal.

echo.
echo %CLR_GREEN%=========================================================%CLR_RESET%
echo   Registration complete. No username/password was written
echo   to any file, log, or disk - only used in memory to create
echo   the account, then cleared.
echo %CLR_GREEN%=========================================================%CLR_RESET%
echo.
if defined AUTO_MODE goto AUTODEVTOOLS
REM  One-click: the dev tools were part of the promise on the summary line, so
REM  install them without asking again. Missing script: skip them, and tell the
REM  self-check not to expect them.
if defined ONECLICK_FINISH (
    if not exist "!SELF_DIR!setup-dev-tools.sh" (
        echo %CLR_YELLOW%[WARN]%CLR_RESET% setup-dev-tools.sh is missing next to wsl-setup.bat -
        echo        dev tools were skipped. Download the whole repo to install them.
        set "SELFCHECK_TOOLS=no"
        set "TOOLSFAILED=1"
        goto ONECLICKSELFCHECK
    )
    echo.
    echo Installing dev tools ^(Node, Docker, GitHub CLI^) inside !selectedFriendly! ...
    goto RUNDEVTOOLS
)
pause

REM --- Optional: run setup-dev-tools.sh inside the new distro ---
REM  Offered here (not chained automatically) so the core WSL setup stays fast
REM  and self-contained; dev tools are a separate, slower, network-heavy step.
REM  Runs as the distro's default user (the account just created) - no -u needed,
REM  and the NOPASSWD sudo granted above lets its apt/docker steps run unattended.
if not exist "!SELF_DIR!setup-dev-tools.sh" goto ASKAGAIN
echo.
set "devChoice="
set /p devChoice="Install dev tools now inside !selectedFriendly! - Node, Docker, GitHub CLI? [y/n]: "
if /i not "!devChoice!"=="y" goto ASKAGAIN
goto RUNDEVTOOLS

REM  /auto: the dev tools are installed unless /tools no was given.
:AUTODEVTOOLS
if /i not "!AUTO_TOOLS!"=="yes" goto AUTOSELFCHECK
if not exist "!SELF_DIR!setup-dev-tools.sh" (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% setup-dev-tools.sh is missing next to wsl-setup.bat -
    echo        dev tools were skipped. Download the whole repo to install them.
    set "AUTOWARN=1"
    goto AUTOSELFCHECK
)

:RUNDEVTOOLS
echo.
echo Running setup-dev-tools.sh inside !selectedFriendly! ...
if "!SUDO_MODE!"=="password" echo Type your new Linux password when sudo asks for it.
REM  Copy it by its plain name (see the cd at the top) into a private temp file
REM  (the new user's own mktemp - see the note at setup-user.sh above), strip
REM  CR - the file may be checked out with CRLF on Windows - then run it as
REM  `bash <path>` with no shell metacharacters on the command line.
set "DEVTMP="
for /f "usebackq delims=" %%T in (`wsl.exe -d !selectedName! -- mktemp /tmp/wsl_setup_devtools.XXXXXXXX`) do set "DEVTMP=%%T"
if not defined DEVTMP goto DEVCOPYFAIL
wsl.exe -d !selectedName! -- cp ./setup-dev-tools.sh "!DEVTMP!"
if not "!errorlevel!"=="0" goto DEVCOPYFAIL
wsl.exe -d !selectedName! -- sed -i "s/\r$//" "!DEVTMP!"
if not "!errorlevel!"=="0" goto DEVCOPYFAIL
wsl.exe -d !selectedName! -- bash "!DEVTMP!"
set "devResult=!errorlevel!"
wsl.exe -d !selectedName! -- rm -f "!DEVTMP!" >nul 2>&1
if not "!devResult!"=="0" (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Dev-tools setup reported an error above. To try again, run
    echo        start.bat ^(it opens WSL in this folder^) and type: bash setup-dev-tools.sh
    REM  Do not let the self-check then report the same problem as a failure.
    if defined ONECLICK_FINISH set "SELFCHECK_TOOLS=no"
    REM  But the run did not go through cleanly either.
    set "TOOLSFAILED=1"
    set "AUTOWARN=1"
) else (
    echo %CLR_GREEN%[OK]%CLR_RESET% Dev-tools setup finished.
)
echo.
if defined AUTO_MODE goto AUTOSELFCHECK
if defined ONECLICK_FINISH goto ONECLICKSELFCHECK
pause
goto ASKAGAIN

:DEVCOPYFAIL
echo %CLR_YELLOW%[WARN]%CLR_RESET% Could not copy setup-dev-tools.sh into !selectedFriendly! - dev tools
echo        were NOT installed. Your WSL account itself is set up fine. To install
echo        them later, run start.bat ^(it opens WSL in this folder^) and type:
echo        bash setup-dev-tools.sh
if defined DEVTMP wsl.exe -d !selectedName! -- rm -f "!DEVTMP!" >nul 2>&1
echo.
if defined AUTO_MODE (
    set "AUTOWARN=1"
    goto AUTOSELFCHECK
)
if defined ONECLICK_FINISH (
    set "SELFCHECK_TOOLS=no"
    set "TOOLSFAILED=1"
    goto ONECLICKSELFCHECK
)
pause

:ASKAGAIN
REM  What next: the distro just set up can be opened right here, without
REM  leaving the tool and hunting for start.bat. No cls - the results above
REM  stay readable. Compared with delayed expansion only, like the main menu.
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Setup finished. What next?
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
echo   1.  Start WSL now - open !selectedFriendly!
echo   2.  Install another distro
echo   0.  Exit
echo.
set "again="
set /p again="Choose an option: "
if "!again!"=="0" goto END
if "!again!"=="1" goto STARTAFTER
if "!again!"=="2" (
    call :WSLSTATUS
    goto DISTROMENU
)
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% "!again!" is not a valid option.
goto ASKAGAIN

REM --- "Start WSL now": start.bat opens the distro just set up - by name,
REM     because it is not the default yet if the checks above ended early -
REM     in this window; typing exit there comes back to this menu.
REM     If WSL cannot start, start.bat says why and waits for a key itself.
REM     The name is one this tool listed itself: letters, digits, . _ -
:STARTAFTER
echo.
call "!SELF_DIR!start.bat" "!selectedName!"
title WSL Setup
goto ASKAGAIN

REM --- Started as "wsl-setup.bat /resume <Distro>" after a restart ---
REM  The name came from the command line: checked before anything uses it.
REM  A registered distro goes straight on; otherwise it must be one that the
REM  distro list offers (its friendly name comes from there). Then the usual
REM  path from :GOTCHOICE: pre-flight, account questions, install, wait.
:RESUME
set "RESUME_ASKED="
set "FEATURESTRIED=1"
if defined RESUME_ONECLICK set "ONECLICK=1"
call :WSLSTATUS
cls
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo                 %CLR_BOLD%%CLR_CYAN%WSL AUTO SETUP%CLR_RESET%
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
if "!WSLSTATE!"=="OK" echo   %CLR_GREEN%[OK]%CLR_RESET% !WSLSTATUS!
if "!WSLSTATE!"=="INFO" echo   %CLR_YELLOW%[INFO]%CLR_RESET% !WSLSTATUS!
echo.
echo   Continuing the setup after the restart.
echo.
set "CHK_VAL=!RESUME_DISTRO!"
set "CHK_RE=^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
call :MATCHRE
if errorlevel 1 goto RESUMEBADNAME
set "selectedName=!RESUME_DISTRO!"
set "selectedFriendly=!RESUME_DISTRO!"
call :ISINSTALLED
if "!alreadyInstalled!"=="1" goto RESUMEASK
call :FETCHLIST
REM  A goto loop, not for /l: Wine's cmd cannot expand !NAME_%%i!.
set "resumeIdx=0"
:RESUMEFIND
set /a resumeIdx+=1
if !resumeIdx! GTR !DISTROCOUNT! goto RESUMENOTFOUND
if /i not "!DISTRONAME_%resumeIdx%!"=="!RESUME_DISTRO!" goto RESUMEFIND
set "selectedName=!DISTRONAME_%resumeIdx%!"
set "selectedFriendly=!DISTROFRIENDLY_%resumeIdx%!"

:RESUMEASK
set "goOn="
set /p goOn="Continue setting up !selectedFriendly! now? [y/n]: "
if /i "!goOn!"=="y" goto GOTCHOICE
if /i "!goOn!"=="n" goto MENU
goto RESUMEASK

:RESUMEBADNAME
echo %CLR_YELLOW%[WARN]%CLR_RESET% The restart did not leave a distro name to continue with
echo        ^("!RESUME_DISTRO!"^). Pick the distro again from the list.
echo.
pause
goto DISTROMENU

:RESUMENOTFOUND
echo %CLR_YELLOW%[WARN]%CLR_RESET% "!RESUME_DISTRO!" is not installed and not in the list of distros
echo        WSL offers. Pick the distro again from the list.
echo.
pause
goto SHOWMENU

REM --- /auto: unattended install, account, dev tools, then the self-check ---
REM  Never pauses and asks nothing except the Linux password (unless
REM  WSL_SETUP_PASS_B64 is set, for CI). Exit codes: 0 every check passed,
REM  3 passed with warnings, 2 Windows must restart first, 1 something failed.
:AUTOSTART
set "AUTOWARN="
set "SELFCHECK_TOOLS=!AUTO_TOOLS!"
call :WSLSTATUS
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Automatic setup: !AUTO_DISTRO!
echo %CLR_CYAN%=========================================================%CLR_RESET%
if "!WSLSTATE!"=="OK" echo   %CLR_GREEN%[OK]%CLR_RESET% !WSLSTATUS!
if "!WSLSTATE!"=="INFO" echo   %CLR_YELLOW%[INFO]%CLR_RESET% !WSLSTATUS!
echo.
set "CHK_VAL=!AUTO_DISTRO!"
set "CHK_RE=^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
call :MATCHRE
if errorlevel 1 (
    set "AUTOREASON=/auto needs a distro name, for example: wsl-setup.bat /auto Ubuntu-24.04 /user dev"
    goto AUTOFAIL
)
if /i not "!AUTO_TOOLS!"=="yes" if /i not "!AUTO_TOOLS!"=="no" (
    set "AUTOREASON=/tools must be yes or no."
    goto AUTOFAIL
)
if /i not "!AUTO_SUDO!"=="nopasswd" if /i not "!AUTO_SUDO!"=="password" (
    set "AUTOREASON=/sudo must be password or nopasswd."
    goto AUTOFAIL
)
if /i "!AUTO_SUDO!"=="password" if /i not "!AUTO_TOOLS!"=="no" (
    set "AUTOREASON=/sudo password needs /tools no: installing them would stop to ask for the password."
    goto AUTOFAIL
)
if /i "!AUTO_SUDO!"=="password" set "SUDO_MODE=password"
set "CHK_VAL=!AUTO_USER!"
set "CHK_RE=^[a-z_][a-z0-9_-]{0,31}$"
call :MATCHRE
if errorlevel 1 (
    set "AUTOREASON=/auto needs /user ^<name^>: lowercase letters, digits, - or _, starting with a letter or _."
    goto AUTOFAIL
)
if "!AUTO_USER!"=="root" (
    set "AUTOREASON=/user root: root already exists in every distro. Pick a new username."
    goto AUTOFAIL
)

set "selectedName=!AUTO_DISTRO!"
set "selectedFriendly=!AUTO_DISTRO!"
call :ISINSTALLED
if "!alreadyInstalled!"=="1" (
    echo !selectedName! is already installed - skipping install.
    goto AUTODISTROFOUND
)

REM  Not installed: the name must be one the live list offers (the list is
REM  also what supplies the friendly name and the real spelling). A goto loop,
REM  like :RESUMEFIND - Wine's cmd cannot expand !DISTRONAME_%%i! in for /l.
call :FETCHLIST
set "autoIdx=0"
set "autoFound="
:AUTOFIND
set /a autoIdx+=1
if !autoIdx! GTR !DISTROCOUNT! goto AUTOFINDEND
if /i not "!DISTRONAME_%autoIdx%!"=="!AUTO_DISTRO!" goto AUTOFIND
set "autoFound=1"
set "selectedName=!DISTRONAME_%autoIdx%!"
set "selectedFriendly=!DISTROFRIENDLY_%autoIdx%!"
goto AUTOFINDEND
:AUTOFINDEND
if not defined autoFound (
    set "AUTOREASON=!AUTO_DISTRO! is not offered by wsl --list --online. Run wsl-setup.bat /list to see the names."
    goto AUTOFAIL
)

REM  Can this PC run WSL 2? Never blocking: a warning only makes the run
REM  finish with exit code 3 after everything else has passed.
echo Selected: !selectedFriendly! ^(!selectedName!^)
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!preflight.ps1"
set "preResult=!errorlevel!"
if "!preResult!"=="4" goto AUTOPREFLIGHTRESTART
if "!preResult!"=="3" set "AUTOWARN=1"

:AUTODISTROFOUND
set "PASS_B64=!WSL_SETUP_PASS_B64!"
if not defined PASS_B64 (
    echo   Auto mode: type the Linux password for "!AUTO_USER!" ^(asked once,
    echo   never saved^).
    for /f "usebackq delims=" %%p in (`powershell -NoProfile -Command "$a = Read-Host -AsSecureString '  New Linux password'; $p = [Net.NetworkCredential]::new('', $a).Password; if ($p.Length -eq 0) { 'ERR:EMPTY' } else { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($p)) }"`) do set "PASS_B64=%%p"
)
if "!PASS_B64!"=="ERR:EMPTY" (
    set "AUTOREASON=The Linux password cannot be empty."
    goto AUTOFAIL
)
if not defined PASS_B64 (
    set "AUTOREASON=Could not read the Linux password. Set WSL_SETUP_PASS_B64 for unattended runs."
    goto AUTOFAIL
)
REM  Checked before the distro is downloaded: a plain password, or base64 of
REM  UTF-16 text, would otherwise fail or set another password at the end.
REM  Line breaks at the end are fine, the shell drops them.
powershell -NoProfile -Command "try { $t = (New-Object Text.UTF8Encoding $false, $true).GetString([Convert]::FromBase64String($env:PASS_B64)).TrimEnd([char]10) } catch { exit 1 }; if ($t.Length -eq 0 -or $t -match '[\x00-\x1f\x7f]') { exit 1 }; exit 0"
if not "!errorlevel!"=="0" (
    set "AUTOREASON=WSL_SETUP_PASS_B64 is not the base64 of a UTF-8 password. The README shows how to make it."
    goto AUTOFAIL
)
set "wslUser=!AUTO_USER!"

if "!alreadyInstalled!"=="0" (
    echo Installing !selectedFriendly! ...
    powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!install-distro.ps1" -Distro "!selectedName!" -Friendly "!selectedFriendly!"
    set "installResult=!errorlevel!"
    if "!installResult!"=="4" goto WAITREBOOT
    if not "!installResult!"=="0" (
        set "AUTOREASON=wsl.exe --install failed for !selectedName!."
        goto AUTOFAIL
    )
)
echo Waiting for !selectedFriendly! to finish initializing ...
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!wait-distro.ps1" -Distro "!selectedName!"
set "waitResult=!errorlevel!"
if "!waitResult!"=="2" goto AUTORESTART
if not "!waitResult!"=="0" (
    set "AUTOREASON=!selectedFriendly! did not become ready in time."
    goto AUTOFAIL
)
goto READY

:AUTOPREFLIGHTRESTART
if defined AUTO_NORESTART (
    echo.
    echo Virtual Machine Platform waits for a restart. Restart Windows, then
    echo run the same /auto command again.
    exit /b 2
)
echo.
echo Virtual Machine Platform waits for a restart; scheduling it now. The
echo same /auto command continues automatically after the next sign-in.
call :SCHEDULERESTART
if "!errorlevel!"=="0" exit /b 2
echo %CLR_RED%[ERROR]%CLR_RESET% Could not schedule the restart -
echo         restart Windows yourself, then run the same command again.
exit /b 1

REM --- Self-check, shared by /auto and one-click ------------------------
REM  selfcheck.ps1 prints KIND^|message lines. The one-click run uses the same
REM  helper as /auto (and the same account name), so the two cannot drift.
:ONECLICKSELFCHECK
REM  The one-click run ends here: another distro is set up the classic way,
REM  with its own question about the dev tools.
set "ONECLICK_FINISH="
call :SHOWSELFCHECK
if defined TOOLSFAILED set "checkWarned=1"
echo.
if defined checkFailed (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% The self-check found problems - see [FAIL] above.
    echo        Your distro and account are set up; choose 3 in the main menu
    echo        to save a report if you need help.
) else if defined checkWarned (
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Setup finished, with the warnings above.
) else (
    echo %CLR_GREEN%[OK]%CLR_RESET% Setup finished and every check passed.
)
goto ASKAGAIN

:AUTOSELFCHECK
call :SHOWSELFCHECK
if defined checkFailed (
    echo.
    echo %CLR_RED%[ERROR]%CLR_RESET% The self-check found problems - see [FAIL] above.
    echo         Run wsl-setup.bat without /auto and choose 3 to save a report.
    exit /b 1
)
if defined checkWarned set "AUTOWARN=1"
if defined AUTOWARN (
    echo.
    echo %CLR_YELLOW%[WARN]%CLR_RESET% Every check passed, with the warnings above.
    exit /b 3
)
echo.
echo %CLR_GREEN%[OK]%CLR_RESET% Automatic setup finished and every check passed.
exit /b 0

:SHOWSELFCHECK
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Verifying the setup
echo %CLR_CYAN%=========================================================%CLR_RESET%
set "checkFailed="
set "checkWarned="
set "checkDone="
REM  The dev tools turned systemd on, which counts from the next start of the
REM  distro: restart it, or Docker's service would not be running yet.
if /i "!SELFCHECK_TOOLS!"=="yes" wsl.exe --terminate !selectedName! >nul 2>&1
for /f "usebackq tokens=1,* delims=|" %%A in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!selfcheck.ps1" -Distro "!selectedName!" -User "!SETUP_USER!" -Tools "!SELFCHECK_TOOLS!" -Sudo "!SUDO_MODE!"`) do (
    if /i "%%A"=="PASS" echo   %CLR_GREEN%[OK]%CLR_RESET% %%B
    if /i "%%A"=="WARN" (
        echo   %CLR_YELLOW%[WARN]%CLR_RESET% %%B
        set "checkWarned=1"
    )
    if /i "%%A"=="FAIL" (
        echo   %CLR_RED%[FAIL]%CLR_RESET% %%B
        set "checkFailed=1"
    )
    if /i "%%A"=="SELFCHECK" (
        echo   %%B
        set "checkDone=1"
    )
)
REM  The summary is selfcheck.ps1's last line. Without it the script died
REM  half way: no [FAIL] was printed, but nothing was proven either.
if not defined checkDone (
    echo   %CLR_RED%[FAIL]%CLR_RESET% The self-check did not finish - see any message above.
    set "checkFailed=1"
)
exit /b

:AUTOFAIL
echo.
echo %CLR_RED%[ERROR]%CLR_RESET% !AUTOREASON!
echo         Run wsl-setup.bat /list to see distro names, or run it without
echo         /auto and choose 3 in the menu to save a diagnostics report.
call :CLEARCREDS
exit /b 1

REM --- Offer to restart Windows now and continue automatically ---
REM  For selectedName. Exit 0 = the restart is scheduled (resume.ps1 said so
REM  itself); 1 = declined or it did not work (resume.ps1 said why).
:OFFERRESTART
echo.
echo   This tool can restart Windows for you and then continue by itself
echo   after you sign in again, with !selectedFriendly!. The Linux username
echo   and password are not saved: you type them again after the restart.
echo   Save your open work first.
:OFFERASK
set "rs="
set /p rs="Restart now and continue automatically? [y/n]: "
if /i "!rs!"=="n" exit /b 1
if /i not "!rs!"=="y" goto OFFERASK
set "WSL_SETUP_SELF=!SELF_PATH!"
set "WSL_SETUP_RESUME_DISTRO=!selectedName!"
REM  One-click stays one-click after the restart.
set "WSL_SETUP_RESUME_ARGS="
if defined ONECLICK set "WSL_SETUP_RESUME_ARGS= /oneclick"
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!resume.ps1" -Action Restart
if "!errorlevel!"=="0" exit /b 0
exit /b 1

REM --- /auto: same entry, but "/auto <Distro> /user <name> ..." ---------
REM  The account name was validated before this point, and the tools answer
REM  is yes or no, so the extra arguments are plain letters, digits, - _ /.
REM  They follow the distro name directly, so they start with a space
REM  (resume.ps1 refuses them otherwise).
:SCHEDULERESTART
set "WSL_SETUP_SELF=!SELF_PATH!"
set "WSL_SETUP_RESUME_DISTRO=!selectedName!"
set "WSL_SETUP_RESUME_MODE=Auto"
set "WSL_SETUP_RESUME_ARGS= /user !AUTO_USER! /tools !AUTO_TOOLS!"
if "!SUDO_MODE!"=="password" set "WSL_SETUP_RESUME_ARGS=!WSL_SETUP_RESUME_ARGS! /sudo password"
powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!resume.ps1" -Action Restart -Mode Auto
if "!errorlevel!"=="0" exit /b 0
exit /b 1

:END
echo.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo   Done.
echo %CLR_CYAN%=========================================================%CLR_RESET%
echo.
pause
exit /b

REM --- setup-user.sh could not be copied into the distro ---
:COPYFAIL
echo %CLR_RED%[ERROR]%CLR_RESET% Could not copy setup-user.sh into !selectedFriendly! - no account
echo         was created. See any output above, then try again. If this
echo         folder is on a drive WSL cannot see, such as some network
echo         shares, copy the folder to C:\ and run it from there.
echo         For help, choose 3 in the main menu: it saves a report you can send.
if defined TMPSCRIPT wsl.exe -d !selectedName! -u root -- rm -f "!TMPSCRIPT!" >nul 2>&1
call :CLEARCREDS
if defined AUTO_MODE (
    set "AUTOREASON=Could not copy setup-user.sh into !selectedFriendly! - no account was created."
    goto AUTOFAIL
)
set "wslUser="
pause
goto MENU

REM --- Ask a y/n question until it is answered; saidYes is set for y ---
:ASKYES
set "saidYes="
set "yn="
set /p yn=%1
if /i "!yn!"=="y" set "saidYes=1"
if /i "!yn!"=="y" exit /b
if /i "!yn!"=="n" exit /b
goto ASKYES

REM --- Is the distro named in selectedName registered for this account? ---
REM  Sets alreadyInstalled to 1 or 0. See the note at :GOTCHOICE.
:ISINSTALLED
set "alreadyInstalled=0"
set "WSL_SETUP_DISTRO=!selectedName!"
powershell -NoProfile -Command "$n = $env:WSL_SETUP_DISTRO; $hit = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue | Where-Object { $_.GetValue('DistributionName') -eq $n }; if ($hit) { exit 0 } else { exit 1 }"
if "!errorlevel!"=="0" set "alreadyInstalled=1"
exit /b

REM --- Ask wsl-status.ps1 whether WSL itself is installed ---
REM  Sets WSLSTATE to OK / INFO and WSLSTATUS to the message, shown at the top
REM  of the menu. Purely informational: wsl.exe --install sets WSL up either
REM  way. Cleared first so a failed check never shows a stale result.
:WSLSTATUS
set "WSLSTATE="
set "WSLSTATUS="
for /f "usebackq tokens=1,* delims=|" %%A in (`powershell -NoProfile -ExecutionPolicy Bypass -File "!SELF_DIR!wsl-status.ps1"`) do (
    set "WSLSTATE=%%A"
    set "WSLSTATUS=%%B"
)
exit /b

REM --- Drop the base64 credentials and restore the caller's WSLENV ---
:CLEARCREDS
set "PASS_B64="
set "USER_B64="
set "WSLENV=!origWSLENV!"
exit /b

REM --- Case-sensitive regex check: exit 0 if env CHK_VAL matches CHK_RE ---
REM  Both are passed as environment variables, so the value is never parsed
REM  by cmd and may safely contain & | ^ ! %% or quotes.
:MATCHRE
powershell -NoProfile -Command "if ($env:CHK_VAL -cmatch $env:CHK_RE) { exit 0 } else { exit 1 }"
exit /b %errorlevel%
