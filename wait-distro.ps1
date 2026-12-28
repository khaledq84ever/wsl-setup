<#
wait-distro.ps1 - wait until a freshly installed distro answers
`wsl.exe -d <Distro> -u root -- true`, for wsl-setup.bat.

Exit codes: 0 = ready, 2 = Windows has a restart pending (WSL cannot finish
until reboot), 1 = gave up after -TimeoutSec.

Only the servicing key counts as "restart pending": enabling a Windows
feature such as WSL sets it. PendingFileRenameOperations is deliberately not
used - it is a registry value, not a key (so Test-Path on it was always
false), and almost any installer sets it, which says nothing about WSL.

-WslExe / -IntervalSec / -RebootKeys exist for the test harness;
wsl-setup.bat uses the defaults. The end-to-end tests drive wsl-setup.bat
itself and so cannot pass parameters; for them the defaults can be changed
with WSL_SETUP_WAIT_TIMEOUT, WSL_SETUP_WAIT_INTERVAL (seconds) and
WSL_SETUP_REBOOT_KEYS (paths separated by ;). Unset in normal use.
#>
param(
    [Parameter(Mandatory)] [string]$Distro,
    [string]$WslExe = 'wsl.exe',
    [int]$TimeoutSec = $(if ($env:WSL_SETUP_WAIT_TIMEOUT) { [int]$env:WSL_SETUP_WAIT_TIMEOUT } else { 300 }),
    [double]$IntervalSec = $(if ($env:WSL_SETUP_WAIT_INTERVAL) { [double]$env:WSL_SETUP_WAIT_INTERVAL } else { 5 }),
    [string[]]$RebootKeys = $(if ($env:WSL_SETUP_REBOOT_KEYS) { $env:WSL_SETUP_REBOOT_KEYS -split ';' } else {
        @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') })
)

# One probe. A WSL that hangs must not hang this script: the probe gets the
# time that is left, then only the waiting wsl.exe is stopped, not the distro.
function Test-Ready([int]$Ms) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WslExe
    $psi.Arguments = "-d $Distro -u root -- true"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    try { $p = [System.Diagnostics.Process]::Start($psi) } catch { return $false }
    [void]$p.StandardOutput.ReadToEndAsync()   # drained, not shown
    [void]$p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Ms)) { try { $p.Kill() } catch { }; return $false }
    return ($p.ExitCode -eq 0)
}

$started = Get-Date
while ($true) {
    $elapsed = [int]((Get-Date) - $started).TotalSeconds
    $pct = [Math]::Min(100, [Math]::Round($elapsed / $TimeoutSec * 100))
    Write-Progress -Activity "Waiting for $Distro to finish initializing" `
        -Status "$elapsed sec / $TimeoutSec sec (first-time boot can take a while)" -PercentComplete $pct
    if (Test-Ready ([Math]::Max(1, $TimeoutSec - $elapsed) * 1000)) { Write-Progress -Activity done -Completed; exit 0 }
    foreach ($k in $RebootKeys) {
        if (Test-Path -LiteralPath $k -ErrorAction SilentlyContinue) {
            Write-Progress -Activity done -Completed
            exit 2
        }
    }
    if (((Get-Date) - $started).TotalSeconds -ge $TimeoutSec) { break }
    Start-Sleep -Seconds $IntervalSec
}
Write-Progress -Activity done -Completed
exit 1
