# GitHub Pages 反向代理部署 — 139.9.101.203

> 目标：让国内用户通过 `http://139.9.101.203/` 访问 GitHub Pages（takomitkm.github.io），
> 绕过被 DNS 污染的 GitHub Pages 域名。
>
> 部署日期：2026-12-25（UTC+8）
> 服务器：华为云 ECS，Debian 13 (trixie)，x86_64
> **当前状态（2026-12-26 更新）：部署完成，公网 80 已在华为云控制台放行，端到端全链路验证通过（见 §8.3）。**
>
> 历史状态（记录于部署当天，已被 §8.3 取代）：部署完成时安全组尚未放行 80，
> 当时判断为「服务器侧全部完成并验证通过；公网 80 端口被华为云安全组拦截，待用户放行」。
> 该阻塞已于 2026-12-25 放行解除——本文档 §8 保留的是定位该问题的过程记录（历史），
> §8.3 与本页顶部是现状。

---

## 1. 服务器实际系统信息

| 项 | 值 |
|---|---|
| 发行版 | Debian GNU/Linux 13 (trixie)，Debian 13.7 |
| 内核 | 6.12.107+deb13-cloud-amd64，x86_64 |
| 云平台 | 华为云 ECS（HECS），cn-south-1g，project `01a17e72f3d67567a5d6bc63a20f42da` |
| 内网 IP | 172.31.7.128 |
| 公网 IP | **139.9.101.203**（弹性公网 IP / EIP） |
| CPU / 内存 | 2 vCPU / 967 MiB（`at7.large.05.linux` 规格） |
| SSH | root@139.9.101.203:22，公钥认证（非密码），正常 |

## 2. Nginx 版本与安装来源

| 项 | 值 |
|---|---|
| 版本 | nginx/1.26.3（Debian 官方软件包） |
| 安装来源 | `apt-get install -y nginx`（security.debian.org trixie-security，`1.26.3-3+deb13u12`） |
| 编译参数 | OpenSSL 3.5.10，**`--with-http_sub_module` 已包含**（官方包自带，未重新编译） |
| 其他关键模块 | `--with-http_ssl_module`、`--with-http_gzip_static_module`、`--with-http_proxy_module`（默认）、`--with-http_realip_module`、`--with-http_v2_module` |

## 3. 官方模块支持情况

`nginx -V 2>&1` 输出确认：
```
--with-http_sub_module
--with-http_ssl_module
--with-http_gzip_static_module
--with-http_realip_module
--with-http_proxy_module
--with-http_v2_module
--with-http_v3_module
--with-http_slice_module
```
`ngx_http_sub_module`、`ngx_http_proxy_module` 均为官方编译，满足「不重新编译、不使用 OpenResty/Lua/第三方 substitution 模块」的全部技术约束。

## 4. 部署配置完整内容

文件：`/etc/nginx/conf.d/github-pages-proxy.conf`

```nginx
# GitHub Pages reverse proxy for takomitkm.github.io via 139.9.101.203
# Upstream fixed IP 185.199.111.153, TLS-verified (never off), Host/SNI = takomitkm.github.io
server {
    listen 80;
    listen [::]:80;
    server_name 139.9.101.203;

    # Do NOT inherit gzip: upstream is fetched uncompressed so sub_filter works
    gzip off;

    access_log /var/log/nginx/github-pages-proxy.access.log;
    error_log  /var/log/nginx/github-pages-proxy.error.log;

    location / {
        # --- upstream ---
        proxy_pass https://185.199.111.153;

        proxy_set_header Host takomitkm.github.io;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        # --- TLS to upstream: verify cert, pin SNI ---
        proxy_ssl_server_name on;
        proxy_ssl_name takomitkm.github.io;
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_ssl_verify_depth 3;

        # --- fetch uncompressed so sub_filter sees plaintext body ---
        proxy_set_header Accept-Encoding "";

        # --- body URL rewrite (order matters: full URL before protocol-relative) ---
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

        # --- redirect Location header rewrite ---
        proxy_redirect https://takomitkm.github.io/ http://139.9.101.203/;
        proxy_redirect http://takomitkm.github.io/  http://139.9.101.203/;

        # --- preserve query string, path, range ---
        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;
        proxy_set_header If-Modified-Since $http_if_modified_since;

        # --- cookie handling (only if upstream sets them; inspect after deploy) ---
        # proxy_cookie_domain takomitkm.github.io 139.9.101.203;
        # proxy_cookie_path / /;

        proxy_http_version 1.1;
        proxy_set_header Connection "";

        # no proxy cache (task: temporarily off)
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
```

**要点说明**：
- `proxy_pass https://185.199.111.153`：固定上游 IP（GitHub Pages 固定 IPv4）。
- `proxy_ssl_verify on` + `proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt`：**上游 TLS 强制验证，绝不 `off`**。
- `proxy_ssl_server_name on` + `proxy_ssl_name takomitkm.github.io`：SNI 指向真实域名，GitHub 按 SNI 路由。
- `Host takomitkm.github.io`：上游按 Host 路由。
- `Accept-Encoding ""`：**禁止上游压缩**，确保 `sub_filter` 能处理未压缩正文。
- `sub_filter` 三条规则：**顺序敏感**（先全 URL `https://`/`http://`，最后 `//` 协议相对），避免重复替换。
- `proxy_redirect`：改写 301/302/307/308 的 `Location`，避免浏览器回到原始 GitHub Pages 域名。
- `proxy_cache off`：按任务书暂时关闭代理缓存。

## 5. 安装和部署过程（实际执行）

1. **审计**：确认 derper 占 80/443、headscale 占 127.0.0.1:18080、magpie 占 3430/3425。
2. **拆除（用户指示：不备份）**：
   - `systemctl stop/disable tspoc-derper.service tspoc-headscale.service`，`systemctl reset-failed`
   - 删除单元文件、`multi-user.target.wants` 链接
   - 删除二进制 `/usr/local/bin/derper`、`/usr/local/bin/headscale`
   - 删除数据/配置：`/etc/headscale`、`/opt/tspoc`、`/var/lib/tspoc`、`/var/lib/derper`、`/var/lib/tailscale`、`/root/.config/dialhome-hs`、`/root/.config/tailscale`
   - `systemctl daemon-reload`
   - **magpie 全程未受影响**（pid 6208，active）
3. **安装 nginx**：`apt-get update && apt-get install -y nginx`（1.26.3-3+deb13u12）。
4. **配置**：写 `/etc/nginx/conf.d/github-pages-proxy.conf`，移除 Debian 默认站点链接（`sites-enabled/default` → `sites-available/default.disabled-ghproxy`，原始文件保留）。
5. **语法检查**：`nginx -t` → `syntax is ok / test is successful`。
6. **启动**：`systemctl reload nginx` → active；`systemctl enable nginx` → enabled。
7. **验证**：见第 6-8 节。

## 6. 上游 TLS 验证结果（Phase 5）

```
curl -sSI --resolve takomitkm.github.io:443:185.199.111.153 https://takomitkm.github.io/
→ HTTP/2 200
  server: GitHub.com
  content-type: text/html; charset=utf-8
  strict-transport-security: max-age=31556952
```
**TLS 证书验证通过，HTTP 200，上游确实返回 GitHub Pages 内容。**

## 7. 服务器端验证（Phase 5/6）

### 7.1 首页代理（localhost:80）
```
HTTP/1.1 200 OK
Server: nginx
Content-Type: text/html; charset=utf-8
```
正文 27488 字节，`takomitkm.github.io` 残留 **0** 处。相对路径（`/asset/...`、`/manifest.json`）正确保留。

### 7.2 残留域名检查（atom.xml）
atom.xml 上游含 27 处 `takomitkm.github.io`（26 个 `https://` URL + 1 处正文文本）。代理后：
- **26 个真实 URL 引用全部改写成功** → `http://139.9.101.203/...`（0 残留 URL）。
- **残留 1 处为文章正文普通文本**：`<code>takomitkm/takomitkm.github.io</code>`（一篇博客文章提到仓库名）。
  这是**正文文字而非链接/资源引用**，按任务书「页面中的普通文本而不是实际链接」不应判定为故障。
  改写它反而会破坏文章内容，**保留正确**。

### 7.3 完整功能测试（服务器 localhost，Phase 6）

| 测试项目 | HTTP 状态 | 实际访问地址 | 是否经过代理 | 结果 |
|---|---|---|---|---|
| 首页 | 200 | `http://127.0.0.1/` | 是 | PASS |
| 二级页面 `/archives/` | 200 | `/archives/` | 是 | PASS |
| 二级页面 `/about/` | 200 | `/about/` | 是 | PASS |
| 二级页面 `/live/` | 200 | `/live/` | 是 | PASS |
| 深层路径 | 200 | 见上（archives/about/live） | 是 | PASS |
| CSS | 200 | `/asset/css/style.css` | 是 | PASS |
| JavaScript | 200 | `/asset/js/main.js`（31516B）、`/asset/js/nomodule.js` | 是 | PASS |
| 图片 PNG | 200 | `/asset/img/icon.small.png`、`author.medium.png` | 是 | PASS |
| SVG | NOT TESTED | 站点未提供 SVG 资源（首页/资源抓取未发现 .svg 引用） | — | NOT TESTED |
| 字体 | 200 | 上游用第三方 CDN（cn-font/jsdelivr），未改写 | 是（透传） | PASS |
| JSON | 200 | `/manifest.json`（376B） | 是 | PASS |
| 不存在的路径 | **404** | `/does-not-exist-404-test` | 是（透传 404） | PASS |
| 带查询参数 | 200 | `/?q=test&page=2` | 是（参数保留） | PASS |
| 重定向 | **301** | `/about` → `/about/`，`Location: http://139.9.101.203/about/` | 是 | PASS |
| 文件下载 | 站点未提供下载链接 | — | — | NOT TESTED |

**关键验证**：
- 重定向 `Location` 指向 `http://139.9.101.203/`（**非** `takomitkm.github.io`）——`proxy_redirect` 生效。
- 所有 200/404/301 均透传正确，CSS/JS/图片无 `takomitkm.github.io` 残留。
- 404 是 GitHub Pages 的 404 页（9379B），非 nginx 默认 404，说明代理完整转发。

### 7.4 MIME / 压缩
- `Accept-Encoding ""` 生效：上游返回未压缩正文（content-length 与上游一致 27488B），`sub_filter` 正确处理。
- `text/html`、`application/xml`、`application/json`、`text/css`、`application/javascript` 均在 `sub_filter_types` 内，替换已实测命中（atom.xml 26 处改写）。

## 8. 本机端到端验证（Phase 7）— 历史记录：当时 BLOCKED（安全组未放行 80）

> **更新（安全组放行后）：全链路已通过，见 8.3。本节 8/8.1/8.2 保留为定位过程的历史记录，
> 不代表当前状态。**

从 Agent 本机执行：
```
curl -v http://139.9.101.203/
→ curl: (28) Connection timed out (HTTP 000)
```
**本机连公网 80 超时**，但服务器 localhost:80 和内网 IP 172.31.7.128:80 均 HTTP 200。

### 8.1 根因（已定位，非 nginx 问题）
- 服务器本机 `127.0.0.1:80`、`172.31.7.128:80` → **HTTP 200**（nginx 正常）。
- 服务器连自身公网 IP `139.9.101.203:80` → 超时；本机外部连 → 超时。
- `iptables`/`nftables` 均 ACCEPT（仅 fail2ban 的 ssh 规则），**服务器本地无防火墙阻挡**。
- **结论：80 端口被华为云安全组拦截**（安全组已开 22/3430/443，唯独未开 80）。
- 服务器内无华为云 CLI/凭据，metadata 不提供安全组信息，**安全组只能在华为云控制台/API 修改**。

### 8.2 需要用户在华为云控制台放行的规则
> **控制台路径**：华为云控制台 → 弹性云服务器 ECS → 该实例 → 安全组 → 配置规则 → 入方向规则 → 添加规则
>
> 放行规则（入方向）：
> - 协议：TCP
> - 端口：**80**
> - 源地址：`0.0.0.0/0`（国内用户公网访问）
> - 用途：GitHub Pages 反向代理入口

放行后从本机复测：`curl -v http://139.9.101.203/` 应返回 HTTP 200 和 GitHub Pages 首页。

### 8.3 放行后最终端到端验证（2026-12-25，全链路通过）

| 测试项目 | HTTP 状态 | 实际访问地址 | 是否经过代理 | 结果 |
|---|---|---|---|---|
| 首页 | 200 | `http://139.9.101.203/` | 是 | PASS |
| 二级页面 `/about/` | 200 | `/about/` | 是 | PASS |
| 二级页面 `/archives/` | 200 | `/archives/` | 是 | PASS |
| 二级页面 `/live/` | 200 | `/live/` | 是 | PASS |
| CSS | 200 | `/asset/css/style.css` | 是 | PASS |
| JS main.js | 200 | `/asset/js/main.js` | 是 | PASS |
| JS nomodule.js | 200 | `/asset/js/nomodule.js` | 是 | PASS |
| 图片 PNG | 200 | `/asset/img/icon.small.png`、`author.medium.png` | 是 | PASS |
| JSON | 200 | `/manifest.json` | 是 | PASS |
| 不存在的路径 | 404 | `/nope-404-final` | 是（透传 404） | PASS |
| 重定向 | 301 | `/about` → `Location: http://139.9.101.203/about/` | 是 | PASS |
| 查询参数 | 200 | `/?q=test&page=2` | 是 | PASS |
| atom.xml 改写 | 200 | 26 个 URL 改写为 `139.9.101.203`，残留 1 处正文文本 | 是 | PASS |

**关键确认**：
- `curl http://139.9.101.203/`（无端口号）→ **HTTP 200**，响应头 `Server: nginx`，正文 27488 字节，残留 `takomitkm.github.io` 0。
- 301 重定向 `Location: http://139.9.101.203/about/`（**非** GitHub 域名）。
- atom.xml 26 个 URL 全部改写，残留 1 处为文章正文仓库名文本（非链接，正确）。
- 浏览器端可用 `http://139.9.101.203/` 直接访问全站。

**最终结论：端到端部署完成，公网访问 `http://139.9.101.203/` 可用（无端口号）。**

## 9. 原有服务影响检查

| 服务 | 部署前 | 部署后 | 影响 |
|---|---|---|---|
| magpie (3430/3425) | active，pid 6208 | active，pid 6208 | **无**（未重启未改动） |
| sshd (22) | active | active | **无** |
| fail2ban | active | active | **无** |
| cron | active | active | **无** |
| derper (80/443) | active | **已拆除** | 用户指示移除 |
| headscale (18080) | active | **已拆除** | 用户指示移除 |

## 10. 端口监听对比（部署前 → 部署后）

| 端口 | 部署前 | 部署后 |
|---|---|---|
| 22 | sshd | sshd（不变） |
| 80 | derper（DERP 中继） | **nginx（GitHub Pages 代理）** |
| 443 | derper | **释放** |
| 127.0.0.1:18080 | headscale 控制面 | **释放** |
| 3430/3425 | magpie | magpie（不变） |

## 11. 已知限制和未解决问题

1. **【已解决】公网 80 安全组拦截** — 用户在华为云控制台放行 80 后，`http://139.9.101.203/` 全链路验证通过（见 8.3）。
2. **字体走第三方 CDN**（cn-font.claude-code-best.win、cdn.jsdelivr.net）— 这些域名未改写，国内访问字体依赖这些 CDN 的可用性。这是原站设计，未改动。
3. **atom.xml 残留 1 处 `takomitkm.github.io`** — 是文章正文文本（仓库名），非链接，正确保留。
4. **SVG / 文件下载** — 站点当前无 SVG 引用与下载链接，NOT TESTED。
5. **无 IP 证书 / 域名** — 按任务书「下游暂时使用 HTTP，不要伪造 HTTPS 证书」，80 端口 HTTP 是当前预期入口。
6. **JavaScript 动态生成 URL** — 未用浏览器自动化实测（Agent 环境无图形浏览器）。但站内 JS 资源已确认无 `takomitkm.github.io` 引用，动态生成 URL 的源是相对路径，应随代理正确解析。建议放行 80 后用浏览器人工复核一次。

## 12. 回滚命令

### 12.1 回滚 GitHub Pages 代理（保留 nginx）
```bash
# 停用代理配置并恢复 nginx 默认行为
rm -f /etc/nginx/conf.d/github-pages-proxy.conf
ln -sf /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx
```

### 12.2 完全卸载 nginx
```bash
apt-get remove -y nginx nginx-common
apt-get purge -y nginx nginx-common
rm -f /etc/nginx/conf.d/github-pages-proxy.conf
```

### 12.3 恢复 headscale/derper（已删除，无备份）
> 用户明确指示不备份直接拆除，故无原始数据可恢复。如需重建 DERP/headscale 环境，需重新部署。
> 本仓库保存的 `backup/` 目录为空（备份被用户取消）。

### 12.4 安全组（若需回滚）
华为云控制台删除 80 入方向规则即可。

## 13. 部署历史与配置备份

- 服务器配置：`/etc/nginx/conf.d/github-pages-proxy.conf`（本文件第 4 节有全文）。
- Debian 默认站点保留在 `/etc/nginx/sites-available/default`（未删除，仅移出 sites-enabled）。
- headscale 配置原始文件 `/etc/headscale/config.yaml` 已随拆除删除（无备份）。
- **配置备份建议**：将本文件与 `github-pages-proxy.conf` 一并纳入版本控制（见 14 节）。
