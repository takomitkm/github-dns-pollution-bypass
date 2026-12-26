#!/usr/bin/env bash
# test-github-pages-proxy.sh — 从本机验证 GitHub Pages 反向代理（公网 80 端口）
# 用法：bash test-github-pages-proxy.sh
# 前提：云安全组已放行 80。若安全组未放行，本脚本会输出 TIMEOUT/FAIL 并以非 0 退出。
#
# 临时文件（2026-12-26 第三轮修复）：
#   - 首页正文落 mktemp 唯一目录（旧版固定 /tmp/ghp-test-home.html：可预测、
#     root 跑时可被任意本地用户预置/劫持，且失败时会读到**上一次**的旧结果假绿）；
#   - trap EXIT 统一清理，成功/失败都不留残留；
#   - curl 失败 → 立即记 FAIL 并非 0 退出，绝不读取任何旧文件。
set -uo pipefail
PUB_IP="${PUB_IP:-139.9.101.203}"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ghp-e2e.XXXXXX") || { echo "错误: mktemp 失败" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
HOME_HTML="$WORK/home.html"
FAILURES=0

echo "===== 本机端到端验证：http://$PUB_IP/ ====="
if curl -sS -o "$HOME_HTML" -w "HTTP %{http_code} | size %{size_download} | time %{time_total}s\n" \
     --connect-timeout 10 -m 20 "http://$PUB_IP/"; then
  if [ -s "$HOME_HTML" ]; then
    echo "--- 残留 takomitkm.github.io 检查（应为 0）---"
    grep -oE 'takomitkm\.github\.io' "$HOME_HTML" | wc -l
  fi
else
  echo "TIMEOUT/FAIL — 安全组可能未放行 80（见 DEPLOYMENT.md §8.2）" >&2
  FAILURES=$((FAILURES+1))
fi

echo ""
echo "===== 二级页面 ====="
for u in /about/ /archives/ /atom.xml /manifest.json; do
  code=$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 8 -m 15 "http://$PUB_IP$u" 2>/dev/null) \
    || { echo "$u -> FAIL（请求失败）"; FAILURES=$((FAILURES+1)); continue; }
  echo "$u -> HTTP $code"
done

echo ""
echo "===== 资源 ====="
for u in /asset/css/style.css /asset/js/main.js /asset/img/icon.small.png; do
  code=$(curl -sS -o /dev/null -w "%{http_code} type=%{content_type}" --connect-timeout 8 -m 15 "http://$PUB_IP$u" 2>/dev/null) \
    || { echo "$u -> FAIL（请求失败）"; FAILURES=$((FAILURES+1)); continue; }
  echo "$u -> $code"
done

echo ""
echo "===== 404 与重定向 ====="
c404=$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 8 -m 15 "http://$PUB_IP/nope-404" 2>/dev/null) \
  || { echo "404: FAIL（请求失败）"; FAILURES=$((FAILURES+1)); c404=000; }
echo "404: $c404"
loc=$(curl -sSI --connect-timeout 8 -m 15 "http://$PUB_IP/about" 2>/dev/null | grep -i '^location:' | tr -d '\r') \
  || true
echo "301 Location: ${loc:-FAIL（请求失败）}"

if [ "$FAILURES" -gt 0 ]; then
  echo ""
  echo "===== 结果：$FAILURES 项请求失败（不视为通过） =====" >&2
  exit 1
fi
echo ""
echo "===== 结果：全部请求成功 ====="
