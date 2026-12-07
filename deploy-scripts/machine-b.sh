#!/usr/bin/env bash
# 机器 B：WHartTest 中间件、主程序及可选组件安装脚本。
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONFIG_FILE=${WHARTTEST_CONFIG:-/etc/wharttest/wharttest.env}
PYTHON_VERSION=${PYTHON_VERSION:-3.11}
NODE_MAJOR=${NODE_MAJOR:-22}

log() { printf '\n[B] %s\n' "$*"; }
die() { printf '\n[B][错误] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：sudo bash machine-b.sh <选项>

  db            安装 PostgreSQL 17，并创建 WHartTest 数据库和用户
  redis         安装 Redis，启用 AOF 和访问密码
  nginx         安装 Nginx
  pub           安装 WHartTest 前后端、Qdrant、skill-runner，并启动主服务
  actuator      安装并启动 2 个 WHartTest_Actuator 实例（无头模式）
  skill-runner  独立安装并启动 skill-runner
  mcp           安装并启动 WHartTest_tools(8006) 和 ms_mcp_api(8007)
  docx-editor   安装并启动外部 docx-editor 项目

源码包默认查找顺序：
  1. 脚本位于 WHartTest/deploy-scripts/ 时，直接使用上级源码目录
  2. PACKAGE_FILE 指定的 tar.gz
  3. 与 machine-b.sh 同目录的 wharttest-deploy.tar.gz

常用环境变量：
  WHARTTEST_CONFIG=/etc/wharttest/wharttest.env
  PACKAGE_FILE=/tmp/wharttest-deploy.tar.gz
  SOURCE_DIR=/path/to/WHartTest
  PUBLIC_HOST=服务器IP或域名
  PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple
  NPM_REGISTRY=https://registry.npmmirror.com
  QDRANT_VERSION=v1.x.x                  可选，固定 Qdrant 版本
  QDRANT_DOWNLOAD_URL=https://...        可选，自定义完整下载地址
  QDRANT_PACKAGE=/path/qdrant.tar.gz     可选，使用预下载的安装包
  DOCX_EDITOR_REPO_URL=https://example.com/docx-editor.git
  DOCX_EDITOR_SOURCE_DIR=/path/to/docx-editor

建议执行顺序：
  sudo bash machine-b.sh db
  sudo bash machine-b.sh redis
  sudo bash machine-b.sh nginx
  sudo bash machine-b.sh pub

所有密码和密钥保存在 /etc/wharttest/wharttest.env，首次运行自动生成。
docx-editor 不在 WHartTest 仓库中，执行该选项前必须指定其 Git 仓库或源码目录。
EOF
}

if [[ ${1:-} == -h || ${1:-} == --help || ${1:-} == help ]]; then
  usage
  exit 0
fi

[[ $EUID -eq 0 ]] || die "机器 B 的安装操作需要 root，请使用 sudo 执行。"
command -v apt-get >/dev/null 2>&1 || die "仅支持使用 apt-get 的 Ubuntu。"
[[ -r /etc/os-release ]] || die "无法识别操作系统。"
# shellcheck disable=SC1091
source /etc/os-release
[[ ${ID:-} == ubuntu ]] || die "仅支持 Ubuntu，当前系统为 ${ID:-unknown}。"
export DEBIAN_FRONTEND=noninteractive

random_secret() {
  local bytes=${1:-32}
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$bytes"
  else
    od -An -N"$bytes" -tx1 /dev/urandom | tr -d ' \n'
  fi
}

set_config_default() {
  local key=$1 value=$2
  grep -qE "^${key}=" "$CONFIG_FILE" || printf '%s=%s\n' "$key" "$value" >> "$CONFIG_FILE"
}

ensure_config() {
  install -d -m 700 "$(dirname "$CONFIG_FILE")"
  if [[ ! -f $CONFIG_FILE ]]; then
    install -m 600 /dev/null "$CONFIG_FILE"
    printf '# WHartTest 部署配置；请按需修改，修改后重启相关服务。\n' > "$CONFIG_FILE"
  fi

  local detected_host redis_url
  detected_host=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9a-fA-F.:]+$' | head -n 1 || true)
  detected_host=${detected_host:-127.0.0.1}

  set_config_default APP_HOME "${APP_HOME:-/opt/wharttest}"
  set_config_default APP_USER "${APP_USER:-wharttest}"
  set_config_default PUBLIC_HOST "${PUBLIC_HOST:-$detected_host}"
  set_config_default PYTHON_VERSION "$PYTHON_VERSION"
  set_config_default NODE_MAJOR "$NODE_MAJOR"
  set_config_default PIP_INDEX_URL "${PIP_INDEX_URL:-https://pypi.tuna.tsinghua.edu.cn/simple}"
  set_config_default NPM_REGISTRY "${NPM_REGISTRY:-https://registry.npmjs.org}"
  set_config_default BACKEND_WORKERS "${BACKEND_WORKERS:-1}"
  set_config_default POSTGRES_HOST "${POSTGRES_HOST:-127.0.0.1}"
  set_config_default POSTGRES_PORT "${POSTGRES_PORT:-5432}"
  set_config_default POSTGRES_DB "${POSTGRES_DB:-wharttest}"
  set_config_default POSTGRES_USER "${POSTGRES_USER:-wharttest}"
  set_config_default POSTGRES_PASSWORD "${POSTGRES_PASSWORD:-wharttest}"
  set_config_default REDIS_HOST "${REDIS_HOST:-127.0.0.1}"
  set_config_default REDIS_PORT "${REDIS_PORT:-6379}"
  set_config_default REDIS_PASSWORD "${REDIS_PASSWORD:-$(random_secret 24)}"
  set_config_default DJANGO_SECRET_KEY "${DJANGO_SECRET_KEY:-$(random_secret 32)}"
  set_config_default DJANGO_ADMIN_USERNAME "${DJANGO_ADMIN_USERNAME:-admin}"
  set_config_default DJANGO_ADMIN_EMAIL "${DJANGO_ADMIN_EMAIL:-admin@example.com}"
  set_config_default DJANGO_ADMIN_PASSWORD "${DJANGO_ADMIN_PASSWORD:-admin123}"
  set_config_default WHARTTEST_API_KEY "${WHARTTEST_API_KEY:-$(random_secret 24)}"
  set_config_default UI_WS_ACTUATOR_TOKEN "${UI_WS_ACTUATOR_TOKEN:-$(random_secret 32)}"
  set_config_default SKILL_RUNNER_TOKEN "${SKILL_RUNNER_TOKEN:-$(random_secret 32)}"
  set_config_default MCP_SHARED_TOKEN "${MCP_SHARED_TOKEN:-$(random_secret 32)}"
  set_config_default DOCX_EDITOR_SERVICE_KEY "${DOCX_EDITOR_SERVICE_KEY:-$(random_secret 24)}"

  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  redis_url="redis://127.0.0.1:${REDIS_PORT}/0"
  [[ -z $REDIS_PASSWORD ]] || redis_url="redis://:${REDIS_PASSWORD}@127.0.0.1:${REDIS_PORT}/0"
  [[ $REDIS_HOST == 127.0.0.1 || $REDIS_HOST == localhost ]] || \
    redis_url=${redis_url/127.0.0.1/$REDIS_HOST}

  set_config_default DATABASE_TYPE postgres
  set_config_default DJANGO_DEBUG False
  set_config_default DJANGO_ALLOWED_HOSTS "${PUBLIC_HOST},127.0.0.1,localhost"
  set_config_default DJANGO_CORS_ALLOWED_ORIGINS "http://${PUBLIC_HOST}"
  set_config_default DJANGO_CSRF_TRUSTED_ORIGINS "http://${PUBLIC_HOST}"
  set_config_default USER_AGENT WHartTest/2.6.0-ce
  set_config_default DJANGO_BASE_URL http://127.0.0.1:8000
  set_config_default MEDIA_ROOT "${APP_HOME}/data/media"
  set_config_default DATA_DIR "${APP_HOME}/data"
  set_config_default LANGGRAPH_CHECKPOINT_SQLITE_PATH "${APP_HOME}/data/chat_history.sqlite"
  set_config_default CELERY_BROKER_URL "$redis_url"
  set_config_default CELERY_RESULT_BACKEND "$redis_url"
  set_config_default QDRANT_URL http://127.0.0.1:6333
  set_config_default PLAYWRIGHT_BROWSERS_PATH "${APP_HOME}/data/ms-playwright"
  set_config_default SKILL_EXEC_MODE runner
  set_config_default SKILL_RUNNER_URL http://127.0.0.1:8923
  set_config_default SKILL_EXEC_TIMEOUT_SECONDS 120
  set_config_default SKILL_RUNNER_MAX_CONCURRENT_JOBS 4
  set_config_default WHARTTEST_RUNNER_BACKEND_URL http://127.0.0.1:8000
  set_config_default WHARTTEST_BACKEND_URL http://127.0.0.1:8000
  set_config_default WHARTTEST_ACTUATOR_MEDIA_ROOT "${APP_HOME}/data/media"
  set_config_default DOCX_EDITOR_BASE_URL http://127.0.0.1:8910
  set_config_default DOCX_EDITOR_PUBLIC_BASE_URL "http://${PUBLIC_HOST}/docx-editor"
  set_config_default HF_ENDPOINT https://huggingface.co
  set_config_default LLM_BROWSER_AUTO_CHROME 1
}

load_config() {
  ensure_config
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  set +a
}

ensure_app_user() {
  if ! id "$APP_USER" >/dev/null 2>&1; then
    if [[ -d $APP_HOME ]]; then
      useradd --system --home-dir "$APP_HOME" --shell /usr/sbin/nologin "$APP_USER"
    else
      useradd --system --create-home --home-dir "$APP_HOME" --shell /usr/sbin/nologin "$APP_USER"
    fi
  fi
  install -d -o "$APP_USER" -g "$APP_USER" -m 755 \
    "$APP_HOME" "$APP_HOME/data" "$APP_HOME/data/media" \
    "$APP_HOME/data/media/skill_runtime" "$APP_HOME/data/ms-playwright"
  chown root:"$APP_USER" "$CONFIG_FILE"
  chmod 640 "$CONFIG_FILE"
}

run_app() {
  runuser -u "$APP_USER" -- env HOME="$APP_HOME" "$@"
}

install_base_tools() {
  apt-get update
  apt-get install -y ca-certificates curl git rsync tar gzip openssl coreutils
}

install_python() {
  local packages=(software-properties-common ca-certificates curl wget git rsync gnupg \
    build-essential pkg-config libpq-dev libgomp1 postgresql-client redis-tools \
    antiword catdoc fonts-noto-cjk fonts-wqy-zenhei openssl \
    "python$PYTHON_VERSION" "python$PYTHON_VERSION-venv" "python$PYTHON_VERSION-dev")
  local pkg missing=0
  for pkg in "${packages[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      missing=1
      break
    fi
  done
  if (( missing == 0 )); then
    log "Python $PYTHON_VERSION 和系统依赖已安装，跳过"
    return
  fi

  log "安装 Python $PYTHON_VERSION 和系统依赖"
  apt-get update
  apt-get install -y software-properties-common ca-certificates curl wget git rsync gnupg \
    build-essential pkg-config libpq-dev libgomp1 postgresql-client redis-tools \
    antiword catdoc fonts-noto-cjk fonts-wqy-zenhei openssl
  if ! apt-cache show "python$PYTHON_VERSION" >/dev/null 2>&1; then
    add-apt-repository -y ppa:deadsnakes/ppa
    apt-get update
  fi
  apt-get install -y "python$PYTHON_VERSION" "python$PYTHON_VERSION-venv" "python$PYTHON_VERSION-dev"
}

install_node() {
  local current_major=0
  if command -v node >/dev/null 2>&1; then
    current_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || printf '0')
  fi
  if (( current_major < NODE_MAJOR )); then
    log "安装 Node.js $NODE_MAJOR"
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
    apt-get install -y nodejs
  fi
  npm config set registry "$NPM_REGISTRY"
}

resolve_source() {
  RESOLVED_SOURCE=""
  SOURCE_TEMP_DIR=""
  if [[ -n ${SOURCE_DIR:-} ]]; then
    [[ -f $SOURCE_DIR/WHartTest_Django/manage.py ]] || die "SOURCE_DIR 不是 WHartTest 源码根目录。"
    RESOLVED_SOURCE=${SOURCE_DIR%/}
    return
  fi
  if [[ -f $SCRIPT_DIR/../WHartTest_Django/manage.py ]]; then
    RESOLVED_SOURCE=$(cd "$SCRIPT_DIR/.." && pwd)
    return
  fi

  local package=${PACKAGE_FILE:-$SCRIPT_DIR/wharttest-deploy.tar.gz}
  [[ -f $package ]] || die "未找到源码包。请设置 PACKAGE_FILE，或将 wharttest-deploy.tar.gz 放到脚本同目录。"
  if [[ -f $package.sha256 ]]; then
    (cd "$(dirname "$package")" && sha256sum -c "$(basename "$package").sha256")
  fi
  SOURCE_TEMP_DIR=$(mktemp -d)
  tar -xzf "$package" -C "$SOURCE_TEMP_DIR"
  [[ -f $SOURCE_TEMP_DIR/WHartTest_Django/manage.py ]] || die "源码包结构不正确，缺少 WHartTest_Django/manage.py。"
  RESOLVED_SOURCE=$SOURCE_TEMP_DIR
}

prepare_source() {
  install_base_tools
  ensure_app_user
  resolve_source
  local source=$RESOLVED_SOURCE
  if [[ -n $SOURCE_TEMP_DIR ]]; then
    trap 'rm -rf "$SOURCE_TEMP_DIR"' RETURN
  fi
  log "同步项目源码到 $APP_HOME"
  rsync -a \
    --exclude='.git' --exclude='artifacts' --exclude='data' \
    --exclude='.env' --exclude='.venv' --exclude='.browser-use-venv' \
    --exclude='node_modules' --exclude='__pycache__' --exclude='*.pyc' \
    --exclude='.cache' --exclude='.pytest_cache' --exclude='WHartTest_Actuator/dist' \
    --exclude='WHartTest_Actuator/data' --exclude='WHartTest_Django/media' \
    --exclude='WHartTest_Django/staticfiles' \
    "$source/" "$APP_HOME/"
  chown -R "$APP_USER:$APP_USER" "$APP_HOME"
  ln -sfn "$CONFIG_FILE" "$APP_HOME/WHartTest_Django/.env"
  chown -h "$APP_USER:$APP_USER" "$APP_HOME/WHartTest_Django/.env"
  if [[ -n $SOURCE_TEMP_DIR ]]; then
    rm -rf "$SOURCE_TEMP_DIR"
    SOURCE_TEMP_DIR=""
    trap - RETURN
  fi
}

deps_hash() {
  local item
  {
    printf '%s\n' "$@"
    for item in "$@"; do
      [[ -f $item ]] || continue
      sha256sum "$item"
    done
  } | sha256sum | awk '{print $1}'
}

create_venv() {
  local directory=$1
  shift
  local created=0
  if [[ ! -x $directory/bin/python ]]; then
    run_app "python$PYTHON_VERSION" -m venv "$directory"
    created=1
  fi

  # 源码更新时若依赖清单未变化则跳过安装，避免每次 pub 重复安装依赖。
  local stamp=$directory/.deps-stamp hash
  hash=$(deps_hash "$@")
  if (( created == 0 )) && [[ -f $stamp ]] && [[ $(<"$stamp") == "$hash" ]]; then
    log "依赖清单未变化，跳过 $directory 的依赖安装"
    return
  fi

  local pip_opts=(--retries 20 --timeout 120)
  # pip/wheel 升级是可选的：镜像返回的包损坏（哈希不匹配）或网络中断时，
  # 继续使用虚拟环境自带的 pip 安装依赖，避免整个部署被升级步骤阻断。
  if ! run_app env PIP_INDEX_URL="$PIP_INDEX_URL" "$directory/bin/pip" install \
    "${pip_opts[@]}" --no-cache-dir --upgrade pip wheel; then
    log "警告：pip/wheel 升级失败（镜像包哈希不匹配或下载中断），继续使用虚拟环境自带版本"
  fi

  # 网络抖动时 pip 内部的单请求重试可能仍会整条命令失败，这里再整体重试。
  local attempt
  for attempt in 1 2 3; do
    if run_app env PIP_INDEX_URL="$PIP_INDEX_URL" "$directory/bin/pip" install \
      "${pip_opts[@]}" "$@"; then
      printf '%s\n' "$hash" > "$stamp"
      chown "$APP_USER:$APP_USER" "$stamp"
      return 0
    fi
    if (( attempt < 3 )); then
      log "Python 依赖安装失败（第 $attempt 次，多为下载中断），10 秒后重试"
      sleep 10
    fi
  done
  die "Python 依赖安装失败（多为网络下载中断）。请检查 $CONFIG_FILE 中的 PIP_INDEX_URL 或代理设置后重试，例如：PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple"
}

# 按 `playwright install --dry-run` 给出的安装路径判断浏览器是否已就绪。
# 只有该 playwright 版本要求的所有目录都存在时才跳过，避免不同版本共用
# 同名安装包（chrome-linux64.zip 等）时被误判。
playwright_browser_ready() {
  local executable=$1 locations directory
  locations=$(PLAYWRIGHT_BROWSERS_PATH="$PLAYWRIGHT_BROWSERS_PATH" \
    "$executable" install --dry-run chromium 2>/dev/null \
    | sed -n 's/.*Install location:[[:space:]]*//p' \
    | sed 's/[[:space:]]*$//')
  [[ -n $locations ]] || return 1
  while IFS= read -r directory; do
    [[ -n $directory && -d $directory ]] || return 1
  done <<< "$locations"
}

install_playwright_browser() {
  local executable=$1 label=$2
  if playwright_browser_ready "$executable"; then
    log "Playwright Chromium 已安装，跳过重复下载（$label）"
    return
  fi
  log "安装 Playwright Chromium（$label）"
  run_app env PLAYWRIGHT_BROWSERS_PATH="$PLAYWRIGHT_BROWSERS_PATH" \
    "$executable" install chromium
}

install_playwright_chromium() {
  local venv_dir=$1
  local playwright=$venv_dir/bin/playwright
  local stamp=$venv_dir/.playwright-deps-stamp version

  version=$("$playwright" --version 2>/dev/null || true)
  if [[ -n $version ]] && [[ -f $stamp ]] && [[ $(<"$stamp") == "$version" ]]; then
    log "Playwright 系统依赖已安装，跳过"
  else
    env PLAYWRIGHT_BROWSERS_PATH="$PLAYWRIGHT_BROWSERS_PATH" \
      "$playwright" install-deps chromium
    printf '%s\n' "$version" > "$stamp"
    chown "$APP_USER:$APP_USER" "$stamp"
  fi
  install_playwright_browser "$playwright" "$venv_dir"
}

install_backend_runtime() {
  install_python
  install_node
  log "安装后端与 skill-runner Python 依赖（依赖较多，请耐心等待）"
  create_venv "$APP_HOME/venv" \
    -r "$APP_HOME/WHartTest_Django/requirements.txt" \
    -r "$APP_HOME/WHartTest_Django/skill_runner/requirements.txt"

  log "安装 browser-use 独立环境"
  create_venv "$APP_HOME/browser-use-venv" 'browser-use>=0.13.6'

  log "安装 Playwright 系统依赖、Chromium 和 playwright-cli"
  install_playwright_chromium "$APP_HOME/venv"
  if ! npm ls -g --depth=0 '@playwright/cli@0.1.20' 'playwright@1.64.0-alpha-2026-09-14' >/dev/null 2>&1; then
    npm install -g --registry="$NPM_REGISTRY" \
      '@playwright/cli@0.1.20' 'playwright@1.64.0-alpha-2026-09-14'
  fi
  local npm_playwright
  npm_playwright=$(command -v playwright) || die "未找到 npm 版 playwright。"
  install_playwright_browser "$npm_playwright" "npm playwright"
  playwright-cli --version
  chmod -R a+rX "$PLAYWRIGHT_BROWSERS_PATH"
}

install_postgresql() {
  load_config
  [[ $POSTGRES_DB =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "POSTGRES_DB 只能包含字母、数字和下划线。"
  [[ $POSTGRES_USER =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "POSTGRES_USER 只能包含字母、数字和下划线。"

  log "配置 PostgreSQL 官方 PGDG 源并安装 PostgreSQL 17"
  apt-get update
  apt-get install -y ca-certificates curl gnupg lsb-release
  install -d -m 755 /usr/share/postgresql-common/pgdg
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    | gpg --yes --dearmor -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
  printf 'deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' \
    "$VERSION_CODENAME" > /etc/apt/sources.list.d/pgdg.list
  apt-get update
  apt-get install -y postgresql-17
  install -d -m 755 /etc/postgresql/17/main/conf.d
  cat > /etc/postgresql/17/main/conf.d/wharttest.conf <<'EOF'
listen_addresses = '127.0.0.1'
max_connections = 500
EOF
  systemctl enable --now postgresql
  systemctl restart postgresql

  log "创建或更新数据库角色与数据库"
  runuser -u postgres -- psql --set=ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${POSTGRES_USER}') THEN
    CREATE ROLE "${POSTGRES_USER}" LOGIN PASSWORD '${POSTGRES_PASSWORD}';
  ELSE
    ALTER ROLE "${POSTGRES_USER}" WITH LOGIN PASSWORD '${POSTGRES_PASSWORD}';
  END IF;
END
\$\$;
SQL
  if ! runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='${POSTGRES_DB}'" | grep -q 1; then
    runuser -u postgres -- createdb --owner="$POSTGRES_USER" "$POSTGRES_DB"
  fi
  runuser -u postgres -- psql --set=ON_ERROR_STOP=1 -d "$POSTGRES_DB" \
    -c "GRANT ALL PRIVILEGES ON DATABASE \"${POSTGRES_DB}\" TO \"${POSTGRES_USER}\";"
  pg_isready -h 127.0.0.1 -p "$POSTGRES_PORT"
  PGPASSWORD=$POSTGRES_PASSWORD psql -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" \
    -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c 'SELECT version();' >/dev/null
  log "PostgreSQL 17 安装完成，数据库：$POSTGRES_DB"
}

install_redis() {
  load_config
  log "安装 Redis"
  apt-get update
  apt-get install -y redis-server
  cat > /etc/redis/wharttest.conf <<EOF
bind 127.0.0.1 ::1
protected-mode yes
port ${REDIS_PORT}
appendonly yes
EOF
  if [[ -n $REDIS_PASSWORD ]]; then
    printf 'requirepass %s\n' "$REDIS_PASSWORD" >> /etc/redis/wharttest.conf
  fi
  chown root:redis /etc/redis/wharttest.conf
  chmod 640 /etc/redis/wharttest.conf
  grep -qE '^include /etc/redis/wharttest\.conf$' /etc/redis/redis.conf || \
    printf '\ninclude /etc/redis/wharttest.conf\n' >> /etc/redis/redis.conf
  systemctl enable redis-server
  systemctl restart redis-server
  if [[ -n $REDIS_PASSWORD ]]; then
    redis-cli --no-auth-warning -a "$REDIS_PASSWORD" -p "$REDIS_PORT" ping | grep -q PONG
  else
    redis-cli -p "$REDIS_PORT" ping | grep -q PONG
  fi
  log "Redis 安装完成，监听 127.0.0.1:$REDIS_PORT"
}

install_qdrant() {
  log "安装 Qdrant"
  if ! id qdrant >/dev/null 2>&1; then
    useradd --system --home-dir /var/lib/qdrant --shell /usr/sbin/nologin qdrant
  fi
  install -d -o qdrant -g qdrant -m 750 /var/lib/qdrant /var/lib/qdrant/storage
  local qdrant_ready=0
  if [[ -x /usr/local/bin/qdrant ]] && /usr/local/bin/qdrant --version >/dev/null 2>&1; then
    qdrant_ready=1
  fi
  # 显式指定版本或安装包时允许替换已有二进制；无法执行的旧二进制会自动重装。
  if [[ $qdrant_ready -eq 0 || -n ${QDRANT_PACKAGE:-} || -n ${QDRANT_DOWNLOAD_URL:-} || -n ${QDRANT_VERSION:-} ]]; then
    local arch asset url temporary version
    arch=$(uname -m)
    case $arch in
      x86_64) asset=qdrant-x86_64-unknown-linux-gnu.tar.gz ;;
      aarch64|arm64) asset=qdrant-aarch64-unknown-linux-gnu.tar.gz ;;
      *) die "Qdrant 不支持当前架构：$arch" ;;
    esac
    temporary=$(mktemp -d)
    if [[ -n ${QDRANT_PACKAGE:-} ]]; then
      [[ -f $QDRANT_PACKAGE ]] || die "QDRANT_PACKAGE 文件不存在：$QDRANT_PACKAGE"
      log "使用本地 Qdrant 安装包：$QDRANT_PACKAGE"
      cp "$QDRANT_PACKAGE" "$temporary/qdrant.tar.gz"
    else
      if [[ -n ${QDRANT_DOWNLOAD_URL:-} ]]; then
        url=$QDRANT_DOWNLOAD_URL
      else
        # latest 可能使用较新的 GitHub Runner 构建，导致旧 Ubuntu 的 GLIBC 不兼容。
        # 与项目 qdrant-client==1.11.3 对齐；1.11.3 最高要求 GLIBC 2.34。
        version=${QDRANT_VERSION:-v1.11.3}
        url="https://github.com/qdrant/qdrant/releases/download/${version}/${asset}"
      fi
      log "下载 Qdrant：$url"
      if ! curl -fL --retry 5 --retry-all-errors --retry-delay 3 \
        --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
        "$url" -o "$temporary/qdrant.tar.gz"; then
        rm -rf "$temporary"
        die "Qdrant 下载失败。可在其它机器下载 v1.11.3 后设置 QDRANT_PACKAGE=/路径/${asset}，或设置 QDRANT_DOWNLOAD_URL/HTTPS_PROXY 后重试。"
      fi
    fi
    if ! tar -xzf "$temporary/qdrant.tar.gz" -C "$temporary"; then
      rm -rf "$temporary"
      die "Qdrant 安装包解压失败，请确认下载的是 ${asset}。"
    fi
    [[ -f $temporary/qdrant ]] || { rm -rf "$temporary"; die "安装包中未找到 qdrant 可执行文件。"; }
    if ! "$temporary/qdrant" --version; then
      rm -rf "$temporary"
      die "Qdrant 二进制与当前系统库不兼容。请使用 v1.11.3 安装包，不要下载 latest。"
    fi
    install -m 755 "$temporary/qdrant" /usr/local/bin/qdrant
    rm -rf "$temporary"
  fi
  /usr/local/bin/qdrant --version
  cat > /etc/systemd/system/wharttest-qdrant.service <<'EOF'
[Unit]
Description=WHartTest Qdrant vector database
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=qdrant
Group=qdrant
WorkingDirectory=/var/lib/qdrant
Environment=QDRANT__SERVICE__HOST=127.0.0.1
Environment=QDRANT__SERVICE__HTTP_PORT=6333
Environment=QDRANT__STORAGE__STORAGE_PATH=/var/lib/qdrant/storage
ExecStart=/usr/local/bin/qdrant
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now wharttest-qdrant
  systemctl restart wharttest-qdrant
  curl -fsS --retry 20 --retry-delay 2 --retry-connrefused http://127.0.0.1:6333/healthz >/dev/null
}

configure_nginx() {
  log "写入 Nginx 站点配置"
  cat > /etc/nginx/sites-available/wharttest <<EOF
server {
    listen 80 default_server;
    server_name ${PUBLIC_HOST} _;
    root ${APP_HOME}/WHartTest_Vue/dist;
    index index.html;
    client_max_body_size 500m;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css text/xml text/javascript application/x-javascript application/xml+rss application/javascript application/json;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 600s;
        proxy_http_version 1.1;
        proxy_set_header Connection '';
    }

    location /ws/ {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 86400;
    }

    location ^~ /media/ {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
EOF
  if [[ -f /etc/systemd/system/wharttest-docx-editor.service ]]; then
    cat >> /etc/nginx/sites-available/wharttest <<'EOF'

    location = /docx-editor {
        return 301 /docx-editor/;
    }
    location /docx-editor/ {
        proxy_pass http://127.0.0.1:8910/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 600s;
    }
EOF
  fi
  printf '}\n' >> /etc/nginx/sites-available/wharttest
  ln -sfn /etc/nginx/sites-available/wharttest /etc/nginx/sites-enabled/wharttest
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl enable nginx
  systemctl reload nginx
}

install_nginx() {
  load_config
  log "安装 Nginx"
  apt-get update
  apt-get install -y nginx curl
  systemctl enable --now nginx
  if [[ -f $APP_HOME/WHartTest_Vue/dist/index.html ]]; then
    configure_nginx
  else
    log "Nginx 已安装；pub 部署前端后会自动配置站点。"
  fi
}

write_main_services() {
  local path="${APP_HOME}/venv/bin:${APP_HOME}/browser-use-venv/bin:/usr/local/bin:/usr/bin:/bin"

  cat > /etc/systemd/system/wharttest-backend.service <<EOF
[Unit]
Description=WHartTest Django backend
After=network-online.target postgresql.service redis-server.service wharttest-qdrant.service wharttest-skill-runner.service
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_Django
EnvironmentFile=${CONFIG_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=PATH=${path}
ExecStart=${APP_HOME}/venv/bin/uvicorn wharttest_django.asgi:application --host 127.0.0.1 --port 8000 --workers ${BACKEND_WORKERS}
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

  cat > /etc/systemd/system/wharttest-celery-worker.service <<EOF
[Unit]
Description=WHartTest Celery worker
After=network-online.target redis-server.service wharttest-backend.service
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_Django
EnvironmentFile=${CONFIG_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=PATH=${path}
ExecStart=${APP_HOME}/venv/bin/celery -A wharttest_django worker -l info --concurrency=4 -Q celery,task_center
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

  cat > /etc/systemd/system/wharttest-celery-beat.service <<EOF
[Unit]
Description=WHartTest Celery beat
After=network-online.target redis-server.service wharttest-backend.service
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_Django
EnvironmentFile=${CONFIG_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=PATH=${path}
ExecStart=${APP_HOME}/venv/bin/celery -A wharttest_django beat -l info --schedule=${APP_HOME}/data/celerybeat-schedule
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
}

write_skill_runner_service() {
  cat > /etc/systemd/system/wharttest-skill-runner.service <<EOF
[Unit]
Description=WHartTest skill-runner
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_Django
EnvironmentFile=${CONFIG_FILE}
Environment=HOME=/tmp
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONPATH=${APP_HOME}/WHartTest_Django
Environment=PATH=${APP_HOME}/venv/bin:${APP_HOME}/browser-use-venv/bin:/usr/local/bin:/usr/bin:/bin
Environment=SKILL_RUNNER_HOST=127.0.0.1
Environment=SKILL_RUNNER_PORT=8923
Environment=SKILL_RUNNER_SKILLS_ROOT=${APP_HOME}/data/media
Environment=SKILL_RUNNER_WORKSPACE_ROOT=/tmp
ExecStart=${APP_HOME}/venv/bin/python -m skill_runner.server
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${APP_HOME}/data/media/skill_runtime

[Install]
WantedBy=multi-user.target
EOF
}

install_skill_runner() {
  load_config
  prepare_source
  install_backend_runtime
  log "配置并启动 skill-runner"
  write_skill_runner_service
  systemctl daemon-reload
  systemctl enable --now wharttest-skill-runner
  systemctl restart wharttest-skill-runner
  curl -fsS --retry 15 --retry-delay 2 --retry-connrefused http://127.0.0.1:8923/health >/dev/null
  log "skill-runner 已启动：http://127.0.0.1:8923"
}

app_django() {
  runuser -u "$APP_USER" -- /bin/bash -c '
    set -a
    source "$1"
    set +a
    cd "$2"
    export HOME="$3"
    shift 3
    exec "$@"
  ' bash "$CONFIG_FILE" "$APP_HOME/WHartTest_Django" "$APP_HOME" \
    "$APP_HOME/venv/bin/python" manage.py "$@"
}

check_main_prerequisites() {
  command -v nginx >/dev/null 2>&1 || die "请先执行：$0 nginx"
  PGPASSWORD=$POSTGRES_PASSWORD psql -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" \
    -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c 'SELECT 1;' >/dev/null 2>&1 \
    || die "PostgreSQL 不可用，请先执行：$0 db"
  if [[ -n $REDIS_PASSWORD ]]; then
    redis-cli --no-auth-warning -h "$REDIS_HOST" -p "$REDIS_PORT" -a "$REDIS_PASSWORD" ping 2>/dev/null | grep -q PONG \
      || die "Redis 不可用，请先执行：$0 redis"
  else
    redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" ping | grep -q PONG \
      || die "Redis 不可用，请先执行：$0 redis"
  fi
}

install_pub() {
  load_config
  prepare_source
  install_backend_runtime
  install_qdrant
  check_main_prerequisites
  [[ -f $APP_HOME/WHartTest_Vue/dist/index.html ]] \
    || die "缺少前端 dist/index.html，请先在机器 A 执行 machine-a.sh pkg 并使用新生成的源码包。"

  log "配置并启动 skill-runner"
  write_skill_runner_service
  systemctl daemon-reload
  systemctl enable --now wharttest-skill-runner
  systemctl restart wharttest-skill-runner
  curl -fsS --retry 15 --retry-delay 2 --retry-connrefused http://127.0.0.1:8923/health >/dev/null

  log "执行数据库迁移和管理员初始化"
  app_django migrate --noinput
  app_django init_admin

  log "启动 backend、celery-worker、celery-beat"
  write_main_services
  systemctl daemon-reload
  systemctl enable wharttest-backend wharttest-celery-worker wharttest-celery-beat
  systemctl restart wharttest-backend wharttest-celery-worker wharttest-celery-beat
  configure_nginx

  curl -fsS --retry 30 --retry-delay 2 --retry-connrefused http://127.0.0.1:8000/admin/login/ >/dev/null \
    || { journalctl -u wharttest-backend -n 80 --no-pager; die "后端健康检查失败。"; }
  systemctl --no-pager --full status wharttest-backend wharttest-celery-worker \
    wharttest-celery-beat wharttest-skill-runner wharttest-qdrant | grep -E '●|Active:' || true
  log "WHartTest 部署完成"
  printf '访问地址：http://%s/\n管理员账号：%s\n配置及初始密码：%s\n' \
    "$PUBLIC_HOST" "$DJANGO_ADMIN_USERNAME" "$CONFIG_FILE"
}

write_actuator_config() {
  local index=$1
  local config=$APP_HOME/WHartTest_Actuator/config-${index}.toml
  [[ -f $config ]] || cp "$APP_HOME/WHartTest_Actuator/config.example.toml" "$config"
  ACTUATOR_INDEX=$index CONFIG_PATH=$config "$APP_HOME/actuator-venv/bin/python" - <<'PY'
import os
import tomllib
import tomli_w

index = int(os.environ["ACTUATOR_INDEX"])
path = os.environ["CONFIG_PATH"]
with open(path, "rb") as file:
    config = tomllib.load(file)
server = config.setdefault("server", {})
server.update({
    "ws_url": "ws://127.0.0.1:8000/ws/ui/actuator/",
    "api_url": "http://127.0.0.1:8000",
    "use_gui": False,
    "api_key": os.environ["WHARTTEST_API_KEY"],
    "ws_token": os.environ["UI_WS_ACTUATOR_TOKEN"],
})
config.setdefault("actuator", {}).update({
    "name": f"actuator-{index}",
    "description": f"WHartTest 执行器 {index}",
})
browser = config.setdefault("browser", {})
browser["headless"] = True
browser["user_data_dir"] = f"./data/browser-{index}"
config.setdefault("execution", {})["screenshot_dir"] = f"./data/screenshots-{index}"
config.setdefault("trace", {})["trace_dir"] = f"./data/traces-{index}"
with open(path, "wb") as file:
    tomli_w.dump(config, file)
PY
  chown "$APP_USER:$APP_USER" "$config"
  chmod 600 "$config"
}

install_actuator() {
  load_config
  prepare_source
  install_python
  log "安装 WHartTest_Actuator 及 Chromium"
  create_venv "$APP_HOME/actuator-venv" -r "$APP_HOME/WHartTest_Actuator/requirements.txt"
  install_playwright_chromium "$APP_HOME/actuator-venv"

  # 旧版本的单实例服务会与双实例重复占用执行器，先停用并移除。
  if [[ -f /etc/systemd/system/wharttest-actuator.service ]]; then
    systemctl disable --now wharttest-actuator || true
    rm -f /etc/systemd/system/wharttest-actuator.service
  fi

  local index
  for index in 1 2; do
    write_actuator_config "$index"
    cat > "/etc/systemd/system/wharttest-actuator-${index}.service" <<EOF
[Unit]
Description=WHartTest UI automation actuator ${index}
After=network-online.target wharttest-backend.service
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_Actuator
EnvironmentFile=${CONFIG_FILE}
Environment=HOME=${APP_HOME}
Environment=PYTHONUNBUFFERED=1
ExecStart=${APP_HOME}/actuator-venv/bin/python main.py --config config-${index}.toml --id actuator-${index}
Restart=always
RestartSec=10
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  done

  systemctl daemon-reload
  for index in 1 2; do
    systemctl enable --now "wharttest-actuator-${index}"
    systemctl restart "wharttest-actuator-${index}"
  done
  log "已启动 2 个执行器，日志：journalctl -u wharttest-actuator-1 -f / journalctl -u wharttest-actuator-2 -f"
}

install_mcp() {
  load_config
  prepare_source
  install_python
  log "安装 MCP 服务"
  create_venv "$APP_HOME/mcp-venv" -r "$APP_HOME/WHartTest_MCP/requirements.txt"
  local service program port
  for service in wharttest-mcp-tools wharttest-mcp-ms; do
    if [[ $service == wharttest-mcp-tools ]]; then
      program=WHartTest_tools.py
      port=8006
    else
      program=ms_mcp_api.py
      port=8007
    fi
    cat > "/etc/systemd/system/${service}.service" <<EOF
[Unit]
Description=WHartTest MCP ${program}
After=network-online.target wharttest-backend.service
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}/WHartTest_MCP
EnvironmentFile=${CONFIG_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=MCP_ALLOW_UNAUTHENTICATED=false
ExecStart=${APP_HOME}/mcp-venv/bin/python ${program}
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$service"
    systemctl restart "$service"
    log "$program 已启动，端口 $port（Bearer Token 鉴权）"
  done
}

install_docx_editor() {
  load_config
  install_base_tools
  local directory=${DOCX_EDITOR_DIR:-/opt/wharttest-docx-editor}
  if [[ -n ${DOCX_EDITOR_SOURCE_DIR:-} ]]; then
    install -d -m 755 "$directory"
    rsync -a --delete --exclude='.git' --exclude='node_modules' --exclude='.env' \
      "$DOCX_EDITOR_SOURCE_DIR/" "$directory/"
  elif [[ -n ${DOCX_EDITOR_REPO_URL:-} ]]; then
    if [[ -d $directory/.git ]]; then
      git -C "$directory" pull --ff-only
    elif [[ ! -e $directory ]]; then
      git clone "$DOCX_EDITOR_REPO_URL" "$directory"
    else
      die "$directory 已存在且不是 Git 仓库，请更换 DOCX_EDITOR_DIR。"
    fi
  else
    die "当前仓库不含 docx-editor。请设置 DOCX_EDITOR_REPO_URL 或 DOCX_EDITOR_SOURCE_DIR。"
  fi
  [[ -f $directory/package.json ]] || die "docx-editor 必须包含 package.json；请按其项目文档调整该选项。"
  ensure_app_user
  install_node
  node -e 'const p=require(process.argv[1]); if (!p.scripts?.start) process.exit(1)' "$directory/package.json" \
    || die "docx-editor/package.json 未定义 start 脚本，无法创建通用 systemd 服务。"
  log "安装并构建 docx-editor"
  if [[ -f $directory/package-lock.json ]]; then
    npm --prefix "$directory" ci
  else
    npm --prefix "$directory" install
  fi
  if node -e 'const p=require(process.argv[1]); process.exit(p.scripts?.build ? 0 : 1)' "$directory/package.json"; then
    npm --prefix "$directory" run build
  fi
  cat > "$directory/.env" <<EOF
HOST=127.0.0.1
PORT=8910
DOCX_EDITOR_HOST=127.0.0.1
DOCX_EDITOR_PORT=8910
DOCX_EDITOR_SERVICE_KEY=${DOCX_EDITOR_SERVICE_KEY}
WHARTTEST_BACKEND_URL=http://127.0.0.1:8000
WHARTTEST_API_KEY=${WHARTTEST_API_KEY}
DOCX_EDITOR_PUBLIC_BASE_URL=${DOCX_EDITOR_PUBLIC_BASE_URL}
EOF
  chown -R "$APP_USER:$APP_USER" "$directory"
  chmod 600 "$directory/.env"
  cat > /etc/systemd/system/wharttest-docx-editor.service <<EOF
[Unit]
Description=WHartTest docx-editor
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${directory}
Environment=NODE_ENV=production
Environment=HOST=127.0.0.1
Environment=PORT=8910
Environment=DOCX_EDITOR_HOST=127.0.0.1
Environment=DOCX_EDITOR_PORT=8910
Environment=DOCX_EDITOR_SERVICE_KEY=${DOCX_EDITOR_SERVICE_KEY}
Environment=WHARTTEST_BACKEND_URL=http://127.0.0.1:8000
Environment=WHARTTEST_API_KEY=${WHARTTEST_API_KEY}
Environment=DOCX_EDITOR_PUBLIC_BASE_URL=${DOCX_EDITOR_PUBLIC_BASE_URL}
ExecStart=$(command -v npm) run start
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now wharttest-docx-editor
  systemctl restart wharttest-docx-editor
  if command -v nginx >/dev/null 2>&1; then
    configure_nginx
  fi
  if [[ -f /etc/systemd/system/wharttest-backend.service ]]; then
    systemctl restart wharttest-backend
  fi
  log "docx-editor 已启动：http://127.0.0.1:8910；外部入口：$DOCX_EDITOR_PUBLIC_BASE_URL"
}

case ${1:-} in
  db) install_postgresql ;;
  redis) install_redis ;;
  nginx) install_nginx ;;
  pub) install_pub ;;
  actuator) install_actuator ;;
  skill-runner|skill_runner) install_skill_runner ;;
  mcp) install_mcp ;;
  docx-editor|docx_editor) install_docx_editor ;;
  -h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
