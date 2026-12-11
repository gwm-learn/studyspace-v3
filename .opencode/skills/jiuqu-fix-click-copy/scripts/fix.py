#!/usr/bin/env python3
"""修复 opencode v2 TUI 的鼠标点击与复制粘贴配置。

用法：
    python3 fix.py                # 应用修复（幂等，保留其他配置）
    python3 fix.py --check        # 只检查
    python3 fix.py --dry-run      # 只预览
    python3 fix.py --copy-mode select   # 保留 opencode 自动复制

配置路径：
    $XDG_CONFIG_HOME/opencode/cli.json
    或 ~/.config/opencode/cli.json
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import re
import shutil
import sys
import time
from pathlib import Path

SCHEMA = "https://opencode.ai/v2/cli.json"
COPY_MODES = ("manual", "select")


def cli_config_path() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME")
    base = Path(xdg) if xdg else Path.home() / ".config"
    return base / "opencode" / "cli.json"


def _strip_jsonc(text: str) -> str:
    """兼容 JSONC：去掉字符串外的 //、/* */ 注释和尾逗号。"""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escaped = False

    while i < n:
        ch = text[i]

        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] not in "\r\n":
                i += 1
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue

        out.append(ch)
        i += 1

    joined = "".join(out)
    return re.sub(r",(\s*[}\]])", r"\1", joined)


def read_config(path: Path) -> dict:
    raw = path.read_text(encoding="utf-8-sig")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        try:
            data = json.loads(_strip_jsonc(raw))
        except json.JSONDecodeError as exc:
            raise ValueError(
                f"无法解析 {path}（第 {exc.lineno} 行第 {exc.colno} 列：{exc.msg}）。"
                "请先修复 JSON 语法，或手动把 mouse 改为 true。"
            ) from exc
    if not isinstance(data, dict):
        raise ValueError(f"{path} 的顶层必须是 JSON 对象。")
    return data


def snapshot(data: dict) -> dict:
    terminal = data.get("terminal")
    copy_mode = terminal.get("copy") if isinstance(terminal, dict) else None
    return {"mouse": data.get("mouse"), "terminal.copy": copy_mode}


def apply_fix(data: dict, copy_mode: str) -> dict:
    data = copy.deepcopy(data)
    if "$schema" not in data:
        data = {"$schema": SCHEMA, **data}
    data["mouse"] = True

    terminal = data.get("terminal")
    if not isinstance(terminal, dict):
        terminal = {}
    terminal["copy"] = copy_mode
    data["terminal"] = terminal
    return data


def format_value(value: object) -> str:
    if value is None:
        return "(未设置)"
    return repr(value)


def env_mouse_override() -> tuple[bool, object]:
    """返回 (环境变量是否设置, 其中的 mouse 值)。未设置 mouse 时为 None。"""
    raw = os.environ.get("OPENCODE_CLI_CONFIG_CONTENT")
    if not raw:
        return False, None
    try:
        override = json.loads(raw)
    except json.JSONDecodeError:
        return True, "(非法 JSON)"
    if isinstance(override, dict) and "mouse" in override:
        return True, override["mouse"]
    return True, None


def env_override_warning() -> None:
    raw = os.environ.get("OPENCODE_CLI_CONFIG_CONTENT")
    if not raw:
        return
    print("警告: 检测到 OPENCODE_CLI_CONFIG_CONTENT，它会在当前 shell 中覆盖 cli.json。")
    try:
        override = json.loads(raw)
    except json.JSONDecodeError:
        print("      该环境变量的内容不是合法 JSON，请检查。")
        return
    if isinstance(override, dict) and "mouse" in override:
        print(f"      其中的 mouse = {override['mouse']!r}，本次修复不会改变它。")
    print("      如需让本次修复生效，请 unset OPENCODE_CLI_CONFIG_CONTENT 后重新启动。")


def legacy_warning(path: Path) -> None:
    legacy = path.with_name("tui.json")
    if legacy.exists():
        print(f"提示: 检测到旧配置 {legacy}，但 cli.json 存在时它会被忽略。")
        print("      本技能不会修改 tui.json；如需迁移，请手动合并后删除。")
    if not path.exists():
        print(f"提示: {path} 不存在，将新建。")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="修复 opencode v2 TUI 的鼠标点击与复制粘贴配置。"
    )
    parser.add_argument("--check", action="store_true", help="只检查，不修改")
    parser.add_argument("--dry-run", action="store_true", help="只预览，不修改")
    parser.add_argument(
        "--copy-mode",
        choices=COPY_MODES,
        default="manual",
        help="terminal.copy 的值：manual（推荐，避免 WSL2 剪贴板 Bug）或 select",
    )
    args = parser.parse_args(argv)

    path = cli_config_path()

    try:
        exists = path.exists()
        original = read_config(path) if exists else {}
    except (OSError, ValueError) as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1

    before = snapshot(original)
    fixed = apply_fix(original, args.copy_mode)
    after = snapshot(fixed)

    print(f"配置文件: {path} ({'存在' if exists else '不存在'})")

    if args.check:
        print(f"  mouse          : {format_value(before['mouse'])}")
        print(f"  terminal.copy  : {format_value(before['terminal.copy'])}")
        env_override_warning()
        _env_set, env_mouse = env_mouse_override()

        if env_mouse is False:
            print("结论: 文件配置已开启，但 OPENCODE_CLI_CONFIG_CONTENT 把 mouse 覆盖为 false。")
            print("      当前 shell 里点击仍会失效；请 unset 该变量或把其中的 mouse 改为 true。")
            return 1

        ok = before["mouse"] is True
        if ok:
            print("结论: 鼠标捕获已开启。")
            if env_mouse is True:
                print("      注意：当前 mouse=true 来自环境变量，文件配置仍需 fix.py 持久化。")
        else:
            print("结论: 需要运行 fix.py 修复。")
        return 0 if ok else 1

    if args.dry_run:
        print("将修改为:")
        print(f"  mouse          : {format_value(before['mouse'])} -> true")
        print(
            f"  terminal.copy  : {format_value(before['terminal.copy'])} "
            f"-> {args.copy_mode!r}"
        )
        print("（--dry-run：未写入文件）")
        return 0

    if exists and before == after:
        print("已经是目标配置，无需修改。")
        print(f"  mouse          : {format_value(before['mouse'])}")
        print(f"  terminal.copy  : {format_value(before['terminal.copy'])}")
        env_override_warning()
        return 0

    backup: Path | None = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        if exists:
            stamp = time.strftime("%Y%m%d-%H%M%S")
            backup = path.with_name(f"cli.json.jiuqu-backup-{stamp}-{os.getpid()}")
            shutil.copy2(path, backup)
            os.chmod(backup, 0o600)

        tmp = path.with_name(f".cli.json.{os.getpid()}.tmp")
        tmp.write_text(
            json.dumps(fixed, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError as exc:
        print(f"错误: 写入失败：{exc}", file=sys.stderr)
        if backup:
            print(f"原配置备份仍在：{backup}", file=sys.stderr)
        return 1

    print("已修复:")
    print(f"  mouse          : {format_value(before['mouse'])} -> true")
    print(
        f"  terminal.copy  : {format_value(before['terminal.copy'])} "
        f"-> {args.copy_mode!r}"
    )
    if backup:
        print(f"原配置备份: {backup}")
    else:
        print("新建配置文件。")

    legacy_warning(path)
    env_override_warning()

    print()
    print("下一步:")
    print("  1) 回到 opencode：配置通常会热加载；若当前窗口无变化，退出后重新运行 opencode。")
    print("  2) 复制：Shift + 拖动选择，然后 Ctrl+Shift+C。")
    print("  3) 粘贴：Ctrl+Shift+V（若 Ctrl+V 超时，见 #67529）。")
    print("  4) 不要用普通拖选复制，WSL2 上可能清空剪贴板（#59664/#65913）。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
