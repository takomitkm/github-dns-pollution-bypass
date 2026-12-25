#!/usr/bin/env bash
# test-github-pages-proxy.sh — 从本机验证 GitHub Pages 反向代理（公网 80 端口）
# 用法：bash test-github-pages-proxy.sh
# 前提：华为云安全组已放行 80。若安全组未放行，本脚本会输出 TIMEOUT 并提示。
set -uo pipefail
PUB_IP="139.9.101.203"

echo "===== 本机端到端验证：http://$PUB_IP/ ====="
curl -sS -o /tmp/ghp-test-home.html -w "HTTP %{http_code} | size %{size_download} | time %{time_total}s\n" \
  --connect-timeout 10 -m 20 "http://$PUB_IP/" 2>&1 \
  || echo "TIMEOUT/FAIL — 安全组可能未放行 80（见 DEPLOYMENT.md §8.2）"

if [ -s /tmp/ghp-test-home.html ]; then
  echo "--- 残留 takomitkm.github.io 检查（应为 0）---"
  grep -oE 'takomitkm\.github\.io' /tmp/ghp-test-home.html | wc -l
fi

echo ""
echo "===== 二级页面 ====="
for u in /about/ /archives/ /atom.xml /manifest.json; do
  code=$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 8 -m 15 "http://$PUB_IP$u" 2>/dev/null)
  echo "$u -> HTTP $code"
done

echo ""
echo "===== 资源 ====="
for u in /asset/css/style.css /asset/js/main.js /asset/img/icon.small.png; do
  code=$(curl -sS -o /dev/null -w "%{http_code} type=%{content_type}" --connect-timeout 8 -m 15 "http://$PUB_IP$u" 2>/dev/null)
  echo "$u -> $code"
done

echo ""
echo "===== 404 与重定向 ====="
echo "404: $(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 8 -m 15 "http://$PUB_IP/nope-404" 2>/dev/null)"
echo "301 Location: $(curl -sSI --connect-timeout 8 -m 15 "http://$PUB_IP/about" 2>/dev/null | grep -i '^location:' | tr -d '\r')"
