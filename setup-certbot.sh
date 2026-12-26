#!/usr/bin/env bash
# setup-certbot.sh — 可选：用 Certbot + Let's Encrypt 为 DOMAIN 申请/续期证书（HTTP-01 webroot）
#
# 前置条件：
#   .env 里 USE_CERTBOT=on、DOMAIN=<你的域名>
#   DNS 已把 DOMAIN 解析到本机公网 IP；云安全组/防火墙放行 80
#   已用 render-config.sh --write 生成含 acme-challenge location 的 nginx 配置
#     （USE_CERTBOT=on 时 render-config 会在 80 server 块里加
#      location ^~ /.well-known/acme-challenge/ { root $CERTBOT_WEBROOT; }）
#
#   Webroot 与 render-config 走同一个 .env 键 CERTBOT_WEBROOT（默认 /var/www/certbot），
#   保证「Certbot 写入目录 == Nginx 实际提供目录」。不接受裸 WEBROOT= 环境变量旁路。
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
#   - webroot 权限（2026-12-26 第三轮修复）：**绝不递归 chmod**。只补建缺失的
#     .well-known/acme-challenge 链目录并对「本脚本新建的目录」设 755；
#     对已存在的链目录只校验「others 可穿越」（nginx worker 读得到 challenge），
#     不满足就拒绝并给出人工提示——用户已有文件/目录的权限零触碰。
#   - 续期：Debian certbot 包自带 certbot.timer；--deploy-hook 续期成功后 reload nginx。
#   - --keep-until-expiring：已有有效证书不覆盖；用户自备证书绝不触碰
#     （TLS_CERT_PATH/TLS_KEY_PATH 任一非空即拒绝：双配=自备，单配=配置不完整）。
#   - 续期失败：certbot 保留旧证书，nginx 继续用旧证书服务，不会破坏现有 HTTPS。
set -uo pipefail

ENV_FILE="${ENV_FILE:-.env}"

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
      CERTBOT_WEBROOT) CERTBOT_WEBROOT="$val";;
    esac
  done < "$ENV_FILE"
fi

CLIENT_HTTPS_MODE="${CLIENT_HTTPS_MODE:-off}"
DOMAIN="${DOMAIN:-}"
USE_CERTBOT="${USE_CERTBOT:-off}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
CERTBOT_LIVE_DIR="${CERTBOT_LIVE_DIR:-/etc/letsencrypt/live}"
TLS_CERT_PATH="${TLS_CERT_PATH:-}"
TLS_KEY_PATH="${TLS_KEY_PATH:-}"
# 单一配置源：与 render-config.sh 的 D_CERTBOT_WEBROOT 同默认、同 .env 键
WEBROOT="${CERTBOT_WEBROOT:-/var/www/certbot}"

die() { echo "错误: $*" >&2; exit 1; }

# ensure_challenge_dir — 只补建 HTTP-01 需要的目录，且只对「本脚本新建的目录」设权限。
# 绝不 chmod -R：webroot 内用户已有目录/文件的权限一律不动（2026-12-26 第三轮修复）。
# 边界从 CERTBOT_WEBROOT 本身起（webroot 之外的祖先目录属系统管理，本脚本既不
# chmod 也不要求可穿越）。nginx worker（www-data）要读到
# <webroot>/.well-known/acme-challenge/<token>，webroot 及其下链上目录需要
# others 位 r-x（worker 既非属主也非同组）。已存在但不可穿越 → 拒绝 + 人工提示：
# 擅自放开用户已有目录，与递归 chmod 同样是越权改动。新建目录归本脚本，设 755。
ensure_challenge_dir() {
  local wr="${WEBROOT%/}"
  [ -n "$wr" ] || wr="/"
  local target="$wr/.well-known/acme-challenge"
  local path="$wr"
  local part
  # webroot 自身
  if [ ! -e "$path" ]; then
    mkdir -p "$path" || die "无法创建目录 $path"
    chmod 755 "$path" || die "无法设置目录权限 $path"
  else
    _require_traversable "$path"
  fi
  # webroot 之下的两级 challenge 目录
  for part in .well-known acme-challenge; do
    path="$path/$part"
    if [ ! -e "$path" ]; then
      mkdir "$path" || die "无法创建目录 $path"
      chmod 755 "$path" || die "无法设置目录权限 $path"
    else
      _require_traversable "$path"
    fi
  done
  [ -d "$target" ] || die "challenge 目录未就位: $target"
}

# _require_traversable — 目录存在但 others 无 r-x 时拒绝。
# 判定用 mode 末位（others 三位）∈ {5,7}；先校验 stat 输出是 3-4 位八进制，
# 防止 stat 异常输出把算术测试搞成恒真/恒假（2026-12-26 第三轮实测：cygwin 下
# `8#` 表达式对空/非八进制输入直接报错）。
_require_traversable() {
  local p="$1" omode
  [ -d "$p" ] || die "webroot 链上存在非目录对象: $p（拒绝继续，不做任何权限改动）"
  omode=$(stat -c '%a' "$p" 2>/dev/null) || die "无法读取目录权限: $p"
  case "$omode" in
    [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
    *) die "无法解析目录权限: $p (stat 输出 '$omode')";;
  esac
  case "${omode: -1}" in
    5|7) ;;
    *) die "webroot 链目录不允许 nginx worker 读取: $p (mode=$omode)。请人工处理（普通目录可 chmod a+rX $p）后重试；本脚本不会自动修改你已有目录的权限。";;
  esac
}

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
# 用户自备证书时不要用 Certbot 覆盖（2026-12-26 第三轮修复：分别判断，杜绝半配置）：
#   - 双配 → 自备证书，拒绝覆盖；
#   - 单配 → 证书配置不完整（多半是笔误/漏填），拒绝并点名缺哪半；
#   - 皆空 → 允许 Certbot。
if [ -n "$TLS_CERT_PATH" ] && [ -n "$TLS_KEY_PATH" ]; then
  die "已配置自定义 TLS_CERT_PATH/TLS_KEY_PATH（自备证书），不覆盖；如要用 Certbot 请清空这两项"
fi
if [ -n "$TLS_CERT_PATH" ] || [ -n "$TLS_KEY_PATH" ]; then
  if [ -z "$TLS_KEY_PATH" ]; then die "TLS 证书配置不完整：TLS_CERT_PATH 已填但 TLS_KEY_PATH 为空（自备证书需成对；如要用 Certbot 请清空 TLS_CERT_PATH）"; fi
  die "TLS 证书配置不完整：TLS_KEY_PATH 已填但 TLS_CERT_PATH 为空（自备证书需成对；如要用 Certbot 请清空 TLS_KEY_PATH）"
fi
case "$WEBROOT" in
  *[[:space:]]*) die "CERTBOT_WEBROOT 不能含空白（进 nginx root 指令；got '$WEBROOT'）";;
  /*) ;;
  *) die "CERTBOT_WEBROOT 必须是绝对路径（进 nginx root 指令；got '$WEBROOT'）";;
esac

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
    ensure_challenge_dir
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
