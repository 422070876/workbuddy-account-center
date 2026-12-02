#requires -Version 5.1
<#
在桌面创建「WorkBuddy 账号中心」快捷方式（多账号登录器入口）。

快捷方式不直接指向 powershell.exe，而是走 launch-hidden.vbs，
由 wscript 以「无控制台」方式拉起，双击时不会闪黑框、任务栏也不会多一个终端窗口。

用法：
  .\install-launcher.ps1                  只创建账号中心图标
  .\install-launcher.ps1 -RemoveOld       同时删掉旧的「WorkBuddy 账号N」图标
#>
param(
    [string]$Desktop = [Environment]::GetFolderPath('Desktop'),
    [switch]$RemoveOld
)

$launcher = Join-Path $PSScriptRoot 'workbuddy-launcher.ps1'
$vbs      = Join-Path $PSScriptRoot 'launch-hidden.vbs'
$wscript  = Join-Path $env:SystemRoot 'System32\wscript.exe'
. (Join-Path $PSScriptRoot 'workbuddy-editions.ps1')
$icon     = Get-WbEditionExe 'cn'
if (-not $icon) { $icon = Get-WbEditionExe 'ai' }

if (-not (Test-Path $launcher)) {
    Write-Error "未找到 $launcher"
    exit 1
}
if (-not (Test-Path $vbs)) {
    Write-Error "未找到 $vbs（无窗口启动器，缺少它快捷方式会重新弹出黑框）"
    exit 1
}

$shell = New-Object -ComObject WScript.Shell
$lnk = Join-Path $Desktop 'WorkBuddy 账号中心.lnk'
$sc = $shell.CreateShortcut($lnk)
$sc.TargetPath = $wscript
$sc.Arguments = '"' + $vbs + '" "' + $launcher + '"'
$sc.WorkingDirectory = $PSScriptRoot
$sc.WindowStyle = 1
if (Test-Path $icon) { $sc.IconLocation = "$icon,0" }
$sc.Save()
"已创建: $lnk"

if ($RemoveOld) {
    Get-ChildItem $Desktop -Filter 'WorkBuddy*.lnk' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'WorkBuddy 账号中心.lnk' } |
        ForEach-Object {
            Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
            "已删除旧图标: $($_.Name)"
        }
}
