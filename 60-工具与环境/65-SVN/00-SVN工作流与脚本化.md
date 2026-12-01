---
title: SVN 工作流与脚本化
tags: [SVN, Subversion, 版本控制, 分支, 合并, 脚本]
status: draft
updated: 2026-12-01
layer: 60-工具与环境/65-SVN
---

# SVN 工作流与脚本化

一句话结论：SVN 是**集中式版本控制**：仓库只有一份，提交产生全局递增的 revision，工作副本记录每个文件的基线版本；trunk/branches/tags 只是目录约定，不是 Git 那样的引用对象。

> 本篇定位：仓库/工作副本模型、revision 与混合版本、update/commit/merge、冲突与错误码、凭据，以及“把批量操作写成脚本”时的真实缺陷与修正写法。Git 的对象模型见 [Git 对象模型与引用](../61-Git/00-Git对象模型与引用.md)，脚本工程化见 [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md)。
> 不覆盖：服务端部署（Apache/svnserve 配置、hook 脚本）、仓库迁移工具（`svnadmin dump/load`）。

## 目录

- [1 一句话模型](#s1)
- [2 速览](#s2)
- [3 仓库、工作副本与字段](#s3)
- [4 提交、更新与合并流程](#s4)
- [5 状态机与定时器](#s5)
- [6 设计取舍与边界](#s6)
- [7 与相邻主题的关系](#s7)
- [名词解释](#名词解释)
- [8 参考与关联](#s8)

## 1 · 一句话模型

```text
中央仓库（唯一历史，全局 revision）
   ├─ trunk/      主线
   ├─ branches/   分支（目录复制）
   └─ tags/       标签（目录复制，约定只读）
        ▲  commit / update
        │
   工作副本（.svn 元数据 + 每个文件的 base revision）
```

三个关键认知：

1. **提交是全局的**：一次 commit 原子地提交多个路径，仓库 revision 加一；没有“每个文件各自的历史链”。推论：`-c 12345` 能一次定位那次提交动过的所有文件，比“某天下午改的那批”可靠。
2. **工作副本是混合版本**：不同文件可以停在不同 revision，`svn update` 才把它们拉到目标版本。推论：报 bug 时只说“我更新到最新了”没用，`svn info` 里的 revision 才是坐标。
3. **分支/标签是复制出来的目录**：服务端用廉价复制实现，但语义靠团队约定；没有 Git 的“指针”概念。推论：`tags/` 可以被提交，所谓“标签不可变”只能靠授权或 hook 保证。

一个类比：SVN 像**中心图书馆 + 每人手里的影印本**。馆藏只有一份编目（中央仓库），每批入库给整馆一个新流水号（全局 revision），你手里的影印本各自标着影印时的流水号（base revision）。

类比失效的地方：影印本不会自动同步，也不会告诉你别人改了什么——必须回馆里比对（`svn update`/`svn diff -r`）；而且“分支”不是另起一套编目，只是馆里新开一个书架。

## 2 · 速览

| 项 | 内容 |
| --- | --- |
| 所属层/领域 | 集中式版本控制 |
| 核心对象 | repository、revision、working copy、trunk/branches/tags |
| 关键参数 | `-r`/`-c`、`--depth`/`--set-depth`、`--dry-run`、`svn:mergeinfo`、`svn:externals` |
| 典型场景 | 传统企业仓库、嵌入式大仓、需要目录级权限的团队 |
| 主要标准 | Subversion 官方手册、WebDAV/DeltaV（HTTP 访问） |
| 读这篇的前提 | 会 `cd`/管道/退出码；Git 经验有帮助但会误导（见 §6） |

## 3 · 仓库、工作副本与字段

### 3.1 仓库布局与访问方式

| 访问方式 | 服务端 | 特点 | 边界 |
| --- | --- | --- | --- |
| `file://` | 无 | 本地直接访问仓库 | 只适合本机/共享盘；多人并发时文件锁不可靠 |
| `svn://` | `svnserve` | 轻量，默认 3690 端口 | 认证/授权能力较简单，无 HTTP 代理友好性 |
| `http(s)://` | Apache + mod_dav_svn | 穿越代理/防火墙方便，支持细粒度权限 | 配置复杂；大提交受 `LimitXMLRequestBody` 等限制 |
| `svn+ssh://` | SSH | 复用系统账号 | 权限模型受 SSH 限制，一个系统账号对应一个仓库身份 |

仓库布局约定：

```text
repo/
├── trunk/          主线开发
├── branches/       功能/发布分支
└── tags/           发布快照（约定只读）
```

SVN 不会强制这些名字；`tags/` 也可以被提交，所以“标签不可变”靠权限或流程保证。

> **推论**：目录布局是**约定**不是机制。看到 `branches/xxx` 别假设它一定是 `svn copy` 出来的——有人可能直接 `mkdir` 后提交，那样的分支没有复制历史，`svn merge` 的追踪也会跟着失效。

### 3.2 工作副本与状态码

`svn status` 第一列是**条目状态**，后六列分别是属性、锁、历史（复制）、切换、锁令牌、树冲突的状态位；第 9 个字符起才是路径。

| 状态码 | 含义 | 处理 |
| --- | --- | --- |
| ` ` | 无变化 | — |
| `A` | 计划新增 | commit 后进入仓库 |
| `D` | 计划删除 | commit 后从仓库删除 |
| `M` | 内容修改 | `svn diff` 后 commit |
| `M`（第 2 列） | 仅属性修改 | `svn diff --properties-only` 核对 |
| `R` | 替换（删后加） | 历史不连续，合并时容易冲突 |
| `C` | 内容冲突 | 解决后 `svn resolve` |
| `C`（第 7 列） | 树冲突 | 没有三文件，只能手工选 accept |
| `?` | 未受控 | `svn add` 或加入 ignore |
| `I` | 被忽略 | 用 `--no-ignore` 才会显示 |
| `!` | 受控但本地丢失 | `svn revert` 或 `svn delete` |
| `~` | 类型冲突（文件变目录等） | 手工处理 |
| `X` | 外部定义（externals） | 单独进那个目录操作 |

加 `-u` 会多出一列“仓库端状态”，用来判断自己是不是过期；这也是它慢的原因——要连服务器。

> **边界**：`svn status` 只对比“工作副本 vs base revision”。想确认“我和服务器最新差多少”，必须 `-u` 或先 `svn update`。

### 3.3 常用属性

| 属性 | 作用 | 边界 |
| --- | --- | --- |
| `svn:ignore` | 目录级忽略模式 | 不是全局 ignore；只影响当前目录，子目录要各自设置 |
| `svn:global-ignores` | 继承式忽略（1.8+） | 老客户端看不到，混用版本时行为不一致 |
| `svn:externals` | 把其他仓库/路径挂进来 | 必须固定 revision，否则构建不可复现 |
| `svn:needs-lock` | 提示先加锁再编辑 | 只是客户端提示，服务端仍可能允许强写 |
| `svn:executable` | 可执行位 | 跨平台/文件系统可能丢失 |
| `svn:mime-type` | 内容类型 | 决定能否做文本合并；设错会让 diff 变成 “binary” |
| `svn:eol-style` | 换行风格（`native`/`LF`/`CRLF`） | 跨 Windows/Linux 仓库必须统一，否则整文件 diff |
| `svn:mergeinfo` | 合并追踪 | 手工改容易破坏合并历史，只在 `--record-only` 等明确场景用 |

> **推论**：`svn ignore` 是**属性**，改了要 commit 才生效给别人。``/tmp` 那种“我本地忽略了”的写法只对自己有效。

### 3.4 工作副本里到底存了什么

`.svn` 不是一个隐藏目录那么简单，它决定了“为什么能离线 diff、为什么 update 能三方合并”：

| 组件 | 内容 | 为什么重要 |
| --- | --- | --- |
| `.svn/wc.db` | SQLite 数据库：路径、base revision、checksum、锁 | 工作副本被外部工具改乱时，这里先报 `E155004` |
| `.svn/pristine/` | 按 SHA-1 存放的原始文件 | `svn diff`/`svn revert` 不联网就能工作 |
| `wc.db` 里的 `ACTUAL_NODE` | 冲突、属性变更等本地状态 | 删掉 `.svn` 就丢了所有本地基线 |
| 每个路径的 base revision | 可能各不相同（混合版本） | 决定“我到底在哪个版本上” |

```bash
svn info --show-item revision          # 当前目录的 base revision
svn info --show-item last-changed-rev  # 这个路径最后一次被改的 revision
svn info --show-item url               # 当前 URL（判断是否被 switch 过）
svn info --show-item wc-root           # 工作副本根目录
```

> **边界**：`--show-item` 需要 1.9+。老客户端只能用 `svn info | awk '/^Revision:/{print $2}'`。
> **待验证**：`wc.db` 的表结构在 1.7/1.8/1.14 之间有过调整，写工具读写它属于未公开接口，升级可能失效。

**修回工作副本的锚点**（URL 变了、`.svn` 坏了、或从别的机器搬过来）：不删本地文件也能重建元数据。

```bash
cd /path/to/wc
svn info --show-item url > /tmp/old-url     # 先记下原 URL
rm -rf .svn
svn checkout --depth=empty "$(cat /tmp/old-url)" .
svn update --set-depth=infinity --force     # 把内容补回来，未受控文件不受影响
```

`--depth=empty` 先只取目录本身，再 `--set-depth=infinity` 展开——比全量 checkout 快，而且本地未受控文件不会被覆盖。

## 4 · 提交、更新与合并流程

### 4.1 中央仓库与工作副本

![图 01 · SVN 中央仓库、分支目录与工作副本](images/图01-SVN模型.svg)

**读图**：上方是唯一的中央仓库，trunk/branches/tags 都是目录；下方多个工作副本各自记录 base revision。commit 把本地变更原子写回仓库并生成新 revision，update 把仓库变更合进工作副本。

> 图源：`images/图01-SVN模型.svg`

### 4.2 日常提交路径

```bash
svn checkout https://svn.example.com/repo/trunk myproj
cd myproj
svn status
svn diff
svn add new_file.c
svn delete old_file.c
svn commit -m "feat: add new_file"
svn update
```

顺序要点：

1. 提交前先 `svn update`，减少过期（out-of-date）失败。
2. `svn status` 区分 `?`（未受控）和 `!`（丢失）；前者 add，后者 revert/delete。
3. `svn commit` 是原子的：任何一个路径失败，整次提交不生效。
4. 提交后 revision 全局递增；记录 revision 比记录时间更可靠。

**查询历史**（比 `svn log` 裸跑有用得多的几个组合）：

| 目的 | 命令 | 说明 |
| --- | --- | --- |
| 最近 10 条 | `svn log -l 10` | `-l` 限制条数，比 `head` 更省流量 |
| 某次提交改了哪些文件 | `svn log -v -c 18370` | `-v` 显示路径，`-c` 指定单个 revision |
| 只看提交信息 | `svn log -q -c 18370` | 与 `-v` 可叠加 |
| 按作者/关键字找 | `svn log --search alice -v` | 1.8+；搜的是作者、日期、消息 |
| 时间段 | `svn log -r {2026-03-01}:{2026-03-21}` | 花括号是**日期**语法；`-r` 要的是范围 |
| 看某次改了什么内容 | `svn diff -c 18370` | 与 `svn log -c` 配套 |
| 只看变更清单 | `svn diff --summarize -c 18370` | 不输出补丁，适合批量审计 |
| 谁改的这一行 | `svn blame file` / `svn blame -r 18000 file` | `-r` 看历史版本归因 |

> **边界**：`-c` 只接受**单个** revision，`-r` 接受范围；`-r r18370` 这种写法在部分版本会被当成“该 revision 的快照”，与你想要的“那次变更”不是一回事。要变更内容统一用 `-c`。

异常分支：

- **`svn: E155011: File is out of date`**：别人先提交了同一路径；先 update，解决冲突后再 commit。
- **冲突文件**：SVN 生成 `.mine`、`.rOLD`、`.rNEW` 三个版本；编辑冲突标记后 `svn resolve --accept=working <file>`。
- **误删本地文件**：`svn revert <file>` 从 base revision 恢复；已经 commit 的删除要用反向合并。
- **提交了错误文件**：`svn merge -c -rN .` 反向合并该 revision，再提交；不要直接改历史（SVN 不支持重写）。

单文件回退到旧版本（比“反向合并整次提交”更精确）：

```bash
svn merge -c -18434 path/to/led.sh     # 撤销 r18434 对该文件的修改
svn diff path/to/led.sh                # 确认
svn commit -m "revert: undo r18434 change in led.sh"
```

### 4.3 分支与合并

```bash
# 从 trunk 创建分支（服务端廉价复制）
svn copy ^/trunk ^/branches/feature-x -m "create feature branch"

# 在分支工作副本里同步 trunk 的变更
svn merge ^/trunk
svn commit -m "merge trunk into feature-x"

# 功能完成后合回 trunk
svn switch ^/trunk
svn merge ^/branches/feature-x
svn commit -m "merge feature-x"
```

合并要点：

- `svn merge` 会把合并来源记录到 `svn:mergeinfo`，用于避免重复合并；不要手工编辑该属性。
- `svn merge --dry-run` 先看会改哪些文件，等价于“合并预演”。
- 只挑一个提交（cherry-pick）：`svn merge -c 18370 ^/trunk .`；撤销用 `-c -18370`。
- 合并冲突的解决方式与 update 冲突相同；合并后要本地构建/测试再提交。
- 老版本（1.8 之前）需要 `--reintegrate` 做“回流合并”；新版本自动识别，具体以 `svn help merge` 为准。
- 分支之间长期不同步会让合并越来越痛；定期把 trunk 合到分支，而不是最后一次性合并。

> **推论**：mergeinfo 记录了“哪些 revision 已经合过”，所以**同一个变更合并两次不会重复应用**；但如果你 `svn copy` 出的不是分支而是普通目录，这份追踪就断了。

### 4.4 冲突与树冲突

![图 03 · 冲突从产生到解决的状态](images/图03-冲突解决状态.svg)

**读图**：`svn update` 产生内容冲突（`C`）后，工作副本里出现三个临时版本；你必须编辑或选边，`svn resolve` 之后才能提交。树冲突没有这三个文件，只能选一次 accept，选错就得手工补。

> 图源：`images/图03-冲突解决状态.svg`

| 文件 | 内容 | 用途 |
| --- | --- | --- |
| `file.mine` | 你的本地版本 | `--accept=mine-full` 用它 |
| `file.rOLD` | 冲突起点（base） | `--accept=base` 用它 |
| `file.rNEW` | 服务器上的新版本 | `--accept=theirs-full` 用它 |

```bash
svn status                       # 找 C
# 手工编辑 file，删掉 <<<<<<< ======= >>>>>>> 标记
svn resolve --accept=working file
svn commit -m "fix: resolve conflict in file"
```

`--accept` 的五个取值容易混：

| 取值 | 含义 | 什么时候用 |
| --- | --- | --- |
| `working` | 承认当前工作文件（你已手工合并） | 最常见 |
| `mine-full` | 整份用本地版本 | 服务器的改动要丢弃 |
| `theirs-full` | 整份用服务器版本 | 本地改动要丢弃 |
| `base` | 回到冲突前 | 想重新来一遍 |
| `mine-conflict`/`theirs-conflict` | 只对冲突块选边 | 大文件局部取舍 |

**树冲突**（`C` 在第 7 列）没有 `.mine/.rOLD/.rNEW`，因为它冲突的是“结构”而不是“内容”：一边改名、一边删除、一边把文件改成目录。处理方式是显式选一次结果，然后 `svn resolve --accept=working`，必要时手工 `svn add`/`svn rm` 补齐。

> **边界**：`svn resolve` 只是“标记为已解决”，不检查你的文件里还有没有冲突标记。忘了删标记就提交，是把 `<<<<<<<` 写进主干的最快方式——提交前 `grep -rn '^<<<<<<<' .` 兜一次。

### 4.5 凭据与免密

| 方式 | 做法 | 风险/边界 |
| --- | --- | --- |
| 交互输入 | 首次 `svn up --username ...` | 每次输入，适合临时操作 |
| 凭据缓存 | `~/.subversion/auth/` 保存 | 明文/简单混淆，注意主机与备份安全 |
| `--password` | 命令行传参 | 会进入 shell history/进程列表，不推荐 |
| `--password-from-stdin` | 从标准输入读 | 较新版本支持；脚本里更安全 |
| SSH 密钥 | `svn+ssh://` | 复用系统账号，权限粒度粗 |

凭据缓存的行为由两个文件控制：

| 文件 | 键 | 作用 |
| --- | --- | --- |
| `~/.subversion/config` | `password-stores` | 用哪种存储（`simple`/`gnome-keyring`/`kwallet`） |
| `~/.subversion/servers` | `store-passwords = no` | 关掉密码保存，只缓存用户名/证书 |
| 同上 | `store-plaintext-passwords = no` | 禁止明文落盘，脚本里不会弹“是否保存” |

`~/.subversion/auth/svn.simple/` 下的文件按 realm 哈希命名，内容是 `K/V` 行（realm、username、password）。这意味着：**能读到该文件的同账号进程就能读到明文密码**，所以备份、容器镜像、CI 缓存都要把 `~/.subversion` 排除掉。

```bash
# 自动化里更安全的做法：从环境或 stdin 注入，不落到命令行
printf '%s\n' "$SVN_PASSWORD" | svn update --username "$SVN_USER" --password-from-stdin
```

> **边界**：`--password-from-stdin` 是新版本才有；老客户端只能用 `--password`，此时至少确保它不进入日志（`set -x` 绝对不能开）。
> **待验证**：`--trust-server-cert`（旧）与 `--trust-server-cert-failures=...`（1.9+）的精确组合随版本变化；只在自签证书的内网仓库用，别在公网默认打开。

### 4.6 批量脚本的模式

源仓库里的七个脚本可以归成四类。它们的**结构**值得学，**实现**有几处必须改——下面把两边都摆出来。

| 脚本 | 模式 | 它踩的坑 |
| --- | --- | --- |
| 下载/检出（`svn_download_code*.sh`） | `getopt` 解析 → 校验 → 重试 | `svn co \| tee log &` 拿到的是 tee 的退出码；`kill` 只杀 tee |
| 新增（`svn_add_file.sh`） | 扫 `?` → `svn add` | `awk '{print $2}'` 切路径，含空格即错；日志文件被自己的扫描命中 |
| 删除（`svn_del_file.sh`） | 扫 `!` → `svn del --force` | 同上；`--force` 没有 dry-run 兜底 |
| 回滚（`svn_revert_del_file.sh`） | 扫 `!` → `svn revert` | 给每个路径硬加 `@`（防止文件名含 `@`，但可读性差） |
| 上传（`svn_upload_code.sh`） | 递归扫描 → 累计 N 个后 commit | 递归函数没加引号、`svn commit` 不带路径会提交所有变更 |
| 清理（`svn_clean_code.sh`） | 扫 `?`/`M` → 删或 revert | `rm -rf ${files}` 未加引号，是最高危的一处；密码硬编码 |

#### 4.6.1 退出码陷阱：管道与后台

![图 02 · 管道里的退出码去哪了](images/图02-管道与退出码.svg)

**读图**：`svn co ... | tee log &` 之后，`$!` 是管道最后一段（tee）的 pid，`wait` 拿到的是 tee 的 0。svn 失败这个事实被完整地吞掉了。修法只有两条：要么别用管道（`>` 重定向），要么用 `PIPESTATUS`。

> 图源：`images/图02-管道与退出码.svg`

| 写法 | `$?`/`wait` 拿到谁的码 | 结论 |
| --- | --- | --- |
| `svn co url dir` | svn | 正确 |
| `svn co url dir > log 2>&1` | svn | 正确，且能留日志 |
| `svn co url dir \| tee log` | tee（几乎总是 0） | **错误** |
| `... \| tee log &` + `wait $!` | tee | **错误**，且 `kill $!` 只杀 tee |
| 需要逐段码时 `"${PIPESTATUS[@]}"` | 每段各一个 | 正确，但必须紧接着取 |

由此得到脚本化的第一条硬规则：**别让日志管道站在错误码和脚本之间**。要日志就重定向，要透传输出才用 `tee`，并且用 `PIPESTATUS` 判定。

#### 4.6.2 扫描未受控文件：不要切第 2 列

`svn status` 的路径从第 9 列开始，`awk '{print $2}'` 只在“状态码后紧跟单空格、路径无空格”时碰巧正确。稳妥写法是整行剥掉前缀：

```bash
#!/usr/bin/env bash
set -Eeuo pipefail

dry_run=1
[[ ${1:-} == --apply ]] && dry_run=0

status=$(svn status) || { printf 'svn status 失败\n' >&2; exit 1; }

# 前 7 列是状态位，第 9 个字符起是路径；${line:8} 正好跳过前缀
unversioned=(); missing=()
while IFS= read -r line; do
    case $line in
        '?'*) unversioned+=("${line:8}") ;;
        '!'*) missing+=("${line:8}") ;;
    esac
done <<< "$status"

printf '未受控 %d 个，丢失 %d 个\n' "${#unversioned[@]}" "${#missing[@]}"

for f in "${missing[@]}"; do
    printf 'missing: %s\n' "$f"
    (( dry_run )) || svn delete --force -- "$f"
done

for f in "${unversioned[@]}"; do
    printf 'unversioned: %s\n' "$f"
    (( dry_run )) || svn add --parents --depth=empty -- "$f"   # --parents 需 1.8+
done
```

三个要点：

- **默认 dry-run**：打印和动作分开，`--apply` 才真改。原脚本的 `rm -rf`/`svn del --force` 没有这一层。
- **`while IFS= read -r` + 数组**：不要 `for f in $(svn status ...)`，路径里的空格会让一个文件变成两个。Bash 4+ 可以用 `mapfile -t`，但 macOS 自带的是 3.2，没有这个内建。
- **排除自己的日志**：如果确实要把扫描结果落盘，写到工作副本**外**（`/tmp`），否则下一轮扫描会把自己的日志当成未受控文件。

> **边界**：按固定列截路径（`${line:8}`）在 `svn status -u` 下会错位——那时前面多一列；用 `-u` 就要相应后移。文本输出对含换行的文件名仍是歧义格式，要完全安全就用 `svn status --xml`，交给 `xmlstarlet`/`python3 -c` 取 `path` 属性。

#### 4.6.3 重试：先分类，再重试

`svn` 客户端的退出码基本只有 0/1，**错误类型只能从 stderr 的 `E` 码判断**。所以“`while $? != 0` 就重试”的写法有两个后果：网络抖动时重试次数不受控，而冲突/权限错误会无限重试。

```bash
svn_retry() {
    local attempt=0 max=3 delay=2 err
    while (( attempt < max )); do
        attempt=$(( attempt + 1 ))   # 别写 (( attempt++ ))：返回 0 时会被 set -e 判成失败
        if err=$(svn "$@" 2>&1); then
            printf '%s\n' "$err"
            return 0
        fi
        case $err in
            *E175002*|*E731001*|*"Connection timed out"*|*"Connection reset"*)
                printf '网络错误，%d 秒后重试 (%d/%d)\n' "$delay" "$attempt" "$max" >&2
                sleep "$delay"; delay=$(( delay * 2 )) ;;
            *E155004*)                       # 工作副本被锁
                svn cleanup || true ;;
            *)
                printf '%s\n' "$err" >&2     # 冲突/权限/路径不存在：重试无意义
                return 1 ;;
        esac
    done
    return 1
}
```

配套的检出骨架，用 `timeout` 代替“监控日志活动时间”那套：

```bash
svn_checkout() {
    timeout --foreground "${SVN_TIMEOUT:-300}" \
        svn checkout --non-interactive \
            --username "$SVN_USER" --password-from-stdin \
            "$SVN_URL" "$SVN_DIR" < /dev/null
}
```

> **推论**：原脚本用 `tail -F log` 判断“是否还在活动”，本质是在没有可靠超时接口时打的补丁。`timeout` 能直接给出 124，不需要解析日志；代价是它默认只杀直接子进程，`--foreground` 或 `setsid` 才能覆盖整棵进程树（见 [Shell 篇 §4.5](../../50-软件开发/53-Shell/00-Shell执行模型与语法.md)）。

#### 4.6.4 批量提交：分片与白名单

原脚本用“累计 5000 个文件就提交一次”来控制单次提交体积，这个思路是对的（大提交在 HTTP 上容易超时/被限流）。但 `svn commit` 不带路径会提交**工作副本里所有**变更，包括别人的、调试用的。

```bash
# 只提交明确列出的路径，每 50 个一批
printf '%s\0' "${targets[@]}" | xargs -0 -n 50 -r \
    svn commit -m "$msg" --depth infinity --
```

更省事的替代是 changelist：先把要提交的路径归到一个列表，再整体提交。

```bash
svn changelist fix-123 src/a.c src/b.c
svn commit --changelist fix-123 -m "fix: 123"
```

> **边界**：`--changelist` 只在工作副本内有效，且不会自动 include 新文件；`svn add` 之后要再 `svn changelist` 一次。

#### 4.6.5 删除类操作的安全阀

```bash
# 先看清单，再动手；删除前确认路径仍在工作副本内
svn status | sed -n 's/^?[[:space:]]*//p' | head -50

# 只删自己产生的临时文件：跳过 .svn，用 NUL 分隔避免空格问题
find . -path ./.svn -prune -o \( -name '*.orig' -o -name '*.rej' \) -print0 \
    | xargs -0 -r rm -f --
```

- `rm -rf` 的变量必须加引号，且来自“已校验的清单”，不能直接来自 `awk` 拼接。
- 删除前确认路径前缀：`case $p in "$wc"/*) ;; *) die "路径越界: $p" ;; esac`。
- 需要 sudo 时用 `sudo -v` 提前取票，不要把密码 `echo` 进 `sudo -S`（原脚本那样做等于把密码写在源码里）。

### 4.7 异常分支与错误码

| 错误码 | 典型消息 | 根因 | 处理方向 |
| --- | --- | --- | --- |
| `E155004` | `Working copy ... is locked` | 上个进程异常退出，wc 留锁 | `svn cleanup`；仍失败再看是否有进程占用 |
| `E155011` | `File is out of date` | 提交的 base revision 落后 | 先 `svn update`，解冲突后再提交 |
| `E155015` | `remains in conflict` | 冲突未 resolve | `svn resolve --accept=...` |
| `E160013` | `path not found` | URL/revision 写错，或路径已删 | 核对 URL 与 `-r`，`svn ls` 确认 |
| `E170001` | `authorization failed` | 账号/权限/凭据缓存过期 | 清 `~/.subversion/auth` 重登，确认 `authz` |
| `E175002` | `connection timed out` / proxy | 网络、代理、服务端 | 重试 + 退避；确认代理环境变量 |
| `E200009` | `some targets don't exist` | commit 列表里有本地已删未 `svn rm` 的路径 | 先 `svn status` 修状态 |
| `E195020` | 属性/外部定义解析失败 | `svn:externals` 语法错 | `svn propget svn:externals -R` 定位 |

> **边界**：`svn` 的退出码不区分错误类型，脚本里要判类型只能匹配 stderr 的 `E` 码；而这些码在不同版本间可能新增，别把“匹配不到就当成功”写成默认分支。

## 5 · 状态机与定时器

SVN 有四套独立的状态，混在一起看就会误判“为什么提交不了”：

| 对象 | 状态 | 说明 |
| --- | --- | --- |
| 工作副本路径 | 干净 → 修改 → 冲突 → 已解决 → 已提交 | 每个路径独立记录 base revision |
| 合并 | 未合并 → 合并中 → 冲突 → 已解决/已提交 | `svn:mergeinfo` 记录来源范围 |
| 锁 | 未锁 → 加锁 → 释放/过期 | `svn:needs-lock` 只是客户端提示 |
| 提交 | 准备 → 传输 → 成功/失败 | 原子提交，失败不留半成品 |

路径状态的迁移，对应到命令是这样：

```text
            svn update（有他人改动且有本地改动）
 干净 ──────────────────────────────► 冲突 C
   ▲                                     │
   │ svn revert                          │ 编辑 + svn resolve --accept=working
   │                                     ▼
   └──────────── svn commit ◄──────── 已解决
```

**定时器/超时**都不在 SVN 客户端里，而在外围：

| 机制 | 管什么 | 边界 |
| --- | --- | --- |
| 网络超时 | HTTP/SSH 连接与读写 | 客户端配置项随版本变，不适合当“任务超时” |
| `timeout` | 单条 svn 命令的时长 | 默认只杀直接子进程，需 `--foreground` |
| 锁过期 | 服务端 `svn:needs-lock` 的锁 | 没有自动过期；人走了锁还在，需要 `svn unlock --force` |
| 凭据缓存有效期 | 密码/证书缓存 | 过期后脚本会阻塞在交互输入上——`--non-interactive` 让它直接失败 |

> **推论**：脚本里只要有 `svn` 命令，就应该带 `--non-interactive`。否则凭据过期时它不会失败，而是挂在那里等输入，CI 会一直卡到全局超时。

SVN 没有 Git reflog 那样的本地恢复机制，误操作只能靠反向合并、`svn revert` 或服务端备份。

## 6 · 设计取舍与边界

- **集中式的取舍**：权限、目录级控制、大二进制仓库更直观；代价是强依赖网络和中央服务器，离线历史能力弱（只能看 `.svn/pristine` 里已有的 base）。
- **全局 revision 的取舍**：定位简单（`-c 12345`），但每次提交都会推进全局号，不能像 Git 那样按分支独立演进。
- **分支是目录复制**：理解成本低，但分支多了会占仓库空间/管理成本；没有 Git 的轻量指针。反例：分支上 `svn switch` 之后，`svn info --show-item url` 才告诉你“我在哪个分支”，光看目录名会被误导。
- **混合版本是双刃剑**：允许局部更新（`--depth`、`--set-depth`），适合大仓库；但构建/测试时要明确“我到底在哪个 revision”。反例：`svn up` 成功不代表所有文件都到最新——被 `--depth=empty` 排除的子树仍是旧版本。
- **`svn:externals` 谨慎使用**：方便复用，但会把依赖版本藏进属性里；必须固定 revision，避免“今天能编、明天不能编”。
- **二进制文件**：SVN 能存，但每次提交都存整份（FSFS 的 delta 对压缩过的二进制几乎无效），仓库会膨胀；大产物放制品库。
- **不适用**：需要离线分支、频繁 rebase、历史重写的工作流，用 Git 更合适；SVN 的优势是“目录权限 + 单一线性的全局版本”。
- **常见误判**：
  - `svn update` 成功不代表工作副本干净，`svn status` 仍可能显示本地修改。
  - `svn revert` 只恢复受控文件，**不会**删除未跟踪文件（要删得用 `svn cleanup --remove-unversioned`）。
  - `svn commit` 不带路径 = 提交当前目录下所有变更，包括你没打算提交的。
  - `tags/` 不是只读的，除非服务端权限拦住了。

> **待验证**：`svn cleanup --remove-unversioned` / `--remove-ignored` 需要 1.9+；老版本只能自己解析 `?` 清单删。

## 7 · 与相邻主题的关系

| 相邻对象 | 关系 | 边界 |
| --- | --- | --- |
| [Git 对象模型与引用](../61-Git/00-Git对象模型与引用.md) | 分布式内容寻址 vs 集中式全局 revision | 概念不要互套：SVN 没有 commit 对象、没有暂存区 |
| [Git 分支与历史重写](../61-Git/01-分支与历史重写.md) | SVN 不支持改写历史，只能用反向合并修正 | `svn merge -c -N` 是“新增一次反向提交”，不是 rebase |
| [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md) | 批量 add/commit/clean 的参数、锁、重试模式 | 锁、trap、幂等的通用写法在那篇，本篇只讲 SVN 特有部分 |
| [Shell 执行模型与语法](../../50-软件开发/53-Shell/00-Shell执行模型与语法.md) | 管道退出码、进程组、`timeout` 的语义 | 本篇 §4.6.1 只给结论，机制细节回那篇 |
| [WSL 文件系统与网络互通](../63-WSL/01-文件系统与网络互通.md) | 跨系统换行/权限会影响 `svn:eol-style` 与可执行位 | 具体挂载与权限映射不在本篇展开 |

一句话边界：本篇讲 SVN 的仓库/工作副本模型、合并与脚本化；Git 的分布式模型和通用 Shell 工程方法不在这里重复。

## 名词解释

> 缩写给出英文全称；非缩写用“—”表示。

| 术语 | 英文全称 | 解释 |
| --- | --- | --- |
| SVN | Subversion | 集中式版本控制系统。 |
| VCS | Version Control System | 版本控制系统。 |
| repository | — | 中央仓库，保存全部受控历史和目录树。 |
| revision | — | 全局递增的版本号，一次提交一个号。 |
| working copy | — | 本地工作副本，含 `.svn` 元数据和文件。 |
| trunk | — | 主线目录约定。 |
| branch | — | 分支目录，通常由 `svn copy` 创建。 |
| tag | — | 标签目录，约定只读的快照。 |
| mergeinfo | — | `svn:mergeinfo` 属性，记录已合并的来源范围。 |
| externals | — | `svn:externals` 属性，把外部路径挂进当前目录。 |
| base revision | — | 工作副本中某文件上次更新（或检出）到的版本。 |
| pristine | — | `.svn/pristine` 里按哈希保存的原始文件，离线 diff/revert 的依据。 |
| `wc.db` | Working Copy Database | 1.7+ 工作副本的 SQLite 元数据库。 |
| out-of-date | — | 工作副本路径落后于仓库，提交会被拒绝。 |
| peg revision | — | 用 `path@REV` 指定“先在该版本定位路径，再操作”，防止路径在历史中改名导致歧义。 |
| changelist | — | 把若干路径编成一组，提交/更新时按组操作。 |
| tree conflict | — | 结构冲突（改名/删除/类型变化），不同于内容冲突。 |
| sparse checkout | — | 用 `--depth` 只取部分子树的检出方式。 |
| RA | Repository Access | SVN 的仓库访问层（HTTP/SSH/svn/file）。 |
| WebDAV | Web Distributed Authoring and Versioning | HTTP 扩展协议，SVN over HTTP 的基础。 |
| FSFS | Fast Secure File System | SVN 常用仓库后端之一（另一种是 Berkeley DB，已弃用）。 |

## 8 · 参考与关联

**标准**

- Apache Subversion 官方手册与 `svnbook`（`svn help`、`svn help merge`），<https://svnbook.red-bean.com/>
- Subversion 官方文档，<https://subversion.apache.org/docs/>
- WebDAV/DeltaV（HTTP 访问），<https://datatracker.ietf.org/doc/html/rfc4918>
- Subversion 1.8+ 合并追踪说明（`svn help merge` 的 `--reintegrate` 段）

**关联**

- [Git 对象模型与引用](../61-Git/00-Git对象模型与引用.md)
- [Git 分支与历史重写](../61-Git/01-分支与历史重写.md)
- [脚本工程化与自动化案例](../../50-软件开发/53-Shell/02-脚本工程化与自动化案例.md)
- [Shell 执行模型与语法](../../50-软件开发/53-Shell/00-Shell执行模型与语法.md)
- [WSL 文件系统与网络互通](../63-WSL/01-文件系统与网络互通.md)

---

> **本篇定位**：SVN 集中式模型、工作副本元数据、冲突与合并语义、错误码，以及批量脚本的缺陷与修正写法。
> **素材来源**：`studyspace-v2/10.工程方法/3.开发环境/05-svn.md`、`studyspace/4.其他技能/2.shell/svn相关/*.sh`（只提炼结构与缺陷，已去除账号、密码、内网地址与公司标识）。
> **待验证**：`--password-from-stdin`、`--reintegrate`、`--trust-server-cert-failures`、`--show-item`、`cleanup --remove-unversioned` 等参数随 SVN 版本变化，使用前以本机 `svn help` 为准；本篇未在真实仓库上复跑脚本。
