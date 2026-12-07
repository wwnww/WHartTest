#!/usr/bin/env bash
# 机器 A：开发环境安装与 WHartTest 源码打包。
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
PYTHON_VERSION=${PYTHON_VERSION:-3.11}
NODE_MAJOR=${NODE_MAJOR:-22}
OUTPUT_DIR=${OUTPUT_DIR:-$REPO_ROOT/artifacts}
NPM_REGISTRY=${NPM_REGISTRY:-https://registry.npmjs.org}
PIP_INDEX_URL=${PIP_INDEX_URL:-https://mirrors.aliyun.com/pypi/simple}
UV_BIN=${UV_BIN:-}
STAMP_DIR=${STAMP_DIR:-$REPO_ROOT/.cache/deploy-stamps}

log() { printf '\n[A] %s\n' "$*"; }
die() { printf '\n[A][错误] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：bash deploy-scripts/machine-a.sh <dev|pkg>

  dev   安装 Python、Node.js、uv、项目依赖和 Playwright 浏览器
  pkg   构建 Vue 前端并打包全部项目源码，输出 artifacts/wharttest-deploy.tar.gz

可选环境变量：
  PYTHON_VERSION=3.11
  NODE_MAJOR=22
  NPM_REGISTRY=https://registry.npmmirror.com
  PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple
  OUTPUT_DIR=/path/to/output

示例：
  bash deploy-scripts/machine-a.sh dev
  NPM_REGISTRY=https://registry.npmmirror.com bash deploy-scripts/machine-a.sh pkg
EOF
}

if [[ $EUID -eq 0 ]]; then
  SUDO=()
else
  SUDO=(sudo)
fi

as_root() { "${SUDO[@]}" "$@"; }

check_ubuntu() {
  [[ -r /etc/os-release ]] || die "无法识别操作系统，仅支持 Ubuntu。"
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ ${ID:-} == ubuntu ]] || die "仅支持 Ubuntu，当前系统为 ${ID:-unknown}。"
  command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。"
}

install_python() {
  log "安装 Python $PYTHON_VERSION 与构建工具"
  as_root apt-get update
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    software-properties-common ca-certificates curl wget git rsync gnupg \
    build-essential pkg-config libpq-dev libgomp1 \
    antiword catdoc fonts-noto-cjk fonts-wqy-zenhei

  if ! apt-cache show "python$PYTHON_VERSION" >/dev/null 2>&1; then
    as_root add-apt-repository -y ppa:deadsnakes/ppa
    as_root apt-get update
  fi
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    "python$PYTHON_VERSION" "python$PYTHON_VERSION-venv" "python$PYTHON_VERSION-dev"
}

install_node() {
  local current_major=0
  if command -v node >/dev/null 2>&1; then
    current_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || printf '0')
  fi
  if (( current_major < NODE_MAJOR )); then
    log "安装 Node.js $NODE_MAJOR"
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | as_root bash -
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
  else
    log "Node.js 已满足要求：$(node --version)"
  fi
  npm config set registry "$NPM_REGISTRY"
}

install_uv() {
  if [[ -n $UV_BIN && -x $UV_BIN ]]; then
    return
  fi
  if command -v uv >/dev/null 2>&1; then
    UV_BIN=$(command -v uv)
  elif [[ -x $HOME/.local/bin/uv ]]; then
    UV_BIN=$HOME/.local/bin/uv
  else
    log "安装 uv"
    curl -LsSf https://astral.sh/uv/install.sh | sh
    UV_BIN=$HOME/.local/bin/uv
  fi
  [[ -x $UV_BIN ]] || die "uv 安装失败。"
}

stamp_write() {
  install -d "$STAMP_DIR"
  printf '%s\n' "$2" > "$1"
}

# 对依赖清单文件内容生成哈希；依赖变更时自动失效，避免重复安装/下载。
deps_hash() {
  local item
  for item in "$@"; do
    if [[ -f $item ]]; then
      printf 'file %s\n' "$item"
      sha256sum "$item"
    else
      printf 'spec %s\n' "$item"
    fi
  done | sha256sum | awk '{print $1}'
}

npm_ci() {
  local prefix=$1
  local name
  name=$(basename "$prefix")
  local stamp=$STAMP_DIR/${name}.npm
  local hash
  hash=$(sha256sum "$prefix/package-lock.json" | awk '{print $1}')
  if [[ -d $prefix/node_modules && -f $stamp && $(<"$stamp") == "$hash" ]]; then
    log "前端依赖未变化，跳过 $name 的 npm ci"
    return 0
  fi
  npm --prefix "$prefix" ci
  stamp_write "$stamp" "$hash"
}

install_global_npm() {
  local spec name
  local missing=()
  for spec in "$@"; do
    name=${spec%@*}
    if npm ls -g --depth=0 "$name@${spec##*@}" >/dev/null 2>&1; then
      log "全局 npm 包已安装：$spec"
    else
      missing+=("$spec")
    fi
  done
  (( ${#missing[@]} == 0 )) && return 0
  as_root npm install -g --registry="$NPM_REGISTRY" "${missing[@]}"
}

# Playwright 浏览器已安装时 install --dry-run 会给出带 INSTALLATION_COMPLETE 的目录。
playwright_browser_ready() {
  local bin=$1 browsers_path=$2
  local output locations location
  output=$(env PLAYWRIGHT_BROWSERS_PATH="$browsers_path" "$bin" install --dry-run chromium 2>/dev/null) \
    || return 1
  locations=$(printf '%s\n' "$output" | sed -n 's/^[[:space:]]*Install location:[[:space:]]*//p')
  [[ -n $locations ]] || return 1
  while IFS= read -r location; do
    [[ -n $location && -f $location/INSTALLATION_COMPLETE ]] || return 1
  done <<< "$locations"
  return 0
}

install_playwright_browser() {
  local bin=$1 browsers_path=$2 label=$3
  if playwright_browser_ready "$bin" "$browsers_path"; then
    log "$label Chromium 已安装，跳过"
    return 0
  fi
  log "安装 $label Chromium"
  env PLAYWRIGHT_BROWSERS_PATH="$browsers_path" "$bin" install chromium
}

# 系统依赖安装耗时较长，按 Playwright 版本打标，避免重复执行 apt。
install_playwright_system_deps() {
  local bin=$1 version stamp
  version=$("$bin" --version 2>/dev/null | awk '{print $NF}' || true)
  if [[ -n $version ]]; then
    stamp=$STAMP_DIR/playwright-deps-${version}.stamp
    if [[ -f $stamp ]]; then
      log "Playwright $version 系统依赖已安装，跳过"
      return 0
    fi
  fi
  as_root env PLAYWRIGHT_BROWSERS_PATH="$REPO_ROOT/.cache/ms-playwright" \
    "$bin" install-deps chromium
  [[ -z $version ]] || stamp_write "$stamp" "$version"
}

create_venv() {
  local directory=$1
  shift
  local name=${directory#"$REPO_ROOT"/}
  name=${name//\//_}
  local stamp=$STAMP_DIR/${name}.deps
  local hash
  hash=$(deps_hash "$@")
  if [[ -x $directory/bin/python && -f $stamp && $(<"$stamp") == "$hash" ]]; then
    log "依赖未变化，跳过 $name 的安装"
    return 0
  fi

  if [[ ! -x $directory/bin/python ]]; then
    "$UV_BIN" venv --python "$PYTHON_VERSION" "$directory"
  fi

  local uv_env=(UV_HTTP_TIMEOUT="${UV_HTTP_TIMEOUT:-120}")
  [[ -z $PIP_INDEX_URL ]] || uv_env+=(UV_INDEX_URL="$PIP_INDEX_URL")

  # 网络抖动（connection reset / 下载中断）较常见，失败后自动重试几次。
  local attempt
  for attempt in 1 2 3; do
    if env "${uv_env[@]}" "$UV_BIN" pip install --python "$directory/bin/python" "$@"; then
      stamp_write "$stamp" "$hash"
      return 0
    fi
    if (( attempt < 3 )); then
      log "依赖安装失败（第 $attempt 次），5 秒后重试。若持续失败可设置 PIP_INDEX_URL 使用国内镜像"
      sleep 5
    fi
  done
  die "依赖安装失败（多为网络下载中断）。可先执行 uv cache clean 清理缓存后重试；或使用国内镜像：PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple bash deploy-scripts/machine-a.sh dev"
}

install_project_dependencies() {
  log "安装后端与 skill-runner 开发依赖"
  create_venv "$REPO_ROOT/.venv" \
    -r "$REPO_ROOT/WHartTest_Django/requirements.txt" \
    -r "$REPO_ROOT/WHartTest_Django/skill_runner/requirements.txt"

  log "安装 Actuator 独立环境"
  create_venv "$REPO_ROOT/WHartTest_Actuator/.venv" \
    -r "$REPO_ROOT/WHartTest_Actuator/requirements.txt"

  log "安装 MCP 独立环境"
  create_venv "$REPO_ROOT/WHartTest_MCP/.venv" \
    -r "$REPO_ROOT/WHartTest_MCP/requirements.txt"

  log "安装前端依赖"
  npm_ci "$REPO_ROOT/WHartTest_Vue"

  log "安装 Playwright 系统依赖及 Chromium"
  install_playwright_system_deps "$REPO_ROOT/.venv/bin/playwright"
  install_playwright_browser "$REPO_ROOT/.venv/bin/playwright" \
    "$REPO_ROOT/.cache/ms-playwright" "Python(backend)"
  install_playwright_browser "$REPO_ROOT/WHartTest_Actuator/.venv/bin/playwright" \
    "$REPO_ROOT/WHartTest_Actuator/.cache/ms-playwright" "Actuator"

  log "安装 browser-use 与 playwright-cli"
  create_venv "$REPO_ROOT/.browser-use-venv" "browser-use>=0.13.6"
  install_global_npm "@playwright/cli@0.1.20" "playwright@1.64.0-alpha-2026-09-14"
  local npm_playwright
  npm_playwright=$(command -v playwright) || die "未找到 npm 版 playwright。"
  install_playwright_browser "$npm_playwright" \
    "$REPO_ROOT/.cache/ms-playwright" "npm playwright"
}

install_dev() {
  check_ubuntu
  install_python
  install_node
  install_uv
  install_project_dependencies
  log "开发环境安装完成。后端虚拟环境：$REPO_ROOT/.venv"
}

package_source() {
  command -v "python$PYTHON_VERSION" >/dev/null 2>&1 || die "请先执行：$0 dev"
  command -v npm >/dev/null 2>&1 || die "请先执行：$0 dev"
  [[ -f $REPO_ROOT/WHartTest_Vue/package-lock.json ]] || die "缺少前端 package-lock.json。"

  log "安装前端依赖并构建生产产物"
  npm_ci "$REPO_ROOT/WHartTest_Vue"
  npm --prefix "$REPO_ROOT/WHartTest_Vue" run build
  [[ -f $REPO_ROOT/WHartTest_Vue/dist/index.html ]] || die "前端构建失败，缺少 dist/index.html。"

  log "执行 Python 语法编译检查"
  "python$PYTHON_VERSION" -m compileall -q \
    "$REPO_ROOT/WHartTest_Django" \
    "$REPO_ROOT/WHartTest_Actuator" \
    "$REPO_ROOT/WHartTest_MCP"

  mkdir -p "$OUTPUT_DIR"
  local archive=$OUTPUT_DIR/wharttest-deploy.tar.gz
  local temporary=$OUTPUT_DIR/.wharttest-deploy.tar.gz.tmp
  rm -f "$temporary"

  log "打包源码（排除 .env、虚拟环境、依赖缓存和运行数据）"
  local staging
  staging=$(mktemp -d)
  trap 'rm -rf "$staging"' RETURN
  rsync -a \
    --exclude='.git' --exclude='artifacts' --exclude='data' \
    --exclude='.env' --exclude='.venv' --exclude='.browser-use-venv' \
    --exclude='node_modules' --exclude='__pycache__' --exclude='*.pyc' \
    --exclude='.cache' --exclude='.pytest_cache' \
    --exclude='WHartTest_Actuator/dist' --exclude='WHartTest_Actuator/data' \
    --exclude='WHartTest_Django/media' --exclude='WHartTest_Django/staticfiles' \
    "$REPO_ROOT/" "$staging/"
  [[ -f $staging/WHartTest_Vue/dist/index.html ]] || die "源码包未包含前端 dist。"
  tar -czf "$temporary" -C "$staging" .
  rm -rf "$staging"
  trap - RETURN
  mv "$temporary" "$archive"
  (cd "$OUTPUT_DIR" && sha256sum wharttest-deploy.tar.gz > wharttest-deploy.tar.gz.sha256)

  log "打包完成"
  printf '源码包：%s\n校验文件：%s.sha256\n' "$archive" "$archive"
  printf '请将源码包和 deploy-scripts/machine-b.sh 复制到机器 B。\n'
}

case ${1:-} in
  dev) install_dev ;;
  pkg) package_source ;;
  -h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
