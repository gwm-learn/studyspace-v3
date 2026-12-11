#!/usr/bin/env bash
# jiuqu-install-docker-wsl: read-only verification. Use --run to test a container.
set -uo pipefail

RUN=0
if [[ "${1:-}" == "--run" ]]; then
  RUN=1
elif [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "用法: bash $0 [--run]"
  echo "  --run  额外拉取并运行 hello-world 容器"
  exit 0
elif [[ -n "${1:-}" ]]; then
  echo "未知参数: $1" >&2
  exit 2
fi

FAIL=0
pass() { printf '  [ OK ] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAIL=1; }
info() { printf '  [INFO] %s\n' "$*"; }
section() { printf '\n== %s ==\n' "$*"; }

section "系统"
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  info "Ubuntu ${VERSION_ID:-?} (${VERSION_CODENAME:-?})"
else
  fail "找不到 /etc/os-release"
fi
if grep -qi microsoft /proc/version 2>/dev/null; then
  pass "WSL 内核: $(uname -r)"
else
  info "未检测到 WSL 标记，内核: $(uname -r)"
fi
if [[ "$(ps -p 1 -o comm= 2>/dev/null)" == "systemd" ]]; then
  pass "PID 1 是 systemd"
else
  fail "PID 1 不是 systemd，Docker 无法随 WSL 自动启动"
fi

section "Docker 客户端"
if command -v docker >/dev/null 2>&1; then
  pass "$(docker --version)"
  if docker compose version >/dev/null 2>&1; then
    pass "Compose: $(docker compose version --short 2>/dev/null || echo installed)"
  else
    fail "docker compose 不可用"
  fi
else
  fail "未找到 docker 命令"
fi

section "Docker 守护进程"
if docker info >/dev/null 2>&1; then
  pass "守护进程可访问"
  info "Server: $(docker info --format '{{.ServerVersion}}')"
  info "Driver: $(docker info --format '{{.Driver}}')"
  info "Cgroup: $(docker info --format '{{.CgroupDriver}}')"
  info "Mirrors: $(docker info --format '{{json .RegistryConfig.Mirrors}}' 2>/dev/null || echo unknown)"
else
  fail "无法访问 Docker 守护进程（可能是权限或服务未启动）"
  info "排查: id | grep docker; sudo systemctl status docker"
fi

section "docker 组"
if getent group docker >/dev/null 2>&1; then
  pass "docker 组存在: $(getent group docker)"
  if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
    pass "当前用户已在 docker 组"
  else
    fail "当前用户不在 docker 组（或本 shell 尚未重新登录）"
    info "执行 newgrp docker，或重新登录 WSL"
  fi
else
  fail "docker 组不存在"
fi

section "daemon.json"
DAEMON_JSON=/etc/docker/daemon.json
if [[ -f "$DAEMON_JSON" ]]; then
  if python3 -m json.tool "$DAEMON_JSON" >/dev/null 2>&1; then
    pass "$DAEMON_JSON 是合法 JSON"
    info "registry-mirrors: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("registry-mirrors", []))' "$DAEMON_JSON" 2>/dev/null || echo unknown)"
  else
    fail "$DAEMON_JSON 不是合法 JSON"
  fi
else
  info "没有 $DAEMON_JSON（未配置镜像加速）"
fi

if [[ $RUN -eq 1 ]]; then
  section "运行测试容器"
  if docker run --rm docker.m.daocloud.io/library/hello-world; then
    pass "hello-world 运行成功"
  else
    fail "hello-world 运行失败（检查网络/镜像加速）"
  fi
fi

printf '\n'
if [[ $FAIL -eq 0 ]]; then
  echo "全部检查通过。"
else
  echo "存在失败项，请按 references/troubleshooting.md 排查。"
fi
exit "$FAIL"
