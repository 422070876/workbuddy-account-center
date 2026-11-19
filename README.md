# WorkBuddy 双账号一键切换（含对话迁移）

Windows 桌面版 WorkBuddy 的登录态保存在一个全局唯一的文件里，无法同时登录两个账号。本工具通过切换这个登录态文件实现「一键换账号」，并在切换时**把当前账号的全部对话迁移到目标账号**，切换完成后对话直接出现在新账号的会话列表里。

- 桌面双击图标即切换，无需扫码或重新登录
- 切换前自动备份数据库，失败可回滚
- 切换中显示置顶提示窗，不会「点了没反应」
- 防重复点击：切换进行中再次点击只提示，不会重复执行
- 卡死自愈：超过 60 秒没有进展会自动强杀上一次切换进程并接手

---

## 目录结构

```
switch-workbuddy.ps1    主脚本：账号切换 + 对话迁移调度
migrate-sessions.py     迁移脚本：修改 workbuddy.db 中的会话归属
install-shortcuts.ps1   为每个已缓存账号生成桌面快捷方式
README.md               本文件
```

---

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1（系统自带） |
| Python | 3.x，默认路径 `C:\python\anaconda3\python.exe`，找不到时会回退到 PATH 里的 `python.exe` |
| WorkBuddy | 桌面版，默认安装路径 `C:\Program Files\WorkBuddy\WorkBuddy.exe` |

如果 WorkBuddy 或 Python 装在别的位置，修改 `switch-workbuddy.ps1` 顶部的 `$exe` 和脚本中 `$py` 的探测路径即可。

---

## 快速开始

### 1. 先让 WorkBuddy 记住两个账号

在 WorkBuddy 里正常登录账号 A，退出登录，再登录账号 B。每登录一次，凭据就会被缓存到：

```
%LOCALAPPDATA%\CodeBuddyExtension\Data\Public\auth\workbuddy-desktop.info
```

之后脚本才能在这两个账号之间切换。

### 2. 确认脚本能识别账号

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\switch-workbuddy.ps1 -List
```

输出示例：

```
当前账号: 1a2b3c4d-0000-4e5f-8a9b-0c1d2e3f4a5b
[1] 7f8e9a0b-1111-4c2d-9e3f-5a6b7c8d9e0f  (缓存更新: 2026-11-19 15:06)
[2] 1a2b3c4d-0000-4e5f-8a9b-0c1d2e3f4a5b  (缓存更新: 2026-11-19 15:07)
```

### 3. 生成桌面图标

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-shortcuts.ps1
```

会在桌面生成 `WorkBuddy 账号1.lnk`、`WorkBuddy 账号2.lnk`，编号按 uid 升序排列。

### 4. 双击图标使用

| 当前账号 | 点击的图标 | 实际行为 |
|---|---|---|
| 账号2 | 账号2 | 只把 WorkBuddy 窗口激活到前台（没有窗口则启动），**不迁移** |
| 账号2 | 账号1 | 关闭 WorkBuddy → 备份数据库 → 把账号2 的全部对话迁到账号1 → 换登录态 → 启动账号1 |
| 未登录 / 无进程 | 任意账号 | 直接换登录态并启动对应账号，对话已在列表里 |

---

## 桌面图标的具体设置

`install-shortcuts.ps1` 生成的快捷方式参数如下，方便手动照做：

```powershell
$shell = New-Object -ComObject WScript.Shell
$lnk   = Join-Path ([Environment]::GetFolderPath('Desktop')) 'WorkBuddy 账号1.lnk'
$sc    = $shell.CreateShortcut($lnk)

$sc.TargetPath       = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$sc.Arguments        = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\你的路径\switch-workbuddy.ps1" -Account 1a2b3c4d'
$sc.WorkingDirectory = 'C:\你的路径'
$sc.WindowStyle      = 7                     # 最小化，避免闪黑框
$sc.IconLocation     = 'C:\Program Files\WorkBuddy\WorkBuddy.exe,0'
$sc.Save()
```

几个关键点：

- **账号编号**：`install-shortcuts.ps1` 按 uid 升序生成 `账号1`、`账号2`，顺序可能和你心里的顺序不同，可以先跑 `-List` 对一下。
- **`-Account` 参数**：只需要 uid 前缀（8 位即可），脚本按前缀匹配。
- **`-WindowStyle Hidden`**：PowerShell 控制台不弹出；切换进度通过独立的置顶小提示窗显示。
- **图标**：直接借用 WorkBuddy 自身的图标（`WorkBuddy.exe,0`）。想换图标时改 `IconLocation` 指向任意 `.ico` 或带图标的 exe。
- **新增账号后**：重新运行 `install-shortcuts.ps1` 会重新生成全部图标，编号可能变化，旧的 `.lnk` 需要手动删掉。
- **快捷方式失效的排查**：任务栏右键 PowerShell 手动执行 `switch-workbuddy.ps1 -Account <前缀>`，看是否有报错。

---

## 对话迁移的原理

WorkBuddy 的对话由两部分组成：

| 内容 | 位置 | 是否与账号相关 |
|---|---|---|
| 会话索引（标题、时间、归属） | `~/.workbuddy/workbuddy.db` 的 `sessions` 表 | 是，`user_id` 字段 |
| 对话正文（消息流） | `~/.workbuddy/projects/<工作区>/<会话ID>.jsonl` | 否，两个账号共用 |

所以迁移**不搬运任何正文文件**，只做三件事：

1. 把 `sessions.user_id` 从源账号改成目标账号；
2. 按目录路径把会话所属的空间映射到目标账号的同名空间；
3. 目标账号没有对应空间时，复制一条空间记录（name、目录路径、排序等），保证对话仍按原空间分组显示。

同时按客户端官方的「安装会话」语义重置几个字段：`unread=0`、`transport='local'`、`project_id=NULL`、`buddy_snapshot_id=NULL`、`buddy_binding_json=NULL`，避免跨账号的绑定残留。

**软删除的会话不迁移**，仍留在源账号。

### 手工执行迁移

```powershell
python .\migrate-sessions.py --from <源uid> --to <目标uid> --dry-run   # 只看会迁多少条
python .\migrate-sessions.py --from <源uid> --to <目标uid>             # 真正执行（会先备份）
```

迁移是幂等的：重复执行时已经没有可迁移的会话，结果是 0 条。

---

## 文件位置

| 文件 | 路径 | 说明 |
|---|---|---|
| 切换日志 | `%LOCALAPPDATA%\WorkBuddySwitch\switch.log` | 每次切换的阶段、迁移条数、错误 |
| 登录态快照 | `%LOCALAPPDATA%\WorkBuddySwitch\account-<uid前8位>.info` | 每个账号一份，**仅本机有效，勿外传** |
| 切换状态 | `%LOCALAPPDATA%\WorkBuddySwitch\switching.lock` | 记录 PID、开始时间、最近进展、阶段 |
| 数据库备份 | `~/.workbuddy/migration-backups\` | 每次迁移前自动备份，保留最近 10 份 |

---

## 防重复点击与卡死处理

切换开始时会抢占命名互斥锁 `Local\WorkBuddyAccountSwitch`，并写入 `switching.lock`：

```json
{"pid":17012,"started":1795072556,"updated":1795072557,"stage":"closed"}
```

- 阶段推进时刷新 `updated`：`start → closed → migrated → auth → launching`
- 切换过程中再次点击：读到 `updated` 距今不超过 60 秒 → 只弹「正在切换账号，请稍候…」，2.5 秒后自动消失
- 超过 60 秒没有任何进展：判定为卡死，强制结束上一次的 PowerShell 进程（会先校验进程名和启动时间，防止 PID 复用误杀），清掉状态文件后由本次点击接手
- 锁的释放放在 `finally` 中；即使进程被强杀，Windows 也会随句柄关闭释放锁，下次点击不会永久卡住

各阶段的时间上限：关闭客户端 28 秒、数据库写入 30 秒、等待主窗口 45 秒，所以正常切换不会被 60 秒阈值误杀。

---

## 常见问题

**双击图标没反应？**
看 `%LOCALAPPDATA%\WorkBuddySwitch\switch.log` 最后几行。常见原因是执行策略拦截或 Python 路径不对，可改为在 PowerShell 里手动执行主脚本查看报错。

**提示「对话迁移失败」，但账号还是切了？**
这是设计行为：迁移失败不会阻塞账号切换，日志里会写明退出码。此时对话仍在源账号，可以修好 Python 后单独执行 `migrate-sessions.py` 补迁。

**迁移后对话没出现？**
1. 确认 WorkBuddy 是重启后的状态（切换流程会重启客户端）；
2. 确认用的是目标账号（右上角看账号名）；
3. 查日志里「已迁移 N 条会话」的数字。

**某个账号需要重新登录？**
token 过期后客户端会要求重新登录，登录后正常使用，下次切走时脚本会自动刷新该账号的快照。

**客户端更新后脚本失效？**
本工具依赖 WorkBuddy 内部的认证文件与数据库结构，大版本更新后可能失效，先看日志是否报「找不到数据库 / 未找到账号」。

**想回到迁移前的状态？**
把 `~/.workbuddy/migration-backups/` 里对应时间点的 `.db` 复制回 `~/.workbuddy/workbuddy.db`（先完全退出 WorkBuddy），会话归属就恢复了。

---

## 卸载

1. 删除桌面上的 `WorkBuddy 账号N.lnk`
2. 删除 `%LOCALAPPDATA%\WorkBuddySwitch` 目录
3. 如需固定某个账号，直接在 WorkBuddy 内正常登录即可

---

## 安全说明

- 登录态快照包含本机加密的凭据，**只在本机使用，不要提交、上传或分享**（本仓库不包含任何 `.info` 文件）。
- 本工具修改的是 WorkBuddy 的本地数据，属于非官方用法，请自行评估风险。
- 使用本工具造成的账号登出、数据异常等情况由使用者自行承担。
