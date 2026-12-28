#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""WorkBuddy 凭据读取：从登录态快照解出 accessToken，直连官方接口。

为什么需要它
------------
5.6 之后客户端把 accessToken / refreshToken 存成加密信封（$wbEncrypted），
磁盘上没有明文。但客户端自身的运行时（Electron 以纯 Node 模式运行）
可以通过内部原生存储拿到「静态密钥」，用它就能解信封。

关键点：这个运行时**不需要打开 GUI、不需要登录态处于当前账号**。
用 `WorkBuddy.exe -e <js>` + ELECTRON_RUN_AS_NODE=1 起一个隐藏进程，
1~2 秒拿完密钥解密就退出，不影响正在运行的客户端。

于是：
  · 所有账号的快照都能各自读，不用切号、不用重启客户端
  · 签到、查积分、查到期的请求变成普通 HTTPS，与 GUI 无关

安全约定
--------
· 明文 token / 密钥只在内存里用，不落盘、不打印、不进日志
· 只读本机自己的登录态文件，不联网传输凭据
"""

import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

import wb_editions

CREATE_NO_WINDOW = 0x08000000

# 让 Electron 以纯 Node 运行；stdio 传 JSON，避免命令行暴露内容
_HELPER_JS = r"""
let chunks = [], size = 0, inputLimit = 262144;
function lp(s) {
  const b = Buffer.from(s, 'utf8'), l = Buffer.alloc(4);
  l.writeUInt32BE(b.length);
  return Buffer.concat([l, b]);
}
function reply(v) {
  process.stdout.write(JSON.stringify(v), () => process.exit(v.ok ? 0 : 1));
}
function openField(value, key) {
  const env = JSON.parse(Buffer.from(value, 'base64').toString('utf8'));
  const aad = Buffer.concat([
    Buffer.from('WB-AAD\0', 'ascii'), Buffer.from([1]),
    lp('WBEV1'), lp('sym-v1'), Buffer.from([0, 0, 0, 1]),
    lp(env.keyId), Buffer.from([2, 0, 0])
  ]);
  const d = require('crypto').createDecipheriv(
    'aes-256-gcm', key, Buffer.from(env.nonce, 'base64'), { authTagLength: 16 });
  d.setAAD(aad);
  d.setAuthTag(Buffer.from(env.authTag || env.tag, 'base64'));
  const pt = Buffer.concat([d.update(Buffer.from(env.ciphertext, 'base64')), d.final()]);
  const text = pt.toString('utf8');
  pt.fill(0);
  return text;
}
process.stdin.on('data', c => {
  size += c.length;
  if (size > inputLimit) reply({ ok: false, reason: 'INVALID_FORMAT' });
  else chunks.push(c);
});
process.stdin.on('error', () => reply({ ok: false, reason: 'HELPER_PROTOCOL' }));
process.stdin.on('end', () => {
  try {
    const req = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (!req || req.version !== 1) return reply({ ok: false, reason: 'HELPER_PROTOCOL' });
    const storage = process._linkedBinding('electron_browser_workbuddy_storage');
    if (typeof storage.loggerGet !== 'function') return reply({ ok: false, reason: 'RUNTIME_UNAVAILABLE' });
    const meta = JSON.parse(storage.loggerGet());
    if (!meta || meta.version !== 1) return reply({ ok: false, reason: 'RUNTIME_UNAVAILABLE' });
    const key = require('crypto').createHash('sha256').update(meta.atRestSecretKey, 'utf8').digest();
    const keyId = require('crypto').createHash('sha256').update(key).digest('hex').slice(0, 16);
    if (req.operation === 'probe') return reply({ ok: true, keyId: keyId, electron: process.versions.electron || 'unknown' });
    const items = [];
    for (const v of (req.values || [])) {
      try { items.push({ ok: true, value: openField(v, key) }); }
      catch (e) { items.push({ ok: false, reason: 'DECRYPT_FAILED' }); }
    }
    reply({ ok: true, keyId: keyId, items: items });
  } catch (e) {
    reply({ ok: false, reason: 'HELPER_PROTOCOL', detail: String(e && e.message || e) });
  }
});
"""


class CredError(RuntimeError):
    pass


# ———————————————————— 定位客户端运行时 ————————————————————

def _version_key(name):
    """"5.12.3" → (5, 12, 3)；非数字段按 0 处理，保证可比较。"""
    parts = []
    for seg in str(name).replace("-", ".").split("."):
        digits = "".join(ch for ch in seg if ch.isdigit())
        parts.append(int(digits) if digits else 0)
    return tuple(parts) or (0,)


def _resolve_real_exe(path):
    """把安装目录里的启动器换成真正的 Electron 二进制。

    5.12 起客户端的布局变成：

        C:\\Program Files\\WorkBuddy\\
        ├─ WorkBuddy.exe                     ← .NET 启动器：先打 activation-log 再拉子进程，
        │                                      并且吃掉 -e 参数，拿它跑纯 Node 一句 JS 都不执行
        └─ versions\\5.12.3\\WorkBuddy-app.exe  ← 真正的 Electron

    所以候选路径命中 `<dir>\\<stem>.exe` 之后，还要看 `<dir>\\versions\\<ver>\\<stem>-app.exe`。
    找不到就原样返回（兼容还没换布局的老版本）。
    """
    if not path:
        return path
    base = os.path.basename(path)
    stem, ext = os.path.splitext(base)
    if ext.lower() != ".exe":
        return path
    root = os.path.dirname(os.path.abspath(path))
    vdir = os.path.join(root, "versions")
    if not os.path.isdir(vdir):
        return path
    target = stem + "-app.exe"
    found = []
    try:
        names = os.listdir(vdir)
    except OSError:
        return path
    for name in names:
        p = os.path.join(vdir, name, target)
        if os.path.isfile(p):
            found.append((_version_key(name), p))
    if not found:
        return path
    found.sort(key=lambda x: x[0], reverse=True)
    return found[0][1]


def find_runtime(edition="cn"):
    """按 环境变量 → 安装目录 → 注册表 的顺序找对应版本的客户端 exe。

    国际版必须用 WorkBuddyAI.exe，国内版必须用 WorkBuddy.exe；
    用错版本会解不开对方的 atRestSecretKey。

    命中启动器时自动换成 versions\\<ver>\\<name>-app.exe（见 _resolve_real_exe）。
    """
    cfg = wb_editions.config(edition)
    if not cfg:
        raise CredError("未知版本: %s" % edition)

    # 环境变量优先级：版本专属 > 通用 WORKBUDDY_EXE
    env_names = []
    if edition == "ai":
        env_names += ["WORKBUDDY_AI_EXE"]
    else:
        env_names += ["WORKBUDDY_CN_EXE"]
    env_names += ["WORKBUDDY_EXE"]
    for name in env_names:
        override = os.environ.get(name, "").strip()
        if override:
            if os.path.isfile(override):
                return _resolve_real_exe(override)
            raise CredError("%s 指向的文件不存在: %s" % (name, override))

    cands = []
    for p in cfg.get("installCandidates") or []:
        cands.append(os.path.expandvars(p))
    for p in cands:
        if os.path.isfile(p):
            return _resolve_real_exe(p)

    if os.name == "nt":
        # 装在非默认位置（如 D:\WorkBuddy）时，从运行中的客户端进程反推安装目录
        exe_names = [n for n in ([cfg.get("exeName")] + list(cfg.get("altExeNames") or [])) if n]
        query_names = sorted(set(
            os.path.splitext(n)[0] for n in (exe_names + list(cfg.get("processNames") or [])) if n))
        if query_names:
            ps = ("Get-Process -Name " + ",".join("'%s'" % n for n in query_names) +
                  " -ErrorAction SilentlyContinue | ForEach-Object { $_.Path }")
            try:
                r = subprocess.run(
                    ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps],
                    capture_output=True, text=True, encoding="utf-8", errors="ignore",
                    timeout=8, creationflags=CREATE_NO_WINDOW)
                for line in (r.stdout or "").splitlines():
                    pp = line.strip().strip('"')
                    if not pp or not os.path.isfile(pp):
                        continue
                    p2 = os.path.dirname(os.path.dirname(os.path.abspath(pp)))
                    if os.path.basename(p2).lower() == "versions":
                        root = os.path.dirname(p2)
                        for n in exe_names:
                            cand = os.path.join(root, n)
                            if os.path.isfile(cand):
                                return _resolve_real_exe(cand)
            except Exception:
                pass
        # 各固定磁盘根目录下的常见安装目录（D:\WorkBuddy\WorkBuddy.exe 等）
        for letter in "CDEFGHIJKLMNOPQRSTUVWXYZ":
            for n in exe_names:
                stem = os.path.splitext(n)[0]
                cand = "%s:\\%s\\%s" % (letter, stem, n)
                if os.path.isfile(cand):
                    return _resolve_real_exe(cand)

    if os.name == "nt":
        try:
            import winreg
            for root in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
                for name in cfg.get("appPaths") or []:
                    key = r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\%s" % name
                    try:
                        with winreg.OpenKey(root, key) as k:
                            v = winreg.QueryValueEx(k, "")[0]
                            if v:
                                p = v.strip('"')
                                if os.path.isfile(p):
                                    return _resolve_real_exe(p)
                    except OSError:
                        continue
        except ImportError:
            pass

    raise CredError("找不到 %s 客户端，可用环境变量 WORKBUDDY_%s_EXE 指定" %
                    (wb_editions.label(edition), edition.upper()))


def _run_helper(exe, payload, timeout=25):
    env = {k: v for k, v in os.environ.items()
           if not k.upper().startswith(("NODE_", "ELECTRON_", "WORKBUDDY_"))}
    env["ELECTRON_RUN_AS_NODE"] = "1"
    try:
        proc = subprocess.Popen([exe, "-e", _HELPER_JS],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=env, shell=False,
                                creationflags=CREATE_NO_WINDOW if os.name == "nt" else 0)
    except OSError as e:
        raise CredError("客户端运行时不支持该调用: %s" % e)
    try:
        out, err = proc.communicate(json.dumps(payload).encode("ascii"), timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        raise CredError("客户端运行时解密超时（%d 秒）" % timeout)
    text = out.decode("utf-8", "replace").strip()
    # 启动器会先往 stdout 打 activation-log（有时还会顶掉 JS 的输出），先剔掉这些行
    text = "\n".join(ln for ln in text.splitlines()
                     if not ln.startswith("activation-log")).strip()
    if not text:
        raise CredError("客户端运行时没有返回结果（%s）" %
                        (err.decode("utf-8", "replace").strip()[:120] or "空输出"))
    try:
        return json.loads(text)
    except ValueError:
        raise CredError("客户端运行时返回了无法解析的内容")


def decrypt_many(values, edition="cn"):
    """一次子进程解多个信封，返回明文列表（失败项为 None）。"""
    values = [v for v in values]
    if not values:
        return []
    exe = find_runtime(edition)
    res = _run_helper(exe, {"version": 1, "operation": "decrypt", "values": values})
    if not res.get("ok"):
        raise CredError("解密失败: %s" % res.get("reason", "未知"))
    out = []
    for it in res.get("items") or []:
        out.append(it.get("value") if it.get("ok") else None)
    while len(out) < len(values):
        out.append(None)
    return out


def probe(edition="cn"):
    exe = find_runtime(edition)
    res = _run_helper(exe, {"version": 1, "operation": "probe"}, timeout=20)
    if not res.get("ok"):
        raise CredError("运行时探针失败: %s" % res.get("reason", "未知"))
    return {"exe": exe, "electron": res.get("electron"), "keyId": res.get("keyId"),
            "edition": edition}


# ———————————————————— 读登录态 ————————————————————

def _field(value):
    """加密信封 → 待解密的 base64 串；明文直接返回。"""
    if isinstance(value, dict) and value.get("envelope"):
        return value["envelope"], True
    if isinstance(value, str) and value:
        return value, False
    return None, False


def read_sessions(paths, edition=None):
    """批量读取登录态文件，返回 [{path, edition, uid, domain, access_token, refresh_token, expires_at}]。

    不传 edition 时按文件名自动判断版本，并按版本分组解密；
    因为国内版和国际版的 atRestSecretKey 只能由各自 exe 解开。
    """
    meta = []
    groups = {}

    for p in paths:
        try:
            with open(p, "r", encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError):
            continue
        auth = data.get("auth") or {}
        acct = data.get("account") or {}
        ed = edition or wb_editions.infer_edition(p) or "cn"
        cfg = wb_editions.config(ed) or {}
        item = {
            "path": p,
            "edition": ed,
            "uid": acct.get("uid") or "",
            "domain": auth.get("domain") or cfg.get("domain") or "www.workbuddy.cn",
            "expires_at": auth.get("expiresAt"),
            "at_slot": None,
            "rt_slot": None,
        }
        group = groups.setdefault(ed, {"values": [], "slots": []})

        at_raw, at_enc = _field(auth.get("accessToken"))
        if not at_raw:
            continue
        if at_enc:
            item["at_slot"] = len(group["values"])
            group["values"].append(at_raw)
            group["slots"].append((item, "access_token", item["at_slot"]))
        else:
            item["access_token"] = at_raw

        rt_raw, rt_enc = _field(auth.get("refreshToken"))
        if rt_raw:
            if rt_enc:
                item["rt_slot"] = len(group["values"])
                group["values"].append(rt_raw)
                group["slots"].append((item, "refresh_token", item["rt_slot"]))
            else:
                item["refresh_token"] = rt_raw

        meta.append(item)

    for ed, group in groups.items():
        if not group["values"]:
            continue
        plain = decrypt_many(group["values"], edition=ed)
        for item, kind, idx in group["slots"]:
            item[kind] = plain[idx]

    return [m for m in meta if m.get("access_token")]


# ———————————————————— HTTP ————————————————————

def api_base(domain):
    d = (domain or "").strip().rstrip("/")
    if not d:
        return "https://copilot.tencent.com"
    if not d.startswith("http"):
        d = "https://" + d
    return d


def _post(base, path, token, body, timeout=25):
    req = urllib.request.Request(
        base + path,
        data=json.dumps(body or {}).encode("utf-8"),
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Authorization": "Bearer " + token,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) WorkBuddy/desktop",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            status = resp.status
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        status = e.code
    except Exception as e:
        raise CredError("网络异常: %s" % e)
    if status in (401, 403):
        raise CredError("登录态已失效（HTTP %s）" % status)
    try:
        data = json.loads(raw)
    except ValueError:
        raise CredError("接口返回非 JSON（HTTP %s）" % status)
    return data


def refresh_tokens(domain, refresh_token):
    """用 refreshToken 换一对新令牌（插件通道，双令牌一起续期）。"""
    base = api_base(domain)
    req = urllib.request.Request(
        base + "/v2/plugin/auth/token/refresh",
        data=b"{}",
        method="POST",
        headers={
            "Content-Type": "application/json",
            "X-Refresh-Token": refresh_token,
            "X-Auth-Refresh-Source": "plugin",
            "X-Domain": base,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) WorkBuddy/desktop",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=25) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        raise CredError("刷新令牌失败（HTTP %s）" % e.code)
    except Exception as e:
        raise CredError("刷新令牌异常: %s" % e)
    if data.get("code") != 0 or not (data.get("data") or {}).get("accessToken"):
        raise CredError("刷新令牌被拒: %s" % (data.get("msg") or data.get("code")))
    d = data["data"]
    return d["accessToken"], d.get("refreshToken") or refresh_token


class DirectHost:
    """与 wbcheckin.Host 同接口：api(path, body) → dict。"""

    def __init__(self, session, with_claim_refresh=True):
        self.uid = session.get("uid")
        self.domain = session.get("domain")
        self.base = api_base(self.domain)
        self.token = session["access_token"]
        self.refresh_token = session.get("refresh_token")
        self.allow_refresh = with_claim_refresh
        self.refreshed = False

    def api(self, path, body=None):
        try:
            return _post(self.base, path, self.token, body)
        except CredError as e:
            msg = str(e)
            if "登录态已失效" not in msg or not self.allow_refresh or self.refreshed or not self.refresh_token:
                raise
            self.token, self.refresh_token = refresh_tokens(self.domain, self.refresh_token)
            self.refreshed = True
            return _post(self.base, path, self.token, body)


# ———————————————————— CLI（自检用） ————————————————————

def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description="WorkBuddy 凭据与接口自检")
    ap.add_argument("--probe", action="store_true", help="检查运行时是否具备解密能力")
    ap.add_argument("--sessions", action="store_true", help="列出本机登录态快照（不含令牌）")
    ap.add_argument("--status", metavar="UID前缀", help="直连查询该账号签到状态")
    ap.add_argument("--edition", choices=wb_editions.ids(), default=None, help="只处理指定版本")
    args = ap.parse_args(argv[1:])

    if args.probe:
        try:
            info = probe(args.edition or "cn")
            print("版本    : %s" % wb_editions.label(info["edition"]))
            print("运行时  : %s" % info["exe"])
            print("Electron: %s" % info["electron"])
            print("密钥指纹: %s（仅前 16 位，不是密钥本身）" % info["keyId"])
            return 0
        except CredError as e:
            print("[失败] %s" % e)
            return 2

    paths = [p for ed, p in wb_editions.iter_auth_files()
             if args.edition is None or ed == args.edition]

    try:
        sessions = read_sessions(paths, edition=args.edition)
    except CredError as e:
        print("[失败] %s" % e)
        return 2

    if args.sessions:
        if not sessions:
            print("没有可读的登录态")
        for s in sessions:
            exp = s.get("expires_at")
            when = time.strftime("%Y-%m-%d %H:%M", time.localtime(exp / 1000.0)) if exp else "未知"
            print("%s  %s  %s  有效期至 %s  %s" % (
                wb_editions.label(s.get("edition")), s["uid"][:8], s["domain"], when,
                "有刷新令牌" if s.get("refresh_token") else "无刷新令牌"))
        return 0

    if args.status:
        want = args.status.lower()
        if args.edition:
            hit = [s for s in sessions if s.get("edition") == args.edition and s["uid"].lower().startswith(want)]
        else:
            hit = [s for s in sessions if s["uid"].lower().startswith(want)]
        if not hit:
            print("找不到该账号的登录态")
            return 2
        if len(hit) > 1 and len({s.get("edition") for s in hit}) > 1:
            print("该前缀在两个版本都存在，请加 --edition cn|ai")
            return 2
        s = hit[0]
        host = DirectHost(s)
        data = (host.api("/v2/billing/meter/checkin-activity-status", {}) or {}).get("data") or {}
        print("版本      : %s" % wb_editions.label(s.get("edition")))
        print("账号      : %s" % s["uid"][:8])
        print("今天已签  : %s" % ("是" if data.get("today_checked_in") else "否"))
        print("连续签到  : %s 天" % data.get("streak_days"))
        return 0

    print(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
