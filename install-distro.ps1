<#
install-distro.ps1 - run `wsl.exe --install -d <Distro> --no-launch --web-download`
with a progress bar, for wsl-setup.bat.

Exit codes: 0 = the distro is installed, 4 = Windows must restart first, any
other = failed (wsl.exe's own exit code). On failure, wsl.exe's output is
printed (decoded - it may be UTF-16) so the user can see why.

wsl.exe exits 0 in two cases where the distro is not there yet, so its
registration is checked afterwards:
- The first WSL install on a PC: wsl.exe only turns the Windows features on,
  says a restart is needed and skips the distro -> exit 4.
- The older "legacy" distros (see $Legacy): with --no-launch only their app
  package is installed. Their own launcher registers them; "install --root"
  is its unattended mode, which asks for no Linux account.

This used to be generated at runtime by wsl-setup.bat with `echo` lines. As a
shipped file it can be tested directly, and the distro names arrive as
parameters, not spliced into PowerShell source (a friendly name with an
apostrophe used to break the generated script).

A download that fails with a temporary network error is tried again, twice.

-WslExe / -PollMs / -AppsDir / -RetrySec and WSL_SETUP_LXSS_FILE (lines of name|..., instead
of the registry) exist for the test harness; wsl-setup.bat uses the defaults.
#>
param(
    [Parameter(Mandatory)] [string]$Distro,
    [string]$Friendly = $Distro,
    [string]$WslExe = 'wsl.exe',
    [int]$PollMs = 300,
    [double]$RetrySec = 5,
    [string]$AppsDir = "$env:LOCALAPPDATA\Microsoft\WindowsApps"
)
$ErrorActionPreference = 'Stop'

# Distros Microsoft still offers only as an app package, and the package family
# of each ("Distributions" in microsoft/WSL's DistributionInfo.json).
$Legacy = @{
    'OracleLinux_7_9'              = '3810OracleAmericaInc.OracleLinux7.9_dm28ctvqnhe9g'
    'OracleLinux_8_10'             = '3810OracleAmericaInc.OracleLinux8.10_dm28ctvqnhe9g'
    'OracleLinux_9_5'              = '3810OracleAmericaInc.OracleLinux9.5_dm28ctvqnhe9g'
    'SUSE-Linux-Enterprise-15-SP6' = '46932SUSE.SUSELinuxEnterprise15SP6_022rs5jcyhyac'
}

# wsl.exe's codes for network errors that often pass by themselves (hex: HTTP
# 408, 429, 500, 504). list-distros.ps1 has the same line.
$Transient = 'HTTP_E_STATUS_(BAD_GATEWAY|SERVICE_UNAVAIL)|WININET_E_(TIMEOUT|CANNOT_CONNECT|NAME_NOT_RESOLVED|CONNECTION_ABORTED|CONNECTION_RESET|INVALID_SERVER_RESPONSE)|0x801901(98|ad|f4|f8)'

function Test-Registered {
    if ($env:WSL_SETUP_LXSS_FILE) {
        $names = @(Get-Content -LiteralPath $env:WSL_SETUP_LXSS_FILE -ErrorAction SilentlyContinue | ForEach-Object { ($_ -split '\|')[0] })
    } else {
        $names = @(Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
            ForEach-Object { $_.GetValue('DistributionName') })
    }
    return ($names -contains $Distro)
}

function Read-WslLog([string]$Path) {
    # wsl.exe may write UTF-16LE without a BOM; dropping the NULs turns its
    # ASCII text back into something readable either way.
    # Always returns a [string]: on Windows PowerShell 5.1, Get-Content -Raw
    # of a still-empty log returns $null, and $null -replace ... stays $null -
    # which made [regex]::Matches throw on the very first progress poll and
    # turned a running install into "install failed".
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try { $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop } catch { return '' }
    if ($null -eq $text) { return '' }
    return ([string]$text) -replace "`0", ''
}

$tmp = [IO.Path]::GetTempPath()
$outLog = Join-Path $tmp "wsl_setup_install_$PID.log"
$errLog = Join-Path $tmp "wsl_setup_install_${PID}_err.log"

# Runs one program with a progress bar and returns its exit code. What it wrote
# is shown only if it failed. -Retries: how often a temporary network error may
# start it again (wsl.exe deletes an incomplete download itself).
function Invoke-Step([string]$Exe, [string[]]$Arguments, [string]$Activity, [int]$Retries = 0) {
    try {
        $proc = Start-Process -FilePath $Exe -PassThru -NoNewWindow -ArgumentList $Arguments `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    } catch {
        Write-Host "Could not start ${Exe}: $($_.Exception.Message)"
        return 1
    }
    # Windows PowerShell 5.1 quirk: without touching .Handle while the process is
    # alive, ExitCode stays $null after it exits, and `exit $null` is exit 0 - a
    # failed install would then look like a success.
    $null = $proc.Handle

    $spinner = '|', '/', '-', '\'
    $i = 0
    $started = Get-Date
    while (-not $proc.HasExited) {
        $elapsed = [Math]::Round(((Get-Date) - $started).TotalSeconds)
        $pct = -1
        $all = [regex]::Matches([string](Read-WslLog $outLog), '(\d+(?:\.\d+)?)%')
        if ($all.Count) { $pct = [Math]::Min(100, [double]$all[$all.Count - 1].Groups[1].Value) }
        if ($pct -ge 0) {
            Write-Progress -Activity $Activity -Status "$pct% - ${elapsed}s elapsed" -PercentComplete $pct
        } else {
            Write-Progress -Activity $Activity -Status "$($spinner[$i % 4])  ${elapsed}s elapsed (waiting for progress data)" -PercentComplete -1
        }
        $i++
        Start-Sleep -Milliseconds $PollMs
    }
    $proc.WaitForExit()
    Write-Progress -Activity done -Completed

    $code = $proc.ExitCode
    if ($null -eq $code) { $code = 1 }   # never report an unknown result as success
    if ($code -ne 0) {
        $details = ((Read-WslLog $outLog) + "`n" + (Read-WslLog $errLog)).Trim()
        if ($Retries -gt 0 -and $details -match $Transient) {
            Write-Host "  Network problem ($($Matches[0])) - trying again in $RetrySec seconds ..."
            Start-Sleep -Milliseconds ([int]($RetrySec * 1000))
            return Invoke-Step $Exe $Arguments $Activity ($Retries - 1)
        }
        if ($details) { Write-Host $details }
    }
    return $code
}

# Registers a legacy distro whose app package is installed. Returns an exit code.
function Register-Legacy {
    $launcher = @(Get-ChildItem -Path (Join-Path $AppsDir $Legacy[$Distro]) -Filter '*.exe' -ErrorAction SilentlyContinue)
    if ($launcher.Count -ne 1) {
        Write-Host "The app package of $Distro is installed, but its launcher was not found."
        return 1
    }
    $code = Invoke-Step $launcher[0].FullName @('install', '--root') "Setting up $Friendly"
    if ($code -eq 0 -and -not (Test-Registered)) {
        Write-Host "The launcher of $Distro finished, but the distro is not registered."
        return 1
    }
    return $code
}

$code = Invoke-Step $WslExe @('--install', '-d', $Distro, '--no-launch', '--web-download') "Downloading $Friendly" 2
if ($code -eq 4) { $code = 1 }   # 4 is this script's own "restart first"
if ($code -eq 0 -and -not (Test-Registered)) {
    # A legacy package without its folder: wsl.exe has not installed it yet
    # either, because the features come first here too.
    if ($Legacy.ContainsKey($Distro) -and (Test-Path -LiteralPath (Join-Path $AppsDir $Legacy[$Distro]))) {
        $code = Register-Legacy
    } else {
        $code = 4
    }
}
Remove-Item -LiteralPath $outLog, $errLog -ErrorAction SilentlyContinue
exit $code
