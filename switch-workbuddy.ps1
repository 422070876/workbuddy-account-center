#requires -Version 5.1
<#
WorkBuddy 本地账号一键切换 / 登录 / 会话合并

用法：
  .\switch-workbuddy.ps1 -List                 列出已缓存的账号
  .\switch-workbuddy.ps1 -Account 1a2b3c4d     切换到指定 uid 前缀的账号（默认把当前账号的对话合并过去）
  .\switch-workbuddy.ps1 -Account 1a2b3c4d -NoMerge   只换登录态，不合并对话
  .\switch-workbuddy.ps1 -MergeAll             把所有账号的对话汇总到当前账号
  .\switch-workbuddy.ps1 -AddAccount           退出当前登录态，重新登录一个新账号
  .\switch-workbuddy.ps1 -CheckinAll           所有账号签到并刷新积分/到期（直连，不切号不重启）
  .\switch-workbuddy.ps1 -RefreshAll           只读刷新积分/到期，不签到（同样不切号）
#>
param(
    [string]$Account,
    [switch]$List,
    [switch]$NoMerge,
    [switch]$MergeAll,
    [switch]$AddAccount,
    [switch]$CheckinAll,
    [switch]$RefreshAll
)

$authDir  = Join-Path $env:LOCALAPPDATA 'CodeBuddyExtension\Data\Public\auth'
$mainFile = Join-Path $authDir 'workbuddy-desktop.info'
$storeDir = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
$stateFile = Join-Path $storeDir 'switching.lock'
$logFile   = Join-Path $storeDir 'switch.log'
$configFile = Join-Path $storeDir 'accounts.json'
$pyScript  = Join-Path $PSScriptRoot 'migrate-sessions.py'

# ——找 WorkBuddy.exe：换机器时安装路径可能不同，先按常见位置和注册表探测——
function Resolve-WorkBuddyExe {
    $candidates = @(
        'C:\Program Files\WorkBuddy\WorkBuddy.exe',
        'C:\Program Files (x86)\WorkBuddy\WorkBuddy.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\WorkBuddy\WorkBuddy.exe')
    )
    # 正在运行的进程路径最可靠
    try {
        $p = Get-Process -Name 'WorkBuddy' -ErrorAction Stop |
            Where-Object { $_.Path } | Select-Object -First 1
        if ($p) { $candidates = @($p.Path) + $candidates }
    } catch { }
    # 安装时写的 App Paths
    foreach ($root in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WorkBuddy.exe',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WorkBuddy.exe')) {
        try {
            if (Test-Path $root) {
                $v = (Get-ItemProperty -Path $root -ErrorAction Stop).'(default)'
                if ($v) { $candidates += $v.Trim('"') }
            }
        } catch { }
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    return $candidates[0]
}

$exe = Resolve-WorkBuddyExe

New-Item -ItemType Directory -Path $storeDir -Force | Out-Null

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

<#
无窗口执行外部程序并取回输出。
本脚本由账号中心用 CreateNoWindow 拉起，自身没有控制台；
此时直接用 & 调 python.exe，Windows 会给它新开一个黑框，所以统一走重定向。
#>
function Invoke-Hidden([string]$exe, [string[]]$arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $quoted = @()
    foreach ($a in $arguments) {
        if ($a -match '[\s"]') { $quoted += ('"' + ($a -replace '"', '\"') + '"') } else { $quoted += $a }
    }
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    } catch { }
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        return [pscustomobject]@{
            Output   = [string]$outTask.Result
            Error    = [string]$errTask.Result
            ExitCode = $p.ExitCode
        }
    } catch {
        return [pscustomobject]@{ Output = ''; Error = $_.Exception.Message; ExitCode = -1 }
    }
}

$script:tipForm  = $null
$script:tipLabel = $null

function Write-SwitchLog($msg) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg
    try { Add-Content -Path $logFile -Value $line -Encoding UTF8 } catch { }
}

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

function Find-Python {
    $candidates = @('C:\python\anaconda3\python.exe')
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    return $null
}

function Invoke-Migration([string[]]$arguments) {
    $py = Find-Python
    if (-not $py) { Write-SwitchLog '警告: 未找到 python.exe，跳过对话合并'; return $false }
    if (-not (Test-Path $pyScript)) { Write-SwitchLog '警告: 未找到 migrate-sessions.py，跳过对话合并'; return $false }
    $env:PYTHONIOENCODING = 'utf-8'
    $r = Invoke-Hidden $py (@($pyScript) + $arguments)
    foreach ($line in (($r.Output + "`n" + $r.Error) -split "`r?`n")) {
        if ($line.Trim()) { Write-SwitchLog ('  ' + $line) }
    }
    if ($r.ExitCode -ne 0) { Write-SwitchLog ('警告: 对话合并失败（退出码 ' + $r.ExitCode + '）') ; return $false }
    return $true
}

function Start-WorkBuddyAndWait {
    if (-not (Test-Path $exe)) {
        Write-SwitchLog "错误: 未找到 $exe"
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

# ——账号备注名：登录器里改的名字，切换提示和 -List 都用它——
function Get-AccountLabels {
    $map = @{}
    if (Test-Path $configFile) {
        try {
            $j = Get-Content $configFile -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($j.accounts) {
                foreach ($p in $j.accounts.PSObject.Properties) {
                    if ($p.Value -and $p.Value.label) { $map[$p.Name] = [string]$p.Value.label }
                }
            }
        } catch { }
    }
    return $map
}

function Get-DisplayName([string]$uid) {
    if ($script:labels -and $script:labels.ContainsKey($uid)) { return $script:labels[$uid] }
    return ('账号' + $script:order[$uid])
}

function Get-KnownAccounts {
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
    return $known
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

$known  = Get-KnownAccounts
$script:labels = Get-AccountLabels
$current = if (Test-Path $mainFile) { (Get-AccountInfo $mainFile).Uid } else { $null }

# 编号按 uid 升序，与旧版桌面快捷方式一致
$script:order = @{}
$i = 0
foreach ($uid in ($known.Keys | Sort-Object)) { $i++; $script:order[$uid] = $i }

if ($List -or (-not $Account -and -not $MergeAll -and -not $AddAccount -and -not $CheckinAll -and -not $RefreshAll)) {
    "当前账号: $current"
    foreach ($uid in ($known.Keys | Sort-Object)) {
        $stamp = (Get-Item $known[$uid]).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        $mark = if ($uid -eq $current) { ' *当前*' } else { '' }
        "[$($script:order[$uid])] $uid  $(Get-DisplayName $uid)  (缓存更新: $stamp)$mark"
    }
    if (-not $List) { '用法: switch-workbuddy.ps1 -Account <uid前缀> [-NoMerge] | -MergeAll | -AddAccount' }
    return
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

function Save-CurrentSnapshot {
    if ($current -and (Test-Path $mainFile)) {
        $snap = Join-Path $storeDir ('account-' + $current.Substring(0, 8) + '.info')
        Copy-Item $mainFile $snap -Force -ErrorAction SilentlyContinue
    }
}

# ————————————————————————————————————————————————
# 动作 1：切换账号（默认把当前账号的对话一并合并到目标账号）
# ————————————————————————————————————————————————
function Invoke-Switch([string]$accountPrefix) {
    $target = $known.Keys | Where-Object { $_ -like "$accountPrefix*" } | Select-Object -First 1
    if (-not $target) {
        Write-SwitchLog "错误: 未找到账号 $accountPrefix"
        Show-BusyTip "未找到账号: $accountPrefix" 2500
        return 1
    }
    $targetName = Get-DisplayName $target

    # 当前已是目标账号：不做任何迁移，只保证客户端窗口被拉起 / 叫到前面
    if ($current -eq $target) {
        $procs = @(Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)
        $ui = $procs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($ui) {
            $activated = $false
            try { $activated = [bool](New-Object -ComObject WScript.Shell).AppActivate($ui.Id) } catch { }
            if ($activated) {
                Set-SwitchTip '已把 WorkBuddy 切到最前'
                Wait-WithTip 1
                Close-SwitchTip
                Write-SwitchLog ('激活窗口: ' + $targetName)
            } else {
                # 后台进程抢前台会被系统拦下，别装作成功，直接告诉用户怎么办
                Show-BusyTip 'WorkBuddy 已在运行，点任务栏图标可唤出' 2500
                Write-SwitchLog '激活窗口失败（系统限制前台切换），已提示用户点任务栏图标'
            }
            return 0
        }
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
            if ($ok) { Set-SwitchTip '已启动 WorkBuddy'; Wait-WithTip 1 }
        } finally {
            Close-SwitchTip
        }
        return 0
    }

    Write-SwitchState 'start'
    Set-SwitchTip ('正在切换到 ' + $targetName + '…')
    Write-SwitchLog ('切换账号: ' + $current + ' -> ' + $target + '，' + $(if ($NoMerge) { '不合并会话' } else { '合并会话' }))
    if (-not (Stop-WorkBuddyProcess)) {
        Write-SwitchLog '警告: WorkBuddy 未能完全退出，对话迁移可能失败'
    }
    Write-SwitchState 'closed'

    # 切换前先保存当前账号的最新登录态，避免 token 刷新丢失
    Save-CurrentSnapshot

    # 把当前账号的全部对话合并到目标账号（数据库已备份，见 ~/.workbuddy/migration-backups）
    if ($current -and -not $NoMerge) {
        Set-SwitchTip '正在合并对话…'
        if (-not (Invoke-Migration @('--from', $current, '--to', $target))) {
            Write-SwitchLog '警告: 本次只切换账号，对话仍留在原账号'
        }
        [System.Windows.Forms.Application]::DoEvents()
        Write-SwitchState 'migrated'
    }

    Set-SwitchTip '正在切换登录态…'
    $tmp = Join-Path $authDir ('workbuddy-desktop.info.tmp-' + [guid]::NewGuid().ToString('N'))
    Copy-Item $known[$target] $tmp -Force
    Move-Item $tmp $mainFile -Force
    Remove-Item ($mainFile + '.logged-out') -Force -ErrorAction SilentlyContinue
    # 目标账号的登录态成为最新，回写快照，避免下次用到旧 token
    Copy-Item $mainFile $known[$target] -Force -ErrorAction SilentlyContinue
    Write-SwitchState 'auth'

    Write-SwitchLog '登录态已切换，启动 WorkBuddy'
    Write-SwitchState 'launching'
    $ok = Start-WorkBuddyAndWait
    Set-SwitchTip ('已切换到 ' + $targetName)
    if (-not $ok) {
        Write-SwitchLog '警告: 等待 WorkBuddy 窗口超时'
    }
    Wait-WithTip 1
    return 0
}

# ————————————————————————————————————————————————
# 动作 2：把所有账号的会话汇总到当前账号（不切换登录态）
# ————————————————————————————————————————————————
function Invoke-MergeAll {
    if (-not $current) {
        Show-BusyTip '当前没有登录任何账号' 2500
        return 1
    }
    Write-SwitchState 'start'
    $name = Get-DisplayName $current
    # 合并完是否重新拉起客户端：原来开着就还开，原来没开就别擅自启动
    $wasRunning = @(Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue).Count -gt 0
    Write-SwitchLog ('合并全部会话 -> ' + $current)
    if (-not (Stop-WorkBuddyProcess)) { Write-SwitchLog '警告: WorkBuddy 未能完全退出' }
    Write-SwitchState 'closed'
    Save-CurrentSnapshot

    Set-SwitchTip '正在汇总所有账号的对话…'
    $ok = Invoke-Migration @('--all-to', $current)
    Write-SwitchState 'migrated'
    if ($ok) { Set-SwitchTip ('已把所有账号的对话合并到 ' + $name) } else { Set-SwitchTip '合并失败，请查看日志' }

    Write-SwitchState 'launching'
    if ($wasRunning) { [void](Start-WorkBuddyAndWait) }
    Wait-WithTip $(if ($ok) { 1 } else { 2 })
    return $(if ($ok) { 0 } else { 1 })
}

# ————————————————————————————————————————————————
# 动作 3：添加账号 —— 备份并清空登录态，让客户端停在登录页，登录后自动登记
# ————————————————————————————————————————————————
function Invoke-AddAccount {
    Write-SwitchState 'start'
    Write-SwitchLog '添加账号: 备份当前登录态并进入登录页'
    if (-not (Stop-WorkBuddyProcess)) { Write-SwitchLog '警告: WorkBuddy 未能完全退出' }
    Write-SwitchState 'closed'
    Save-CurrentSnapshot

    $backup = Join-Path $storeDir ('prelogin-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.info')
    if (Test-Path $mainFile) {
        Copy-Item $mainFile $backup -Force -ErrorAction SilentlyContinue
        Remove-Item $mainFile -Force -ErrorAction SilentlyContinue
    }
    Write-SwitchState 'auth'

    Set-SwitchTip '正在打开登录页…'
    [void](Start-WorkBuddyAndWait)
    Close-SwitchTip   # 登录二维码不能被提示窗挡住

    Write-SwitchLog '等待用户登录新账号（最多 180 秒）'
    $deadline = (Get-Date).AddSeconds(180)
    $detected = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (Test-Path $mainFile) {
            $info = Get-AccountInfo $mainFile
            if ($info) { $detected = $info.Uid; break }
        }
        # 用户中途关掉客户端 → 本次添加取消
        if (-not (Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)) { break }
    }

    if (-not $detected) {
        $alive = Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue
        if (-not $alive) {
            # 恢复添加账号前的登录态，避免用户"突然变成未登录"
            if (Test-Path $backup) {
                Copy-Item $backup $mainFile -Force -ErrorAction SilentlyContinue
                Write-SwitchLog '已取消登录，恢复原登录态'
                Show-BusyTip '已取消登录，原账号已恢复' 2500
            } else {
                Show-BusyTip '已取消登录' 2000
            }
            return 1
        }
        Write-SwitchLog '警告: 等待登录超时'
        Show-BusyTip '等待登录超时，登录后可在账号中心点刷新' 3000
        return 1
    }

    $snap = Join-Path $storeDir ('account-' + $detected.Substring(0, 8) + '.info')
    Copy-Item $mainFile $snap -Force -ErrorAction SilentlyContinue

    if ($known.ContainsKey($detected)) {
        Write-SwitchLog ('登录的是已有账号: ' + $detected)
        Show-BusyTip ('已重新登录 ' + (Get-DisplayName $detected)) 2500
    } else {
        Write-SwitchLog ('新账号已登记: ' + $detected)
        Show-BusyTip '新账号已添加，可在账号中心里改名' 3000
    }
    Write-SwitchState 'launching'
    return 0
}

# ————————————————————————————————————————————————
# 动作 4：批量刷新 / 签到
#   首选「直连模式」：解出各账号登录态后直接 HTTPS 调官方接口，
#   不切号、不重启客户端，所有账号几秒内跑完（见 wbcred.py）。
#   客户端不可用时才回退到「切号模式」：逐个换登录态 + 重启客户端 + 走 wbipc。
# ————————————————————————————————————————————————
$checkinFile = Join-Path $storeDir 'checkin.json'

<#
直连批量：一次处理本机全部账号，返回解析后的 JSON；不可用返回 $null。
#>
function Invoke-DirectAll([bool]$claim) {
    $py = Find-Python
    if (-not $py) { return $null }
    $cp = Join-Path $PSScriptRoot 'wbcheckin.py'
    if (-not (Test-Path $cp)) { return $null }
    $argv = @($cp, '--all', '--json')
    if ($claim) { $argv += '--claim' }
    try {
        $env:PYTHONIOENCODING = 'utf-8'
        $txt = (Invoke-Hidden $py $argv).Output.Trim()
        if (-not $txt) { return $null }
        $j = $txt | ConvertFrom-Json
        if (-not $j -or -not $j.accounts) { return $null }
        return $j
    } catch { return $null }
}

<#
把直连结果写进 checkin.json（登录器读的就是这份）。
#>
function Save-DirectAccounts($result) {
    $cache = Read-CheckinCache
    $ok = 0
    $fail = 0
    foreach ($a in $result.accounts) {
        if (-not $a.uid) { continue }
        if ($a.ok) {
            $ok++
            $cache[$a.uid] = [pscustomobject]@{
                fetched_at    = $a.fetched_at
                plan          = $a.plan.name
                total         = $a.plan.total_credits
                earliest      = $a.expiry.earliest
                days_left     = $a.expiry.days_left
                soon_7d       = $a.expiry.soon_7d
                checked_today = $a.activity.checked_today
                streak        = $a.activity.streak_days
                claim         = $(if ($a.claim) { $a.claim.credit } else { $null })
                error         = $null
            }
        } else {
            $fail++
            $cache[$a.uid] = [pscustomobject]@{
                fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                error      = $(if ($a.error) { $a.error } else { '读取失败' })
            }
        }
    }
    Save-CheckinCache $cache
    return @{ ok = $ok; fail = $fail }
}

<#
批量刷新/签到的统一入口：先试直连，不行才走切号重启。
#>
function Invoke-CheckinAll([switch]$NoClaim) {
    $verb = if ($NoClaim) { '刷新' } else { '签到' }
    Write-SwitchLog ('开始' + $verb + '（直连模式，不切号）')
    Set-SwitchTip ('正在' + $verb + '所有账号…')

    $res = Invoke-DirectAll (-not $NoClaim)
    if ($res) {
        $s = Save-DirectAccounts $res
        $msg = $verb + '完成：成功 ' + $s.ok
        if ($s.fail -gt 0) { $msg += '，失败 ' + $s.fail }
        Write-SwitchLog ($msg + '（直连）')
        Show-BusyTip $msg 3000
        return $(if ($s.fail -eq 0) { 0 } else { 1 })
    }

    Write-SwitchLog '直连不可用，回退到切号模式'
    return (Invoke-CheckinAllBySwitch -NoClaim:$NoClaim)
}

function Set-LoginState([string]$uid) {
    $src = $known[$uid]
    if (-not $src -or -not (Test-Path $src)) { return $false }
    try {
        $tmp = Join-Path $authDir ('workbuddy-desktop.info.tmp-' + [guid]::NewGuid().ToString('N'))
        Copy-Item $src $tmp -Force -ErrorAction Stop
        Move-Item $tmp $mainFile -Force -ErrorAction Stop
        Remove-Item ($mainFile + '.logged-out') -Force -ErrorAction SilentlyContinue
        $snap = Join-Path $storeDir ('account-' + $uid.Substring(0, 8) + '.info')
        Copy-Item $mainFile $snap -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        Write-SwitchLog ('错误: 写入登录态失败 ' + $_.Exception.Message)
        return $false
    }
}

function Read-CheckinCache {
    $map = @{}
    if (-not (Test-Path $checkinFile)) { return $map }
    try {
        $j = Get-Content $checkinFile -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $map[$p.Name] = $p.Value }
    } catch { }
    return $map
}

function Save-CheckinCache($map) {
    try {
        $map | ConvertTo-Json -Depth 5 | Set-Content -Path $checkinFile -Encoding UTF8
    } catch { }
}

function Invoke-CheckinOnce([string]$python, [string]$script, [string]$uid, [int]$timeoutSec = 90, [switch]$NoClaim) {
    $env:PYTHONIOENCODING = 'utf-8'
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    $ready = $false
    # 等客户端把 wbipc 通道和登录态准备好（只读探测，不动数据）
    while ((Get-Date) -lt $deadline) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--status', '--json')).Output.Trim()
            if ($txt) {
                $j = $txt | ConvertFrom-Json
                if ($j.ok) { $ready = $true; break }
            }
        } catch { }
        Start-Sleep -Milliseconds 1500
        [System.Windows.Forms.Application]::DoEvents()
    }
    if (-not $ready) { return $null }

    # 领之前再确认一次登录的是目标账号，避免把积分记到别人头上
    if ($uid) {
        $live = $null
        if (Test-Path $mainFile) {
            $info = Get-AccountInfo $mainFile
            if ($info) { $live = $info.Uid }
        }
        if ($live -and $live -ne $uid) {
            Write-SwitchLog ('警告: 客户端实际登录的是 ' + $live + '，跳过 ' + $uid)
            return $null
        }
    }

    # 只读模式：拿到积分/到期就返回，不调用领取接口
    if ($NoClaim) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--status', '--json')).Output.Trim()
            if ($txt) {
                $j = $txt | ConvertFrom-Json
                if ($j.ok) { return $j }
            }
        } catch { }
        return $null
    }

    for ($i = 0; $i -lt 3; $i++) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--claim', '--json')).Output.Trim()
            if ($txt) {
                $j = $txt | ConvertFrom-Json
                if ($j.ok) { return $j }
            }
        } catch { }
        Start-Sleep -Milliseconds 1200
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $null
}

<#
回退路径（直连不可用时）：逐个账号切登录态、重启客户端，再经 wbipc 取数。
代价是每个账号 20~40 秒，且会中断正在进行的对话。
#>
function Invoke-CheckinAllBySwitch([switch]$NoClaim) {
    $verb = if ($NoClaim) { '刷新' } else { '签到' }
    $py = Find-Python
    if (-not $py) { Show-BusyTip ($verb + '需要 Python 3，请先安装后再试') 3500; return 1 }
    $checkinPy = Join-Path $PSScriptRoot 'wbcheckin.py'
    if (-not (Test-Path $checkinPy)) { Show-BusyTip '找不到 wbcheckin.py' 3000; return 1 }

    $uids = @($known.Keys | Sort-Object)
    if ($uids.Count -eq 0) { Show-BusyTip '没有可处理的账号' 2500; return 1 }

    $cache = Read-CheckinCache
    $orig = $current
    $okCount = 0
    $failCount = 0
    $n = 0
    Write-SwitchLog ('开始逐个' + $verb + '，共 ' + $uids.Count + ' 个账号')

    foreach ($uid in $uids) {
        $n++
        $name = Get-DisplayName $uid
        Set-SwitchTip ('正在' + $verb + ' ' + $n + '/' + $uids.Count + '：' + $name)

        if ($uid -ne $current) {
            if (-not (Stop-WorkBuddyProcess)) { Write-SwitchLog '警告: WorkBuddy 未能完全退出' }
            Save-CurrentSnapshot
            if (-not (Set-LoginState $uid)) { $failCount++; continue }
            $script:current = $uid
            Write-SwitchLog ($verb + ': 切换到 ' + $name)
            [void](Start-WorkBuddyAndWait)
        } elseif (-not (Get-Process -Name 'WorkBuddy' -ErrorAction SilentlyContinue)) {
            [void](Start-WorkBuddyAndWait)
        }

        $j = Invoke-CheckinOnce $py $checkinPy $uid -NoClaim:$NoClaim
        if ($j) {
            # 客户端偶尔会在启动时自动恢复上一个账号，核对一下再记账
            $live = $null
            if (Test-Path $mainFile) {
                $info = Get-AccountInfo $mainFile
                if ($info) { $live = $info.Uid }
            }
            if ($live -and $live -ne $uid) {
                $failCount++
                $cache[$uid] = [pscustomobject]@{
                    fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    error      = '客户端登录的是另一个账号，本次结果已丢弃'
                }
                Write-SwitchLog ($verb + '跳过: ' + $name + '，实际登录的是 ' + $live)
                Save-CheckinCache $cache
                continue
            }
            $okCount++
            $cache[$uid] = [pscustomobject]@{
                fetched_at    = $j.fetched_at
                plan          = $j.plan.name
                total         = $j.plan.total_credits
                earliest      = $j.expiry.earliest
                days_left     = $j.expiry.days_left
                soon_7d       = $j.expiry.soon_7d
                checked_today = $j.activity.checked_today
                streak        = $j.activity.streak_days
                claim         = $(if ($j.claim) { $j.claim.credit } else { $null })
                error         = $null
            }
            Write-SwitchLog ($verb + '成功: ' + $name + '，剩余 ' + $j.plan.total_credits +
                '，最近到期 ' + $j.expiry.earliest)
        } else {
            $failCount++
            $cache[$uid] = [pscustomobject]@{
                fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                error      = '取不到登录态（客户端没起来或已退出登录）'
            }
            Write-SwitchLog ($verb + '失败: ' + $name)
        }
        Save-CheckinCache $cache
    }

    # 回到原来的账号，别把用户留在最后一个账号上
    if ($orig -and $orig -ne $script:current) {
        Set-SwitchTip '正在切回原账号…'
        [void](Stop-WorkBuddyProcess)
        Save-CurrentSnapshot
        if (Set-LoginState $orig) { $script:current = $orig }
        [void](Start-WorkBuddyAndWait)
    }

    $msg = $verb + '完成：成功 ' + $okCount
    if ($failCount -gt 0) { $msg += '，失败 ' + $failCount }
    Write-SwitchLog $msg
    Show-BusyTip $msg 3000
    return $(if ($failCount -eq 0) { 0 } else { 1 })
}

# ——防重复点击：同一时间只允许一个流程；旧流程卡住超过 60 秒则强制结束——
$mutex = $null
$hasLock = $false
$exitCode = 0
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
            Set-SwitchTip ('上次操作已卡住 ' + [int]$idle + ' 秒，正在强制结束旧进程…')
            $old = $null
            try { $old = Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue } catch { }
            $oldStart = $null
            if ($old) {
                try { $oldStart = [DateTimeOffset]::new($old.StartTime.ToUniversalTime()).ToUnixTimeSeconds() } catch { }
            }
            # 只杀确实由上次操作启动的 powershell，避免 PID 复用误杀
            if ($old -and $old.ProcessName -like 'powershell*' -and
                ($null -eq $oldStart -or [Math]::Abs($oldStart - [long]$state.started) -le 300)) {
                Write-SwitchLog ('强制结束卡住的进程 pid=' + $old.Id + '（已 ' + [int]$idle + ' 秒无进展）')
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
            Show-BusyTip '正在处理上一个操作，请稍候…' 2500
            return
        }
    }

    if ($AddAccount) {
        $exitCode = Invoke-AddAccount
    } elseif ($CheckinAll) {
        $exitCode = Invoke-CheckinAll
    } elseif ($RefreshAll) {
        $exitCode = Invoke-CheckinAll -NoClaim
    } elseif ($MergeAll) {
        $exitCode = Invoke-MergeAll
    } else {
        $exitCode = Invoke-Switch $Account
    }
} catch {
    # 隐藏窗口运行，异常必须落到日志，否则用户只看到「没反应」
    $msg = $_.Exception.Message
    Write-SwitchLog ('错误: ' + $msg)
    try {
        Set-SwitchTip ('操作失败: ' + $msg)
        Wait-WithTip 3
    } catch { }
    $exitCode = 1
} finally {
    Close-SwitchTip
    if ($hasLock) {
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
    }
    if ($mutex -and $hasLock) {
        try { $mutex.ReleaseMutex() } catch { }
    }
}

exit $exitCode
