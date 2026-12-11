---
name: Jiuqu Install Docker WSL
description: Install Docker Engine (Docker CE) inside WSL2 Ubuntu with systemd, apt repository, registry mirror, and docker group setup (在 WSL2 Ubuntu 中安装 Docker / docker-ce / Docker Engine，配置镜像加速和 docker 用户组). Use when the user asks to install Docker on WSL/Windows, when `docker` is missing or reports permission denied on /var/run/docker.sock, or when the Docker daemon fails to start in WSL. Covers Ubuntu codename detection, Aliyun/official apt repo fallback, non-interactive root via wsl.exe, and hello-world verification.
---

# Jiuqu Install Docker WSL

在 WSL2 的 Ubuntu 中安装 Docker Engine（Docker CE），并完成用户组、镜像加速、systemd 开机自启和验证。

## 结论（先看这里）

- WSL2 + systemd 下直接安装 **Docker CE** 即可，不需要 Docker Desktop。
- 软件源优先用阿里云 `mirrors.aliyun.com/docker-ce`，按 `VERSION_CODENAME` 自动匹配；阿里云没有该 codename 时回退官方源；两者都没有时回退 Ubuntu 自带的 `docker.io`。
- 安装 Docker 不要动系统的 OpenSSL、Python 等无关包。
- 安装后必须把用户加入 `docker` 组；**当前 shell 不会立即生效**，需要重新登录 WSL 或 `newgrp docker`。
- WSL 内可以用 `wsl.exe -u root -- <命令>` 获得免密 root，适合 agent 非交互执行；仅在本机 WSL 使用，不要把密码写进命令或文件。
- 镜像加速写入 `/etc/docker/daemon.json` 的 `registry-mirrors`，默认 `https://docker.m.daocloud.io`；修改后需要重启 docker。
- 国内网络下优先使用带镜像前缀的完整镜像名，例如 `docker.m.daocloud.io/library/hello-world`。

## 工作流

### 1. 环境检查

```bash
cat /etc/os-release
uname -r
ps -p 1 -o comm=
id
command -v docker || true
systemctl is-system-running 2>&1 | head -n 1
sudo -n true 2>&1 && echo "sudo 免密可用" || echo "sudo 需要密码"
```

判断：

- `ID=ubuntu`；`VERSION_CODENAME` 用于拼 Docker 软件源。
- `uname -r` 含 `microsoft` 即为 WSL2。
- PID 1 是 `systemd` 才能用 `systemctl`。不是的话先按 `references/troubleshooting.md` 启用 systemd。
- 若 `command -v docker` 指向 `/mnt/wsl/docker-desktop/...`，说明是 Docker Desktop 的 WSL 集成，先决定用 Desktop 还是 WSL 原生 Docker，二选一。

### 2. 取得 root

优先检查免密 sudo：

```bash
sudo -n true && echo ok
```

如果 sudo 需要密码（agent 无法交互），在 WSL 内执行：

```bash
wsl.exe -u root -- id
```

确认返回 `uid=0` 后，用 `wsl.exe -u root -- bash <脚本绝对路径> ...` 运行安装脚本。

### 3. 运行安装脚本

脚本位于 `scripts/install-docker-wsl.sh`（相对本 `SKILL.md`）。因为可能以 root 通过新会话执行，**使用绝对路径**：

```bash
SKILL_DIR="/home/$(id -un)/.config/opencode/skills/jiuqu-install-docker-wsl"

# 方式 A：当前用户有免密 sudo，或愿意交互输入密码
sudo bash "$SKILL_DIR/scripts/install-docker-wsl.sh" --user "$(id -un)"

# 方式 B：agent 非交互，通过 WSL 的 root 会话执行
wsl.exe -u root -- bash "$SKILL_DIR/scripts/install-docker-wsl.sh" --user "$(id -un)"
```

常用参数：

| 参数 | 说明 |
|---|---|
| `--user <name>` | 加入 docker 组的用户；默认 `SUDO_USER`，否则 UID 1000 用户 |
| `--mirror <url>` | 覆盖默认镜像加速地址 |
| `--no-mirror` | 不写 `registry-mirrors` |
| `--repo-base <url>` | 指定 Docker CE 软件源；默认自动选阿里云/官方 |
| `--skip-key-check` | 跳过 GPG 指纹校验（不推荐） |

脚本行为：

- 幂等：重复执行不会重复添加用户组或软件源；已安装时只校正配置。
- 写入前备份已有的 `/etc/apt/sources.list.d/docker.list` 和 `/etc/docker/daemon.json`（仅在实际修改时备份）。
- 仅在 `daemon.json` 变化或 docker 未运行时重启服务，避免误杀运行中的容器。
- 失败时非 0 退出并打印原因。

### 4. 验证

```bash
bash "$SKILL_DIR/scripts/verify-docker-wsl.sh"
```

需要实际拉取并运行测试容器时：

```bash
bash "$SKILL_DIR/scripts/verify-docker-wsl.sh" --run
```

或手动执行：

```bash
docker --version
docker compose version
systemctl is-active docker
docker info --format '{{.ServerVersion}} {{json .RegistryConfig.Mirrors}}'
docker run --rm docker.m.daocloud.io/library/hello-world
```

注意：如果当前 shell 在加入 docker 组之前启动，`docker info` 会报 `permission denied while trying to connect to the Docker daemon socket`。这是正常的，见下一步。

### 5. 让 docker 组生效

告诉用户任选一种：

- 关闭当前终端，重新打开 WSL；
- 在 PowerShell 执行 `wsl --shutdown` 后重新进入；
- 临时在当前终端执行 `newgrp docker`。

验证：

```bash
id | grep docker
docker run --rm docker.m.daocloud.io/library/hello-world
```

### 6. 收尾告知

- Docker 版本、Compose 版本、镜像加速地址。
- 是否需要重新登录才能免 sudo。
- `docker` 组等价于 root 权限，不要把不可信用户加入。
- WSL 关机后 Docker 会随 systemd 自动启动；若 systemd 未启用，需要手动 `sudo service docker start`。

## 边界

- 只处理 **WSL2 的 Ubuntu**；WSL1、原生 Windows、Docker Desktop 的安装不在范围内（Desktop 只做共存排查）。
- 不修改与 Docker 无关的系统包（OpenSSL、Python、Qt 等）。
- 不自动升级 Docker 大版本；使用发行版仓库当前稳定版。
- 不在脚本或日志中写用户密码；agent 不回显密码。
- 不删除已有容器/镜像；清理操作必须由用户明确要求。
- 国内镜像地址可能变化；失败时按 `references/troubleshooting.md` 排查，不要盲目叠加多个不可信 mirror。

## 已验证环境

- Ubuntu 26.04 LTS (resolute) on WSL2，systemd 已启用
- Docker CE 29.7.2，Docker Compose v5.5.0
- 阿里云 docker-ce 源 + DaoCloud 加速
- `docker run --rm docker.m.daocloud.io/library/hello-world` 通过

## 文件

- `scripts/install-docker-wsl.sh` — 幂等安装脚本。
- `scripts/verify-docker-wsl.sh` — 只读检查脚本（`--run` 才运行容器）。
- `references/troubleshooting.md` — 权限、systemd、网络、镜像、Docker Desktop 共存等问题。
