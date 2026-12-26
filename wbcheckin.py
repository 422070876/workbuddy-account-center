#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""WorkBuddy 签到 / 积分查询

两种取数方式：

1) 直连（默认）——解出本机登录态里的 accessToken，直接 HTTPS 调官方接口。
   不需要客户端在运行、不需要切号；多账号可一次全查。
   解密借客户端自带的运行时（隐藏子进程），不打开界面。
2) 宿主 IPC（--ipc）——走 wbipc 命名管道由客户端代发，需客户端正在运行。
   直连不可用时自动回退到这条。

脚本全程不打印、不落盘 accessToken。

用法：
    python wbcheckin.py --status          只查询（不改任何数据）
    python wbcheckin.py --claim           签到（当天已签会提示已领）
    python wbcheckin.py --status --json   输出 JSON，供登录器解析
    python wbcheckin.py --all             一次查本机所有账号（--claim 则全签）
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import struct
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

import wb_editions


def endpoint_file(edition="cn"):
    d = wb_editions.data_dir(edition)
    return os.path.join(d, "wbipc", "endpoint.json") if d else None

# 客户端内置的积分包代码白名单（app.asar 中 ve 常量），用于查免费包明细
PACKAGE_CODES = [
    "TCACA_code_002_AkiJS3ZHF5", "TCACA_code_003_FAnt7lcmRT",
    "TCACA_code_005_maRGyrHhw1", "TCACA_code_006_DbXS0lrypC",
    "TCACA_code_007", "TCACA_code_008", "TCACA_code_023_4xbGhMrE6q",
    "TCACA_code_026_BaESVICNoi", "TCACA_code_027_0FCGVA6vSa",
    "TCACA_code_035_ArVxJcGDsm", "TCACA_code_039_KRcQj7wUat",
    "TCACA_code_040_mi9rCYg46x", "TCACA_code_043_6oIkxT7Z0S",
]


class WbipcError(RuntimeError):
    pass


def b64u(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


class Host:
    """与客户端的 wbipc broker 握手，并借它发 HTTP 请求。"""

    def __init__(self, edition="cn"):
        self.edition = edition
        ep_file = endpoint_file(edition)
        if not ep_file or not os.path.exists(ep_file):
            raise WbipcError("%s客户端未运行（找不到 wbipc/endpoint.json）" %
                             wb_editions.label(edition))
        with open(ep_file, encoding="utf-8") as f:
            ep = json.load(f)
        self.endpoint = ep["endpoint"]
        self.ticket = ep["ticket"].encode()
        pipe = "\\\\.\\pipe\\" + self.endpoint.split("\\")[-1]
        try:
            self.f = open(pipe, "r+b", buffering=0)
        except OSError as e:
            raise WbipcError("连接客户端失败：%s" % e)
        self.buf = b""
        self.seq = 1
        self._handshake()
        self.channel = self._get_pipe("wb.request")

    # ---------- 协议层 ----------
    def _send(self, obj):
        self.f.write((json.dumps(obj, separators=(",", ":")) + "\n").encode())

    def _recv(self):
        while b"\n" not in self.buf:
            chunk = self.f.read(65536)
            if not chunk:
                raise WbipcError("客户端连接已关闭")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        if not line.strip():
            return self._recv()
        return json.loads(line.decode())

    def _transcript(self, role, protocol, cnonce, snonce):
        parts = ["wbipc-s" if role == "server" else "wbipc-c", str(protocol),
                 self.endpoint, cnonce, snonce]
        out = b""
        for p in parts:
            b = p.encode()
            out += struct.pack(">I", len(b)) + b
        return out

    def _proof(self, role, protocol, cnonce, snonce):
        msg = self._transcript(role, protocol, cnonce, snonce)
        return b64u(hmac.new(self.ticket, msg, hashlib.sha256).digest())

    def _handshake(self):
        cnonce = b64u(os.urandom(16))
        self._send({
            "type": "session_hello", "protocol_min": 1, "protocol_max": 1,
            "client_nonce": cnonce,
            "ticket_id": hashlib.sha256(self.ticket).hexdigest()[:16],
            "client": {"kind": "agent", "id": "wbcheckin", "version": "1.0.0"},
        })
        ch = self._recv()
        if ch.get("type") != "session_challenge":
            raise WbipcError("握手被拒绝：%r" % ch)
        snonce = ch["server_nonce"]
        if self._proof("server", ch["protocol"], cnonce, snonce) != ch.get("server_proof"):
            raise WbipcError("服务端身份校验失败")
        self._send({"type": "session_prove",
                    "client_proof": self._proof("client", ch["protocol"], cnonce, snonce)})
        ack = self._recv()
        if ack.get("type") != "session_hello_ack":
            raise WbipcError("登录态未就绪：%r" % ack)
        self.pipes = ack.get("pipes") or []

    def _get_pipe(self, name):
        if name not in self.pipes:
            raise WbipcError("客户端未登录，或未开放 %s 通道" % name)
        res = self._rpc("broker/GetPipe", {"pipe": name})
        return res["channel"]

    def _rpc(self, method, params=None, mode=None):
        mid = self.seq
        self.seq += 1
        req = {"jsonrpc": "2.0", "id": mid, "method": method}
        if params is not None:
            req["params"] = params
        if mode:
            req["mode"] = mode
        self._send(req)
        while True:
            msg = self._recv()
            if msg.get("id") == mid:
                if "error" in msg:
                    err = msg["error"]
                    raise WbipcError("%s: %s" % (err.get("code"), err.get("message")))
                return msg.get("result")

    # ---------- 业务层 ----------
    def api(self, path, body=None, method="POST"):
        params = {"method": method, "path": path}
        if body is not None:
            raw = json.dumps(body, separators=(",", ":")).encode()
            params["body_b64"] = base64.b64encode(raw).decode()
        res = self._rpc(self.channel + "/http.fetch", params, mode="call")
        raw = base64.b64decode(res.get("body_b64") or "")
        try:
            return json.loads(raw.decode() or "null")
        except ValueError:
            raise WbipcError("接口返回非 JSON（HTTP %s）" % res.get("status"))


def parse_ts(s):
    for fmt in ("%Y-%m-%d %H:%M:%S",):
        try:
            return datetime.strptime(s, fmt)
        except (TypeError, ValueError):
            continue
    return None


def package_expiry(acc):
    """与客户端一致：DeductionEndTime(毫秒) → ExpiredTime → CycleEndTime"""
    ms = acc.get("DeductionEndTime")
    if isinstance(ms, (int, float)) and ms > 0:
        return datetime.fromtimestamp(ms / 1000.0)
    return parse_ts(acc.get("ExpiredTime")) or parse_ts(acc.get("CycleEndTime"))


def package_remain(acc):
    for key in ("CycleCapacityRemainPrecise", "CycleCapacityRemain"):
        try:
            v = acc.get(key)
            if v not in (None, ""):
                return float(v)
        except (TypeError, ValueError):
            continue
    try:
        return float(acc.get("CycleCapacitySize") or 0) - float(acc.get("CycleCapacityUsed") or 0)
    except (TypeError, ValueError):
        return 0.0


def collect(host, with_claim=False, uid=None):
    out = {}
    if uid:
        out["uid"] = uid
    act = host.api("/v2/billing/meter/checkin-activity-status", {})
    data = (act or {}).get("data") or {}
    claimed = None
    if with_claim and data.get("active") and not data.get("today_checked_in"):
        res = host.api("/v2/billing/meter/daily-checkin", {})
        claimed = {"code": res.get("code"), "msg": res.get("msg"),
                   "credit": ((res.get("data") or {}).get("credit")),
                   "streak_days": ((res.get("data") or {}).get("streak_days"))}
        act = host.api("/v2/billing/meter/checkin-activity-status", {})
        data = (act or {}).get("data") or {}

    out["activity"] = {
        "theme": data.get("theme_name") or "",
        "active": bool(data.get("active")),
        "checked_today": bool(data.get("today_checked_in")),
        "streak_days": data.get("streak_days") or 0,
        "daily_credit": data.get("daily_credit") or 0,
        "season_credits": data.get("total_credits") or 0,
        "next_streak_day": data.get("next_streak_day") or 0,
    }
    if claimed is not None:
        out["claim"] = claimed

    summary = (host.api("/billing/meter/get-user-resource-summary", {}) or {}).get("data") or {}
    plan_name = summary.get("SubscriptionPackageName") or ""
    out["plan"] = {
        "name": plan_name,
        "paid": bool(summary.get("IsPaidUser")),
        "total_credits": float(summary.get("TotalCredits") or 0),
    }

    # 积分构成：接口按来源分了四类，比逐个积分包更能说明「这些分是哪来的」
    #   plan_base  套餐基础积分（体验版就是每月登录发放的 500）
    #   plan_bonus 套餐赠送积分（会员权益）
    #   addon      购买积分（加量包）
    #   benefit    平台奖励积分（Buddy 加油站签到、成长计划等）
    groups = []
    for g in summary.get("CreditGroups") or []:
        try:
            groups.append({
                "kind": g.get("Kind") or "",
                "name": g.get("Name") or "",
                "total": round(float(g.get("CycleTotalCapacity") or 0), 2),
                "remain": round(float(g.get("CycleRemainCapacity") or 0), 2),
                "used": round(float(g.get("CycleUsedCapacity") or 0), 2),
                "count": int(g.get("TotalCount") or 0),
            })
        except (TypeError, ValueError):
            continue
    out["groups"] = groups

    codes = set(PACKAGE_CODES)
    for p in summary.get("Packages") or []:
        code = p.get("PackageCode") or ""
        if code:
            codes.add(code)
            head = "_".join(code.split("_")[:3])
            if head:
                codes.add(head)

    pk = host.api("/billing/meter/get-user-resource-free-packages",
                  {"PageNumber": 1, "PageSize": 100, "PackageCodes": sorted(codes)})
    accounts = ((pk or {}).get("data") or {}).get("Accounts") or []
    items, seen = [], set()
    for a in accounts:
        remain = package_remain(a)
        exp = package_expiry(a)
        key = (a.get("ResourceId"), a.get("DealName"))
        if key in seen:
            continue
        seen.add(key)
        if remain <= 0 or exp is None or exp <= datetime.now():
            continue
        attrs = {x.get("Key"): x.get("Value") for x in a.get("AccountAttributes") or []}
        src = attrs.get("grantReason") or attrs.get("grantSource") or ""
        # 没有发放来源 = 随订阅套餐发放（体验版就是每月登录送的那 500 分）
        # 这类包到期时间通常很远，原先来源留空，在明细里看起来像「凭空多出来的分」
        is_plan = not src
        if is_plan:
            src = (plan_name or '套餐') + ' · 每月发放'
        items.append({
            "expire": exp,
            "expire_text": exp.strftime("%Y-%m-%d %H:%M:%S"),
            "remain": round(remain, 2),
            "size": a.get("CycleCapacitySize"),
            "name": a.get("PackageName") or "",
            "source": src,
            "plan_pack": is_plan,
            "resource_id": a.get("ResourceId"),
        })

    items.sort(key=lambda x: x["expire"])
    out["packages"] = [{k: v for k, v in it.items() if k != "expire"} for it in items]
    if items:
        soon = items[0]
        out["expiry"] = {
            "earliest": soon["expire_text"],
            "days_left": (soon["expire"].date() - datetime.now().date()).days,
            "earliest_amount": soon["remain"],
            "soon_7d": round(sum(i["remain"] for i in items
                                 if (i["expire"].date() - datetime.now().date()).days <= 7), 2),
            "soon_30d": round(sum(i["remain"] for i in items
                                  if (i["expire"].date() - datetime.now().date()).days <= 30), 2),
        }
    else:
        out["expiry"] = {"earliest": None, "days_left": None,
                         "earliest_amount": 0, "soon_7d": 0, "soon_30d": 0}

    out["ok"] = True
    out["fetched_at"] = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    return out


def load_cred():
    import wbcred
    return wbcred


def local_sessions(explicit=None, edition=None):
    """读本机所有登录态（两个版本的当前 + 登录器快照），按 (版本, uid) 去重取最新。"""
    wbcred = load_cred()
    if explicit:
        paths = [explicit]
    else:
        paths = [p for ed, p in wb_editions.iter_auth_files()
                 if edition is None or ed == edition]
    best = {}
    for s in wbcred.read_sessions(paths, edition=edition):
        ed = s.get("edition") or "cn"
        uid = s.get("uid") or s.get("path")
        key = (ed, uid)
        cur = best.get(key)
        if cur is None or (s.get("expires_at") or 0) > (cur.get("expires_at") or 0):
            best[key] = s
    return wbcred, list(best.values())


def _active_uid(edition):
    """当前正在登录的账号 uid（从主登录态文件读，不解密）。"""
    p = wb_editions.main_file(edition)
    if not p or not os.path.exists(p):
        return None
    try:
        with open(p, encoding="utf-8") as fh:
            return ((json.load(fh) or {}).get("account") or {}).get("uid")
    except Exception:
        return None


class _FallbackHost:
    """先直连；直连失败且该账号正是运行中客户端的当前账号时，回退到宿主 IPC。"""

    def __init__(self, direct, edition):
        self._direct = direct
        self._edition = edition
        self._ipc = None

    def api(self, path, body=None):
        try:
            return self._direct.api(path, body)
        except Exception:
            if self._ipc is None:
                self._ipc = Host(self._edition)
            return self._ipc.api(path, body)


def make_host(session, wbcred, allow_ipc=True):
    direct = wbcred.DirectHost(session)
    if not allow_ipc:
        return direct
    edition = session.get("edition") or "cn"
    uid = session.get("uid")
    if uid and uid == _active_uid(edition):
        return _FallbackHost(direct, edition)
    return direct


def build_host(args):
    """优先直连（不需要客户端在跑），失败再回退到宿主 IPC。"""
    edition = args.edition or (wb_editions.infer_edition(args.auth) if args.auth else None)
    if args.ipc:
        return Host(edition or "cn")
    try:
        wbcred, sessions = local_sessions(args.auth, edition)
    except Exception as e:
        if args.direct or args.auth:
            raise
        sessions, wbcred = [], None
    if sessions:
        return make_host(sessions[0], wbcred, allow_ipc=not args.direct)
    if args.direct or args.auth:
        raise RuntimeError("没有可用的登录态文件，请确认客户端登录过")
    return Host(edition or "cn")


def print_result(result, claim_wanted):
    a, e = result["activity"], result["expiry"]
    plan = result["plan"]
    print("套餐      : %s%s" % (plan["name"] or "未知", "" if plan["paid"] else "（非会员）"))
    print("剩余积分  : %.0f" % plan["total_credits"])
    for g in result.get("groups") or []:
        if g["total"] <= 0 and g["remain"] <= 0:
            continue
        print("  %-10s: %.0f / %.0f（%d 笔）" % (g["name"] or g["kind"], g["remain"], g["total"], g["count"]))
    if a["active"]:
        print("加油站    : %s（%s）" % (a["theme"], "今天已签" if a["checked_today"] else "今天未签"))
        print("连续签到  : %d 天，本次可领 %d" % (a["streak_days"], a["daily_credit"]))
    else:
        print("加油站    : 当前无签到活动")
    if result.get("claim") is not None:
        c = result["claim"]
        if c.get("code") == 0:
            print("签到结果  : 成功 +%s 分，连续 %s 天" % (c.get("credit"), c.get("streak_days")))
        elif c.get("code") == 10001:
            print("签到结果  : 今天已经领过了")
        else:
            print("签到结果  : 未领取（%s）" % c.get("msg"))
    elif claim_wanted:
        print("签到结果  : 今天已签，无需重复领取")
    if e["earliest"]:
        print("最近到期  : %s（还有 %d 天，%.0f 分）" % (e["earliest"], e["days_left"], e["earliest_amount"]))
        print("7天内到期 : %.0f 分 / 30天内到期: %.0f 分" % (e["soon_7d"], e["soon_30d"]))
    else:
        print("最近到期  : 无可用的积分包")


def _collect_one(session, claim, wbcred):
    uid = session.get("uid") or ""
    edition = session.get("edition") or "cn"
    entry = {"uid": uid, "edition": edition, "ok": False}
    try:
        host = make_host(session, wbcred)
        result = collect(host, with_claim=claim, uid=uid)
        entry.update(result)
        entry["edition"] = edition
        entry["ok"] = True
    except Exception as e:
        entry["error"] = str(e)
    return entry


def run_all(args):
    """一次处理本机所有账号（默认两个版本都处理），不切号、不重启客户端。"""
    try:
        wbcred, sessions = local_sessions(args.auth, args.edition)
    except Exception as e:
        return {"ok": False, "error": str(e), "accounts": []}
    if not sessions:
        return {"ok": False, "error": "没有可用的登录态文件", "accounts": []}

    # 各账号互相独立，并行请求能把「刷新」从每个账号各等一次网络降到只等最慢的那个
    workers = max(1, min(4, len(sessions)))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        accounts = list(pool.map(lambda s: _collect_one(s, args.claim, wbcred), sessions))
    return {"ok": any(a["ok"] for a in accounts), "accounts": accounts}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--status", action="store_true", help="只查询")
    ap.add_argument("--claim", action="store_true", help="执行签到")
    ap.add_argument("--json", action="store_true", help="以 JSON 输出")
    ap.add_argument("--all", action="store_true", help="处理本机所有账号（不切号）")
    ap.add_argument("--auth", metavar="PATH", help="指定登录态文件")
    ap.add_argument("--edition", choices=wb_editions.ids(), default=None,
                    help="只处理指定版本（不传则两个版本都处理）")
    ap.add_argument("--direct", action="store_true", help="强制直连，不回退到 IPC")
    ap.add_argument("--ipc", action="store_true", help="强制走宿主 IPC")
    args = ap.parse_args()
    if not args.status and not args.claim:
        args.status = True

    if args.all:
        result = run_all(args)
        if args.json:
            print(json.dumps(result, ensure_ascii=True))
        else:
            for a in result["accounts"]:
                tag = wb_editions.label(a.get("edition")) + " " + a.get("uid", "?")[:8]
                if a.get("ok"):
                    e = a["expiry"]
                    print("%s  剩余 %.0f 分 · 最近到期 %s（%s 天）· %s" % (
                        tag, a["plan"]["total_credits"],
                        e["earliest"] or "无", e["days_left"] if e["days_left"] is not None else "-",
                        "今天已签" if a["activity"]["checked_today"] else "今天未签"))
                else:
                    print("%s  失败: %s" % (tag, a.get("error")))
            if result.get("error"):
                print("[失败] %s" % result["error"])
        return 0 if result.get("ok") else 2

    try:
        host = build_host(args)
        result = collect(host, with_claim=args.claim)
    except Exception as e:
        if args.json:
            print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=True))
        else:
            print("[失败] %s" % e)
        return 2

    if args.json:
        # ensure_ascii：避免 PowerShell 用 GBK 解码 UTF-8 时把中文和引号弄坏
        print(json.dumps(result, ensure_ascii=True))
        return 0

    print_result(result, args.claim)
    return 0


if __name__ == "__main__":
    sys.exit(main())
