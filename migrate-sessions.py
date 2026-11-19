#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 WorkBuddy 某个账号名下的全部会话迁移到另一个账号（移动，源账号不再显示）。

WorkBuddy 的账号归属只记录在 ~/.workbuddy/workbuddy.db 的 sessions.user_id 上；
会话正文（~/.workbuddy/projects/<工作区>/<会话ID>.jsonl）与账号无关，两个账号共用，
因此迁移只需改数据库归属，不搬任何文件。

用法：
  python migrate-sessions.py --from <源uid> --to <目标uid> [--dry-run]
"""

import argparse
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

# 与官方 installSession 一致：迁移后的会话归属当前账号、本地模式、清空跨账号绑定字段
RESET_COLUMNS = """
    user_id = ?,
    unread = 0,
    transport = 'local',
    project_id = NULL,
    buddy_snapshot_id = NULL,
    buddy_binding_json = NULL
"""


def norm_path(p):
    if not p:
        return None
    return os.path.normcase(os.path.normpath(p)).rstrip("\\/")


def backup_db(tag):
    os.makedirs(BACKUP_DIR, exist_ok=True)
    dst = os.path.join(BACKUP_DIR, "workbuddy-%s-%s.db" % (tag, time.strftime("%Y%m%d-%H%M%S")))
    src = sqlite3.connect("file:%s?mode=ro" % DB_PATH.replace("\\", "/"), uri=True, timeout=30)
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

    uri = "file:%s?mode=ro" % DB_PATH.replace("\\", "/") if dry_run else DB_PATH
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
        rows = cur.execute(
            "SELECT id, space_id FROM sessions WHERE user_id = ? AND deleted_at IS NULL",
            (src,),
        ).fetchall()
        used_space_ids = {row["space_id"] for row in rows if row["space_id"]}
        space_map, created = build_space_map(cur, src, dst, used_space_ids, dry_run)

        mapped = dropped = 0
        for row in rows:
            new_space = None
            if row["space_id"]:
                new_space = space_map.get(row["space_id"])
                if new_space:
                    mapped += 1
                else:
                    dropped += 1
            if not dry_run:
                cur.execute(
                    "UPDATE sessions SET %s, space_id = ? WHERE id = ?" % RESET_COLUMNS,
                    (dst, new_space, row["id"]),
                )

        if not dry_run:
            con.execute("COMMIT")

        action = "可迁移" if dry_run else "已迁移"
        print("[%s] %s → %s：%d 条会话（随空间迁移 %d 条，无空间归属置空 %d 条）"
              % (action, src[:8], dst[:8], len(rows), mapped, dropped))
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="src", required=True)
    ap.add_argument("--to", dest="dst", required=True)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    if not args.dry_run:
        path = backup_db(args.src[:8] + "_to_" + args.dst[:8])
        print("[备份] %s" % path)
    migrate(args.src, args.dst, args.dry_run)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:  # 让 PowerShell 侧拿到非零退出码
        print("[错误] %s" % exc)
        sys.exit(1)
