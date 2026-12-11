# 排错参考：opencode 点击 / 复制粘贴

## 1. 配置到底读哪个文件

opencode v2 的 TUI 配置只读全局文件：

```
$XDG_CONFIG_HOME/opencode/cli.json
# 未设置 XDG_CONFIG_HOME 时：
~/.config/opencode/cli.json
```

- **没有项目级 CLI 配置**。
- `tui.json` 只在 `cli.json` 不存在时被一次性迁移。`cli.json` 存在后，改 `tui.json` 不会生效。
- `OPENCODE_CLI_CONFIG_CONTENT` 会在当前 shell 中覆盖 `cli.json`。排查时先看：

```bash
env | grep OPENCODE_CLI_CONFIG_CONTENT
```

如果它包含 `"mouse": false`，文件改得再对也没用。

## 2. 点击穿透的判定

- 点击后终端出现文本光标 / I-beam / 拖选高亮 → 鼠标事件根本没进 opencode。
- 键盘正常、界面正常渲染 → 不是进程卡死。
- 检查配置：

```bash
python3 scripts/fix.py --check
```

正确值：

```json
"mouse": true
```

默认就是 true；只有显式 `false` 才会关闭。

### 2.1 手动修复

```json
{
  "$schema": "https://opencode.ai/v2/cli.json",
  "mouse": true,
  "terminal": {
    "copy": "manual"
  }
}
```

保留其他字段。修改后 TUI 通常热加载；若当前窗口无变化，退出重开。

### 2.2 验证 opencode 是否真的发送鼠标序列

```bash
python3 scripts/probe-mouse.py
```

成功时会看到：

```
?1000h ?1002h ?1003h ?1006h
```

没有的话，优先检查 `mouse`、环境变量覆盖、opencode 版本（必须 v2）。

## 3. 复制粘贴为什么“开启鼠标后就不行了”

终端里鼠标只能有一个主人：

- opencode 捕获鼠标后，普通拖动会被 opencode 当成选择/拖动事件，终端不再做原生选择。
- 终端原生选择要用 **Shift + 拖动** 强制绕过（xterm/终端约定）。
- 粘贴是键盘事件，不受鼠标捕获影响，用 `Ctrl+Shift+V`。

### 3.1 按终端操作

| 终端 | 复制 | 粘贴 |
|---|---|---|
| Windows Terminal | `Shift + 拖动` → `Ctrl+Shift+C` | `Ctrl+Shift+V`（部分版本 `Ctrl+V` 也可） |
| MobaXterm | `Shift + 拖动` → `Ctrl+Shift+C` 或右键菜单 | `Shift+Insert` / `Ctrl+Shift+V` / 右键菜单 |
| VS Code 终端 | `Shift + 拖动`（不行试 `Alt + 拖动`）→ `Ctrl+Shift+C` | `Ctrl+Shift+V` |

### 3.2 已知 WSL2 剪贴板 Bug

- **#59664**：显示 “Copied to clipboard”，但剪贴板实际没内容。
- **#65913**：TUI 内拖选后 Windows 剪贴板被清空；`Get-Clipboard -Raw` 为空。
- **#67529**：WSL2 + Windows Terminal，`Ctrl+V` 报 `Clipboard read timed out`。
- **#51056**：鼠标捕获下拖选可能卡死 TUI（部分终端，OSC 52 的 ST/BEL 兼容问题）。
- **#48004**：鼠标捕获时 Windows Terminal 右键粘贴被应用接管。

因此：

- `terminal.copy: "manual"`，避免普通拖选自动写剪贴板。
- 复制用 `Shift + 拖动` + `Ctrl+Shift+C`。
- 粘贴用 `Ctrl+Shift+V`。
- 不要在 TUI 内普通拖选复制。

## 4. 点击仍然无效时的诊断

### 4.1 清理终端残留鼠标模式

```bash
printf '\033[?1000l\033[?1002l\033[?1003l\033[?1006l'
```

然后重新启动 opencode。

### 4.2 确认鼠标事件是否到达 opencode

```bash
OTUI_STDIN_LOG=/tmp/otui-stdin.log opencode --print-logs --log-level debug
# 点击几个区域后退出
grep -a $'\x1b\[<' /tmp/otui-stdin.log | head
```

- 有 `ESC[<...M` → 事件已到达，问题在 TUI 命中测试；
- 没有 → 终端/PTY 没发事件，检查终端鼠标设置、WSL/ConPTY、或换 Windows Terminal。

### 4.3 终端能力自检

```bash
printf '\033[?1000h\033[?1006h'; cat -v; printf '\033[?1000l\033[?1006l'
```

点击/拖动时看到 `^[[<0;...M` 说明终端支持鼠标上报。

## 5. 版本

```bash
opencode --version
```

本技能面向 opencode v2.x（编写时最新稳定版 2.4.5）。v1 的配置位置不同，不适用。

## 6. 回滚

`fix.py` 会生成：

```
cli.json.jiuqu-backup-<时间戳>-<pid>
```

回滚：

```bash
cp ~/.config/opencode/cli.json.jiuqu-backup-XXXXXXXX ~/.config/opencode/cli.json
```

（Windows 路径使用 `$XDG_CONFIG_HOME/opencode/` 时自行替换目录。）

## 7. 滚轮

滚轮问题不在本技能范围：

- **#64154**：滚轮总是滚输入框，正文不滚（截至 2.4.5 未修复）。
- 临时用 `PageUp` / `PageDown`，或 `Ctrl+Alt+U` / `Ctrl+Alt+D` 半页。
- VS Code 终端还叠加 xterm.js 吞滚轮的问题（#42501），可换 Windows Terminal 验证。

## 8. Issue 链接

- https://github.com/anomalyco/opencode/issues/64154
- https://github.com/anomalyco/opencode/issues/59664
- https://github.com/anomalyco/opencode/issues/65913
- https://github.com/anomalyco/opencode/issues/67529
- https://github.com/anomalyco/opencode/issues/51056
- https://github.com/anomalyco/opencode/issues/48004
- https://github.com/anomalyco/opencode/issues/42501
