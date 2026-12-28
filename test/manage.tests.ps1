# manage.tests.ps1 - run the real manage.ps1 on PowerShell 7 and on Windows
# PowerShell 5.1, against a fake wsl.exe that records its arguments. The
# registered distros come from a file, which the fake's --unregister edits.
. (Join-Path $PSScriptRoot 'helpers.ps1')

$mg = Join-Path (Join-Path $PSScriptRoot '..') 'manage.ps1'
$tmp = New-TestDir 'manage'
$store = "$tmp/lxss.txt"; $log = "$tmp/calls.log"; $rcFile = "$tmp/rc"; $mode = "$tmp/mode"
$fake = New-Fake 'wsl' @"
for a in "`$@"; do printf '[%s]' "`$a" >> '$log'; done; echo >> '$log'
m=`$(cat '$mode' 2>/dev/null); rc=`$(cat '$rcFile' 2>/dev/null || echo 0)
echo "wsl says hello"
case "`$1" in
--terminate) exit 1 ;;
--unregister) if [ "`$rc" = 0 ] && [ "`$m" != keeps ]; then grep -v "^`$2|" '$store' > '$store.new'; mv '$store.new' '$store'; fi ;;
--export) case "`$m" in nofile) ;; empty) : > "`$3" ;; *) printf 'tar of %s' "`$2" > "`$3" ;; esac ;;
esac
exit `$rc
"@
$vars = 'WSL_SETUP_LXSS_FILE', 'WSL_SETUP_DISTRO', 'WSL_SETUP_PICK', 'WSL_SETUP_CONFIRM', 'WSL_SETUP_EXPORT_DIR',
        'WSL_SETUP_EXPORT_FORCE', 'WSL_SETUP_FREE_BYTES'
$big = "$tmp/disk"; New-Item -ItemType Directory $big | Out-Null
[IO.File]::WriteAllBytes("$big/ext4.vhdx", (New-Object byte[] 5000))
$base = "Ubuntu|2||`nDebian|2|$big|default`ndocker-desktop|2||`nMy Distro|1||`na&calc|2||`n"

# Runs one action with the given environment; the store starts fresh each time.
function Run-Mg([string]$action, [hashtable]$e = @{}, [int]$rc = 0, [string]$m = '', [string]$rows = $base) {
    [IO.File]::WriteAllText($store, $rows); [IO.File]::WriteAllText($rcFile, "$rc"); [IO.File]::WriteAllText($mode, $m)
    [IO.File]::WriteAllText($log, '')
    $env:WSL_SETUP_LXSS_FILE = $store
    foreach ($k in $e.Keys) { [Environment]::SetEnvironmentVariable($k, [string]$e[$k]) }
    try { $r = Invoke-Script $mg @('-Action', $action, '-WslExe', $fake) }
    finally { foreach ($v in $vars) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } }
    $r | Add-Member All ($r.Out + $r.Err)
    $r | Add-Member Calls ((@(Get-Content -LiteralPath $log) -join ' ') -replace '\\', '/')
    $r | Add-Member Left ((@(Get-Content -LiteralPath $store) | ForEach-Object { ($_ -split '\|')[0] }) -join ',')
    $r
}
function Want([string]$label, $r, [int]$code, [string[]]$has = @(), [string]$calls = '') {
    if ($r.Code -eq $code) { Ok } else { Bad "${label}: exit $($r.Code), want $code [$($r.All)]" }
    foreach ($h in $has) { if ($r.All.Contains($h)) { Ok } else { Bad "${label}: lacks [$h] in [$($r.All)]" } }
    if ($r.Calls -ceq $calls) { Ok } else { Bad "${label}: wsl got [$($r.Calls)], want [$calls]" }
    if ($r.Err.Trim() -eq '') { Ok } else { Bad "${label}: stderr [$($r.Err)]" }
}
$all = 'Ubuntu,Debian,docker-desktop,My Distro,a&calc'

Write-Host '=== MANAGE: list ==='
Want 'list' (Run-Mg List) 0 @('  1.  a&calc   (WSL 2, unusual name', '  2.  Debian   (WSL 2, default)', '  3.  docker-desktop   (WSL 2, belongs to another app',
    '  4.  My Distro   (WSL 1, unusual name', '  5.  Ubuntu   (WSL 2)')
Want 'empty list' (Run-Mg List -rows '') 3 @('No Linux distro is installed for this Windows account.')

Write-Host '=== MANAGE: pick a number ==='
foreach ($c in @(@('2', 0, 'Debian'), @('5', 0, 'Ubuntu'), @('1', 1, ''), @('3', 1, ''), @('4', 1, ''), @('0', 1, ''), @('6', 1, ''),
                 @('-1', 1, ''), @('2&calc', 1, ''), @('99999999999', 1, ''), @('x', 1, ''))) {
    $r = Run-Mg Pick @{ WSL_SETUP_PICK = $c[0] }
    Want "pick $($c[0])" $r $c[1]
    if ($r.Out.Trim() -ceq $c[2]) { Ok } else { Bad "pick $($c[0]): printed [$($r.Out)]" }
}

Write-Host '=== MANAGE: default, update, shutdown ==='
Want 'default' (Run-Mg Default @{ WSL_SETUP_DISTRO = 'Ubuntu' }) 0 @('[OK] Ubuntu is now the default', 'wsl says hello') '[--set-default][Ubuntu]'
Want 'default, other case' (Run-Mg Default @{ WSL_SETUP_DISTRO = 'ubuntu' }) 1 @('[ERROR] That distro is not installed')
Want 'default fails' (Run-Mg Default @{ WSL_SETUP_DISTRO = 'Ubuntu' } 1) 1 @('[ERROR] Ubuntu could not be made the default') '[--set-default][Ubuntu]'
Want 'update' (Run-Mg Update) 0 @('[OK] WSL is up to date.') '[--update]'
Want 'update fails' (Run-Mg Update @{} 1) 1 @('[ERROR] WSL could not be updated') '[--update]'
Want 'shutdown' (Run-Mg Shutdown) 0 @('[OK] WSL is shut down.') '[--shutdown]'
Want 'shutdown fails' (Run-Mg Shutdown @{} 1) 1 @('[ERROR] WSL could not be shut down') '[--shutdown]'

Write-Host '=== MANAGE: remove ==='
$r = Run-Mg Remove @{ WSL_SETUP_DISTRO = 'Ubuntu'; WSL_SETUP_CONFIRM = 'Ubuntu' }
Want 'remove' $r 0 @('[OK] Ubuntu and everything in it was removed.') '[--unregister][Ubuntu]'
if ($r.Left -ceq 'Debian,docker-desktop,My Distro,a&calc') { Ok } else { Bad "remove: left [$($r.Left)]" }
foreach ($c in '', 'ubuntu', 'Ubuntu ', 'Debian', 'y') {
    $r = Run-Mg Remove @{ WSL_SETUP_DISTRO = 'Ubuntu'; WSL_SETUP_CONFIRM = $c }
    Want "remove, typed [$c]" $r 1 @('The name does not match - nothing was removed.')
    if ($r.Left -ceq $all) { Ok } else { Bad "typed [$c]: left [$($r.Left)]" }
}
foreach ($c in 'docker-desktop', 'My Distro', 'a&calc', 'Gone', 'debian', '') {
    $r = Run-Mg Remove @{ WSL_SETUP_DISTRO = $c; WSL_SETUP_CONFIRM = $c }
    Want "remove [$c]" $r 1 @('[ERROR]')
}
Want 'remove fails' (Run-Mg Remove @{ WSL_SETUP_DISTRO = 'Ubuntu'; WSL_SETUP_CONFIRM = 'Ubuntu' } 1) 1 @('[ERROR] Ubuntu could not be removed') '[--unregister][Ubuntu]'
Want 'still there' (Run-Mg Remove @{ WSL_SETUP_DISTRO = 'Ubuntu'; WSL_SETUP_CONFIRM = 'Ubuntu' } 0 'keeps') 1 @('Ubuntu is still installed') '[--unregister][Ubuntu]'

Write-Host '=== MANAGE: export ==='
$n = 0
function Run-Ex([hashtable]$e = @{}, [int]$rc = 0, [string]$m = '', [string]$sub = 'back ups') {
    $script:n++; $script:dir = "$tmp/ex$script:n/$sub"
    $h = @{ WSL_SETUP_DISTRO = 'Debian'; WSL_SETUP_EXPORT_DIR = $script:dir }
    foreach ($k in $e.Keys) { $h[$k] = $e[$k] }
    $r = Run-Mg Export $h $rc $m
    $script:files = @(Get-ChildItem -LiteralPath $script:dir -ErrorAction SilentlyContinue)
    $r
}
$callRe = { param($r) $r.Calls -cmatch ('^\[--terminate\]\[Debian\] \[--export\]\[Debian\]\[' + [regex]::Escape($script:dir) + '/Debian-\d{8}-\d{6}\.tar\.partial\]$') }
$r = Run-Ex
if ($r.Code -eq 0 -and $r.Err.Trim() -eq '') { Ok } else { Bad "export: exit $($r.Code) [$($r.All)]" }
if (& $callRe $r) { Ok } else { Bad "export: wsl got [$($r.Calls)]" }
if ($files.Count -eq 1 -and $files[0].Name -cmatch '^Debian-\d{8}-\d{6}\.tar$' -and [IO.File]::ReadAllText($files[0].FullName) -ceq 'tar of Debian') { Ok } else { Bad "export: files [$($files.Name -join ',')]" }
foreach ($h in '[OK] Backup saved: ', '(1 MB)', 'private keys too', 'wsl --import Debian "') { if ($r.All.Contains($h)) { Ok } else { Bad "export: lacks [$h] in [$($r.All)]" } }
$r = Run-Ex @{ WSL_SETUP_EXPORT_DIR = '"' + "$tmp/quoted dir" + '" ' }
if ($r.Code -eq 0 -and @(Get-ChildItem -LiteralPath "$tmp/quoted dir").Count -eq 1) { Ok } else { Bad "quoted folder: exit $($r.Code) [$($r.All)]" }
foreach ($c in @(@('wsl fails', 1, ''), @('no file written', 0, 'nofile'), @('empty file', 0, 'empty'))) {
    $r = Run-Ex @{} $c[1] $c[2]
    if ($r.Code -eq 1 -and $r.All.Contains('no file was kept') -and -not $r.All.Contains('[OK]')) { Ok } else { Bad "export, $($c[0]): exit $($r.Code) [$($r.All)]" }
    if ($files.Count -eq 0) { Ok } else { Bad "export, $($c[0]): left [$($files.Name -join ',')]" }
}
Want 'relative folder' (Run-Ex @{ WSL_SETUP_EXPORT_DIR = 'backups' }) 1 @('Give the whole folder path')
[IO.File]::WriteAllText("$tmp/plainfile", 'x')
Want 'folder is a file' (Run-Ex @{ WSL_SETUP_EXPORT_DIR = "$tmp/plainfile" }) 1 @('That folder cannot be used')
Want 'too full' (Run-Ex @{ WSL_SETUP_FREE_BYTES = '4999' }) 3 @('[WARN] The backup may need up to 1 MB, but only 1 MB is free')
foreach ($c in @(@{ WSL_SETUP_FREE_BYTES = '4999'; WSL_SETUP_EXPORT_FORCE = '1' }, @{ WSL_SETUP_FREE_BYTES = '5000' }, @{ WSL_SETUP_DISTRO = 'Ubuntu'; WSL_SETUP_FREE_BYTES = '1' })) {
    $r = Run-Ex $c
    if ($r.Code -eq 0 -and $files.Count -eq 1) { Ok } else { Bad "export [$($c.Values -join ' ')]: exit $($r.Code) [$($r.All)]" }
}
Want 'export docker-desktop' (Run-Ex @{ WSL_SETUP_DISTRO = 'docker-desktop' }) 1 @('belongs to another app')

if ($onWindows) {
    Write-Host '=== MANAGE: the real registry can be read ==='
    $r = Invoke-Script $mg @('-Action', 'List', '-WslExe', $fake)
    if ($r.Code -in 0, 3 -and $r.Err.Trim() -eq '') { Ok } else { Bad "real registry: exit $($r.Code) [$($r.Out)$($r.Err)]" }
}

Remove-TestDir
Write-Host "MANAGE RESULTS: $pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
