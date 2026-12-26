#!/usr/bin/env bash
# tests/nginx-t-test.sh — 用真实 nginx（podman/docker 容器）校验 render-config 生成的各形状配置
#
# 覆盖形状（8 种）：static/off（默认）、https+自签证书、https+certbot+redirect、
#           certbot bootstrap（off+acme location）、auto upstream（桩网络产出）、
#           certbot 自定义 CERTBOT_WEBROOT、underscore/通配 server_name + redirect（审计放行形状）。
# 每个片段包进最小完整 nginx.conf 后跑容器内 `nginx -t`，并断言无 "duplicate MIME type" 告警。
#
# 用法（Linux/WSL/Git Bash + 可用容器运行时）：bash tests/nginx-t-test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE=""
for e in podman docker; do
  command -v "$e" >/dev/null 2>&1 && "$e" info >/dev/null 2>&1 && { ENGINE="$e"; break; }
done
[ -n "$ENGINE" ] || { echo "SKIP: 无可用 podman/docker（本机验证时手动跑）" >&2; exit 2; }
"$ENGINE" image exists docker.io/library/nginx:stable 2>/dev/null || "$ENGINE" pull docker.io/library/nginx:stable >/dev/null 2>&1 || { echo "SKIP: nginx 镜像不可用" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ghp-nginxt.XXXXXX"); trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1${2:+ — $2}"; FAIL=$((FAIL+1)); }

# 自签证书（真实 PEM，让 443 的 ssl_certificate 可加载）。
# 优先用 TEST_CERT_DIR / $CERT_FULLCHAIN+$CERT_PRIVKEY 预生成证书（跨 shell 稳定）；
# 否则尝试容器内 openssl；再退回宿主 openssl。
have_certs() { [ -s "$WORK/fullchain.pem" ] && [ -s "$WORK/privkey.pem" ]; }
if [ -n "${TEST_CERT_DIR:-}" ] && [ -s "$TEST_CERT_DIR/fullchain.pem" ] && [ -s "$TEST_CERT_DIR/privkey.pem" ]; then
  cp "$TEST_CERT_DIR/fullchain.pem" "$WORK/fullchain.pem"
  cp "$TEST_CERT_DIR/privkey.pem" "$WORK/privkey.pem"
else
  "$ENGINE" run --rm -v "$WORK:/w" docker.io/library/nginx:stable \
    sh -c 'umask 077 && openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
      -keyout /w/privkey.pem -out /w/fullchain.pem -subj /CN=ghp-test.example.org' >/dev/null 2>&1
  if ! have_certs && command -v openssl >/dev/null 2>&1; then
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
      -keyout "$WORK/privkey.pem" -out "$WORK/fullchain.pem" \
      -subj "/CN=ghp-test.example.org" >/dev/null 2>&1
  fi
fi
have_certs || { echo "无法获得自签证书（设 TEST_CERT_DIR 或装 openssl）" >&2; exit 1; }
chmod 644 "$WORK/privkey.pem" 2>/dev/null
# certbot 路径推导形状需要 <CERTBOT_LIVE_DIR>/<DOMAIN>/{fullchain,privkey}.pem
mkdir -p "$WORK/ghp-test.example.org"
cp "$WORK/fullchain.pem" "$WORK/privkey.pem" "$WORK/ghp-test.example.org/"

# 桩 curl：auto 形状离线产出 upstream 块（复用 regression 的 meta 数据）
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
out=""; prev=""; resolve=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  case "$a" in *:443:*) resolve="$a";; esac
  prev="$a"
done
if [ -n "$resolve" ]; then
  [ -n "$out" ] && printf '<!DOCTYPE html><html>' > "$out"
  printf '200|42|0'; exit 0
fi
cat "$STUB_META_FILE"
STUB
chmod +x "$BIN/curl"
cat > "$WORK/meta.json" <<'JSON'
{"pages":["185.199.108.153/32","185.199.111.153/32"]}
JSON

gen() { # gen <name> <env-file>
  if ! ENV_FILE="$2" LOG_FILE="$WORK/up.log" PATH="$BIN:$PATH" STUB_META_FILE="$WORK/meta.json" \
       bash "$ROOT/render-config.sh" --show > "$WORK/$1.conf" 2>"$WORK/$1.gen.err"; then
    bad "$1 生成失败" "$(head -2 "$WORK/$1.gen.err")"; return 1
  fi
  printf 'events {}\nhttp {\n' > "$WORK/full.conf"
  cat "$WORK/$1.conf" >> "$WORK/full.conf"
  printf '}\n' >> "$WORK/full.conf"
  # 容器内以同一路径挂载 WORK：配置里引用的证书路径在容器内同样可解析
  local out
  out=$("$ENGINE" run --rm -i -v "$WORK:$WORK:ro" -v "$WORK/full.conf:/etc/nginx/nginx.conf:ro" \
        docker.io/library/nginx:stable nginx -t 2>&1)
  local rc=$?
  if [ $rc -eq 0 ]; then ok "$1: 真 nginx -t 通过"
  else bad "$1: nginx -t 失败" "$(echo "$out" | grep -m1 emerg)"; return 1; fi
  if echo "$out" | grep -qi 'duplicate MIME'; then bad "$1: duplicate MIME 告警" "$(echo "$out"|grep -m1 duplicate)"
  else ok "$1: 无 duplicate MIME 告警"; fi
}

cat > "$WORK/e-static.env" <<'EOF'
LISTEN_PORT=80
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
EOF
cat > "$WORK/e-https.env" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp-test.example.org
TLS_CERT_PATH=$WORK/fullchain.pem
TLS_KEY_PATH=$WORK/privkey.pem
HTTP_TO_HTTPS_REDIRECT=off
EOF
cat > "$WORK/e-redir.env" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp-test.example.org
TLS_CERT_PATH=$WORK/fullchain.pem
TLS_KEY_PATH=$WORK/privkey.pem
HTTP_TO_HTTPS_REDIRECT=on
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$WORK
EOF
# bootstrap：off + certbot，容器里 /var/www/certbot 不一定存在 —— nginx -t 对 root
# 不存在的目录宽容（location 不在 -t 时检查），直接测
cat > "$WORK/e-boot.env" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp-test.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$WORK
EOF
cat > "$WORK/e-auto.env" <<'EOF'
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=auto
CLIENT_HTTPS_MODE=off
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
EOF
# 审计修正后的新放行形状（真 nginx 精确匹配优先于通配/_，2026-12-26 实测）
cat > "$WORK/e-underscore.env" <<EOF
SERVER_NAME=_
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp-test.example.org
TLS_CERT_PATH=$WORK/fullchain.pem
TLS_KEY_PATH=$WORK/privkey.pem
HTTP_TO_HTTPS_REDIRECT=on
EOF
cat > "$WORK/e-wild.env" <<EOF
SERVER_NAME=*.other.org
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp-test.example.org
TLS_CERT_PATH=$WORK/fullchain.pem
TLS_KEY_PATH=$WORK/privkey.pem
HTTP_TO_HTTPS_REDIRECT=on
EOF
# 第三轮新增：自定义 CERTBOT_WEBROOT（render root 必须 == 该值，非硬编码 /var/www/certbot）
mkdir -p "$WORK/custom-www"
cat > "$WORK/e-customwr.env" <<EOF
SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=off
DOMAIN=ghp-test.example.org
USE_CERTBOT=on
CERTBOT_LIVE_DIR=$WORK
CERTBOT_WEBROOT=$WORK/custom-www
EOF

echo "=== 真 nginx -t：六种 certbot/static/https/auto 形状 ==="
gen static "$WORK/e-static.env"
gen https  "$WORK/e-https.env"
gen https+certbot+redirect "$WORK/e-redir.env"
gen certbot-bootstrap "$WORK/e-boot.env"
gen auto-upstream "$WORK/e-auto.env"
gen custom-webroot "$WORK/e-customwr.env"
echo "=== 审计放行形状（_ / 通配 + redirect）==="
gen underscore-redirect "$WORK/e-underscore.env"
gen wildcard-redirect "$WORK/e-wild.env"
# 放行形状里不得出现 conflicting server name 告警（精确重复才会出）
for c in underscore-redirect wildcard-redirect; do
  printf 'events {}\nhttp {\n' > "$WORK/full-$c.conf"
  cat "$WORK/$c.conf" >> "$WORK/full-$c.conf"
  printf '}\n' >> "$WORK/full-$c.conf"
  warn=$("$ENGINE" run --rm -i -v "$WORK:$WORK:ro" -v "$WORK/full-$c.conf:/etc/nginx/nginx.conf:ro" \
         docker.io/library/nginx:stable nginx -t 2>&1 | grep -ci 'conflicting server name' || true)
  [ "$warn" = 0 ] && ok "$c: 无 conflicting server name 告警" || bad "$c: conflicting 告警 $warn 处"
done
# 内容守卫：bootstrap 不含 443；redirect 形状含 acme + return 301；全部含 proxy_ssl_verify on
grep -q 'listen 443' "$WORK/certbot-bootstrap.conf" && bad "bootstrap 无 443" || ok "bootstrap 无 443"
grep -q 'return 301' "$WORK/https+certbot+redirect.conf" && grep -q 'acme-challenge' "$WORK/https+certbot+redirect.conf" \
  && ok "redirect 形状含 301+acme" || bad "redirect 形状"
grep -q 'upstream ghpages {' "$WORK/auto-upstream.conf" && ok "auto 形状含 upstream 块" || bad "auto 形状"
# 自定义 webroot：nginx root 必须等于 CERTBOT_WEBROOT（真 nginx -t 已在上一步验证该配置合法）
if grep -q "root $WORK/custom-www; }" "$WORK/custom-webroot.conf" && ! grep -q 'root /var/www/certbot' "$WORK/custom-webroot.conf"; then
  ok "custom-webroot 形状 root == CERTBOT_WEBROOT（无硬编码残留）"
else
  bad "custom-webroot root 未联动" "$(grep -o 'root [^;]*;' "$WORK/custom-webroot.conf" | head -1)"
fi
n=$(grep -c 'proxy_ssl_verify on;' "$WORK/static.conf")
[ "$n" -ge 1 ] && ok "上游 TLS 验证保持（static=$n 处）" || bad "proxy_ssl_verify"
grep -l 'proxy_ssl_verify off' "$WORK"/static.conf "$WORK"/https.conf "$WORK"/https+certbot+redirect.conf "$WORK"/certbot-bootstrap.conf "$WORK"/auto-upstream.conf "$WORK"/custom-webroot.conf "$WORK"/underscore-redirect.conf "$WORK"/wildcard-redirect.conf >/dev/null 2>&1 \
  && bad "出现 verify off" || ok "无 proxy_ssl_verify off（全 8 形状）"

echo ""
echo "===== NGINX-T RESULT: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ]
