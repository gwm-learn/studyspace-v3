#!/usr/bin/env python3
"""检查 opencode v2 的鼠标点击 / 复制粘贴配置是否已修复。

用法：
    python3 verify.py
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fix import (  # noqa: E402
    cli_config_path,
    env_mouse_override,
    env_override_warning,
    format_value,
    read_config,
    snapshot,
)


def opencode_version() -> str:
    try:
        result = subprocess.run(
            ["opencode", "--version"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        out = (result.stdout or result.stderr or "").strip()
        return out or "(无输出)"
    except FileNotFoundError:
        return "(未找到 opencode)"
    except subprocess.TimeoutExpired:
        return "(opencode --version 超时)"
    except OSError as exc:
        return f"(无法执行 opencode: {exc})"


def main() -> int:
    print("opencode 版本:", opencode_version())
    print()

    path = cli_config_path()
    print(f"配置文件: {path} ({'存在' if path.exists() else '不存在'})")

    if not path.exists():
        print("结论: 配置不存在，请先运行 fix.py")
        return 1

    try:
        data = read_config(path)
    except (OSError, ValueError) as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1

    values = snapshot(data)
    print(f"  mouse          : {format_value(values['mouse'])}")
    print(f"  terminal.copy  : {format_value(values['terminal.copy'])}")
    env_override_warning()
    print()

    file_ok = values["mouse"] is True
    _env_set, env_mouse = env_mouse_override()

    if env_mouse is False:
        print("结论: 文件配置已开启，但 OPENCODE_CLI_CONFIG_CONTENT 把 mouse 覆盖为 false。")
        print("      当前 shell 里点击仍会失效；请 unset 该变量或把其中的 mouse 改为 true。")
        return 1

    if file_ok:
        print("结论: 鼠标点击配置正确（mouse = true）。")
        print("      终端每次启动应发送 ?1000h/?1002h/?1003h/?1006h。")
        print("      可用 scripts/probe-mouse.py 实际验证启动序列。")
        if env_mouse is True:
            print("      注意：当前 mouse=true 来自环境变量，文件配置仍需 fix.py 持久化。")
    else:
        print("结论: mouse 不是 true，请运行 fix.py。")
        return 1

    print()
    print("复制粘贴速查:")
    print("  复制: Shift + 拖动选择 -> Ctrl+Shift+C")
    print("  粘贴: Ctrl+Shift+V（Ctrl+V 超时报错时尤其要用这个）")
    print("  注意: 不要用 opencode 内普通拖选复制（WSL2 剪贴板 Bug #59664/#65913）。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
