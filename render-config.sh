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
#   REWRITE_TARGET, REWRITE_TARGET_HOST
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

CONF_PATH="${CONF_PATH:-/etc/nginx/conf.d/github-pages-proxy.conf}"
ENV_FILE="${ENV_FILE:-.env}"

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
[ -n "$SERVER_NAME" ] || fail "SERVER_NAME 不能为空"
[ -n "$UPSTREAM_HOST" ] || fail "UPSTREAM_HOST 不能为空"
[ -n "$CA_BUNDLE" ] || fail "CA_BUNDLE 不能为空"

if [ "$UPSTREAM_IP_MODE" = static ]; then
  [ -n "$UPSTREAM_IP" ] || fail "UPSTREAM_IP_MODE=static 时 UPSTREAM_IP 不能为空"
  [[ "$UPSTREAM_IP" =~ ^[0-9.]+$ ]] || fail "UPSTREAM_IP 必须为 IPv4（got '$UPSTREAM_IP'）"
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
  # 冲突检查：HTTP_TO_HTTPS_REDIRECT=on 时 80 端口有两个 server——
  # 代理 server（server_name $SERVER_NAME，排第一即默认 server）与跳转 server
  # （server_name $DOMAIN）。若 SERVER_NAME 里出现 DOMAIN 本身、或用了 `_`/通配符
  # 这类会吞掉 DOMAIN 的匹配，域名请求会先命中代理 server 而永不跳转（静默失效）。
  if [ -n "$DOMAIN" ]; then
    sn_arr=()
    IFS=' ' read -r -a sn_arr <<< "$SERVER_NAME"
    for sn in "${sn_arr[@]}"; do
      if [ "$sn" = "$DOMAIN" ]; then
        fail "HTTP_TO_HTTPS_REDIRECT=on 时 SERVER_NAME 不能包含 DOMAIN（'$DOMAIN'）：代理 server 排第一会吞掉域名请求，301 跳转永不生效。从 SERVER_NAME 移除该域名，或改用其子域名/不同名。"
      elif [ "$sn" = "_" ] || [ "$sn" = "*" ]; then
        fail "HTTP_TO_HTTPS_REDIRECT=on 时 SERVER_NAME 不能用 '$sn'（catch-all）：所有 Host 都命中代理 server，DOMAIN 的 301 跳转永不生效。"
      elif [[ "$sn" == *\** ]] && [[ "$DOMAIN" == ${sn//./\\.} ]]; then
        # 通配符名（如 *.example.org）恰好匹配 DOMAIN 时同样吞掉跳转
        fail "HTTP_TO_HTTPS_REDIRECT=on 时 SERVER_NAME 的通配项 '$sn' 会匹配 DOMAIN '$DOMAIN'：域名请求命中代理 server，301 跳转失效。把 DOMAIN 从通配范围里排除或关掉跳转。"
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
  ACME_LOCATION=""
  if [ "$USE_CERTBOT" = on ]; then
    ACME_LOCATION='        location ^~ /.well-known/acme-challenge/ { root /var/www/certbot; }'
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
      [ -n "$bak" ] && cp "$bak" "$CONF_PATH"
      rm -rf "$WORK"
      exit 1
    fi
    rm -rf "$WORK"
    if systemctl reload nginx >/dev/null 2>&1; then
      echo "已写入并 reload: $CONF_PATH"
    else
      echo "reload 失败，尝试回滚备份" >&2
      [ -n "$bak" ] && cp "$bak" "$CONF_PATH"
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
