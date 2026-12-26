#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""WorkBuddy 双版本（国内版 / 国际版）路径与配置。

配置来自同目录 editions.json。所有 Python 脚本共用，避免路径两边写死。
"""

import json
import os

ROOT = os.path.dirname(os.path.abspath(__file__))
CONFIG_FILE = os.path.join(ROOT, "editions.json")
LOCALAPPDATA = os.environ.get("LOCALAPPDATA") or os.path.expandvars(r"%LOCALAPPDATA%")
HOME = os.path.expanduser("~")

_cache = None


def load():
    global _cache
    if _cache is None:
        with open(CONFIG_FILE, "r", encoding="utf-8") as fh:
            _cache = json.load(fh)
    return _cache


def ids():
    return list(load().keys())


def config(edition):
    return load().get(edition or "")


def label(edition):
    cfg = config(edition)
    return cfg.get("label", edition) if cfg else edition


def auth_dir():
    # 5.13+ 客户端把登录态迁到 ~/.workbuddy/auth，旧版本仍在 LOCALAPPDATA\CodeBuddyExtension\Data\Public\auth
    new = os.path.join(HOME, ".workbuddy", "auth")
    if os.path.isdir(new):
        return new
    return os.path.join(LOCALAPPDATA, "CodeBuddyExtension", "Data", "Public", "auth")


def main_file(edition):
    cfg = config(edition)
    if not cfg:
        return None
    return os.path.join(auth_dir(), cfg["authFile"])


def snapshot_dir():
    return os.path.join(LOCALAPPDATA, "WorkBuddySwitch")


def snapshot_prefix(edition):
    cfg = config(edition)
    return cfg["snapshotPrefix"] if cfg else None


def snapshot_path(edition, uid):
    if not uid or len(uid) < 8:
        return None
    prefix = snapshot_prefix(edition)
    if not prefix:
        return None
    return os.path.join(snapshot_dir(), prefix + uid[:8] + ".info")


def data_dir(edition):
    cfg = config(edition)
    if not cfg:
        return None
    return os.path.join(HOME, cfg["dataDir"])


def projects_dir(edition):
    d = data_dir(edition)
    return os.path.join(d, "projects") if d else None


def db_path(edition):
    d = data_dir(edition)
    return os.path.join(d, "workbuddy.db") if d else None


def backup_dir(edition):
    d = data_dir(edition)
    return os.path.join(d, "migration-backups") if d else None


def device_id(edition):
    d = data_dir(edition)
    if not d:
        return None
    try:
        with open(os.path.join(d, "device-id"), "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return None


def default_model(edition):
    cfg = config(edition)
    return cfg.get("defaultModel") if cfg else None


def supports_checkin(edition):
    cfg = config(edition)
    return bool(cfg.get("supportsCheckin")) if cfg else False


def account_key(edition, uid):
    return "%s:%s" % (edition, uid)


def infer_edition(path):
    """从登录态文件名推断版本；无法判断返回 None。"""
    if not path:
        return None
    name = os.path.basename(path)
    for ed in ids():
        cfg = config(ed)
        if name == cfg.get("authFile"):
            return ed
        if name.startswith(cfg.get("snapshotPrefix") or ""):
            return ed
    return None


def iter_auth_files():
    """返回 [(edition, path)]：两个版本的主登录态 + 快照，去重。"""
    out = []
    seen = set()
    for ed in ids():
        paths = []
        mf = main_file(ed)
        if mf:
            paths.append(mf)
        sd = snapshot_dir()
        prefix = snapshot_prefix(ed) or ""
        if os.path.isdir(sd):
            for name in sorted(os.listdir(sd)):
                if name.startswith(prefix) and name.endswith(".info"):
                    paths.append(os.path.join(sd, name))
        for p in paths:
            key = os.path.normcase(p)
            if key in seen:
                continue
            seen.add(key)
            out.append((ed, p))
    return out
