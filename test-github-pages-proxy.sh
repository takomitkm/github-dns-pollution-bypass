#!/usr/bin/env bash
# test-github-pages-proxy.sh — 从本机验证 GitHub Pages 反向代理（公网 80 端口）
# 用法：bash test-github-pages-proxy.sh        （PUB_IP=<ip> 可覆盖目标）
# 前提：云安全组已放行 80。
#
# 契约（2026-12-26 第四轮收紧）：
#   - 严格 HTTP 断言（旧版只看 curl 退出码，curl 对 404/500 返回 0 → 曾把整站 404
#     误报为"全部请求成功"）：
#       首页 /            → 必须 200 + 正文非空 + takomitkm.github.io 残留 == 0
#       二级页面 4 个     → 必须 200
#       静态资源 3 个     → 必须 200
#       /nope-404         → 必须 404（透传，不是 nginx 自己的 200/404 页错形状）
#       /about（无斜杠）  → 必须 301 且 Location 以 http://$PUB_IP 开头、不含上游域名
#   - 任一请求失败/状态不符/正文断言不过 → 失败计数 +1；全部通过才 exit 0。
# 临时文件（第三轮修复保持）：
#   - 首页正文落 mktemp 唯一目录（不用可预测的 /tmp/ghp-test-home.html），
#     trap EXIT 统一清理；请求失败绝不读取任何旧结果。
set -uo pipefail
PUB_IP="${PUB_IP:-139.9.101.203}"
[ -n "$PUB_IP" ] || { echo "错误: PUB_IP 不能为空" >&2; exit 1; }
UPSTREAM_LITERAL="takomitkm.github.io"
UPSTREAM_REGEX='takomitkm\.github\.io'

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ghp-e2e.XXXXXX") || { echo "错误: mktemp 失败" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
HOME_HTML="$WORK/home.html"
FAILURES=0

expect() { # expect <描述> <实际> <期望>
  if [ "$2" = "$3" ]; then
    echo "PASS: $1 ($3)"
  else
    echo "FAIL: $1 want=$3 got=${2:-<请求失败>}" >&2
    FAILURES=$((FAILURES+1))
  fi
}

# fetch <path> <outfile|->：成功打印 HTTP 状态码（curl 失败返回 1，绝不伪造 0）
fetch() {
  local path="$1" out="$2" code=""
  if [ "$out" = "-" ]; then
    code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 -m 15 "http://$PUB_IP$path" 2>/dev/null) || return 1
  else
    code=$(curl -sS -o "$out" -w '%{http_code}' --connect-timeout 8 -m 15 "http://$PUB_IP$path" 2>/dev/null) || return 1
  fi
  printf '%s' "$code"
}

echo "===== 本机端到端验证：http://$PUB_IP/ ====="
if code=$(fetch / "$HOME_HTML"); then
  expect "首页 HTTP 状态" "$code" "200"
  if [ "$code" = "200" ]; then
    if [ -s "$HOME_HTML" ]; then nonempty=yes; else nonempty=no; fi
    expect "首页正文非空" "$nonempty" "yes"
    residual=$(grep -oE "$UPSTREAM_REGEX" "$HOME_HTML" 2>/dev/null | wc -l | tr -d '[:space:]')
    expect "首页正文 ${UPSTREAM_LITERAL} 残留数" "${residual:-NA}" "0"
  fi
else
  echo "TIMEOUT/FAIL — 首页请求失败（安全组可能未放行 80，见 DEPLOYMENT.md §8.2）" >&2
  FAILURES=$((FAILURES+1))
fi

echo ""
echo "===== 二级页面（期望全 200） ====="
for u in /about/ /archives/ /atom.xml /manifest.json; do
  code=$(fetch "$u" -) || code=ERR
  expect "二级页面 $u" "$code" "200"
done

echo ""
echo "===== 资源（期望全 200） ====="
for u in /asset/css/style.css /asset/js/main.js /asset/img/icon.small.png; do
  code=$(fetch "$u" -) || code=ERR
  expect "静态资源 $u" "$code" "200"
done

echo ""
echo "===== 404 与重定向 ====="
code=$(fetch /nope-404 -) || code=ERR
expect "不存在路径 /nope-404" "$code" "404"
if hdr=$(curl -sSI --connect-timeout 8 -m 15 "http://$PUB_IP/about" 2>/dev/null); then
  code=$(printf '%s\n' "$hdr" | grep -m1 -i '^HTTP/' | awk '{print $2}')
  expect "/about 重定向状态" "${code:-ERR}" "301"
  loc=$(printf '%s\n' "$hdr" | grep -i '^location:' | head -1 | sed -E 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r')
  case "$loc" in
    "http://$PUB_IP"*) v=prefix ;;
    ""             ) v=empty ;;
    *"$UPSTREAM_LITERAL"*) v=upstream ;;
    *              ) v=other ;;
  esac
  expect "/about Location 指向代理入口 http://$PUB_IP/..." "${v:-empty}" "prefix"
else
  echo "FAIL: /about HEAD 请求失败" >&2
  FAILURES=$((FAILURES+1))
fi

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "===== 结果：$FAILURES 项断言失败（不视为通过） =====" >&2
  exit 1
fi
echo "===== 结果：全部断言通过 ====="
