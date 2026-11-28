#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 WorkBuddy 某个（或全部）账号名下的会话迁移到目标账号（移动，源账号不再显示）。

WorkBuddy 的账号归属只记录在 ~/.workbuddy/workbuddy.db 的 sessions.user_id 上；
会话正文（~/.workbuddy/projects/<工作区>/<会话ID>.jsonl）与账号无关，所有账号共用，
因此迁移只需改数据库归属，不搬任何文件。

用法：
  python migrate-sessions.py --stats                     输出各账号会话数（JSON）
  python migrate-sessions.py --from <源uid> --to <目标uid> [--dry-run]
  python migrate-sessions.py --from A B C --to D         多个源账号合并到 D
  python migrate-sessions.py --all-to D                  所有其他账号合并到 D
"""

import argparse
import json
import os
import sqlite3
import sys
import time
import uuid

HOME = os.path.expanduser("~")
CONFIG_DIR = os.path.join(HOME, ".workbuddy")
DB_PATH = os.path.join(CONFIG_DIR, "workbuddy.db")
BACKUP_DIR = os.path.join(CONFIG_DIR, "migration-backups")
KEEP_BACKUPS = 10


def ro_uri():
    return "file:%s?mode=ro" % DB_PATH.replace("\\", "/")


def connect_readonly():
    con = sqlite3.connect(ro_uri(), uri=True, timeout=30)
    con.row_factory = sqlite3.Row
    return con


# 与官方 installSession 一致：迁移后的会话归属当前账号、本地模式、清空跨账号绑定字段
# 不同 WorkBuddy 版本列不一致，按实际表结构动态生成
def build_reset_columns(columns):
    parts = ["user_id = ?"]
    if "unread" in columns:
        parts.append("unread = 0")
    if "transport" in columns:
        parts.append("transport = 'local'")
    if "project_id" in columns:
        parts.append("project_id = NULL")
    if "buddy_snapshot_id" in columns:
        parts.append("buddy_snapshot_id = NULL")
    if "buddy_binding_json" in columns:
        parts.append("buddy_binding_json = NULL")
    return ", ".join(parts)


def norm_path(p):
    if not p:
        return None
    return os.path.normcase(os.path.normpath(p)).rstrip("\\/")


def backup_db(tag):
    os.makedirs(BACKUP_DIR, exist_ok=True)
    dst = os.path.join(BACKUP_DIR, "workbuddy-%s-%s.db" % (tag, time.strftime("%Y%m%d-%H%M%S")))
    src = sqlite3.connect(ro_uri(), uri=True, timeout=30)
    out = sqlite3.connect(dst)
    with out:
        src.backup(out)
    out.close()
    src.close()

    old_files = sorted(
        (os.path.join(BACKUP_DIR, f) for f in os.listdir(BACKUP_DIR) if f.endswith(".db")),
        key=os.path.getmtime,
        reverse=True,
    )
    for old in old_files[KEEP_BACKUPS:]:
        try:
            os.remove(old)
        except OSError:
            pass
    return dst


def read_device_id():
    try:
        with open(os.path.join(CONFIG_DIR, "device-id"), encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return None


def collect_stats():
    """各账号的会话数、最近活动时间、空间数，供登录器展示。"""
    if not os.path.exists(DB_PATH):
        raise SystemExit("[错误] 找不到数据库：%s" % DB_PATH)

    con = connect_readonly()
    try:
        cur = con.cursor()
        columns = {row[1] for row in cur.execute("PRAGMA table_info(sessions)")}
        ts_col = "updated_at" if "updated_at" in columns else ("created_at" if "created_at" in columns else "0")
        where = "deleted_at IS NULL" if "deleted_at" in columns else "1 = 1"

        accounts = {}
        for row in cur.execute(
            "SELECT user_id, COUNT(*) AS c, MAX(%s) AS ts FROM sessions WHERE %s GROUP BY user_id"
            % (ts_col, where)
        ):
            if not row["user_id"]:
                continue
            accounts[row["user_id"]] = {
                "sessions": row["c"],
                "last": row["ts"] or 0,
                "spaces": 0,
            }

        has_spaces = cur.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'spaces'"
        ).fetchone() is not None
        if has_spaces:
            for row in cur.execute("SELECT user_id, COUNT(*) AS c FROM spaces GROUP BY user_id"):
                if row["user_id"] in accounts:
                    accounts[row["user_id"]]["spaces"] = row["c"]

        print(json.dumps({"ok": True, "db": DB_PATH, "accounts": accounts}, ensure_ascii=False))
    finally:
        con.close()


def build_space_map(cur, src, dst, used_space_ids, dry_run):
    """源账号的 space 按目录路径映射到目标账号的 space；目标账号没有则补建一条。"""
    target = {}
    target_rows = cur.execute(
        "SELECT id, create_folder_path FROM spaces WHERE user_id = ? AND status = 'active'", (dst,)
    ).fetchall()
    for row in target_rows:
        key = norm_path(row["create_folder_path"])
        if key and key not in target:
            target[key] = row["id"]

    device_id = read_device_id()
    now_ms = int(time.time() * 1000)
    mapping = {}
    created = []
    # 先取完再循环：同一游标上边迭代边 INSERT 会导致结果集被重置
    src_rows = cur.execute("SELECT * FROM spaces WHERE user_id = ?", (src,)).fetchall()
    for row in src_rows:
        space_id = row["id"]
        key = norm_path(row["create_folder_path"]) or norm_path(row["primary_folder_path"])
        new_space = target.get(key) if key else None
        if new_space is None and key and space_id in used_space_ids:
            new_space = str(uuid.uuid4())
            target[key] = new_space
            created.append(row["name"])
            if not dry_run:
                cur.execute(
                    """INSERT INTO spaces
                       (id, user_id, device_id, name, primary_folder_path, create_folder_path,
                        pinned, sort_order, status, transport, conversation_origin, deleted_at,
                        created_at, updated_at, source_kind)
                       VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        new_space, dst, device_id, row["name"], row["primary_folder_path"],
                        row["create_folder_path"], row["pinned"] or 0, row["sort_order"],
                        "active", "local", row["conversation_origin"], -1,
                        now_ms, now_ms, row["source_kind"] or "seed",
                    ),
                )
        mapping[space_id] = new_space
    return mapping, created


def migrate(src, dst, dry_run=False):
    if src == dst:
        print("[跳过] 源账号与目标账号相同")
        return 0

    if not os.path.exists(DB_PATH):
        raise SystemExit("[错误] 找不到数据库：%s" % DB_PATH)

    uri = ro_uri() if dry_run else DB_PATH
    con = sqlite3.connect(uri, uri=dry_run, timeout=60, isolation_level=None)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA busy_timeout=30000")

    if not dry_run:
        try:
            con.execute("BEGIN IMMEDIATE")
        except sqlite3.OperationalError as exc:
            con.close()
            raise SystemExit("[错误] 数据库被占用（WorkBuddy 可能仍在运行）：%s" % exc)

    try:
        cur = con.cursor()
        columns = {row[1] for row in cur.execute("PRAGMA table_info(sessions)")}
        reset_sql = build_reset_columns(columns)
        # 新版 WorkBuddy 用 spaces 表组织会话；旧版没有 space_id，只改归属
        has_spaces = "space_id" in columns and cur.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'spaces'"
        ).fetchone() is not None

        if has_spaces:
            rows = cur.execute(
                "SELECT id, space_id FROM sessions WHERE user_id = ? AND deleted_at IS NULL",
                (src,),
            ).fetchall()
            used_space_ids = {row["space_id"] for row in rows if row["space_id"]}
            space_map, created = build_space_map(cur, src, dst, used_space_ids, dry_run)
        else:
            rows = cur.execute(
                "SELECT id FROM sessions WHERE user_id = ? AND deleted_at IS NULL",
                (src,),
            ).fetchall()
            space_map, created = {}, []

        mapped = dropped = 0
        for row in rows:
            if not has_spaces:
                if not dry_run:
                    cur.execute(
                        "UPDATE sessions SET %s WHERE id = ?" % reset_sql,
                        (dst, row["id"]),
                    )
                continue
            new_space = None
            if row["space_id"]:
                new_space = space_map.get(row["space_id"])
                if new_space:
                    mapped += 1
                else:
                    dropped += 1
            if not dry_run:
                cur.execute(
                    "UPDATE sessions SET %s, space_id = ? WHERE id = ?" % reset_sql,
                    (dst, new_space, row["id"]),
                )

        if not dry_run:
            con.execute("COMMIT")

        action = "可迁移" if dry_run else "已迁移"
        if has_spaces:
            print("[%s] %s → %s：%d 条会话（随空间迁移 %d 条，无空间归属置空 %d 条）"
                  % (action, src[:8], dst[:8], len(rows), mapped, dropped))
        else:
            print("[%s] %s → %s：%d 条会话"
                  % (action, src[:8], dst[:8], len(rows)))
        if created:
            print("       目标账号补建空间：%s" % "、".join(created))
        return len(rows)
    except Exception:
        if not dry_run:
            try:
                con.execute("ROLLBACK")
            except sqlite3.Error:
                pass
        raise
    finally:
        con.close()


def all_user_ids():
    con = connect_readonly()
    try:
        return [
            row[0]
            for row in con.execute(
                "SELECT DISTINCT user_id FROM sessions WHERE user_id IS NOT NULL"
            )
        ]
    finally:
        con.close()


def is_full_uid(value):
    return len(value) == 36 and value.count("-") == 4


def resolve_uid(value):
    """允许只给 uid 前缀；前缀必须唯一命中，避免把 user_id 写成截断值。"""
    if not value or is_full_uid(value):
        return value
    matches = [u for u in all_user_ids() if u.startswith(value)]
    if len(matches) == 1:
        return matches[0]
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="srcs", nargs="+", default=None)
    ap.add_argument("--to", dest="dst", default=None)
    ap.add_argument("--all-to", dest="all_to", default=None)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--stats", action="store_true")
    args = ap.parse_args()

    if args.stats:
        collect_stats()
        return

    if args.all_to:
        dst = resolve_uid(args.all_to)
        if not dst:
            raise SystemExit("[错误] 无法确定目标账号（前缀不唯一或不存在）：%s" % args.all_to)
        srcs = [uid for uid in all_user_ids() if uid != dst]
    elif args.srcs:
        dst = resolve_uid(args.dst)
        if not dst:
            raise SystemExit("[错误] 无法确定目标账号（前缀不唯一或不存在）：%s" % args.dst)
        srcs = []
        for value in args.srcs:
            uid = resolve_uid(value)
            if not uid:
                print("[跳过] 无法确定源账号：%s" % value)
            elif uid != dst:
                srcs.append(uid)
    else:
        raise SystemExit(__doc__)

    if not srcs:
        print("[跳过] 没有需要合并的会话")
        return

    if not args.dry_run:
        tag = (srcs[0][:8] if len(srcs) == 1 else "all%d" % len(srcs)) + "_to_" + dst[:8]
        print("[备份] %s" % backup_db(tag))

    total = 0
    for src in srcs:
        try:
            total += migrate(src, dst, args.dry_run)
        except SystemExit as exc:
            print(str(exc))
            if len(srcs) == 1:
                raise

    if len(srcs) > 1:
        print("[汇总] %d 个账号共 %d 条会话 → %s" % (len(srcs), total, dst[:8]))


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:  # 让 PowerShell 侧拿到非零退出码
        print("[错误] %s" % exc)
        sys.exit(1)
