#requires -Version 5.1
<#
WorkBuddy 本地账号一键切换 / 登录 / 会话合并（国内版 + 国际版）

用法：
  .\switch-workbuddy.ps1 -List
  .\switch-workbuddy.ps1 -Edition cn -Account 1a2b3c4d
  .\switch-workbuddy.ps1 -Edition ai -Account 1a2b3c4d -FromEdition cn
  .\switch-workbuddy.ps1 -Edition cn -Account 1a2b3c4d -NoMerge
  .\switch-workbuddy.ps1 -Edition ai -MergeAll
  .\switch-workbuddy.ps1 -Edition cn -AddAccount
  .\switch-workbuddy.ps1 -CheckinAll
  .\switch-workbuddy.ps1 -RefreshAll

切换时会判断四种情况：
  国内版 -> 国内版：原逻辑，只停国内版，合并国内版数据库。
  国际版 -> 国际版：原逻辑，只停国际版，合并国际版数据库。
  国内版 -> 国际版：只停国际版；按需把国内版当前账号的会话跨库导入国际版。
  国际版 -> 国内版：只停国内版；按需把国际版当前账号的会话跨库导入国内版。
#>
param(
    [string]$Account,
    [ValidateSet('cn', 'ai')][string]$Edition,
    [ValidateSet('cn', 'ai')][string]$FromEdition,
    [switch]$List,
    [switch]$NoMerge,
    [switch]$MergeAll,
    [switch]$AddAccount,
    [switch]$CheckinAll,
    [switch]$RefreshAll
)

. (Join-Path $PSScriptRoot 'workbuddy-editions.ps1')

$authDir    = Get-WbAuthDir
$storeDir   = Join-Path $env:LOCALAPPDATA 'WorkBuddySwitch'
$stateFile  = Join-Path $storeDir 'switching.lock'
$logFile    = Join-Path $storeDir 'switch.log'
$configFile = Join-Path $storeDir 'accounts.json'
$pyScript   = Join-Path $PSScriptRoot 'migrate-sessions.py'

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
    if ($r.ExitCode -ne 0) { Write-SwitchLog ('警告: 对话合并失败（退出码 ' + $r.ExitCode + '）'); return $false }
    return $true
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

function Get-CurrentUid([string]$edition) {
    $main = Get-WbMainFile $edition
    if ($main -and (Test-Path $main)) {
        $info = Get-AccountInfo $main
        if ($info) { return $info.Uid }
    }
    return $null
}

# ——账号备注名：登录器里改的名字，切换提示和 -List 都用它——
function Get-AccountLabels {
    $map = @{}
    if (Test-Path $configFile) {
        try {
            $j = Get-Content $configFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
            if ($j.accounts) {
                foreach ($p in $j.accounts.PSObject.Properties) {
                    if ($p.Value -and $p.Value.label) { $map[$p.Name] = [string]$p.Value.label }
                }
            }
        } catch { }
    }
    return $map
}

function Get-LabelFor([string]$edition, [string]$uid) {
    $k = Get-WbAccountKey $edition $uid
    if ($script:labels -and $script:labels.ContainsKey($k)) { return $script:labels[$k] }
    # 兼容旧版 accounts.json（没有版本前缀，默认国内版）
    if ($edition -eq 'cn' -and $script:labels -and $script:labels.ContainsKey($uid)) {
        return $script:labels[$uid]
    }
    return $null
}

function Get-DisplayName([string]$edition, [string]$uid) {
    $label = Get-LabelFor $edition $uid
    if ($label) { return $label }
    $k = Get-WbAccountKey $edition $uid
    $n = if ($script:order.ContainsKey($k)) { $script:order[$k] } else { 0 }
    return ('{0}账号{1}' -f (Get-WbEditionLabel $edition), $n)
}

function Get-KnownAccounts([string]$edition) {
    $known = @{}
    $main = Get-WbMainFile $edition

    # 先把「当前登录账号」落一份快照（首次使用或刚在客户端里换号时可能还没有）。
    # 主登录态文件随时会被切换覆盖，不能把它当成某个账号的备份，
    # 否则切到别的号再切回来时会把别人的登录态写进这个账号的快照（账号从列表里消失）。
    if ($main -and (Test-Path $main)) {
        $curInfo = Get-AccountInfo $main
        if ($curInfo -and $curInfo.Uid) {
            $curSnap = Get-WbSnapshotPath $edition $curInfo.Uid
            if ($curSnap) {
                $needCopy = $true
                if (Test-Path $curSnap) {
                    $snapInfo = Get-AccountInfo $curSnap
                    if ($snapInfo -and $snapInfo.Uid -eq $curInfo.Uid -and
                        (Get-Item $curSnap).LastWriteTime -ge (Get-Item $main).LastWriteTime) {
                        $needCopy = $false
                    }
                }
                # 快照缺失、内容不是这个账号（被写坏）或主文件更新时才写入
                if ($needCopy) { Copy-Item $main $curSnap -Force -ErrorAction SilentlyContinue }
            }
        }
    }

    # 可切换账号只认快照文件
    $pattern = Get-WbSnapshotPattern $edition
    $candidates = @(Get-ChildItem $storeDir -Filter $pattern -ErrorAction SilentlyContinue |
        ForEach-Object { $_.FullName })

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

function Stop-EditionProcess([string]$edition) {
    $procs = @(Get-WbEditionProcesses $edition)
    if ($procs.Count -eq 0) { return $true }
    Set-SwitchTip ('正在关闭' + (Get-WbEditionLabel $edition) + '…')
    foreach ($p in $procs) {
        try { if ($p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow() } } catch { }
    }
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-WbEditionRunning $edition)) { return $true }
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.Application]::DoEvents()
    }
    foreach ($p in @(Get-WbEditionProcesses $edition)) {
        try { $p | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
    }
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-WbEditionRunning $edition)) { return $true }
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

function Start-EditionAndWait([string]$edition) {
    $exe = Get-WbEditionExe $edition
    if (-not $exe) {
        Write-SwitchLog ('错误: 未找到 ' + (Get-WbEditionLabel $edition) + ' 客户端')
        return $false
    }
    Start-Process $exe
    Set-SwitchTip ('正在启动' + (Get-WbEditionLabel $edition) + '…')
    # 客户端冷启动本身要几秒到十几秒，这里等窗口出现就返回，不再空耗 45 秒
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        $ui = @(Get-WbEditionProcesses $edition) |
            Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($ui) { return $true }
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

function Activate-Edition([string]$edition, [string]$name) {
    $procs = @(Get-WbEditionProcesses $edition)
    $ui = $procs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($ui) {
        $activated = $false
        try { $activated = [bool](New-Object -ComObject WScript.Shell).AppActivate($ui.Id) } catch { }
        if ($activated) {
            Set-SwitchTip ('已把 ' + (Get-WbEditionLabel $edition) + ' 切到最前')
            Wait-WithTip 1
            Close-SwitchTip
            Write-SwitchLog ('激活窗口: ' + $name)
        } else {
            Show-BusyTip ('客户端已在运行，点任务栏图标可唤出') 2500
            Write-SwitchLog '激活窗口失败（系统限制前台切换），已提示用户点任务栏图标'
        }
        return 0
    }
    if ($procs.Count -gt 0) {
        Set-SwitchTip ('正在启动' + (Get-WbEditionLabel $edition) + '…')
        foreach ($p in $procs) {
            try { $p | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
        }
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
            if (-not (Test-WbEditionRunning $edition)) { break }
            Start-Sleep -Milliseconds 400
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    try {
        $ok = Start-EditionAndWait $edition
        if ($ok) {
            Set-SwitchTip ('已启动' + (Get-WbEditionLabel $edition))
            Wait-WithTip 1
        } else {
            Write-SwitchLog ('错误: 启动 ' + (Get-WbEditionLabel $edition) + ' 失败或超时')
            Show-BusyTip ('启动' + (Get-WbEditionLabel $edition) + '失败，请检查安装路径') 3000
        }
    } finally {
        Close-SwitchTip
    }
    return $(if ($ok) { 0 } else { 1 })
}

function Save-CurrentSnapshot([string]$edition, [string]$uid) {
    $main = Get-WbMainFile $edition
    if (-not $uid -or -not $main -or -not (Test-Path $main)) { return }
    # 主文件里已经是别的账号时不要拿它覆盖这个账号的快照
    $info = Get-AccountInfo $main
    if (-not $info -or $info.Uid -ne $uid) { return }
    $snap = Get-WbSnapshotPath $edition $uid
    if ($snap) { Copy-Item $main $snap -Force -ErrorAction SilentlyContinue }
}

# ————————————————————————————————————————————————
# 动作 1：切换账号
# ————————————————————————————————————————————————
function Invoke-Switch([string]$edition, [string]$accountPrefix, [string]$fromEdition) {
    $known = $knownByEdition[$edition]
    $target = $known.Keys | Where-Object { $_ -like "$accountPrefix*" } | Select-Object -First 1
    if (-not $target) {
        Write-SwitchLog ('错误: 未找到账号 ' + $accountPrefix)
        Show-BusyTip ("未找到账号: $accountPrefix") 2500
        return 1
    }
    $targetName = Get-DisplayName $edition $target
    $current = Get-CurrentUid $edition

    if (-not $fromEdition -or -not (Get-WbEdition $fromEdition)) {
        $fromEdition = Get-WbActiveEdition
    }
    $cross = ($fromEdition -ne $edition)
    $merge = (-not $NoMerge)
    $sourceCurrent = Get-CurrentUid $fromEdition

    # 目标版本当前已经是这个账号
    if ($current -eq $target) {
        # 同版本、或关闭了合并、或源版本没有登录账号：只保留目标版本窗口
        if (-not $cross -or -not $merge -or -not $sourceCurrent) {
            foreach ($ed in (Get-WbEditionIds)) {
                if ($ed -ne $edition) { [void](Stop-EditionProcess $ed) }
            }
            Set-WbActiveEdition $edition
            return (Activate-Edition $edition $targetName)
        }

        # 跨版本且目标版本已登录同一账号：不换登录态，只把源账号的对话合并过来
        Write-SwitchState 'start'
        Set-SwitchTip '正在合并对话…'
        Write-SwitchLog ('跨版本合并: [' + (Get-WbEditionLabel $fromEdition) + '] ' +
            $sourceCurrent.Substring(0, 8) + ' -> [' + (Get-WbEditionLabel $edition) + '] ' +
            $target.Substring(0, 8) + '（目标版本已登录该账号，不换号）')

        # 两个版本都关闭，保证源数据落盘、目标数据库不被占用
        foreach ($ed in (Get-WbEditionIds)) {
            if (-not (Stop-EditionProcess $ed)) {
                Write-SwitchLog ('警告: ' + (Get-WbEditionLabel $ed) + ' 未能完全退出，对话迁移可能失败')
            }
        }
        Write-SwitchState 'closed'
        Save-CurrentSnapshot $edition $current
        Save-CurrentSnapshot $fromEdition $sourceCurrent

        # 目标版本内部先把其他账号的对话汇总到目标账号，避免只跨版本导入时漏掉本版本的记录
        if (-not (Invoke-Migration @('--all-to', $target, '--edition', $edition))) {
            Write-SwitchLog '警告: 目标版本内部对话汇总失败'
        }

        $ok = Invoke-Migration @(
            '--cross-from', $sourceCurrent,
            '--cross-to', $target,
            '--from-edition', $fromEdition,
            '--to-edition', $edition)
        if (-not $ok) { Write-SwitchLog '警告: 对话合并失败，仅打开客户端窗口' }
        Write-SwitchState 'migrated'

        Set-SwitchTip '正在启动客户端…'
        Set-WbActiveEdition $edition
        Write-SwitchState 'launching'
        $launched = Start-EditionAndWait $edition
        Set-SwitchTip ('已切换到 ' + $targetName)
        if (-not $launched) { Write-SwitchLog '警告: 启动客户端失败或超时' }
        Wait-WithTip 1
        return $(if ($launched) { 0 } else { 1 })
    }

    Write-SwitchState 'start'
    Set-SwitchTip ('正在切换到 ' + $targetName + '…')
    Write-SwitchLog ('切换账号: [' + (Get-WbEditionLabel $fromEdition) + '] ' +
        $(if ($sourceCurrent) { $sourceCurrent.Substring(0, 8) } else { '无' }) + ' -> [' +
        (Get-WbEditionLabel $edition) + '] ' + $target.Substring(0, 8) +
        '，' + $(if ($merge) { '合并会话' } else { '不合并会话' }) +
        $(if ($cross) { '（跨版本）' } else { '' }))

    # 管理中心只保持一个客户端窗口：切换时两个版本都先关掉，只启动目标版本。
    # 源版本也关闭，能确保会话数据落盘，跨版本导入不会撞上被占用的数据库。
    foreach ($ed in (Get-WbEditionIds)) {
        if (-not (Stop-EditionProcess $ed)) {
            Write-SwitchLog ('警告: ' + (Get-WbEditionLabel $ed) + ' 未能完全退出，对话迁移可能失败')
        }
    }
    Write-SwitchState 'closed'

    Save-CurrentSnapshot $edition $current
    if ($cross -and $sourceCurrent) { Save-CurrentSnapshot $fromEdition $sourceCurrent }

    if ($merge -and ($current -or $sourceCurrent)) {
        Set-SwitchTip '正在合并对话…'
        $ok = $true
        # 1) 先把目标版本自己的当前账号合并给目标账号，
        #    否则跨版本导入会因为会话 id 已存在而全部跳过，目标账号一条也看不到
        if ($current -and $current -ne $target) {
            if (-not (Invoke-Migration @('--from', $current, '--to', $target, '--edition', $edition))) {
                $ok = $false
            }
        }
        # 2) 跨版本时再把另一版本当前账号的对话导入目标账号
        if ($cross -and $sourceCurrent -and $sourceCurrent -ne $target) {
            if (-not (Invoke-Migration @(
                '--cross-from', $sourceCurrent,
                '--cross-to', $target,
                '--from-edition', $fromEdition,
                '--to-edition', $edition))) {
                $ok = $false
            }
        }
        if (-not $ok) { Write-SwitchLog '警告: 对话合并未全部成功，请查看上面日志' }
        [System.Windows.Forms.Application]::DoEvents()
        Write-SwitchState 'migrated'
    }

    Set-SwitchTip '正在切换登录态…'
    $main = Get-WbMainFile $edition
    $srcPath = $known[$target]
    $srcInfo = if ($srcPath -and (Test-Path $srcPath)) { Get-AccountInfo $srcPath } else { $null }
    if (-not $srcInfo -or $srcInfo.Uid -ne $target) {
        Write-SwitchLog ('错误: 账号快照内容不匹配，无法切换到 ' + $target.Substring(0, 8))
        Show-BusyTip '该账号的本地登录态已损坏，请用「添加账号」重新登录一次' 3000
        return 1
    }
    $tmp = Join-Path $authDir ((Split-Path -Leaf $main) + '.tmp-' + [guid]::NewGuid().ToString('N'))
    Copy-Item $srcPath $tmp -Force
    Move-Item $tmp $main -Force
    Remove-Item ($main + '.logged-out') -Force -ErrorAction SilentlyContinue
    Copy-Item $main $known[$target] -Force -ErrorAction SilentlyContinue
    Write-SwitchState 'auth'

    Write-SwitchLog ('登录态已切换，启动' + (Get-WbEditionLabel $edition))
    Write-SwitchState 'launching'
    Set-WbActiveEdition $edition
    $ok = Start-EditionAndWait $edition
    Set-SwitchTip ('已切换到 ' + $targetName)
    if (-not $ok) { Write-SwitchLog '警告: 等待客户端窗口超时' }
    Wait-WithTip 1
    return 0
}

# ————————————————————————————————————————————————
# 动作 2：把当前版本所有账号的会话汇总到当前账号（不切换登录态）
# ————————————————————————————————————————————————
function Invoke-MergeAll([string]$edition) {
    $current = Get-CurrentUid $edition
    if (-not $current) {
        Show-BusyTip ('当前没有登录' + (Get-WbEditionLabel $edition) + '账号') 2500
        return 1
    }
    Write-SwitchState 'start'
    $name = Get-DisplayName $edition $current
    $wasRunning = Test-WbEditionRunning $edition
    Write-SwitchLog ('合并全部会话 -> [' + (Get-WbEditionLabel $edition) + '] ' + $current.Substring(0, 8))
    if (-not (Stop-EditionProcess $edition)) { Write-SwitchLog '警告: 客户端未能完全退出' }
    Write-SwitchState 'closed'
    Save-CurrentSnapshot $edition $current

    Set-SwitchTip ('正在汇总' + (Get-WbEditionLabel $edition) + '所有账号的对话…')
    $ok = Invoke-Migration @('--all-to', $current, '--edition', $edition)
    Write-SwitchState 'migrated'
    if ($ok) { Set-SwitchTip ('已把' + (Get-WbEditionLabel $edition) + '所有账号的对话合并到 ' + $name) }
    else { Set-SwitchTip '合并失败，请查看日志' }

    Write-SwitchState 'launching'
    if ($wasRunning) { [void](Start-EditionAndWait $edition) }
    Wait-WithTip $(if ($ok) { 1 } else { 2 })
    return $(if ($ok) { 0 } else { 1 })
}

# ————————————————————————————————————————————————
# 动作 3：添加账号 —— 备份并清空该版本登录态，让客户端停在登录页
# ————————————————————————————————————————————————
function Invoke-AddAccount([string]$edition) {
    $main = Get-WbMainFile $edition
    $label = Get-WbEditionLabel $edition
    Write-SwitchState 'start'
    Write-SwitchLog ('添加账号 [' + $label + ']: 备份当前登录态并进入登录页')
    if (-not (Stop-EditionProcess $edition)) { Write-SwitchLog '警告: 客户端未能完全退出' }
    Write-SwitchState 'closed'
    Save-CurrentSnapshot $edition (Get-CurrentUid $edition)

    $backup = Join-Path $storeDir ('prelogin-' + $edition + '-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.info')
    if (Test-Path $main) {
        Copy-Item $main $backup -Force -ErrorAction SilentlyContinue
        Remove-Item $main -Force -ErrorAction SilentlyContinue
    }
    Write-SwitchState 'auth'

    Set-SwitchTip ('正在打开' + $label + '登录页…')
    [void](Start-EditionAndWait $edition)
    Close-SwitchTip

    Write-SwitchLog ('等待用户登录新账号（' + $label + '，最多 180 秒）')
    $deadline = (Get-Date).AddSeconds(180)
    $detected = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (Test-Path $main) {
            $info = Get-AccountInfo $main
            if ($info) { $detected = $info.Uid; break }
        }
        if (-not (Test-WbEditionRunning $edition)) { break }
    }

    if (-not $detected) {
        $alive = Test-WbEditionRunning $edition
        if (-not $alive) {
            if (Test-Path $backup) {
                Copy-Item $backup $main -Force -ErrorAction SilentlyContinue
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

    $snap = Get-WbSnapshotPath $edition $detected
    if ($snap) { Copy-Item $main $snap -Force -ErrorAction SilentlyContinue }
    $known = Get-KnownAccounts $edition
    Set-WbActiveEdition $edition

    if ($known.ContainsKey($detected)) {
        Write-SwitchLog ('登录的是已有账号: ' + $detected)
        Show-BusyTip ('已重新登录 ' + (Get-DisplayName $edition $detected)) 2500
    } else {
        Write-SwitchLog ('新账号已登记 [' + $label + ']: ' + $detected)
        Show-BusyTip '新账号已添加，可在账号中心里改名' 3000
    }
    Write-SwitchState 'launching'
    return 0
}

# ————————————————————————————————————————————————
# 动作 4：批量刷新 / 签到
#   首选直连模式，不切号不重启；wbcheckin.py 会同时扫描国内版和国际版。
# ————————————————————————————————————————————————
$checkinFile = Join-Path $storeDir 'checkin.json'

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

function Save-DirectAccounts($result) {
    $cache = Read-CheckinCache
    $ok = 0
    $fail = 0
    foreach ($a in $result.accounts) {
        if (-not $a.uid) { continue }
        $ed = if ($a.edition) { [string]$a.edition } else { 'cn' }
        $key = Get-WbAccountKey $ed $a.uid
        if ($ed -eq 'cn') { $cache.Remove($a.uid) }
        if ($a.ok) {
            $ok++
            $cache[$key] = [pscustomobject]@{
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
            $cache[$key] = [pscustomobject]@{
                fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                error      = $(if ($a.error) { $a.error } else { '读取失败' })
            }
        }
    }
    Save-CheckinCache $cache
    return @{ ok = $ok; fail = $fail }
}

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

function Read-CheckinCache {
    $map = @{}
    if (-not (Test-Path $checkinFile)) { return $map }
    try {
        $j = Get-Content $checkinFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $map[$p.Name] = $p.Value }
    } catch { }
    return $map
}

function Save-CheckinCache($map) {
    try {
        $map | ConvertTo-Json -Depth 5 | Set-Content -Path $checkinFile -Encoding UTF8
    } catch { }
}

function Set-LoginState([string]$edition, [string]$uid) {
    $known = $knownByEdition[$edition]
    if (-not $known -or -not $known.ContainsKey($uid)) { return $false }
    $src = $known[$uid]
    if (-not $src -or -not (Test-Path $src)) { return $false }
    # 快照内容必须真的属于目标账号，否则会把别的账号的登录态写进去
    $srcInfo = Get-AccountInfo $src
    if (-not $srcInfo -or $srcInfo.Uid -ne $uid) {
        Write-SwitchLog ('错误: 账号快照内容不匹配，拒绝写入 ' + $uid.Substring(0, 8))
        return $false
    }
    $main = Get-WbMainFile $edition
    try {
        $tmp = Join-Path $authDir ((Split-Path -Leaf $main) + '.tmp-' + [guid]::NewGuid().ToString('N'))
        Copy-Item $src $tmp -Force -ErrorAction Stop
        Move-Item $tmp $main -Force -ErrorAction Stop
        Remove-Item ($main + '.logged-out') -Force -ErrorAction SilentlyContinue
        $snap = Get-WbSnapshotPath $edition $uid
        if ($snap) { Copy-Item $main $snap -Force -ErrorAction SilentlyContinue }
        return $true
    } catch {
        Write-SwitchLog ('错误: 写入登录态失败 ' + $_.Exception.Message)
        return $false
    }
}

function Invoke-CheckinOnce([string]$python, [string]$script, [string]$edition,
    [string]$uid, [int]$timeoutSec = 90, [switch]$NoClaim) {
    $env:PYTHONIOENCODING = 'utf-8'
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--edition', $edition, '--status', '--json')).Output.Trim()
            if ($txt) {
                $j = $txt | ConvertFrom-Json
                if ($j.ok) { $ready = $true; break }
            }
        } catch { }
        Start-Sleep -Milliseconds 1500
        [System.Windows.Forms.Application]::DoEvents()
    }
    if (-not $ready) { return $null }

    $main = Get-WbMainFile $edition
    if ($uid) {
        $live = $null
        if (Test-Path $main) {
            $info = Get-AccountInfo $main
            if ($info) { $live = $info.Uid }
        }
        if ($live -and $live -ne $uid) {
            Write-SwitchLog ('警告: 客户端实际登录的是 ' + $live + '，跳过 ' + $uid)
            return $null
        }
    }

    if ($NoClaim) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--edition', $edition, '--status', '--json')).Output.Trim()
            if ($txt) {
                $j = $txt | ConvertFrom-Json
                if ($j.ok) { return $j }
            }
        } catch { }
        return $null
    }

    for ($i = 0; $i -lt 3; $i++) {
        try {
            $txt = (Invoke-Hidden $python @($script, '--edition', $edition, '--claim', '--json')).Output.Trim()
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

function Invoke-CheckinAllBySwitch([switch]$NoClaim) {
    $verb = if ($NoClaim) { '刷新' } else { '签到' }
    $py = Find-Python
    if (-not $py) { Show-BusyTip ($verb + '需要 Python 3，请先安装后再试') 3500; return 1 }
    $checkinPy = Join-Path $PSScriptRoot 'wbcheckin.py'
    if (-not (Test-Path $checkinPy)) { Show-BusyTip '找不到 wbcheckin.py' 3000; return 1 }

    $items = @()
    foreach ($ed in (Get-WbEditionIds)) {
        foreach ($uid in @($knownByEdition[$ed].Keys | Sort-Object)) {
            $items += [pscustomobject]@{ Edition = $ed; Uid = $uid }
        }
    }
    if ($items.Count -eq 0) { Show-BusyTip '没有可处理的账号' 2500; return 1 }

    $cache = Read-CheckinCache
    $orig = @{}
    foreach ($ed in (Get-WbEditionIds)) { $orig[$ed] = Get-CurrentUid $ed }
    $okCount = 0
    $failCount = 0
    $n = 0
    Write-SwitchLog ('开始逐个' + $verb + '，共 ' + $items.Count + ' 个账号')

    foreach ($it in $items) {
        $n++
        $ed = $it.Edition
        $uid = $it.Uid
        $name = Get-DisplayName $ed $uid
        Set-SwitchTip ('正在' + $verb + ' ' + $n + '/' + $items.Count + '：' + $name)

        if ($uid -ne (Get-CurrentUid $ed)) {
            if (-not (Stop-EditionProcess $ed)) { Write-SwitchLog '警告: 客户端未能完全退出' }
            Save-CurrentSnapshot $ed (Get-CurrentUid $ed)
            if (-not (Set-LoginState $ed $uid)) { $failCount++; continue }
            Write-SwitchLog ($verb + ': [' + (Get-WbEditionLabel $ed) + '] 切换到 ' + $name)
            [void](Start-EditionAndWait $ed)
        } elseif (-not (Test-WbEditionRunning $ed)) {
            [void](Start-EditionAndWait $ed)
        }

        $j = Invoke-CheckinOnce $py $checkinPy $ed $uid -NoClaim:$NoClaim
        $main = Get-WbMainFile $ed
        if ($j) {
            $live = $null
            if (Test-Path $main) {
                $info = Get-AccountInfo $main
                if ($info) { $live = $info.Uid }
            }
            if ($live -and $live -ne $uid) {
                $failCount++
                $cache[(Get-WbAccountKey $ed $uid)] = [pscustomobject]@{
                    fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    error      = '客户端登录的是另一个账号，本次结果已丢弃'
                }
                Write-SwitchLog ($verb + '跳过: ' + $name + '，实际登录的是 ' + $live)
                Save-CheckinCache $cache
                continue
            }
            $okCount++
            $cache[(Get-WbAccountKey $ed $uid)] = [pscustomobject]@{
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
            $cache[(Get-WbAccountKey $ed $uid)] = [pscustomobject]@{
                fetched_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                error      = '取不到登录态（客户端没起来或已退出登录）'
            }
            Write-SwitchLog ($verb + '失败: ' + $name)
        }
        Save-CheckinCache $cache
    }

    # 每个版本都回到原来的账号，别把用户留在最后一个账号上
    foreach ($ed in (Get-WbEditionIds)) {
        $o = $orig[$ed]
        if ($o -and $o -ne (Get-CurrentUid $ed)) {
            Set-SwitchTip ('正在切回' + (Get-WbEditionLabel $ed) + '原账号…')
            [void](Stop-EditionProcess $ed)
            Save-CurrentSnapshot $ed (Get-CurrentUid $ed)
            if (-not (Set-LoginState $ed $o)) {
                Write-SwitchLog ('警告: 切回原账号失败 ' + $o.Substring(0, 8))
            }
            [void](Start-EditionAndWait $ed)
        }
    }

    $msg = $verb + '完成：成功 ' + $okCount
    if ($failCount -gt 0) { $msg += '，失败 ' + $failCount }
    Write-SwitchLog $msg
    Show-BusyTip $msg 3000
    return $(if ($failCount -eq 0) { 0 } else { 1 })
}

# ————————————————————————————————————————————————
# 初始化账号表 / 版本判断
# ————————————————————————————————————————————————
$knownByEdition = @{}
foreach ($ed in (Get-WbEditionIds)) { $knownByEdition[$ed] = Get-KnownAccounts $ed }
$script:labels = Get-AccountLabels

# 编号按 (版本, uid) 升序，保证两版互不干扰
$script:order = @{}
$i = 0
foreach ($ed in (Get-WbEditionIds)) {
    foreach ($uid in ($knownByEdition[$ed].Keys | Sort-Object)) {
        $i++
        $script:order[(Get-WbAccountKey $ed $uid)] = $i
    }
}

$targetEdition = $Edition
if (-not $targetEdition) {
    if ($Account) {
        $hits = @()
        foreach ($ed in (Get-WbEditionIds)) {
            if ($knownByEdition[$ed].Keys | Where-Object { $_ -like "$Account*" }) { $hits += $ed }
        }
        if ($hits.Count -eq 1) { $targetEdition = $hits[0] }
        elseif ($hits.Count -gt 1) {
            '账号前缀在两个版本都存在，请加 -Edition cn|ai'
            return
        }
    }
    if (-not $targetEdition) { $targetEdition = Get-WbActiveEdition }
}
if (-not (Get-WbEdition $targetEdition)) { $targetEdition = 'cn' }

if (-not $FromEdition) { $FromEdition = Get-WbActiveEdition }
if (-not (Get-WbEdition $FromEdition)) { $FromEdition = $targetEdition }

$known = $knownByEdition[$targetEdition]
$current = Get-CurrentUid $targetEdition

if ($List -or (-not $Account -and -not $MergeAll -and -not $AddAccount -and -not $CheckinAll -and -not $RefreshAll)) {
    foreach ($ed in (Get-WbEditionIds)) {
        $cur = Get-CurrentUid $ed
        ('【' + (Get-WbEditionLabel $ed) + '】当前账号: ' + $(if ($cur) { $cur } else { '未登录' }))
        foreach ($uid in ($knownByEdition[$ed].Keys | Sort-Object)) {
            $stamp = (Get-Item $knownByEdition[$ed][$uid]).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            $mark = if ($uid -eq $cur) { ' *当前*' } else { '' }
            $k = Get-WbAccountKey $ed $uid
            ('[{0}] {1}  {2}  (缓存更新: {3}){4}' -f $script:order[$k], $uid, (Get-DisplayName $ed $uid), $stamp, $mark)
        }
    }
    if (-not $List) { '用法: switch-workbuddy.ps1 -Edition cn|ai -Account <uid前缀> [-NoMerge] | -MergeAll | -AddAccount' }
    return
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
        $exitCode = Invoke-AddAccount $targetEdition
    } elseif ($CheckinAll) {
        $exitCode = Invoke-CheckinAll
    } elseif ($RefreshAll) {
        $exitCode = Invoke-CheckinAll -NoClaim
    } elseif ($MergeAll) {
        $exitCode = Invoke-MergeAll $targetEdition
    } else {
        $exitCode = Invoke-Switch $targetEdition $Account $FromEdition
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
