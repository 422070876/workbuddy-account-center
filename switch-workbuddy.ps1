#requires -Version 5.1
<#
WorkBuddy 本地账号一键切换

用法：
  .\switch-workbuddy.ps1 -List                 列出已缓存的账号
  .\switch-workbuddy.ps1 -Account 1a2b3c4d     切换到指定 uid 前缀的账号
#>
param(
    [string]$Account,
    [switch]$List
)

$authDir  = Join-Path $env:LOCALAPPDATA 'CodeBuddyExtension\Data\Public\auth'
$mainFile = Join-Path $authDir 'workbuddy-desktop.info'
$storeDir = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
$stateFile = Join-Path $storeDir 'switching.lock'
$exe      = 'C:\Program Files\WorkBuddy\WorkBuddy.exe'

New-Item -ItemType Directory -Path $storeDir -Force | Out-Null

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:tipForm  = $null
$script:tipLabel = $null

# ——切换过程的小提示窗：避免用户以为没反应而乱点——
function New-SwitchTip {
    if ($script:tipForm) { return }
    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.Size = New-Object System.Drawing.Size -ArgumentList 440, 96
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 32)
    $form.Opacity = 0.92

    $label = New-Object System.Windows.Forms.Label
    $label.Dock = [System.Windows.Forms.DockStyle]::Fill
    $label.ForeColor = [System.Drawing.Color]::White
    $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $label.Font = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 11
    $form.Controls.Add($label)

    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $script:tipForm = $form
    $script:tipLabel = $label
}

function Set-SwitchTip([string]$text) {
    New-SwitchTip
    $script:tipLabel.Text = $text
    [System.Windows.Forms.Application]::DoEvents()
}

function Close-SwitchTip {
    if ($script:tipForm) {
        $script:tipForm.Close()
        $script:tipForm.Dispose()
        $script:tipForm = $null
        $script:tipLabel = $null
    }
}

function Wait-WithTip([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Show-BusyTip([string]$text, [int]$milliseconds) {
    Set-SwitchTip $text
    $deadline = (Get-Date).AddMilliseconds($milliseconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        [System.Windows.Forms.Application]::DoEvents()
    }
    Close-SwitchTip
}

function Start-WorkBuddyAndWait {
    if (-not (Test-Path $exe)) {
        Write-Error "未找到 $exe"
        return $false
    }
    Start-Process $exe
    Set-SwitchTip '正在启动 WorkBuddy…'
    $deadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $deadline) {
        $ui = Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue |
            Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($ui) { return $true }
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

function Get-AccountInfo($path) {
    try {
        $obj = Get-Content $path -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($obj.account -and $obj.account.uid) {
            return [pscustomobject]@{ Uid = $obj.account.uid; Path = $path }
        }
    } catch { }
    return $null
}

# ——切换状态文件：记录是谁在切、开始时间、最近一次进展，用于判断是否卡死——
$script:switchStateStarted = $null

function Read-SwitchState {
    if (-not (Test-Path $stateFile)) { return $null }
    try {
        return (Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Write-SwitchState([string]$stage) {
    try {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if (-not $script:switchStateStarted) { $script:switchStateStarted = $now }
        [pscustomobject]@{
            pid     = $PID
            started = $script:switchStateStarted
            updated = $now
            stage   = $stage
        } | ConvertTo-Json -Compress | Set-Content -Path $stateFile -Encoding UTF8
    } catch { }
}

$known = @{}
$candidates = @()
if (Test-Path $mainFile) { $candidates += $mainFile }
$candidates += Get-ChildItem $authDir -Filter 'workbuddy-desktop.*.info' -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notlike '*tmp*' } | ForEach-Object { $_.FullName }
$candidates += Get-ChildItem $storeDir -Filter 'account-*.info' -ErrorAction SilentlyContinue |
    ForEach-Object { $_.FullName }

foreach ($p in $candidates) {
    $info = Get-AccountInfo $p
    if (-not $info) { continue }
    if (-not $known.ContainsKey($info.Uid) -or
        (Get-Item $p).LastWriteTime -gt (Get-Item $known[$info.Uid]).LastWriteTime) {
        $known[$info.Uid] = $p
    }
}

$current = if (Test-Path $mainFile) { (Get-AccountInfo $mainFile).Uid } else { $null }

if ($List -or -not $Account) {
    "当前账号: $current"
    $i = 0
    foreach ($uid in ($known.Keys | Sort-Object)) {
        $i++
        $stamp = (Get-Item $known[$uid]).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        "[$i] $uid  (缓存更新: $stamp)"
    }
    if (-not $List) { '用法: switch-workbuddy.ps1 -Account <uid前缀>' }
    return
}

$target = $known.Keys | Where-Object { $_ -like "$Account*" } | Select-Object -First 1
if (-not $target) {
    Write-Error "未找到账号: $Account（可先运行 -List 查看）"
    exit 1
}

$targetName = $target.Substring(0, 8)

# 当前已是目标账号：不做任何迁移，只保证客户端窗口被拉起
if ($current -eq $target) {
    $procs = @(Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)
    $ui = $procs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($ui) {
        try { (New-Object -ComObject WScript.Shell).AppActivate($ui.Id) | Out-Null } catch { }
        return
    }
    # 只剩后台残留进程（没有主窗口），清掉后重新启动
    if ($procs.Count -gt 0) {
        Set-SwitchTip '正在启动 WorkBuddy…'
        $procs | Stop-Process -Force -ErrorAction SilentlyContinue
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
            if (-not (Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 400
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    try {
        $ok = Start-WorkBuddyAndWait
        if ($ok) {
            Set-SwitchTip '已启动 WorkBuddy'
            Wait-WithTip 1
        }
    } finally {
        Close-SwitchTip
    }
    return
}

$logFile  = Join-Path $storeDir 'switch.log'
$pyScript = Join-Path $PSScriptRoot 'migrate-sessions.py'

function Write-SwitchLog($msg) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

function Stop-WorkBuddyProcess {
    $procs = @(Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return $true }
    Set-SwitchTip '正在关闭 WorkBuddy…'
    foreach ($p in $procs) {
        try { if ($p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow() } } catch { }
    }
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 400
        [System.Windows.Forms.Application]::DoEvents()
    }
    Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 400
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

# ——防重复点击：同一时间只允许一个切换流程；旧流程卡住超过 60 秒则强制结束——
$mutex = $null
$hasLock = $false
try {
    $mutex = New-Object System.Threading.Mutex -ArgumentList $false, 'Local\WorkBuddyAccountSwitch'
    try {
        $hasLock = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $hasLock = $true
    }

    if (-not $hasLock) {
        $state = Read-SwitchState
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $idle = 0
        if ($state -and $state.updated) { $idle = $now - [long]$state.updated }
        if ($state -and $state.pid -and $idle -gt 60) {
            Set-SwitchTip ('上次切换已卡住 ' + [int]$idle + ' 秒，正在强制结束旧进程…')
            $old = $null
            try { $old = Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue } catch { }
            $oldStart = $null
            if ($old) {
                try { $oldStart = [DateTimeOffset]::new($old.StartTime.ToUniversalTime()).ToUnixTimeSeconds() } catch { }
            }
            # 只杀确实由上次切换启动的 powershell，避免 PID 复用误杀
            if ($old -and $old.ProcessName -like 'powershell*' -and
                ($null -eq $oldStart -or [Math]::Abs($oldStart - [long]$state.started) -le 300)) {
                Write-SwitchLog ('强制结束卡住的切换进程 pid=' + $old.Id + '（已 ' + [int]$idle + ' 秒无进展）')
                try { $old | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
            }
            Start-Sleep -Milliseconds 1000
            [System.Windows.Forms.Application]::DoEvents()
            Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
            try {
                $hasLock = $mutex.WaitOne(5000)
            } catch [System.Threading.AbandonedMutexException] {
                $hasLock = $true
            }
        }
        if (-not $hasLock) {
            Show-BusyTip '正在切换账号，请稍候…' 2500
            return
        }
    }

    Write-SwitchState 'start'
    Set-SwitchTip ('正在切换到账号 ' + $targetName + '…')
    Write-SwitchLog ('切换账号: ' + $current + ' -> ' + $target + '，关闭 WorkBuddy')
    if (-not (Stop-WorkBuddyProcess)) {
        Write-SwitchLog '警告: WorkBuddy 未能完全退出，对话迁移可能失败'
    }
    Write-SwitchState 'closed'

    # 切换前先保存当前账号的最新登录态，避免 token 刷新丢失
    if ($current) {
        $currentSnapshot = Join-Path $storeDir ('account-' + $current.Substring(0, 8) + '.info')
        Copy-Item $mainFile $currentSnapshot -Force -ErrorAction SilentlyContinue
    }

    # 把当前账号的全部对话迁移到目标账号（数据库已备份，见 ~/.workbuddy/migration-backups）
    if ($current) {
        Set-SwitchTip '正在迁移对话…'
        $py = 'C:\python\anaconda3\python.exe'
        if (-not (Test-Path $py)) {
            $pyCmd = Get-Command python.exe -ErrorAction SilentlyContinue
            if ($pyCmd) { $py = $pyCmd.Source }
        }
        if ($py -and (Test-Path $pyScript)) {
            $env:PYTHONIOENCODING = 'utf-8'
            $out = & $py $pyScript --from $current --to $target 2>&1
            $code = $LASTEXITCODE
            foreach ($line in $out) { Write-SwitchLog ('  ' + $line) }
            if ($code -ne 0) {
                Write-SwitchLog ('警告: 对话迁移失败（退出码 ' + $code + '），本次只切换账号')
            }
        } else {
            Write-SwitchLog '警告: 未找到 python 或 migrate-sessions.py，跳过对话迁移'
        }
        [System.Windows.Forms.Application]::DoEvents()
        Write-SwitchState 'migrated'
    }

    Set-SwitchTip '正在切换登录态…'
    $tmp = Join-Path $authDir ('workbuddy-desktop.info.tmp-' + [guid]::NewGuid().ToString('N'))
    Copy-Item $known[$target] $tmp -Force
    Move-Item $tmp $mainFile -Force
    Remove-Item ($mainFile + '.logged-out') -Force -ErrorAction SilentlyContinue
    Write-SwitchState 'auth'

    Write-SwitchLog '登录态已切换，启动 WorkBuddy'
    Write-SwitchState 'launching'
    $ok = Start-WorkBuddyAndWait
    Set-SwitchTip ('已启动 WorkBuddy（' + $targetName + '）')
    if (-not $ok) {
        Write-SwitchLog '警告: 等待 WorkBuddy 窗口超时'
    }
    Wait-WithTip 1
} catch {
    # 隐藏窗口运行，异常必须落到日志，否则用户只看到「没反应」
    $msg = $_.Exception.Message
    Write-SwitchLog ('错误: ' + $msg)
    try {
        Set-SwitchTip ('切换失败: ' + $msg)
        Wait-WithTip 3
    } catch { }
} finally {
    Close-SwitchTip
    if ($hasLock) {
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
    }
    if ($mutex -and $hasLock) {
        try { $mutex.ReleaseMutex() } catch { }
    }
}
