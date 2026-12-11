# 排查参考

## 为什么列表里看不到

`opencode session list` 是项目级命令，按当前目录匹配 project。session 数据保存在全局数据库
`~/.local/share/opencode/opencode.db`（可用 `opencode debug paths` 确认），所以“消失”通常只是
启动目录不同。

判断方法：

```bash
cd /home/jiuqu
opencode session list            # 看不到
python3 scripts/find_session.py --all   # 全局能看到
```

## 全局查询的两条路

1. HTTP API（首选）
   ```bash
   opencode api session.list --param order=desc --param limit=200
   ```
   返回 `{"data": [...], "cursor": {...}}`，每条含 `id / title / location.directory / time`。
   翻页用 `--param cursor=<cursor.next>`。
2. SQLite 只读（服务不可用时）
   ```python
   sqlite3.connect("file:~/.local/share/opencode/opencode.db?mode=ro", uri=True)
   select id, project_id, directory, title, time_created, time_updated from session_v2
   ```
   只读，不要写。

## 补充线索

- 用户当时输入的 prompt 会记录在 `~/.local/state/opencode/prompt-history.jsonl`。
- 首条用户消息在 `session_message` 表（`type = 'user'`），`python3 scripts/find_session.py --details <id>` 可直接看。
- `session_v2.parent_id` 非空的子 session 不会出现在 CLI 的顶层列表里，但 API/DB 能查到。

## 移动失败

- `404 SessionNotFoundError`：id 写错，或该 session 已被删除。
- `400 InvalidRequestError`：`directory` 不是绝对路径，或目录不存在。
- 返回 204 但复核目录没变：session 处于 busy，移动在 delivery boundary 生效；等几秒重试
  `session.get`，不要反复强发或手改数据库。
- 目标目录属于另一个 project：移动接口会同时改 `project_id`，无需自己建 project。

## 常见误判

- **`tui.json` / `cli.json` 里没有 session 路径**：session 是数据，不是配置。
- **以为要复制文件**：移动只改 session 归属目录，代码文件不跟着走。
- **在错误目录执行 `--continue`**：`-c` 只续当前目录最近的 session，跨目录找回必须用
  `--session <id>`。
