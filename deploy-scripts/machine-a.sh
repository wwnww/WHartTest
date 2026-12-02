#!/usr/bin/env bash
# 机器 A：开发环境安装与 WHartTest 源码打包。
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
PYTHON_VERSION=${PYTHON_VERSION:-3.11}
NODE_MAJOR=${NODE_MAJOR:-22}
OUTPUT_DIR=${OUTPUT_DIR:-$REPO_ROOT/artifacts}
NPM_REGISTRY=${NPM_REGISTRY:-https://registry.npmjs.org}
UV_BIN=${UV_BIN:-}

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

create_venv() {
  local directory=$1
  shift
  if [[ ! -x $directory/bin/python ]]; then
    "$UV_BIN" venv --python "$PYTHON_VERSION" "$directory"
  fi
  "$UV_BIN" pip install --python "$directory/bin/python" "$@"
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
  npm --prefix "$REPO_ROOT/WHartTest_Vue" ci

  log "安装 Playwright 系统依赖及 Chromium"
  as_root env PLAYWRIGHT_BROWSERS_PATH="$REPO_ROOT/.cache/ms-playwright" \
    "$REPO_ROOT/.venv/bin/playwright" install-deps chromium
  env PLAYWRIGHT_BROWSERS_PATH="$REPO_ROOT/.cache/ms-playwright" \
    "$REPO_ROOT/.venv/bin/playwright" install chromium
  env PLAYWRIGHT_BROWSERS_PATH="$REPO_ROOT/WHartTest_Actuator/.cache/ms-playwright" \
    "$REPO_ROOT/WHartTest_Actuator/.venv/bin/playwright" install chromium

  log "安装 browser-use 与 playwright-cli"
  create_venv "$REPO_ROOT/.browser-use-venv" "browser-use>=0.13.6"
  as_root npm install -g --registry="$NPM_REGISTRY" \
    "@playwright/cli@0.1.20" "playwright@1.64.0-alpha-2026-09-14"
  local npm_playwright
  npm_playwright=$(command -v playwright) || die "未找到 npm 版 playwright。"
  env PLAYWRIGHT_BROWSERS_PATH="$REPO_ROOT/.cache/ms-playwright" \
    "$npm_playwright" install chromium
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
  npm --prefix "$REPO_ROOT/WHartTest_Vue" ci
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
