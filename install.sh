#!/usr/bin/env bash
# Tesbo 自托管安装脚本，用法：curl -fsSL https://raw.githubusercontent.com/BZKX/tesbo-install/main/install.sh | sudo bash
# 重复执行即升级：保留已有配置和数据，只拉取新版本镜像。
# 整个脚本包在 main 里，下载中断时不会执行半截。
set -euo pipefail

CARHOME_VERSION="${CARHOME_VERSION:-0.9.1}"
INSTALL_URL="${INSTALL_URL:-https://raw.githubusercontent.com/BZKX/tesbo-install/main/install.sh}"
# 国内镜像仓库可选，配了就测速选快的；也可用 CARHOME_REGISTRY 指定
REGISTRY_CN=""
REGISTRY_GLOBAL="ghcr.io/bzkx"
DIR="${CARHOME_DIR:-/opt/carhome}"
ENV_FILE="$DIR/.env"

c_ok=$'\e[32m'; c_err=$'\e[31m'; c_hl=$'\e[1m'; c_end=$'\e[0m'
step() { printf '\n%s[%s/7]%s %s\n' "$c_hl" "$1" "$c_end" "$2"; }
ok() { printf '  %s✓%s %s\n' "$c_ok" "$c_end" "$*"; }
warn() { printf '  %s!%s %s\n' "$c_err" "$c_end" "$*"; }
die() { printf '\n%s✗ %s%s\n' "$c_err" "$*" "$c_end" >&2; exit 1; }

# curl | bash 时标准输入是脚本本身，交互必须读 /dev/tty
ask() {
  local reply
  read -r -p "  $1" reply </dev/tty || die "无法读取输入：请在交互式终端里运行"
  printf '%s' "$reply"
}
ask_secret() {
  local reply
  read -r -s -p "  $1" reply </dev/tty || die "无法读取输入：请在交互式终端里运行"
  echo >/dev/tty
  printf '%s' "$reply"
}

env_get() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1 | sed -e "s/^'\(.*\)'$/\1/"
}
# 值用单引号包住，和 passwd 命令写法一致，bcrypt 里的 $ 不会被 compose 当成变量
env_set() {
  local key=$1 val=$2 tmp
  tmp=$(mktemp)
  [ -f "$ENV_FILE" ] && grep -v "^$key=" "$ENV_FILE" >"$tmp" || true
  printf "%s='%s'\n" "$key" "$val" >>"$tmp"
  cat "$tmp" >"$ENV_FILE"
  rm -f "$tmp"
}
# 已有值就沿用，重复执行不会改掉密钥
env_default() { [ -n "$(env_get "$1")" ] || env_set "$1" "$2"; }
rand() { head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c "$1"; }

compose() { docker compose --project-directory "$DIR" -f "$DIR/compose.yml" "$@"; }

check_env() {
  step 1 "检查环境"
  [ "$(id -u)" -eq 0 ] || die "请用 root 运行：curl -fsSL $INSTALL_URL | sudo bash"
  [ "$(uname -s)" = Linux ] || die "只支持 Linux 服务器"
  case "$(uname -m)" in x86_64 | aarch64) ;; *) die "不支持的 CPU 架构：$(uname -m)" ;; esac
  local mem disk
  mem=$(awk '/MemTotal/ {printf "%.1f", $2/1048576}' /proc/meminfo)
  disk=$(df -Pk / | awk 'NR==2 {printf "%d", $4/1048576}')
  awk "BEGIN {exit !($mem >= 1.5)}" || die "内存 ${mem}G 不够，请换 2G 或以上规格的服务器"
  [ "$disk" -ge 10 ] || die "磁盘剩余 ${disk}G，至少需要 10G"
  ok "$(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") · $(nproc) 核 · ${mem}G 内存 · 剩余 ${disk}G"

  if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
    echo "  正在安装 Docker…"
    if command -v apt-get >/dev/null; then
      apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-v2 >/dev/null \
        || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-plugin >/dev/null
    else
      curl -fsSL https://get.docker.com | sh -s -- --mirror Aliyun
    fi
    systemctl enable --now docker >/dev/null 2>&1 || true
  fi
  docker compose version >/dev/null 2>&1 || die "Docker Compose 安装失败，请手动安装 Docker 后重试"
  ok "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null)"

  # 已在运行的就是我们自己占着端口
  if [ -z "$(compose ps -q web 2>/dev/null || true)" ]; then
    local busy
    busy=$(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E ':(80|443|4443)$' || true)
    [ -z "$busy" ] || die "端口被占用：$(echo "$busy" | tr '\n' ' ')，请先停掉占用的程序（如 nginx）"
  fi
  ok "端口 80 / 443 / 4443 可用"
}

ask_basics() {
  step 2 "基本信息"
  mkdir -p "$DIR"
  touch "$ENV_FILE" && chmod 600 "$ENV_FILE"

  local domain region id secret
  domain=$(env_get DOMAIN)
  while [ -z "$domain" ]; do
    domain=$(ask "域名（已解析到本机，如 car.example.com）：" | tr 'A-Z' 'a-z' | sed -e 's#^https\?://##' -e 's#/.*##')
    [[ "$domain" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]] || { warn "域名格式不对"; domain=""; }
  done
  ok "域名：$domain"
  check_dns "$domain"
  env_set DOMAIN "$domain"
  env_set PUBLIC_URL "https://$domain"

  region=$(env_get TESLA_REGION)
  if [ -z "$region" ]; then
    case "$(ask "特斯拉账号所在地区 1) 中国大陆 2) 北美/亚太 3) 欧洲 [1]：")" in
      2) region=na ;; 3) region=eu ;; *) region=cn ;;
    esac
    env_set TESLA_REGION "$region"
  fi
  id=$(env_get TESLA_CLIENT_ID)
  if [ -z "$id" ]; then
    while [ -z "$id" ]; do id=$(ask "特斯拉开发者应用 Client ID：" | tr -d "[:space:]'"); done
    env_set TESLA_CLIENT_ID "$id"
  fi
  ok "特斯拉 Client ID：${id:0:4}…${id: -4}"
  secret=$(env_get TESLA_CLIENT_SECRET)
  if [ -z "$secret" ]; then
    while [ -z "$secret" ]; do secret=$(ask_secret "特斯拉开发者应用 Client Secret（输入不显示）：" | tr -d "[:space:]'"); done
    env_set TESLA_CLIENT_SECRET "$secret"
  fi
  ok "特斯拉 Client Secret：已保存"
  if ! grep -q '^AMAP_API_KEY=' "$ENV_FILE"; then
    env_set AMAP_API_KEY "$(ask "高德地图 Web 服务 Key（用于显示行程地点，可直接回车跳过）：")"
  fi
}

check_dns() {
  local resolved mine
  # 查不到时 getent 返回非零，不兜住会被 set -e 直接退出，看不到下面的提示
  resolved=$(getent ahostsv4 "$1" 2>/dev/null | awk 'NR==1 {print $1}') || true
  mine=$(curl -4 -fsS --max-time 5 https://ifconfig.me 2>/dev/null || curl -4 -fsS --max-time 5 https://ip.3322.net 2>/dev/null || true)
  if [ -z "$resolved" ]; then
    die "$1 还没有解析记录，请先添加 A 记录指向本机${mine:+ $mine}"
  elif [ -n "$mine" ] && [ "$resolved" != "$mine" ]; then
    warn "$1 解析到 $resolved，本机公网 IP 是 $mine"
    [ "$(ask "确认继续？[y/N]：")" = y ] || exit 1
  else
    ok "解析已指向本机 $resolved"
  fi
}

set_password() {
  step 4 "访问密码（网页登录和添加手机时使用）"
  if [ -n "$(env_get AUTH_PASSWORD)" ]; then
    ok "已设置，跳过。要修改请执行 carhome passwd"
    return
  fi
  local i
  for i in 1 2 3; do
    compose run --rm --no-deps api node dist/src/cli/passwd.js </dev/tty && return
  done
  die "访问密码没有设置成功，重新执行安装命令可继续"
}

gen_config() {
  step 3 "生成密钥与配置"
  env_default DB_HOST db
  env_default DB_PORT 5432
  env_default DB_USER carhome
  env_default DB_NAME carhome
  env_default DB_PASSWORD "$(rand 32)"
  env_default JWT_SECRET "$(rand 64)"
  env_default MQTT_PASSWORD "$(rand 32)"
  PREV_VERSION=$(env_get VERSION)
  env_set VERSION "$CARHOME_VERSION"
  env_set REGISTRY "$(pick_registry)"
  mkdir -p "$DIR/data/tesla/public"
  write_compose
  write_cli
  ok "数据库密码、登录密钥、消息队列密码"
  ok "镜像源：$(env_get REGISTRY)"
}

# 测两个仓库的响应时间，选快的
pick_registry() {
  [ -z "${CARHOME_REGISTRY:-}" ] || { echo "$CARHOME_REGISTRY"; return; }
  [ -n "$REGISTRY_CN" ] || { echo "$REGISTRY_GLOBAL"; return; }
  local cn global
  # 连不上时 curl 也会输出耗时，失败要整体换成 99
  cn=$(curl -o /dev/null -s --max-time 5 -w '%{time_total}' "https://${REGISTRY_CN%%/*}/v2/") || cn=99
  global=$(curl -o /dev/null -s --max-time 5 -w '%{time_total}' "https://${REGISTRY_GLOBAL%%/*}/v2/") || global=99
  if awk "BEGIN {exit !($cn <= $global)}"; then echo "$REGISTRY_CN"; else echo "$REGISTRY_GLOBAL"; fi
}

# 断线自动重试，已下完的层不会重下
pull_images() {
  local i
  for i in 1 2 3 4 5; do
    compose pull "$@" && return
    [ "$i" -eq 5 ] || { warn "下载中断，10 秒后重试（$i/5）"; sleep 10; }
  done
  die "镜像下载失败，请检查服务器能否访问 $(env_get REGISTRY)。重新执行安装命令可继续，已下完的部分不用重下"
}

# 升级失败时采集端也停着，给出退回旧版本的命令
start_failed() {
  local hint=""
  if [ -n "$PREV_VERSION" ] && [ "$PREV_VERSION" != "$CARHOME_VERSION" ]; then
    hint="。车辆数据采集已暂停，可先退回旧版本：curl -fsSL $INSTALL_URL | sudo CARHOME_VERSION=$PREV_VERSION bash"
  fi
  die "服务没有启动成功，查看日志 carhome logs api$hint"
}

start_services() {
  step 5 "拉取镜像并启动服务"
  echo "  首次安装约需下载 550 MB，用时取决于服务器网速"
  pull_images
  compose up -d --remove-orphans || start_failed
  ok "web · api · consumer · telemetry · mqtt · db"
  local domain i code
  domain=$(env_get DOMAIN)
  echo "  正在申请 HTTPS 证书…"
  for i in $(seq 1 60); do
    # 部分云主机访问不了自己的公网地址，所以直接连本机；未登录返回 401 说明证书、反代和 API 都通了
    code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' --resolve "$domain:443:127.0.0.1" "https://$domain/api/v1/auth/devices") || true
    [ "$code" != 401 ] || break
    [ "$i" -lt 60 ] || die "https://$domain 没有就绪：检查域名解析和云服务器安全组是否放行 80/443/4443，查看日志 carhome logs web"
    sleep 5
  done
  ok "HTTPS 已生效"
  echo "  请确认云服务器安全组也放行了 4443：车辆从这个端口上报，这里检测不到"
}

setup_tesla() {
  step 6 "对接特斯拉"
  compose exec -T api node dist/src/cli/tesla.js setup \
    || warn "特斯拉对接未完成，处理后执行 carhome tesla 继续；Client ID 或 Secret 填错时先改 $ENV_FILE"
}

show_pair() {
  step 7 "连接手机"
  compose exec -T api node dist/src/cli/pair.js
  echo "  以后常用命令：carhome pair（重新出二维码）· carhome passwd（改密码）· carhome logs · carhome upgrade"
}

write_compose() {
  cat >"$DIR/compose.yml" <<'COMPOSE'
name: carhome

x-log: &log
  logging:
    driver: json-file
    options: { max-size: 20m, max-file: "5" }

services:
  web:
    image: ${REGISTRY}/carhome-web:${VERSION}
    restart: unless-stopped
    ports: ["80:80", "443:443", "443:443/udp"]
    environment:
      DOMAIN: ${DOMAIN}
    volumes:
      - ./data/caddy:/data
      - ./data/tesla/public:/srv/tesla:ro
    networks:
      default:
        ipv4_address: 172.30.0.10
        # 容器内访问自己的域名直接到 Caddy，不依赖云主机能否回访公网地址
        aliases: ["${DOMAIN}"]
    depends_on: [api]
    <<: *log

  api:
    image: ${REGISTRY}/carhome-api:${VERSION}
    restart: unless-stopped
    environment:
      # 只信任 Caddy 转发的客户端 IP，登录限流才按真实 IP 计数
      TRUST_PROXY: 172.30.0.10
    volumes:
      - ./.env:/app/.env
      - ./data/tesla:/data/tesla
    depends_on:
      db: { condition: service_healthy }
    # 迁移跑完才会监听端口
    healthcheck:
      test: ["CMD", "nc", "-z", "127.0.0.1", "3001"]
      interval: 5s
      retries: 60
    <<: *log

  consumer:
    image: ${REGISTRY}/carhome-consumer:${VERSION}
    restart: unless-stopped
    environment:
      PG_HOST: db
      PG_DATABASE: ${DB_NAME}
      PG_USER: ${DB_USER}
      PG_PASSWORD: ${DB_PASSWORD}
      MQTT_BROKER: mqtt://mqtt:1883
      MQTT_USERNAME: tesla
      MQTT_PASSWORD: ${MQTT_PASSWORD}
      SERVERCHAN_SENDKEY: ${SERVERCHAN_SENDKEY:-}
    depends_on:
      api: { condition: service_healthy }
      mqtt: { condition: service_started }
    <<: *log

  telemetry:
    image: ${REGISTRY}/carhome-telemetry:${VERSION}
    restart: unless-stopped
    ports: ["4443:4443"]
    environment:
      DOMAIN: ${DOMAIN}
      MQTT_PASSWORD: ${MQTT_PASSWORD}
    volumes:
      - ./data/caddy:/certs:ro
    depends_on: [mqtt]
    <<: *log

  mqtt:
    image: ${REGISTRY}/mosquitto:2.0.22
    restart: unless-stopped
    environment:
      MQTT_PASSWORD: ${MQTT_PASSWORD}
    # 每次启动按 .env 里的密码重新生成口令文件
    entrypoint:
      - sh
      - -c
      - |
        printf 'listener 1883\nallow_anonymous false\npassword_file /mosquitto/passwd\npersistence false\n' > /mosquitto/mosquitto.conf
        mosquitto_passwd -c -b /mosquitto/passwd tesla "$$MQTT_PASSWORD"
        chown mosquitto:mosquitto /mosquitto/passwd && chmod 0700 /mosquitto/passwd
        exec mosquitto -c /mosquitto/mosquitto.conf
    <<: *log

  db:
    image: ${REGISTRY}/timescaledb:2.24.0-pg17
    restart: unless-stopped
    environment:
      POSTGRES_DB: ${DB_NAME}
      POSTGRES_USER: ${DB_USER}
      POSTGRES_PASSWORD: ${DB_PASSWORD}
      TZ: Asia/Shanghai
    volumes:
      - ./data/db:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $$POSTGRES_USER -d $$POSTGRES_DB"]
      interval: 5s
      retries: 30
    <<: *log

networks:
  default:
    ipam:
      config: [{ subnet: 172.30.0.0/24 }]
COMPOSE
}

write_cli() {
  cat >/usr/local/bin/carhome <<CLI
#!/usr/bin/env bash
# Tesbo 服务管理命令，由 install.sh 生成
set -euo pipefail
[ "\$(id -u)" -eq 0 ] || exec sudo "\$0" "\$@"
cd "$DIR"
c() { docker compose "\$@"; }
case "\${1:-help}" in
  pair) c exec api node dist/src/cli/pair.js ;;
  passwd) c exec api node dist/src/cli/passwd.js && c restart api ;;
  tesla) c exec api node dist/src/cli/tesla.js "\${2:-setup}" "\${@:3}" ;;
  logs) c logs -f --tail 200 "\${@:2}" ;;
  status) c ps ;;
  restart) c restart "\${@:2}" ;;
  upgrade) curl -fsSL "$INSTALL_URL" | bash ;;
  *) echo "用法：carhome pair | passwd | tesla [setup|push|status|control] | logs [服务] | status | restart | upgrade" ;;
esac
CLI
  chmod 755 /usr/local/bin/carhome
}

main() {
  printf '\n%sTesbo · 自托管安装程序 v%s%s\n' "$c_hl" "$CARHOME_VERSION" "$c_end"
  check_env
  ask_basics
  gen_config
  echo "  正在下载服务端镜像…"
  pull_images api
  set_password
  start_services
  setup_tesla
  show_pair
}

main "$@"
