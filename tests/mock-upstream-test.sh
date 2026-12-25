#!/usr/bin/env bash
# tests/mock-upstream-test.sh — 用本地 mock 上游验证 sub_filter 各 MIME 类型与 3xx proxy_redirect
#
# 原理：起一个本地 python HTTP mock（返回带 takomitkm.github.io 引用的
# html/css/js/xml，以及 302/307/308 响应），再用临时 nginx server（127.0.0.1 高位端口）
# 复用与生产相同的 sub_filter_types / sub_filter / proxy_redirect 规则，检查改写结果。
# 不触碰生产 nginx 配置（临时 conf 跑完即删）。
#
# 用法（在服务器上，root）：bash tests/mock-upstream-test.sh
set -uo pipefail

TMPDIR=$(mktemp -d /tmp/ghp-mock.XXXXXX)
NGINX_TMP="/etc/nginx/conf.d/zz-ghp-mock-test.conf"
MOCK_PORT=19444
NGINX_PORT=18096
PASS=0; FAIL=0

cleanup() {
  rm -f "$NGINX_TMP"
  [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null
  nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

check() { # check <desc> <actual> <expect-substr>
  if printf '%s' "$2" | grep -qF "$3"; then
    echo "  PASS: $1"; PASS=$((PASS+1))
  else
    echo "  FAIL: $1 — got: $2"; FAIL=$((FAIL+1))
  fi
}
check_not() { # check_not <desc> <actual> <forbidden-substr>
  if printf '%s' "$2" | grep -qF "$3"; then
    echo "  FAIL: $1 — still contains: $3"; FAIL=$((FAIL+1))
  else
    echo "  PASS: $1"; PASS=$((PASS+1))
  fi
}

# ── 1. mock HTTP 上游 ──
cat > "$TMPDIR/mock.py" <<'PY'
import http.server, socketserver
PAGE = {
  "/index.html": ("text/html", b'<a href="https://takomitkm.github.io/x">x</a> <img src="//takomitkm.github.io/y.png">'),
  "/style.css":  ("text/css",  b'body{background:url(https://takomitkm.github.io/bg.png)}'),
  "/app.js":     ("application/javascript", b'fetch("https://takomitkm.github.io/api");'),
  "/feed.xml":   ("application/xml", b'<link>https://takomitkm.github.io/</link>'),
}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith("/redir/"):
            code = int(self.path.split("/")[2])
            self.send_response(code)
            self.send_header("Location", "https://takomitkm.github.io/target/")
            self.end_headers(); return
        ct, body = PAGE.get(self.path, ("text/plain", b"nope"))
        self.send_response(200)
        self.send_header("Content-Type", ct)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", 19444), H) as s:
    s.serve_forever()
PY
python3 "$TMPDIR/mock.py" &
MOCK_PID=$!
sleep 0.5

# ── 2. 临时 nginx server（复用生产 sub_filter / proxy_redirect 规则）──
cat > "$NGINX_TMP" <<NGINX
server {
    listen 127.0.0.1:$NGINX_PORT;
    server_name _;
    gzip off;
    location / {
        proxy_pass http://127.0.0.1:$MOCK_PORT;
        sub_filter_once off;
        sub_filter_types text/css text/javascript application/javascript application/json application/manifest+json application/xml text/xml image/svg+xml;
        sub_filter 'https://takomitkm.github.io' 'http://139.9.101.203';
        sub_filter 'http://takomitkm.github.io'  'http://139.9.101.203';
        sub_filter '//takomitkm.github.io'       '//139.9.101.203';
        proxy_redirect https://takomitkm.github.io/ 'http://139.9.101.203/';
        proxy_redirect http://takomitkm.github.io/  'http://139.9.101.203/';
        proxy_redirect default;
    }
}
NGINX
nginx -t >/dev/null 2>&1 || { echo "无法加载临时 nginx 配置"; exit 1; }
systemctl reload nginx >/dev/null 2>&1
sleep 0.6

echo "=== sub_filter 各 MIME 类型 ==="
h=$(curl -sS "http://127.0.0.1:$NGINX_PORT/index.html" 2>/dev/null)
check "HTML 绝对 URL 改写" "$h" 'http://139.9.101.203/x'
check "HTML 协议相对改写" "$h" '//139.9.101.203/y.png'
check_not "HTML 无残留" "$h" 'takomitkm.github.io'

c=$(curl -sS "http://127.0.0.1:$NGINX_PORT/style.css" 2>/dev/null)
check "CSS 改写" "$c" 'http://139.9.101.203/bg.png'
check_not "CSS 无残留" "$c" 'takomitkm.github.io'

j=$(curl -sS "http://127.0.0.1:$NGINX_PORT/app.js" 2>/dev/null)
check "JS 改写" "$j" 'http://139.9.101.203/api'
check_not "JS 无残留" "$j" 'takomitkm.github.io'

x=$(curl -sS "http://127.0.0.1:$NGINX_PORT/feed.xml" 2>/dev/null)
check "XML 改写" "$x" 'http://139.9.101.203/'
check_not "XML 无残留" "$x" 'takomitkm.github.io'

echo "=== 3xx Location 改写 ==="
for code in 302 307 308; do
  # 用 GET 看响应头（curl -I 的 HEAD 不在 mock 支持范围）
  loc=$(curl -sS -D - -o /dev/null "http://127.0.0.1:$NGINX_PORT/redir/$code" 2>/dev/null | grep -i '^location:' | tr -d '\r')
  check "$code Location 指向代理" "$loc" 'http://139.9.101.203/target/'
  check_not "$code Location 无原域" "$loc" 'takomitkm.github.io'
done

echo ""
echo "===== MOCK TEST RESULT: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ]
