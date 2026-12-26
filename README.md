# GitHub DNS Pollution Bypass — Nginx Configuration

通过一台有公网 IP 的 Nginx 服务器反向代理 GitHub Pages，让国内用户绕过被 DNS 污染的
`*.github.io` 域名，直接用服务器 IP（或你自己的域名）访问 GitHub Pages 内容。

**为什么需要**：`takomitkm.github.io` 这类 GitHub Pages 域名在国内常被 DNS 污染/阻断。
本配置把流量引到一台国内可达的 Nginx，由它直连 GitHub Pages 的**固定 IP**（绕过 DNS），
并在返回内容里把原站 URL 改写成代理地址，使用户后续的页面、图片、CSS、JS 都继续走代理。

两个可选功能（默认关闭，不改变原行为）：

- **`UPSTREAM_IP_MODE=auto`**：从 GitHub `/meta` 自动发现 Pages IPv4，逐个验证后轮询使用。
- **`CLIENT_HTTPS_MODE=on`**：给客户端入口加 443 HTTPS（需域名 + 证书；可选 Certbot）。

---

## 架构

```
浏览器 (国内用户)
   │  http://<SERVER_IP>/  (无端口号，走 80)
   │  或 https://<DOMAIN>/ (CLIENT_HTTPS_MODE=on 时)
   ▼
Nginx (本配置)  ── 监听 <LISTEN_PORT> / 443 ssl
   │  proxy_pass https://<UPSTREAM_IP>            (static 模式：单 IP)
   │  或 proxy_pass https://ghpages               (auto 模式：upstream 块多 IP 轮询)
   │  Host / SNI = <UPSTREAM_HOST>
   │  上游 TLS 证书强制验证 (proxy_ssl_verify on)
   ▼
GitHub Pages (<UPSTREAM_HOST>)
   │  返回内容里所有 <UPSTREAM_HOST> 的 URL
   │  sub_filter 改写为 <REWRITE_TARGET>
   ▼
浏览器看到 <REWRITE_TARGET>，站内链接/资源继续走代理
```

**两条 TLS 链路互相独立**（不要混淆）：

| 链路 | 谁终止 TLS | 证书验证 |
|---|---|---|
| 客户端 → Nginx（`CLIENT_HTTPS_MODE=on`） | Nginx（自有 `DOMAIN` 证书） | 浏览器验证 Nginx 证书 |
| Nginx → GitHub Pages（始终 HTTPS） | GitHub | Nginx 验证 GitHub 证书（`proxy_ssl_verify on`，**绝不关闭**） |

---

## 变量清单

所有配置走 `.env`（复制 [`.env.example`](.env.example)）。**所有新增变量都有默认值，不填 = 原行为（static + off）。**

### 基础（原有）

| 变量 | 默认值 | 说明 | 本次实例值 |
|---|---|---|---|
| `LISTEN_PORT` | `80` | 用户访问入口端口。80 = 无需端口号 | `80` |
| `SERVER_NAME` | `139.9.101.203` | 用户访问你的服务器所用的 Host（IP 或域名，空格分隔多个）。**多主机名 + `CLIENT_HTTPS_MODE=off` 时需显式设 `REWRITE_TARGET`**（自动推导会把多个名字拼进一个 URL，校验已拦截） | `139.9.101.203` |
| `UPSTREAM_HOST` | `takomitkm.github.io` | 你的 GitHub Pages 域名（Host 头 + TLS SNI + sub_filter 源） | `takomitkm.github.io` |
| `CA_BUNDLE` | `/etc/ssl/certs/ca-certificates.crt` | 系统 CA 证书包（RHEL 系为 `/etc/pki/tls/certs/ca-bundle.crt`） | 同默认 |
| `REWRITE_TARGET` | 自动推导 | 正文 URL 改写目标。留空：`CLIENT_HTTPS_MODE=on` 且 `DOMAIN` 填了 → `https://DOMAIN`，否则 `http://SERVER_NAME` | `http://139.9.101.203` |
| `REWRITE_TARGET_HOST` | 自动推导 | `REWRITE_TARGET` 去掉协议的主机部分 | `139.9.101.203` |

### 上游 IP 模式（新增）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `UPSTREAM_IP_MODE` | `static` | `static` = 用 `UPSTREAM_IP` 固定 IP（原行为）；`auto` = 从 GitHub `/meta` 自动发现 + 验证 + 轮询（见下） |
| `UPSTREAM_IP` | `185.199.111.153` | 仅 `static` 模式生效：固定上游 IP |

### 客户端 HTTPS（新增）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CLIENT_HTTPS_MODE` | `off` | `off` = 原 HTTP + IP 行为；`on` = 增加 443 HTTPS 入口（需 `DOMAIN` + 证书） |
| `DOMAIN` | 空 | 仅 `on` 时用：你的域名（HTTPS 入口、证书主机名） |
| `TLS_CERT_PATH` | 空 | 自备证书 fullchain 路径（与 `TLS_KEY_PATH` 成对；**任一非空 `setup-certbot` 即拒绝**——双配=自备证书不覆盖，单配=配置不完整报错） |
| `TLS_KEY_PATH` | 空 | 自备私钥路径 |
| `HTTP_TO_HTTPS_REDIRECT` | `off` | `on` = 对 `DOMAIN` 的 HTTP 请求 301 到 https；**公网 IP 的 Host 不跳转**（仍走代理） |
| `USE_CERTBOT` | `off` | `on` = 用 Certbot + Let's Encrypt（需 `DOMAIN`；`CLIENT_HTTPS_MODE=off` 为首次签发 bootstrap，见下） |
| `CERTBOT_EMAIL` | 空 | Certbot 账户邮箱（可选） |
| `CERTBOT_LIVE_DIR` | `/etc/letsencrypt/live` | Certbot 证书目录（推导 `<dir>/<DOMAIN>/fullchain.pem`） |
| `CERTBOT_WEBROOT` | `/var/www/certbot` | HTTP-01 webroot。**单一配置源**：`render-config` 的 acme location `root` 与 `setup-certbot` 的 `certbot -w` 都读这一项，两侧不可能不一致。必须绝对路径、无空白/引号/重复斜杠/`.`/`..` 段，且从 `/` 起整条链可穿越（含符号链接组件显式拒绝） |

**变量联动约束**：
- `UPSTREAM_IP_MODE=auto` 时不使用 `UPSTREAM_IP`（由 `/meta` 发现）；
  `github-pages-update-ips.sh` 的验证目标站点**与 `UPSTREAM_HOST` 联动**（优先级：显式 `SITE=` 环境变量 > `.env` 的 `UPSTREAM_HOST` > 默认 `takomitkm.github.io`）。换站点后不需要两处分别改。
- `CLIENT_HTTPS_MODE=on` 时必须提供 `DOMAIN`，且二选一：自备 `TLS_CERT_PATH`/`TLS_KEY_PATH`，或 `USE_CERTBOT=on`（此时校验 `CERTBOT_LIVE_DIR/DOMAIN/fullchain.pem` 存在——首次签发还没证书时用下面的 bootstrap 组合）。
- `HTTP_TO_HTTPS_REDIRECT=on` 需 `CLIENT_HTTPS_MODE=on` + `DOMAIN`（否则变量校验直接拒绝）。
  且此时 `SERVER_NAME` 不能**精确包含** `DOMAIN`——真 nginx（1.30.9，2026-12-26 实测）对
  server_name 是精确匹配优先于通配与 `_`，所以 `DOMAIN` 同时出现在两个 server 的
  `server_name` 里才会被排第一的代理 server 吞掉 301（nginx 报 `conflicting server name ... ignored`，
  精确匹配**不区分大小写**，比较同样大小写无关）；
  `SERVER_NAME=_` 或 `*.example.org` 这类形状**合法**（Host=DOMAIN 仍命中跳转 server，其余 Host 走代理）。
- `USE_CERTBOT=on` 需 `DOMAIN`；`CLIENT_HTTPS_MODE` 允许 `off`（**首次签发 bootstrap**：
  只生成带 acme-challenge location 的 80 配置，不开 443，见「Certbot + Let's Encrypt」）。
- `REWRITE_TARGET` 留空时自动联动（HTTPS 开启 → `https://DOMAIN`；否则 `http://SERVER_NAME`）。
- `sub_filter` 三条规则顺序敏感：先 `https://` / `http://`，最后 `//`。
- **`USE_CERTBOT=on` 时 `render-config` 会在 80 的 server 块里加入**
  `location ^~ /.well-known/acme-challenge/ { root $CERTBOT_WEBROOT; }`（HTTP-01 验证用）。
  这个 `root` 与 `setup-certbot.sh --issue` 传给 certbot 的 `-w` **读同一个 `CERTBOT_WEBROOT`**，
  不存在「Certbot 写入目录 ≠ Nginx 提供目录」的错配。
- **自备证书守卫（`setup-certbot.sh`，第三轮收紧）**：`TLS_CERT_PATH`/`TLS_KEY_PATH`
  **分别判断**——两个都填=自备证书，拒绝覆盖；只填一个=证书配置不完整，拒绝并点名缺哪半；
  两个都空=允许 Certbot。`bootstrap`（`CLIENT_HTTPS_MODE=off`）与稳态（`on`）行为一致。

---

## 部署方式

### 推荐：`.env` + `render-config.sh`

```bash
# 1. 安装 Nginx（官方包自带 ngx_http_sub_module + ngx_http_proxy_module，无需重新编译）
sudo apt-get update && sudo apt-get install -y nginx
nginx -V 2>&1 | grep -- '--with-http_sub_module'   # 确认模块存在

# 2. 准备配置
cp .env.example .env
# 编辑 .env（变量见上表；不填新增项 = static + off，与旧部署一致）

# 3. 生成 -> nginx -t -> 备份旧配置 -> 写入 -> reload（失败自动回滚）
sudo bash render-config.sh --write
# 也可以只预览：bash render-config.sh --show
```

`render-config.sh --write` 的行为：
1. 变量校验（不合法直接中止，不写）。
2. 备份现有 `CONF_PATH` 为 `.bak-<时间戳>`。
3. 写入并 `nginx -t`；**失败则恢复备份**。
4. `systemctl reload nginx`（**reload 不中断连接**）；失败也回滚。

`CONF_PATH` 默认 `/etc/nginx/conf.d/github-pages-proxy.conf`，`ENV_FILE` 默认 `.env`，都可用环境变量覆盖。

### 手动方式（旧方式，仍可用）

`github-pages-proxy.conf.template` 是旧的 `__VARIABLE__` 占位符模板（仅覆盖基础变量）。
把占位符替换后放到 `/etc/nginx/conf.d/` 即可；但**新增的两个功能只能用 `.env` + `render-config.sh`**。

### Debian 默认站点冲突

若 Debian nginx 包装了默认站点 `sites-enabled/default`（`listen 80 default_server`），
会抢占 80 端口。移出它（保留文件）：

```bash
sudo mv /etc/nginx/sites-enabled/default /etc/nginx/sites-available/default.disabled 2>/dev/null || true
```

### 云安全组

服务器是云主机时，还需在**云厂商安全组**放行入方向 TCP 端口（80；启用 HTTPS 时再加 443），
源 `0.0.0.0/0`。服务器本地防火墙（ufw/firewalld/iptables）默认通常放行；安全组是独立一层。

---

## 固定上游 IP 模式（`UPSTREAM_IP_MODE=static`，默认）

```env
UPSTREAM_IP_MODE=static
UPSTREAM_IP=185.199.111.153
```

行为与最初部署完全一致：`proxy_pass https://185.199.111.153`（单 IP）。

GitHub Pages 官方固定 IPv4（`<用户名>.github.io` 解析到这些之一）：

```
185.199.108.153
185.199.109.153
185.199.110.153
185.199.111.153
```

**实测（2026-12-25，从 139 服务器亲测）**：这 4 个全部通过完整验证（TLS 证书主机名 = `takomitkm.github.io`、HTTP 200、HTML）。

> 注意：GitHub `/meta` 的 `pages` 字段目前还列出 `192.30.252.153/32`、`192.30.252.154/32`，
> 但**实测这两个证书 SAN 不含 `takomitkm.github.io`，TLS 主机名验证失败 → 已退役，不可用**。
> 这也是「不能仅凭 TCP 连通/官方列表就采用」的实例（见下）。

---

## 自动发现上游 IP 模式（`UPSTREAM_IP_MODE=auto`）

```env
UPSTREAM_IP_MODE=auto
```

### 工作方式

1. 请求 `https://api.github.com/meta`，**只取 `pages` 字段**（不混入 `web` / `api` / `git` 等其他 CIDR）。
2. 解析 `pages` 里的 IPv4  CIDR，**只保留 `/32`**（把网段拆成可直接回源的单个 IP）。
   （`pages` 里也有 IPv6 `/128`，自动忽略；若 future CIDR 不是 `/32` 也会被忽略——只接受单主机网段。）
3. 对每个候选 IP 做**完整六步验证**（`github-pages-update-ips.sh --check` 或 `render-config`）：
   1. TCP 443 可连接；
   2. TLS SNI = `UPSTREAM_HOST`（`takomitkm.github.io`）；
   3. TLS 证书链验证成功（系统 CA）；
   4. 证书主机名验证成功（`ssl_verify_result == 0`）；
   5. HTTP `Host: takomitkm.github.io` 请求目标站；
   6. 返回 `200` 且内容是 HTML（不像错误页）。
   **不以 ping / 纯 TCP 连通作为可用依据。**
4. 通过验证的 IP 写入 `upstream ghpages { server <ip>:443; ... }` 块，`proxy_pass https://ghpages;`
   — **多 IP 轮询故障切换**；upstream 里全是 IP（**不产生 DNS 查询**）。
5. 对上游仍保持：`Host` / SNI = 目标域名、`proxy_ssl_verify on`、CA bundle 验证——**不会为连通性关闭证书验证**。

**实测（2026-12-25）**：`/meta` `pages` IPv4 6 条 → 验证通过 **4 条**（`185.199.108.153` ~ `185.199.111.153`），
`192.30.252.153/154` 失败（证书主机名不匹配）。
（2026-12-26 从本机 WSL 出口复测 6 条全通过——可用性随出口而异，见上文「固定上游 IP 模式」复测补充。）

### 手动更新与检查

```bash
cd <部署目录>   # 与 render-config.sh / github-pages-update-ips.sh 同目录，且有 .env

bash github-pages-update-ips.sh --check                # 只发现+验证，不写任何配置（dry-run，stdout 是 IP 列表）
bash github-pages-update-ips.sh --validate-ip 185.199.111.153   # 单独验证一个候选 IP
bash github-pages-update-ips.sh --current              # 显示当前 static 配置里的上游 IP
bash github-pages-update-ips.sh --validate-once        # 验证当前 static 配置里的上游
bash github-pages-update-ips.sh --apply                # 发现+验证 → 更新配置
```

`--apply` 的行为（防覆盖）：
- **auto 模式**：调用 `render-config.sh --write` 重新生成 upstream 块（含备份 + `nginx -t` 失败回滚 + reload）。
- **static 模式**：只替换 `proxy_pass https://<IP>` 里的 IP（先验证，失败不覆盖；备份 + `nginx -t` 失败回滚 + reload）。
- 验证失败 / API 不可用 → **不碰现有配置**（实测：API 不可用时配置 hash 不变）。

### 定期检查

用 cron 或 systemd timer 定时跑 `--apply`。cron 示例：

```cron
# 每天 04:00 检查一次上游 IP（auto 模式；日志见 /var/log/github-pages-proxy/update.log）
0 4 * * * cd /opt/gh-pages-proxy && ENV_FILE=.env bash github-pages-update-ips.sh --apply >> /var/log/github-pages-proxy/cron.log 2>&1
```

systemd timer 示例（`/etc/systemd/system/ghp-update-ips.service` + `.timer`）：

```ini
# ghp-update-ips.service
[Unit]
Description=Update GitHub Pages upstream IPs
[Service]
Type=oneshot
WorkingDirectory=/opt/gh-pages-proxy
Environment=ENV_FILE=.env
ExecStart=/usr/bin/bash github-pages-update-ips.sh --apply
```
```ini
# ghp-update-ips.timer
[Unit]
Description=Daily GitHub Pages upstream IP update
[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true
[Install]
WantedBy=timers.target
```

### 更新日志

- 路径：`/var/log/github-pages-proxy/update.log`（可用 `LOG_FILE` 覆盖）。
- 记录：每次检查的时间、候选 IP、每个 IP 通过/失败原因、整体结果、写入/Rollback 结果。

---

## 客户端 HTTPS 入口（`CLIENT_HTTPS_MODE=on`）

**前提**：你需要一个**域名**（DNS A 记录指向服务器公网 IP）和**有效证书**。
纯 IP + HTTP 模式不提供客户端到服务器的传输加密；没有域名/证书时请保持 `off`。

```env
CLIENT_HTTPS_MODE=on
DOMAIN=your.domain.com
TLS_CERT_PATH=/path/to/fullchain.pem
TLS_KEY_PATH=/path/to/privkey.pem
HTTP_TO_HTTPS_REDIRECT=off     # 可选；on = HTTP 的 DOMAIN 请求 301 到 https
```

`render-config.sh` 会：
- 保留原有 80 HTTP 入口（`SERVER_NAME`）。
- **新增独立的 443 ssl server 块**（`server_name DOMAIN`，证书 = `TLS_CERT_PATH/KEY`）。
- 自动把 `REWRITE_TARGET` 推导为 `https://DOMAIN`（`sub_filter`/`proxy_redirect` 同时改写到 https 域名）。
- **不影响上游 TLS 配置**（仍是 `proxy_ssl_verify on` + SNI = `UPSTREAM_HOST`）。

### HTTP → HTTPS 跳转（`HTTP_TO_HTTPS_REDIRECT=on`）

- 仅对 `Host = DOMAIN` 的 HTTP 请求 301 到 `https://$host$request_uri`。
- **不会把公网 IP 的访问错误跳转**：80 端口上代理 server 排在第一位（默认 server），
  `Host` 为 IP（或任何未匹配域名）→ 走代理，不跳转。实测：IP HTTP 200（无 redirect）、域名 HTTP 301。

### 自签或第三方证书

- 自备证书（自签 / 商业 / 其他 ACME 客户端）直接把 `TLS_CERT_PATH` / `TLS_KEY_PATH` 指过去即可；
  这两项**任一非空** `setup-certbot.sh` 都会拒绝操作（两个都填=不覆盖你的自备证书；
  只填一个=证书配置不完整，报错并点名缺哪半）。
- 自签证书浏览器会告警（除非手动导入信任）；仅适合测试或内网。
- 证书过期时：nginx 仍会加载并继续服务（它不校验自身证书过期），但客户端会收到
  `certificate has expired`（实测）。请用 Certbot 或监控及时续期。

### Certbot + Let's Encrypt（可选）

仅在你启用 HTTPS 且配置了域名时使用；**未启用时不会安装 certbot**。

**首次签发（bootstrap）**——证书还没有时，`.env` 先这样写：

```env
CLIENT_HTTPS_MODE=off        # 首次签发阶段：只上 80（HTTP-01 走 80，不需要 443）
DOMAIN=your.domain.com
USE_CERTBOT=on
# 留空 TLS_CERT_PATH/TLS_KEY_PATH（表示用 Certbot 证书）
# CERTBOT_EMAIL=you@example.com   # 可选
```

步骤（DNS 已指向本机、安全组已放行 80）：

```bash
# 1. 安装 certbot（仅显式调用时安装，Debian 官方包）
sudo bash setup-certbot.sh --install

# 2. 用上面的 bootstrap 组合（CLIENT_HTTPS_MODE=off）生成含 acme-challenge location
#    的 80 配置并 reload。此组合不开 443、不要求证书存在，校验直接通过。
sudo bash render-config.sh --write

# 3. 申请证书（HTTP-01 webroot 走 80）：成功后自动设 deploy-hook = systemctl reload nginx
sudo bash setup-certbot.sh --issue

# 4. 把 CLIENT_HTTPS_MODE 改成 on，再 render-config --write
#    （证书已存在 → 校验通过；443 生效，证书路径自动推导为
#      CERTBOT_LIVE_DIR/DOMAIN/fullchain.pem + privkey.pem）
sudo bash render-config.sh --write

# 5. 查看证书
sudo bash setup-certbot.sh --status
```

> 首次签发为什么必须先跑第 2 步：certbot 的 webroot 验证要求 80 端口上已存在
> `/.well-known/acme-challenge/` 这个 location，而它由 `render-config.sh` 在
> `USE_CERTBOT=on` 时写入。所以顺序固定为 **80 配置上起来 → 签发 → 打开 443**。
> `CLIENT_HTTPS_MODE=off` + `USE_CERTBOT=on` 是合法组合（bootstrap 专用）；
> `CLIENT_HTTPS_MODE=on` 时仍强制要求证书文件存在（安全校验没有放松）。

**续期**：
- Debian 的 `certbot` 包自带 `certbot.timer`（systemd 定时续期）。
- `--issue` 带 `--deploy-hook "systemctl reload nginx"`：**续期成功后自动 reload nginx**。
- `--keep-until-expiring`：已有有效证书不会被重复签发/覆盖。
- **续期失败不破坏现有 HTTPS**：certbot 续期失败会保留旧证书文件，nginx 继续用旧证书服务。

**webroot 与权限（第三轮禁递归 chmod，第四轮补祖先链）**：
- webroot 由 `.env` 的 `CERTBOT_WEBROOT` 配置（默认 `/var/www/certbot`）。`render-config`
  写进 nginx 的 `root` 与 `setup-certbot` 传给 certbot 的 `-w` 是**同一个值**，
  自定义时也不会出现「写入目录 ≠ 提供目录」导致 HTTP-01 静默 404。
- `setup-certbot.sh --issue` **绝不 `chmod -R`**，从 `/` 起逐级校验整条链到
  `<webroot>/.well-known/acme-challenge`：
  - 已存在目录**只校验不自动改权限**——nginx worker 只需 others 穿越位（`x`），
    711 链合法；不满足则拒绝，准确点名坏目录并提示 `chmod a+x <目录>`。
    这覆盖「webroot 755 但父目录 700（如 `/root/certbot`）」这类静默 404。
  - 新建目录**逐层 `mkdir` + `chmod 755`**，不用 `mkdir -p`，因此 `umask 077` 下
    中间层也不会建成 700。webroot 内用户已有文件/目录权限零触碰。
  - 路径形状与内核解析不一致的形状**显式拒绝**（不静默放行）：根目录 `/`、重复斜杠
    `//`、`.` / `..` 段、空白、单引号、以及**链上任何符号链接组件**（符号链接可把
    祖先指向不可穿越目录，检查路径 ≠ 访问路径）。单个结尾斜杠语义明确，归一化接受。
  - 形状校验/归一化块（`BEGIN/END SHAPE-CHECK v4`）在 `render-config.sh` 与
    `setup-certbot.sh` 中**逐字节同源**，回归断言 diff 该块，防 root 与 -w 漂移。
  - 形状守卫只作用于 `--issue`；只读的 `--status` 与安装动作 `--install` 不受影响。

---

## 原有 HTTP + IP 部署方式（快速验证）

```bash
# 首页：应 200，且响应里无 <UPSTREAM_HOST> 残留
curl -v http://139.9.101.203/
# 重定向：Location 应指向代理地址而非原站
curl -sSI http://139.9.101.203/about | grep -i location
# 残留检查：正文里 <UPSTREAM_HOST> 出现 0 次
curl -sS http://139.9.101.203/ | grep -c 'takomitkm.github.io'
```

HTTP 入口也可用 HTTPS 入口（启用后）：

```bash
curl -v https://your.domain.com/
curl -sSI https://your.domain.com/about | grep -i location
```

---

## 故障排查

| 症状 | 可能原因 | 处理 |
|---|---|---|
| 公网 IP 访问超时（服务器内 127.0.0.1 正常） | 云安全组未放行端口 | 控制台放行入方向 TCP 80（HTTPS 加 443） |
| 502 Bad Gateway + `upstream SSL certificate verify error` | 缺 `proxy_ssl_trusted_certificate` 或 CA 路径错 | 检查 `CA_BUNDLE`、`proxy_ssl_verify on` 的 CA；**不要关验证** |
| 502 + `no live upstreams` / 连不上 | upstream IP 全失效或不可达 | `--check` 看验证结果；`--validate-ip <ip>` 排查；static 模式换 IP |
| 页面里仍出现 `takomitkm.github.io` URL | `sub_filter_types` 没覆盖该 MIME，或 `sub_filter` 未生效（上游被压缩） | 确认 `Accept-Encoding ""`、该 MIME 在 `sub_filter_types`；正文文字里的仓库名（非 URL）属正常保留 |
| 301/302 跳到原 GitHub 域名 | `proxy_redirect` 没匹配 | 确认 `proxy_redirect` 两条规则与上游 Host 一致；看 `Location` 实际值 |
| HTTPS 握手失败 / 浏览器证书错误 | 证书域名不匹配、过期、或证书链不完整 | `openssl x509 -in <cert> -noout -subject -dates`；用 fullchain；`setup-certbot.sh --status` |
| HTTP→HTTPS 把公网 IP 也跳走了 | 配置被手改（跳转 server 排在前面成了默认 server） | 用 `render-config.sh --write` 重新生成（代理 server 必须第一个） |
| 启用 HTTPS 后 IP 访问失效 | `server_name`/默认 server 顺序错 | 同上看生成配置；`CLIENT_HTTPS_MODE=off` 可回退 |
| `duplicate MIME type "text/html"` 警告 | `sub_filter_types` 里重复写 `text/html` | 去掉它（`text/html` 是默认类型，无需列出；render-config 已不列） |
| `nginx -t` 失败 | 生成配置有语法/证书错误 | `render-config.sh --write` 会回滚；看它打印的 nginx -t 输出 |
| 自动更新后没变化 | 发现/验证无通过的 IP | 看 `/var/log/github-pages-proxy/update.log`；API 不可用或全部 IP 验证失败都会保留原配置 |
| `--check` 很慢 | 逐个 IP 做完整 TLS+HTTP 验证（每个 ~1s） | 正常现象 |

**日志位置**：
- nginx：`/var/log/nginx/github-pages-proxy.error.log`、`github-pages-proxy.access.log`
  （HTTPS 入口：`github-pages-proxy-https.*`）
- 自动更新：`/var/log/github-pages-proxy/update.log`

---

## 安全限制

- **HTTPS 入口需要域名和有效证书**；没有域名/证书时 `CLIENT_HTTPS_MODE=on` 的变量校验会失败。
- **纯 IP + HTTP 模式不提供客户端到服务器的传输加密**；中间链路上的内容可被窥探/篡改。
- **上游 TLS 验证与客户端 HTTPS 是两条独立的 TLS 链路**：`CLIENT_HTTPS_MODE` 只影响下游（浏览器→Nginx），
  上游（Nginx→GitHub）始终 HTTPS 且 `proxy_ssl_verify on`，**任何情况下都不关闭上游证书验证**。
- **GitHub Pages IP 自动发现不意味着这些 IP 全部都能保证目标站点回源成功**：
  `/meta` 只是官方公布的网段，是否可用取决于证书主机名、站点是否存在于该 IP 等；
  本项目的 `auto` 模式**必须通过六步验证才采用**（实测 `192.30.252.x` 就因证书不匹配被剔除）。
- 不代理任意用户指定的上游地址：上游 IP 固定为上一步发现的 Pages IPv4（或 static 指定值），
  `auto` 候选只来自 GitHub 官方 `/meta` 的 `pages` 字段。
- 不修改 GitHub Pages 仓库内容；不依赖用户改 DNS/Hosts/浏览器配置。
- `proxy_ssl_verify off` 永远不要用（本配置与文档都不提供该选项）。
- 证书私钥请保持 600 权限；`.env` 里不放敏感证书内容（只放路径）。

---

## 已实测（2026-12-25，真实服务器 139.9.101.203）

### 原有功能（static/off）
| 测试 | 结果 |
|---|---|
| `http://139.9.101.203/`（无端口号） | HTTP 200，残留 `<UPSTREAM_HOST>` 0 处 |
| 二级页面 `/about/` `/archives/` `/live/` | 200，残留 0 |
| CSS / JS / PNG / JSON | 200，MIME 正确 |
| 404 不存在路径 | 404 正确透传 |
| 301 重定向 `/about` | `Location: http://139.9.101.203/about/`（非原站） |
| 查询参数 `/?q=test&page=2` | 200，参数保留 |
| atom.xml | 26 个 URL 改写成功；残留 1 处为文章正文文本（非链接，正确保留） |
| 上游 TLS | `--resolve` 直连验证通过，HTTP 200 |

### 新功能测试矩阵（实际结果）
| 上游 IP 模式 | 客户端 HTTPS | 预期 | 实测结果 |
|---|---|---|---|
| static | off | 原有功能正常 | **PASS**（200 / 残留 0 / 二级页 200） |
| auto | off | 自动发现和验证正常 | **PASS**（upstream 4 IP，`/` 200 残留 0） |
| static | on | HTTPS 入口正常 | **PASS**（443 ssl 200，atom 26 处改写为 `https://DOMAIN`；80 仍 200） |
| auto | on | 两个功能同时正常 | **PASS**（auto upstream + 443 + 80；跳转 IP 不误跳） |

### 异常路径测试（实际结果）
| 场景 | 实测结果 |
|---|---|
| GitHub API 不可用 | `--apply` exit 1，**配置 md5 不变**（未覆盖） |
| 上游 IP 失效 | `--validate-ip 127.0.0.1` → INVALID（curl 60 / 连接失败） |
| TLS 证书验证失败/主机名不匹配 | `--validate-ip 192.30.252.153` → INVALID（证书主机名不匹配） |
| SITE 与证书不匹配 | `SITE=wrong.example.com --validate-ip 185.199.108.153` → INVALID |
| 上游 301/302/307/308 | mock 上游 302/307/308 → Location 均改写为 `http://139.9.101.203/target/`（无原域） |
| sub_filter HTML/CSS/JS/XML | mock 上游：HTML 绝对+协议相对、CSS、JS、XML 全部改写成功，0 残留（15/15 PASS） |
| HTTPS 证书过期 | 客户端 `curl --cacert` 报 `certificate has expired`；nginx 仍加载/可服务（`-k` 200） |
| Certbot 续期失败 | 设计：certbot 保留旧证书 + deploy-hook 只 reload；**未做真实续期失败演练**（无真实域名） |
| nginx 配置测试失败 | 坏证书 → `--write` 回滚：配置 md5 不变，服务仍 200（`exit=1`） |
| 自动更新期间服务中断 | 30 次请求全部 200（update 同时进行） |
| 未启用 HTTPS 时 IP 访问 | static/off 下 `http://139.9.101.203/` 200 / 残留 0（443 未监听） |
| Certbot 守卫 | USE_CERTBOT=off / DOMAIN 空 / 自备证书 → 全部拒绝；`CLIENT_HTTPS_MODE=on` 且证书缺失 → render 校验拦截 |

---

## 修复回归（2026-12-26）

针对 5 个源码审查问题的一次针对性修复。`tests/regression-test.sh`（离线，桩网络/certbot/nginx）
覆盖全部修复点；`tests/nginx-t-test.sh` 用真实 nginx 容器校验生成配置。

| 问题 | 修复 | 验证 |
|---|---|---|
| **P1** `--check` 目标域名与 `UPSTREAM_HOST` 脱节 | `github-pages-update-ips.sh` 从 `.env` 读 `UPSTREAM_HOST`（优先级 `SITE=` > `.env UPSTREAM_HOST` > 默认）；`render-config` auto 调用时显式 `SITE="$UPSTREAM_HOST"` | 桩测：目标=`mybrand.github.io` 非默认；真实网络：`.env UPSTREAM_HOST=不存在站点 → --validate-ip exit 1(404)`，改回真实站点 `→ exit 0 VALID` |
| **P1** README 首次签发组合被脚本拒绝 | `USE_CERTBOT=on + CLIENT_HTTPS_MODE=off` 改为合法 bootstrap（只写 80+acme，不开 443）；`setup-certbot.sh` 守卫放宽允许 off 下 `--issue` | 桩测：bootstrap 生成成功且含 acme、无 443、无 ssl_certificate；端到端 render→issue→render 三步 exit 全 0 |
| **P2** `--check` 失败仍 exit 0 | 失败路径 `exit 1`（成功 stdout 末行 IP 列表契约不变） | 桩测：meta 失败/全部 TLS 失败→exit 1；部分通过→exit 0 且末行 IP 列表原样 |
| **P2** root 下 `/tmp` 可预测文件名 | 全部改 `mktemp -d` 私有目录 + 随机后缀（update/render 各自），`trap` 统一清理 | 桩测：源码无 `/tmp/ghp-*` / `$CONF.tmp`；`curl -o` 实测落 mktemp 目录；预置旧名 symlink 不被跟随；跑完临时目录清零 |
| **P2** `HTTP_TO_HTTPS_REDIRECT=on` 时 SERVER_NAME×DOMAIN 重复匹配 | 新增校验：`SERVER_NAME` 含 DOMAIN / 为 `_` / 通配覆盖 DOMAIN → 拒绝并说明；redirect=off 不拦 | 桩测：三种冲突全拒绝，非匹配通配/纯 IP 放行；代理 server 仍排 301 server 之前 |

**安全校验未放松**（回归项）：`CLIENT_HTTPS_MODE=on` 时证书存在性仍强制；
`HTTP_TO_HTTPS_REDIRECT=on` 仍需 `CLIENT_HTTPS_MODE=on`；`setup-certbot` 自备证书/无 DOMAIN 仍拒绝；
`proxy_ssl_verify on` 全形状保持，无 `off`。

**默认/static/off 行为兼容**（回归项）：无 `.env` 全默认、显式 static/off 生成的配置与修复前逐字一致
（时间戳除外，`diff` 验证）。

**验证矩阵**（2026-12-26）：

| 手段 | 结果 |
|---|---|
| `bash -n` 三脚本 | 全 OK |
| `tests/regression-test.sh` @ Git Bash | PASS=73 FAIL=0 |
| `tests/regression-test.sh` @ WSL Ubuntu（Linux bash） | PASS=73 FAIL=0 |
| `tests/nginx-t-test.sh`（5 形状真 `nginx -t`）@ podman nginx:1.30.9 | static/https/https+certbot+redirect/certbot-bootstrap/auto-upstream 全 rc=0，无 duplicate MIME |
| bootstrap 配置实服务 ACME token | 容器内 curl `/.well-known/acme-challenge/tok123` → **200**，返回 token 内容 |
| 真实网络 `--check`（`api.github.com/meta`）| 6 候选全通过验证、exit 0（192.30.252.x 本次通过，与 12-25 不同，见「固定上游 IP 模式」复测补充） |

> **2026-12-26 复测补充**：README「固定上游 IP 模式」早前（2026-12-25，139 服务器出口）实测
> `192.30.252.153/154` TLS 主机名验证失败；本次从本机 WSL 出口跑真实 `--check`，这两个 IP
> **通过**了完整六步验证。结论：这两个 IP 的可用性随网络出口/边缘节点而异（这正是
> 「必须逐个验证、不能仅凭官方列表采用」的又一实例）；修复逻辑不依赖具体哪些 IP 可用。

> **NOT TESTED**：Certbot 真实签发/续期（需真实域名 DNS 指向本机 + 公网 80 验证，本环境无域名）；
> 相关脚本逻辑（守卫、变量校验、acme location 生成、bootstrap 组合、deploy-hook 参数）已用桩测 +
> 容器实服务验证。浏览器图形自动化验证未做（Agent 环境无图形浏览器）。

### 全仓审计（第二轮，2026-12-26，`tests/audit-test.sh`）

按 writing-tests 防御性审计对整个仓库再过一遍，新发现并修复 5 项，**撤销 1 项上轮误修**：

| 项 | 性质 | 处置 |
|---|---|---|
| `--write` 全新安装 + `nginx -t`/reload 失败 → 坏配置留在 conf.d | 真缺陷（实测残留 49 行） | 无备份时删除失败产物而非留下；有备份恢复不变 |
| `UPSTREAM_IP=10.0.0.999` 被 `^[0-9.]+$` 放行 | 真缺陷（nginx -t 通过、运行时才挂） | 逐段 octet ≤255 校验 |
| `SERVER_NAME=_`/通配被上轮冲突校验误拒 | **上轮修复的假阳性**（真 nginx 1.30.9 实测：精确匹配优先于通配/`_`，301 正常） | 收窄为只拦精确同名；`_`/通配放行并有 200/301 分流实测 + 容器告警核对 |
| `SERVER_NAME` 多主机名 + `off` 推导出含空白的 `REWRITE_TARGET`；`UPSTREAM_HOST`/`DOMAIN` 含空白；值含单引号进引号指令 | 静默畸形/注入面 | 生成前校验拒绝（合法多主机名 + 显式 `REWRITE_TARGET` 不受影响） |
| `text/html` 显式副本残留在 `.template` 与 deploy v1（render 产物早已去掉） | 副本漂移（README 自点名的 duplicate MIME 告警，实测坐实为 `[warn]`） | 三处产物统一去掉；audit 套件的静态扫描当回归门禁 |
| 本轮自引入：bak 清理写成 `[ -n "$bak" ] && rm` 作分支末语句 → 全新安装成功也 rc=1 | 改完当场被旧回归用例抓红 | 改显式 `if`；audit 补"成功路径退出码"用例钉住 |

验证：audit 65/65（Git Bash + WSL）；regression 73/73（两套 T6 断言按实测修正旧假阳性期望）；
`nginx-t-test` 扩到 7 形状 + 无 conflicting 告警核对（podman nginx:1.30.9，21/21）；
revert-check：audit 套件对修复前 HEAD 跑出 19 条**断言红**；突变抽验 2 处干净（守卫禁用→目标断言红、其余绿）。

### 第三轮（倒带元测试 + 复核，2026-12-26，`tests/audit-test.sh` 扩至 73 条）

用补完后的 skill 对第一轮树做独立倒带审计，实测复核后新增 2 个真修复、否决 2 个报告项：

| 项 | 判定 | 处置 |
|---|---|---|
| 精确同名冲突比较**漏大小写变体** | 真缺陷（真 nginx 实测：server_name 不区分大小写、先到先得，`GHP.Example.org` 照样吞掉 `ghp.example.org` 的 301） | 同名比较改大小写无关；红测先行（对 140c5fb 跑红）再转绿 |
| `UPSTREAM_IP=01.02.03.04` 等前导零/空段/双点被放行 | 真缺陷（nginx 把这类串**当主机名**通过 `-t`，运行时才挂） | IPv4 正则收紧：段无空、无前导零，octet≤255；接受/拒绝两侧成对断言 |
| mock 夹具与 render 产物的 `sub_filter_types` 无同源断言 | 测试缺口 | audit 加列表 diff 守卫（当前同源，防未来漂移） |
| "regression T4 固定名 grep 惰性" | **报告项否决**（实测：旧固定名可匹配、新 mktemp 写法静默，且 round-1 revert-check 曾真抓到旧代码——非惰性） | 不改正则；audit 加"检测器有效性"元守卫，把该结论钉成回归 |
| "F8 外另一处 `$CONF_PATH\.tmp[^.]` 惰性" | 同上，误报 | 同上 |

证据链：F4/F3 新用例对 `140c5fb`（修复前）**先红**（大小写 got=0、前导零 got=0），修复后 audit **73/73**、regression **73/73**（Git Bash + WSL）、nginx-t **21/21**（podman VM）；`static/off` 基线输出仍与最初版本逐字节一致。

### 第三轮针对性修复（任务书 2026-12-26，基线 de180b91）

| 问题 | 修复 | 验证 |
|---|---|---|
| **P1** `setup-certbot.sh` 对 webroot 做 `chmod -R 755`（递归改动用户已有文件/目录权限） | 移除递归 chmod；只补建缺失的 `<webroot>/.well-known/acme-challenge` 链目录，且只对**本脚本新建**的目录设 755；已有目录仅校验 others r-x 可穿越（nginx worker 读得到 token），不满足则拒绝 + 人工提示（如 `chmod a+rX`），绝不自动放开 | 回归 T9：预置 700 目录/640/600 文件跑 `--issue`，逐项断言权限不变、chmod 调用非递归且目标全在 allow-list；整棵已有树 mode 快照对拍；不可穿越链目录拒绝且不自动 chmod（Linux/WSL 全量断言，Git Bash 权限位为 no-op 时 SKIP） |
| **P2** `WEBROOT` 只走裸环境变量，`render-config` 的 acme `root` 硬编码 `/var/www/certbot` —— 自定义时 certbot 写入目录 ≠ nginx 提供目录，HTTP-01 静默 404 | 改为**单一配置源**：新 `.env` 键 `CERTBOT_WEBROOT`（默认值不变），`render-config` 写 `root`、`setup-certbot` 传 `-w` 都读它；移除裸 `WEBROOT=` 环境变量旁路；新增校验（绝对路径、无空白、无单引号，进 nginx root 指令前拦截） | 回归 T10：自定义 webroot 时断言生成配置 `root` == certbot 实收 `-w` == 配置值；默认值不填时产物逐字节不变；裸 `WEBROOT=` env 被忽略 |
| **P2** 自备证书守卫只拦「双配」——只填一半时 certbot 照跑，而 `render-config` 会拒绝该配置，签发后仍无法启用 HTTPS | 守卫拆三分支：双配→拒绝覆盖自备证书；单配→报「TLS 证书配置不完整」点名缺哪半并拒绝；皆空→放行 | 回归 T11：bootstrap(off)/稳态(on) × both/cert-only/key-only 六种组合逐个断言拒绝消息；皆空放行 |
| **P2** `test-github-pages-proxy.sh` 用固定 `/tmp/ghp-test-home.html`：可预测文件名、curl 失败时读**上次**旧结果假绿、残留不清理 | 改 `mktemp -d` 唯一目录 + `trap EXIT` 清理；curl 失败记 FAIL 并以非 0 退出，绝不读取旧文件；`PUB_IP` 可环境变量覆盖 | 回归 T12：预置哨兵旧文件跑失败路径 → 断言不出现残留检查段、非 0 退出、无临时残留；成功路径 exit 0 + 临时目录清零 |

验证（本轮）：`bash -n` 全部脚本 OK；audit **73/73**；regression **116/116**（旧 73 条保持绿 + 新增 43 条；Git Bash 下 2 条 POSIX 权限位断言按 `OSTYPE` 显式 SKIP、Linux 原生文件系统下全量执行，WSL Ubuntu 为 **122/122**）；nginx-t **24/24**（podman 真 nginx 1.30.9：原 7 形状 + 新增 certbot 自定义 webroot 形状，root 联动断言）。默认 static/off 与 bootstrap 产物对 `de180b91` **逐字节一致**（diff 为空）；`proxy_ssl_verify on` 全形状保持；无新第三方依赖（只增 `.env` 键与文档）。修复后的 `test-github-pages-proxy.sh` 对**线上 139.9.101.203 实跑**通过（首页 200/残留 0/二级页与资源全 200/404/301 Location 改写正确/exit 0/无临时残留）。**先红证据**：新用例对修复前三脚本运行，**24 条断言红**（T9 递归 chmod/默认值/绝对路径，T10 root≠-w，T11 全部单配形状放行，T12 固定名/mktemp/trap/失败读取/退出码），修复后全绿。

### 第四轮针对性修复（任务书 2026-12-26，基线 2c0dad2）

只处理两个已确认问题，不做无关重构：

| 问题 | 修复 | 验证 |
|---|---|---|
| **P2** `ensure_challenge_dir` 只看 webroot 及其下两级，漏掉 `/` 到 webroot 的祖先链——`webroot 755` + 父目录 `700`（如 `/root/certbot`）时 nginx worker 静默 404；`mkdir -p` + 只 chmod 最后一级在 `umask 077` 下留下 700 中间层 | `setup-certbot.sh` 从 `/` 起逐级走完整链到 `.well-known/acme-challenge`：已有目录**只校验 others 穿越位 `x`**（不要求 `r`，711 链合法）、绝不自动改权限；新建目录逐层 `mkdir` + `chmod 755`（不用 `mkdir -p`）。拒绝发生在任何创建之前，点名坏目录并提示 `chmod a+x`。符号链接组件 / `//` / `.` / `..` / `/` / 空白 / 单引号**显式拒绝**；结尾单斜杠归一化接受（避免假阳性守卫）。`BEGIN/END SHAPE-CHECK v4` 块在 `render-config.sh` 与 `setup-certbot.sh` 逐字节同源 | 回归 T13：正常链、祖先 700（保持 700 且零创建）、symlink 链（显式拒绝+不跟随）、`umask 077` 多级新建（5 级全穿越）、默认 `/var/www/certbot`（root 下）、6 种坏形状拒绝 ×2 脚本、结尾斜杠归一化接受、`--status` 不受形状守卫影响、形状块逐字节 diff |
| **P2** `test-github-pages-proxy.sh` 用 curl 默认不因 404/500 返回非零，HTTP 错误被误报为「全部请求成功」 | 改为严格断言：首页/4 个二级页面/3 个资源必须 **200** + 首页非空 + `takomitkm.github.io` 残留 **0**；`/nope-404` 必须 **404**；`/about` 必须 **301** 且 `Location` 以 `http://$PUB_IP` 开头、不含上游域名。任一断言失败计数 +1，仅全过 exit 0；保留 `mktemp` + `trap` + `PUB_IP` 覆盖 | 回归 T14：curl stub 逐项注入 10 种异常（`home404`/`home500`/`homeempty`/`resid`/`sub404`/`asset502`/`not404`/`redir200`/`badloc`/`noloc`）全部非 0；好路径 exit 0 且无临时残留；T12 仍验失败不读旧结果 |

验证（第四轮）：`bash -n` 全部脚本 OK；regression 基线 116 条保持绿 +
新增 T13/T14 与 T12 契约收紧共 **+54 条**（Git Bash **149/149**，其中 2+2 条 POSIX 权限位断言按 `OSTYPE` 显式 SKIP；WSL Ubuntu uid1000 **167/167**、podman VM root **170/170** 零 SKIP，含默认 `/var/www/certbot` 与 symlink/umask 断言）；
audit **73/73**；nginx-t **24/24**（真 nginx 1.30.9，8 形状无 `proxy_ssl_verify off`）；
默认 static/off 与 bootstrap 产物对 `2c0dad2` **逐字节一致**；无新第三方依赖。
**先红证据**：新测试对 `2c0dad2` 三脚本运行，**38 条断言红**（祖先 700 放行且先创建
后拒绝、symlink 被跟随、umask 077 中间层 700、默认 `/var/www` 700、6 种形状放行、
10 种 HTTP 异常全部 exit 0），修复后全绿。

---

## 文件

| 文件 | 用途 |
|---|---|
| [`.env.example`](.env.example) | **完整配置示例**（所有变量 + 默认值/说明） |
| [`render-config.sh`](render-config.sh) | 配置生成器：读 `.env` → 校验 → 生成 → 备份 → `nginx -t` → 回滚保护 → reload |
| [`github-pages-update-ips.sh`](github-pages-update-ips.sh) | 上游 IP 自动发现 + 验证 + 更新（`--check` / `--apply` / `--validate-ip` / `--current` / `--validate-once`） |
| [`setup-certbot.sh`](setup-certbot.sh) | 可选 Certbot 集成（`--install` / `--issue` / `--status`；自备证书/半配置拒绝；webroot 走 `CERTBOT_WEBROOT`，无递归 chmod、全祖先链可穿越校验、歧义路径显式拒绝） |
| [`github-pages-proxy.conf`](github-pages-proxy.conf) | 本次部署实例（static/off，已填好变量） |
| [`github-pages-proxy.conf.template`](github-pages-proxy.conf.template) | 旧的手动模板（占位符，仅基础变量） |
| [`deploy-github-pages-proxy.sh`](deploy-github-pages-proxy.sh) | 初始部署脚本（v1，static/off） |
| [`test-github-pages-proxy.sh`](test-github-pages-proxy.sh) | 从本机验证脚本（`mktemp`+`trap`；严格 HTTP 200/404/301 + Location/正文残留断言，全过才 exit 0） |
| [`tests/mock-upstream-test.sh`](tests/mock-upstream-test.sh) | 用本地 mock 上游验证 sub_filter 各 MIME + 3xx `proxy_redirect`（服务器上跑） |
| [`tests/regression-test.sh`](tests/regression-test.sh) | 2026-12-26 修复的离线回归测试（桩 curl/certbot/nginx/systemctl；Git Bash 与 Linux bash 均可跑） |
| [`tests/audit-test.sh`](tests/audit-test.sh) | 全仓审计第二轮的缺口测试（.env 解析边角、校验矩阵、守卫、--write 失败路径、静态产物一致性；离线） |
| [`tests/nginx-t-test.sh`](tests/nginx-t-test.sh) | 用 podman/docker 真 nginx 容器 `nginx -t` 校验八种生成形状（static/https/https+certbot+redirect/bootstrap/auto/custom-webroot/underscore/wildcard；需容器运行时） |
| [`DEPLOYMENT.md`](DEPLOYMENT.md) | 初始部署记录（含回滚命令） |

---

## 技术约束

- 普通 **Nginx**（Debian 官方包），不重新编译、不用 OpenResty、不用 Lua、不用第三方 Nginx 模块。
- 只用官方 `ngx_http_sub_module`（`sub_filter`）+ `ngx_http_proxy_module`（`proxy_pass`/`proxy_redirect`）。
- 上游 **TLS 证书强制验证**（`proxy_ssl_verify on`），绝不关闭。
- 下游 HTTP + IP 默认；`CLIENT_HTTPS_MODE=on` 才加 HTTPS（需域名+证书，证书不伪造）。
- 不代理任意用户指定的上游地址（上游 IP 为 GitHub Pages 固定 IP 或 `/meta pages` 验证结果）。
- 未启用的功能不引入额外依赖（`auto` 只用 curl + python3 解析 JSON；`CLIENT_HTTPS_MODE=on` 的 Certbot 仅在显式 `setup-certbot.sh --install` 时安装）。
