#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 WorkBuddy 某个（或全部）账号名下的会话迁移到目标账号。

支持两种模式：
  1. 同一版本内迁移：只改 sessions.user_id，会话正文共用。
  2. 国内版 ⇄ 国际版：把 sessions 记录写入目标版本数据库，同时复制
     projects/<工作区>/<会话ID>.jsonl 和附件目录。

用法：
  python migrate-sessions.py --stats --edition cn
  python migrate-sessions.py --from <源uid> --to <目标uid> --edition cn [--dry-run]
  python migrate-sessions.py --from A B C --to D --edition cn
  python migrate-sessions.py --all-to D --edition cn
  python migrate-sessions.py --cross-from <源uid> --cross-to <目标uid> \
         --from-edition cn --to-edition ai [--dry-run]
"""

import argparse
import json
import os
import shutil
import sqlite3
import sys
import time
import uuid

import wb_editions

KEEP_BACKUPS = 10


def db_path(edition):
    return wb_editions.db_path(edition)


def backup_dir(edition):
    return wb_editions.backup_dir(edition)


def ro_uri(edition):
    return "file:%s?mode=ro" % db_path(edition).replace("\\", "/")


def connect_readonly(edition):
    if not os.path.exists(db_path(edition)):
        raise SystemExit("[错误] 找不到数据库：%s" % db_path(edition))
    con = sqlite3.connect(ro_uri(edition), uri=True, timeout=30)
    con.row_factory = sqlite3.Row
    return con


def read_device_id(edition):
    return wb_editions.device_id(edition)


def norm_path(p):
    if not p:
        return None
    return os.path.normcase(os.path.normpath(p)).rstrip("\\/")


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


def backup_db(edition, tag):
    d = backup_dir(edition)
    os.makedirs(d, exist_ok=True)
    dst = os.path.join(d, "workbuddy-%s-%s.db" % (tag, time.strftime("%Y%m%d-%H%M%S")))
    src = sqlite3.connect(ro_uri(edition), uri=True, timeout=30)
    out = sqlite3.connect(dst)
    with out:
        src.backup(out)
    out.close()
    src.close()

    old_files = sorted(
        (os.path.join(d, f) for f in os.listdir(d) if f.endswith(".db")),
        key=os.path.getmtime,
        reverse=True,
    )
    for old in old_files[KEEP_BACKUPS:]:
        try:
            os.remove(old)
        except OSError:
            pass
    return dst


def collect_stats(edition):
    """各账号的会话数、最近活动时间、空间数，供登录器展示。"""
    con = connect_readonly(edition)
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

        print(json.dumps({"ok": True, "edition": edition, "db": db_path(edition),
                          "accounts": accounts}, ensure_ascii=False))
    finally:
        con.close()


def build_space_map(cur, src, dst, used_space_ids, dry_run, edition):
    """同一版本内：源账号的 space 按目录路径映射到目标账号的 space。"""
    target = {}
    target_rows = cur.execute(
        "SELECT id, create_folder_path FROM spaces WHERE user_id = ? AND status = 'active'", (dst,)
    ).fetchall()
    for row in target_rows:
        key = norm_path(row["create_folder_path"])
        if key and key not in target:
            target[key] = row["id"]

    device_id = read_device_id(edition)
    now_ms = int(time.time() * 1000)
    mapping = {}
    created = []
    src_rows = cur.execute("SELECT * FROM spaces WHERE user_id = ?", (src,)).fetchall()
    for row in src_rows:
        data = dict(row)
        old_id = data.get("id")
        key = norm_path(data.get("create_folder_path")) or norm_path(data.get("primary_folder_path"))
        new_space = target.get(key) if key else None
        if new_space is None and key and old_id in used_space_ids:
            new_space = str(uuid.uuid4())
            target[key] = new_space
            created.append(data.get("name") or key)
            if not dry_run:
                data["id"] = new_space
                data["user_id"] = dst
                if device_id:
                    data["device_id"] = device_id
                data["status"] = "active"
                data["transport"] = "local"
                data["created_at"] = now_ms
                data["updated_at"] = now_ms
                if "deleted_at" in data:
                    data["deleted_at"] = -1
                _insert_row(cur, "spaces", data)
        mapping[old_id] = new_space
    return mapping, created


def migrate(src, dst, dry_run=False, edition="cn"):
    if src == dst:
        print("[跳过] 源账号与目标账号相同")
        return 0

    con = sqlite3.connect(ro_uri(edition) if dry_run else db_path(edition),
                          uri=dry_run, timeout=60, isolation_level=None)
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
        has_spaces = "space_id" in columns and cur.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'spaces'"
        ).fetchone() is not None

        if has_spaces:
            rows = cur.execute(
                "SELECT id, space_id FROM sessions WHERE user_id = ? AND deleted_at IS NULL",
                (src,),
            ).fetchall()
            used_space_ids = {row["space_id"] for row in rows if row["space_id"]}
            space_map, created = build_space_map(cur, src, dst, used_space_ids, dry_run, edition)
        else:
            rows = cur.execute(
                "SELECT id FROM sessions WHERE user_id = ?", (src,)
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
            print("[%s] %s %s → %s：%d 条会话（随空间迁移 %d 条，无空间归属置空 %d 条）"
                  % (action, wb_editions.label(edition), src[:8], dst[:8], len(rows), mapped, dropped))
        else:
            print("[%s] %s %s → %s：%d 条会话"
                  % (action, wb_editions.label(edition), src[:8], dst[:8], len(rows)))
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


def all_user_ids(edition):
    con = connect_readonly(edition)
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


def resolve_uid(value, edition):
    """允许只给 uid 前缀；前缀必须唯一命中，避免把 user_id 写成截断值。"""
    if not value or is_full_uid(value):
        return value
    matches = [u for u in all_user_ids(edition) if u.startswith(value)]
    if len(matches) == 1:
        return matches[0]
    # 目标账号可能还没在目标库里出现，允许完整 uid；前缀必须唯一
    return None


def _table_columns(con, table):
    return [row[1] for row in con.execute('PRAGMA table_info("%s")' % table)]


def _insert_row(con, table, data, skip_existing=True):
    cols = _table_columns(con, table)
    use = [c for c in cols if c in data]
    if not use:
        return False
    sql = "INSERT INTO %s (%s) VALUES (%s)" % (
        table,
        ",".join('"%s"' % c for c in use),
        ",".join("?" for _ in use),
    )
    if skip_existing:
        sql = "INSERT OR IGNORE INTO %s (%s) VALUES (%s)" % (
            table,
            ",".join('"%s"' % c for c in use),
            ",".join("?" for _ in use),
        )
    con.execute(sql, [data[c] for c in use])
    return True


def _find_project_folder(edition, session_id):
    root = wb_editions.projects_dir(edition)
    if not root or not os.path.isdir(root):
        return None
    target = session_id + ".jsonl"
    for base, _dirs, files in os.walk(root):
        if target in files:
            return base
    return None


def _build_session_index(edition):
    """一次遍历 projects 目录，建立 session_id -> 所在文件夹 的索引。
    逐个会话调用 os.walk 会在几千个附件文件上反复扫描，切换会明显变慢。"""
    root = wb_editions.projects_dir(edition)
    if not root or not os.path.isdir(root):
        return {}
    index = {}
    for base, _dirs, files in os.walk(root):
        for name in files:
            if name.endswith(".jsonl"):
                index[name[:-6]] = base
    return index


def _copy_tree_incremental(src, dst):
    """把附件目录增量复制到目标：已存在且大小相同的文件不再重拷。"""
    for base, _dirs, files in os.walk(src):
        rel = os.path.relpath(base, src)
        target = dst if rel == "." else os.path.join(dst, rel)
        os.makedirs(target, exist_ok=True)
        for name in files:
            s = os.path.join(base, name)
            d = os.path.join(target, name)
            try:
                if os.path.isfile(d) and os.path.getsize(d) == os.path.getsize(s):
                    continue
                shutil.copy2(s, d)
            except OSError:
                pass


def _copy_session_files(src_edition, dst_edition, session_id, dry_run, index=None):
    src_dir = (index or {}).get(session_id) or _find_project_folder(src_edition, session_id)
    if not src_dir:
        return False
    dst_root = wb_editions.projects_dir(dst_edition)
    if not dst_root:
        return False
    rel = os.path.relpath(src_dir, wb_editions.projects_dir(src_edition))
    dst_dir = os.path.join(dst_root, rel)
    if dry_run:
        return True
    os.makedirs(dst_dir, exist_ok=True)
    names = [
        session_id + ".jsonl",
        session_id + ".file-rollback.ndjson",
    ]
    for name in names:
        src = os.path.join(src_dir, name)
        if not os.path.isfile(src):
            continue
        dst = os.path.join(dst_dir, name)
        try:
            # 大小相同就当作已同步，避免每次切换重拷上百 MB
            if os.path.isfile(dst) and os.path.getsize(dst) == os.path.getsize(src):
                continue
            shutil.copy2(src, dst)
        except OSError:
            pass
    src_sub = os.path.join(src_dir, session_id)
    if os.path.isdir(src_sub):
        _copy_tree_incremental(src_sub, os.path.join(dst_dir, session_id))
    return True


def _build_cross_space_map(src_con, dst_con, src_uid, dst_uid, used_space_ids,
                           src_edition, dst_edition, dry_run):
    target = {}
    for row in dst_con.execute(
        "SELECT id, create_folder_path, primary_folder_path FROM spaces WHERE user_id = ?", (dst_uid,)
    ).fetchall():
        key = norm_path(row["create_folder_path"]) or norm_path(row["primary_folder_path"])
        if key and key not in target:
            target[key] = row["id"]

    device_id = wb_editions.device_id(dst_edition)
    now_ms = int(time.time() * 1000)
    mapping = {}
    created = []
    for row in src_con.execute("SELECT * FROM spaces WHERE user_id = ?", (src_uid,)).fetchall():
        data = dict(row)
        old_id = data.get("id")
        key = norm_path(data.get("create_folder_path")) or norm_path(data.get("primary_folder_path"))
        new_id = target.get(key) if key else None
        if new_id is None and key and old_id in used_space_ids:
            new_id = str(uuid.uuid4())
            target[key] = new_id
            created.append(data.get("name") or key)
            if not dry_run:
                data["id"] = new_id
                data["user_id"] = dst_uid
                if device_id:
                    data["device_id"] = device_id
                data["status"] = "active"
                data["transport"] = "local"
                data["created_at"] = now_ms
                data["updated_at"] = now_ms
                if "deleted_at" in data:
                    data["deleted_at"] = -1
                _insert_row(dst_con, "spaces", data)
        mapping[old_id] = new_id
    return mapping, created


def migrate_cross(src_edition, dst_edition, src, dst, dry_run=False):
    if src_edition == dst_edition:
        return migrate(src, dst, dry_run, src_edition)
    if src == dst:
        print("[跳过] 源账号与目标账号相同")
        return 0

    src_con = connect_readonly(src_edition)
    dst_path = db_path(dst_edition)
    if not os.path.exists(dst_path):
        src_con.close()
        raise SystemExit("[错误] 找不到目标数据库：%s" % dst_path)

    dst_con = sqlite3.connect(dst_path, timeout=60, isolation_level=None)
    dst_con.row_factory = sqlite3.Row
    dst_con.execute("PRAGMA busy_timeout=30000")
    if not dry_run:
        try:
            dst_con.execute("BEGIN IMMEDIATE")
        except sqlite3.OperationalError as exc:
            dst_con.close()
            src_con.close()
            raise SystemExit("[错误] 目标版本数据库被占用（请先退出客户端）：%s" % exc)

    try:
        s_cols = {row[1] for row in src_con.execute("PRAGMA table_info(sessions)")}
        where = "user_id = ? AND deleted_at IS NULL" if "deleted_at" in s_cols else "user_id = ?"
        rows = src_con.execute("SELECT * FROM sessions WHERE " + where, (src,)).fetchall()
        used_space_ids = {row["space_id"] for row in rows if "space_id" in row.keys() and row["space_id"]}

        has_spaces = dst_con.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'spaces'"
        ).fetchone() is not None
        if has_spaces:
            space_map, created = _build_cross_space_map(
                src_con, dst_con, src, dst, used_space_ids,
                src_edition, dst_edition, dry_run)
        else:
            space_map, created = {}, []

        target_model = wb_editions.default_model(dst_edition)
        dcols = {r[1] for r in dst_con.execute("PRAGMA table_info(sessions)")}
        # 附件目录很大，先建一次索引，避免每个会话都全量遍历 projects
        src_index = _build_session_index(src_edition)
        imported = skipped = files = merged = 0
        for row in rows:
            sid = row["id"]
            exists = dst_con.execute("SELECT user_id FROM sessions WHERE id = ?", (sid,)).fetchone()
            if exists:
                if exists["user_id"] == dst:
                    # 已经属于目标账号，跳过
                    skipped += 1
                    if _copy_session_files(src_edition, dst_edition, sid, dry_run, src_index):
                        files += 1
                    continue

                # 同一条会话已存在于目标库、但属于另一个账号
                # （两个版本的会话 id 相同，切换账号时不能直接跳过，否则目标账号一条都看不到）
                data = dict(row)
                old_space = data.get("space_id")
                new_space = space_map.get(old_space) if old_space else None
                if not dry_run:
                    sets = ["user_id = ?", "space_id = ?"]
                    params = [dst, new_space]
                    if "model" in dcols and target_model:
                        sets.append("model = ?")
                        params.append(target_model)
                    if "deleted_at" in dcols:
                        sets.append("deleted_at = NULL")
                    params.append(sid)
                    dst_con.execute(
                        "UPDATE sessions SET " + ", ".join(sets) + " WHERE id = ?", params)
                if _copy_session_files(src_edition, dst_edition, sid, dry_run, src_index):
                    files += 1
                merged += 1
                continue

            data = dict(row)
            old_space = data.get("space_id")
            data.update({
                "user_id": dst,
                "space_id": space_map.get(old_space) if old_space else None,
                "project_id": None,
                "group_id": None,
                "group_title": None,
                "transport": "local",
                "conversation_origin": None,
                "visibility": None,
                "deleted_at": None,
                "is_playground": 0,
                "is_background_automation": 0,
                "expert_id": None,
                "expert_locale": None,
                "expert_runtime_identity": None,
                "expert_marketplace": None,
                "last_user_prompt_expert_selection": None,
                "buddy_snapshot_id": None,
                "buddy_binding_json": None,
                "plugin_context_json": None,
                "session_settings": None,
                "addon_selection": None,
                "context_window": None,
                "thought_level": None,
                "agent_dirty": 0,
                "agent_dirty_at": None,
                "agent_last_synced": None,
                "verified_at": None,
                "released_from_automation_id": None,
                "unread": 0,
                "mode": "craft",
                "source_mode": "craft",
            })
            if target_model:
                data["model"] = target_model
            if not dry_run:
                _insert_row(dst_con, "sessions", data)
                try:
                    usage = src_con.execute(
                        "SELECT * FROM session_usage WHERE session_id = ?", (sid,)).fetchone()
                    if usage:
                        u = dict(usage)
                        u["session_id"] = sid
                        _insert_row(dst_con, "session_usage", u, skip_existing=False)
                except sqlite3.Error:
                    pass
            if _copy_session_files(src_edition, dst_edition, sid, dry_run, src_index):
                files += 1
            imported += 1

        if not dry_run:
            dst_con.execute("COMMIT")

        action = "可导入" if dry_run else "已导入"
        print("[%s] %s %s → %s %s：新增 %d 条，合并已有 %d 条，正文文件 %d 条，已跳过 %d 条"
              % (action, wb_editions.label(src_edition), src[:8],
                 wb_editions.label(dst_edition), dst[:8], imported, merged, files, skipped))
        if created:
            print("       目标版本补建空间：%s" % "、".join(created))
        return imported
    except Exception:
        if not dry_run:
            try:
                dst_con.execute("ROLLBACK")
            except sqlite3.Error:
                pass
        raise
    finally:
        dst_con.close()
        src_con.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--edition", choices=wb_editions.ids(), default="cn")
    ap.add_argument("--from", dest="srcs", nargs="+", default=None)
    ap.add_argument("--to", dest="dst", default=None)
    ap.add_argument("--all-to", dest="all_to", default=None)
    ap.add_argument("--cross-from", dest="cross_src", default=None)
    ap.add_argument("--cross-to", dest="cross_dst", default=None)
    ap.add_argument("--from-edition", choices=wb_editions.ids(), default=None)
    ap.add_argument("--to-edition", choices=wb_editions.ids(), default=None)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--stats", action="store_true")
    ap.add_argument("--stats-all", action="store_true")
    args = ap.parse_args()

    if args.stats_all:
        out = {"ok": True, "editions": {}}
        for ed in wb_editions.ids():
            try:
                con = connect_readonly(ed)
                try:
                    columns = {row[1] for row in con.execute("PRAGMA table_info(sessions)")}
                    ts_col = "updated_at" if "updated_at" in columns else "created_at"
                    where = "deleted_at IS NULL" if "deleted_at" in columns else "1 = 1"
                    accounts = {}
                    for row in con.execute(
                        "SELECT user_id, COUNT(*) c, MAX(%s) ts FROM sessions WHERE %s GROUP BY user_id"
                        % (ts_col, where)
                    ):
                        if row["user_id"]:
                            accounts[row["user_id"]] = {"sessions": row["c"], "last": row["ts"] or 0}
                    out["editions"][ed] = accounts
                finally:
                    con.close()
            except Exception as e:
                out["editions"][ed] = {"error": str(e)}
        print(json.dumps(out, ensure_ascii=False))
        return

    if args.stats:
        collect_stats(args.edition)
        return

    if args.cross_src or args.cross_dst:
        if not (args.cross_src and args.cross_dst and args.from_edition and args.to_edition):
            raise SystemExit("跨版本导入需要 --cross-from/--cross-to/--from-edition/--to-edition")
        src = resolve_uid(args.cross_src, args.from_edition)
        if not src:
            raise SystemExit("[错误] 无法确定源账号：%s" % args.cross_src)
        dst = resolve_uid(args.cross_dst, args.to_edition)
        if not dst:
            raise SystemExit("[错误] 无法确定目标账号：%s" % args.cross_dst)
        if not args.dry_run:
            print("[备份] %s" % backup_db(args.to_edition, "cross_%s_to_%s" % (src[:8], dst[:8])))
        migrate_cross(args.from_edition, args.to_edition, src, dst, args.dry_run)
        return

    if args.all_to:
        dst = resolve_uid(args.all_to, args.edition)
        if not dst:
            raise SystemExit("[错误] 无法确定目标账号（前缀不唯一或不存在）：%s" % args.all_to)
        srcs = [uid for uid in all_user_ids(args.edition) if uid != dst]
    elif args.srcs:
        dst = resolve_uid(args.dst, args.edition)
        if not dst:
            raise SystemExit("[错误] 无法确定目标账号（前缀不唯一或不存在）：%s" % args.dst)
        srcs = []
        for value in args.srcs:
            uid = resolve_uid(value, args.edition)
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
        print("[备份] %s" % backup_db(args.edition, tag))

    total = 0
    for src in srcs:
        try:
            total += migrate(src, dst, args.dry_run, args.edition)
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
    except Exception as exc:
        print("[错误] %s" % exc)
        sys.exit(1)
