<#
manage.ps1 - list, back up, remove ... the distros installed for this Windows
account, for wsl-setup.bat (main menu 4). The .bat asks the questions; this
script does the work and prints what happened.

-Action List      numbered list. Exit 0, or 3 when nothing is installed.
-Action Pick      prints the name behind number WSL_SETUP_PICK. Exit 1 if there
                  is none, or if the distro cannot be managed here.
-Action Default   makes WSL_SETUP_DISTRO the default distro.
-Action Export    saves it as <folder>\<name>-<date>-<time>.tar. The folder is
                  WSL_SETUP_EXPORT_DIR, else wsl-backups in the user profile.
                  Exit 3 = the drive may be too full, nothing done yet;
                  WSL_SETUP_EXPORT_FORCE=1 goes on anyway.
-Action Remove    deletes the distro and everything in it, only when
                  WSL_SETUP_CONFIRM is its exact name (upper/lower case too).
-Action Update    wsl --update
-Action Shutdown  wsl --shutdown
Exit 0 = done, 1 = not done (the reason is printed).

Values come in as environment variables, never on a command line that cmd
parses. A name goes onto wsl.exe's command line unquoted (wsl.exe takes quotes
as part of the name), so only plain names are accepted. Other names, and the
distros that Docker Desktop, Rancher Desktop and Podman keep for themselves,
are listed but cannot be picked.

-WslExe, WSL_SETUP_LXSS_FILE (lines of name|version|folder|default) and
WSL_SETUP_FREE_BYTES are stand-ins for the tests.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('List', 'Pick', 'Default', 'Export', 'Remove', 'Update', 'Shutdown')] [string]$Action,
    [string]$WslExe = 'wsl.exe'
)
$ErrorActionPreference = 'Stop'
$LxssKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'

function Fail([string]$m) { Write-Host "[ERROR] $m"; exit 1 }

# Runs wsl.exe with its output going straight to the window (through a pipe,
# PowerShell would garble its UTF-16). Exit code 0 is the only success:
# wsl.exe exits with -1 for its own errors.
function Invoke-Wsl([string]$WslArgs) {
    try {
        $p = Start-Process -FilePath $WslExe -ArgumentList $WslArgs -NoNewWindow -PassThru
        $null = $p.Handle   # 5.1: without this, ExitCode is $null after the exit
        $p.WaitForExit()
    } catch { Write-Host "could not run wsl.exe: $($_.Exception.Message)"; return $false }
    return ($p.ExitCode -eq 0)
}

# The registered distros, sorted by name so that List and Pick agree.
function Get-Distros {
    $all = @()
    if ($env:WSL_SETUP_LXSS_FILE) {
        foreach ($l in @(Get-Content -LiteralPath $env:WSL_SETUP_LXSS_FILE)) {
            if (-not $l) { continue }
            $f = $l -split '\|'
            $all += [pscustomobject]@{ Name = $f[0]; Version = $f[1]; Folder = $f[2]; Default = ($f[3] -eq 'default') }
        }
    } elseif (Test-Path -LiteralPath $LxssKey) {
        $def = [string](Get-Item -LiteralPath $LxssKey).GetValue('DefaultDistribution')
        foreach ($s in @(Get-ChildItem -LiteralPath $LxssKey)) {
            $name = $s.GetValue('DistributionName')
            if (-not $name) { continue }
            $all += [pscustomobject]@{ Name = [string]$name; Version = [string]$s.GetValue('Version')
                Folder = ([string]$s.GetValue('BasePath') -replace '^\\\\\?\\', ''); Default = ($s.PSChildName -eq $def) }
        }
    }
    return @($all | Sort-Object Name)
}

# Why a distro cannot be managed here; empty = it can.
function Get-Lock([string]$Name) {
    if ($Name -match '^(docker-desktop(-data)?|rancher-desktop(-data)?|podman-machine-.+)$') { return 'belongs to another app - manage it there' }
    if ($Name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { return 'unusual name - use wsl.exe yourself' }
    return ''
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:0.0} GB' -f ($Bytes / 1GB)) }
    return ('{0:0} MB' -f [Math]::Ceiling($Bytes / 1MB))
}

try { $distros = @(Get-Distros) } catch { Fail "Could not read the installed distros: $($_.Exception.Message)" }

if ($Action -eq 'List') {
    if (-not $distros.Count) { Write-Host '  No Linux distro is installed for this Windows account.'; exit 3 }
    $n = 0
    foreach ($d in $distros) {
        $n++
        $notes = @()
        if ($d.Version) { $notes += "WSL $($d.Version)" }
        if ($d.Default) { $notes += 'default' }
        $lock = Get-Lock $d.Name
        if ($lock) { $notes += $lock }
        Write-Host ("  $n.  $($d.Name)" + $(if ($notes.Count) { '   (' + ($notes -join ', ') + ')' }))
    }
    exit 0
}

if ($Action -eq 'Pick') {
    # Not a cast: "1&calc", "-1" and 99999999999 are simply no entry.
    if ($env:WSL_SETUP_PICK -cnotmatch '^[1-9][0-9]{0,3}$' -or [int]$env:WSL_SETUP_PICK -gt $distros.Count) { exit 1 }
    $name = $distros[[int]$env:WSL_SETUP_PICK - 1].Name
    if (Get-Lock $name) { exit 1 }
    Write-Output $name
    exit 0
}

if ($Action -eq 'Update') {
    if (Invoke-Wsl '--update') { Write-Host '[OK] WSL is up to date.'; exit 0 }
    Fail 'WSL could not be updated - its own message is just above.'
}
if ($Action -eq 'Shutdown') {
    if (Invoke-Wsl '--shutdown') { Write-Host '[OK] WSL is shut down. It starts again when you open a distro.'; exit 0 }
    Fail 'WSL could not be shut down - its own message is just above.'
}

# ---- everything below acts on one distro ------------------------------------
$d = @($distros | Where-Object { $_.Name -ceq $env:WSL_SETUP_DISTRO })
if ($d.Count -ne 1) { Fail 'That distro is not installed for this Windows account.' }
$d = $d[0]
$name = $d.Name
$lock = Get-Lock $name
if ($lock) { Fail "$name $lock." }

if ($Action -eq 'Default') {
    if (Invoke-Wsl "--set-default $name") { Write-Host "[OK] $name is now the default: typing wsl opens it."; exit 0 }
    Fail "$name could not be made the default - WSL's own message is just above."
}

if ($Action -eq 'Remove') {
    if ($env:WSL_SETUP_CONFIRM -cne $name) { Fail "The name does not match - nothing was removed." }
    if (-not (Invoke-Wsl "--unregister $name")) { Fail "$name could not be removed - WSL's own message is just above." }
    try { $left = @(Get-Distros | Where-Object { $_.Name -eq $name }).Count } catch { $left = 0 }
    if ($left) { Fail "WSL reported success, but $name is still installed. Restart Windows and look again." }
    Write-Host "[OK] $name and everything in it was removed."
    exit 0
}

# ---- Export -----------------------------------------------------------------
$dir = ([string]$env:WSL_SETUP_EXPORT_DIR).Replace('"', '').Trim()
if (-not $dir) { $dir = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'wsl-backups' }
if (-not [IO.Path]::IsPathRooted($dir)) { Fail "Give the whole folder path, for example D:\backups. Nothing was saved." }
try {
    $dir = [IO.Path]::GetFullPath($dir)
    [void][IO.Directory]::CreateDirectory($dir)
} catch { Fail "That folder cannot be used: $($_.Exception.Message)" }

# The virtual disk is at least as big as what goes into the backup. Its size
# or the free space may be unknown (WSL 1, a network folder): then just try.
$size = 0
if ($d.Folder) {
    $disk = Join-Path $d.Folder 'ext4.vhdx'
    if (Test-Path -LiteralPath $disk) { $size = (Get-Item -LiteralPath $disk).Length }
}
$free = -1
if ($env:WSL_SETUP_FREE_BYTES) { $free = [double]$env:WSL_SETUP_FREE_BYTES }
else { try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($dir))).AvailableFreeSpace } catch { } }
if ($size -gt 0 -and $free -ge 0 -and $free -lt $size -and $env:WSL_SETUP_EXPORT_FORCE -ne '1') {
    Write-Host "[WARN] The backup may need up to $(Format-Size $size), but only $(Format-Size $free) is free in $dir."
    exit 3
}

# Written under another name first, so a file called .tar is always complete.
$file = Join-Path $dir ($name + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.tar')
$part = $file + '.partial'
if ((Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath $part)) { Fail "$file already exists. Try again in a second." }
Write-Host "Backing up $name - this can take several minutes. Do not close this window."
[void](Invoke-Wsl "--terminate $name")
$ok = Invoke-Wsl "--export $name `"$part`""
if ($ok) { $ok = (Test-Path -LiteralPath $part) -and (Get-Item -LiteralPath $part).Length -gt 0 }
if ($ok) { try { [IO.File]::Move($part, $file) } catch { Write-Host $_.Exception.Message; $ok = $false } }
if (-not $ok) {
    Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    Fail "The backup failed and no file was kept. $name itself was not changed."
}
Write-Host "[OK] Backup saved: $file ($(Format-Size (Get-Item -LiteralPath $file).Length))"
Write-Host '     It holds everything in the distro, private keys too: keep it safe.'
Write-Host '     To restore it, in cmd or PowerShell (the folder is where it will live):'
Write-Host "       wsl --import $name `"$(Join-Path $dir $name)`" `"$file`""
exit 0
