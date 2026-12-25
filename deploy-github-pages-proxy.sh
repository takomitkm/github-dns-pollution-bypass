#!/usr/bin/env bash
# deploy-github-pages-proxy.sh — 在 139.9.101.203 部署 GitHub Pages 反向代理
# 幂等：重复运行安全（重新写配置、reload）。
# 用法：bash deploy-github-pages-proxy.sh [--with-default-site-removal]
set -euo pipefail
VPS="root@139.9.101.203"
UPSTREAM_IP="185.199.111.153"
SITE="takomitkm.github.io"
PUB_IP="139.9.101.203"
CONF="/etc/nginx/conf.d/github-pages-proxy.conf"

echo "== 部署 GitHub Pages 反向代理（$PUB_IP:80 -> $SITE）=="

# 1) 检查 nginx 是否已安装且含 sub_module
ssh -o ConnectTimeout=15 -o BatchMode=yes -o PasswordAuthentication=no "$VPS" bash -s <<'REMOTE'
set -euo pipefail
if ! command -v nginx >/dev/null 2>&1; then
  echo "nginx 未安装，先安装 (Debian 官方)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y nginx
fi
echo "nginx 版本: $(nginx -v 2>&1)"
if ! nginx -V 2>&1 | grep -q -- '--with-http_sub_module'; then
  echo "错误: 官方 nginx 缺少 --with-http_sub_module，停止（不重新编译）" >&2
  exit 1
fi
echo "sub_module 已包含，继续"
REMOTE

# 2) 写配置
echo "== 写入 $CONF =="
ssh -o ConnectTimeout=15 -o BatchMode=yes -o PasswordAuthentication=no "$VPS" "cat > $CONF" <<'NGINX'
# GitHub Pages reverse proxy for takomitkm.github.io via 139.9.101.203
# Upstream fixed IP 185.199.111.153, TLS-verified (never off), Host/SNI = takomitkm.github.io
server {
    listen 80;
    listen [::]:80;
    server_name 139.9.101.203;

    gzip off;
    access_log /var/log/nginx/github-pages-proxy.access.log;
    error_log  /var/log/nginx/github-pages-proxy.error.log;

    location / {
        proxy_pass https://185.199.111.153;

        proxy_set_header Host takomitkm.github.io;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_ssl_server_name on;
        proxy_ssl_name takomitkm.github.io;
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_ssl_verify_depth 3;

        proxy_set_header Accept-Encoding "";

        sub_filter_once off;
        sub_filter_types
            text/html
            text/css
            text/javascript
            application/javascript
            application/json
            application/manifest+json
            application/xml
            text/xml
            image/svg+xml;

        sub_filter 'https://takomitkm.github.io' 'http://139.9.101.203';
        sub_filter 'http://takomitkm.github.io'  'http://139.9.101.203';
        sub_filter '//takomitkm.github.io'       '//139.9.101.203';

        proxy_redirect https://takomitkm.github.io/ http://139.9.101.203/;
        proxy_redirect http://takomitkm.github.io/  http://139.9.101.203/;

        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;
        proxy_set_header If-Modified-Since $http_if_modified_since;

        proxy_http_version 1.1;
        proxy_set_header Connection "";

        proxy_cache off;
        proxy_buffering on;
        proxy_buffer_size 16k;
        proxy_buffers 4 32k;
        proxy_busy_buffers_size 64k;
        proxy_read_timeout 60s;
        proxy_connect_timeout 10s;
        proxy_send_timeout 60s;
    }
}
NGINX

# 3) 语法检查 + reload
echo "== nginx -t =="
ssh -o ConnectTimeout=15 -o BatchMode=yes -o PasswordAuthentication=no "$VPS" 'nginx -t'
echo "== systemctl reload nginx =="
ssh -o ConnectTimeout=15 -o BatchMode=yes -o PasswordAuthentication=no "$VPS" 'systemctl reload nginx && systemctl is-active nginx'
echo "== 监听确认 =="
ssh -o ConnectTimeout=15 -o BatchMode=yes -o PasswordAuthentication=no "$VPS" 'ss -tlnp | grep -E ":80 "'
echo "部署完成"
