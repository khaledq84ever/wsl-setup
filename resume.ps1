<#
resume.ps1 - "restart now and continue automatically", for wsl-setup.bat.

A first-ever WSL install can need a Windows restart halfway through. Instead
of asking the user to remember to run the tool again, wsl-setup.bat can:
  -Action Restart  write a RunOnce entry for the signed-in Windows account
                   that starts wsl-setup.bat /resume <Distro> at the next
                   sign-in, then schedule a restart (shutdown.exe /r /t 30).
                   If the restart cannot be scheduled, the entry is removed
                   again: nothing is left behind.
  -Action Clear    remove that entry if it is there. wsl-setup.bat does this
                   at every start, so an entry never outlives one use (Windows
                   also deletes a RunOnce value itself just before running it).
  -Action Show     print the entry's command line, or nothing.

Exit codes: 0 = done (for Restart: entry written and restart scheduled),
1 = Restart refused or failed - a message says why, and nothing was changed.

The entry runs, at sign-in:
  "C:\Windows\System32\cmd.exe" /c ""<full path of wsl-setup.bat>" /resume <Distro>"
cmd.exe strips the outer pair of quotes, as it does for a double-click, so a
folder with spaces, brackets, & or ! still works. Refused (with a message to
restart by hand) are: a distro name other than letters, digits, . _ - ; a
path with % or " in it (cmd.exe would expand %...% in that command line); and
a command line over 260 characters (the documented RunOnce limit). Nothing
here stores the username or password: after the restart they are asked again.

-Mode Auto (env WSL_SETUP_RESUME_MODE=Auto) writes "/auto <Distro>"
instead of "/resume <Distro>", and WSL_SETUP_RESUME_ARGS (for example
" /user dev /tools yes") is appended so an unattended run starts the same
way after the restart. Extra args are limited to letters, digits, space,
dot, slash, underscore and hyphen.

Values come in as environment variables, never spliced into a command:
WSL_SETUP_SELF (the .bat's full path), WSL_SETUP_RESUME_DISTRO,
WSL_SETUP_RESUME_MODE and WSL_SETUP_RESUME_ARGS.
-RunOnceKey / -StoreFile / -ShutdownExe / -DelaySec exist for the tests
(test/resume.tests.ps1). The end-to-end tests cannot pass parameters and use
WSL_SETUP_RUNONCE_KEY, WSL_SETUP_RUNONCE_FILE (a plain file instead of the
registry - Linux has none) and WSL_SETUP_SHUTDOWN_EXE. WSL_SETUP_THIS_USER and
WSL_SETUP_SIGNED_IN_USER replace the account lookup. Unset in normal use.
#>
param(
    [Parameter(Mandatory)] [ValidateSet('Restart', 'Clear', 'Show')] [string]$Action,
    [ValidateSet('Resume', 'Auto')] [string]$Mode = $(if ($env:WSL_SETUP_RESUME_MODE) { $env:WSL_SETUP_RESUME_MODE } else { 'Resume' }),
    [string]$ExtraArgs = $env:WSL_SETUP_RESUME_ARGS,
    [string]$Distro = $env:WSL_SETUP_RESUME_DISTRO,
    [string]$BatPath = $env:WSL_SETUP_SELF,
    [string]$RunOnceKey = $(if ($env:WSL_SETUP_RUNONCE_KEY) { $env:WSL_SETUP_RUNONCE_KEY } else {
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' }),
    [string]$StoreFile = $env:WSL_SETUP_RUNONCE_FILE,
    [string]$ShutdownExe = $(if ($env:WSL_SETUP_SHUTDOWN_EXE) { $env:WSL_SETUP_SHUTDOWN_EXE } else {
        $(if ($env:SystemRoot) { $env:SystemRoot } else { 'C:\Windows' }) + '\System32\shutdown.exe' }),
    [int]$DelaySec = 30,
    [string]$ThisUser = $env:WSL_SETUP_THIS_USER,
    [string]$SignedInUser = $env:WSL_SETUP_SIGNED_IN_USER
)
$ErrorActionPreference = 'Stop'
$ValueName = 'WslSetupResume'

function Get-Entry {
    if ($StoreFile) {
        if (Test-Path -LiteralPath $StoreFile) { return [IO.File]::ReadAllText($StoreFile) }
        return $null
    }
    try { return [string](Get-ItemProperty -LiteralPath $RunOnceKey -Name $ValueName -ErrorAction Stop).$ValueName }
    catch { return $null }
}
function Set-Entry([string]$cmd) {
    if ($StoreFile) { [IO.File]::WriteAllText($StoreFile, $cmd); return }
    if (-not (Test-Path -LiteralPath $RunOnceKey)) { New-Item -Path $RunOnceKey -Force | Out-Null }
    New-ItemProperty -LiteralPath $RunOnceKey -Name $ValueName -Value $cmd -PropertyType String -Force | Out-Null
}
function Remove-Entry {
    if ($StoreFile) { Remove-Item -LiteralPath $StoreFile -Force -ErrorAction SilentlyContinue; return }
    Remove-ItemProperty -LiteralPath $RunOnceKey -Name $ValueName -ErrorAction SilentlyContinue
}
function Say([string]$tag, [ConsoleColor]$color, [string[]]$lines) {
    Write-Host ''
    Write-Host $tag -ForegroundColor $color -NoNewline
    Write-Host (' ' + $lines[0])
    foreach ($l in @($lines | Select-Object -Skip 1)) { Write-Host ('       ' + $l) }
}
function Refuse([string[]]$why) {
    Say '[ERROR]' Red ($why + @('Nothing was changed. Restart Windows yourself, then run this',
                               'tool again and pick the same distro.'))
    exit 1
}

if ($Action -eq 'Clear') {
    try { Remove-Entry } catch { }
    exit 0
}
if ($Action -eq 'Show') {
    $e = Get-Entry
    if ($e) { Write-Output $e }
    exit 0
}

# ---- Restart ----------------------------------------------------------------
if ($Distro -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
    Refuse @('Cannot continue automatically: "' + $Distro + '" is not a distro name.')
}
if (-not $BatPath -or $BatPath.Contains('"') -or $BatPath.Contains('%') -or -not ($BatPath -match '^[A-Za-z]:\\|^\\\\')) {
    Refuse @('Cannot continue automatically from this folder (its path is',
             'missing or has a % in it): Windows would not find the tool again.')
}
if ($ExtraArgs -and $ExtraArgs -notmatch '^( [A-Za-z0-9_./-]+)*$') {
    Refuse @('Cannot continue automatically: the extra options contain',
             'characters Windows would change in the command line.')
}
$sysRoot = if ($env:SystemRoot) { $env:SystemRoot } else { 'C:\Windows' }
$verb = if ($Mode -eq 'Auto') { '/auto ' } else { '/resume ' }
$cmd = '"' + ($sysRoot.TrimEnd('\') + '\System32\cmd.exe') + '" /c ""' + $BatPath + '" ' + $verb + $Distro + $ExtraArgs + '"'
if ($cmd.Length -gt 260) {
    Refuse @('Cannot continue automatically: the path of this folder is too long',
             'for Windows to start the tool again by itself.')
}

try {
    Set-Entry $cmd
} catch {
    Refuse @('Could not save the "continue after restart" entry: ' + $_.Exception.Message)
}

$started = $false
try {
    & $ShutdownExe /r /t $DelaySec /c 'WSL Setup will continue after the restart. Save your open work now.' 2>&1 | ForEach-Object { Write-Host ('  ' + $_) }
    $started = ($LASTEXITCODE -eq 0)
} catch { $started = $false }
if (-not $started) {
    try { Remove-Entry } catch { }
    Say '[ERROR]' Red @('Windows did not accept the restart (another restart or shutdown',
                        'may already be scheduled). Nothing was changed. Restart Windows',
                        'yourself, then run this tool again and pick the same distro.')
    exit 1
}

Say '[OK]' Green @("Windows restarts in $DelaySec seconds. Save your open work now.",
                   'After you sign in again, this tool opens by itself: click "Yes"',
                   "when Windows asks for administrator rights, and it continues with $Distro.",
                   'You will type the Linux username and password again - they are never saved.',
                   'Changed your mind? Run  shutdown /a  in a terminal to cancel the restart;',
                   'the tool then opens at your next sign-in instead (close it if you like).')

# RunOnce and distros belong to one Windows account. When a standard user
# approves the UAC prompt with an administrator's password, this window runs
# as that administrator, and nothing would open for the person signing in.
if (-not $ThisUser) { try { $ThisUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { } }
if (-not $SignedInUser) { try { $SignedInUser = [string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName } catch { } }
if ($ThisUser -and $SignedInUser -and $ThisUser -ne $SignedInUser) {
    Say '[WARN]' Yellow @("This window runs as $ThisUser, but $SignedInUser is signed in to Windows.",
                          "The setup continues by itself only when $ThisUser signs in.")
}
exit 0
