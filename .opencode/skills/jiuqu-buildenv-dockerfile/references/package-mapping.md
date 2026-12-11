# 编译环境包清单映射（Ubuntu）

## 基础映射

| 文档中的项 | Ubuntu 包 | 说明 |
|---|---|---|
| gcc, g++, binutils, libc headers | `build-essential gcc g++ binutils libc6-dev` | `build-essential` 已包含大部分 |
| gawk | `gawk` | 不要用 mawk 替代 |
| patch | `patch` | |
| bzip2 | `bzip2` | |
| flex | `flex` | |
| bison | `bison` | 文档漏写时也常需要 |
| gettext | `gettext` | |
| pkg-config | `pkg-config` | |
| unzip / zip | `unzip zip` | |
| zlib headers | `zlib1g-dev` | |
| sharutils | `sharutils` | uuencode/uudecode |
| curl | `curl` | |
| make | `make` | |
| subversion | `subversion` | |
| git | `git` 或源码编译 | 文档指定版本时源码编译 |
| libncurses-dev | bionic: `libncurses5-dev`；jammy+: `libncurses-dev` | 包名随发行版变化 |
| libxml-parser-perl | `libxml-parser-perl` | |
| python-yaml | `python-yaml`（Py2）；`python3-yaml`（Py3） | 老 SDK 常用 Py2 |
| ocaml-nox, ocaml, ocaml-findlib | `ocaml-nox ocaml ocaml-findlib` | |
| libssl-dev | `libssl-dev` | 与 `libssl1.0-dev` 冲突 |
| libssl1.0-dev（18.04 备注） | `libssl1.0-dev` | 只用于需要 OpenSSL 1.0 的老 SDK |
| libfdt-dev | `libfdt-dev` | |
| device-tree-compiler | `device-tree-compiler` | 提供 `dtc` |
| u-boot-tools | `u-boot-tools` | 提供 `mkimage`、`mkenvimage` |

## QSDK/OpenWrt 常用补充

| 包 | 用途 |
|---|---|
| `python python2.7 python-dev` | 老构建脚本、repo 兼容 |
| `python3 python3-dev` | 新版 repo / 脚本 |
| `libcurl4-gnutls-dev` | git HTTPS（与 libssl1.0-dev 兼容） |
| `libexpat1-dev` | git HTTP |
| `libelf-dev` | 部分 host 工具 |
| `liblz4-dev liblzo2-dev libbz2-dev` | 文件系统/压缩工具 |
| `rsync bc cpio diffstat file time` | 构建脚本常用 |
| `xz-utils zstd lz4` | 解压/打包 |
| `quilt` | patch 管理 |
| `autoconf automake libtool` | autoreconf |
| `cmake` | 部分 host 工具 |
| `re2c` | 词法生成 |
| `openssh-client` | git ssh |
| `ca-certificates` | HTTPS |
| `sudo` | 普通用户提权 |

## 发行版差异

### Ubuntu 16.04 (xenial)

- EOL，但阿里云镜像仍提供 `xenial`；先验证：
  ```bash
  curl -fsI --max-time 15 https://mirrors.aliyun.com/ubuntu/dists/xenial/Release
  ```
- apt 自带 **git 2.7.4**，与常见 QSDK 文档要求一致，直接 `apt-get install git`，无需源码编译。
- `libssl-dev` 就是 **OpenSSL 1.0.2**；xenial 没有 `libssl1.0-dev`，也不需要。
- `libcurl4-openssl-dev` 与 `libssl-dev` 同为 1.0，可正常工作。
- Python 2.7 + Python 3.5；**最新 repo 要求 Python 3.6+**，所以固定 repo 1.13.11（`repo-1` 分支，Python 2.7）：
  ```dockerfile
  ENV REPO_URL=https://mirrors.tuna.tsinghua.edu.cn/git/git-repo \
      REPO_REV=repo-1
  RUN git clone --depth 1 --branch v1.13.11 "$REPO_URL" /tmp/git-repo \
      && install -m 0755 /tmp/git-repo/repo /usr/local/bin/repo \
      && rm -rf /tmp/git-repo
  ```
- 包名：`libncurses5-dev`、`libncursesw5-dev`；`zstd`（0.5.1）、`liblz4-tool` 可用。

### Ubuntu 18.04 (bionic)

- EOL，但阿里云镜像仍提供 `bionic`；先验证：
  ```bash
  curl -fsI --max-time 15 https://mirrors.aliyun.com/ubuntu/dists/bionic/Release
  ```
- `libncurses5-dev`（不是 `libncurses-dev`）
- `python` 默认是 Python 2.7
- 同时存在 `libssl-dev`（1.1）和 `libssl1.0-dev`（1.0），二者冲突
- `libcurl4-openssl-dev` 与 `libssl1.0-dev` 冲突，改用 `libcurl4-gnutls-dev`

### Ubuntu 20.04 / 22.04 / 24.04

- `libncurses-dev` 替代 `libncurses5-dev`
- 一般只有 `libssl-dev`（1.1/3.x），没有 `libssl1.0-dev`
- 老 SDK 需要 Python 2 / OpenSSL 1.0 时，优先 18.04
- 新 SDK 明确支持时再用新 LTS

### Debian

- 包名接近 Ubuntu，但 `libssl1.0-dev`、老 python 包可能不同
- 老 Debian（squeeze/wheezy）镜像与源基本不可用，通常需要 `old-releases` 或重建环境

### Alpine

- musl libc，QSDK 的预编译 host 工具/二进制通常不兼容
- 不建议用于 QSDK 编译环境

## 32 位宿主工具（QSDK 常见）

QSDK 打包脚本会调用随包提供的 32 位工具，例如：

```text
common/build/ipq/bootconfig_tool: ELF 32-bit LSB executable, Intel 80386,
  dynamically linked, interpreter /lib/ld-linux.so.2
```

如果镜像只装了 64 位运行库，`subprocess.Popen()` 会抛出：

```text
OSError: [Errno 2] No such file or directory
```

看起来像“文件不存在”，实际是 **ELF 解释器 `/lib/ld-linux.so.2` 不存在**。连锁反应：

```text
bootconfig_tool 执行失败
→ bootconfig.bin 未生成
→ pack_hk.py 找不到 nand-system-partition-ipq5018.bin
→ nand-ipq5018-single.img / apps.img 生成失败
→ gen_factory_bin.sh 里的 dd 继续报文件缺失
```

修复（16.04/18.04 通用）：

```dockerfile
RUN dpkg --add-architecture i386 \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        libc6:i386 lib32z1 lib32ncurses5 lib32stdc++6 \
    && rm -rf /var/lib/apt/lists/*
```

验证：

```bash
file /path/to/bootconfig_tool
ldd /path/to/bootconfig_tool
/path/to/bootconfig_tool -h
```

`ldd` 能正常输出 `libc.so.6 => /lib/i386-linux-gnu/libc.so.6` 即正常。

## 冲突速查

| A | B | 结果 |
|---|---|---|
| `libssl-dev` | `libssl1.0-dev` | **冲突** |
| `libcurl4-openssl-dev` | `libssl1.0-dev` | **冲突** |
| `libcurl4-openssl-dev` | `libcurl4-gnutls-dev` | **冲突** |
| `libcurl4-gnutls-dev` | `libssl1.0-dev` | 可共存 |
| `docker.io` | `docker-ce` | 同一用途，选一个 |
| `python-yaml` | `python3-yaml` | 可共存（对应不同 Python） |

## 验证包与依赖的方法

查包是否存在、依赖和冲突（以 bionic main 为例）：

```bash
curl -s http://mirrors.aliyun.com/ubuntu/dists/bionic/main/binary-amd64/Packages.gz \
  | gzip -dc \
  | awk '/^Package: libssl1.0-dev$/{f=1} f&&/^(Package|Version|Depends|Conflicts):/{print} f&&/^$/{if(f)exit}'
```

多个组件（universe）也要查：

```bash
for comp in main universe; do
  curl -s "http://mirrors.aliyun.com/ubuntu/dists/bionic/$comp/binary-amd64/Packages.gz" \
    | gzip -dc | grep -A6 '^Package: ocaml-findlib$'
done
```

在临时容器里查（需要网络）：

```bash
docker run --rm ubuntu:18.04 bash -lc '
  apt-get update >/dev/null
  apt-cache policy libssl1.0-dev libssl-dev libcurl4-gnutls-dev
'
```

## 版本备注

- 文档写 `libssl-dev`，但 18.04 备注又要求 `libssl1.0-dev`。这不是“两个都装”，而是“18.04 改用 1.0”。
- 文档里的 `ocaml￾findlib` 是 PDF 换行导致的断字，实际包名是 `ocaml-findlib`。
- `python-yaml` 是 Python 2 包；如果 SDK 用 Python 3，补 `python3-yaml`。
- 系统 root 下构建 OpenWrt/QSDK 时，`FORCE_UNSAFE_CONFIGURE=1` 通常必需。
