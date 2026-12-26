#!/usr/bin/env bash
# tests/regression-test.sh — 2026-12-26 修复的离线回归测试
#   P1-1 SITE 与 .env UPSTREAM_HOST 联动 / P1-2 Certbot 首次签发（bootstrap）组合
#   P2-1 --check 失败退出码 / P2-2 mktemp 安全临时文件 / P2-3 SERVER_NAME×DOMAIN 冲突校验
#   第三轮任务书（2026-12-26 晚）：T9 Certbot webroot 权限（禁 chmod -R）
#   / T10 CERTBOT_WEBROOT 单一配置源（render root == certbot -w）
#   / T11 自备证书守卫三分支 / T12 e2e 验证脚本临时文件（配合 tests/e2e-script-test.sh）
#
# 全部离线可跑：curl / certbot / nginx / systemctl 用 PATH stub 复放，
# Git Bash 与 Linux bash 均可。真实 nginx -t 验证见 tests/nginx-t-test.sh。
#
# 用法：bash tests/regression-test.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RENDER="$ROOT/render-config.sh"
UPDATER="$ROOT/github-pages-update-ips.sh"
CERTBOT_SH="$ROOT/setup-certbot.sh"

TMPDIR="${TMPDIR:-/tmp}"; export TMPDIR
WORK=$(mktemp -d "$TMPDIR/ghp-regress.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"
STUB_LOG="$WORK/stub-calls.log"; : > "$STUB_LOG"
PASS=0; FAIL=0

ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL: $1${2:+ — $2}"; FAIL=$((FAIL+1)); }
assert_exit() { [ "$2" = "$3" ] && ok "$1 (exit=$3)" || bad "$1" "want exit=$2 got=$3"; }
assert_has()  { grep -qF "$3" "$2" && ok "$1" || bad "$1" "missing: $3"; }
assert_not()  { grep -qF "$3" "$2" && bad "$1" "unexpected: $3" || ok "$1"; }
assert_msg()  { grep -qF "$3" "$2" && ok "$1" || bad "$1" "stderr missing: $3"; }

# ── stub: curl ──（/meta 从 STUB_META_FILE 复放；验证请求按 STUB_CURL_W / STUB_BAD_IP 应答）
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
printf 'CURL %s\n' "$*" >> "$STUB_CALL_LOG"
out=""; prev=""; resolve=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  case "$a" in *:443:*) resolve="$a";; esac
  prev="$a"
done
if [ -n "$resolve" ]; then
  site="${resolve%%:443:*}"; ip="${resolve##*:443:}"
  printf 'RESOLVE_SITE=%s\n' "$site" >> "$STUB_CALL_LOG"
  [ -n "$out" ] && printf '<!DOCTYPE html><html>stub</html>' > "$out"
  if [ -n "${STUB_BAD_IP:-}" ] && [ "$ip" = "$STUB_BAD_IP" ]; then
    printf '%s' "200|42|1"   # ssl_verify_result!=0：模拟证书主机名不匹配
  else
    printf '%s' "${STUB_CURL_W:-200|42|0}"
  fi
  exit 0
fi
if [ "${STUB_META_FAIL:-0}" = 1 ]; then
  echo "curl: (22) The requested URL returned error: 502" >&2
  exit 22
fi
cat "$STUB_META_FILE"
STUB
# ── stub: certbot ──（成功后在 STUB_LIVE_DIR 写假证书）
# 注意：-w webroot 路径在 MSYS/Git Bash 下会触发 path 转换、stub 内不得直接碰；
# 测试用 WEBROOT 一律传绝对 POSIX 路径（$WORK 下），此处仅记录调用。
cat > "$BIN/certbot" <<'STUB'
#!/usr/bin/env bash
printf 'CERTBOT %s\n' "$*" >> "$STUB_CALL_LOG"
[ "${STUB_CERTBOT_FAIL:-0}" = 1 ] && { echo "stub certbot failure" >&2; exit 1; }
dom=""; prev=""
for a in "$@"; do [ "$prev" = "-d" ] && dom="$a"; prev="$a"; done
if [ -n "$dom" ] && [ -n "${STUB_LIVE_DIR:-}" ]; then
  mkdir -p "$STUB_LIVE_DIR/$dom"
  echo FAKECHAIN > "$STUB_LIVE_DIR/$dom/fullchain.pem"
  echo FAKEKEY   > "$STUB_LIVE_DIR/$dom/privkey.pem"
fi
echo "----- Simulating certbot (stub) -----"
echo "Congratulations, all simulated renewals succeeded: $dom"
STUB
# ── stub: nginx / systemctl ──（--write 流程）
cat > "$BIN/nginx" <<'STUB'
#!/usr/bin/env bash
printf 'NGINX %s\n' "$*" >> "$STUB_CALL_LOG"
[ "${STUB_NGINX_T_FAIL:-0}" = 1 ] && { echo "nginx: [emerg] stub failure" >&2; exit 1; }
exit 0
STUB
cat > "$BIN/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'SYSTEMCTL %s\n' "$*" >> "$STUB_CALL_LOG"
exit 0
STUB
chmod +x "$BIN"/*

export PATH="$BIN:$PATH" STUB_CALL_LOG="$STUB_LOG"
cat > "$WORK/meta.json" <<'JSON'
{"pages":["185.199.108.153/32","185.199.109.153/32","192.168.252.154/32","2606:50c0:8000::/128"]}
JSON
export STUB_META_FILE="$WORK/meta.json"
export STUB_BAD_IP=192.168.252.154
export META_URL="https://stub.local/meta"
export LOG_FILE="$WORK/update.log"

rshow() { ENV_FILE="$1" bash "$RENDER" --show > "$WORK/out.conf" 2> "$WORK/err.txt"; echo $?; }

echo "=== T1 兼容性：默认 static/off 行为不变 ==="
cat > "$WORK/.env.static" <<'EOF'
LISTEN_PORT=80
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
EOF
assert_exit "static/off render --show 成功" 0 "$(rshow "$WORK/.env.static")"
assert_has   "static 单 IP proxy_pass"          "$WORK/out.conf" "proxy_pass https://185.199.111.153;"
assert_not   "static 模式无 upstream 块"        "$WORK/out.conf" "upstream ghpages"
assert_not   "off 模式无 443"                   "$WORK/out.conf" "listen 443"
assert_not   "USE_CERTBOT 默认 off 无 acme"     "$WORK/out.conf" "acme-challenge"
assert_has   "改写目标 http://SERVER_NAME"      "$WORK/out.conf" "sub_filter 'https://takomitkm.github.io' 'http://203.0.113.10'"
assert_has   "上游 TLS 验证保持"                "$WORK/out.conf" "proxy_ssl_verify on;"
rc=$(ENV_FILE="$WORK/.env.missing" bash "$RENDER" --show >"$WORK/out.conf" 2>/dev/null; echo $?)
assert_exit "无 .env 时全默认仍可生成" 0 "$rc"
assert_not  "默认无 443" "$WORK/out.conf" "listen 443"

echo "=== T2 P1-1：SITE 与 .env UPSTREAM_HOST 联动 ==="
cat > "$WORK/.env.autosite" <<'EOF'
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=mybrand.github.io
UPSTREAM_IP_MODE=auto
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
EOF
: > "$STUB_LOG"
assert_exit "auto render --show 成功（stub 网络）" 0 "$(rshow "$WORK/.env.autosite")"
assert_has   "upstream 含通过 IP #1"   "$WORK/out.conf" "server 185.199.108.153:443;"
assert_has   "upstream 含通过 IP #2"   "$WORK/out.conf" "server 185.199.109.153:443;"
assert_not   "验证失败的 IP 被剔除"    "$WORK/out.conf" "server 192.168.252.154:443;"
assert_has   "proxy_pass 指向 upstream" "$WORK/out.conf" "proxy_pass https://ghpages;"
if grep -q '^RESOLVE_SITE=mybrand.github.io$' "$STUB_LOG" && ! grep -q '^RESOLVE_SITE=takomitkm.github.io$' "$STUB_LOG"; then
  ok "验证目标 = UPSTREAM_HOST（mybrand），不再拿默认域名验证"
else
  bad "SITE 联动" "stub 记录: $(grep '^RESOLVE_SITE=' "$STUB_LOG" | sort -u | tr '\n' ' ')"
fi
: > "$STUB_LOG"
SITE=override.github.io ENV_FILE="$WORK/.env.autosite" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1
assert_exit "显式 SITE= 环境变量仍生效（旧接口兼容）" 0 "$?"
grep -q '^RESOLVE_SITE=override.github.io$' "$STUB_LOG" && ok "显式 SITE 优先于 .env" || bad "显式 SITE 优先" "未记录 override.github.io"
: > "$STUB_LOG"
ENV_FILE="$WORK/.env.autosite" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1
grep -q '^RESOLVE_SITE=mybrand.github.io$' "$STUB_LOG" && ok "update 脚本直跑也读 .env UPSTREAM_HOST" || bad "update 直跑读 .env" "未记录 mybrand"
: > "$STUB_LOG"
ENV_FILE="$WORK/.env.missing" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1
grep -q '^RESOLVE_SITE=takomitkm.github.io$' "$STUB_LOG" && ok "无 .env 回退默认域名（兼容旧部署）" || bad "默认回退" "未记录 takomitkm.github.io"

echo "=== T3 P2-1：--check 失败必须非 0；成功时 stdout 契约不变 ==="
rc=$(STUB_META_FAIL=1 bash "$UPDATER" --check >/dev/null 2>&1; echo $?)
assert_exit "meta 获取失败 → exit 1" 1 "$rc"
rc=$(STUB_CURL_W='200|42|1' STUB_BAD_IP= bash "$UPDATER" --check >/dev/null 2>&1; echo $?)
assert_exit "全部候选 TLS 验证失败 → exit 1" 1 "$rc"
rc=$(bash "$UPDATER" --check >"$WORK/check-stdout.txt" 2>/dev/null; echo $?)
assert_exit "部分候选通过 → exit 0" 0 "$rc"
last=$(tail -1 "$WORK/check-stdout.txt" | tr -d '\r')
expected=$(printf '185.199.108.153 185.199.109.153' | tr -d '\r')
[ "$last" = "$expected" ] \
  && ok "stdout 最后一行=空格分隔通过 IP 列表（render-config 解析契约不变）" \
  || bad "stdout 契约" "got: $last"
rc=$(bash "$UPDATER" --validate-once >/dev/null 2>&1; echo $?)
[ "$rc" != 0 ] && ok "--validate-once 无当前上游仍非 0（既有行为保持）" || bad "--validate-once" "got $rc"
rc=$(STUB_META_FAIL=1 bash "$UPDATER" --apply >/dev/null 2>&1; echo $?)
assert_exit "--apply 在 meta 失败环境仍 exit 1（既有行为保持）" 1 "$rc"

echo "=== T4 P2-2：可预测 /tmp 文件名清零，mktemp 私有目录 + 统一清理 ==="
if grep -nE '/tmp/ghp-validate-body|/tmp/ghp-nginx-t|/tmp/render-nginx-t|CONF_PATH\.tmp' "$RENDER" "$UPDATER" >"$WORK/grep.txt" 2>/dev/null; then
  bad "源码不再出现可预测 /tmp 路径" "$(cat "$WORK/grep.txt")"
else
  ok "源码不再出现可预测 /tmp 路径（含 \$CONF_PATH.tmp 固定名）"
fi
grep -qF 'mktemp -d "${TMPDIR:-/tmp}/ghp-update-ips.XXXXXX"' "$UPDATER" && ok "update 脚本 mktemp -d" || bad "mktemp -d" "update 未找到"
grep -qF 'mktemp -d "${TMPDIR:-/tmp}/ghp-render.XXXXXX"' "$RENDER" && ok "render 脚本 mktemp -d" || bad "mktemp -d" "render 未找到"
grep -qF 'mktemp "$WORK/body.XXXXXX"' "$UPDATER" && ok "验证响应体 mktemp 命名" || bad "body mktemp"
grep -qF 'mktemp "${CONF_PATH}.tmp.XXXXXX"' "$RENDER" && ok "conf 写入 tmp 随机后缀（同目录原子替换）" || bad "conf tmp mktemp"
: > "$STUB_LOG"
before=$(find "$TMPDIR" -maxdepth 1 -name 'ghp-update-ips.*' 2>/dev/null | wc -l)
ENV_FILE="$WORK/.env.autosite" bash "$UPDATER" --check >/dev/null 2>&1
if grep -qE 'CURL .*-o [^ ]*ghp-update-ips\.[A-Za-z0-9]+/body\.' "$STUB_LOG"; then
  ok "curl -o 实际写入 mktemp 私有目录"
else
  bad "curl -o 路径" "$(grep -m1 'CURL.*-o' "$STUB_LOG")"
fi
after=$(find "$TMPDIR" -maxdepth 1 -name 'ghp-update-ips.*' 2>/dev/null | wc -l)
[ "$before" = "$after" ] && ok "update 脚本退出后临时目录已清理（trap）" || bad "临时目录清理" "残留 $((after-before))"
mkdir -p "$WORK/confd"
rc=$(CONF_PATH="$WORK/confd/github-pages-proxy.conf" ENV_FILE="$WORK/.env.static" bash "$RENDER" --write >"$WORK/w.out" 2>&1; echo $?)
assert_exit "--write 成功路径 exit 0（stub nginx）" 0 "$rc"
assert_has "--write 落盘新配置" "$WORK/confd/github-pages-proxy.conf" "proxy_pass https://185.199.111.153;"
[ ! -e "$WORK/confd/github-pages-proxy.conf.tmp" ] && ok "不再产生固定名 \$CONF_PATH.tmp 残留" || bad "固定名 tmp 残留"
left=$(find "$TMPDIR" -maxdepth 1 -name 'ghp-render.*' 2>/dev/null | wc -l)
[ "$left" = 0 ] && ok "--write 成功路径渲染目录已清理" || bad "渲染目录清理" "残留 $left"
echo "OLDKEEP" > "$WORK/confd/github-pages-proxy.conf"
rc=$(STUB_NGINX_T_FAIL=1 CONF_PATH="$WORK/confd/github-pages-proxy.conf" ENV_FILE="$WORK/.env.static" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "--write nginx -t 失败 → exit 1" 1 "$rc"
assert_has "--write 失败后旧配置原样恢复" "$WORK/confd/github-pages-proxy.conf" "OLDKEEP"
left=$(find "$TMPDIR" -maxdepth 1 -name 'ghp-render.*' 2>/dev/null | wc -l)
[ "$left" = 0 ] && ok "--write 失败路径也清理（trap 生效）" || bad "失败路径清理" "残留 $left"

echo "=== T5 P1-2：Certbot bootstrap 合法 + 安全校验不放松 ==="
LIVE="$WORK/live"; mkdir -p "$LIVE"
cat > "$WORK/.env.bootstrap" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE
EOF
assert_exit "USE_CERTBOT=on + CLIENT_HTTPS_MODE=off 可生成（README 首次签发第 1 步）" 0 "$(rshow "$WORK/.env.bootstrap")"
assert_has   "bootstrap 含 acme-challenge location" "$WORK/out.conf" "location ^~ /.well-known/acme-challenge/ { root /var/www/certbot; }"
assert_not   "bootstrap 无 443（证书未到位不开 HTTPS）" "$WORK/out.conf" "listen 443"
assert_not   "bootstrap 无 ssl_certificate 指令"          "$WORK/out.conf" "ssl_certificate"
cat > "$WORK/.env.bootredir" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
HTTP_TO_HTTPS_REDIRECT=on
CERTBOT_LIVE_DIR=$LIVE
EOF
rc=$(rshow "$WORK/.env.bootredir")
assert_exit "bootstrap + HTTP_TO_HTTPS_REDIRECT=on 仍拒绝（校验保持）" 1 "$rc"
assert_msg  "拒绝原因 = redirect 需要 HTTPS" "$WORK/err.txt" "HTTP_TO_HTTPS_REDIRECT=on 需要 CLIENT_HTTPS_MODE=on"
cat > "$WORK/.env.onnocert" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=notyet.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE
EOF
rc=$(rshow "$WORK/.env.onnocert")
assert_exit "CLIENT_HTTPS_MODE=on 但证书缺失 → 仍拒绝（证书存在性校验未被删）" 1 "$rc"
assert_msg  "拒绝原因 = Certbot 证书不存在" "$WORK/err.txt" "Certbot 证书不存在"
mkdir -p "$LIVE/ghp.example.org"; echo C > "$LIVE/ghp.example.org/fullchain.pem"; echo K > "$LIVE/ghp.example.org/privkey.pem"
sed 's/^CLIENT_HTTPS_MODE=off/CLIENT_HTTPS_MODE=on/' "$WORK/.env.bootstrap" > "$WORK/.env.onafter"
assert_exit "首次签发后置 on → 生成成功（README 第 3 步）" 0 "$(rshow "$WORK/.env.onafter")"
assert_has   "443 生效"                "$WORK/out.conf" "listen 443 ssl;"
assert_has   "证书 = live fullchain"   "$WORK/out.conf" "ssl_certificate     $LIVE/ghp.example.org/fullchain.pem;"
assert_has   "私钥 = live privkey"     "$WORK/out.conf" "ssl_certificate_key $LIVE/ghp.example.org/privkey.pem;"
assert_has   "acme location 保留（续期）" "$WORK/out.conf" "acme-challenge"
assert_has   "改写目标联动 https://DOMAIN" "$WORK/out.conf" "sub_filter 'https://takomitkm.github.io' 'https://ghp.example.org'"
assert_not   "绝不出现 proxy_ssl_verify off" "$WORK/out.conf" "proxy_ssl_verify off"

echo "=== T6 P2-3：HTTP_TO_HTTPS_REDIRECT=on 的 SERVER_NAME×DOMAIN 冲突 ==="
# 2026-12-26 审计修正：真 nginx 1.30.9 实测 server_name 精确匹配优先于通配与 "_"，
# 所以只有**精确同名**才吞 301；_ 与通配形状放行（旧版误拦为假阳性）。
mkhttps() {
  cat > "$1" <<EOF
SERVER_NAME=$2
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp.example.org
TLS_CERT_PATH=$WORK/crt.pem
TLS_KEY_PATH=$WORK/key.pem
HTTP_TO_HTTPS_REDIRECT=on
EOF
}
echo C > "$WORK/crt.pem"; echo K > "$WORK/key.pem"
mkhttps "$WORK/.env.conf1" "203.0.113.10 ghp.example.org"
rc=$(rshow "$WORK/.env.conf1"); assert_exit "SERVER_NAME 含 DOMAIN → 拒绝" 1 "$rc"
assert_msg "拒绝消息点名重复域名" "$WORK/err.txt" "不能包含 DOMAIN"
mkhttps "$WORK/.env.conf2" "_"
rc=$(rshow "$WORK/.env.conf2"); assert_exit "SERVER_NAME=_ → 放行（真 nginx 实测精确域名匹配赢 catch-all，301 正常）" 0 "$rc"
mkhttps "$WORK/.env.conf3" '*.example.org'
rc=$(rshow "$WORK/.env.conf3"); assert_exit "通配覆盖 DOMAIN → 放行（实测精确 ghp.example.org 仍赢通配）" 0 "$rc"
# 放行形状的结构守卫：第一个 server 必须是代理（默认 server 语义不丢）
if ENV_FILE="$WORK/.env.conf2" bash "$RENDER" --show 2>/dev/null > "$WORK/u2.conf"; then
  fsn=$(grep -m1 'server_name' "$WORK/u2.conf" | awk '{print $2}' | tr -d ';')
  [ "$fsn" = "_" ] && ok "_ 形状代理 server 仍排第一" || bad "_ 形状结构" "first=$fsn"
fi
mkhttps "$WORK/.env.conf4" '*.other.org 203.0.113.10'
assert_exit "通配但不匹配 DOMAIN → 放行" 0 "$(rshow "$WORK/.env.conf4")"
mkhttps "$WORK/.env.conf5" "203.0.113.10"
assert_exit "SERVER_NAME 仅 IP → 放行" 0 "$(rshow "$WORK/.env.conf5")"
proxy_line=$(grep -n 'proxy_pass https://185.199.111.153;' "$WORK/out.conf" | head -1 | cut -d: -f1)
redir_line=$(grep -n 'return 301' "$WORK/out.conf" | head -1 | cut -d: -f1)
if [ -n "$proxy_line" ] && [ -n "$redir_line" ] && [ "$proxy_line" -lt "$redir_line" ]; then
  ok "代理 server 排在 301 跳转 server 之前（默认 server 不被夺走）"
else
  bad "server 顺序" "proxy@$proxy_line redir@$redir_line"
fi
sed 's/^HTTP_TO_HTTPS_REDIRECT=on/HTTP_TO_HTTPS_REDIRECT=off/' "$WORK/.env.conf1" > "$WORK/.env.conf1off"
assert_exit "redirect=off 时同名不拦（既有行为不变）" 0 "$(rshow "$WORK/.env.conf1off")"

echo "=== T7 setup-certbot 守卫与 bootstrap --issue ==="
LIVE2="$WORK/live2"; mkdir -p "$LIVE2" "$WORK/webroot"
cat > "$WORK/.env.cbboot" <<EOF
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE2
CERTBOT_WEBROOT=$WORK/webroot
EOF
cat > "$WORK/.env.cbon" <<EOF
CLIENT_HTTPS_MODE=on
DOMAIN=ghp.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE2
CERTBOT_WEBROOT=$WORK/webroot
EOF
export STUB_LIVE_DIR="$LIVE2"
: > "$STUB_LOG"
rc=$(ENV_FILE="$WORK/.env.cbboot" CERTBOT_WEBROOT="$WORK/webroot" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "bootstrap（off + USE_CERTBOT=on）--issue 通过守卫（README 第 2 步可执行）" 0 "$rc"
if grep -q 'CERTBOT certonly --webroot' "$STUB_LOG" && grep -q -- '-d ghp.example.org' "$STUB_LOG" && grep -q 'deploy-hook systemctl reload nginx' "$STUB_LOG"; then
  ok "--issue 走 HTTP-01 webroot + deploy-hook reload"
else
  bad "--issue 参数" "$(grep CERTBOT "$STUB_LOG" | tail -1)"
fi
rc=$(ENV_FILE="$WORK/.env.cbboot" STUB_CERTBOT_FAIL=1 bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "certbot 失败 → --issue exit 1" 1 "$rc"
cat > "$WORK/.env.selfcert" <<EOF
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
TLS_CERT_PATH=$WORK/crt.pem
TLS_KEY_PATH=$WORK/key.pem
EOF
rc=$(ENV_FILE="$WORK/.env.selfcert" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "自备证书 → 拒绝覆盖（守卫保持）" 1 "$rc"
cat > "$WORK/.env.coff" <<EOF
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=off
EOF
rc=$(ENV_FILE="$WORK/.env.coff" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "USE_CERTBOT=off → 仍拒绝（显式开关把关）" 1 "$rc"
rc=$(ENV_FILE="$WORK/.env.static" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "无 DOMAIN 配置 → 拒绝" 1 "$rc"
rc=$(ENV_FILE="$WORK/.env.cbon" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "稳态 CLIENT_HTTPS_MODE=on --issue 不回归（续期场景）" 0 "$rc"
cat > "$WORK/.env.bogus" <<EOF
CLIENT_HTTPS_MODE=bogus
DOMAIN=ghp.example.org
USE_CERTBOT=on
EOF
rc=$(ENV_FILE="$WORK/.env.bogus" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "CLIENT_HTTPS_MODE 非法值 → 拒绝" 1 "$rc"

echo "=== T8 端到端：README 首次签发顺序无冲突 ==="
LIVE3="$WORK/live3"
cat > "$WORK/.env.e2e" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp-e2e.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE3
CERTBOT_WEBROOT=$WORK/webroot
EOF
export STUB_LIVE_DIR="$LIVE3"
rc1=$(ENV_FILE="$WORK/.env.e2e" bash "$RENDER" --show >/dev/null 2>&1; echo $?)
rc2=$(ENV_FILE="$WORK/.env.e2e" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
[ -f "$LIVE3/ghp-e2e.example.org/fullchain.pem" ] && ok "stub 签发落盘到 CERTBOT_LIVE_DIR" || bad "签发落盘"
sed 's/^CLIENT_HTTPS_MODE=off/CLIENT_HTTPS_MODE=on/' "$WORK/.env.e2e" > "$WORK/.env.e2e2"
rc3=$(ENV_FILE="$WORK/.env.e2e2" bash "$RENDER" --show >/dev/null 2>&1; echo $?)
if [ "$rc1" = 0 ] && [ "$rc2" = 0 ] && [ "$rc3" = 0 ]; then
  ok "bootstrap render → issue → on render 全程可执行"
else
  bad "端到端顺序" "rc=$rc1/$rc2/$rc3"
fi

root_in() { sed -nE 's@.*acme-challenge/ \{ root ([^;]+); \}.*@\1@p' "$1" | head -1; }
w_in()    { sed -nE 's/^CERTBOT certonly --webroot -w ([^ ]+) .*/\1/p' "$1" | head -1; }
snap_modes() { # 目录树 mode 快照（仅 Linux 有效；Git Bash chmod 是 no-op）
  local f
  find "$1" | while IFS= read -r f; do stat -c '%a %n' "$f"; done | sort
}
case "$OSTYPE" in
  linux-gnu) POSIXMODE=1 ;;   # 真 POSIX 权限位（WSL/Linux）：全量断言
  *) POSIXMODE=0 ;;           # Git Bash/MSYS：chmod 是 no-op（目录恒报 755），权限位断言 SKIP
esac

echo "=== T9 第三轮：Certbot webroot 权限（禁 chmod -R，不动用户已有文件） ==="
# chmod 拦截桩：记录调用后透传真 chmod（Linux 上保留真实语义）
BIN9="$WORK/bin9"; mkdir -p "$BIN9"
cat > "$BIN9/chmod" <<'STUB9'
#!/usr/bin/env bash
printf 'CHMOD %s\n' "$*" >> "$STUB_CALL_LOG"
/bin/chmod "$@"
STUB9
chmod +x "$BIN9/chmod"
# 只看可执行行（排除注释）：源码注释解释"为什么不再用 chmod -R"时提到该串是正常的
if grep -vE '^[[:space:]]*#' "$CERTBOT_SH" | grep -qF 'chmod -R'; then
  bad "源码无递归 chmod（chmod -R）" "setup-certbot.sh 可执行行仍含 chmod -R"
else
  ok "源码无递归 chmod（chmod -R）"
fi
WR9="$WORK/wr9"
mkdir -p "$WR9/keepme/deep" "$WR9/.well-known"
: > "$WR9/keepme/existing.txt"; : > "$WR9/keepme/deep/nested.txt"; : > "$WR9/top.html"
if [ "$POSIXMODE" = 1 ]; then
  chmod 640 "$WR9/keepme/existing.txt"; chmod 600 "$WR9/keepme/deep/nested.txt"
  chmod 700 "$WR9/keepme"; chmod 755 "$WR9" "$WR9/.well-known"
  m9_before=$(snap_modes "$WR9")
fi
cat > "$WORK/.env.wr9" <<EOF
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE2
CERTBOT_WEBROOT=$WR9
EOF
: > "$STUB_LOG"
rc=$(PATH="$BIN9:$PATH" ENV_FILE="$WORK/.env.wr9" bash "$CERTBOT_SH" --issue >"$WORK/t9.out" 2>&1; echo $?)
assert_exit "webroot 已存在（acme 目录缺失）→ --issue 成功" 0 "$rc"
[ -d "$WR9/.well-known/acme-challenge" ] && ok "自动补建 .well-known/acme-challenge" || bad "challenge 目录未创建"
if grep -E '^CHMOD ' "$STUB_LOG" | grep -qE ' -R([[:space:]]|$)'; then
  bad "chmod 调用全部非递归" "$(grep -E ' -R' "$STUB_LOG" | head -1)"
else
  ok "chmod 调用全部非递归（无 -R）"
fi
viol=$(grep -E '^CHMOD [0-9]+ ' "$STUB_LOG" | sed 's/^CHMOD [0-9]* //' \
       | grep -vE "^$WR9/?$" | grep -vE "^$WR9/\.well-known/?$" | grep -vE "^$WR9/\.well-known/acme-challenge/?$" | head -1)
[ -z "$viol" ] && ok "chmod 仅作用于 webroot 链目录（用户内容零触碰）" || bad "chmod 越界目标" "$viol"
am=$(stat -c '%a' "$WR9/.well-known/acme-challenge")
if [ "$POSIXMODE" = 1 ]; then
  # others 位判断用末位字符（与产品 _require_traversable 同一手法）。
  # 不用 `[ 8#755 -eq 8#055 ]`：bash test 内置不把右操作数按 $(( )) 解析，
  # `8#055` 报 "integer expected" 使断言恒假（2026-12-26 WSL 实测踩中）。
  case "${am: -1}" in
    5|7) ok "acme-challenge 目录 nginx worker 可读可穿越 (mode=$am)" ;;
    *) bad "challenge 目录权限不足" "mode=$am" ;;
  esac
  m9_after=$(snap_modes "$WR9" | grep -v '\.well-known')
  [ "$(printf '%s\n' "$m9_before" | grep -v '\.well-known')" = "$(printf '%s\n' "$m9_after")" ] \
    && ok "已有文件/子目录权限逐项不变（700/640/600 保持）" \
    || bad "已有内容权限被改" "$(diff <(printf '%s\n' "$m9_before" | grep -v '\.well-known') <(printf '%s\n' "$m9_after") | head -4)"
else
  echo "  SKIP: POSIX 权限位断言（Windows chmod 无效；同断言在 WSL/Linux 全量跑）"
fi
# 危险路径：任意已有目录树整棵不得被改权限
DG="$WORK/danger"; mkdir -p "$DG/secret" "$DG/data"
: > "$DG/secret/keys.txt"; : > "$DG/data/page.html"
if [ "$POSIXMODE" = 1 ]; then
  chmod 600 "$DG/secret/keys.txt"; chmod 700 "$DG/secret"; chmod 600 "$DG/data/page.html"; chmod 755 "$DG" "$DG/data"
  dg_before=$(snap_modes "$DG")
fi
sed 's@^CERTBOT_WEBROOT=.*@CERTBOT_WEBROOT='"$DG"'@' "$WORK/.env.wr9" > "$WORK/.env.danger"
: > "$STUB_LOG"
rc=$(PATH="$BIN9:$PATH" ENV_FILE="$WORK/.env.danger" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "危险路径 webroot：--issue 仍成功" 0 "$rc"
viol=$(grep -E '^CHMOD [0-9]+ ' "$STUB_LOG" | sed 's/^CHMOD [0-9]* //' \
       | grep -vE "^$DG/?$" | grep -vE "^$DG/\.well-known/?$" | grep -vE "^$DG/\.well-known/acme-challenge/?$" | head -1)
[ -z "$viol" ] && ok "危险路径下 chmod 目标仍在 allow-list 内" || bad "危险路径 chmod 越界" "$viol"
if [ "$POSIXMODE" = 1 ]; then
  dg_after=$(snap_modes "$DG" | grep -v '\.well-known')
  [ "$dg_before" = "$dg_after" ] && ok "整棵已有目录树 mode 零变化（700 目录/600 文件保持）" \
    || bad "递归改权限回归" "$(diff <(echo "$dg_before") <(echo "$dg_after") | head -4)"
fi
# 已有目录不可穿越 → 拒绝并给出可操作提示（绝不自动放开用户目录）
HD="$WORK/hidden-root"; mkdir -p "$HD"
sed 's@^CERTBOT_WEBROOT=.*@CERTBOT_WEBROOT='"$HD"'@' "$WORK/.env.wr9" > "$WORK/.env.hidden"
if [ "$POSIXMODE" = 1 ]; then
  chmod 700 "$HD"
  : > "$STUB_LOG"
  rc=$(PATH="$BIN9:$PATH" ENV_FILE="$WORK/.env.hidden" bash "$CERTBOT_SH" --issue >/dev/null 2>"$WORK/err.txt"; echo $?)
  assert_exit "webroot others 不可穿越 → 拒绝" 1 "$rc"
  assert_msg "拒绝消息点名 worker 读取 + 人工提示" "$WORK/err.txt" "a+rX"
  grep -E "^CHMOD [0-9]+ $HD\b" "$STUB_LOG" >/dev/null && bad "不得自动放开已存在目录" || ok "已存在目录未被自动 chmod"
else
  echo "  SKIP: 不可穿越 webroot 拒绝断言（需 POSIX 权限位）"
fi
# 相对路径 webroot → 拒绝（进 nginx 配置 root 指令必须绝对）
sed 's@^CERTBOT_WEBROOT=.*@CERTBOT_WEBROOT=relative/wr@' "$WORK/.env.wr9" > "$WORK/.env.relwr"
rc=$(ENV_FILE="$WORK/.env.relwr" bash "$CERTBOT_SH" --issue >/dev/null 2>"$WORK/err.txt"; echo $?)
assert_exit "相对 CERTBOT_WEBROOT → 拒绝" 1 "$rc"
assert_msg "相对路径点名绝对要求" "$WORK/err.txt" "绝对路径"
# env 旁路已移除：裸 WEBROOT= 环境变量不再影响 certbot 参数（防与 render root 脱钩）
: > "$STUB_LOG"
rc=$(WEBROOT="$WORK/should-be-ignored" PATH="$BIN9:$PATH" ENV_FILE="$WORK/.env.wr9" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "旧 WEBROOT 环境变量入口已移除（运行仍正常）" 0 "$rc"
wused=$(w_in "$STUB_LOG")
[ "$wused" = "$WR9" ] && ok "WEBROOT env 被忽略，实际 -w 取 .env 值" || bad "WEBROOT env 仍生效" "got '$wused'"

echo "=== T10 第三轮：CERTBOT_WEBROOT 单一配置源（render root == certbot -w） ==="
WRB="$WORK/wrA"; mkdir -p "$WRB"
cat > "$WORK/.env.customwr" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$LIVE2
CERTBOT_WEBROOT=$WRB
EOF
assert_exit "自定义 CERTBOT_WEBROOT 可 render" 0 "$(rshow "$WORK/.env.customwr")"
root_conf=$(root_in "$WORK/out.conf")
[ "$root_conf" = "$WRB" ] && ok "render 的 acme root = CERTBOT_WEBROOT" || bad "render root" "got '$root_conf' want '$WRB'"
: > "$STUB_LOG"
rc=$(ENV_FILE="$WORK/.env.customwr" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "自定义 webroot --issue 成功（无需再传环境变量）" 0 "$rc"
w_arg=$(w_in "$STUB_LOG")
[ "$w_arg" = "$WRB" ] && ok "certbot -w = CERTBOT_WEBROOT" || bad "-w 参数" "got '$w_arg'"
[ -n "$w_arg" ] && [ "$w_arg" = "$root_conf" ] \
  && ok "root == -w：Certbot 写入目录与 Nginx 提供目录完全一致" || bad "root≠-w" "root='$root_conf' w='$w_arg'"
# 默认一致性：两脚本默认值都必须是 /var/www/certbot（文本对拍，避免真写 /var/www）
grep -qE 'CERTBOT_WEBROOT:-/var/www/certbot' "$CERTBOT_SH" && ok "setup-certbot 默认 /var/www/certbot" || bad "certbot 默认值"
grep -qE 'D_CERTBOT_WEBROOT=/var/www/certbot' "$RENDER" && ok "render-config 默认 /var/www/certbot" || bad "render 默认值"
assert_exit "不填 CERTBOT_WEBROOT 的 render 成功" 0 "$(rshow "$WORK/.env.bootstrap")"
[ "$(root_in "$WORK/out.conf")" = "/var/www/certbot" ] && ok "默认 root 与旧产物逐字一致" || bad "默认 root" "got '$(root_in "$WORK/out.conf")'"

echo "=== T11 第三轮：自备证书守卫三分支（bootstrap/稳态一致） ==="
for mode in off on; do
  for half in both cert key; do
    {
      echo "CLIENT_HTTPS_MODE=$mode"; echo "DOMAIN=ghp.example.org"; echo "USE_CERTBOT=on"
      echo "CERTBOT_LIVE_DIR=$LIVE2"; echo "CERTBOT_WEBROOT=$WRB"
      case "$half" in
        both) echo "TLS_CERT_PATH=$WORK/crt.pem"; echo "TLS_KEY_PATH=$WORK/key.pem";;
        cert) echo "TLS_CERT_PATH=$WORK/crt.pem";;
        key)  echo "TLS_KEY_PATH=$WORK/key.pem";;
      esac
    } > "$WORK/.env.half"
    rc=$(ENV_FILE="$WORK/.env.half" bash "$CERTBOT_SH" --issue >/dev/null 2>"$WORK/err.txt"; echo $?)
    case "$half" in
      both) assert_exit "[$mode] 双配（自备证书）→ 拒绝" 1 "$rc"; assert_msg "[$mode] 点名自备证书" "$WORK/err.txt" "自备证书" ;;
      cert) assert_exit "[$mode] 只配 TLS_CERT_PATH → 拒绝" 1 "$rc"; assert_msg "[$mode] 只配 CERT 报不完整" "$WORK/err.txt" "不完整" ;;
      key)  assert_exit "[$mode] 只配 TLS_KEY_PATH → 拒绝" 1 "$rc"; assert_msg "[$mode] 只配 KEY 报不完整" "$WORK/err.txt" "不完整" ;;
    esac
  done
done
rc=$(ENV_FILE="$WORK/.env.cbboot" bash "$CERTBOT_SH" --issue >/dev/null 2>&1; echo $?)
assert_exit "两者皆空 → 允许 Certbot（bootstrap 态，T7 已另证一次）" 0 "$rc"

echo "=== T12 第三轮：test-github-pages-proxy.sh 临时文件安全 ==="
E2E="$ROOT/test-github-pages-proxy.sh"
# 只看可执行行：脚本头部注释解释旧版坑时提到该固定名是正常文档语境
if grep -vE '^[[:space:]]*#' "$E2E" | grep -qE '/tmp/ghp-test-home\.html'; then
  bad "固定 /tmp 文件名已从可执行代码移除" "源码可执行行仍含 /tmp/ghp-test-home.html"
else
  ok "可执行代码无固定 /tmp 文件名"
fi
grep -qF 'mktemp' "$E2E" && ok "e2e 脚本用 mktemp 唯一临时文件" || bad "mktemp 缺失"
grep -qE "trap 'rm -rf" "$E2E" && ok "e2e 脚本 trap EXIT 清理" || bad "trap 缺失"
BIN12="$WORK/bin12"; mkdir -p "$BIN12"
cat > "$BIN12/curl" <<'STUB12'
#!/usr/bin/env bash
prev=""; out=""; fmt=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  [ "$prev" = "-w" ] && fmt="$a"
  prev="$a"
done
[ "${STUB_E2E_FAIL:-0}" = 1 ] && { echo "curl: (7) Failed to connect (stub)" >&2; exit 7; }
if [ -n "$out" ] && [ "$out" != /dev/null ]; then printf '%s' "${STUB_E2E_BODY:-stub}" > "$out"; fi
r="$fmt"
r="${r//\%{http_code\}/200}"; r="${r//\%{size_download\}/42}"
r="${r//\%{time_total\}/0.50}"; r="${r//\%{content_type\}/text/html}"
printf '%s' "$r"
STUB12
chmod +x "$BIN12/curl"
# 攻击面复现：旧脚本失败时会读预置的固定名旧结果（root 下 = 任意用户投毒）。
# 哨兵只在不存在时预置，测后原样回收（绝不覆盖用户已有同名文件）。
sentinel="$TMPDIR/ghp-test-home.html"; sentinel_planted=0
if [ ! -e "$sentinel" ]; then
  printf 'STALE-DATA takomitkm.github.io takomitkm.github.io' > "$sentinel"; sentinel_planted=1
fi
before=$(find "$TMPDIR" -maxdepth 1 \( -name 'ghp-e2e.*' -o -name 'ghp-test-*' \) 2>/dev/null | wc -l)
rc=$(PATH="$BIN12:$PATH" PUB_IP=192.0.2.77 STUB_E2E_FAIL=1 bash "$E2E" >"$WORK/e2e.fail.out" 2>&1; echo $?)
[ "$rc" != 0 ] && ok "网络失败 → 非 0 退出（不假装通过）" || bad "失败退出码" "rc=$rc（旧版恒 0）"
if grep -q '残留' "$WORK/e2e.fail.out"; then
  bad "失败时不得读取旧测试结果" "输出含残留检查段（读了预置旧文件）"
else
  ok "失败时不读取/不播报旧结果"
fi
after=$(find "$TMPDIR" -maxdepth 1 \( -name 'ghp-e2e.*' -o -name 'ghp-test-*' \) 2>/dev/null | wc -l)
[ "$before" = "$after" ] && ok "失败路径无临时文件残留" || bad "临时残留（失败路径）" "新增 $((after-before))"
rc=$(PATH="$BIN12:$PATH" PUB_IP=192.0.2.77 STUB_E2E_BODY='x takomitkm.github.io y' bash "$E2E" >"$WORK/e2e.ok.out" 2>&1; echo $?)
assert_exit "stub 成功路径 exit 0" 0 "$rc"
assert_has "成功路径打印 HTTP 200" "$WORK/e2e.ok.out" "HTTP 200"
after=$(find "$TMPDIR" -maxdepth 1 \( -name 'ghp-e2e.*' -o -name 'ghp-test-*' \) 2>/dev/null | wc -l)
[ "$before" = "$after" ] && ok "成功路径无临时文件残留（trap）" || bad "临时残留（成功路径）" "新增 $((after-before))"
[ "$sentinel_planted" = 1 ] && rm -f "$sentinel"
[ -e "$sentinel" ] && bad "哨兵回收失败" || ok "哨兵文件已回收（本用例自建的才删）"

echo ""
echo "===== REGRESSION RESULT: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ]
