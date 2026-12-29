#requires -Version 5.1
<#
WorkBuddy 双版本（国内版 / 国际版）公共配置与探测函数。
由 workbuddy-launcher.ps1、switch-workbuddy.ps1、install-shortcuts.ps1 点源加载。
配置来自同目录的 editions.json，新增版本只需要改 JSON。
#>

$script:WbEditionsFile = Join-Path $PSScriptRoot 'editions.json'
$script:WbEditionsCache = $null
$script:WbExeCache = @{}

function Get-WbEditions {
    if ($script:WbEditionsCache) { return $script:WbEditionsCache }
    $obj = Get-Content $script:WbEditionsFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    $script:WbEditionsCache = $obj
    return $obj
}

function Get-WbEditionIds {
    return @((Get-WbEditions).PSObject.Properties.Name)
}

function Get-WbEdition([string]$edition) {
    if (-not $edition) { return $null }
    $all = Get-WbEditions
    $p = $all.PSObject.Properties[$edition]
    if (-not $p) { return $null }
    $cfg = $p.Value
    $cfg | Add-Member -NotePropertyName Id -NotePropertyValue $edition -Force
    return $cfg
}

function Get-WbEditionLabel([string]$edition) {
    $cfg = Get-WbEdition $edition
    if ($cfg) { return [string]$cfg.label }
    return $edition
}

function Get-WbAuthDir {
    # 5.13+ 客户端把登录态迁到 %USERPROFILE%\.workbuddy\auth，旧版本仍在 LOCALAPPDATA\CodeBuddyExtension\Data\Public\auth
    $new = Join-Path $env:USERPROFILE '.workbuddy\auth'
    if (Test-Path $new) { return $new }
    return (Join-Path $env:LOCALAPPDATA 'CodeBuddyExtension\Data\Public\auth')
}

function Get-WbMainFile([string]$edition) {
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return $null }
    return (Join-Path (Get-WbAuthDir) ([string]$cfg.authFile))
}

function Get-WbDataDir([string]$edition) {
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return $null }
    return (Join-Path $env:USERPROFILE ([string]$cfg.dataDir))
}

function Get-WbSnapshotPattern([string]$edition) {
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return $null }
    return ([string]$cfg.snapshotPrefix + '*.info')
}

function Get-WbSnapshotPath([string]$edition, [string]$uid) {
    if (-not $uid -or $uid.Length -lt 8) { return $null }
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return $null }
    return (Join-Path $env:LOCALAPPDATA ('WorkBuddySwitch\' + [string]$cfg.snapshotPrefix + $uid.Substring(0, 8) + '.info'))
}

function Get-WbAccountKey([string]$edition, [string]$uid) {
    return ($edition + ':' + $uid)
}

function Split-WbAccountKey([string]$key) {
    if (-not $key) { return $null }
    $i = $key.IndexOf(':')
    if ($i -lt 0) { return [pscustomobject]@{ Edition = 'cn'; Uid = $key } }
    return [pscustomobject]@{ Edition = $key.Substring(0, $i); Uid = $key.Substring($i + 1) }
}

function Get-WbActiveEdition {
    $file = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch\active-edition.txt'
    if (Test-Path $file) {
        try {
            $v = (Get-Content $file -Raw -Encoding UTF8 -ErrorAction Stop).Trim()
            if (Get-WbEdition $v) { return $v }
        } catch { }
    }
    # 没有记录时：只有国际版登录态就选国际版，否则国内版
    $cn = Get-WbMainFile 'cn'
    $ai = Get-WbMainFile 'ai'
    if (-not (Test-Path $cn) -and (Test-Path $ai)) { return 'ai' }
    return 'cn'
}

function Set-WbActiveEdition([string]$edition) {
    if (-not (Get-WbEdition $edition)) { return }
    $dir = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try { Set-Content -Path (Join-Path $dir 'active-edition.txt') -Value $edition -Encoding ASCII } catch { }
}

function Expand-WbPath([string]$path) {
    if (-not $path) { return $null }
    return [Environment]::ExpandEnvironmentVariables($path)
}

<#
找一个版本的可执行文件。
顺序：运行中的进程 → 配置里的常见安装位置 → App Paths → 卸载登记项。
只返回该版本自己的 exe，绝不把国内版路径当成国际版。
#>
function Get-WbEditionExe([string]$edition) {
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return $null }

    # 缓存 30 秒：关闭/启动流程会频繁问「exe 在哪」，
    # 每次都重扫全部进程和注册表卸载项会让切换像是卡死。
    $cached = $script:WbExeCache[$edition]
    if ($cached -and ((Get-Date) - $cached.At).TotalSeconds -lt 30) {
        return $cached.Value
    }

    $names = @([string]$cfg.exeName)
    foreach ($n in @($cfg.altExeNames)) { if ($n) { $names += [string]$n } }
    $baseNames = @()
    foreach ($n in $names) { $baseNames += [IO.Path]::GetFileNameWithoutExtension($n) }
    $procNames = @()
    foreach ($n in @($cfg.processNames)) { if ($n) { $procNames += [string]$n } }

    $candidates = @()

    # 正在运行的进程最可靠
    try {
        foreach ($p in @(Get-Process -Name ($baseNames + $procNames) -ErrorAction SilentlyContinue)) {
            $pp = $null
            try { $pp = $p.Path } catch { }
            if (-not $pp) { continue }
            # 5.12+ 真正运行的是 <安装目录>\versions\<ver>\<name>-app.exe，往上两级拿回启动器
            $up = Split-Path -Parent (Split-Path -Parent $pp)
            if ($up -and (Split-Path -Leaf $up) -ieq 'versions') {
                $root = Split-Path -Parent $up
                foreach ($n in $names) { $candidates += (Join-Path $root ([string]$n)) }
            }
            $candidates += $pp
        }
    } catch { }

    foreach ($p in @($cfg.installCandidates)) {
        $x = Expand-WbPath ([string]$p)
        if ($x) { $candidates += $x }
    }

    # 各固定磁盘根目录下的常见安装目录（D:\WorkBuddy\WorkBuddy.exe 等），兼容装到非系统盘的情况
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady) { continue }
        foreach ($n in $names) {
            $dir = Join-Path $d.RootDirectory.FullName ([IO.Path]::GetFileNameWithoutExtension([string]$n))
            $candidates += (Join-Path $dir ([string]$n))
        }
    }

    foreach ($root in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths')) {
        foreach ($n in @($cfg.appPaths)) {
            if (-not $n) { continue }
            $key = Join-Path $root ([string]$n)
            try {
                if (Test-Path $key) {
                    $v = (Get-ItemProperty -Path $key -ErrorAction Stop).'(default)'
                    if ($v) { $candidates += ([string]$v).Trim('"') }
                }
            } catch { }
        }
    }

    # 卸载登记项：DisplayIcon / InstallLocation
    $unroot = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall')
    $label = [string]$cfg.label
    foreach ($r in $unroot) {
        try {
            foreach ($k in @(Get-ChildItem $r -ErrorAction SilentlyContinue)) {
                $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
                if (-not $p -or -not $p.DisplayName) { continue }
                if ($p.DisplayName -notlike "*$label*") { continue }
                if ($p.DisplayIcon) { $candidates += ([string]$p.DisplayIcon).Trim('"') }
                if ($p.InstallLocation) {
                    foreach ($n in $names) { $candidates += (Join-Path ([string]$p.InstallLocation) $n) }
                }
            }
        } catch { }
    }

    foreach ($c in $candidates) {
        if (-not $c) { continue }
        $x = Expand-WbPath ([string]$c).Trim('"')
        if ($x -and (Test-Path $x -PathType Leaf)) {
            $script:WbExeCache[$edition] = @{ Value = $x; At = (Get-Date) }
            return $x
        }
    }
    # 找不到也缓存一小段时间，避免每次判断都重扫注册表
    $script:WbExeCache[$edition] = @{ Value = $null; At = (Get-Date) }
    return $null
}

<#
取某个版本的全部进程。Electron 的子进程也共用同一个 exe 路径，
所以按 exe 路径/安装目录过滤，而不是只按进程名，避免误伤另一版。
先按进程名取（两版进程名不同），再校验路径，避免全量遍历系统进程。
#>
function Get-WbEditionProcesses([string]$edition) {
    $cfg = Get-WbEdition $edition
    if (-not $cfg) { return @() }
    $names = @([IO.Path]::GetFileNameWithoutExtension([string]$cfg.exeName))
    foreach ($n in @($cfg.altExeNames)) { if ($n) { $names += [IO.Path]::GetFileNameWithoutExtension([string]$n) } }
    # 5.12+ 真正运行的是 versions\<ver>\<name>-app.exe，进程名与启动器不同
    foreach ($n in @($cfg.processNames)) { if ($n) { $names += [string]$n } }

    $procs = @(Get-Process -Name $names -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return @() }

    $exe = Get-WbEditionExe $edition
    if (-not $exe) { return $procs }
    $exeDir = Split-Path -Parent $exe
    $out = @()
    foreach ($p in $procs) {
        $path = $null
        try { $path = $p.Path } catch { }
        if (-not $path) { $out += $p; continue }
        if ($path -ieq $exe) { $out += $p; continue }
        if ($exeDir -and $path.StartsWith($exeDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $out += $p; continue }
    }
    return $out
}

function Test-WbEditionRunning([string]$edition) {
    return (@(Get-WbEditionProcesses $edition).Count -gt 0)
}
