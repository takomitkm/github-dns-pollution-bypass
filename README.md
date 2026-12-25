# GitHub DNS Pollution Bypass — Nginx Configuration

通过一台有公网 IP 的 Nginx 服务器反向代理 GitHub Pages，让国内用户绕过被 DNS 污染的
`*.github.io` 域名，直接用服务器 IP（或你自己的域名）访问 GitHub Pages 内容。

**为什么需要**：`takomitkm.github.io` 这类 GitHub Pages 域名在国内常被 DNS 污染/阻断。
本配置把流量引到一台国内可达的 Nginx，由它直连 GitHub Pages 的**固定 IP**（绕过 DNS），
并在返回内容里把原站 URL 改写成代理地址，使用户后续的页面、图片、CSS、JS 都继续走代理。

---

## 架构

```
浏览器 (国内用户)
   │  http://<SERVER_IP>/  (无端口号，走 80)
   ▼
Nginx (本配置)  ── 监听 <LISTEN_PORT>
   │  proxy_pass https://<UPSTREAM_IP>   (固定 IP，绕过 DNS)
   │  Host / SNI = <UPSTREAM_HOST>
   │  TLS 证书强制验证 (proxy_ssl_verify on)
   ▼
GitHub Pages (<UPSTREAM_HOST>)
   │  返回内容里所有 <UPSTREAM_HOST> 的 URL
   │  sub_filter 改写为 <REWRITE_TARGET>
   ▼
浏览器看到 <REWRITE_TARGET>，站内链接/资源继续走代理
```

---

## 变量清单（你唯一需要改的部分）

所有自定义项都在 [`github-pages-proxy.conf.template`](github-pages-proxy.conf.template) 里以 `__VARIABLE__`
占位符标记。**只有下表这些是你按自己站点/服务器改的，其余配置是通用且应保持的。**

| 变量 | 占位符 | 说明 | 本次部署实例值 |
|---|---|---|---|
| 监听端口 | `__LISTEN_PORT__` | 用户访问入口端口。**80** = 无需端口号直接访问；被占用才换别的 | `80` |
| 服务器主机名/IP | `__SERVER_NAME__` | 用户访问你的服务器所用的 Host。纯 IP 填公网 IP；接域名后可填域名（空格分隔多个） | `139.9.101.203` |
| 上游固定 IP | `__UPSTREAM_IP__` | GitHub Pages 固定 IPv4（见下方「GitHub Pages 固定 IP」），绕过 DNS 的关键 | `185.199.111.153` |
| 上游 Host/SNI | `__UPSTREAM_HOST__` | 你的 GitHub Pages 域名（`<用户名>.github.io`），用于 `Host` 头与 TLS SNI | `takomitkm.github.io` |
| CA Bundle 路径 | `__CA_BUNDLE__` | 系统 CA 证书包路径。Debian/Ubuntu 为 `/etc/ssl/certs/ca-certificates.crt`；RHEL/CentOS 为 `/etc/pki/tls/certs/ca-bundle.crt` | `/etc/ssl/certs/ca-certificates.crt` |
| 改写目标（完整） | `__REWRITE_TARGET__` | 正文里原站 URL 被改写成什么。纯 HTTP = `http://<SERVER_NAME>`；接域名后 = `http://你的域名`；HTTPS 后 = `https://你的域名` | `http://139.9.101.203` |
| 改写目标（仅主机） | `__REWRITE_TARGET_HOST__` | 协议相对 `//` 形式的改写目标，只写主机名（不含协议） | `139.9.101.203` |

**变量之间的约束**（改一个可能连带另一个）：
- `__REWRITE_TARGET__` 依赖 `__SERVER_NAME__`（纯 IP 访问时二者一致；接域名后用域名）。
- `__REWRITE_TARGET_HOST__` 是 `__REWRITE_TARGET__` 去掉协议的部分。
- `__UPSTREAM_HOST__` 出现 4 处（`proxy_set_header Host`、`proxy_ssl_name`、`sub_filter` 的源、`proxy_redirect` 的源），改时要全部同步。
- `sub_filter` 三条规则的**顺序敏感**：先 `https://` 和 `http://`（全 URL），最后 `//`（协议相对），避免重复替换。

### 本次部署实例的完整替换值

| 占位符 | 值 |
|---|---|
| `__LISTEN_PORT__` | `80` |
| `__SERVER_NAME__` | `139.9.101.203` |
| `__UPSTREAM_IP__` | `185.199.111.153` |
| `__UPSTREAM_HOST__` | `takomitkm.github.io` |
| `__CA_BUNDLE__` | `/etc/ssl/certs/ca-certificates.crt` |
| `__REWRITE_TARGET__` | `http://139.9.101.203` |
| `__REWRITE_TARGET_HOST__` | `139.9.101.203` |

---

## GitHub Pages 固定 IP

GitHub Pages 官方固定 IPv4（`<用户名>.github.io` 解析到这些之一，**直连 IP 需用 `--resolve` 或 SNI 正确**）：

```
185.199.108.153
185.199.109.153
185.199.110.153
185.199.111.153
```

用哪个都行，`Host`/`SNI` 正确 GitHub 就会按域名路由。本次用 `185.199.111.153`。
（这些是 GitHub 官方 Pages 固定 IP；若你的 Pages 用自定义域名 `CNAME`，仍指向这些 IP。）

---

## 部署步骤（Debian/Ubuntu，Nginx 官方包）

```bash
# 1. 安装 Nginx（官方包自带 ngx_http_sub_module + ngx_http_proxy_module，无需重新编译）
sudo apt-get update && sudo apt-get install -y nginx
nginx -V 2>&1 | grep -- '--with-http_sub_module'   # 确认模块存在

# 2. 复制模板并替换变量（把 __VARIABLE__ 换成你表里的值）
sudo cp github-pages-proxy.conf.template /etc/nginx/conf.d/github-pages-proxy.conf
sudo sed -i \
  -e 's/__LISTEN_PORT__/80/g' \
  -e 's/__SERVER_NAME__/139.9.101.203/g' \
  -e 's/__UPSTREAM_IP__/185.199.111.153/g' \
  -e 's/__UPSTREAM_HOST__/takomitkm.github.io/g' \
  -e 's|__CA_BUNDLE__|/etc/ssl/certs/ca-certificates.crt|g' \
  -e 's/__REWRITE_TARGET__/http:\/\/139.9.101.203/g' \
  -e 's/__REWRITE_TARGET_HOST__/139.9.101.203/g' \
  /etc/nginx/conf.d/github-pages-proxy.conf

# 3. 若 Debian 默认站点监听 80（listen 80 default_server），移出 sites-enabled 避免冲突
sudo mv /etc/nginx/sites-enabled/default /etc/nginx/sites-available/default.disabled 2>/dev/null || true

# 4. 语法检查 + 重载
sudo nginx -t && sudo systemctl reload nginx && sudo systemctl enable nginx
```

---

## 验证（从任何能访问服务器的机器）

```bash
# 首页：应 200，且响应里无 <UPSTREAM_HOST> 残留
curl -v http://139.9.101.203/
# 重定向：Location 应指向代理地址而非原站
curl -sSI http://139.9.101.203/about | grep -i location
# 残留检查：正文里 <UPSTREAM_HOST> 出现 0 次
curl -sS http://139.9.101.203/ | grep -c 'takomitkm.github.io'
```

**注意**：若服务器是云厂商（华为云/阿里云/腾讯云…），还需在**云安全组**放行监听端口
（入方向 TCP `<LISTEN_PORT>`，源 `0.0.0.0/0`）。服务器本地防火墙（ufw/firewalld/iptables）
默认通常放行，安全组是独立的一层。

---

## 接入你自己的域名

### HTTP（不带端口，推荐先做）
```bash
# 1. DNS：域名 A 记录指向 <SERVER_IP>（如 139.9.101.203）
# 2. server_name 加域名：server_name 139.9.101.203 你的域名.com;
# 3. 改写目标改成域名：__REWRITE_TARGET__ = http://你的域名.com
#    __REWRITE_TARGET_HOST__ = 你的域名.com
sudo nginx -t && sudo systemctl reload nginx
```
此时访问 `http://你的域名.com/`（无需指定端口，DNS 指向 IP 即走 80）。

### HTTPS（接域名后推荐）
```bash
sudo apt-get install -y certbot python3-certbot-nginx
sudo certbot --nginx -d 你的域名.com     # 自动加 443 监听 + 证书 + HTTP→HTTPS 跳转
# 然后把 __REWRITE_TARGET__ 改成 https://你的域名.com，reload
```
`certbot --nginx` 会自动改配置加 443；之后把 `sub_filter`/`proxy_redirect` 的改写目标改为
`https://你的域名.com` 保持一致。

---

## 已实测（本次部署，2026-12-25）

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

---

## 文件

| 文件 | 用途 |
|---|---|
| [`github-pages-proxy.conf.template`](github-pages-proxy.conf.template) | **模板**（占位符版本，改这个） |
| [`github-pages-proxy.conf`](github-pages-proxy.conf) | 本次部署实例（已填好变量） |
| [`deploy-github-pages-proxy.sh`](deploy-github-pages-proxy.sh) | 幂等部署脚本（在服务器上跑） |
| [`test-github-pages-proxy.sh`](test-github-pages-proxy.sh) | 从本机验证脚本 |
| [`DEPLOYMENT.md`](DEPLOYMENT.md) | 完整部署记录（含回滚命令） |

---

## 技术约束

- 普通 **Nginx**（官方包），不重新编译、不用 OpenResty、不用 Lua。
- 只用官方 `ngx_http_sub_module`（`sub_filter`）+ `ngx_http_proxy_module`（`proxy_pass`/`proxy_redirect`）。
- 上游 **TLS 证书强制验证**（`proxy_ssl_verify on`），绝不关闭。
- 下游 HTTP（无证书时不伪造 HTTPS）；接域名后可 `certbot` 升级 HTTPS。
- 不代理任意用户指定的上游地址（上游 IP 硬编码为 GitHub Pages 固定 IP）。
