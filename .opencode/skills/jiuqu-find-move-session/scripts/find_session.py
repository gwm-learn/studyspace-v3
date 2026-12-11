#!/usr/bin/env python3
"""Find opencode sessions across ALL project directories.

Why this exists: `opencode session list` is project-scoped, so a session
started in another folder looks "lost". This script queries the global HTTP
API (`session.list`), or reads the SQLite DB read-only as a fallback.

Usage:
    python3 find_session.py --search Dockerfile
    python3 find_session.py --all
    python3 find_session.py --directory ~/.config/opencode --since 2h
    python3 find_session.py --details ses_xxx
    python3 find_session.py --db --all          # server-less fallback
    python3 find_session.py --all --json
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
import time


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def opencode(args: list[str]) -> subprocess.CompletedProcess[str]:
    exe = os.environ.get("OPENCODE_BIN", "opencode")
    return subprocess.run([exe, *args], capture_output=True, text=True)


def db_path() -> str:
    try:
        result = opencode(["debug", "paths"])
        for line in result.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0] == "db":
                return parts[1]
    except Exception:
        pass
    data_home = os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share"))
    return os.path.join(data_home, "opencode", "opencode.db")


def fmt_time(ms: int | None) -> str:
    if not ms:
        return "-"
    try:
        if ms > 10**12:
            ms /= 1000
        return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(ms))
    except Exception:
        return str(ms)


def parse_since(text: str) -> int:
    """Return an epoch-ms lower bound from things like 30m / 2h / 3d."""
    match = re.fullmatch(r"\s*(\d+)\s*([smhdw])\s*", text)
    if not match:
        raise SystemExit(f"--since 需要形如 30m / 2h / 3d，收到: {text!r}")
    amount, unit = int(match.group(1)), match.group(2)
    seconds = amount * {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}[unit]
    return int((time.time() - seconds) * 1000)


def api_list(
    limit: int,
    order: str,
    search: str | None,
    directory: str | None,
    archived: bool | None,
    all_pages: bool,
) -> list[dict]:
    items: list[dict] = []
    cursor: str | None = None
    remaining = None if all_pages else limit
    while True:
        params = ["--param", f"order={order}"]
        if remaining is not None:
            params += ["--param", f"limit={remaining}"]
        if search:
            params += ["--param", f"search={search}"]
        if directory:
            params += ["--param", f"directory={directory}"]
        if archived is not None:
            params += ["--param", f"archived={'true' if archived else 'false'}"]
        if cursor:
            params += ["--param", f"cursor={cursor}"]

        result = opencode(["api", "session.list", *params])
        if result.returncode != 0:
            raise RuntimeError(
                result.stderr.strip() or f"opencode api exited {result.returncode}"
            )
        try:
            payload = json.loads(result.stdout)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"无法解析 session.list 输出: {exc}") from exc

        page = payload.get("data") or []
        items.extend(page)
        if remaining is not None:
            remaining -= len(page)
            if remaining <= 0:
                break
        if not all_pages:
            break
        cursor = (payload.get("cursor") or {}).get("next")
        if not cursor or not page or len(items) >= 10000:
            break
    return items


def db_connect() -> sqlite3.Connection:
    path = db_path()
    if not os.path.exists(path):
        raise SystemExit(f"数据库不存在: {path}")
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    return con


def db_list(
    search: str | None,
    directory: str | None,
    archived: bool | None,
    since_ms: int | None,
) -> list[dict]:
    con = db_connect()
    query = (
        "select id, project_id, directory, title, time_created, time_updated, "
        "time_archived from session_v2 where 1=1"
    )
    params: list[object] = []
    if search:
        query += " and lower(title) like ?"
        params.append(f"%{search.lower()}%")
    if directory:
        query += " and directory = ?"
        params.append(directory)
    if archived is not None:
        query += " and time_archived is " + ("not null" if archived else "null")
    if since_ms is not None:
        query += " and time_updated >= ?"
        params.append(since_ms)
    query += " order by time_updated desc"

    rows = con.execute(query, params).fetchall()
    return [
        {
            "id": r["id"],
            "projectID": r["project_id"],
            "title": r["title"],
            "location": {"directory": r["directory"]},
            "time": {"created": r["time_created"], "updated": r["time_updated"]},
        }
        for r in rows
    ]


def db_snippet(session_id: str, width: int = 240) -> str | None:
    try:
        con = db_connect()
        row = con.execute(
            "select data from session_message "
            "where session_id = ? and type = 'user' "
            "order by time_created asc limit 1",
            (session_id,),
        ).fetchone()
    except Exception:
        return None
    if not row:
        return None
    try:
        data = json.loads(row["data"])
    except Exception:
        return str(row["data"])[:width]
    text = (data.get("text") or "").strip().replace("\n", " ")
    return text[:width] if text else None


def details(session_id: str) -> None:
    try:
        result = opencode(["api", "session.get", "--param", f"sessionID={session_id}"])
        if result.returncode != 0:
            raise RuntimeError(result.stderr.strip())
        data = (json.loads(result.stdout) or {}).get("data")
    except Exception as exc:
        eprint(f"[api 失败，改用数据库] {exc}")
        con = db_connect()
        row = con.execute(
            "select * from session_v2 where id = ?", (session_id,)
        ).fetchone()
        if not row:
            raise SystemExit(f"找不到 session: {session_id}")
        data = {
            "id": row["id"],
            "projectID": row["project_id"],
            "title": row["title"],
            "location": {"directory": row["directory"]},
            "time": {"created": row["time_created"], "updated": row["time_updated"]},
        }
    if not data:
        raise SystemExit(f"找不到 session: {session_id}")

    print(f"id          {data.get('id')}")
    print(f"title       {data.get('title')}")
    print(f"project     {data.get('projectID')}")
    print(f"directory   {(data.get('location') or {}).get('directory')}")
    print(f"created     {fmt_time((data.get('time') or {}).get('created'))}")
    print(f"updated     {fmt_time((data.get('time') or {}).get('updated'))}")
    snippet = db_snippet(session_id)
    if snippet:
        print(f"first-ask   {snippet}")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="跨项目目录搜索 opencode session（解决 session 找不到的问题）"
    )
    parser.add_argument("--search", "-s", help="标题关键词（不区分大小写）")
    parser.add_argument("--directory", "-d", help="只列该启动目录的 session")
    parser.add_argument("--since", help="只列最近更新的，例如 30m / 2h / 3d")
    parser.add_argument("--archived", action="store_true", help="只列已归档")
    parser.add_argument("--include-archived", action="store_true", help="包含已归档")
    parser.add_argument("--all", action="store_true", help="翻页取全部（默认取最新 50）")
    parser.add_argument("--limit", "-n", type=int, default=50, help="最多显示多少条")
    parser.add_argument("--json", action="store_true", help="输出 JSON")
    parser.add_argument("--db", action="store_true", help="只读查询 SQLite（服务不可用时）")
    parser.add_argument("--details", metavar="SESSION_ID", help="查看单条 session 详情")
    args = parser.parse_args()

    if args.details:
        details(args.details)
        return

    archived = True if args.archived else (None if args.include_archived else False)
    since_ms = parse_since(args.since) if args.since else None

    try:
        if args.db:
            raise RuntimeError("forced --db")
        items = api_list(
            limit=args.limit,
            order="desc",
            search=args.search,
            directory=os.path.expanduser(args.directory) if args.directory else None,
            archived=archived,
            all_pages=args.all,
        )
    except Exception as exc:
        eprint(f"[api 不可用，回退只读数据库] {exc}")
        items = db_list(
            search=args.search,
            directory=os.path.expanduser(args.directory) if args.directory else None,
            archived=archived,
            since_ms=since_ms,
        )

    if since_ms is not None:
        items = [i for i in items if (i.get("time") or {}).get("updated", 0) >= since_ms]
    if not args.all:
        items = items[: args.limit]

    if args.json:
        print(json.dumps(items, ensure_ascii=False, indent=2))
        return

    if not items:
        eprint("没有匹配的 session。试试 --all、去掉过滤条件，或 --include-archived。")
        return

    print("id\tupdated\tdirectory\ttitle")
    for item in items:
        location = (item.get("location") or {}).get("directory", "")
        updated = fmt_time((item.get("time") or {}).get("updated"))
        print(f"{item.get('id')}\t{updated}\t{location}\t{item.get('title') or ''}")


if __name__ == "__main__":
    main()
