#!/usr/bin/env python3
"""实际验证 opencode 启动时是否会启用终端鼠标捕获。

会在一个临时 PTY 中启动 `opencode --standalone`，捕获约 6 秒输出，
检查是否出现 ?1000h / ?1002h / ?1003h / ?1006h 鼠标序列。

用法：
    python3 probe-mouse.py
    python3 probe-mouse.py --seconds 8
"""

from __future__ import annotations

import argparse
import fcntl
import os
import pty
import re
import select
import signal
import struct
import sys
import termios
import time

MOUSE_SEQ_RE = re.compile(rb"\x1b\[\?(1000|1002|1003|1006)[hl]")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--seconds",
        type=float,
        default=6.0,
        help="启动后观察多少秒（默认 6）",
    )
    args = parser.parse_args()

    env = os.environ.copy()
    env.setdefault("TERM", "xterm-256color")
    env.setdefault("COLORTERM", "truecolor")

    override = env.pop("OPENCODE_CLI_CONFIG_CONTENT", None)
    if override is not None:
        print("提示: 已临时移除 OPENCODE_CLI_CONFIG_CONTENT，以便验证 cli.json 文件配置。")

    try:
        pid, fd = pty.fork()
    except OSError as exc:
        print(f"无法创建 PTY: {exc}", file=sys.stderr)
        return 1

    if pid == 0:  # child
        try:
            os.execvpe("opencode", ["opencode", "--standalone"], env)
        finally:
            os._exit(127)

    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))

    data = b""
    deadline = time.time() + max(1.0, args.seconds)
    try:
        while time.time() < deadline:
            readable, _, _ = select.select([fd], [], [], 0.2)
            if not readable:
                continue
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            data += chunk
    finally:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
        try:
            os.close(fd)
        except OSError:
            pass

    sequences = sorted({m.group(0).decode() for m in MOUSE_SEQ_RE.finditer(data)})
    has_basic = b"\x1b[?1000h" in data
    has_sgr = b"\x1b[?1006h" in data

    print(f"捕获字节数: {len(data)}")
    print("鼠标序列:", sequences or "（无）")

    if has_basic and has_sgr:
        print("结果: 成功。opencode 已启用终端鼠标捕获，点击应可用。")
        return 0

    print("结果: 未检测到完整的鼠标捕获序列。")
    if not data:
        print("      opencode 没有产生输出：请确认 opencode 已安装且在 PATH 中。")
    else:
        print("      可能原因：")
        print("      - cli.json 的 mouse 仍为 false；运行 fix.py。")
        print("      - 当前 shell 的 OPENCODE_CLI_CONFIG_CONTENT 覆盖了配置。")
        print("      - opencode 版本不是 v2。")
        print("      输出开头:", repr(data[:300]))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
