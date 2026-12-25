#!/usr/bin/env bash
# setup-certbot.sh — 可选：用 Certbot + Let's Encrypt 为 DOMAIN 申请/续期证书（HTTP-01 webroot）
#
# 前置条件：
#   .env 里 USE_CERTBOT=on、DOMAIN=<你的域名>
#   DNS 已把 DOMAIN 解析到本机公网 IP；云安全组/防火墙放行 80
#   已用 render-config.sh --write 生成含 acme-challenge location 的 nginx 配置
#     （USE_CERTBOT=on 时 render-config 会在 80 server 块里加
#      location ^~ /.well-known/acme-challenge/ { root /var/www/certbot; }）
#
#   首次签发（bootstrap）：允许 CLIENT_HTTPS_MODE=off —— 此时只上带 acme-challenge
#   location 的 80 配置（不开 443，也就不要求证书存在），HTTP-01 验证走 80 端口。
#   拿到证书后再置 CLIENT_HTTPS_MODE=on 重新 render-config --write，443 生效。
#   续期/稳态：CLIENT_HTTPS_MODE=on 亦可，行为不变。
#
# 用法：
#   bash setup-certbot.sh --install   安装 certbot（仅显式调用时安装，不会隐式装）
#   bash setup-certbot.sh --issue     申请证书并写入 deploy-hook（仅续期时 reload nginx）
#   bash setup-certbot.sh --status    查看证书状态
#
# 设计要点（对应任务书 Phase 3 证书管理）：
#   - 仅在用户启用 HTTPS 且配置了域名时才会被用到/安装。
#   - HTTP-01 webroot 验证，不依赖 certbot 的 nginx 插件改我们的配置。
#   - 续期：Debian certbot 包自带 certbot.timer；--deploy-hook 续期成功后 reload nginx。
#   - --keep-until-expiring：已有有效证书不覆盖；用户自备证书绝不触碰。
#   - 续期失败：certbot 保留旧证书，nginx 继续用旧证书服务，不会破坏现有 HTTPS。
set -uo pipefail

ENV_FILE="${ENV_FILE:-.env}"
WEBROOT="${WEBROOT:-/var/www/certbot}"

# ── 读 .env（只读需要的变量）──
if [ -f "$ENV_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%$'\r'}"
    case "$line" in ''|'#'*) continue;; esac
    key="${line%%=*}"; val="${line#*=}"
    val="${val%\"}"; val="${val#\"}"
    case "$key" in
      CLIENT_HTTPS_MODE) CLIENT_HTTPS_MODE="$val";;
      DOMAIN) DOMAIN="$val";;
      USE_CERTBOT) USE_CERTBOT="$val";;
      TLS_CERT_PATH) TLS_CERT_PATH="$val";;
      TLS_KEY_PATH) TLS_KEY_PATH="$val";;
      CERTBOT_EMAIL) CERTBOT_EMAIL="$val";;
      CERTBOT_LIVE_DIR) CERTBOT_LIVE_DIR="$val";;
    esac
  done < "$ENV_FILE"
fi

CLIENT_HTTPS_MODE="${CLIENT_HTTPS_MODE:-off}"
DOMAIN="${DOMAIN:-}"
USE_CERTBOT="${USE_CERTBOT:-off}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
CERTBOT_LIVE_DIR="${CERTBOT_LIVE_DIR:-/etc/letsencrypt/live}"

die() { echo "错误: $*" >&2; exit 1; }

# ── 守卫：未启用 HTTPS/Certbot 或没域名，直接拒绝 ──
case "${1:-}" in
  --install|--issue|--status) ;;
  *) echo "用法: $0 {--install|--issue|--status}"; exit 0;;
esac

[ -n "$DOMAIN" ] || die "DOMAIN 未配置（需在 .env 设置）"
[ "$USE_CERTBOT" = on ] || die "USE_CERTBOT 不是 on，拒绝操作"
case "$CLIENT_HTTPS_MODE" in
  on|off) ;;
  *) die "CLIENT_HTTPS_MODE 必须是 on 或 off（got '$CLIENT_HTTPS_MODE'）";;
esac
# CLIENT_HTTPS_MODE=off 是合法的首次签发（bootstrap）状态：HTTP-01 只依赖 80 端口，
# 不要求 443 已在跑。显式 opt-in 由上面的 USE_CERTBOT=on 把关，不再额外拒绝 off。
# 用户自备证书时不要用 Certbot 覆盖
if [ -n "${TLS_CERT_PATH:-}" ] && [ -n "${TLS_KEY_PATH:-}" ]; then
  die "已配置自定义 TLS_CERT_PATH/TLS_KEY_PATH（自备证书），不覆盖；如要用 Certbot 请清空这两项"
fi

case "${1}" in
  --install)
    command -v certbot >/dev/null 2>&1 && { echo "certbot 已安装: $(certbot --version 2>&1)"; exit 0; }
    echo "安装 certbot（Debian 官方包）..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y certbot || die "certbot 安装失败"
    echo "certbot 已安装: $(certbot --version 2>&1)"
    ;;
  --issue)
    command -v certbot >/dev/null 2>&1 || die "certbot 未安装，先跑 bash setup-certbot.sh --install"
    mkdir -p "$WEBROOT/.well-known/acme-challenge"
    # 让 webroot 可被 nginx worker 读
    chmod -R 755 "$WEBROOT"
    email_args=(--register-unsafely-without-email)
    if [ -n "$CERTBOT_EMAIL" ]; then
      email_args=(--email "$CERTBOT_EMAIL")
    fi
    echo "申请证书: $DOMAIN (HTTP-01 webroot $WEBROOT)"
    certbot certonly --webroot -w "$WEBROOT" -d "$DOMAIN" \
      --non-interactive --agree-tos "${email_args[@]}" \
      --keep-until-expiring \
      --deploy-hook "systemctl reload nginx" \
      || die "certbot certonly 失败（检查 DNS 指向、80 端口可达、acme-challenge location 是否生效）"
    echo "证书位置: $CERTBOT_LIVE_DIR/$DOMAIN/fullchain.pem"
    if [ "$CLIENT_HTTPS_MODE" != on ]; then
      echo "下一步（首次签发）：在 .env 置 CLIENT_HTTPS_MODE=on，再运行 render-config.sh --write 启用 443（证书路径留空即自动推导 Certbot live 目录）"
    else
      echo "下一步：确认 TLS_CERT_PATH/TLS_KEY_PATH 留空（render-config 自动推导 $CERTBOT_LIVE_DIR/$DOMAIN/fullchain.pem + privkey.pem），运行 render-config.sh --write"
    fi
    ;;
  --status)
    command -v certbot >/dev/null 2>&1 || die "certbot 未安装"
    certbot certificates 2>&1
    ;;
esac
