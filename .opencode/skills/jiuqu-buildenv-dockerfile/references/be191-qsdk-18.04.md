# 实战案例：BE191 / IPQ5018 QSDK 编译环境

- 原始需求：`/mnt/e/document/ap/BE191/资料/编译环境.txt`
- 目标：生成可直接使用的 Dockerfile、`.dockerignore`、使用说明
- 产出：`/mnt/e/document/ap/BE191/资料/Dockerfile`（内容与本技能 `templates/Dockerfile.ubuntu18.04-qsdk` 一致）

## 需求摘要

文档要求 QSDK 编译主机安装：

```text
gcc g++ binutils patch bzip2 flex make gettext pkg-config unzip
zlib1g-dev libc6-dev subversion libncurses5-dev gawk sharutils curl
libxml-parser-perl python-yaml ocaml-nox ocaml ocaml-findlib
libssl-dev libfdt-dev device-tree-compiler u-boot-tools
```

补充说明：

- Ubuntu 18.04 需要 `libssl1.0-dev`
- 建议源码编译 git 2.7.4（`--with-openssl --prefix=/usr`）
- 安装 `repo` 到 `~/bin` 并加入 PATH
- 官方测试发行版：Ubuntu 16.04 / 18.04、Debian Squeeze/Wheezy

## 关键决策

| 问题 | 决策 | 原因 |
|---|---|---|
| 基础镜像 | `ubuntu:18.04` | 文档测试过；16.04 太老，18.04 更适合 `libssl1.0-dev` |
| 镜像前缀 | `docker.m.daocloud.io/library/ubuntu:18.04` | 国内拉取稳定，符合已有环境 |
| apt 源 | 阿里云 bionic | 已实测 `dists/bionic/Release` 返回 200 |
| OpenSSL | 只装 `libssl1.0-dev` | 与 `libssl-dev` 冲突；SDK 要求 1.0 |
| git 的 HTTP 支持 | `libcurl4-gnutls-dev` | `libcurl4-openssl-dev` 与 `libssl1.0-dev` 冲突 |
| git | 源码 2.7.4 tarball | 文档指定版本；避免 clone 整个仓库 |
| repo | 装到 `/usr/local/bin` | 多用户可用；`~/bin` 不是必须 |
| repo 地址 | 清华镜像 + `REPO_URL` | 国内可用，可覆盖 |
| 用户 | `ARG USER_NAME/UID/GID` | 挂载源码后权限与宿主机一致 |
| 环境变量 | `FORCE_UNSAFE_CONFIGURE=1` | QSDK/OpenWrt 以 root 构建 configure 时必需 |
| 构建上下文 | `.dockerignore` 用 `*` | 资料目录约 197MB（含 RAR/PDF），且 Dockerfile 没有 COPY/ADD |

## 冲突验证记录

在 bionic Packages 索引中确认：

```text
Package: libssl1.0-dev
Depends: libssl1.0.0
Conflicts: libssl-dev

Package: libssl-dev
Depends: libssl1.1
Conflicts: libssl1.0-dev

Package: libcurl4-openssl-dev
Conflicts: libcurl4-gnutls-dev, libcurl4-nss-dev, libssl-dev (<< 1.1), libssl1.0-dev

Package: libcurl4-gnutls-dev
Depends: libcurl3-gnutls
Conflicts: libcurl4-nss-dev, libcurl4-openssl-dev
```

结论：`libssl1.0-dev` + `libcurl4-gnutls-dev` 可以共存；`libssl1.0-dev` + `libssl-dev` 或 `libcurl4-openssl-dev` 不行。

## 最终结构

```text
资料/
├── Dockerfile
├── .dockerignore        # * 和 !Dockerfile
├── dockerfile使用.txt
└── 编译环境.txt
```

镜像内主要版本：

- Ubuntu 18.04 (bionic)
- git 2.7.4（源码，OpenSSL 1.0）
- Python 2.7 + Python 3.6
- repo（`/usr/local/bin/repo`，Python 3）
- `FORCE_UNSAFE_CONFIGURE=1`

## 构建与使用

```bash
cd "/mnt/e/document/ap/BE191/资料"

docker build \
  --build-arg USER_NAME=$(whoami) \
  --build-arg USER_UID=$(id -u) \
  --build-arg USER_GID=$(id -g) \
  -t be191-qsdk:18.04 .

docker run --name BE191 \
  -v "$PWD":/w/ \
  -v /etc/localtime:/etc/localtime:ro \
  -w /w/ -it be191-qsdk:18.04
```

容器内检查：

```bash
gcc --version
git --version          # 2.7.4
python --version       # 2.7
python3 --version      # 3.6
repo --version
dtc --version
mkimage -V
```

## 验证状态

- `docker build --check` 通过，无警告
- `.dockerignore` 使构建上下文从约 197MB 降到 54B
- 镜像语法与包名已按 bionic 源核对
- 未完成整镜像真实构建（依赖网络与时间）；首次构建约 5~15 分钟

## 已知取舍

- 固定 OpenSSL 1.0 后，任何必须使用 OpenSSL 1.1 头文件的组件都不能直接加进来；需要单独构建阶段或换基础镜像。
- QSDK 完整编译可能还需要项目私有工具；本镜像只覆盖文档列出的 host 环境和常用工具。
- 若 SDK 需要 32 位宿主工具，追加 `gcc-multilib libc6-dev-i386` 并 `dpkg --add-architecture i386`。
- 源码放在 `/mnt/e` 会因 9p 文件系统变慢；建议放到 WSL 原生文件系统。

## 相关文件

- `templates/Dockerfile.ubuntu18.04-qsdk`
- `templates/.dockerignore`
- `templates/sources.list.bionic`
- `templates/dockerfile使用.txt`
