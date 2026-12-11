#!/usr/bin/env bash
# jiuqu-install-docker-wsl: idempotent Docker CE installer for WSL2 Ubuntu.
# Run as root: sudo bash install-docker-wsl.sh --user "$(id -un)"
set -Eeuo pipefail

SKILL_NAME="jiuqu-install-docker-wsl"
DEFAULT_MIRROR="https://docker.m.daocloud.io"
ALIYUN_REPO="https://mirrors.aliyun.com/docker-ce/linux/ubuntu"
OFFICIAL_REPO="https://download.docker.com/linux/ubuntu"
DOCKER_KEY_FPR="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"

MIRROR="$DEFAULT_MIRROR"
USE_MIRROR=1
TARGET_USER=""
REPO_BASE=""
SKIP_KEY_CHECK=0

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$SKILL_NAME" "$*"; }
warn() { printf '\033[1;33m[%s] WARN:\033[0m %s\n' "$SKILL_NAME" "$*" >&2; }
die()  { printf '\033[1;31m[%s] ERROR:\033[0m %s\n' "$SKILL_NAME" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
用法: sudo bash $0 [选项]

在 WSL2 Ubuntu 中安装 Docker Engine (Docker CE)。

选项:
  --user <name>        加入 docker 组的用户（默认 SUDO_USER 或 UID 1000 用户）
  --mirror <url>       registry mirror（默认 $DEFAULT_MIRROR）
  --no-mirror          不配置 registry-mirrors
  --repo-base <url>    指定 Docker CE apt 源（默认自动选择阿里云/官方）
  --skip-key-check     跳过 Docker GPG 指纹校验（不推荐）
  -h, --help           显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)          [[ $# -ge 2 ]] || die "--user 需要参数"; TARGET_USER="$2"; shift 2 ;;
    --mirror)        [[ $# -ge 2 ]] || die "--mirror 需要参数"; MIRROR="$2"; shift 2 ;;
    --no-mirror)     USE_MIRROR=0; shift ;;
    --repo-base)     [[ $# -ge 2 ]] || die "--repo-base 需要参数"; REPO_BASE="$2"; shift 2 ;;
    --skip-key-check) SKIP_KEY_CHECK=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "未知参数: $1（用 --help 查看用法）" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "请以 root 运行: sudo bash $0 --user <用户名>"

[[ -r /etc/os-release ]] || die "找不到 /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "仅支持 Ubuntu，当前 ID=${ID:-unknown}"
CODENAME="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
[[ -n "$CODENAME" ]] || die "无法确定 Ubuntu codename"
ARCH="$(dpkg --print-architecture)"

if ! grep -qi microsoft /proc/version 2>/dev/null; then
  warn "未检测到 WSL 内核标记，仍按 Ubuntu 安装；如非 WSL 请确认这是想要的环境。"
fi

SYSTEMD=0
if [[ "$(ps -p 1 -o comm= 2>/dev/null)" == "systemd" ]]; then
  SYSTEMD=1
else
  warn "PID 1 不是 systemd，安装后 Docker 不会自动随 WSL 启动。"
  warn "建议先在 /etc/wsl.conf 写 [boot] systemd=true，再在 PowerShell 执行 wsl --shutdown。"
fi

# 选择目标用户
if [[ -z "$TARGET_USER" ]]; then
  TARGET_USER="${SUDO_USER:-}"
fi
if [[ -z "$TARGET_USER" ]]; then
  TARGET_USER="$(awk -F: '$3 == 1000 { print $1; exit }' /etc/passwd)"
fi
if [[ -n "$TARGET_USER" ]]; then
  id "$TARGET_USER" >/dev/null 2>&1 || die "用户不存在: $TARGET_USER"
else
  warn "找不到 UID 1000 用户，跳过 docker 组配置；可用 --user 指定。"
fi

log "系统: Ubuntu $VERSION_ID ($CODENAME), arch=$ARCH"

log "安装前置依赖"
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg python3

repo_has_codename() {
  curl -fsIL --max-time 20 "$1/dists/$CODENAME/Release" >/dev/null 2>&1
}

INSTALL_MODE="ce"
if [[ -n "$REPO_BASE" ]]; then
  repo_has_codename "$REPO_BASE" || die "指定的 Docker 源不支持 $CODENAME: $REPO_BASE"
  log "使用指定 Docker CE 源: $REPO_BASE"
elif repo_has_codename "$ALIYUN_REPO"; then
  REPO_BASE="$ALIYUN_REPO"
  log "使用阿里云 Docker CE 源: $REPO_BASE"
elif repo_has_codename "$OFFICIAL_REPO"; then
  REPO_BASE="$OFFICIAL_REPO"
  warn "阿里云源没有 $CODENAME，回退官方源（国内可能较慢）: $REPO_BASE"
else
  INSTALL_MODE="distro"
  warn "Docker CE 源尚不支持 $CODENAME，回退 Ubuntu 自带的 docker.io。"
fi

if [[ "$INSTALL_MODE" == "ce" ]]; then
  log "配置 Docker GPG key"
  install -m 0755 -d /etc/apt/keyrings
  key_tmp="$(mktemp)"
  trap 'rm -f "${key_tmp:-}"' EXIT
  curl -fsSL --max-time 60 "$REPO_BASE/gpg" -o "$key_tmp" || die "下载 Docker GPG key 失败: $REPO_BASE/gpg"

  if command -v gpg >/dev/null 2>&1; then
    fpr="$(gpg --show-keys --with-colons --with-fingerprint "$key_tmp" 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }')"
    if [[ "$fpr" != "$DOCKER_KEY_FPR" ]]; then
      if [[ $SKIP_KEY_CHECK -eq 1 ]]; then
        warn "GPG 指纹不匹配（$fpr），已按 --skip-key-check 继续。"
      else
        die "GPG 指纹不匹配: ${fpr:-unknown}，期望 $DOCKER_KEY_FPR。确认网络/镜像可信，或显式使用 --skip-key-check。"
      fi
    fi
  else
    warn "未找到 gpg，跳过指纹校验。"
  fi
  install -m 0644 "$key_tmp" /etc/apt/keyrings/docker.asc
  rm -f "$key_tmp"
  trap - EXIT

  SRC_LIST=/etc/apt/sources.list.d/docker.list
  if [[ -f "$SRC_LIST" ]] && ! grep -q "signed-by=/etc/apt/keyrings/docker.asc" "$SRC_LIST"; then
    backup="${SRC_LIST}.jiuqu-backup-$(date +%Y%m%d%H%M%S)"
    cp -a "$SRC_LIST" "$backup"
    log "已备份旧源文件到 $backup"
  fi
  echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] $REPO_BASE $CODENAME stable" > "$SRC_LIST"

  log "安装 Docker Engine (Docker CE)"
  apt-get update
  apt-get install -y --no-install-recommends \
    docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin
else
  log "安装 Ubuntu 仓库中的 docker.io"
  apt-get update
  apt-get install -y --no-install-recommends docker.io
  apt-get install -y --no-install-recommends docker-compose-v2 2>/dev/null \
    || apt-get install -y --no-install-recommends docker-compose 2>/dev/null \
    || warn "docker compose 未安装，可稍后手动安装 docker-compose-v2。"
fi

DAEMON_JSON=/etc/docker/daemon.json
DAEMON_CHANGED=0
if [[ $USE_MIRROR -eq 1 ]]; then
  log "配置镜像加速: $MIRROR"
  install -m 0755 -d /etc/docker
  set +e
  python3 - "$DAEMON_JSON" "$MIRROR" <<'PY'
import json
import os
import shutil
import sys
import time

path, mirror = sys.argv[1], sys.argv[2]
data = {}

if os.path.exists(path) and os.path.getsize(path) > 0:
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:  # noqa: BLE001
        backup = f"{path}.jiuqu-backup-{time.strftime('%Y%m%d%H%M%S')}"
        shutil.copy2(path, backup)
        sys.exit(f"daemon.json 不是合法 JSON，已备份到 {backup}: {exc}")

if not isinstance(data, dict):
    sys.exit("daemon.json 顶层不是 JSON 对象")

mirrors = data.get("registry-mirrors")
if mirrors is None:
    mirrors = []
elif not isinstance(mirrors, list):
    sys.exit("daemon.json 的 registry-mirrors 不是数组")

if mirror in mirrors:
    sys.exit(3)

mirrors = [mirror] + [m for m in mirrors if m != mirror]
data["registry-mirrors"] = mirrors

if os.path.exists(path):
    backup = f"{path}.jiuqu-backup-{time.strftime('%Y%m%d%H%M%S')}"
    shutil.copy2(path, backup)

tmp = f"{path}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
os.replace(tmp, path)
PY
  rc=$?
  set -e
  case $rc in
    0) DAEMON_CHANGED=1 ;;
    3) log "registry-mirrors 已包含 $MIRROR，无需修改" ;;
    *) die "更新 $DAEMON_JSON 失败（退出码 $rc）" ;;
  esac
fi

if [[ $SYSTEMD -eq 1 ]]; then
  log "启用并启动 Docker 服务"
  systemctl daemon-reload
  systemctl enable docker >/dev/null 2>&1 || warn "systemctl enable docker 失败"
  if [[ $DAEMON_CHANGED -eq 1 ]] || ! systemctl is-active --quiet docker; then
    systemctl restart docker
  else
    systemctl start docker >/dev/null 2>&1 || true
  fi
else
  warn "尝试用 service 启动 Docker（systemd 未启用）"
  service docker start || warn "Docker 未能启动，启用 systemd 后重试"
fi

log "等待 Docker 守护进程就绪"
ready=0
for _ in $(seq 1 30); do
  if docker info >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[[ $ready -eq 1 ]] || die "Docker 守护进程未就绪，请查看: journalctl -u docker --no-pager -n 100"

if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  groupadd -f docker
  if id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx docker; then
    log "用户 $TARGET_USER 已在 docker 组"
  else
    usermod -aG docker "$TARGET_USER"
    log "已把 $TARGET_USER 加入 docker 组（重新登录 WSL 后生效）"
  fi
fi

log "Docker 版本: $(docker --version)"
docker compose version >/dev/null 2>&1 && log "Docker Compose: $(docker compose version --short 2>/dev/null || docker compose version)" || warn "docker compose 不可用"
log "镜像加速: $(docker info --format '{{json .RegistryConfig.Mirrors}}' 2>/dev/null || echo unknown)"

cat <<EOF

安装完成。
- 如果当前终端提示 permission denied，请重新登录 WSL 或执行: newgrp docker
- 验证命令: docker run --rm docker.m.daocloud.io/library/hello-world
- 查看版本: docker --version && docker compose version
EOF
