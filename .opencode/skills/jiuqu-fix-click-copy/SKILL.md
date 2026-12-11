---
name: Jiuqu Fix Click Copy
description: Fix opencode TUI mouse clicks and copy/paste on WSL2/Windows terminals (opencode 鼠标点击穿透、复制粘贴失效). Use when clicks show a terminal text cursor instead of activating the TUI, or when copy/paste breaks after enabling mouse capture. Applies cli.json mouse=true and terminal.copy=manual with backup; does not cover the separate wheel-scroll bug.
---

# Jiuqu Fix Click Copy

用于修复 opencode v2 TUI 的两个问题：

1. 鼠标点击穿透到终端：点击后出现文本光标 / I-beam，TUI 没有反应。
2. 开启鼠标捕获后复制粘贴失效：拖选后剪贴板为空，或 `Ctrl+V` 报 `Clipboard read timed out`。

## 结论（先看这里）

- v2 的鼠标开关在全局 `~/.config/opencode/cli.json`（或 `$XDG_CONFIG_HOME/opencode/cli.json`），**不是** `tui.json`。`cli.json` 存在时，`tui.json` 会被忽略。
- `mouse: false` 会关闭终端鼠标上报，点击和滚轮全部交给终端。
- `mouse: true` 后，终端鼠标归 opencode 所有；终端原生选择必须用 **Shift + 拖动**。
- WSL2 + v2.4.x 的“拖选自动复制”有 Bug，可能清空 Windows 剪贴板（#59664 / #65913），因此写明 `terminal.copy: "manual"`，复制改用终端原生方式。

## 工作流

### 1. 检查环境

```bash
opencode --version
echo "XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-}"
cat "${XDG_CONFIG_HOME:-$HOME/.config}/opencode/cli.json" 2>/dev/null || echo "cli.json 不存在"
env | grep OPENCODE_CLI_CONFIG_CONTENT || true
```

要求 opencode 为 v2.x；v1 不适用。

### 2. 应用修复

```bash
python3 scripts/fix.py
```

- 幂等：已经是目标配置时不会重复写入。
- 自动备份为 `cli.json.jiuqu-backup-<时间戳>-<pid>`。
- 保留 `theme`、`keybinds`、`terminal.title` 等无关字段。
- 默认 `terminal.copy: "manual"`。如果用户明确要求保留 opencode 的自动复制，可用 `--copy-mode select`。
- 只检查、不修改：`python3 scripts/fix.py --check`
- 预览改动：`python3 scripts/fix.py --dry-run`

### 3. 验证

```bash
python3 scripts/verify.py
```

可选验证（会启动一个约 6 秒的 `opencode --standalone`，检查启动时是否发送 `?1000h/?1002h/?1003h/?1006h`）：

```bash
python3 scripts/probe-mouse.py
```

### 4. 告知用户复制粘贴方式

- **复制**：`Shift + 拖动` 选择（Windows Terminal / MobaXterm / VS Code；VS Code 若不行可试 `Alt + 拖动`），然后 `Ctrl+Shift+C`。
- **粘贴**：`Ctrl+Shift+V`。若 `Ctrl+V` 报 `Clipboard read timed out`，那是 opencode 读剪贴板超时（#67529），继续用 `Ctrl+Shift+V`。
- **不要**在 opencode 里用普通拖选复制：WSL2 上可能清空剪贴板（#59664 / #65913），部分终端还可能卡死（#51056）。
- 鼠标捕获开启时，右键粘贴会被应用接管（#48004），不要依赖右键。

### 5. 配置何时生效

修改 `cli.json` 后 TUI 通常会自动热加载；如果当前窗口没有变化，退出并重新打开 opencode 即可。

### 6. 点击仍然无效时

阅读 `references/troubleshooting.md`，重点检查：

- 是否改错了 `tui.json`；
- `OPENCODE_CLI_CONFIG_CONTENT` 是否把 `mouse` 覆盖回 `false`；
- 终端是否有残留鼠标模式；
- 用 `OTUI_STDIN_LOG` 确认鼠标事件是否到达 opencode。

## 边界

- **不修复滚轮**：滚轮是另一个已知 Bug（#64154，滚轮被路由到输入框），本技能只负责点击和复制粘贴。滚轮临时用 `PageUp` / `PageDown`。
- 不修改 `tui.json`，不删除 `cli.json` 的其他字段。
- 不适用于 opencode v1。
