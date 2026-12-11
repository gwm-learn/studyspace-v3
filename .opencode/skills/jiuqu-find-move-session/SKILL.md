---
name: Jiuqu Find Move Session
description: Find a lost opencode session that was started from an unknown directory and move it into a target project directory (opencode 找不到 session、session 消失、把 session 移到指定目录). Use when `opencode session list` does not show a session, when a session seems to have vanished after opencode was launched in another folder, or when the user asks to move or transfer a session to another directory. Covers global session discovery via the HTTP API or the read-only SQLite DB, matching by title/directory/time, and moving with `session.move` plus verification.
---

# Jiuqu Find Move Session

用于两类任务：

1. **找回 session**：用户记得跑过一个 opencode session，但现在 `opencode session list` 里找不到。
2. **移动 session**：把指定 session 移到另一个项目目录（例如从 `~/.config/opencode` 移到 `/home/jiuqu`）。

## 结论（先看这里）

- session 列表是**项目级**的：`opencode session list` 只列当前目录所属 project 的 session。在 A 目录启动的 session，在 B 目录里看不到，但数据一直存在。
- **全局查询**用 `opencode api session.list`（`GET /api/session`），它跨 project 返回，带 `location.directory`、`title`、`time`。
- **移动**用 `opencode api session.move`（`POST /api/session/{sessionID}/move`），请求体 `{"directory": "<绝对路径>"}`，成功返回 204。这是官方接口，**不要手改数据库**。
- 移动只改 session 归属的 project/directory，**不复制文件**；历史消息、工具调用记录全部保留。
- `opencode api` 会自动连接（必要时拉起）后台服务；只有服务不可用时才退回**只读** SQLite。

## 工作流

### 1. 定位数据目录（可选）

```bash
opencode debug paths
```

关注 `config`、`data`、`db` 三行。

### 2. 搜索 session

按标题关键词（最常用）：

```bash
python3 scripts/find_session.py --search Dockerfile
```

列出全部（默认最新 50 条，`--all` 翻页取全部）：

```bash
python3 scripts/find_session.py --all
```

按启动目录或时间过滤：

```bash
python3 scripts/find_session.py --directory ~/.config/opencode
python3 scripts/find_session.py --since 2h
python3 scripts/find_session.py --archived
```

查看某条 session 的详情和首条用户消息：

```bash
python3 scripts/find_session.py --details ses_xxx
```

输出为 TSV：`id  更新时间  启动目录  标题`，可直接 grep。
服务不可用时可加 `--db` 改为只读查询数据库。

### 3. 确认身份

用 `id` + `title` + `directory` + 时间与用户核对。若标题记不清，用 `--details` 看首条用户消息，或查 `~/.local/state/opencode/prompt-history.jsonl`。

### 4. 移动 session

```bash
python3 scripts/move_session.py <sessionID> /home/jiuqu
```

- 目标目录必须是已存在的绝对路径，脚本会规范化 `~` 并检查。
- 已在目标目录时直接返回，幂等。
- `--dry-run` 只预览不执行。
- 成功后脚本会自动 `session.get` 复核，并打印恢复命令。

### 5. 验证并告知用户

```bash
cd /home/jiuqu && opencode session list
```

恢复旧会话：

```bash
opencode --session <sessionID> /home/jiuqu
# 或
cd /home/jiuqu && opencode -s <sessionID>
```

### 6. 备份技能（维护本技能时）

本技能同时保留一份备份：

```bash
mkdir -p /home/jiuqu/skill
rsync -a --delete ~/.config/opencode/skills/jiuqu-find-move-session/ /home/jiuqu/skill/jiuqu-find-move-session/
```

## 边界

- **不手改数据库**。`session_v2` 的 `project_id`/`directory` 看似能直接 UPDATE，但会绕过 event/inbox 与正在运行的服务，只允许 `--db` 只读查询。
- **不复制/移动工作区文件**。session 换目录后，模型上下文指向新目录；原目录里的代码不会跟着走，需要提醒用户。
- **不删除 session**。删除属于破坏性操作，须用户明确要求并用 `opencode session delete`。
- 对 `busy` 状态的 session 调用 move，接口会在 deliverly boundary 生效，可能不是立即完成；复核失败时稍后重试，不要重复强改。
- 版本相关：`session.move` 与 `session.list` 属于 opencode v2 HTTP API；v1 或接口缺失时用 `--db` 只读定位，并改用 `opencode --session` 续跑。

## 文件

- `scripts/find_session.py` — 跨目录搜索 / 详情。
- `scripts/move_session.py` — 移动并复核。
- `references/troubleshooting.md` — 找不到、移动失败、常见误判。
