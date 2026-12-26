#!/usr/bin/env bash
# render-config.sh — 读 .env，校验变量，生成 /etc/nginx/conf.d/github-pages-proxy.conf
#
# 用法：
#   bash render-config.sh                 # 读 .env，生成配置到 /etc/nginx/conf.d/（dry-run 不写）
#   bash render-config.sh --write         # 生成并写入（备份旧配置 + nginx -t + 失败回滚）
#   bash render-config.sh --show          # 只打印将生成的配置（不写）
#
# 支持变量（见 .env.example）：
#   LISTEN_PORT, SERVER_NAME, UPSTREAM_HOST, CA_BUNDLE
#   UPSTREAM_IP_MODE(static|auto), UPSTREAM_IP
#   CLIENT_HTTPS_MODE(off|on), DOMAIN, TLS_CERT_PATH, TLS_KEY_PATH
#   HTTP_TO_HTTPS_REDIRECT(off|on), USE_CERTBOT(off|on), CERTBOT_LIVE_DIR
#   CERTBOT_WEBROOT, REWRITE_TARGET, REWRITE_TARGET_HOST
#
# 默认值（旧部署不填 = static + off，行为与既有完全一致）：
set -uo pipefail

# ── 默认值 ──
D_LISTEN_PORT=80
D_SERVER_NAME=139.9.101.203
D_UPSTREAM_HOST=takomitkm.github.io
D_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
D_UPSTREAM_IP_MODE=static
D_UPSTREAM_IP=185.199.111.153
D_CLIENT_HTTPS_MODE=off
D_DOMAIN=""
D_TLS_CERT_PATH=""
D_TLS_KEY_PATH=""
D_HTTP_TO_HTTPS_REDIRECT=off
D_USE_CERTBOT=off
D_CERTBOT_LIVE_DIR=/etc/letsencrypt/live
D_CERTBOT_WEBROOT=/var/www/certbot

CONF_PATH="${CONF_PATH:-/etc/nginx/conf.d/github-pages-proxy.conf}"
ENV_FILE="${ENV_FILE:-.env}"

# BEGIN SHAPE-CHECK v4
# ghp_check_webroot — 校验并归一化 CERTBOT_WEBROOT（render-config.sh 与 setup-certbot.sh
# 共用；两份必须逐字节一致，回归断言 diff 该块）。
#   通过：stdout 输出归一化值（剥重复尾部斜杠），返回 0
#   失败：错误消息到 stderr，返回 1。拒绝的形状 = 校验路径与内核解析路径可能不一致、
#   或语义不唯一的形状：空白（nginx root 指令不带引号会被拆开）、根目录本身、
#   重复斜杠、`.`/`..` 点段（`..` 在创建过程中会穿过本脚本刚建的目录指到外部）、
#   非绝对路径。单个结尾斜杠语义明确 → 归一化而非拒绝（拒绝它是假阳性）。
#   符号链接不在这里判（需要逐组件走链），由调用方处理。
ghp_check_webroot() {
  local w="$1"
  case "$w" in
    *[[:space:]]*) echo "CERTBOT_WEBROOT 不能含空白（进 nginx root 指令；got '$w'）" >&2; return 1;;
    *"'"*) echo "CERTBOT_WEBROOT 不能含单引号（会破坏生成的 nginx 配置）" >&2; return 1;;
    /) echo "CERTBOT_WEBROOT 不能是根目录 /（challenge 必须放专用目录）" >&2; return 1;;
    *//*) echo "CERTBOT_WEBROOT 含重复斜杠（形状歧义；请写干净的绝对路径；got '$w'）" >&2; return 1;;
    */.) echo "CERTBOT_WEBROOT 含 . / .. 点段（请写规范化后的绝对路径；got '$w'）" >&2; return 1;;
    */..) echo "CERTBOT_WEBROOT 含 . / .. 点段（请写规范化后的绝对路径；got '$w'）" >&2; return 1;;
    */./*) echo "CERTBOT_WEBROOT 含 . / .. 点段（请写规范化后的绝对路径；got '$w'）" >&2; return 1;;
    */../*) echo "CERTBOT_WEBROOT 含 . / .. 点段（请写规范化后的绝对路径；got '$w'）" >&2; return 1;;
    /*) : ;;
    *) echo "CERTBOT_WEBROOT 必须是绝对路径（进 nginx root 指令；got '$w'）" >&2; return 1;;
  esac
  local prev=""
  while [ "$w" != "$prev" ]; do prev="$w"; w="${w%/}"; done
  [ -n "$w" ] || { echo "CERTBOT_WEBROOT 归一化后为空（got '$1'）" >&2; return 1; }
  printf '%s\n' "$w"
}
# END SHAPE-CHECK v4

# ── 读 .env（存在才加载；不存在用默认）──
if [ -f "$ENV_FILE" ]; then
  # 逐行解析 KEY=VALUE，忽略注释/空行
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%$'\r'}"
    case "$line" in ''|'#'*) continue;; esac
    key="${line%%=*}"
    val="${line#*=}"
    val="${val%\"}"; val="${val#\"}"
    case "$key" in
      LISTEN_PORT) LISTEN_PORT="$val";;
      SERVER_NAME) SERVER_NAME="$val";;
      UPSTREAM_HOST) UPSTREAM_HOST="$val";;
      CA_BUNDLE) CA_BUNDLE="$val";;
      UPSTREAM_IP_MODE) UPSTREAM_IP_MODE="$val";;
      UPSTREAM_IP) UPSTREAM_IP="$val";;
      CLIENT_HTTPS_MODE) CLIENT_HTTPS_MODE="$val";;
      DOMAIN) DOMAIN="$val";;
      TLS_CERT_PATH) TLS_CERT_PATH="$val";;
      TLS_KEY_PATH) TLS_KEY_PATH="$val";;
      HTTP_TO_HTTPS_REDIRECT) HTTP_TO_HTTPS_REDIRECT="$val";;
      USE_CERTBOT) USE_CERTBOT="$val";;
      CERTBOT_LIVE_DIR) CERTBOT_LIVE_DIR="$val";;
      CERTBOT_WEBROOT) CERTBOT_WEBROOT="$val";;
      REWRITE_TARGET) REWRITE_TARGET="$val";;
      REWRITE_TARGET_HOST) REWRITE_TARGET_HOST="$val";;
    esac
  done < "$ENV_FILE"
fi

# ── 填默认 ──
LISTEN_PORT="${LISTEN_PORT:-$D_LISTEN_PORT}"
SERVER_NAME="${SERVER_NAME:-$D_SERVER_NAME}"
UPSTREAM_HOST="${UPSTREAM_HOST:-$D_UPSTREAM_HOST}"
CA_BUNDLE="${CA_BUNDLE:-$D_CA_BUNDLE}"
UPSTREAM_IP_MODE="${UPSTREAM_IP_MODE:-$D_UPSTREAM_IP_MODE}"
UPSTREAM_IP="${UPSTREAM_IP:-$D_UPSTREAM_IP}"
CLIENT_HTTPS_MODE="${CLIENT_HTTPS_MODE:-$D_CLIENT_HTTPS_MODE}"
DOMAIN="${DOMAIN:-$D_DOMAIN}"
TLS_CERT_PATH="${TLS_CERT_PATH:-$D_TLS_CERT_PATH}"
TLS_KEY_PATH="${TLS_KEY_PATH:-$D_TLS_KEY_PATH}"
HTTP_TO_HTTPS_REDIRECT="${HTTP_TO_HTTPS_REDIRECT:-$D_HTTP_TO_HTTPS_REDIRECT}"
USE_CERTBOT="${USE_CERTBOT:-$D_USE_CERTBOT}"
CERTBOT_LIVE_DIR="${CERTBOT_LIVE_DIR:-$D_CERTBOT_LIVE_DIR}"
CERTBOT_WEBROOT="${CERTBOT_WEBROOT:-$D_CERTBOT_WEBROOT}"
# REWRITE_TARGET/REWRITE_TARGET_HOST 无固定默认（按 CLIENT_HTTPS_MODE/DOMAIN 推导），
# 但需先初始化避免 set -u 下 unbound
REWRITE_TARGET="${REWRITE_TARGET:-}"
REWRITE_TARGET_HOST="${REWRITE_TARGET_HOST:-}"

# ── 变量校验（Phase 4 要求）──
err=0
fail() { echo "错误: $*" >&2; err=1; }

case "$UPSTREAM_IP_MODE" in static|auto) ;; *) fail "UPSTREAM_IP_MODE 必须 static|auto（got '$UPSTREAM_IP_MODE'）";; esac
case "$CLIENT_HTTPS_MODE" in off|on) ;; *) fail "CLIENT_HTTPS_MODE 必须 off|on（got '$CLIENT_HTTPS_MODE'）";; esac
case "$HTTP_TO_HTTPS_REDIRECT" in off|on) ;; *) fail "HTTP_TO_HTTPS_REDIRECT 必须 off|on（got '$HTTP_TO_HTTPS_REDIRECT'）";; esac
case "$USE_CERTBOT" in off|on) ;; *) fail "USE_CERTBOT 必须 off|on（got '$USE_CERTBOT'）";; esac

[ -n "$LISTEN_PORT" ] || fail "LISTEN_PORT 不能为空"
[[ "$LISTEN_PORT" =~ ^[0-9]+$ ]] || fail "LISTEN_PORT 必须为数字（got '$LISTEN_PORT'）"
if [[ "$LISTEN_PORT" =~ ^[0-9]+$ ]]; then
  [ "$LISTEN_PORT" -ge 1 ] && [ "$LISTEN_PORT" -le 65535 ] || fail "LISTEN_PORT 必须在 1-65535（got '$LISTEN_PORT'）"
fi
[ -n "$SERVER_NAME" ] || fail "SERVER_NAME 不能为空"
[ -n "$UPSTREAM_HOST" ] || fail "UPSTREAM_HOST 不能为空"
[ -n "$CA_BUNDLE" ] || fail "CA_BUNDLE 不能为空"
# 关键值必须无空白（2026-12-26 审计）：UPSTREAM_HOST 进 Host/SNI/sub_filter 单值位，
# 含空格会静默生成畸形配置；SERVER_NAME 允许空格分隔多主机名（nginx 合法语法），
# 但推导 REWRITE_TARGET 时多 token 会拼出 "http://ip domain"——由下面的推导结果校验拦截。
case "$UPSTREAM_HOST" in *[[:space:]]*) fail "UPSTREAM_HOST 不能含空白（got '$UPSTREAM_HOST'）";; esac
if [ -n "$DOMAIN" ]; then
  case "$DOMAIN" in *[[:space:]]*) fail "DOMAIN 必须是单个主机名（含空格；证书推导/Certbot -d/改写目标都按单值用）";; esac
fi

if [ "$UPSTREAM_IP_MODE" = static ]; then
  [ -n "$UPSTREAM_IP" ] || fail "UPSTREAM_IP_MODE=static 时 UPSTREAM_IP 不能为空"
  # 逐段 IPv4：只查 [0-9.]+ 会放 10.0.0.999 这类假 IP 进 proxy_pass；
  # 且 nginx 会把 01.02.03.04 / 带空段等串**当主机名**通过 -t（实测），运行时才挂——
  # 所以段必须无空段、无前导零，再逐段 ≤255。
  if [[ "$UPSTREAM_IP" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]]; then
    for _o in "${BASH_REMATCH[@]:1}"; do
      [ "$_o" -le 255 ] || { fail "UPSTREAM_IP 必须为合法 IPv4（octet>255，got '$UPSTREAM_IP'）"; break; }
    done
  else
    fail "UPSTREAM_IP 必须为合法 IPv4（无空段/前导零，got '$UPSTREAM_IP'）"
  fi
fi

if [ "$CLIENT_HTTPS_MODE" = on ]; then
  [ -n "$DOMAIN" ] || fail "CLIENT_HTTPS_MODE=on 时 DOMAIN 不能为空"
  # 证书：要么自备（CERT_PATH+KEY_PATH 都有），要么 Certbot
  if [ -n "$TLS_CERT_PATH" ] || [ -n "$TLS_KEY_PATH" ]; then
    [ -n "$TLS_CERT_PATH" ] && [ -n "$TLS_KEY_PATH" ] || fail "TLS_CERT_PATH 与 TLS_KEY_PATH 必须同时提供"
    [ -f "$TLS_CERT_PATH" ] || fail "TLS_CERT_PATH 不存在: $TLS_CERT_PATH"
    [ -f "$TLS_KEY_PATH" ] || fail "TLS_KEY_PATH 不存在: $TLS_KEY_PATH"
  elif [ "$USE_CERTBOT" = on ]; then
    cert_dir="$CERTBOT_LIVE_DIR/$DOMAIN"
    [ -f "$cert_dir/fullchain.pem" ] || fail "Certbot 证书不存在: $cert_dir/fullchain.pem（先跑 certbot）"
    TLS_CERT_PATH="$cert_dir/fullchain.pem"
    TLS_KEY_PATH="$cert_dir/privkey.pem"
  else
    fail "CLIENT_HTTPS_MODE=on 需提供 TLS_CERT_PATH/TLS_KEY_PATH 或 USE_CERTBOT=on"
  fi
fi

if [ "$HTTP_TO_HTTPS_REDIRECT" = on ]; then
  [ "$CLIENT_HTTPS_MODE" = on ] || fail "HTTP_TO_HTTPS_REDIRECT=on 需要 CLIENT_HTTPS_MODE=on"
  [ -n "$DOMAIN" ] || fail "HTTP_TO_HTTPS_REDIRECT=on 需要 DOMAIN"
  # 冲突检查：SERVER_NAME 里出现 DOMAIN 的**精确同名**项才拒绝（大小写无关——真 nginx
  # 1.30.9 实测 server_name 匹配不区分大小写、先到先得，GHP.Example.org vs ghp.example.org 照样吞）。
  # 实测（nginx 1.30.9，2026-12-26）：server_name 精确匹配优先于通配与 "_" catch-all，
  # 所以代理 server 用 *.example.org 或 _ 时，Host=DOMAIN 仍会命中排后面的跳转 server
  # （301 正常、其余 Host 走代理），这些形状合法。
  # 只有精确重复（DOMAIN 同时出现在两个 server 的 server_name）才会让第一个 server
  # 吞掉请求（nginx 报 "conflicting server name ... ignored"，301 永不生效）。
  if [ -n "$DOMAIN" ]; then
    domain_lc="${DOMAIN,,}"
    sn_arr=()
    IFS=' ' read -r -a sn_arr <<< "$SERVER_NAME"
    for sn in "${sn_arr[@]}"; do
      if [ "${sn,,}" = "$domain_lc" ]; then
        fail "HTTP_TO_HTTPS_REDIRECT=on 时 SERVER_NAME 不能包含 DOMAIN（'$DOMAIN'，大小写无关比较）：精确同名会被排第一的代理 server 吞掉（nginx conflicting server name ignored），301 跳转永不生效。从 SERVER_NAME 移除该域名即可（通配/_ 形式不受影响）。"
      fi
    done
  fi
fi

if [ "$USE_CERTBOT" = on ]; then
  # 首次签发（bootstrap）允许 CLIENT_HTTPS_MODE=off：此组合只往 80 server 块写
  # acme-challenge location、不开 443，供 setup-certbot.sh --issue 走 HTTP-01 拿证书；
  # 拿到证书后再置 CLIENT_HTTPS_MODE=on 重新 render（此时证书存在性校验生效）。
  # 安全校验不放松：CLIENT_HTTPS_MODE=on 时证书必须存在（上面的分支已拦截）。
  [ -n "$DOMAIN" ] || fail "USE_CERTBOT=on 需要 DOMAIN"
  # CERTBOT_WEBROOT 是 acme location 的 root 值，同时被 setup-certbot.sh 读作
  # certbot -w 参数（单一配置源，保证「Certbot 写入目录 == Nginx 提供目录」）。
  # 形状校验/归一化与 setup-certbot 走同一个块（BEGIN SHAPE-CHECK v4，逐字节同源）。
  if norm_wr=$(ghp_check_webroot "$CERTBOT_WEBROOT"); then
    CERTBOT_WEBROOT="$norm_wr"
  else
    fail "CERTBOT_WEBROOT 形状不合法（见上方说明）"
  fi
fi

# ── 改写目标推导（联动）──
if [ -z "$REWRITE_TARGET" ]; then
  if [ "$CLIENT_HTTPS_MODE" = on ] && [ -n "$DOMAIN" ]; then
    REWRITE_TARGET="https://$DOMAIN"
  else
    REWRITE_TARGET="http://$SERVER_NAME"
  fi
fi
if [ -z "$REWRITE_TARGET_HOST" ]; then
  # 从 REWRITE_TARGET 去掉协议
  REWRITE_TARGET_HOST="${REWRITE_TARGET#http://}"
  REWRITE_TARGET_HOST="${REWRITE_TARGET_HOST#https://}"
  REWRITE_TARGET_HOST="${REWRITE_TARGET_HOST%%/*}"
fi

# ── 生成物注入/畸形守卫（2026-12-26 审计）──
# 这些值会原样进 nginx 的引号字符串/指令参数：
#   - 单引号会终结 sub_filter '…' 串（配置注入面）；
#   - 空白会拼出畸形 URL 或破坏指令解析（如 SERVER_NAME 多主机名 + off 模式
#     推导出 REWRITE_TARGET="http://ip domain"，sub_filter 悄悄改写出带空格的坏 URL）。
# SERVER_NAME 允许多主机名（空格分隔是 nginx 合法语法），由 REWRITE_TARGET 守卫兜底。
for _kv in UPSTREAM_HOST DOMAIN REWRITE_TARGET REWRITE_TARGET_HOST CA_BUNDLE TLS_CERT_PATH TLS_KEY_PATH CERTBOT_WEBROOT; do
  case "${!_kv}" in
    *"'"*)  fail "$_kv 不能含单引号（会破坏生成的 nginx 配置）：'${!_kv}'";;
  esac
done
case "$REWRITE_TARGET" in
  *[[:space:]]*) fail "REWRITE_TARGET 不能含空白（当前推导值 '$REWRITE_TARGET'）。多主机名 SERVER_NAME 时请显式设置 REWRITE_TARGET，或开 CLIENT_HTTPS_MODE=on+DOMAIN";;
esac
case "$REWRITE_TARGET_HOST" in
  *[[:space:]]*) fail "REWRITE_TARGET_HOST 不能含空白（当前推导值 '$REWRITE_TARGET_HOST'）";;
esac
for _kv in CA_BUNDLE TLS_CERT_PATH TLS_KEY_PATH CERTBOT_WEBROOT; do
  case "${!_kv}" in
    *[[:space:]]*) fail "$_kv 含空白（生成配置未对其加引号，nginx 指令会被拆开）：请改用无空白路径";;
  esac
done

[ "$err" -eq 0 ] || { echo "=== 变量校验失败，中止 ===" >&2; exit 1; }

# ── 上游块：auto 用 upstream 轮询（IP 直连零 DNS），static 用单 IP ──
# auto 模式从 /meta 自动发现（调用 update 脚本的发现+验证，只读）
# update 脚本 stdout 只有 IP 列表（日志走 stderr），tail -1 取最后一行即结果
# SITE 显式传 UPSTREAM_HOST：验证目标必须与 .env 的 UPSTREAM_HOST 联动，
# 换站点后不会拿旧默认域名验证新站点 IP（ENV_FILE 一并传递，两处读同一 .env）。
build_upstream() {
  local ips=""
  if [ "$UPSTREAM_IP_MODE" = auto ]; then
    local updater
    updater="$(dirname "$0")/github-pages-update-ips.sh"
    ips=$(SITE="$UPSTREAM_HOST" ENV_FILE="$ENV_FILE" bash "$updater" --check 2>/dev/null | tail -1 | tr ' ' '\n' | grep -E '^[0-9.]+$' | tr '\n' ' ')
    ips="${ips% }"
    if [ -z "$ips" ]; then
      echo "错误: auto 模式发现+验证无通过 IP" >&2
      return 1
    fi
    echo "upstream ghpages {"
    for ip in $ips; do
      echo "    server $ip:443;"
    done
    echo "}"
  fi
  return 0
}

# ── 生成配置 ──
generate() {
  local up_block=""
  PROXY_PASS_LINE=""
  if [ "$UPSTREAM_IP_MODE" = auto ]; then
    up_block=$(build_upstream) || return 1
    PROXY_PASS_LINE="proxy_pass https://ghpages;"
  else
    up_block=""
    PROXY_PASS_LINE="proxy_pass https://$UPSTREAM_IP;"
  fi

  # 收集各块（build_* 依赖 PROXY_PASS_LINE / LISTEN_PORT / ACME_LOCATION / ... 全局变量）
  # ACME root 用 CERTBOT_WEBROOT（与 setup-certbot.sh 的 -w 同一 .env 键）——
  # 之前硬编码 /var/www/certbot 时，若用户改了 certbot webroot，Certbot 写入目录
  # 与 Nginx 提供目录不一致，HTTP-01 静默 404。默认值同为 /var/www/certbot，
  # 未自定义时产物逐字节不变。
  ACME_LOCATION=""
  if [ "$USE_CERTBOT" = on ]; then
    ACME_LOCATION="        location ^~ /.well-known/acme-challenge/ { root $CERTBOT_WEBROOT; }"
  fi
  local http80_block https443_block
  http80_block=$(build_http80)
  https443_block=$(build_https443)

  local upstream_summary
  if [ "$UPSTREAM_IP_MODE" = auto ]; then
    upstream_summary="auto(轮询)"
  else
    upstream_summary="static/$UPSTREAM_IP"
  fi

  # 统一 heredoc：单引号 CFG 完全不展开，只放占位符；下面用参数替换填入。
  # 这样彻底避免转义/嵌套地狱。
  local cfg
  cfg=$(cat <<'CFG'
# GitHub DNS Pollution Bypass — 由 render-config.sh 生成
# 生成时间: @GEN_TIME@
# 变量: UPSTREAM_IP_MODE=@UPSTREAM_IP_MODE@, CLIENT_HTTPS_MODE=@CLIENT_HTTPS_MODE@
# 上游: @UPSTREAM_HOST@ (@UPSTREAM_SUMMARY@)
# 改写目标: @REWRITE_TARGET@
@UP_BLOCK@

@HTTP80_BLOCK@
@HTTPS443_BLOCK@
CFG
)
  # 替换占位符（用 # 作 sed 分隔符，值含 / 安全）
  cfg="${cfg//@GEN_TIME@/$(date '+%Y-%m-%d %H:%M:%S')}"
  cfg="${cfg//@UPSTREAM_IP_MODE@/$UPSTREAM_IP_MODE}"
  cfg="${cfg//@CLIENT_HTTPS_MODE@/$CLIENT_HTTPS_MODE}"
  cfg="${cfg//@UPSTREAM_HOST@/$UPSTREAM_HOST}"
  cfg="${cfg//@UPSTREAM_SUMMARY@/$upstream_summary}"
  cfg="${cfg//@REWRITE_TARGET@/$REWRITE_TARGET}"
  cfg="${cfg//@UP_BLOCK@/$up_block}"
  cfg="${cfg//@HTTP80_BLOCK@/$http80_block}"
  cfg="${cfg//@HTTPS443_BLOCK@/$https443_block}"
  printf '%s\n' "$cfg"
}

# generate 的辅助：构建 HTTP 80 块（含可选跳转）
build_http80() {
  if [ "$HTTP_TO_HTTPS_REDIRECT" = on ]; then
    # 注意顺序：代理 server 必须排在第一位（nginx 对无匹配 server_name 的请求用
    # 该端口第一个 server 当默认 server）。否则 Host 为公网 IP 的请求会落到跳转
    # 块被 301 到一个没配置证书的域名。
    cat <<EOF
    server {
        listen ${LISTEN_PORT};
        listen [::]:${LISTEN_PORT};
        server_name $SERVER_NAME;
        gzip off;
        access_log /var/log/nginx/github-pages-proxy.access.log;
        error_log  /var/log/nginx/github-pages-proxy.error.log;
${ACME_LOCATION}
        location / {
            ${PROXY_PASS_LINE}
            proxy_set_header Host $UPSTREAM_HOST;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_ssl_server_name on;
            proxy_ssl_name $UPSTREAM_HOST;
            proxy_ssl_verify on;
            proxy_ssl_trusted_certificate $CA_BUNDLE;
            proxy_ssl_verify_depth 3;
            proxy_set_header Accept-Encoding "";
            sub_filter_once off;
            sub_filter_types text/css text/javascript application/javascript application/json application/manifest+json application/xml text/xml image/svg+xml;
            sub_filter 'https://$UPSTREAM_HOST' '$REWRITE_TARGET';
            sub_filter 'http://$UPSTREAM_HOST'  '$REWRITE_TARGET';
            sub_filter '//$UPSTREAM_HOST'       '//$REWRITE_TARGET_HOST';
            proxy_redirect https://$UPSTREAM_HOST/ '$REWRITE_TARGET/';
            proxy_redirect http://$UPSTREAM_HOST/  '$REWRITE_TARGET/';
            proxy_set_header Range \$http_range;
            proxy_set_header If-Range \$http_if_range;
            proxy_set_header If-Modified-Since \$http_if_modified_since;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_cache off;
            proxy_buffering on;
            proxy_buffer_size 16k;
            proxy_buffers 4 32k;
            proxy_busy_buffers_size 64k;
            proxy_read_timeout 60s;
            proxy_connect_timeout 10s;
            proxy_send_timeout 60s;
        }
    }

    # HTTP → HTTPS 跳转（仅 DOMAIN 的 Host；公网 IP Host 命中上面的代理 server 不跳）
    server {
        listen ${LISTEN_PORT};
        listen [::]:${LISTEN_PORT};
        server_name $DOMAIN;
${ACME_LOCATION}
        location / {
            return 301 https://\$host\$request_uri;
        }
    }
EOF
  else
    cat <<EOF
    server {
        listen ${LISTEN_PORT};
        listen [::]:${LISTEN_PORT};
        server_name $SERVER_NAME;
        gzip off;
        access_log /var/log/nginx/github-pages-proxy.access.log;
        error_log  /var/log/nginx/github-pages-proxy.error.log;
${ACME_LOCATION}
        location / {
            ${PROXY_PASS_LINE}
            proxy_set_header Host $UPSTREAM_HOST;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_ssl_server_name on;
            proxy_ssl_name $UPSTREAM_HOST;
            proxy_ssl_verify on;
            proxy_ssl_trusted_certificate $CA_BUNDLE;
            proxy_ssl_verify_depth 3;
            proxy_set_header Accept-Encoding "";
            sub_filter_once off;
            sub_filter_types text/css text/javascript application/javascript application/json application/manifest+json application/xml text/xml image/svg+xml;
            sub_filter 'https://$UPSTREAM_HOST' '$REWRITE_TARGET';
            sub_filter 'http://$UPSTREAM_HOST'  '$REWRITE_TARGET';
            sub_filter '//$UPSTREAM_HOST'       '//$REWRITE_TARGET_HOST';
            proxy_redirect https://$UPSTREAM_HOST/ '$REWRITE_TARGET/';
            proxy_redirect http://$UPSTREAM_HOST/  '$REWRITE_TARGET/';
            proxy_set_header Range \$http_range;
            proxy_set_header If-Range \$http_if_range;
            proxy_set_header If-Modified-Since \$http_if_modified_since;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_cache off;
            proxy_buffering on;
            proxy_buffer_size 16k;
            proxy_buffers 4 32k;
            proxy_busy_buffers_size 64k;
            proxy_read_timeout 60s;
            proxy_connect_timeout 10s;
            proxy_send_timeout 60s;
        }
    }
EOF
  fi
}

# 构建 443 HTTPS 块（CLIENT_HTTPS_MODE=on）
build_https443() {
  if [ "$CLIENT_HTTPS_MODE" != on ]; then
    return 0
  fi
  cat <<EOF
    # 客户端 HTTPS 入口（独立于上游 TLS；证书为 DOMAIN 的证书）
    server {
        listen 443 ssl;
        listen [::]:443 ssl;
        server_name $DOMAIN;
        ssl_certificate     $TLS_CERT_PATH;
        ssl_certificate_key $TLS_KEY_PATH;
        gzip off;
        access_log /var/log/nginx/github-pages-proxy-https.access.log;
        error_log  /var/log/nginx/github-pages-proxy-https.error.log;
        location / {
            ${PROXY_PASS_LINE}
            proxy_set_header Host $UPSTREAM_HOST;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_ssl_server_name on;
            proxy_ssl_name $UPSTREAM_HOST;
            proxy_ssl_verify on;
            proxy_ssl_trusted_certificate $CA_BUNDLE;
            proxy_ssl_verify_depth 3;
            proxy_set_header Accept-Encoding "";
            sub_filter_once off;
            sub_filter_types text/css text/javascript application/javascript application/json application/manifest+json application/xml text/xml image/svg+xml;
            sub_filter 'https://$UPSTREAM_HOST' '$REWRITE_TARGET';
            sub_filter 'http://$UPSTREAM_HOST'  '$REWRITE_TARGET';
            sub_filter '//$UPSTREAM_HOST'       '//$REWRITE_TARGET_HOST';
            proxy_redirect https://$UPSTREAM_HOST/ '$REWRITE_TARGET/';
            proxy_redirect http://$UPSTREAM_HOST/  '$REWRITE_TARGET/';
            proxy_set_header Range \$http_range;
            proxy_set_header If-Range \$http_if_range;
            proxy_set_header If-Modified-Since \$http_if_modified_since;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_cache off;
            proxy_buffering on;
            proxy_buffer_size 16k;
            proxy_buffers 4 32k;
            proxy_busy_buffers_size 64k;
            proxy_read_timeout 60s;
            proxy_connect_timeout 10s;
            proxy_send_timeout 60s;
        }
    }
EOF
}

# ── CLI ──
case "${1:-}" in
  --show)
    generate || exit 1
    ;;
  --write)
    cfg=$(generate) || exit 1
    # 安全临时文件：root 运行时防 /tmp / 目标目录可预测文件名 + 符号链接攻击
    # nginx -t 日志放系统临时目录（mktemp -d 0700），写入用的 tmp 放 CONF_PATH 同目录
    # （同文件系统才能 mv 原子替换），trap 统一清理。
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/ghp-render.XXXXXX") || { echo "错误: mktemp 失败" >&2; exit 1; }
    trap 'rm -rf "$WORK"' EXIT
    nginxlog="$WORK/nginx-t.log"
    bak=""
    if [ -f "$CONF_PATH" ]; then
      bak="${CONF_PATH}.bak-$(date '+%Y%m%d-%H%M%S')"
      cp "$CONF_PATH" "$bak"
      echo "已备份旧配置 -> $bak"
    fi
    # 写入目标位置（conf.d 内，nginx 才会 include 它），然后 nginx -t；
    # 失败则从备份恢复（conf.d 是 http 块 include 的片段，不能 -c 单独测）
    tmp=$(mktemp "${CONF_PATH}.tmp.XXXXXX") || { echo "错误: mktemp 失败" >&2; exit 1; }
    printf '%s\n' "$cfg" > "$tmp"
    # 原子替换：把 tmp mv 到 CONF_PATH，再 nginx -t，失败恢复
    mv "$tmp" "$CONF_PATH"
    if nginx -t >"$nginxlog" 2>&1; then
      echo "nginx -t 通过"
    else
      echo "=== nginx -t 失败，恢复旧配置 ===" >&2
      cat "$nginxlog"
      if [ -n "$bak" ]; then cp "$bak" "$CONF_PATH"; else rm -f "$CONF_PATH"; fi
      rm -rf "$WORK"
      exit 1
    fi
    rm -rf "$WORK"
    if systemctl reload nginx >/dev/null 2>&1; then
      echo "已写入并 reload: $CONF_PATH"
      # 全程成功后清理时间戳备份（与 update-ips --apply 一致；失败路径保留 .bak 作回滚现场）。
      # cron 场景每天 --apply，不清会无界堆积 .bak-* 垃圾。
      # 注意：必须用 if——`[ -n "$bak" ] && rm -f` 在空 bak 时整体求值为假，
      # 作为分支末语句会让成功的 --write 以退出码 1 收场（2026-12-26 审计实测抓到）。
      if [ -n "$bak" ]; then rm -f "$bak"; fi
    else
      echo "reload 失败，尝试回滚备份" >&2
      if [ -n "$bak" ]; then cp "$bak" "$CONF_PATH"; else rm -f "$CONF_PATH"; fi
      systemctl reload nginx >/dev/null 2>&1
      exit 1
    fi
    ;;
  *)
    cat <<'HELP'
用法: bash render-config.sh {--show|--write}
  --show   打印将生成的配置（不写）
  --write  生成、nginx -t、备份旧配置、写入并 reload（失败回滚）
HELP
    exit 0
    ;;
esac
