#!/usr/bin/env bash
# tests/audit-test.sh — 全仓审计第二轮补的缺口测试（2026-12-26，writing-tests 防御性审计）
#   失效族：.env 解析边角 / 校验矩阵 / 新守卫（推导畸形、注入面、端口越界）/
#           render --write 失败路径矩阵（含全新安装回滚缺口，修复前实测坏配置残留 49 行）/
#           update-ips --apply 深层路径 / 静态产物一致性（text/html 副本、CRLF、verify off）
#
# 离线可跑：curl/nginx/systemctl 用 PATH stub。与 regression-test.sh 并列，各自独立跑。
# 用法：bash tests/audit-test.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RENDER="$ROOT/render-config.sh"
UPDATER="$ROOT/github-pages-update-ips.sh"

TMPDIR="${TMPDIR:-/tmp}"; export TMPDIR
WORK=$(mktemp -d "$TMPDIR/ghp-audit.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"
STUB_LOG="$WORK/stub.log"; : > "$STUB_LOG"
PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1${2:+ — $2}"; FAIL=$((FAIL+1)); }
assert_exit() { [ "$2" = "$3" ] && ok "$1 (exit=$3)" || bad "$1" "want exit=$2 got=$3"; }
assert_msg()  { grep -qF "$3" "$2" && ok "$1" || bad "$1" "stderr missing: $3"; }
assert_file_eq() { [ -f "$2" ] && grep -qF "$3" "$2" && ok "$1" || bad "$1" "file missing/content: $3"; }
assert_absent()  { [ -e "$2" ] && bad "$1" "存在: $2" || ok "$1"; }

# ── stubs ──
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
  site="${resolve%%:443:*}"
  printf 'RESOLVE_SITE=%s\n' "$site" >> "$STUB_CALL_LOG"
  [ -n "$out" ] && printf '<!DOCTYPE html><html>' > "$out"
  if [ "${STUB_VALIDATE_FAIL:-0}" = 1 ]; then
    echo "curl: (7) Failed to connect" >&2; exit 7
  fi
  printf '%s' "${STUB_CURL_W:-200|42|0}"; exit 0
fi
if [ "${STUB_META_FAIL:-0}" = 1 ]; then echo "curl: (22) 502" >&2; exit 22; fi
cat "$STUB_META_FILE"
STUB
cat > "$BIN/nginx" <<'STUB'
#!/usr/bin/env bash
printf 'NGINX %s\n' "$*" >> "$STUB_CALL_LOG"
[ "${STUB_NGINX_T_FAIL:-0}" = 1 ] && { echo "nginx: [emerg] stub" >&2; exit 1; }
exit 0
STUB
cat > "$BIN/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'SYSTEMCTL %s\n' "$*" >> "$STUB_CALL_LOG"
[ "${STUB_RELOAD_FAIL:-0}" = 1 ] && exit 1
exit 0
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH" STUB_CALL_LOG="$STUB_LOG"
cat > "$WORK/meta.json" <<'JSON'
{"pages":["185.199.108.153/32","185.199.111.153/32"]}
JSON
export STUB_META_FILE="$WORK/meta.json" META_URL="https://stub.local/meta" LOG_FILE="$WORK/update.log"
touch "$WORK/c.pem" "$WORK/k.pem"

rshow() { ENV_FILE="$1" bash "$RENDER" --show > "$WORK/out.conf" 2> "$WORK/err.txt"; echo $?; }

echo "=== A1 .env 解析边角（render-config 与 update-ips 共用规则）==="
printf 'SERVER_NAME=203.0.113.10\r\nUPSTREAM_HOST=crlf.site.github.io\r\nUPSTREAM_IP_MODE=static\r\nUPSTREAM_IP=185.199.111.153\r\nCLIENT_HTTPS_MODE=off\r\n' > "$WORK/e-crlf.env"
assert_exit "CRLF 行尾 .env 可生成" 0 "$(rshow "$WORK/e-crlf.env")"
assert_msg  "CRLF 值不带残 \r（改写目标干净）" "$WORK/out.conf" "http://203.0.113.10'"
: > "$STUB_LOG"
ENV_FILE="$WORK/e-crlf.env" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1
grep -q '^RESOLVE_SITE=crlf.site.github.io$' "$STUB_LOG" && ok "update-ips CRLF 解析（无尾 \r 污染 SNI）" || bad "update-ips CRLF" "$(grep -m1 RESOLVE "$STUB_LOG" | cat -A | head -1)"
printf 'SERVER_NAME=203.0.113.10\nUPSTREAM_HOST="quoted.site.github.io"\nUPSTREAM_IP_MODE=static\nUPSTREAM_IP=185.199.111.153\nCLIENT_HTTPS_MODE=off\nUNKNOWN_KEY=whatever\nEMPTY_KEY=\n' > "$WORK/e-quote.env"
assert_exit "带引号/未知键/空值键的 .env 可生成" 0 "$(rshow "$WORK/e-quote.env")"
assert_msg  "双引号被剥（SNI 目标正确）" "$WORK/out.conf" "proxy_ssl_name quoted.site.github.io;"
assert_msg  "值含 = 不被截断" "$WORK/out.conf" "quoted.site.github.io"
printf 'SERVER_NAME=203.0.113.10\nUPSTREAM_HOST=\nUPSTREAM_IP_MODE=static\nUPSTREAM_IP=185.199.111.153\nCA_BUNDLE=/etc/ssl/certs/ca-certificates.crt\nCLIENT_HTTPS_MODE=off\n' > "$WORK/e-emptyhost.env"
# 契约：.env 里 UPSTREAM_HOST 显式空 = 未填 → 按"所有项都有默认值"回退默认，不报错
rc=$(rshow "$WORK/e-emptyhost.env"); assert_exit "UPSTREAM_HOST 空值回退默认（不中止）" 0 "$rc"
assert_msg  "空值回退到默认站点" "$WORK/out.conf" "proxy_ssl_name takomitkm.github.io;"

echo "=== A2 校验矩阵（坏值逐个拒、消息点名）==="
mk() { printf '%s\n' "SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
CLIENT_HTTPS_MODE=off" "$1" > "$WORK/v.env"; rshow "$WORK/v.env"; }
# A5/A6 用的干净环境（v.env 会被 A2/A3 的坏值逐个覆盖，不能复用）
printf '%s\n' "SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
CLIENT_HTTPS_MODE=off" > "$WORK/good.env"
rc=$(mk "LISTEN_PORT=0");      assert_exit "LISTEN_PORT=0 拒绝" 1 "$rc"; assert_msg "端口下界消息" "$WORK/err.txt" "1-65535"
rc=$(mk "LISTEN_PORT=65536");  assert_exit "LISTEN_PORT=65536 拒绝" 1 "$rc"
rc=$(mk "LISTEN_PORT=65535");  assert_exit "LISTEN_PORT=65535 边界放行" 0 "$rc"
rc=$(mk "LISTEN_PORT=8080");   assert_exit "LISTEN_PORT=8080 放行" 0 "$rc"
rc=$(mk "UPSTREAM_IP_MODE=dynamic"); assert_exit "UPSTREAM_IP_MODE 非法值拒绝" 1 "$rc"
rc=$(mk "CLIENT_HTTPS_MODE=yes");    assert_exit "CLIENT_HTTPS_MODE 非法值拒绝" 1 "$rc"
rc=$(mk "USE_CERTBOT=maybe");        assert_exit "USE_CERTBOT 非法值拒绝" 1 "$rc"
rc=$(mk "HTTP_TO_HTTPS_REDIRECT=maybe"); assert_exit "HTTP_TO_HTTPS_REDIRECT 非法值拒绝" 1 "$rc"
rc=$(mk "UPSTREAM_IP=10.0.0.999");   assert_exit "UPSTREAM_IP 非法 IPv4 拒绝" 1 "$rc"
# F3 补充（第三轮倒带实测）：nginx 把 01.02.03.04 之类当**主机名**收下（-t 通过、运行时才挂），
# 前导零/空段/双点都必须拒；同时合法 IP 不误伤。
rc=$(mk "UPSTREAM_IP=01.02.03.04");   assert_exit "前导零 IP 拒绝（nginx 按主机名通过 -t）" 1 "$rc"
rc=$(mk "UPSTREAM_IP=10.0.0.");       assert_exit "空末段 IP 拒绝" 1 "$rc"
rc=$(mk "UPSTREAM_IP=10..0.1");       assert_exit "双点 IP 拒绝" 1 "$rc"
rc=$(mk "UPSTREAM_IP=185.199.111.153"); assert_exit "合法 IPv4 不误伤" 0 "$rc"

echo "=== A3 新守卫：畸形推导 / 注入面 / 单值域 ==="
rc=$(mk "SERVER_NAME=203.0.113.10 ghp.example.org"); assert_exit "多主机名+off 推导畸形 REWRITE_TARGET 拒绝" 1 "$rc"
assert_msg "点名 REWRITE_TARGET 空白" "$WORK/err.txt" "REWRITE_TARGET 不能含空白"
printf '%s\n' "SERVER_NAME=203.0.113.10 ghp.example.org
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
CLIENT_HTTPS_MODE=on
DOMAIN=ghp.example.org
TLS_CERT_PATH=$WORK/c.pem
TLS_KEY_PATH=$WORK/k.pem
REWRITE_TARGET=http://139.9.101.203:8080" > "$WORK/legit.env"
assert_exit "多主机名 + 显式单值 REWRITE_TARGET 放行（旧部署形状不误伤）" 0 "$(rshow "$WORK/legit.env")"
assert_msg "显式目标进产物" "$WORK/out.conf" "sub_filter 'https://takomitkm.github.io' 'http://139.9.101.203:8080'"
rc=$(mk "REWRITE_TARGET=http://x';return 200;"); assert_exit "单引号注入面拒绝" 1 "$rc"; assert_msg "单引号消息" "$WORK/err.txt" "不能含单引号"
rc=$(mk "UPSTREAM_HOST=foo bar.github.io");       assert_exit "UPSTREAM_HOST 含空白拒绝" 1 "$rc"
rc=$(printf '%s\n' "SERVER_NAME=203.0.113.10
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=two words.example.org
TLS_CERT_PATH=$WORK/c.pem
TLS_KEY_PATH=$WORK/k.pem" > "$WORK/wh.env"; rshow "$WORK/wh.env")
assert_exit "DOMAIN 含空格拒绝" 1 "$rc"; assert_msg "DOMAIN 单值消息" "$WORK/err.txt" "DOMAIN 必须是单个主机名"

echo "=== A4 redirect 冲突守卫修正版（真 nginx 实测：精确匹配优先于通配/_）==="
mkhttps() { printf '%s\n' "SERVER_NAME=$2
UPSTREAM_HOST=takomitkm.github.io
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
CLIENT_HTTPS_MODE=on
DOMAIN=ghp.example.org
TLS_CERT_PATH=$WORK/c.pem
TLS_KEY_PATH=$WORK/k.pem
HTTP_TO_HTTPS_REDIRECT=on" > "$WORK/rd.env"; rshow "$WORK/rd.env"; }
rc=$(mkhttps x "203.0.113.10 ghp.example.org"); assert_exit "SERVER_NAME 精确含 DOMAIN → 仍拒绝" 1 "$rc"
# F4（第三轮，真 nginx 1.30.9 实测）：server_name 大小写不敏感、先到先得。
# proxy=GHP.Example.ORG + redirect=ghp.example.org 实测 Host=ghp.example.org → 200（吞跳转），
# 所以精确同名比较必须大小写无关，否则真实冲突漏检。
rc=$(mkhttps x '203.0.113.10 GHP.Example.org'); assert_exit "大小写变体同名 → 拒绝（真 nginx 实测被吞）" 1 "$rc"
assert_msg "大小写变体也点名 DOMAIN 冲突" "$WORK/err.txt" "DOMAIN"
rc=$(mkhttps x "_");        assert_exit "SERVER_NAME=_ → 放行（实测 301 正常：精确优先于 catch-all）" 0 "$rc"
# 守卫修正不伤默认 server 结构：刚才 _ 形状的成功产物里，代理 server 必须是第一个
first_sn=$(grep -m1 'server_name' "$WORK/out.conf" | awk '{print $2}' | tr -d ';')
[ "$first_sn" = "_" ] && ok "_ 形状第一个 server 仍是代理（默认 server 语义保持）" || bad "_ 形状结构" "first server_name=$first_sn"
rc=$(mkhttps x "*.example.org"); assert_exit "通配恰好覆盖 DOMAIN → 放行（实测精确域名赢通配）" 0 "$rc"
rc=$(mkhttps x "203.0.113.10 *.other.org"); assert_exit "无关通配 → 放行" 0 "$rc"

echo "=== A5 render --write 失败路径矩阵（含全新安装回滚缺口——修复前实测坏配置残留 49 行）==="
C1="$WORK/confd1"; mkdir -p "$C1"
echo OLDKEEP > "$C1/github-pages-proxy.conf"
rc=$(STUB_NGINX_T_FAIL=1 CONF_PATH="$C1/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "有旧配置 + nginx -t 失败 → exit 1" 1 "$rc"
assert_file_eq "有旧配置 → 从备份恢复原内容" "$C1/github-pages-proxy.conf" "OLDKEEP"
C2="$WORK/confd2"; mkdir -p "$C2"   # 全新安装：目标不存在
rc=$(STUB_NGINX_T_FAIL=1 CONF_PATH="$C2/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "全新安装 + nginx -t 失败 → exit 1" 1 "$rc"
if [ -f "$C2/github-pages-proxy.conf" ]; then
  bad "全新安装失败不留坏配置（修复前此处必红：坏配置残留）" "conf 仍存在（$(wc -l <"$C2/github-pages-proxy.conf") 行）"
else
  ok "全新安装失败不留坏配置（conf.d 里没有失败产物）"
fi
C3="$WORK/confd3"; mkdir -p "$C3"
rc=$(STUB_RELOAD_FAIL=1 CONF_PATH="$C3/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "全新安装 + reload 失败 → exit 1" 1 "$rc"
[ -f "$C3/github-pages-proxy.conf" ] && bad "reload 失败同样清走坏配置" "残留" || ok "reload 失败同样清走坏配置"
C4="$WORK/confd4"; mkdir -p "$C4"; echo OLDA > "$C4/github-pages-proxy.conf"
rc=$(STUB_RELOAD_FAIL=1 CONF_PATH="$C4/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "有旧配置 + reload 失败 → exit 1" 1 "$rc"
assert_file_eq "reload 失败从备份恢复" "$C4/github-pages-proxy.conf" "OLDA"
C5="$WORK/confd5"; mkdir -p "$C5"; echo OLDB > "$C5/github-pages-proxy.conf"
rc=$(CONF_PATH="$C5/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "成功路径 exit 0" 0 "$rc"
assert_not_file() { [ -e "$2" ] && bad "$1" "存在: $2" || ok "$1"; }
bakn=$(ls "$C5" | grep -c '\.bak-' || true)
[ "$bakn" = 0 ] && ok "成功路径不留 .bak-* 垃圾（nginx -t 通过即清）" || bad "成功路径 .bak 清理" "残留 $bakn 个"
assert_file_eq "成功路径新配置在位" "$C5/github-pages-proxy.conf" "proxy_pass https://185.199.111.153;"
# 全新安装成功（无旧配置 → bak 为空）：退出码必须 0，不能被空 bak 的 && 短路污染
#（2026-12-26 审计抓到的真回归：bak 清理写成 `[ -n "$bak" ] && rm` 作分支末语句，
#  fresh install 成功路径整体 rc=1，cron 每天误报失败）
C6="$WORK/confd6"; mkdir -p "$C6"   # 不预置 conf = 全新安装
rc=$(CONF_PATH="$C6/github-pages-proxy.conf" ENV_FILE="$WORK/good.env" bash "$RENDER" --write >/dev/null 2>&1; echo $?)
assert_exit "全新安装 --write 成功 exit 0（空 bak 不污染退出码）" 0 "$rc"
assert_file_eq "全新安装配置写入" "$C6/github-pages-proxy.conf" "proxy_pass https://185.199.111.153;"
ls "$C6" | grep -q '\.bak-' && bad "全新安装不留 bak" || ok "全新安装成功无 bak 残留"

echo "=== A6 update-ips 深层路径 ==="
# --apply static 成功：stub 全绿 → CONF 的 proxy_pass 被换成新 IP、reload 被调用
CA="$WORK/ca.conf"
printf 'server {\n  location / {\n    proxy_pass https://1.2.3.4;\n  }\n}\n' > "$CA"
: > "$STUB_LOG"
rc=$(CONF="$CA" ENV_FILE="$WORK/good.env" bash "$UPDATER" --apply >/dev/null 2>&1; echo $?)
assert_exit "--apply static 成功 exit 0" 0 "$rc"
grep -q 'proxy_pass https://185.199.108.153;' "$CA" && ok "--apply static 写入第一个通过 IP" || bad "--apply 写入" "$(grep proxy_pass "$CA")"
grep -q 'SYSTEMCTL reload nginx' "$STUB_LOG" && ok "--apply 成功后 reload" || bad "--apply reload 调用"
# --apply static：验证失败 → 配置逐字节不动、exit 1
CB="$WORK/cb.conf"
printf 'server {\n  location / {\n    proxy_pass https://1.2.3.4;\n  }\n}\n' > "$CB"
md5_before=$( { md5sum "$CB" || md5 -q "$CB"; } 2>/dev/null | awk '{print $1}')
rc=$(STUB_VALIDATE_FAIL=1 CONF="$CB" ENV_FILE="$WORK/good.env" bash "$UPDATER" --apply >/dev/null 2>&1; echo $?)
assert_exit "--apply 验证失败 exit 1" 1 "$rc"
md5_after=$( { md5sum "$CB" || md5 -q "$CB"; } 2>/dev/null | awk '{print $1}')
[ -n "$md5_before" ] && [ "$md5_before" = "$md5_after" ] && ok "--apply 失败配置逐字节不变" || bad "--apply 失败保护" "before=$md5_before after=$md5_after"
# --apply static：nginx -t 失败 → sed 改动回滚
CC="$WORK/cc.conf"
printf 'server {\n  location / {\n    proxy_pass https://1.2.3.4;\n  }\n}\n' > "$CC"
rc=$(STUB_NGINX_T_FAIL=1 CONF="$CC" ENV_FILE="$WORK/good.env" bash "$UPDATER" --apply >/dev/null 2>&1; echo $?)
assert_exit "--apply nginx -t 失败 exit 1" 1 "$rc"
grep -q 'proxy_pass https://1.2.3.4;' "$CC" && ok "--apply nginx -t 失败回滚原 IP" || bad "--apply 回滚" "$(grep proxy_pass "$CC")"
# --current 解析（专用配置，不依赖前序用例副作用）
CCUR="$WORK/cur.conf"
printf 'server {\n  location / {\n    proxy_pass https://185.199.111.153;\n  }\n}\n' > "$CCUR"
cur=$(CONF="$CCUR" bash "$UPDATER" --current 2>/dev/null | grep -oE '[0-9.]+$')
[ "$cur" = "185.199.111.153" ] && ok "--current 读出配置里的 IP" || bad "--current" "got $cur"
# SITE 显式优先于 .env（联动优先级全链）
: > "$STUB_LOG"
SITE=explicit.site.github.io ENV_FILE="$WORK/e-crlf.env" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1
grep -q '^RESOLVE_SITE=explicit.site.github.io$' "$STUB_LOG" && ok "优先级：显式 SITE > .env UPSTREAM_HOST" || bad "SITE 优先级" "$(grep RESOLVE "$STUB_LOG" | head -1)"
# ENV_FILE 缺省时读 cwd 的 .env（部署目录习惯）
mkdir -p "$WORK/cwdtest"; printf 'UPSTREAM_HOST=cwd.site.github.io\n' > "$WORK/cwdtest/.env"
: > "$STUB_LOG"
(cd "$WORK/cwdtest" && ENV_FILE= LOG_FILE="$WORK/update.log" bash "$UPDATER" --validate-ip 185.199.111.153 >/dev/null 2>&1)
grep -q '^RESOLVE_SITE=cwd.site.github.io$' "$STUB_LOG" && ok "无 ENV_FILE 覆盖时读 cwd .env" || bad "cwd .env 读取" "$(grep RESOLVE "$STUB_LOG" | head -1)"

echo "=== A7 静态产物一致性（副本漂移 / 已知坑）==="
# text/html 显式副本：render 产物 + committed conf + template + deploy v1 都不该再列
for f in github-pages-proxy.conf github-pages-proxy.conf.template deploy-github-pages-proxy.sh render-config.sh; do
  if grep -nE 'sub_filter_types[^;]*text/html|^\s*text/html\s*$' "$ROOT/$f" >/dev/null 2>&1; then
    bad "$f 不应显式列 text/html（真 nginx [warn] duplicate MIME，实测坐实）" "$(grep -m1 -nE 'text/html\s*$' "$ROOT/$f")"
  else
    ok "$f 无 text/html 显式副本"
  fi
done
# 行尾：所有 .sh 与 committed 文本无 CRLF
crlf=0
for f in "$ROOT"/*.sh "$ROOT"/tests/*.sh "$ROOT"/.env.example "$ROOT"/github-pages-proxy.conf*; do
  grep -q $'\r' "$f" && { bad "CRLF 混入: $(basename "$f")"; crlf=1; }
done
[ "$crlf" = 0 ] && ok "全部脚本/配置 LF 行尾"
# 上游 TLS 验证：配置产物/模板/脚本生成的 nginx 配置里绝不出现 verify off
# （只扫会产生 nginx 配置的文件；README 是"禁止该选项"的文档语境、tests 是被测夹具，都不算实例）
voff=""
for f in github-pages-proxy.conf github-pages-proxy.conf.template deploy-github-pages-proxy.sh render-config.sh; do
  grep -nE 'proxy_ssl_verify[[:space:]]+off' "$ROOT/$f" >/dev/null 2>&1 && voff="$voff $f"
done
[ -z "$voff" ] && ok "配置产物无 proxy_ssl_verify off" || bad "配置产物出现 verify off" "$voff"
# render 实际产物也要断言（stub 下生成五形状之一，抓生成逻辑漏关）
if ENV_FILE="$WORK/good.env" bash "$RENDER" --show 2>/dev/null | grep -qE 'proxy_ssl_verify[[:space:]]+off'; then
  bad "render 产物出现 verify off"
else
  ok "render 产物无 verify off"
fi
# .env.example 的每个键必须被至少一个消费者接线（render-config 或 setup-certbot）——
# 悬空键 = 用户照 example 填了却没有任何脚本读取（静默无效配置）。
missing=""
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue;; esac
  k="${line%%=*}"
  grep -q "^      $k)" "$RENDER" && continue
  grep -q "^      $k)" "$ROOT/setup-certbot.sh" || missing="$missing $k"
done < "$ROOT/.env.example"
[ -z "$missing" ] && ok ".env.example 键全部有消费者接线（render-config ∪ setup-certbot）" || bad "example 键悬空" "$missing"
# setup-certbot 读的键也要在解析 case 里
missing2=""
for k in CLIENT_HTTPS_MODE DOMAIN USE_CERTBOT TLS_CERT_PATH TLS_KEY_PATH CERTBOT_EMAIL CERTBOT_LIVE_DIR; do
  grep -q "^      $k)" "$ROOT/setup-certbot.sh" || missing2="$missing2 $k"
done
[ -z "$missing2" ] && ok "setup-certbot 读取键接线完整" || bad "certbot 键漏接线" "$missing2"
# F7：mock 测试夹具的 sub_filter_types 与 render 产物列表必须同源（漂移=测的不是发的）
mime_list() { # 从"sub_filter_types a b c;;"形式（可能跨行）抽出排序后的类型集
  grep -m1 -oE 'sub_filter_types[[:space:]]+[^;]+;' "$1" \
    | sed -E 's/^sub_filter_types[[:space:]]+//; s/;[[:space:]]*$//' | tr -s ' \t' '\n' | grep -vE '^$' | sort | tr '\n' ' '
}
mock_list=$(mime_list "$ROOT/tests/mock-upstream-test.sh")
gen_list=$(ENV_FILE="$WORK/good.env" bash "$RENDER" --show 2>/dev/null | mime_list /dev/stdin)
if [ -n "$mock_list" ] && [ "$mock_list" = "$gen_list" ]; then
  ok "mock 夹具 MIME 列表 == render 产物列表（同源断言）"
else
  bad "sub_filter_types 夹具/产物漂移" "mock=[$mock_list] gen=[$gen_list]"
fi
# F8：T4 的固定名 grep 模式必须真的能匹配旧固定名写法（惰性模式=永远绿的假门禁）
if printf 'tmp="$CONF_PATH.tmp"\n' | grep -qE '/tmp/ghp-validate-body|/tmp/ghp-nginx-t|/tmp/render-nginx-t|\$CONF_PATH\.tmp"'; then
  ok '固定名检测模式对旧写法 $CONF_PATH.tmp 有效（非惰性）'
else
  bad '固定名检测模式惰性' '旧固定名匹配不到'
fi

echo ""
echo "===== AUDIT RESULT: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ]
