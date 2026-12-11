---
name: Jiuqu Buildenv Dockerfile
description: Create a Dockerfile and .dockerignore from a build-environment requirements document (根据编译环境.txt、依赖清单或 SDK 文档制作 Dockerfile，例如 QSDK / IPQ5018 / BE191). Use when the user asks to containerize a compiler or build environment, translate a package list into a Dockerfile, or reproduce a documented toolchain in Docker. Covers base-image selection, apt package mapping, OpenSSL/toolchain conflict handling, git/repo bootstrap, host UID/GID mapping, and validation with docker build --check. Enforces exact versions for project-bundled or documented tools (Node/Python/Perl/git) instead of upgrading to newer LTS or latest. Not for installing Docker itself in WSL (use jiuqu-install-docker-wsl for that).
---

# Jiuqu Buildenv Dockerfile

把一份“编译环境要求”（如 `编译环境.txt`、SDK User Guide 的 host setup 章节、依赖清单）转换成可构建、可复现的 Dockerfile，并交付 `.dockerignore` 与使用说明。

## 结论（先看这里）

- **先选对基础系统，再翻译包清单**：文档明确测试过的发行版优先，不要默认用最新 LTS。QSDK/IPQ5018 这类老 SDK 通常选 Ubuntu 18.04。
- **包名不能照抄**：文档里的 `make/gcc/flex` 等要映射到实际 apt 包；`libncurses-dev`、`libssl1.0-dev` 等在不同发行版名字不同。
- **冲突要提前算**：Ubuntu 18.04 的 `libssl1.0-dev` 与 `libssl-dev` 互斥；老 git 用 OpenSSL 1.0 时，HTTP 支持改用 `libcurl4-gnutls-dev`。
- **QSDK 关键项**：`FORCE_UNSAFE_CONFIGURE=1`、git + repo、`device-tree-compiler`、`u-boot-tools`、`libfdt-dev`、宿主机 UID/GID 同步。
- **32 位宿主工具**：QSDK 的 `bootconfig_tool` 是 i386 ELF，镜像需 `dpkg --add-architecture i386` 并安装 `libc6:i386`（再带 `lib32z1 lib32ncurses5 lib32stdc++6`），否则打包阶段会报 `No such file or directory`。
- **国内网络**：基础镜像可用 `docker.m.daocloud.io/library/ubuntu:<tag>`，apt 用阿里云，repo 用清华镜像；但不要盲目叠加来源不明的 mirror。
- **交付物是三个文件**：`Dockerfile`、`.dockerignore`、`dockerfile使用.txt`（使用/构建/运行/排错）。
- **明确版本优先，禁止擅自升级**：项目 `package/` 里自带的 tarball/二进制、文档写明的版本（如 git 2.7.4、repo 1.13.11、Node 10.16.3），必须使用该确切版本。不要用 NodeSource LTS、`setup_lts.x`、`:latest`、`pip install 无版本` 等“更新版本”替代；只有文档未指定且项目未提供时，才用发行版稳定版，并在说明中记录。
- **提交前必须校验**：`bash scripts/check-dockerfile.sh` + `docker build --check`，有条件再完整构建并跑 smoke test。
- **不要用 `:latest`**：镜像 tag 固定到具体版本，便于复现。

## 工作流

### 1. 解析需求文档

从文档中提取：

- 主机发行版与版本（如 Ubuntu 16.04 / 18.04、Debian）
- 软件包清单（gcc、flex、bison、libncurses、dtc、u-boot-tools…）
- 源码编译要求（git 版本、repo、python2/python3、perl 模块）
- 特殊环境变量（`FORCE_UNSAFE_CONFIGURE=1` 等）
- 目标 SDK/芯片/版本（用于镜像 tag 和参考示例）
- 文档中“仅某版本需要”的备注（如 18.04 的 `libssl1.0-dev`）
- `package/`、`prebuilt/`、`toolchain/` 中自带的版本化压缩包或二进制（如 `node-v10.16.3-linux-x64.tar.gz`、`Python-3.10.12.tgz`、`perl-5.40.0.tar.gz`）

**版本纪律（硬性要求）**：

- 先列一遍 `ls package/`，把每个 tarball 与 Dockerfile 中的用途对应起来；SDK 自带某个版本，通常就是构建脚本实际依赖的版本。
- 文档或项目指定了版本时，**只能安装该版本**。不要因为“新版更好维护”换 NodeSource LTS、发行版新版 Node、最新 pip/setuptools 等。
- 只有文档未指定、项目也未提供时，才使用发行版稳定版；在 `dockerfile使用.txt` 中写明选择理由。
- 升级版本必须由用户明确要求，并重新做完整构建 + smoke test。

### 2. 选择基础镜像

| 文档线索 | 建议 |
|---|---|
| QSDK / IPQ5018，文档测试 16.04/18.04 | `ubuntu:18.04`（18.04 更实用） |
| 明确要求 16.04 / 老工具链 | `ubuntu:16.04`，见对应模板；注意 repo 与 Python 版本 |
| 要求 `libssl1.0-dev` | Ubuntu 18.04；不要用 22.04 |
| 新 SDK 明确支持 20.04/22.04 | 对应 LTS |
| Debian Squeeze/Wheezy 等老版本 | 先确认镜像/源是否仍可用，通常需 `old-releases` |
| 只要求“Linux 主机” | 选 SDK 文档最接近的发行版，不要自由发挥 |

选完先验证基础镜像和 apt 源可用：

```bash
docker pull docker.m.daocloud.io/library/ubuntu:18.04
curl -fsI --max-time 15 https://mirrors.aliyun.com/ubuntu/dists/bionic/Release
```

EOL 版本（如 bionic）官方源可能已迁移，但阿里云等镜像可能仍保留；以实际 HTTP 200 为准。不要写没有验证过的源。

### 3. 软件包映射与冲突处理

详细对照见 `references/package-mapping.md`。常用规则：

- `gcc/g++/binutils/libc headers` → `build-essential gcc g++ binutils libc6-dev`
- `libncurses-dev` → bionic 用 `libncurses5-dev`，jammy+ 用 `libncurses-dev`
- `python-yaml` → Python 2 环境用 `python-yaml`，Python 3 环境同时加 `python3-yaml`
- `ocaml-findlib` → `ocaml-findlib`
- `device-tree-compiler` → `dtc` 命令；`u-boot-tools` → `mkimage`
- `libssl1.0-dev` 与 `libssl-dev` **互斥**，只能二选一
- 使用 `libssl1.0-dev` 时，git 的 curl 支持用 `libcurl4-gnutls-dev`（它不依赖 libssl-dev）

验证包是否存在于目标发行版：

```bash
curl -s http://mirrors.aliyun.com/ubuntu/dists/bionic/main/binary-amd64/Packages.gz \
  | gzip -dc | grep -A8 '^Package: libssl1.0-dev$'
```

### 4. 安装宿主构建工具链

#### 自带版本包（Node / Python / Perl / Ninja 等）

如果项目 `package/` 里已经放了某个版本的压缩包，**优先直接使用这个包**，不要改成 NodeSource、apt 或在线最新版：

```dockerfile
# Node 10.16.3 来自 package/，与 SDK 的 webpack/react-scripts 匹配
ENV PATH=/opt/node-v10.16.3-linux-x64/bin:/usr/local/bin:$PATH

RUN --mount=type=bind,source=package,target=/tmp/package \
    set -eux; \
    tar -xzf /tmp/package/node-v10.16.3-linux-x64.tar.gz -C /opt; \
    node --version; \
    npm --version
```

规则：

- 用 `PATH` 让自带版本优先于系统版本，不要只装到 `/root/localperl` 这种普通用户不可读的目录。
- 构建后立即 `node --version` / `npm --version` / `python --version` 校验，版本不符要失败，不要静默继续。
- 不要把“新版能跑”当作理由替换项目指定版本；老 webpack、老 npm 脚本、老 SDK 的兼容性通常绑定在这些旧版本上。
- 如果用 `setup_lts.x`、`setup_22.x` 这类滚动版本，构建结果会随上游变化，不可复现，默认禁止。

#### Node 版本与 OpenSSL 3（典型坑）

老项目（webpack 4 / react-scripts 3/4）用 `md4`，Node 17+ 使用 OpenSSL 3 默认禁用 md4，会报：

```text
Error: error:0308010C:digital envelope routines::unsupported
code: 'ERR_OSSL_EVP_UNSUPPORTED'
```

处理顺序：

1. 项目自带 Node（例如 `package/node-v10.16.3-linux-x64.tar.gz`）→ **直接用该版本**。
2. 没有自带版本且必须用新版 Node → 才考虑 `NODE_OPTIONS=--openssl-legacy-provider`，并记录这是兼容性 workaround。
3. Node 10 不识别 `--openssl-legacy-provider`，切回 Node 10 时要删除该变量。

同时注意 npm 版本差异：老脚本在 npm 6 下可用，在 npm 10/11 下可能报 `` `nmodules` is not a valid npm option ``，这类问题应通过使用项目要求的 Node/npm 版本解决，而不是去改构建脚本。

#### git（文档指定版本时）

老 SDK 常要求 git 2.7.4 + OpenSSL。不要 clone 整个 git 仓库，直接取源码包更稳定：

```dockerfile
RUN curl -fsSL -o /tmp/git-2.7.4.tar.gz \
        https://mirrors.edge.kernel.org/pub/software/scm/git/git-2.7.4.tar.gz \
    && tar -xzf /tmp/git-2.7.4.tar.gz -C /tmp \
    && cd /tmp/git-2.7.4 \
    && make configure \
    && ./configure --with-openssl --prefix=/usr \
    && make -j"$(nproc)" all \
    && make install \
    && cd / \
    && rm -rf /tmp/git-2.7.4 /tmp/git-2.7.4.tar.gz \
    && git --version
```

- 18.04 上搭配 `libssl1.0-dev`，不要同时装 `libssl-dev`。
- 构建依赖：`autoconf gettext zlib1g-dev libcurl4-gnutls-dev libexpat1-dev`。
- 如果 SDK 不强制版本，优先用发行版自带 git，少一层维护。

#### repo

```dockerfile
ENV REPO_URL=https://mirrors.tuna.tsinghua.edu.cn/git/git-repo
RUN curl -fsSL "$REPO_URL" -o /usr/local/bin/repo \
    && chmod a+x /usr/local/bin/repo \
    && repo --version
```

- 装到 `/usr/local/bin`，多用户可用；文档里的 `~/bin` 不是必须。
- 新版 repo 需要 Python 3.6+；老 SDK 脚本可能还需要 Python 2，两个都装。
- **Ubuntu 16.04 只有 Python 3.5**，跑不了 repo 2.x。此时固定 repo 1.13.11（`repo-1` 分支，Python 2.7 兼容）：

```dockerfile
ENV REPO_URL=https://mirrors.tuna.tsinghua.edu.cn/git/git-repo \
    REPO_REV=repo-1

RUN git clone --depth 1 --branch v1.13.11 "$REPO_URL" /tmp/git-repo \
    && install -m 0755 /tmp/git-repo/repo /usr/local/bin/repo \
    && rm -rf /tmp/git-repo \
    && python -c 'compile(open("/usr/local/bin/repo").read(), "repo", "exec")'
```

- 16.04 的 apt git 就是 2.7.4，与常见 QSDK 文档一致，可直接用系统包，不必源码编译。

### 5. 用户与工作目录

```dockerfile
ARG USER_NAME=dev
ARG USER_UID=1000
ARG USER_GID=1000

RUN groupadd -g "${USER_GID}" "${USER_NAME}" \
    && useradd -m -u "${USER_UID}" -g "${USER_GID}" -s /bin/bash "${USER_NAME}" \
    && echo "${USER_NAME} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/99-${USER_NAME}" \
    && chmod 0440 "/etc/sudoers.d/99-${USER_NAME}" \
    && mkdir -p /w \
    && chown "${USER_UID}:${USER_GID}" /w

WORKDIR /w/
USER ${USER_NAME}
```

构建时传入宿主机信息，避免挂载目录权限问题：

```bash
docker build \
  --build-arg USER_NAME=$(whoami) \
  --build-arg USER_UID=$(id -u) \
  --build-arg USER_GID=$(id -g) \
  -t <tag> .
```

### 6. 编写交付物

| 文件 | 要求 |
|---|---|
| `Dockerfile` | 固定基础镜像 tag；apt 加 `--no-install-recommends`；同一 RUN 清理 `/var/lib/apt/lists/*`；不执行 `apt upgrade` |
| `.dockerignore` | 没有 `COPY/ADD` 时用 `*` + `!Dockerfile`，避免把 PDF/RAR 等大文件作为上下文 |
| `dockerfile使用.txt` | 构建、运行、环境检查、导出/导入、常见问题 |

模板见：

- `templates/Dockerfile.ubuntu18.04-qsdk`
- `templates/.dockerignore`
- `templates/sources.list.bionic`
- `templates/dockerfile使用.txt`

### 7. 校验

```bash
bash scripts/check-dockerfile.sh Dockerfile .
```

脚本会检查 CRLF、第一条指令、镜像 tag、apt 习惯、`libssl` 冲突、续行中的注释、`.dockerignore`、上下文大小、明确版本（NodeSource 滚动版本 / 未使用自带 Node）、`pipefail + head`，并在 docker 可用时执行 `docker build --check`。

再手动确认：

```bash
docker build --check -f Dockerfile .
```

有 Docker 权限时做一次真实构建（首次可能 5~15 分钟）：

```bash
docker build --progress=plain \
  --build-arg USER_NAME=$(whoami) \
  --build-arg USER_UID=$(id -u) \
  --build-arg USER_GID=$(id -g) \
  -t <tag> .
```

镜像内 smoke test：

```bash
docker run --rm <tag> bash -lc '
  gcc --version | head -1
  g++ --version | head -1
  make --version | head -1
  git --version
  repo --version 2>/dev/null | head -1
  python --version
  python3 --version
  dtc --version
  mkimage -V 2>&1 | head -1
  node --version
  npm --version
  node -e "require(\"crypto\").createHash(\"md4\")" && echo "node md4 OK"
  perl -MSpreadsheet::ParseExcel -e "print \"ParseExcel OK\\n\"" 2>/dev/null || true
'
```

Node 项目必须额外确认版本与 md4：

```bash
docker run --rm <tag> bash -lc '
  node --version
  npm --version
  node -e "console.log(require(\"crypto\").createHash(\"md4\").update(\"x\").digest(\"hex\"))"
'
```

版本必须是项目要求的值（如 `v10.16.3`），不能只看“命令能跑”。

### 8. 维护本技能

本技能同时保留一份备份：

```bash
mkdir -p /home/jiuqu/skill
rsync -a --delete ~/.config/opencode/skills/jiuqu-buildenv-dockerfile/ \
  /home/jiuqu/skill/jiuqu-buildenv-dockerfile/
```

## 常见坑

- **Dockerfile 用了 CRLF**：Windows 下编辑后必须转 LF，否则指令解析异常。
- **ENV/RUN 续行中间夹注释**：把注释移到指令之前，避免解析问题。
- **构建上下文过大**：在 `/mnt/e` 下尤其明显；用 `.dockerignore` 或把 Dockerfile 放到独立目录。
- **`libssl-dev` 与 `libssl1.0-dev` 同时出现**：apt 直接冲突；二选一，并相应选择 git/curl 依赖。
- **git 2.7.4 用 OpenSSL 1.1**：老版本编译可能失败；18.04 用 1.0 头文件，或改用发行版 git。
- **EOL 发行版源 404**：先验证 `dists/<codename>/Release` 可访问，再决定镜像；不要伪造 codename。
- **挂载目录权限错乱**：构建参数 UID/GID 与宿主机不一致。
- **基础镜像拉取失败**：用完整镜像前缀（如 `docker.m.daocloud.io/library/ubuntu:18.04`），或先 `docker pull` 再构建。
- **16.04 上 repo 跑不起来**：Python 3.5 不满足 repo 2.x 的 3.6+ 要求；固定 repo 1.13.11 / `repo-1`，它使用 Python 2.7。
- **16.04 的 git 版本**：系统包就是 2.7.4，直接装即可；不要再源码编译一遍。
- **QSDK 打包时 `bootconfig_tool` 报 ENOENT**：这是 32 位 ELF 缺少 `/lib/ld-linux.so.2`，不是 Python 脚本问题；安装 `libc6:i386` 等 32 位运行库即可。典型连锁反应：`gen_bootconfig_bin.py` → `bootconfig.bin` 缺失 → `pack_hk.py` 找不到 `nand-system-partition-ipq5018.bin` → `nand-*.img` 全部失败。
- **项目自带 Node 10，却用了 NodeSource LTS**：webpack 4 的 md4 在 OpenSSL 3 下报 `ERR_OSSL_EVP_UNSUPPORTED`；npm 10/11 还会报 `` `nmodules` is not a valid npm option ``。应改为解压 `package/node-v10.16.3-linux-x64.tar.gz` 并把其 `bin` 放到 `PATH` 最前，不要用新版 Node 硬顶。
- **用 `NODE_OPTIONS=--openssl-legacy-provider` 代替降版本**：这是新版 Node 的兼容 workaround，不是首选；项目有指定 Node 版本时必须用指定版本（Node 10 也不认识该参数）。
- **`SHELL` 开启 `pipefail` 后又写 `gcc --version | head -1`**：`head` 提前退出会让 `gcc` 收到 SIGPIPE，构建随机报 exit 141。构建期校验用 `| sed -n '1p'`，不要用 `| head -1`。
- **只检查“命令存在”不检查版本**：`node --version`、`npm --version`、`python --version` 必须在 Dockerfile 里断言到项目要求的版本；版本不符要构建失败，不能等编译阶段才暴露。

## 参考

- `references/be191-qsdk-18.04.md` — BE191/IPQ5018 实战案例与决策记录。
- `references/t830-v620-node10.md` — T830/V620 因擅自升级 Node 导致 webpack md4 失败、必须使用项目自带 Node 10.16.3 的案例。
- `references/package-mapping.md` — 文档包清单到 Ubuntu 包的映射、发行版差异、冲突表。
- `templates/` — 已验证的 Dockerfile、`.dockerignore`、bionic 源、使用说明模板。
- `scripts/check-dockerfile.sh` — Dockerfile 静态检查 + `docker build --check`。
