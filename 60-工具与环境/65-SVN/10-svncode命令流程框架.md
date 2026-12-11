---
title: svncode 命令流程框架
tags: [SVN, 脚本, 自动化, 命令行]
status: draft
updated: 2026-12-11
layer: 60-工具与环境/65-SVN
---

# svncode 命令流程框架

一句话结论：`svncode` 是“**一个公共底座 + 五个动作**”的 SVN 工作副本工具——所有子命令都建立在“先并行扫描出状态清单，再按清单精确执行”之上；只读命令输出清单，写命令先预览再按清单操作。

> 本篇定位：逐个说明 `co / st / clean / perm / upload` 的总体流程、关键分支与失败处理，以及它们共用的扫描、缓存、信号机制。
> 不覆盖：SVN 仓库/工作副本模型本身（见 [SVN 工作流与脚本化](./00-SVN工作流与脚本化.md)）、脚本语法细节（见 [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md)）。

## 目录

- [1 一句话模型](#s1)
- [2 速览](#s2)
- [3 结构与字段](#s3)
- [4 交互/流程](#s4)
- [5 状态机与定时器](#s5)
- [6 设计取舍与边界](#s6)
- [7 与相邻主题的关系](#s7)
- [名词解释](#名词解释)
- [8 参考与关联](#s8)

## 1 · 一句话模型

```text
svncode <子命令>
   │  解析参数 → 校验 → 定位工作副本根
   ▼
┌──────────────── 公共底座 ────────────────┐
│ 并行状态扫描 · 状态缓存 · 进度显示         │
│ 信号/临时目录清理 · sudo 凭据 · 提交重试   │
└───────────────────┬──────────────────────┘
                    ▼
        svn CLI / 工作副本 .svn / ~/.cache/svncode
```

三个关键认知：

1. **清单驱动**：`clean` 与 `upload` 都先拿到一份状态清单，再按清单回滚/删除/添加；执行范围由扫描结果决定，不靠“对根目录一把梭”。
2. **写操作可预览**：`clean` 有 `--dry-run`，`upload` 有 `--dry-run`；`--yes` 才真正落盘。
3. **能力下沉**：切分扫描、缓存、信号清理、进度条只在底座实现一次，子命令只描述“要做什么”。

## 2 · 速览

| 项 | 内容 |
| --- | --- |
| 所属层/领域 | 开发工具 / 版本控制自动化 |
| 核心对象 | 工作副本、状态清单（status cache）、临时任务目录 |
| 关键参数 | `--jobs`、`--dry-run`、`--yes`、`--purge`、`--batch`、`-p` |
| 典型场景 | 大工作副本的快速状态、按清单清理、批量 add/commit、属主修复 |
| 脚本位置 | `60-工具与环境/65-SVN/svncode` |

## 3 · 结构与字段

### 3.1 子命令一览

| 子命令 | 类型 | 作用 | 主要参数 | 写操作 |
| --- | --- | --- | --- | --- |
| `co` | 写 | checkout 工作副本，失败 cleanup 后重试 | `-r -l -u -p --retries --depth` | 磁盘 |
| `st` | 读 | 并行扫描并输出状态清单 | `-p --jobs --refresh --limit --maxdepth` | 仅缓存 |
| `clean` | 写 | 回滚改动/删除未版本化项/恢复属主 | `-c -t -a --purge --keep --fix-perm --dry-run --yes` | 磁盘 |
| `perm` | 写 | 递归恢复属主/属组 | `-p -f -u -g -j --dry-run --sudo-password-stdin` | 属主 |
| `upload` | 写 | 未版本化内容 add 后提交 | `<路径>... -u -m --batch --skip --no-update --dry-run` | 仓库 |

图 04 给出分层关系：子命令只表达语义，扫描与写操作都落到公共底座。

![图 04 · svncode 命令分层与公共底座](images/图04-svncode命令分层.svg)

**读图**：最上层是 5 个子命令，彼此不调用；中间是公共底座（扫描、缓存、信号、进度）；最下层是 svn CLI、工作副本与缓存目录。箭头方向表示依赖，不代表执行顺序。

> 图源：`images/图04-svncode命令分层.svg`

### 3.2 公共底座组件

| 组件 | 关键函数/变量 | 作用 | 边界 |
| --- | --- | --- | --- |
| 参数解析 | 各 `cmd_*` 的 `while case` | 统一 `--long/-s` 风格、数值校验 | 未知参数直接报错退出 |
| WC 根定位 | `wc_root_of` / `wc_root_for_any` | 版本化路径用 `svn info`；未版本化路径逐级向上找 | 目标不在任何 WC 内则报错 |
| 目录代价统计 | `build_dir_counts` | 一次 `find` 得到每目录“文件数 + 4×目录数” | 排除 `.svn` |
| 切分 | `split_node` | 超过阈值继续下拆，否则生成任务 | 未版本化目录不进入 |
| 并行执行 | `run_tasks` + `xargs -P` | 每个任务一条 `svn status` | 任务失败会记录并告警 |
| 状态缓存 | `cache_file_for` | key = WC 根 + 相对路径 + 模式 | 默认 TTL 600 s |
| 进度监控 | `run.<idx>` / `done.<idx>` | 统计完成数、运行数、当前目录 | 子进程退出即停 |
| 信号清理 | `cleanup_all` / `kill_tree` | 停监控、杀任务树、删临时目录 | INT/TERM/EXIT 均生效 |

### 3.3 状态清单与缓存

- **清单格式**：就是 `svn status` 原始行，按固定列解析（第 1 列状态、第 9 列起路径），路径含空格也安全。
- **缓存模式**：`full`（全量）、`changed`（`-q`，只看修改）、`full-ni` / `changed-ni`（`--no-ignore`，含 `svn:ignore`）。
- **临时目录**：`/tmp/svncode.XXXXXX`，内含 `tasks.list`、`job.*`（任务输出）、`run.*`/`done.*`（进度）、`dircount`。
- **失效时机**：`clean` 执行后、`upload` 提交后主动删除该目标的缓存；`--refresh` 强制重扫。

## 4 · 交互/流程

### 4.1 `st` · 并行状态扫描

流程：定位 WC 根 → 统计目录代价 → 递归切分 → LPT 排序 → `xargs -P` 并行 `svn status` → 合并去重 → 写缓存并输出。

![图 06 · st（并行状态扫描）的流程](images/图06-st流程.svg)

**读图**：1→7 从上往下。第 2 步决定“继续下拆还是生成任务”，第 4 步把大任务排前面，第 5 步并行执行，最终产出缓存与屏幕输出。

> 图源：`images/图06-st流程.svg`

异常分支：

- 某任务 `svn status` 失败：记录 `TASKFAIL` 并继续，最后汇总告警；结果可能不完整。
- 被 Ctrl-C/kill：`cleanup_all` 杀掉任务树与监控，删临时目录；不会留下半截进度。

### 4.2 `clean` · 按清单回滚/删除/修复属主

![图 07 · clean 的流程](images/图07-clean流程.svg)

**读图**：1→3 只读，第 4 步是预览出口（`--dry-run` 在这里结束），第 5 步确认，6→7 才写盘，第 8 步收尾。

> 图源：`images/图07-clean流程.svg`

```text
解析参数(-c/-t/-a, --purge, --keep, --dry-run, --yes)
  → 扫描(复用 st，-c 用 changed 模式)
  → 按状态分两堆：改动(chgs)、未版本化(dels，--purge 时含 I)
  → dry-run? 打印数量与样例后返回
  → 需要确认? 提示 y/N（非交互必须 --yes）
  → svn revert --depth empty --targets <改动清单>
  → rm -rf 未版本化项（--keep 过滤；-f 时 sudo -n 重试）
  → 失效缓存并重扫（--no-rescan 可跳过）
  → --fix-perm 时调用 perm
```

关键点：

- 回滚**只针对扫描到的路径**，不是 `svn revert -R .`；预览数量与实际执行数量一致。
- `--purge` 把 `svn:ignore` 的内容也纳入删除；`--keep` 用前缀匹配保留（如 `build_dir,feeds`）。
- 删除失败才升级到 sudo，不会一开始就要 root。

### 4.3 `upload` · add + commit

![图 09 · upload（add + commit）的流程](images/图09-upload流程.svg)

**读图**：1→8 从上往下。1→4 只做定位与扫描，5→7 是 add/过滤/提交，第 8 步收尾；异常分支写在底部说明框。

> 图源：`images/图09-upload流程.svg`

```text
目标转绝对路径 → 找 WC 根
  → 并行扫描(普通模式或 -u 的 --no-ignore 模式)
  → 从清单取 ?（-u 时含 I）→ 过滤 --skip 模式
  → 逐项 svn add --depth infinity（-u 追加 --no-ignore --force）
  → 解析 add 的 A 输出：命中跳过规则的 svn revert 撤销
  → added 按路径排序（父目录先于子文件）
  → 超过 --batch 则分批提交（--targets + --depth empty）
  → 提交目标剩余改动（--force-log，失败 cleanup + 退避重试）
  → svn update（--no-update 可关）→ 失效缓存
```

参数形式是“路径 + 开关”：`svncode upload <路径>...`，`-u` 表示连 `svn:ignore` 的内容也加。

异常分支：

| 场景 | 处理 |
| --- | --- |
| 分批提交因父目录未入库失败 | 回退为整体提交一次，成功则跳过后续批次 |
| 提交信息与路径同名（E205005） | 统一 `--force-log` |
| 网络/锁失败 | `svn cleanup` + 2 s/4 s 退避，最多 3 次 |
| 路径含 `@`（peg revision） | 追加空 peg 后缀 `@` |
| 目标内含嵌套工作副本（有 `.svn`） | 跳过该子树并告警，其余文件照常提交；避免 `svn add` 中途失败留下半截状态 |

### 4.4 `perm` · 恢复属主

![图 08 · perm 的流程](images/图08-perm流程.svg)

**读图**：第 3 步先直接 `chown`；第 4 步判断，成功即结束，失败才走 5→6 的提权分支。大多数场景不需要 root。

> 图源：`images/图08-perm流程.svg`

```text
解析(-p 递归 / -f 单文件，-u/-g，-j 并行，--dry-run)
  → dry-run? 打印将执行的 chown
  → 先直接 chown（文件本来就属于当前用户时不需要 sudo）
  → 失败才 ensure_sudo：root / NOPASSWD / --sudo-password-stdin / SVNCODE_SUDO_PASSWORD
  → 递归时按顶层目录分片并行 chown -R
```

边界：只改属主/属组，不改可执行位；可执行位由 `svn:executable` 属性维护。

### 4.5 `co` · 下载工作副本

![图 05 · co 的流程](images/图05-co流程.svg)

**读图**：从上往下读 1→6。第 3 步是唯一分岔：退出码为 0 即结束；否则走 4→5 的 cleanup + 退避重试。

> 图源：`images/图05-co流程.svg`

```text
校验 URL/目录/重试次数
  → svn checkout（可选 --depth/--username/--password[-from-stdin]）
  → 失败：目录下已有 .svn 时先 svn cleanup
  → 退避 5 s/10 s/20 s 重试，最多 --retries 次（默认 3）
  → 全部失败则退出非 0，保留已下载内容
```

### 4.6 进度与中断（所有写命令共用）

- 每个任务开始写 `run.<idx>`（`代价<TAB>目录`），结束改名为 `done.<idx>`。
- 监控子进程每 0.5 s 统计：已完成/总数、运行数、百分比（按任务数）、ETA（按代价加权）、当前目录。
- TTY 下单行 `\r` 刷新；重定向到文件时每 3 s 一行，避免日志被回车符撑爆。
- `INT/TERM/EXIT` 统一走 `cleanup_all`：停监控 → 杀任务树 → 删临时目录。

## 5 · 状态机与定时器

本工具没有协议状态机，只有几个时间参数：

| 定时器/阈值 | 默认值 | 作用 |
| --- | --- | --- |
| 状态缓存 TTL | 600 s | 避免重复扫描；`--refresh` 强制重扫 |
| 进度采样 | 0.5 s（TTY）/ 3 s（重定向） | 刷新进度行 |
| 提交重试退避 | 2 s、4 s | 配合 `svn cleanup`，最多 3 次 |
| checkout 重试退避 | 5 s、10 s、20 s | 默认 3 次 |
| 目录切分阈值 | 代价 15000、深度 16 | 控制单任务规模 |

## 6 · 设计取舍与边界

- **为什么清单驱动**：`svn status` 是唯一可靠的状态来源；先拿清单再执行，能把“预览”和“实际动作”绑定成同一份数据，避免预览一套、执行另一套。
- **为什么不用 `svn revert -R .`**：它会回滚清单外的改动，几十万文件时既慢又和预览数量对不上；`--targets` 只回滚清单内路径。
- **为什么分批提交要排序 + `--depth empty`**：SVN 要求父目录先入库；字典序保证父路径在前，`--depth empty` 防止提交父目录时把后续批次一并带上。
- **为什么扫描要并行**：单条 `svn status` 是单线程 stat，大工作副本上是分钟级；切分后 16 并发通常快数倍，代价是切分阶段的一次 `find`。
- **代价**：切分有额外遍历与进程开销，小目录上不如直接 `svn status`；缓存可能过期（默认 10 分钟）。
- **缓存与安全**：`clean` 复用缓存时，预览之后新建的文件不会出现在清单里（漏删而不是误删）；不确定就加 `--refresh` 强制重扫。
- **不适用**：`svn:externals` 指向的外部树不在扫描范围内；`upload` 只提交指定目标，不做全仓提交。
- **嵌套工作副本**：`upload` 会跳过带 `.svn` 的子树并告警。把嵌套工作副本提交进版本库，会导致本地是链接/目录、仓库是另一种节点，后续 `svn up`/`svn st` 报 work queue 错误或 `Too many levels of symbolic links`。

## 7 · 与相邻主题的关系

| 相邻对象 | 关系 |
| --- | --- |
| [SVN 工作流与脚本化](./00-SVN工作流与脚本化.md) | 提供仓库/工作副本、状态码、冲突与错误码的概念基础 |
| [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md) | 退出码、管道、重试、日志等 Shell 工程手法 |
| `svn` 自身命令 | 本工具只是编排，所有版本操作仍由 `svn` 执行 |

一句话边界：本篇讲“脚本怎么组织这些 svn 调用”，svn 的语义仍以 00 篇为准。

## 名词解释

| 术语 | 英文全称 | 解释 |
| --- | --- | --- |
| 工作副本 | Working Copy | 本地检出的目录树，含 `.svn` 元数据与每个文件的基线版本。 |
| 状态清单 | Status List | `svn status` 的输出，逐行记录路径的本地状态。 |
| WC 根 | Working Copy Root | 工作副本顶层目录，`svn info --show-item wc-root` 可查。 |
| LPT | Longest Processing Time first | 按任务代价降序调度的贪心策略，减少尾部拖长。 |
| peg revision | — | 路径后用 `@REV` 指定“按哪个版本解释该路径”，`@` 本身需转义。 |
| NOPASSWD | — | sudoers 配置项，允许指定命令免密执行。 |
| TTL | Time To Live | 缓存有效期，过期后重新扫描。 |

## 8 · 参考与关联

**实现**

- 脚本：`60-工具与环境/65-SVN/svncode`
- 配图：`images/图04-svncode命令分层.svg`、`images/图05-co流程.svg`、`images/图06-st流程.svg`、`images/图07-clean流程.svg`、`images/图08-perm流程.svg`、`images/图09-upload流程.svg`

**关联**

- [SVN 工作流与脚本化](./00-SVN工作流与脚本化.md)：模型、状态码、冲突与错误码
- [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md)：重试、退出码与日志

---

> **本篇定位**：逐个说明 `svncode` 五个子命令的流程与公共机制；不重复 SVN 概念，也不贴完整源码。
> **素材来源**：`studyspace-v3/60-工具与环境/65-SVN/svncode`（脚本正文）；<https://subversion.apache.org/>（svn 行为佐证，访问 2026-12-11）
> **待验证**：不同 svn 版本对 `--targets` 与 `--depth empty` 的组合行为可能有差异，当前以 svn 1.14 实测为准。
