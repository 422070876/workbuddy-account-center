#requires -Version 5.1
<#
WorkBuddy 账号中心 —— 本地多账号登录器

- 列出本机已缓存的全部 WorkBuddy 账号（不限个数）
- 一键切换账号，切换时把当前账号的聊天记录合并到目标账号（可关闭）
- 「添加账号」直接拉起登录页，登录完成后自动登记为新账号
- 「合并全部」把其他账号的聊天记录一次性汇总到当前账号
- 账号可自定义备注名，配置存 %LOCALAPPDATA%\WorkBuddySwitch\accounts.json

用法：双击桌面「WorkBuddy 账号中心」，或
  powershell -NoProfile -ExecutionPolicy Bypass -File .\workbuddy-launcher.ps1
#>
param(
    [switch]$SelfTest,
    [string]$CapturePath
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

<#
把自己这个控制台窗口藏掉。
快捷方式已经改成 wscript 拉起（根本没有控制台），这里兜住另外两种情况：
双击 .ps1 / 右键「使用 PowerShell 运行」——控制台是临时生成给我们的，直接隐藏；
从已经打开的终端里手动执行——那是用户自己的窗口，不能动，所以按父进程判断。
#>
function Hide-OwnConsole {
    try {
        if (-not ('WbNative' -as [type])) {
            Add-Type -Namespace WbNative -Name ConsoleApi -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
        }
        $h = [WbNative.ConsoleApi]::GetConsoleWindow()
        if ($h -eq [IntPtr]::Zero) { return }   # 本来就没有控制台
        $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue).ParentProcessId
        $parentName = ''
        if ($parentId) { $parentName = (Get-Process -Id $parentId -ErrorAction SilentlyContinue).ProcessName }
        if ($parentName -in @('explorer', 'wscript', 'cscript')) {
            [void][WbNative.ConsoleApi]::ShowWindow($h, 0)
        }
    } catch { }
}

if (-not $SelfTest -and -not $CapturePath) { Hide-OwnConsole }

<#
无窗口执行外部程序并取回输出。
账号中心自己没有控制台，直接用 & 调 python.exe 会给它新分配一个黑框，
所以统一走 CreateNoWindow + 重定向。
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
        # 两个流都要异步读，否则任意一个缓冲区写满就会互相等死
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

$script:root      = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $script:root 'workbuddy-editions.ps1')
$switchScript     = Join-Path $script:root 'switch-workbuddy.ps1'
$pyScript         = Join-Path $script:root 'migrate-sessions.py'
$authDir          = Get-WbAuthDir
$storeDir         = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
$configFile       = Join-Path $storeDir 'accounts.json'
$logFile          = Join-Path $storeDir 'switch.log'
$selfTestLog      = Join-Path $storeDir 'launcher-selftest.log'
$psExe            = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:activeEdition = Get-WbActiveEdition

New-Item -ItemType Directory -Path $storeDir -Force | Out-Null

# ——配色（深色，贴近 IDE 主题）——
$cBg      = [System.Drawing.Color]::FromArgb(22, 23, 27)
$cCard    = [System.Drawing.Color]::FromArgb(34, 36, 42)
$cCardCur = [System.Drawing.Color]::FromArgb(38, 44, 58)
$cText    = [System.Drawing.Color]::FromArgb(236, 237, 239)
$cMuted   = [System.Drawing.Color]::FromArgb(138, 143, 154)
$cAccent  = [System.Drawing.Color]::FromArgb(63, 123, 255)
$cGreen   = [System.Drawing.Color]::FromArgb(47, 191, 113)
$cDanger  = [System.Drawing.Color]::FromArgb(224, 108, 96)
$cBorder  = [System.Drawing.Color]::FromArgb(48, 51, 60)
$cWarn    = [System.Drawing.Color]::FromArgb(230, 176, 80)

$fontBase  = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9
$fontSmall = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 8
$fontName  = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 10.5, ([System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 13.5, ([System.Drawing.FontStyle]::Bold)

# ———————————————————— 配置 ————————————————————
$script:cfg = @{ mergeOnSwitch = $true; accounts = @{} }

function Load-Config {
    if (-not (Test-Path $configFile)) { return }
    try {
        $j = Get-Content $configFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        if ($null -ne $j.mergeOnSwitch) { $script:cfg.mergeOnSwitch = [bool]$j.mergeOnSwitch }
        if ($j.accounts) {
            foreach ($p in $j.accounts.PSObject.Properties) {
                if ($p.Value -and $p.Value.label) {
                    $script:cfg.accounts[$p.Name] = @{ label = [string]$p.Value.label }
                }
            }
        }
    } catch { }
}

function Save-Config {
    try {
        $script:cfg | ConvertTo-Json -Depth 5 | Set-Content -Path $configFile -Encoding UTF8
    } catch { }
}

function Get-Label([string]$key) {
    if ($script:cfg.accounts.ContainsKey($key)) { return $script:cfg.accounts[$key].label }
    # 兼容旧版只有 uid 的配置，默认国内版
    $parts = Split-WbAccountKey $key
    if ($parts -and $parts.Edition -eq 'cn' -and $script:cfg.accounts.ContainsKey($parts.Uid)) {
        return $script:cfg.accounts[$parts.Uid].label
    }
    return $null
}

function Set-Label([string]$key, [string]$label) {
    if ([string]::IsNullOrWhiteSpace($label)) { $script:cfg.accounts.Remove($key) }
    else { $script:cfg.accounts[$key] = @{ label = $label.Trim() } }

    # 国内版第一次改名时顺手清掉旧的无版本键，避免两份配置并存
    $parts = Split-WbAccountKey $key
    if ($parts -and $parts.Edition -eq 'cn' -and $script:cfg.accounts.ContainsKey($parts.Uid)) {
        $script:cfg.accounts.Remove($parts.Uid)
    }
    Save-Config
}

# ———————————————————— 积分缓存（由 wbcheckin.py 写，这里只读）————————————————————
$checkinFile = Join-Path $storeDir 'checkin.json'
$checkinPy   = Join-Path $script:root 'wbcheckin.py'
$script:checkin = @{}

function Load-Checkin {
    $script:checkin = @{}
    if (-not (Test-Path $checkinFile)) { return }
    try {
        $j = Get-Content $checkinFile -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $script:checkin[$p.Name] = $p.Value }
    } catch { }
}

function Get-Checkin([string]$key) {
    if ($script:checkin.ContainsKey($key)) { return $script:checkin[$key] }
    $parts = Split-WbAccountKey $key
    if ($parts -and $parts.Edition -eq 'cn' -and $script:checkin.ContainsKey($parts.Uid)) {
        return $script:checkin[$parts.Uid]
    }
    return $null
}

function Find-Py {
    $py = 'C:\python\anaconda3\python.exe'
    if (Test-Path $py) { return $py }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

<#
刷新所有账号的积分/到期：只读，不签到。
走直连模式（wbcheckin.py --all），不需要客户端在运行、也不切号，
本机所有账号几秒内一次刷完。
#>
function Update-AllCheckin {
    if (-not (Test-Path $checkinPy)) { return }
    $py = Find-Py
    if (-not $py) { return }
    try {
        $env:PYTHONIOENCODING = 'utf-8'
        $raw = (Invoke-Hidden $py @($checkinPy, '--all', '--json')).Output.Trim()
        if (-not $raw) { return }
        $j = $raw | ConvertFrom-Json
        if (-not $j -or -not $j.accounts) { return }
        foreach ($a in $j.accounts) {
            if (-not $a.uid) { continue }
            $ed = if ($a.edition) { [string]$a.edition } else { 'cn' }
            $key = Get-WbAccountKey $ed $a.uid
            if ($ed -eq 'cn') { $script:checkin.Remove($a.uid) }
            if ($a.ok) {
                $script:checkin[$key] = [pscustomobject]@{
                    fetched_at    = $a.fetched_at
                    plan          = $a.plan.name
                    total         = $a.plan.total_credits
                    earliest      = $a.expiry.earliest
                    days_left     = $a.expiry.days_left
                    soon_7d       = $a.expiry.soon_7d
                    checked_today = $a.activity.checked_today
                    streak        = $a.activity.streak_days
                    claim         = $null
                    error         = $null
                }
            } else {
                $script:checkin[$key] = [pscustomobject]@{
                    fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    error      = $(if ($a.error) { $a.error } else { '读取失败' })
                }
            }
        }
        try {
            $script:checkin | ConvertTo-Json -Depth 5 | Set-Content -Path $checkinFile -Encoding UTF8
        } catch { }
    } catch { }
}

# ———————————————————— 账号读取 ————————————————————
function Read-Info($path) {
    try { return (Get-Content $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}

<#
把「当前正在登录的账号」的登录态落一份快照。
这样即使你是在客户端里手动换的账号（不是用「添加账号」），下次打开账号中心它也会自动出现在列表里。
只在主文件比已有快照更新时才写，且先校验 JSON 能解析，避免抓到写了一半的文件。
#>
<#
把每个版本「当前正在登录的账号」的登录态落一份快照。
两个版本各自独立，快照前缀分开，避免串号。
#>
function Sync-CurrentSnapshot([string]$edition) {
    $main = Get-WbMainFile $edition
    if (-not $main -or -not (Test-Path $main)) { return }
    $obj = Read-Info $main
    if (-not $obj -or -not $obj.account -or -not $obj.account.uid) { return }
    $uid = [string]$obj.account.uid
    if ($uid.Length -lt 8) { return }
    $snap = Get-WbSnapshotPath $edition $uid
    if (-not $snap) { return }
    if (Test-Path $snap) {
        $snapObj = Read-Info $snap
        $snapUid = if ($snapObj -and $snapObj.account) { [string]$snapObj.account.uid } else { '' }
        if ($snapUid -eq $uid -and (Get-Item $snap).LastWriteTime -ge (Get-Item $main).LastWriteTime) { return }
    }
    try { Copy-Item $main $snap -Force -ErrorAction Stop } catch { }
}

function Get-AccountList {
    $list = @()
    $i = 0
    foreach ($edition in (Get-WbEditionIds)) {
        Sync-CurrentSnapshot $edition
        $known = @{}
        $candidates = @()
        $main = Get-WbMainFile $edition
        if ($main -and (Test-Path $main)) { $candidates += $main }
        $pattern = Get-WbSnapshotPattern $edition
        $candidates += Get-ChildItem $storeDir -Filter $pattern -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName }

        foreach ($p in $candidates) {
            $obj = Read-Info $p
            if (-not $obj -or -not $obj.account -or -not $obj.account.uid) { continue }
            $uid = [string]$obj.account.uid
            if (-not $known.ContainsKey($uid) -or (Get-Item $p).LastWriteTime -gt (Get-Item $known[$uid]).LastWriteTime) {
                $known[$uid] = $p
            }
        }

        $current = $null
        if ($main -and (Test-Path $main)) {
            $m = Read-Info $main
            if ($m -and $m.account) { $current = [string]$m.account.uid }
        }

        foreach ($uid in ($known.Keys | Sort-Object)) {
            $i++
            $obj = Read-Info $known[$uid]
            $expires = $null
            if ($obj.auth -and $obj.auth.expiresAt) { $expires = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$obj.auth.expiresAt).LocalDateTime }
            $key = Get-WbAccountKey $edition $uid
            $list += [pscustomobject]@{
                Uid           = $uid
                Edition       = $edition
                EditionLabel  = Get-WbEditionLabel $edition
                Key           = $key
                Index         = $i
                Uin           = if ($obj.account.uin) { [string]$obj.account.uin } else { '' }
                Expires       = $expires
                Cached        = (Get-Item $known[$uid]).LastWriteTime
                Path          = $known[$uid]
                IsCurrent     = ($uid -eq $current)
                IsActive      = ($edition -eq $script:activeEdition)
                Label         = Get-Label $key
            }
        }
    }
    return ,$list
}

function Get-SessionStats {
    $map = @{}
    $py = 'C:\python\anaconda3\python.exe'
    if (-not (Test-Path $py)) {
        $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
        if ($cmd) { $py = $cmd.Source } else { return $map }
    }
    if (-not (Test-Path $pyScript)) { return $map }
    try {
        $env:PYTHONIOENCODING = 'utf-8'
        foreach ($edition in (Get-WbEditionIds)) {
            $raw = (Invoke-Hidden $py @($pyScript, '--stats', '--edition', $edition)).Output
            if (-not $raw.Trim()) { continue }
            $j = $raw | ConvertFrom-Json
            if ($j.accounts) {
                foreach ($p in $j.accounts.PSObject.Properties) {
                    $map[(Get-WbAccountKey $edition $p.Name)] = [int]$p.Value.sessions
                }
            }
        }
    } catch { }
    return $map
}

function Get-DisplayName($acc) {
    if ($acc.Label) { return $acc.Label }
    return ('{0}账号{1}' -f $acc.EditionLabel, $acc.Index)
}

function Format-Ago($dt) {
    if (-not $dt) { return '未知' }
    $span = (Get-Date) - $dt
    if ($span.TotalMinutes -lt 2) { return '刚刚' }
    if ($span.TotalHours -lt 1) { return ('{0} 分钟前' -f [int]$span.TotalMinutes) }
    if ($span.TotalDays -lt 1) { return ('{0} 小时前' -f [int]$span.TotalHours) }
    if ($span.TotalDays -lt 30) { return ('{0} 天前' -f [int]$span.TotalDays) }
    return $dt.ToString('yyyy-MM-dd')
}

# ———————————————————— 绘图工具 ————————————————————
function New-RoundedPath([System.Drawing.RectangleF]$rect, [float]$radius) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $radius * 2
    $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
    $path.AddArc($rect.Right - $d, $rect.Y, $d, $d, 270, 90)
    $path.AddArc($rect.Right - $d, $rect.Bottom - $d, $d, $d, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function New-AvatarColor([string]$uid) {
    $palette = @(
        [System.Drawing.Color]::FromArgb(63, 123, 255),
        [System.Drawing.Color]::FromArgb(155, 108, 255),
        [System.Drawing.Color]::FromArgb(47, 175, 155),
        [System.Drawing.Color]::FromArgb(224, 150, 70),
        [System.Drawing.Color]::FromArgb(214, 92, 128)
    )
    $h = 0
    foreach ($ch in $uid.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 100000 }
    return $palette[$h % $palette.Count]
}

# ———————————————————— 主窗体 ————————————————————
$form = New-Object System.Windows.Forms.Form
$form.Text = 'WorkBuddy 账号中心'
$form.ClientSize = New-Object System.Drawing.Size -ArgumentList 464, 690
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.BackColor = $cBg
$form.ForeColor = $cText
$form.Font = $fontBase

# 标题
$title = New-Object System.Windows.Forms.Label
$title.Text = 'WorkBuddy 账号中心'
$title.Font = $fontTitle
$title.ForeColor = $cText
$title.AutoSize = $false
$title.Location = New-Object System.Drawing.Point -ArgumentList 18, 14
$title.Size = New-Object System.Drawing.Size -ArgumentList 300, 30
$form.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = '本地登录态切换 · 聊天记录合并'
$subtitle.Font = $fontSmall
$subtitle.ForeColor = $cMuted
$subtitle.AutoSize = $false
$subtitle.Location = New-Object System.Drawing.Point -ArgumentList 20, 44
$subtitle.Size = New-Object System.Drawing.Size -ArgumentList 300, 20
$form.Controls.Add($subtitle)

# 当前账号横幅
$banner = New-Object System.Windows.Forms.Panel
$banner.Location = New-Object System.Drawing.Point -ArgumentList 16, 72
$banner.Size = New-Object System.Drawing.Size -ArgumentList 432, 84
$banner.BackColor = $cBg
$banner.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $rect = New-Object System.Drawing.RectangleF -ArgumentList 0, 0, ($s.Width - 1), ($s.Height - 1)
    $path = New-RoundedPath $rect 10
    $brush = New-Object System.Drawing.SolidBrush $cCardCur
    $g.FillPath($brush, $path)
    $pen = New-Object System.Drawing.Pen $cAccent, 1
    $g.DrawPath($pen, $path)
    $brush.Dispose(); $pen.Dispose(); $path.Dispose()
})
$form.Controls.Add($banner)

$bannerTag = New-Object System.Windows.Forms.Label
$bannerTag.Text = '当前使用'
$bannerTag.Font = $fontSmall
$bannerTag.ForeColor = $cAccent
$bannerTag.Location = New-Object System.Drawing.Point -ArgumentList 16, 12
$bannerTag.Size = New-Object System.Drawing.Size -ArgumentList 280, 18
$bannerTag.BackColor = $cCardCur
$banner.Controls.Add($bannerTag)

$bannerName = New-Object System.Windows.Forms.Label
$bannerName.Text = '未登录'
$bannerName.Font = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 12, ([System.Drawing.FontStyle]::Bold)
$bannerName.ForeColor = $cText
$bannerName.Location = New-Object System.Drawing.Point -ArgumentList 16, 30
$bannerName.Size = New-Object System.Drawing.Size -ArgumentList 240, 26
$bannerName.BackColor = $cCardCur
$banner.Controls.Add($bannerName)

$bannerDetail = New-Object System.Windows.Forms.Label
$bannerDetail.Text = ''
$bannerDetail.Font = $fontSmall
$bannerDetail.ForeColor = $cMuted
$bannerDetail.Location = New-Object System.Drawing.Point -ArgumentList 16, 56
$bannerDetail.Size = New-Object System.Drawing.Size -ArgumentList 396, 18
$bannerDetail.BackColor = $cCardCur
$banner.Controls.Add($bannerDetail)

# 账号列表
$listPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$listPanel.Location = New-Object System.Drawing.Point -ArgumentList 16, 164
$listPanel.Size = New-Object System.Drawing.Size -ArgumentList 432, 402
$listPanel.BackColor = $cBg
$listPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
$listPanel.WrapContents = $false
$listPanel.AutoScroll = $true
$listPanel.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 0, 0, 4, 0
$form.Controls.Add($listPanel)

$emptyLabel = New-Object System.Windows.Forms.Label
$emptyLabel.Text = '还没有缓存的账号。点下方「添加账号」登录一个。'
$emptyLabel.ForeColor = $cMuted
$emptyLabel.Font = $fontBase
$emptyLabel.Size = New-Object System.Drawing.Size -ArgumentList 400, 40
$emptyLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft

# 底部：合并开关 + 操作按钮

function New-FlatButton([string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [bool]$primary) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point -ArgumentList $x, $y
    $b.Size = New-Object System.Drawing.Size -ArgumentList $w, $h
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = if ($primary) { 0 } else { 1 }
    $b.FlatAppearance.BorderColor = $cBorder
    $b.BackColor = if ($primary) { $cAccent } else { $cCard }
    $b.ForeColor = if ($primary) { [System.Drawing.Color]::White } else { $cText }
    $b.Font = $fontBase
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.TabStop = $false
    return $b
}

$btnAdd = New-FlatButton '＋ 添加账号' 16 610 104 36 $true
$form.Controls.Add($btnAdd)

$btnMergeAll = New-FlatButton '合并全部' 128 610 86 36 $false
$form.Controls.Add($btnMergeAll)

$btnCheckin = New-FlatButton '签到全部' 222 610 86 36 $false
$form.Controls.Add($btnCheckin)

$btnRefresh = New-FlatButton '刷新' 316 610 62 36 $false
$form.Controls.Add($btnRefresh)

$btnLog = New-FlatButton '日志' 386 610 62 36 $false
$form.Controls.Add($btnLog)

# 悬停提示：按钮文字太短，作用靠 tooltip 说清楚（只读不影响点击）
$tip = New-Object System.Windows.Forms.ToolTip
$tip.InitialDelay = 350
$tip.ReshowDelay = 120
$tip.AutoPopDelay = 20000
$tip.ShowAlways = $true

function Add-Hint($control, [string[]]$lines) {
    if (-not $control) { return }
    $tip.SetToolTip($control, ($lines -join [Environment]::NewLine))
}

Add-Hint $btnAdd @(
    '添加一个新账号',
    '会先备份当前登录态，再打开 WorkBuddy 登录页；登录成功后自动加入列表'
)
Add-Hint $btnMergeAll @(
    '把其他所有账号的聊天记录并入当前账号',
    '只搬不复制：合并后其他账号的对话数变成 0，切过去看不到',
    '登录态不变；合并前自动备份数据库，可在 migration-backups 里回滚'
)
Add-Hint $btnCheckin @(
    '签到全部账号：领今天的积分并刷新到期日',
    '直连模式，不切号、不重启客户端，几秒完成；当天已领过自动跳过',
    '按住 Shift 点击：只刷新积分和到期日，不领取'
)
Add-Hint $btnRefresh @(
    '重新扫描本机账号',
    '同时刷新每个账号的剩余积分与最近到期日'
)
Add-Hint $btnLog @(
    '查看执行日志',
    '记录每次切换、合并、签到的详细过程和报错'
)

# 合并开关：深色下原生复选框看不清，改用显式状态的按钮
$btnMergeToggle = New-FlatButton '切换时合并聊天记录：开' 16 578 240 24 $false
$btnMergeToggle.Font = $fontSmall
$btnMergeToggle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$btnMergeToggle.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 10, 0, 0, 0
$form.Controls.Add($btnMergeToggle)
Add-Hint $btnMergeToggle @(
    '开启：切到别的账号时，把当前账号的对话一起搬过去',
    '关闭：各账号的对话互相隔离，切换只换登录态'
)

function Update-MergeToggle {
    if ($script:cfg.mergeOnSwitch) {
        $btnMergeToggle.Text = '切换时合并聊天记录：开'
        $btnMergeToggle.ForeColor = $cAccent
        $btnMergeToggle.FlatAppearance.BorderColor = $cAccent
    } else {
        $btnMergeToggle.Text = '切换时合并聊天记录：关'
        $btnMergeToggle.ForeColor = $cMuted
        $btnMergeToggle.FlatAppearance.BorderColor = $cBorder
    }
}

# 横幅右侧：客户端没开时启动它，开着时把窗口叫到前面
$btnOpen = New-FlatButton '启动客户端' 322 28 94 30 $false
$btnOpen.Visible = $false
$banner.Controls.Add($btnOpen)
$btnOpen.Add_Click({
    if ($script:busy) { return }
    # 先看是不是已经在跑：在跑就把窗口叫到前面，没跑才启动
    $state = Activate-ClientWindow $script:activeEdition
    switch ($state) {
        'activated' {
            Set-Status 'WorkBuddy 已切到最前' $cGreen
            return
        }
        'no-window' {
            Set-Status '找不到 WorkBuddy 窗口，也没能重新拉起；请从开始菜单启动一次' $cDanger
            return
        }
        'relaunched' {
            Set-Status '客户端没有可用窗口，已重新唤起，等几秒看窗口是否出来' $cAccent
            return
        }
        'stuck' {
            Set-Status '客户端没响应唤起，请点右下角托盘图标打开，或重启客户端' $cWarn
            return
        }
        'blocked' {
            Set-Status '窗口已还原，但系统没允许抢前台；再点一次或点任务栏图标' $cWarn
            return
        }
    }
    $cur = $script:accounts | Where-Object { $_.IsCurrent -and $_.Edition -eq $script:activeEdition } | Select-Object -First 1
    if (-not $cur) { Set-Status '当前没有登录账号，无法启动客户端' $cDanger; return }
    Start-Action '正在用当前账号打开客户端…' @('-Edition', $cur.Edition, '-FromEdition', $cur.Edition, '-Account', $cur.Uid.Substring(0, 8))
})

$status = New-Object System.Windows.Forms.Label
$status.Text = ''
$status.Font = $fontSmall
$status.ForeColor = $cMuted
$status.Location = New-Object System.Drawing.Point -ArgumentList 18, 654
$status.Size = New-Object System.Drawing.Size -ArgumentList 430, 20
$form.Controls.Add($status)

# ———————————————————— 状态 ————————————————————
$script:busy = $false
$script:proc = $null
$script:accounts = @()
$script:stats = @{}
$script:checkinTimer = $null
$script:checkinPending = $false

function Set-Status([string]$text, [System.Drawing.Color]$color) {
    $status.Text = $text
    $status.ForeColor = if ($color) { $color } else { $cMuted }
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-Busy([bool]$busy) {
    $script:busy = $busy
    $btnAdd.Enabled = -not $busy
    $btnMergeAll.Enabled = -not $busy
    $btnCheckin.Enabled = -not $busy
    $btnRefresh.Enabled = -not $busy
    $btnMergeToggle.Enabled = -not $busy
    if ($btnOpen.Visible) { $btnOpen.Enabled = -not $busy }
}

# ——找对应版本的客户端 exe：国内版和国际版分开探测——
function Resolve-ClientExe([string]$edition) {
    return (Get-WbEditionExe $edition)
}

function Test-ClientRunning([string]$edition) {
    return (Test-WbEditionRunning $edition)
}

<#
启动 WorkBuddy.exe。
必须清掉 ELECTRON_RUN_AS_NODE：账号中心如果是从 WorkBuddy 派生的环境里拉起来的，
这个变量会让 WorkBuddy.exe 以纯 Node 运行，进程秒退、窗口永远出不来。
#>
function Start-ClientExe([string]$exe) {
    if (-not ($exe -and (Test-Path $exe))) { return $false }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.WorkingDirectory = Split-Path -Parent $exe
    $psi.UseShellExecute = $false
    foreach ($k in @('ELECTRON_RUN_AS_NODE', 'ELECTRON_NO_ATTACH_CONSOLE', 'NODE_OPTIONS')) {
        try { $psi.EnvironmentVariables.Remove($k) } catch { }
    }
    try {
        [void][System.Diagnostics.Process]::Start($psi)
        return $true
    } catch {
        Add-LauncherLog ('启动客户端失败: ' + $_.Exception.Message)
        return $false
    }
}

# ——把已经在跑的客户端窗口叫出来（含缩到托盘的情况）——
function Initialize-WindowApi {
    if ('WbInterop.Window' -as [type]) { return }
    Add-Type -Namespace WbInterop -Name Window -MemberDefinition @'
public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
[DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
[DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
[DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder lpString, int nMaxCount);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);
[DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();

public static IntPtr[] TopWindowsOf(uint pid) {
    System.Collections.Generic.List<IntPtr> list = new System.Collections.Generic.List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
        uint p = 0;
        GetWindowThreadProcessId(h, out p);
        if (p == pid) { list.Add(h); }
        return true;
    }, IntPtr.Zero);
    return list.ToArray();
}

public static string TitleOf(IntPtr h) {
    System.Text.StringBuilder sb = new System.Text.StringBuilder(512);
    GetWindowText(h, sb, 512);
    return sb.ToString();
}

public static string ClassOf(IntPtr h) {
    System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
    GetClassName(h, sb, 256);
    return sb.ToString();
}
'@
}

function Add-LauncherLog([string]$text) {
    try {
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' [窗口] ' + $text
        Add-Content -Path $logFile -Value $line -Encoding UTF8
    } catch { }
}

<#
列出 WorkBuddy 的所有顶层窗口，**包括缩到托盘后被隐藏的**。
MainWindowHandle 只认「可见且有标题」的窗口，托盘后它会变成 0，
所以只靠 Get-Process 永远找不回来，必须用 EnumWindows 枚举。
#>
function Get-ClientWindows([string]$edition) {
    $procs = @(Get-WbEditionProcesses $edition)
    if ($procs.Count -eq 0) { return @() }
    Initialize-WindowApi
    $out = @()
    foreach ($p in $procs) {
        try {
            foreach ($h in [WbInterop.Window]::TopWindowsOf([uint32]$p.Id)) {
                $title = ''
                $cls = ''
                $vis = $false
                try { $title = [WbInterop.Window]::TitleOf($h) } catch { }
                try { $cls = [WbInterop.Window]::ClassOf($h) } catch { }
                try { $vis = [WbInterop.Window]::IsWindowVisible($h) } catch { }
                # 只要 Electron 的窗口类；MSCTFIME UI / Default IME 这些输入法辅助窗有自己的标题，必须排除
                if ($cls -notlike 'Chrome_WidgetWin*') { continue }
                # 无标题的 Chrome_WidgetWin_0 是后台隐藏窗（通知、预加载），不是主界面
                if (-not $title -and $cls -ne 'Chrome_WidgetWin_1') { continue }
                $out += [pscustomobject]@{
                    Handle = $h
                    Visible = $vis
                    Title   = $title
                    Class   = $cls
                    ProcId  = $p.Id
                }
            }
        } catch { }
    }
    return $out
}

<#
把客户端窗口叫到前台，返回：
  activated   已显示并置前
  relaunched  窗口已销毁，重新拉起客户端并由它自己开窗
  no-window   找不到窗口，也拉不起来
  stuck       请求了客户端显示窗口，但它没响应（这时不要硬拉，硬拉会卡死）
  blocked     Windows 不让抢前台（窗口已显示，但没拿到焦点）
  not-running 根本没在跑，调用方该去启动它
#>
function Activate-ClientWindow([string]$edition) {
    $procs = @(Get-WbEditionProcesses $edition)
    if ($procs.Count -eq 0) { return 'not-running' }
    $exe = Resolve-ClientExe $edition

    $cands = @(Get-ClientWindows $edition)
    if ($cands.Count -eq 0) {
        # 不是藏起来，而是窗口真的销毁了：再拉一次客户端
        # WorkBuddy 用 requestSingleInstanceLock，新进程会把唤起转交给已在跑的主进程
        if (Start-ClientExe $exe) {
            Add-LauncherLog '没找到任何窗口，已重新拉起客户端（走单实例转交）'
            return 'relaunched'
        }
        return 'no-window'
    }

    # 主界面类名固定是 Chrome_WidgetWin_1；先按它挑，再退而求其次
    $main = @($cands | Where-Object { $_.Class -eq 'Chrome_WidgetWin_1' })
    $win = $main | Where-Object { $_.Visible -and $_.Title } | Select-Object -First 1
    if (-not $win) { $win = $main | Select-Object -First 1 }
    if (-not $win) { $win = $cands | Where-Object { $_.Visible -and $_.Title } | Select-Object -First 1 }
    if (-not $win) { $win = $cands | Select-Object -First 1 }

    $h = $win.Handle
    $wasHidden = -not $win.Visible

    # 缩到托盘的窗口是 win.hide() 掉的：外部 ShowWindow 能把它变可见，
    # 但 Electron 自己不知道窗口回来了，渲染进程仍在后台节流，界面就卡死不动。
    # 所以这种情况不硬拉，而是再起一次客户端，走它的 second-instance → showOrCreateMainWindow()，
    # 由它自己 show() 出来，渲染状态是正常的。
    if ($wasHidden) {
        if (-not ($exe -and (Test-Path $exe))) {
            Add-LauncherLog '托盘唤起: 找不到 WorkBuddy.exe，无法请求客户端自己显示窗口'
            return 'stuck'
        }
        try {
            if (-not (Start-ClientExe $exe)) { return 'stuck' }
            if (Wait-ClientWindowVisible $h 5000) {
                [void][WbInterop.Window]::SetForegroundWindow($h)
                Add-LauncherLog ('托盘唤起: handle=' + $h + ' 由客户端自己显示，标题=' + $win.Title)
                return 'activated'
            }
            # 少数版本唤起会新建窗口（句柄变了），再找一次可见主窗
            $now = @(Get-ClientWindows $edition | Where-Object { $_.Class -eq 'Chrome_WidgetWin_1' -and $_.Visible })
            if ($now.Count -gt 0) {
                [void][WbInterop.Window]::SetForegroundWindow($now[0].Handle)
                Add-LauncherLog ('托盘唤起: 新窗口 handle=' + $now[0].Handle + ' 已显示')
                return 'activated'
            }
            Add-LauncherLog '托盘唤起: 客户端 5 秒内没有显示窗口，已放弃硬拉（硬拉会导致界面卡死）'
            return 'stuck'
        } catch {
            Add-LauncherLog ('托盘唤起异常: ' + $_.Exception.Message)
            return 'stuck'
        }
    }

    try {
        if ([WbInterop.Window]::IsIconic($h)) { [void][WbInterop.Window]::ShowWindow($h, 9) }
        else { [void][WbInterop.Window]::ShowWindowAsync($h, 5) }

        $ok = [WbInterop.Window]::SetForegroundWindow($h)
        if (-not $ok) {
            # 前台锁：把自己挂到当前前台窗口的输入队列上再抢，抢完解挂
            $fgPid = [uint32]0
            $fgThread = [WbInterop.Window]::GetWindowThreadProcessId([WbInterop.Window]::GetForegroundWindow(), [ref]$fgPid)
            $me = [WbInterop.Window]::GetCurrentThreadId()
            if ($fgThread -ne 0 -and $fgThread -ne $me) {
                [void][WbInterop.Window]::AttachThreadInput($me, $fgThread, $true)
                $ok = [WbInterop.Window]::SetForegroundWindow($h)
                [void][WbInterop.Window]::AttachThreadInput($me, $fgThread, $false)
            }
        }
        if (-not $ok) {
            [void][WbInterop.Window]::BringWindowToTop($h)
            $ok = [WbInterop.Window]::SetForegroundWindow($h)
        }
        Add-LauncherLog ('激活: handle=' + $h + ' 最小化=' + [bool]([WbInterop.Window]::IsIconic($h)) + ' 标题=' + $win.Title + ' 结果=' + $(if ($ok) { 'ok' } else { 'blocked' }))
        if ($ok) { return 'activated' }
        return 'blocked'
    } catch {
        Add-LauncherLog ('激活异常: ' + $_.Exception.Message)
        return 'blocked'
    }
}

<#
等某个窗口变成可见（客户端自己 show 是非阻塞的，需要等一小会儿）。
等待期间保持界面可响应。
#>
function Wait-ClientWindowVisible([IntPtr]$handle, [int]$timeoutMs = 4000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        try {
            if ([WbInterop.Window]::IsWindowVisible($handle)) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

# ———————————————————— 渲染 ————————————————————
function Render-Current {
    $cur = $script:accounts | Where-Object { $_.IsCurrent -and $_.Edition -eq $script:activeEdition } | Select-Object -First 1
    if (-not $cur) {
        $cur = $script:accounts | Where-Object { $_.IsCurrent } | Select-Object -First 1
        if ($cur) { $script:activeEdition = $cur.Edition }
    }
    $running = Test-ClientRunning $script:activeEdition
    if (-not $cur) {
        $bannerTag.Text = '当前使用'
        $bannerName.Text = '未登录'
        $bannerDetail.Text = '点「添加账号」登录一个账号，或从下方列表切换'
        $btnOpen.Visible = $false
        return
    }
    $editionLabel = Get-WbEditionLabel $cur.Edition
    $bannerTag.Text = if ($running) { '当前使用 · ' + $editionLabel + ' · 客户端运行中' } else { '当前使用 · ' + $editionLabel + ' · 客户端未运行' }
    $btnOpen.Visible = $true
    $btnOpen.Text = if ($running) { '显示窗口' } else { '启动客户端' }
    if ($running) {
        Add-Hint $btnOpen @(
            ('把' + $editionLabel + '主窗口叫出来'),
            '缩到托盘时由客户端自己开窗（不会卡死）；最小化会还原；窗口没了会重新拉起'
        )
    } else {
        Add-Hint $btnOpen @(
            ('用当前账号打开' + $editionLabel),
            '只启动，不换号、不合并聊天记录'
        )
    }
    $btnOpen.Enabled = -not $script:busy
    $bannerName.Text = Get-DisplayName $cur
    $n = 0
    if ($script:stats.ContainsKey($cur.Key)) { $n = $script:stats[$cur.Key] }
    $exp = '登录态未知'
    if ($cur.Expires) {
        if ($cur.Expires -lt (Get-Date)) { $exp = '登录态已过期，切换后需重新登录' }
        else { $exp = '登录态有效至 ' + $cur.Expires.ToString('MM-dd HH:mm') }
    }
    $bannerDetail.Text = ('{0} · {1} · {2} 条聊天记录 · {3}' -f $editionLabel, $cur.Uid.Substring(0, 8), $n, $exp)
}

function New-AccountCard($acc) {
    $card = New-Object System.Windows.Forms.Panel
    $card.Size = New-Object System.Drawing.Size -ArgumentList 426, 100
    $card.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 0, 0, 0, 10
    $card.BackColor = $cBg
    $isCur = $acc.IsCurrent
    $isActive = [bool]$acc.IsActive
    $avatarColor = New-AvatarColor $acc.Uid
    $displayName = Get-DisplayName $acc
    # 卡片自绘需要的参数放 Tag，避免事件里依赖局部变量
    $card.Tag = [pscustomobject]@{
        Acc      = $acc
        IsCur    = $isCur
        Avatar   = $avatarColor
        Initial  = $displayName.Substring(0, 1)
        CardBg   = $cCard
        Border   = $cBorder
        Accent   = $cAccent
    }

    $card.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $t = $s.Tag
        $rect = New-Object System.Drawing.RectangleF -ArgumentList 0, 0, ($s.Width - 1), ($s.Height - 1)
        $path = New-RoundedPath $rect 10
        $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]$t.CardBg)
        $g.FillPath($brush, $path)
        $brush.Dispose()
        $lineColor = if ($t.IsCur) { [System.Drawing.Color]$t.Accent } else { [System.Drawing.Color]$t.Border }
        $pen = New-Object System.Drawing.Pen -ArgumentList $lineColor, 1
        $g.DrawPath($pen, $path)
        $pen.Dispose(); $path.Dispose()

        $av = New-Object System.Drawing.RectangleF -ArgumentList 16, 28, 44, 44
        $ab = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]$t.Avatar)
        $g.FillEllipse($ab, $av)
        $ab.Dispose()
        $tf = New-Object System.Drawing.StringFormat
        $tf.Alignment = [System.Drawing.StringAlignment]::Center
        $tf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $af = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 13, ([System.Drawing.FontStyle]::Bold)
        $g.DrawString($t.Initial, $af, [System.Drawing.Brushes]::White, $av, $tf)
        $af.Dispose(); $tf.Dispose()
    })

    $nameLbl = New-Object System.Windows.Forms.Label
    $nameLbl.Text = $displayName
    $nameLbl.Font = $fontName
    $nameLbl.ForeColor = $cText
    $nameLbl.BackColor = $cCard
    $nameLbl.Location = New-Object System.Drawing.Point -ArgumentList 72, 20
    $nameLbl.Size = New-Object System.Drawing.Size -ArgumentList 220, 24
    $nameLbl.Cursor = [System.Windows.Forms.Cursors]::Hand
    $nameLbl.Tag = $acc.Key
    $nameLbl.Add_Click({
        param($s, $e)
        Request-Rename $s.Tag
    })
    $card.Controls.Add($nameLbl)

    $n = 0
    if ($script:stats.ContainsKey($acc.Key)) { $n = $script:stats[$acc.Key] }

    # 积分 / 最近到期：由 wbcheckin.py 读取一次后缓存（不需要签到，签到只影响当天 +100）
    $ck = Get-Checkin $acc.Key
    $creditText = '积分待读取'
    $creditColor = $cMuted
    if ($ck -and -not $ck.error -and $null -ne $ck.total) {
        $creditText = ('{0:N0} 分' -f [double]$ck.total)
        if ($ck.days_left -ne $null) {
            $d = [int]$ck.days_left
            $creditText += (' · 最近到期 ' + ([string]$ck.earliest).Substring(5, 5) + ('（{0} 天）' -f $d))
            if ($d -le 7) { $creditColor = $cDanger } elseif ($d -le 14) { $creditColor = $cWarn } else { $creditColor = $cMuted }
        }
    } elseif ($ck -and $ck.error) {
        $creditText = '积分读取失败'
    }

    $credit = New-Object System.Windows.Forms.Label
    $credit.Text = $creditText
    $credit.Font = $fontSmall
    $credit.ForeColor = $creditColor
    $credit.BackColor = $cCard
    $credit.Location = New-Object System.Drawing.Point -ArgumentList 72, 44
    $credit.Size = New-Object System.Drawing.Size -ArgumentList 232, 18
    $card.Controls.Add($credit)

    $meta = New-Object System.Windows.Forms.Label
    $meta.Text = ('{0}{1} · {2} · {3}条 · {4}' -f $acc.EditionLabel,
        $(if ($isCur -and -not $isActive) { '·已登录' } else { '' }),
        $acc.Uid.Substring(0, 8), $n, (Format-Ago $acc.Cached))
    $meta.Font = $fontSmall
    $meta.ForeColor = $cMuted
    $meta.BackColor = $cCard
    $meta.Location = New-Object System.Drawing.Point -ArgumentList 72, 65
    $meta.Size = New-Object System.Drawing.Size -ArgumentList 232, 18
    $card.Controls.Add($meta)

    if ($isCur -and $isActive) {
        $badge = New-Object System.Windows.Forms.Label
        $badge.Text = '使用中'
        $badge.Font = $fontSmall
        $badge.ForeColor = $cGreen
        $badge.BackColor = $cCard
        $badge.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
        $badge.Location = New-Object System.Drawing.Point -ArgumentList 306, 22
        $badge.Size = New-Object System.Drawing.Size -ArgumentList 104, 26
        $card.Controls.Add($badge)
    } else {
        $btnText = '切换'
        $btn = New-FlatButton $btnText 316 16 94 32 $false
        $btn.Tag = $acc.Key
        $btn.Add_Click({ param($s, $e) Request-Switch $s.Tag })
        if ($isCur) {
            Add-Hint $btn @(
                ('切换到' + $acc.EditionLabel + '已登录的「' + $displayName + '」'),
                '把这个版本的窗口切到前台，并关闭另一个版本，只保留一个窗口',
                '这个版本已经登录该账号，不会再换登录态'
            )
        } else {
            Add-Hint $btn @(
                ('切换到「' + $displayName + '」'),
                '约 20~40 秒，期间两个版本的客户端都会关闭，只保留目标版本一个窗口',
                $(if ($script:cfg.mergeOnSwitch) { '当前账号的对话会一并合并过去（可在底部关闭）' } else { '只换登录态，不动聊天记录' })
            )
        }
        $card.Controls.Add($btn)
    }

    # 查看积分明细：当场拉一次最新数据，不切号、不签到
    $btnCredit = New-FlatButton '查看积分' 316 56 94 32 $false
    $btnCredit.Tag = $acc
    $btnCredit.Add_Click({ param($s, $e) Request-Credit $s.Tag })
    Add-Hint $btnCredit @(
        ('查看「' + $displayName + '」的积分明细'),
        '当场读取一次：各积分包的到期时间、剩余分值、来源',
        '只读：不签到、不切换账号、不需要客户端在运行'
    )
    $card.Controls.Add($btnCredit)

    return $card
}

# ———————————————————— 交互：查看积分明细 ————————————————————
<#
给某个账号拉一次最新的积分数据（只读，不签到、不切号）。
用 --auth 指定该账号自己的登录态文件，所以客户端开没开都能查。
#>
function Read-CreditDetail($acc) {
    $py = Find-Py
    if (-not $py -or -not (Test-Path $checkinPy)) { return $null }
    $auth = Get-WbSnapshotPath $acc.Edition $acc.Uid
    if (-not $auth -or -not (Test-Path $auth)) {
        if (Test-Path $acc.Path) { $auth = $acc.Path } else { return $null }
    }
    try {
        $env:PYTHONIOENCODING = 'utf-8'
        $raw = (Invoke-Hidden $py @($checkinPy, '--edition', $acc.Edition, '--status', '--json', '--auth', $auth)).Output.Trim()
        if (-not $raw) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Show-CreditDetail($acc, $data) {
    $uid = [string]$acc.Uid
    $name = Get-DisplayName $acc

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '积分明细 · ' + $name
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 512, 600
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.BackColor = $cBg
    $dlg.ForeColor = $cText
    $dlg.Font = $fontBase

    $ok = ($data -and $data.ok)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = $name
    $title.Font = $fontTitle
    $title.ForeColor = $cText
    $title.BackColor = $cBg
    $title.Location = New-Object System.Drawing.Point -ArgumentList 16, 14
    $title.Size = New-Object System.Drawing.Size -ArgumentList 480, 28
    $dlg.Controls.Add($title)

    $sub = New-Object System.Windows.Forms.Label
    $sub.Text = if ($ok) {
        ('账号 ' + $uid.Substring(0, 8) + ' · 读取于 ' + [string]$data.fetched_at)
    } else {
        ('账号 ' + $uid.Substring(0, 8) + ' · 读取失败')
    }
    $sub.Font = $fontSmall
    $sub.ForeColor = $cMuted
    $sub.BackColor = $cBg
    $sub.Location = New-Object System.Drawing.Point -ArgumentList 16, 44
    $sub.Size = New-Object System.Drawing.Size -ArgumentList 480, 18
    $dlg.Controls.Add($sub)

    $big = New-Object System.Windows.Forms.Label
    $big.Font = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 24, ([System.Drawing.FontStyle]::Bold)
    $big.BackColor = $cBg
    $big.Location = New-Object System.Drawing.Point -ArgumentList 16, 66
    $big.Size = New-Object System.Drawing.Size -ArgumentList 480, 46
    $dlg.Controls.Add($big)

    $exp = New-Object System.Windows.Forms.Label
    $exp.Font = $fontBase
    $exp.BackColor = $cBg
    $exp.Location = New-Object System.Drawing.Point -ArgumentList 16, 114
    $exp.Size = New-Object System.Drawing.Size -ArgumentList 480, 20
    $dlg.Controls.Add($exp)

    $stat1 = New-Object System.Windows.Forms.Label
    $stat1.Font = $fontSmall
    $stat1.ForeColor = $cMuted
    $stat1.BackColor = $cBg
    $stat1.Location = New-Object System.Drawing.Point -ArgumentList 16, 140
    $stat1.Size = New-Object System.Drawing.Size -ArgumentList 480, 18
    $dlg.Controls.Add($stat1)

    $stat2 = New-Object System.Windows.Forms.Label
    $stat2.Font = $fontSmall
    $stat2.ForeColor = $cMuted
    $stat2.BackColor = $cBg
    $stat2.Location = New-Object System.Drawing.Point -ArgumentList 16, 160
    $stat2.Size = New-Object System.Drawing.Size -ArgumentList 480, 18
    $dlg.Controls.Add($stat2)

    $sect = New-Object System.Windows.Forms.Label
    $sect.Text = '积分包明细（按到期时间从近到远）'
    $sect.Font = $fontBase
    $sect.ForeColor = $cText
    $sect.BackColor = $cBg
    $sect.Location = New-Object System.Drawing.Point -ArgumentList 16, 300
    $sect.Size = New-Object System.Drawing.Size -ArgumentList 480, 20
    $dlg.Controls.Add($sect)

    foreach ($h in @(
        @{ T = '到期时间'; X = 24; W = 150 },
        @{ T = '剩余';     X = 180; W = 96 },
        @{ T = '来源';     X = 280; W = 190 }
    )) {
        $hl = New-Object System.Windows.Forms.Label
        $hl.Text = $h.T
        $hl.Font = $fontSmall
        $hl.ForeColor = $cMuted
        $hl.BackColor = $cBg
        $hl.Location = New-Object System.Drawing.Point -ArgumentList $h.X, 322
        $hl.Size = New-Object System.Drawing.Size -ArgumentList $h.W, 18
        $dlg.Controls.Add($hl)
    }

    $rowsHost = New-Object System.Windows.Forms.Panel
    $rowsHost.Location = New-Object System.Drawing.Point -ArgumentList 16, 346
    $rowsHost.Size = New-Object System.Drawing.Size -ArgumentList 480, 196
    $rowsHost.BackColor = $cCard
    $rowsHost.AutoScroll = $true
    $dlg.Controls.Add($rowsHost)

    if ($ok) {
        $total = 0
        if ($null -ne $data.plan.total_credits) { $total = [double]$data.plan.total_credits }
        $big.Text = ('{0:N0} 分' -f $total)
        $big.ForeColor = $cAccent

        $days = $null
        if ($null -ne $data.expiry.days_left) { $days = [int]$data.expiry.days_left }
        if ($data.expiry.earliest) {
            $amt = 0
            if ($null -ne $data.expiry.earliest_amount) { $amt = [double]$data.expiry.earliest_amount }
            $exp.Text = ('最近到期 ' + [string]$data.expiry.earliest + ('（还有 {0} 天，{1:N0} 分）' -f $days, $amt))
            if ($days -le 7) { $exp.ForeColor = $cDanger }
            elseif ($days -le 14) { $exp.ForeColor = $cWarn }
            else { $exp.ForeColor = $cGreen }
        } else {
            $exp.Text = '没有查到未到期的积分包'
            $exp.ForeColor = $cMuted
        }

        $s7 = 0; $s30 = 0
        if ($null -ne $data.expiry.soon_7d) { $s7 = [double]$data.expiry.soon_7d }
        if ($null -ne $data.expiry.soon_30d) { $s30 = [double]$data.expiry.soon_30d }
        $stat1.Text = ('7 天内到期 {0:N0} 分 · 30 天内到期 {1:N0} 分' -f $s7, $s30)

        $act = $data.activity
        if ($act -and $act.active) {
            $sign = if ($act.checked_today) { '今天已签' } else { '今天未签' }
            $stat2.Text = ('今日签到：{0} · 连签 {1} 天 · 每日 +{2}' -f $sign, $act.streak_days, $act.daily_credit)
        } else {
            $stat2.Text = '今日签到：当前没有可签到的活动'
        }

        # ——积分构成：接口按来源分好的四类，能看清哪些是每月登录给的、哪些是会员的——
        $gTitle = New-Object System.Windows.Forms.Label
        $gTitle.Text = '积分构成'
        $gTitle.Font = $fontBase
        $gTitle.ForeColor = $cText
        $gTitle.BackColor = $cBg
        $gTitle.Location = New-Object System.Drawing.Point -ArgumentList 16, 186
        $gTitle.Size = New-Object System.Drawing.Size -ArgumentList 150, 18
        $dlg.Controls.Add($gTitle)

        $gPlan = [string]$data.plan.name
        if (-not $gPlan) { $gPlan = '未知套餐' }
        $gNote = New-Object System.Windows.Forms.Label
        $gNote.Text = ($gPlan + $(if ($data.plan.paid) { ' · 会员' } else { ' · 非会员，会员积分不发放' }))
        $gNote.Font = $fontSmall
        $gNote.ForeColor = $cMuted
        $gNote.BackColor = $cBg
        $gNote.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
        $gNote.Location = New-Object System.Drawing.Point -ArgumentList 170, 186
        $gNote.Size = New-Object System.Drawing.Size -ArgumentList 326, 18
        $dlg.Controls.Add($gNote)

        $kindText = @{
            'plan_base'  = '套餐基础积分（每月登录发放）'
            'plan_bonus' = '套餐赠送积分（会员权益）'
            'addon'      = '购买积分（加量包）'
            'benefit'    = '平台奖励积分（签到 / 成长计划）'
        }
        $gy = 208
        foreach ($g in @($data.groups)) {
            $k = [string]$g.kind
            $glabel = $kindText[$k]
            if (-not $glabel) {
                $glabel = if ($g.name) { [string]$g.name } else { $k }
            }
            $gt = 0.0; $gr = 0.0; $gc = 0
            if ($null -ne $g.total) { $gt = [double]$g.total }
            if ($null -ne $g.remain) { $gr = [double]$g.remain }
            if ($null -ne $g.count) { $gc = [int]$g.count }
            $ghas = ($gt -gt 0 -or $gr -gt 0)

            $gl = New-Object System.Windows.Forms.Label
            $gl.Text = $glabel
            $gl.Font = $fontSmall
            $gl.ForeColor = if ($ghas) { $cText } else { $cMuted }
            $gl.BackColor = $cBg
            $gl.Location = New-Object System.Drawing.Point -ArgumentList 24, $gy
            $gl.Size = New-Object System.Drawing.Size -ArgumentList 250, 18
            $dlg.Controls.Add($gl)

            $gv = New-Object System.Windows.Forms.Label
            if ($ghas) {
                $gv.Text = ('{0:N0} / {1:N0} 分' -f $gr, $gt)
                if ($gc -gt 1) { $gv.Text = $gv.Text + (' · ' + $gc + ' 笔') }
            } else {
                $gv.Text = '—'
            }
            $gv.Font = $fontSmall
            $gv.ForeColor = if ($ghas) { $cGreen } else { $cMuted }
            $gv.BackColor = $cBg
            $gv.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
            $gv.Location = New-Object System.Drawing.Point -ArgumentList 276, $gy
            $gv.Size = New-Object System.Drawing.Size -ArgumentList 220, 18
            $dlg.Controls.Add($gv)

            $gy += 22
        }

        $items = @($data.packages)
        if ($items.Count -eq 0) {
            $none = New-Object System.Windows.Forms.Label
            $none.Text = '没有未到期的积分包（已用完或已过期）'
            $none.Font = $fontSmall
            $none.ForeColor = $cMuted
            $none.BackColor = $cCard
            $none.Location = New-Object System.Drawing.Point -ArgumentList 12, 12
            $none.Size = New-Object System.Drawing.Size -ArgumentList 440, 18
            $rowsHost.Controls.Add($none)
        } else {
            $y = 8
            foreach ($p in $items) {
                $when = [string]$p.expire_text
                if ($when.Length -ge 16) { $when = $when.Substring(0, 16) }
                $amt = 0
                if ($null -ne $p.remain) { $amt = [double]$p.remain }
                $src = [string]$p.source
                if (-not $src) { $src = [string]$p.name }
                if (-not $src) { $src = '—' }

                $c1 = New-Object System.Windows.Forms.Label
                $c1.Text = $when
                $c1.Font = $fontSmall
                $c1.ForeColor = $cText
                $c1.BackColor = $cCard
                $c1.Location = New-Object System.Drawing.Point -ArgumentList 12, $y
                $c1.Size = New-Object System.Drawing.Size -ArgumentList 150, 18
                $rowsHost.Controls.Add($c1)

                $c2 = New-Object System.Windows.Forms.Label
                $c2.Text = ('{0:N0} 分' -f $amt)
                $c2.Font = $fontSmall
                $c2.ForeColor = $cGreen
                $c2.BackColor = $cCard
                $c2.Location = New-Object System.Drawing.Point -ArgumentList 168, $y
                $c2.Size = New-Object System.Drawing.Size -ArgumentList 96, 18
                $rowsHost.Controls.Add($c2)

                $c3 = New-Object System.Windows.Forms.Label
                $c3.Text = $src
                $c3.Font = $fontSmall
                $c3.ForeColor = $cMuted
                $c3.BackColor = $cCard
                $c3.Location = New-Object System.Drawing.Point -ArgumentList 268, $y
                $c3.Size = New-Object System.Drawing.Size -ArgumentList 190, 18
                $rowsHost.Controls.Add($c3)

                $y += 24
            }
        }
    } else {
        $big.Text = '读取失败'
        $big.ForeColor = $cDanger
        $exp.Text = '可能是该账号的登录态已过期，重新登录一次后再查'
        $exp.ForeColor = $cMuted
        $stat1.Text = '不影响其他账号；积分缓存里已有的旧数据仍会照常显示'
        $stat2.Text = ''
        $none = New-Object System.Windows.Forms.Label
        $none.Text = '没有取到数据'
        $none.Font = $fontSmall
        $none.ForeColor = $cMuted
        $none.BackColor = $cCard
        $none.Location = New-Object System.Drawing.Point -ArgumentList 12, 12
        $none.Size = New-Object System.Drawing.Size -ArgumentList 440, 18
        $rowsHost.Controls.Add($none)
    }

    $foot = New-Object System.Windows.Forms.Label
    $foot.Text = '只读查询：不会签到、不会切换账号，也不需要客户端在运行'
    $foot.Font = $fontSmall
    $foot.ForeColor = $cMuted
    $foot.BackColor = $cBg
    $foot.Location = New-Object System.Drawing.Point -ArgumentList 16, 558
    $foot.Size = New-Object System.Drawing.Size -ArgumentList 340, 18
    $dlg.Controls.Add($foot)

    $btnClose = New-FlatButton '关闭' 400 552 96 32 $true
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($btnClose)
    $dlg.AcceptButton = $btnClose
    $dlg.CancelButton = $btnClose

    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

<# 点卡片上的「查看积分」：读一次 → 弹明细 → 顺手刷新卡片上的缓存 #>
function Request-Credit($acc) {
    if ($script:busy -or -not $acc) { return }
    $name = Get-DisplayName $acc
    Set-Status ('正在读取「' + $name + '」的积分…')
    $oldCursor = [System.Windows.Forms.Cursor]::Current
    [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        [System.Windows.Forms.Application]::DoEvents()
        $data = Read-CreditDetail $acc
    } finally {
        [System.Windows.Forms.Cursor]::Current = $oldCursor
    }

    Show-CreditDetail $acc $data

    # 关掉弹窗后把新数据写回缓存，卡片上的「N 分 · 最近到期」立刻更新
    if ($data -and $data.ok) {
        if ($acc.Edition -eq 'cn') { $script:checkin.Remove($acc.Uid) }
        $script:checkin[$acc.Key] = [pscustomobject]@{
            fetched_at    = $data.fetched_at
            plan          = $data.plan.name
            total         = $data.plan.total_credits
            earliest      = $data.expiry.earliest
            days_left     = $data.expiry.days_left
            soon_7d       = $data.expiry.soon_7d
            checked_today = $data.activity.checked_today
            streak        = $data.activity.streak_days
            claim         = $null
            error         = $null
        }
        try {
            $script:checkin | ConvertTo-Json -Depth 5 | Set-Content -Path $checkinFile -Encoding UTF8
        } catch { }
        Render-List
        $total = 0
        if ($null -ne $data.plan.total_credits) { $total = [double]$data.plan.total_credits }
        Set-Status ('「{0}」{1:N0} 分 · 最近到期 {2}' -f $name, $total, $data.expiry.earliest)
    } else {
        Set-Status ('「' + $name + '」积分读取失败，登录态可能已过期')
    }
}

function Render-List {
    $listPanel.SuspendLayout()
    $listPanel.Controls.Clear()
    if ($script:accounts.Count -eq 0) {
        $listPanel.Controls.Add($emptyLabel)
    } else {
        foreach ($acc in $script:accounts) {
            $listPanel.Controls.Add((New-AccountCard $acc))
        }
    }
    $listPanel.ResumeLayout()
}

function Refresh-All {
    Set-Status '正在读取账号…'
    $script:activeEdition = Get-WbActiveEdition
    $script:accounts = Get-AccountList
    Load-Checkin
    $script:stats = Get-SessionStats
    Render-Current
    Render-List
    $total = 0
    foreach ($v in $script:stats.Values) { $total += $v }
    if ($script:accounts.Count -eq 0) {
        Set-Status '未发现账号缓存'
    } else {
        Set-Status ('共 {0} 个账号，本地 {1} 条聊天记录' -f $script:accounts.Count, $total)
    }

    # 积分要联网查询，放到界面显示之后再做，避免打开账号中心时先白等几秒
    if (-not $script:checkinPending) {
        $script:checkinPending = $true
        if (-not $script:checkinTimer) {
            $script:checkinTimer = New-Object System.Windows.Forms.Timer
            $script:checkinTimer.Interval = 200
            $script:checkinTimer.Add_Tick({
                $script:checkinTimer.Stop()
                try {
                    Update-AllCheckin
                    Render-List
                } finally {
                    $script:checkinPending = $false
                }
            })
        }
        $script:checkinTimer.Start()
    }
}

# ———————————————————— 交互：改名 ————————————————————
function Request-Rename([string]$key) {
    if ($script:busy) { return }
    $acc = $script:accounts | Where-Object { $_.Key -eq $key } | Select-Object -First 1
    if (-not $acc) { return }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '账号备注名'
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 340, 132
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.BackColor = $cBg
    $dlg.ForeColor = $cText
    $dlg.Font = $fontBase

    $tip = New-Object System.Windows.Forms.Label
    $tip.Text = '给这个账号起个名字，例如「工作号」「小号」'
    $tip.ForeColor = $cMuted
    $tip.Font = $fontSmall
    $tip.Location = New-Object System.Drawing.Point -ArgumentList 16, 14
    $tip.Size = New-Object System.Drawing.Size -ArgumentList 310, 18
    $dlg.Controls.Add($tip)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = New-Object System.Drawing.Point -ArgumentList 16, 38
    $box.Size = New-Object System.Drawing.Size -ArgumentList 308, 26
    $box.Text = Get-DisplayName $acc
    $box.BackColor = $cCard
    $box.ForeColor = $cText
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dlg.Controls.Add($box)

    $ok = New-FlatButton '保存' 164 82 76 32 $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($ok)
    $cancel = New-FlatButton '取消' 248 82 76 32 $false
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($cancel)
    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel

    $box.SelectAll()
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        Set-Label $key $box.Text
        Refresh-All
    }
    $dlg.Dispose()
}

# ———————————————————— 交互：执行脚本动作 ————————————————————
function Start-Action([string]$label, [string[]]$arguments) {
    if ($script:busy) { return }
    if (-not (Test-Path $switchScript)) { Set-Status '找不到 switch-workbuddy.ps1' $cDanger; return }

    Set-Busy $true
    Set-Status $label $cAccent
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $switchScript + '" ' + ($arguments -join ' ')
    $psi.WorkingDirectory = $script:root
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $script:proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        Set-Busy $false
        Set-Status ('启动失败: ' + $_.Exception.Message) $cDanger
        return
    }
    $script:watch.Start()
}

function Request-Switch([string]$key) {
    if ($script:busy) { return }
    $parts = Split-WbAccountKey $key
    if (-not $parts) { return }
    $acc = $script:accounts | Where-Object { $_.Key -eq $key } | Select-Object -First 1
    if (-not $acc) { return }
    $psArgs = @('-Edition', $acc.Edition, '-FromEdition', $script:activeEdition, '-Account', $acc.Uid.Substring(0, 8))
    if (-not $script:cfg.mergeOnSwitch) { $psArgs += '-NoMerge' }
    $name = Get-DisplayName $acc
    Start-Action ('正在切换到 ' + $name + '…') $psArgs
}

# ———————————————————— 定时器：等待子进程结束 ————————————————————
$script:watch = New-Object System.Windows.Forms.Timer
$script:watch.Interval = 600
$script:watch.Add_Tick({
    if (-not $script:proc) { $script:watch.Stop(); return }
    if (-not $script:proc.HasExited) { return }
    $code = $script:proc.ExitCode
    $script:watch.Stop()
    $script:proc.Dispose()
    $script:proc = $null
    Set-Busy $false
    Refresh-All
    if ($code -eq 0) { Set-Status '完成' $cGreen } else { Set-Status '操作没有正常完成，点「日志」看详情' $cDanger }
})

# ———————————————————— 交互：按钮 ————————————————————
$btnMergeToggle.Add_Click({
    if ($script:busy) { return }
    $script:cfg.mergeOnSwitch = -not $script:cfg.mergeOnSwitch
    Save-Config
    Update-MergeToggle
})

$btnRefresh.Add_Click({ if (-not $script:busy) { Refresh-All } })

$btnLog.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "运行日志 - $logFile"
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 620, 420
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.BackColor = $cBg
    $dlg.ForeColor = $cText
    $box = New-Object System.Windows.Forms.TextBox
    $box.Multiline = $true
    $box.ReadOnly = $true
    $box.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
    $box.WordWrap = $false
    $box.Font = New-Object System.Drawing.Font -ArgumentList 'Consolas', 9
    $box.Location = New-Object System.Drawing.Point -ArgumentList 12, 12
    $box.Size = New-Object System.Drawing.Size -ArgumentList 596, 360
    $box.BackColor = $cCard
    $box.ForeColor = $cText
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    if (Test-Path $logFile) {
        $lines = Get-Content $logFile -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($lines.Count -gt 300) { $lines = $lines[($lines.Count - 300)..($lines.Count - 1)] }
        $box.Text = ($lines -join "`r`n")
    } else {
        $box.Text = '（暂无日志）'
    }
    $box.SelectionStart = $box.Text.Length
    $dlg.Controls.Add($box)
    $close = New-FlatButton '关闭' 522 380 86 30 $false
    $close.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($close)
    $dlg.AcceptButton = $close
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
})

$btnMergeAll.Add_Click({
    if ($script:busy) { return }
    $cur = $script:accounts | Where-Object { $_.IsCurrent -and $_.Edition -eq $script:activeEdition } | Select-Object -First 1
    if (-not $cur) { $cur = $script:accounts | Where-Object { $_.IsCurrent } | Select-Object -First 1 }
    if (-not $cur) { Set-Status '当前没有登录账号，无法合并' $cDanger; return }
    $msg = "把【" + $cur.EditionLabel + "】其他所有账号的聊天记录都合并到「" + (Get-DisplayName $cur) + "」？`r`n`r`n" +
           '只合并同一个版本内的账号，不会跨国内版/国际版搬运。' + "`r`n" +
           '合并后这些对话只出现在当前账号里，其他账号打开就看不到了。' + "`r`n" +
           '聊天正文文件不会删除，合并前也会自动备份数据库。'
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '合并全部聊天记录', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Start-Action ('正在汇总' + $cur.EditionLabel + '所有账号的聊天记录…') @('-Edition', $cur.Edition, '-MergeAll')
})

$btnAdd.Add_Click({
    if ($script:busy) { return }
    $pick = [System.Windows.Forms.MessageBox]::Show(
        "要往哪个版本添加账号？`r`n`r`n是 = 国内版`r`n否 = 国际版`r`n取消 = 不添加",
        '添加账号', 'YesNoCancel', 'Question')
    if ($pick -eq 'Cancel') { return }
    $edition = if ($pick -eq 'Yes') { 'cn' } else { 'ai' }
    $label = Get-WbEditionLabel $edition
    $msg = '接下来会退出【' + $label + '】当前登录态并打开该版本登录页，登录完成后新账号会自动加入列表。' + "`r`n`r`n" +
           '只影响' + $label + '，另一个版本保持原样；当前账号的登录态会先备份，中途关掉客户端会恢复原账号。'
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '添加' + $label + '账号', 'OKCancel', 'Information')
    if ($r -ne 'OK') { return }
    Start-Action ('等待登录' + $label + '新账号（最多 180 秒）…') @('-Edition', $edition, '-AddAccount')
})

$btnCheckin.Add_Click({
    if ($script:busy) { return }
    if ($script:accounts.Count -eq 0) { Set-Status '没有可签到的账号' $cDanger; return }
    # 按住 Shift 只读刷新：不领积分，只查余额和到期日
    $readOnly = (([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) -ne 0)
    if ($readOnly) {
        Start-Action '正在刷新积分…' @('-RefreshAll')
        return
    }
    $msg = '接下来会替国内版和国际版的每个账号各领一次今天的签到积分。' + "`r`n`r`n" +
           '直连模式：不切号、不重启客户端，也不会打断正在进行的对话；通常几秒完成。' + "`r`n" +
           '当天已领过的账号会自动跳过（幂等）。' + "`r`n" +
           '国际版如果当前没有开启签到活动，只会刷新余额，不会领取。'
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '签到所有账号', 'OKCancel', 'Information')
    if ($r -ne 'OK') { return }
    Start-Action '正在逐个账号签到…' @('-CheckinAll')
})

# ———————————————————— 启动 ————————————————————
Load-Config
Update-MergeToggle

$form.Add_Shown({
    Refresh-All
    if ($CapturePath) {
        # 自绘控件用 DrawToBitmap 抓一张，用于检查排版
        try {
            $bmp = New-Object System.Drawing.Bitmap -ArgumentList $form.Width, $form.Height
            $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle -ArgumentList 0, 0, $form.Width, $form.Height))
            $bmp.Save($CapturePath, [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        } catch { Set-Content -Path $selfTestLog -Value ('capture failed: ' + $_.Exception.Message) -Encoding UTF8 }
    }
    if ($SelfTest) {
        try {
            $info = 'accounts=' + $script:accounts.Count + '; status=' + $status.Text
            Set-Content -Path $selfTestLog -Value $info -Encoding UTF8
        } catch { }
        $script:closeTimer = New-Object System.Windows.Forms.Timer
        $script:closeTimer.Interval = 1500
        $script:closeTimer.Add_Tick({ $script:closeTimer.Stop(); $form.Close() })
        $script:closeTimer.Start()
    }
})

$form.Add_FormClosed({
    if ($script:proc -and -not $script:proc.HasExited) {
        # 切换流程还在跑：不能杀，让它继续，只是界面关了
    }
})

[void]$form.ShowDialog()
