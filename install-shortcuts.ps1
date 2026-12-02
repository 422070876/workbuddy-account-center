#requires -Version 5.1
<#
为已缓存的每个 WorkBuddy 账号在桌面创建一个快捷方式（国内版 / 国际版各自独立）。
双击快捷方式即切换到对应账号；若该版本未运行则自动启动。
#>
param(
    [string]$Desktop = [Environment]::GetFolderPath('Desktop')
)

. (Join-Path $PSScriptRoot 'workbuddy-editions.ps1')

$authDir  = Get-WbAuthDir
$storeDir = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
$script   = Join-Path $PSScriptRoot 'switch-workbuddy.ps1'
$vbs      = Join-Path $PSScriptRoot 'launch-hidden.vbs'
$wscript  = Join-Path $env:SystemRoot 'System32\wscript.exe'

if (-not (Test-Path $vbs)) {
    Write-Error "未找到 $vbs（无窗口启动器）"
    exit 1
}

function Get-Uid($path) {
    try {
        $obj = Get-Content $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        return $obj.account.uid
    } catch { return $null }
}

$shell = New-Object -ComObject WScript.Shell
$total = 0
foreach ($edition in (Get-WbEditionIds)) {
    $label = Get-WbEditionLabel $edition
    $mainFile = Get-WbMainFile $edition
    $icon = Get-WbEditionExe $edition
    $known = @{}
    $candidates = @()
    if ($mainFile -and (Test-Path $mainFile)) { $candidates += $mainFile }
    $pattern = Get-WbSnapshotPattern $edition
    $candidates += Get-ChildItem $storeDir -Filter $pattern -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*tmp*' } | ForEach-Object { $_.FullName }

    foreach ($p in $candidates) {
        $uid = Get-Uid $p
        if (-not $uid) { continue }
        if (-not $known.ContainsKey($uid) -or
            (Get-Item $p).LastWriteTime -gt (Get-Item $known[$uid]).LastWriteTime) {
            $known[$uid] = $p
        }
    }

    $i = 0
    foreach ($uid in ($known.Keys | Sort-Object)) {
        $i++
        $lnk = Join-Path $Desktop ("WorkBuddy - {0} - 账号{1}.lnk" -f $label, $i)
        $shortcut = $shell.CreateShortcut($lnk)
        $shortcut.TargetPath = $wscript
        $shortcut.Arguments = '"' + $vbs + '" "' + $script + '" -Edition ' + $edition + ' -Account ' + $uid.Substring(0, 8)
        $shortcut.WorkingDirectory = $PSScriptRoot
        $shortcut.WindowStyle = 1
        if ($icon -and (Test-Path $icon)) { $shortcut.IconLocation = "$icon,0" }
        $shortcut.Save()
        "已创建: $lnk  ->  [$label] $uid"
        $total++
    }
}

if ($total -eq 0) {
    Write-Error '未找到可用账号，请先在国内版或国际版中登录至少一个账号'
    exit 1
}
"共创建 $total 个快捷方式"
