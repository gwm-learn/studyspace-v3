#!/usr/bin/env bash
# jiuqu-buildenv-dockerfile: validate a build-environment Dockerfile.
# Usage: bash check-dockerfile.sh [Dockerfile] [build-context-dir]
set -uo pipefail

DOCKERFILE="${1:-Dockerfile}"
CONTEXT="${2:-$(dirname "$DOCKERFILE")}"

if [[ ! -f "$DOCKERFILE" ]]; then
  echo "找不到 Dockerfile: $DOCKERFILE" >&2
  exit 2
fi
if [[ ! -d "$CONTEXT" ]]; then
  echo "找不到构建上下文: $CONTEXT" >&2
  exit 2
fi

DOCKERFILE_ABS="$(readlink -f "$DOCKERFILE")"
CONTEXT_ABS="$(readlink -f "$CONTEXT")"

CLEAN="$(mktemp)"
trap 'rm -f "$CLEAN"' EXIT
# 检查依赖时忽略整行注释，避免把“说明文字”当成真实包名。
grep -v '^[[:space:]]*#' "$DOCKERFILE" > "$CLEAN" || true

FAIL=0
WARN=0

err()  { printf '  [FAIL] %s\n' "$*"; FAIL=1; }
warn() { printf '  [WARN] %s\n' "$*"; WARN=$((WARN + 1)); }
ok()   { printf '  [ OK ] %s\n' "$*"; }
info() { printf '  [INFO] %s\n' "$*"; }
sec()  { printf '\n== %s ==\n' "$*"; }

sec "文件"
ok "$DOCKERFILE_ABS"
if grep -q $'\r' "$DOCKERFILE"; then
  err "Dockerfile 含 CRLF，必须使用 LF 行尾"
else
  ok "LF 行尾"
fi
if [[ "$(head -c 3 "$DOCKERFILE" 2>/dev/null)" == $'\xef\xbb\xbf' ]]; then
  warn "含 UTF-8 BOM，建议去掉"
fi

sec "指令"
first_instr="$(awk '
  /^[[:space:]]*#/ { next }
  /^[[:space:]]*$/ { next }
  { print tolower($1); exit }
' "$DOCKERFILE")"
if [[ "$first_instr" == "from" ]]; then
  ok "第一条有效指令是 FROM"
else
  err "第一条有效指令不是 FROM: ${first_instr:-none}"
fi

from_line="$(grep -m1 -Ei '^[[:space:]]*FROM[[:space:]]+' "$DOCKERFILE" || true)"
img="$(printf '%s\n' "$from_line" | awk '{print $2}')"
if [[ -n "$img" ]]; then
  ok "基础镜像: $img"
  if [[ "$img" == *@sha256:* ]]; then
    ok "使用 digest 固定"
  elif [[ "$img" == *:* && "$img" != */*:* ]]; then
    tag="${img##*:}"
    [[ "$tag" == "latest" ]] && warn "使用了 latest，建议固定版本 tag"
  elif [[ "$img" == *:* ]]; then
    tag="${img##*:}"
    [[ "$tag" == "latest" ]] && warn "使用了 latest，建议固定版本 tag"
    [[ "$tag" == "latest" ]] || ok "镜像 tag: $tag"
  else
    warn "基础镜像没有 tag/digest，默认 latest"
  fi
else
  err "无法解析 FROM"
fi

if grep -Eqi '^[[:space:]]*(run|copy|add|env|workdir|user|cmd|entrypoint)[[:space:]]' "$DOCKERFILE" \
   && [[ "$(grep -nEi '^[[:space:]]*FROM[[:space:]]+' "$DOCKERFILE" | head -1 | cut -d: -f1)" -gt 1 ]]; then
  first_non_comment="$(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { print tolower($1); exit }
  ' "$DOCKERFILE")"
  [[ "$first_non_comment" == "from" ]] || warn "FROM 之前出现了其它指令（ARG 可以）"
fi

sec "apt 习惯"
if grep -Eqi 'apt(-get)?[[:space:]]+(install|update|upgrade|dist-upgrade)' "$CLEAN"; then
  apt_issue=0
  if ! grep -q 'DEBIAN_FRONTEND=noninteractive' "$CLEAN"; then
    warn "建议设置 DEBIAN_FRONTEND=noninteractive"
    apt_issue=1
  fi
  if grep -Eqi 'apt(-get)?[[:space:]]+(upgrade|dist-upgrade)' "$CLEAN"; then
    warn "不建议在构建中执行 apt upgrade/dist-upgrade"
    apt_issue=1
  fi
  if ! grep -q -- '--no-install-recommends' "$CLEAN"; then
    warn "apt-get install 建议加 --no-install-recommends"
    apt_issue=1
  fi
  if ! grep -q '/var/lib/apt/lists' "$CLEAN"; then
    warn "建议在同一 RUN 中清理 /var/lib/apt/lists/*"
    apt_issue=1
  fi
  (( apt_issue == 0 )) && ok "apt 使用符合建议"
fi

sec "依赖冲突"
ssl11=0
ssl10=0
grep -Eq '(^|[^[:alnum:]_.-])libssl-dev([^[:alnum:]_.-]|$)' "$CLEAN" && ssl11=1
grep -Eq '(^|[^[:alnum:]_.-])libssl1\.0-dev([^[:alnum:]_.-]|$)' "$CLEAN" && ssl10=1
if (( ssl11 == 1 && ssl10 == 1 )); then
  err "同时安装 libssl-dev 和 libssl1.0-dev，二者在 Ubuntu 18.04 上冲突"
elif (( ssl10 == 1 )); then
  ok "检测到 libssl1.0-dev（不要同时装 libssl-dev）"
elif (( ssl11 == 1 )); then
  ok "检测到 libssl-dev"
fi

sec "32 位运行库"
if grep -q 'libc6:i386' "$CLEAN"; then
  ok "已安装 libc6:i386（QSDK 32 位宿主工具需要）"
elif grep -q 'FORCE_UNSAFE_CONFIGURE' "$CLEAN"; then
  warn "检测到 QSDK/OpenWrt 环境但缺少 libc6:i386；bootconfig_tool 等 32 位工具会报 ENOENT"
else
  info "未检测到 i386 运行库"
fi

sec "续行与注释"
cont_issues="$(awk '
  /^[[:space:]]*#/ {
    if (prev_cont) print NR
    prev_cont = 0
    next
  }
  /\\[[:space:]]*$/ { prev_cont = 1; next }
  { prev_cont = 0 }
' "$DOCKERFILE")"
if [[ -n "$cont_issues" ]]; then
  warn "续行中夹了注释（行号: $(echo "$cont_issues" | tr '\n' ' ')），建议把注释移到指令外"
else
  ok "没有发现续行中的注释"
fi

sec "运行用户"
last_user="$(grep -Ei '^[[:space:]]*USER[[:space:]]+' "$CLEAN" | tail -n1 | awk '{print $2}' || true)"
if [[ -n "$last_user" && "$last_user" == "root" ]]; then
  warn "最终 USER 是 root，建议构建环境使用普通用户"
elif [[ -n "$last_user" ]]; then
  ok "最终 USER: $last_user"
else
  info "没有 USER 指令（默认 root）"
fi
if ! grep -Eqi '^[[:space:]]*WORKDIR[[:space:]]+' "$CLEAN"; then
  warn "没有 WORKDIR"
fi

sec "构建上下文"
IGNORE_ALL=0
if [[ -f "$CONTEXT_ABS/.dockerignore" ]]; then
  ok ".dockerignore 存在"
  if grep -qx '\*' "$CONTEXT_ABS/.dockerignore" 2>/dev/null; then
    IGNORE_ALL=1
    info "使用 * 排除，实际发送给 daemon 的上下文很小"
  fi
else
  warn "缺少 .dockerignore；如果镜像没有 COPY/ADD，可用 * 和 !Dockerfile"
fi
size_kb="$(du -sk "$CONTEXT_ABS" 2>/dev/null | awk '{print $1}')"
info "上下文目录大小: ${size_kb:-?} KB（未计算 .dockerignore 的排除）"
if [[ -n "${size_kb:-}" ]] && (( size_kb > 51200 )); then
  if [[ $IGNORE_ALL -eq 1 ]]; then
    info "目录较大，但 .dockerignore 已用 * 排除，不会发送给 daemon"
  else
    warn "上下文大于 50MB，确认是否真的需要 COPY/ADD，或使用独立目录"
  fi
fi

sec "明确版本"
version_issue=0
if grep -Eq 'deb\.nodesource\.com/setup_(lts|[0-9]+)\.x' "$CLEAN"; then
  warn "使用 NodeSource 滚动版本 setup_*.x，违反明确版本要求；项目自带 Node 时必须用自带版本"
  version_issue=1
fi
if grep -q 'NODE_OPTIONS=--openssl-legacy-provider' "$CLEAN"; then
  if compgen -G "$CONTEXT_ABS/package/node-v*.tar.gz" >/dev/null 2>&1; then
    warn "设置了 NODE_OPTIONS=--openssl-legacy-provider，但 package/ 里有自带 Node；应直接使用自带版本"
    version_issue=1
  else
    info "使用 NODE_OPTIONS=--openssl-legacy-provider（仅作为新版 Node 的兼容 workaround）"
  fi
fi
if compgen -G "$CONTEXT_ABS/package/node-v*.tar.gz" >/dev/null 2>&1; then
  if grep -q 'node-v.*\.tar\.gz' "$CLEAN"; then
    ok "使用 package/ 自带 Node 包"
  else
    warn "package/ 有自带 Node 包但 Dockerfile 未使用，确认是否误装了更新的 Node"
    version_issue=1
  fi
fi
if grep -Eq 'pip[0-9]*[[:space:]]+install[^#]*[[:space:]][A-Za-z0-9_.-]+[[:space:]]*$' "$CLEAN"; then
  info "存在未固定版本的 pip install，确认项目是否要求特定版本"
fi
(( version_issue == 0 )) && ok "未发现擅自升级的版本化工具"

sec "pipefail 与 head"
if grep -q 'pipefail' "$CLEAN" && grep -Eq '\|[[:space:]]*head([[:space:]]|$)' "$CLEAN"; then
  warn "启用了 pipefail 又使用 | head，可能随机 exit 141；改用 | sed -n '1p'"
else
  ok "未发现 pipefail + head 组合"
fi

sec "docker build --check"
if command -v docker >/dev/null 2>&1; then
  if docker info >/dev/null 2>&1; then
    logfile="$(mktemp)"
    if timeout 180 docker build --check -f "$DOCKERFILE_ABS" "$CONTEXT_ABS" >"$logfile" 2>&1; then
      ok "docker build --check 通过"
    else
      err "docker build --check 失败"
      tail -n 25 "$logfile" | sed 's/^/    /'
    fi
    rm -f "$logfile"
  else
    warn "无法访问 Docker daemon（权限或服务未启动），跳过 build --check"
  fi
else
  warn "未安装 docker，跳过 build --check"
fi

if command -v hadolint >/dev/null 2>&1; then
  if hadolint "$DOCKERFILE"; then
    ok "hadolint 通过"
  else
    warn "hadolint 报告问题"
  fi
fi

printf '\n'
if [[ $FAIL -eq 0 ]]; then
  if [[ $WARN -gt 0 ]]; then
    echo "检查通过，但有 $WARN 条警告，请人工确认。"
  else
    echo "检查通过，无警告。"
  fi
  exit 0
else
  echo "存在失败项，请修复后重试。"
  exit 1
fi
