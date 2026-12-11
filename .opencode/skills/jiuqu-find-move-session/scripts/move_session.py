#!/usr/bin/env python3
"""Move an opencode session into a target project directory.

Uses the official HTTP API:
    POST /api/session/{sessionID}/move   body: {"directory": "<abs path>"}

Usage:
    python3 move_session.py ses_xxx /home/jiuqu
    python3 move_session.py ses_xxx ~/some/project --dry-run
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def opencode(args: list[str]) -> subprocess.CompletedProcess[str]:
    exe = os.environ.get("OPENCODE_BIN", "opencode")
    return subprocess.run([exe, *args], capture_output=True, text=True)


def get_session(session_id: str) -> dict | None:
    result = opencode(["api", "session.get", "--param", f"sessionID={session_id}"])
    if result.returncode != 0:
        raise RuntimeError(
            result.stderr.strip() or f"opencode api exited {result.returncode}"
        )
    payload = json.loads(result.stdout or "{}")
    return payload.get("data")


def move_session(session_id: str, directory: str) -> None:
    body = json.dumps({"directory": directory})
    result = opencode(
        [
            "api",
            "session.move",
            "--param",
            f"sessionID={session_id}",
            "--data",
            body,
        ]
    )
    if result.returncode != 0:
        raise RuntimeError(
            result.stderr.strip() or f"opencode api exited {result.returncode}"
        )
    if result.stdout.strip():
        eprint(result.stdout.strip())


def current_directory(session: dict) -> str | None:
    return (session.get("location") or {}).get("directory")


def main() -> None:
    parser = argparse.ArgumentParser(description="把 opencode session 移动到指定目录")
    parser.add_argument("session_id", help="例如 ses_xxx")
    parser.add_argument("directory", help="目标绝对路径（支持 ~）")
    parser.add_argument("--dry-run", action="store_true", help="只预览，不执行")
    args = parser.parse_args()

    target = os.path.realpath(os.path.expanduser(args.directory))
    if not os.path.isabs(target):
        raise SystemExit(f"目标必须是绝对路径: {target}")
    if not os.path.isdir(target):
        raise SystemExit(f"目标目录不存在: {target}（先用 mkdir -p 创建）")

    session = get_session(args.session_id)
    if not session:
        raise SystemExit(f"找不到 session: {args.session_id}")

    current = current_directory(session)
    print(f"session   {session.get('id')}")
    print(f"title     {session.get('title')}")
    print(f"from      {current or '-'}")
    print(f"to        {target}")

    if current == target:
        print("\n已在目标目录，无需移动。")
        return

    if args.dry_run:
        print("\n[dry-run] 未执行移动。")
        return

    move_session(args.session_id, target)

    # Verify against the server instead of trusting the 204.
    verified = get_session(args.session_id)
    now = current_directory(verified or {})
    if now != target:
        raise SystemExit(f"移动后复核失败：当前目录仍为 {now!r}，请稍后重试。")

    print("\n已移动并复核成功。恢复会话：")
    print(f"  cd {target}")
    print(f"  opencode --session {args.session_id}")


if __name__ == "__main__":
    main()
