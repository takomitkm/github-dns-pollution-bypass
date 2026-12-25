#!/usr/bin/env bash
# github-pages-update-ips.sh — GitHub Pages 上游 IP 自动发现、验证与更新
#
# 用法：
#   bash github-pages-update-ips.sh --check            只发现+验证，不写入配置（dry-run）
#   bash github-pages-update-ips.sh --apply            发现+验证，通过后更新 nginx 配置
#   bash github-pages-update-ips.sh --current          显示当前配置里的上游 IP
#   bash github-pages-update-ips.sh --validate-once    用当前配置验证现有上游（故障排查）
#
# 设计要点（对应任务书 Phase 2）：
#   - 从 https://api.github.com/meta 的 pages 字段读 IPv4 CIDR（仅 /32），不混入 web/api/git。
#   - 对每个候选做完整验证：TCP 443 可连 + SNI 正确 + TLS 证书链验证 + 证书主机名验证 +
#     HTTP Host 请求目标站 + 返回内容符合预期（200 且为 HTML）。
#   - 不以 ping / 纯 TCP 连接作为可用依据。
#   - 只有全部验证通过的 IP 才会写入；更新前备份；nginx -t 失败则回滚；更新失败不覆盖现有。
#   - 日志记录时间、结果、失败原因（/var/log/github-pages-proxy/update.log）。
#
# 环境变量（有默认值，通常无需改）：
#   ENV_FILE       .env 路径（默认 .env；读取 UPSTREAM_HOST 作为验证目标站点）
#   SITE           目标 GitHub Pages 域名。优先级：显式 SITE > .env 的 UPSTREAM_HOST
#                  > 兜底默认 takomitkm.github.io。与 render-config 共用 UPSTREAM_HOST，
#                  避免换站点后两套域名配置脱节。
#   CONF           目标 nginx 配置文件（默认 /etc/nginx/conf.d/github-pages-proxy.conf）
#   META_URL       GitHub /meta 端点（默认 https://api.github.com/meta）
#   LOG_FILE       日志文件（默认 /var/log/github-pages-proxy/update.log）
#   VALIDATE_HTTP  验证用的 HTTP 状态码判定（默认 200）
set -uo pipefail

ENV_FILE="${ENV_FILE:-.env}"
CONF="${CONF:-/etc/nginx/conf.d/github-pages-proxy.conf}"
META_URL="${META_URL:-https://api.github.com/meta}"
LOG_FILE="${LOG_FILE:-/var/log/github-pages-proxy/update.log}"
VALIDATE_HTTP="${VALIDATE_HTTP:-200}"
TIMEOUT_CONNECT="${TIMEOUT_CONNECT:-8}"
TIMEOUT_TOTAL="${TIMEOUT_TOTAL:-15}"

# 从 .env 读 UPSTREAM_HOST（逐行 KEY=VALUE，忽略注释/空行；与 render-config.sh 同规则）
ENV_UPSTREAM_HOST=""
if [ -f "$ENV_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%$'\r'}"
    case "$line" in ''|'#'*) continue;; esac
    key="${line%%=*}"; val="${line#*=}"
    val="${val%\"}"; val="${val#\"}"
    [ "$key" = UPSTREAM_HOST ] && ENV_UPSTREAM_HOST="$val"
  done < "$ENV_FILE"
fi
SITE="${SITE:-${ENV_UPSTREAM_HOST:-takomitkm.github.io}}"

# 安全临时目录：0700 + mktemp 随机名（root 运行时防 /tmp 可预测文件名/符号链接攻击）
# 本脚本所有临时文件都放这里，trap 统一清理
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ghp-update-ips.XXXXXX") || { echo "错误: mktemp 失败" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

# 日志走 stderr，stdout 只留给结果（IP 列表），便于调用方解析
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE" >&2; }

# ---- 1. 从 /meta 提取 Pages IPv4（仅 /32，转成裸 IP）----
fetch_pages_ips() {
  local raw ips
  raw=$(curl -fsS --connect-timeout 10 -m 20 "$META_URL" 2>/dev/null) || {
    log "ERROR: 无法获取 $META_URL（GitHub API 不可用）"
    return 1
  }
  # python3 解析 JSON，只取 pages 里 IPv4 /32 的地址部分
  ips=$(printf '%s' "$raw" | python3 -c '
import json, sys, ipaddress
try:
    d = json.load(sys.stdin)
except Exception as e:
    sys.exit("JSON parse fail: %s" % e)
out = []
for cidr in d.get("pages", []):
    try:
        n = ipaddress.ip_network(cidr, strict=False)
    except Exception:
        continue
    if n.version == 4 and n.prefixlen == 32:
        out.append(str(n.network_address))
# 去重保序
seen = set(); res = []
for ip in out:
    if ip not in seen:
        seen.add(ip); res.append(ip)
print(" ".join(res))
' 2>/dev/null) || {
    log "ERROR: pages 字段解析失败"
    return 1
  }
  if [ -z "$ips" ]; then
    log "ERROR: pages 字段无 IPv4 /32"
    return 1
  fi
  echo "$ips"
}

# ---- 2. 单个 IP 完整验证（六步）----
# 返回 0 通过，非 0 失败；失败原因写入全局 VALIDATE_REASON
VALIDATE_REASON=""
validate_ip() {
  local ip="$1"
  local out code size ssl_ver doctype rc body
  VALIDATE_REASON=""
  body=$(mktemp "$WORK/body.XXXXXX")
  # 抓完整响应，ssl_verify_result 0 = 证书链 + 主机名验证通过
  out=$(curl -sS --resolve "$SITE:443:$ip" \
        --connect-timeout "$TIMEOUT_CONNECT" -m "$TIMEOUT_TOTAL" \
        -o "$body" \
        -w "%{http_code}|%{size_download}|%{ssl_verify_result}" \
        "https://$SITE/" 2>&1)
  rc=$?
  if [ $rc -ne 0 ]; then
    # reason 只取第一行错误摘要（curl 错误详情/尾部 -w 输出不纳入）
    VALIDATE_REASON="$(printf '%s' "$out" | grep -iE 'curl: [0-9]+' | head -1)"
    [ -z "$VALIDATE_REASON" ] && VALIDATE_REASON="curl 失败($rc)"
    rm -f "$body"
    return 1
  fi
  IFS='|' read -r code size ssl_ver <<< "$out"
  doctype=$(grep -ciE '<!doctype html|<html' "$body" 2>/dev/null || true)
  rm -f "$body"
  # 六步：1 TCP 443(implicit via curl success) 2 SNI 3 证书链 4 主机名(ssl_ver==0) 5 Host 请求 6 内容
  if [ "$ssl_ver" != "0" ]; then
    VALIDATE_REASON="TLS 证书验证失败(ssl_verify=$ssl_ver)"
    return 1
  fi
  if [ "$code" != "$VALIDATE_HTTP" ]; then
    VALIDATE_REASON="HTTP 状态非 $VALIDATE_HTTP (got $code)"
    return 1
  fi
  if [ "$doctype" -lt 1 ]; then
    VALIDATE_REASON="内容非 HTML（不似 Pages 首页）"
    return 1
  fi
  return 0
}

# ---- 3. 当前配置里的上游 IP ----
current_upstream() {
  [ -f "$CONF" ] || { echo ""; return; }
  grep -oE 'proxy_pass https://[0-9.]+' "$CONF" 2>/dev/null | grep -oE '[0-9.]+$' | head -1
}

# ---- 4. 主流程：发现 + 验证，返回通过的 IP 列表 ----
discover_and_validate() {
  local candidates passed failed ip
  candidates=$(fetch_pages_ips) || return 1
  log "发现候选 Pages IPv4: $candidates"
  passed=""
  failed=""
  for ip in $candidates; do
    if validate_ip "$ip"; then
      passed="$passed $ip"
      log "  验证通过: $ip"
    else
      failed="$failed $ip($VALIDATE_REASON)"
      log "  验证失败: $ip — $VALIDATE_REASON"
    fi
  done
  passed="${passed# }"
  if [ -z "$passed" ]; then
    log "ERROR: 无候选 IP 通过验证（失败: $failed）"
    return 1
  fi
  log "通过验证: $passed"
  echo "$passed"
}

# ---- 5. 写入配置（把 proxy_pass 的 IP 替换为第一个通过 IP；多 IP 用 upstream 轮询见生成脚本）----
# 这里支持多 IP：若通过多个，生成 upstream 块轮询。但 nginx upstream + proxy_ssl_name
# 需要单独处理——本函数写入单 IP（主用），多 IP 故障切换由生成脚本处理。
write_config_ip() {
  local new_ip="$1"
  [ -f "$CONF" ] || { log "ERROR: $CONF 不存在"; return 1; }
  # 备份
  local bak="${CONF}.bak-$(date '+%Y%m%d-%H%M%S')"
  cp "$CONF" "$bak" || { log "ERROR: 备份失败"; return 1; }
  log "已备份 -> $bak"
  # 替换 proxy_pass 的 IP（保持 https:// 前缀与其余配置不变）
  if grep -qE 'proxy_pass https://[0-9.]+' "$CONF"; then
    sed -i -E "s|proxy_pass https://[0-9.]+|proxy_pass https://$new_ip|" "$CONF"
  else
    log "ERROR: 未找到 proxy_pass https://IP 模式，不覆盖"
    return 1
  fi
  # nginx -t，失败回滚
  local nginxlog
  nginxlog=$(mktemp "$WORK/nginx-t.XXXXXX")
  if nginx -t >"$nginxlog" 2>&1; then
    log "nginx -t 通过"
    rm -f "$nginxlog"
  else
    log "ERROR: nginx -t 失败，回滚 $bak"
    cp "$bak" "$CONF"
    cat "$nginxlog"
    rm -f "$nginxlog"
    return 1
  fi
  # reload
  if systemctl reload nginx >/dev/null 2>&1; then
    log "nginx reload 成功"
  else
    log "ERROR: nginx reload 失败，回滚 $bak"
    cp "$bak" "$CONF"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1
    return 1
  fi
  rm -f "$bak"  # 成功后清理备份（保留最近一次？此处清理）
  return 0
}

# ---- CLI ----
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
case "${1:-}" in
  --current)
    echo "当前上游 IP: $(current_upstream)"
    ;;
  --check)
    # 失败必须非 0 退出（cron / 调用方据此判断）；stdout 只有 IP 列表，提示走 stderr
    if ! discover_and_validate; then
      echo "CHECK FAILED: 发现/验证未通过" >&2
      exit 1
    fi
    echo "" >&2
    echo "DRY-RUN: 以上 IP 通过验证（未写入配置）" >&2
    ;;
  --validate-ip)
    ip="${2:-}"
    [ -n "$ip" ] || { echo "用法: $0 --validate-ip <ip>" >&2; exit 2; }
    if validate_ip "$ip"; then
      echo "VALID: $ip"
    else
      echo "INVALID: $ip — $VALIDATE_REASON" >&2
      exit 1
    fi
    ;;
  --apply)
    # auto 模式（config 里有 upstream ghpages 块 / proxy_pass https://ghpages）：
    # 交给 render-config.sh --write 重新生成（它内部走 --check 验证 + 备份 + nginx -t + 回滚）
    if [ -f "$CONF" ] && grep -qE 'proxy_pass https://ghpages;' "$CONF" 2>/dev/null; then
      render_sh="$(dirname "$0")/render-config.sh"
      if [ -f "$render_sh" ]; then
        log "auto 模式：调用 render-config.sh --write 重新生成上游块"
        if CONF_PATH="$CONF" ENV_FILE="${ENV_FILE:-.env}" bash "$render_sh" --write; then
          log "UPDATE OK (auto)"
        else
          log "UPDATE FAILED (auto): 保留原配置"
          exit 1
        fi
      else
        log "ERROR: 找不到 render-config.sh（需与更新脚本同目录）"
        exit 1
      fi
      exit 0
    fi
    # static 模式：只替换 proxy_pass 的 IP（先 discover+validate，失败不覆盖）
    ips=$(discover_and_validate) || exit 1
    first=$(echo "$ips" | awk '{print $1}')
    log "写入主用 IP: $first"
    if write_config_ip "$first"; then
      log "UPDATE OK: $first"
    else
      log "UPDATE FAILED: 保留原配置"
      exit 1
    fi
    ;;
  --validate-once)
    cur=$(current_upstream)
    if [ -z "$cur" ]; then
      echo "无当前上游（auto 模式为 upstream 块；改用 --check）" >&2
      exit 1
    fi
    if validate_ip "$cur"; then
      echo "当前上游 $cur 验证通过"
    else
      echo "当前上游 $cur 验证失败: $VALIDATE_REASON" >&2
      exit 1
    fi
    ;;
  *)
    echo "用法: $0 {--check|--apply|--current|--validate-once|--validate-ip <ip>}"
    echo "  --check              发现+验证，不写入（dry-run）"
    echo "  --apply              发现+验证，通过后更新配置（备份+nginx -t+回滚保护）"
    echo "  --current            显示当前配置上游 IP"
    echo "  --validate-once      验证当前配置里的上游"
    echo "  --validate-ip <ip>   单独验证一个候选 IP"
    exit 0
    ;;
esac
