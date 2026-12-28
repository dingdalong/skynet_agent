# 外网安全访问部署指南

本文说明如何在不内置反向代理与证书管理的前提下，将部署在服务器上的 `skynet_agent` 通过成熟的同机第三方反向代理或隧道（Cloudflare Tunnel、Nginx Proxy Manager、Nginx、Caddy）以单一 HTTPS 域名暴露给 Web、macOS 与 iOS 客户端安全访问。

完整环境变量与部署模式说明见[配置说明](CONFIGURATION.md)，网关连接与鉴权机制见[Agent WebSocket 网关](architecture/AGENT_GATEWAY.md)。

## 架构概览

三端客户端共用同一个外部 HTTPS 入口，由同机外部反代或隧道终结 TLS 后转发至本机唯一回环入口 `127.0.0.1:18788`：

```mermaid
flowchart LR
    Web["Web 浏览器 (Cookie + Origin)"] -->|"HTTPS / WSS"| Edge["同机反代或隧道\n(Cloudflare Tunnel / NPM / Nginx / Caddy)"]
    Apple["iOS / macOS 原生客户端 (Bearer)"] -->|"HTTPS / WSS"| Edge
    Edge -->|"HTTP/1.1 + WS\n127.0.0.1:18788"| Entry["local-entry (hostNetwork)"]
    Entry -->|"LOCAL_ENTRY_CIDR (/32)"| WC["web-client (Nginx)"]
    WC -->|"规范 Host + X-Forwarded-Proto: https"| GW["Gateway (.gateway)"]
    SB["沙盒 Pod (apps Namespace)"] -.->|"入口矩阵强制隔离\n主域/外网域 403，仅测试子域 200"| WC
```

核心边界：

- **单一上游入口**：外部反代只需转发到 `http://127.0.0.1:18788`（包含 Web 页面、`/auth/*`、`/agent` WebSocket 与 `/apps/*` 64 MiB 流式通道；`18788` 为默认 `WEB_CLIENT_PORT`，若通过 `WEB_CLIENT_PORT=<新端口> ./server/setup-ui.sh` 或部署文件调整了端口，须同步更新外部反代上游、Cloudflare Tunnel 目标及 SSH 端口转发）。`127.0.0.1:18787`（原生直连口）与 `127.0.0.1:18790`（内置 Gitea OCI 拉镜口）仅保留本机回环，绝不对外暴露。
- **本机与外网双入口并存**：设置 `PUBLIC_ORIGIN` 是在保留本机入口（`http://localhost:18788/`，以及 `http://127.0.0.1:18788/` 的 GET/HEAD 页面跳转别名）的前提下额外允许该 HTTPS 域名，绝不会把本机用户强制跳到公网，也不会把公网用户重定向回 `localhost`。两边共享同一 Gateway 与业务数据，但在浏览器中各自维护独立来源与会话（本机按端口签发 `skynet_session_v1_<port>`，公网签发带 `Secure` 的 `skynet_session_v1`），互不串用；停止外层反代后本机入口仍照常工作。通过 `./server/setup-ui.sh` 暂停入口进行维护期间，外网反代请求会被向导直接拒绝（向导仅接受无转发头的精确 `127.0.0.1:<端口>` 本机访问与一次性终端启动凭据），公网用户无法访问或操作安装向导。
- **入口访问矩阵强制隔离**：`web-client` 依据 `LOCAL_ENTRY_CIDR` 校验真实来源地址。`<project>-apps` 中的沙盒 Pod 即使绕过内置浏览器代理直连 `web-client` Service，访问本机主站（`localhost`）、IP 别名（`127.0.0.1`）与外网域名也会在 Nginx 入口被直接拒绝（`403`），仅合法独立测试子域放行（`200`）；沙盒内的 `localhost` 始终指向沙盒自身的开发预览服务。同时，带有反代转发头（`X-Forwarded-Proto` / `X-Forwarded-For` / `X-Forwarded-Host` / `Forwarded` / `CF-Connecting-IP`）的请求若试图访问本机回环或 `.localhost` 域，也会被 `web-client` 直接拒绝（`403`），绝不触发本机跳转。
- **连接保活与僵尸回收**：Gateway 内置 25 秒周期的协议层 WebSocket `Ping` 保活，并在连接连续 60 秒无任何入站帧（含 `Pong` 与业务帧）后于 60–85 秒窗口内自动回收半开连接，适配常见反代 60–100 秒空闲超时。
- **独立测试版边界**：外网单域名部署暂不支持在远程浏览器打开子应用独立测试版（Web 与 macOS 客户端点击时会给出明确提示；本机回环连接照常可用，集群内 Agent 浏览器沙盒自测不受影响）。

## 外网配置项

外网适配仅新增 2 个可选部署变量，与既有 `LOCAL_ENTRY_CIDR` 一起通过环境变量或 `server/.deploy.env`（已列入 `.gitignore`）传入：

| 变量 | 默认值 | 说明与校验规则 |
| --- | --- | --- |
| `PUBLIC_ORIGIN` | 空（关闭外网） | 精确外网 HTTPS 来源，格式 `https://<域名>[:<端口>]`（域名自动转小写并规范去掉默认 `:443`，保留非标端口如 `:8443`）。留空时为纯本机模式，仅允许规范 `localhost[:<port>]`、`127.0.0.1[:<port>]` 页面别名及合法独立测试子域，其余返 `403`；非空时禁止 `http://`、路径、查询串、通配符与回环地址，启动期非法直接退出 |
| `REAL_IP_HEADER` | `X-Forwarded-For` | 当 `PUBLIC_ORIGIN` 非空时，`web-client` 用于还原真实客户端 IP 并执行按 IP（IPv4 单地址、IPv6 按 `/64` 网段）限流的请求头，仅允许 `X-Forwarded-For` 或 `CF-Connecting-IP`（拒绝 `X-Real-IP` 等其他值）。`web-client` 固定关闭 `real_ip_recursive`，防止客户端伪造前置转发头绕过限流 |
| `LOCAL_ENTRY_CIDR` | `10.42.0.1/32` | K8s 中 `local-entry` 到达 `web-client` Pod 时的精确单主机 **IPv4 `/32`** 来源地址，同时用于入口访问矩阵与真实 IP 信任来源，启动期拒绝宽网段与非 IPv4 |

应用或变更配置步骤：

1. 在 `server/.deploy.env` 中追加或修改 `PUBLIC_ORIGIN` 与 `REAL_IP_HEADER`（后续重新运行 `./server/setup-ui.sh` 保存其他配置时会自动无损保留这三项外网参数）：
   ```dotenv
   PUBLIC_ORIGIN=https://skynet.example.com
   REAL_IP_HEADER=CF-Connecting-IP
   ```
2. 执行免重建滚动生效（使用自定义部署文件时显式传入同一 `DEPLOY_ENV_FILE`）：
   ```bash
   SKIP_BUILD=1 ./server/start.sh
   ```
   Kubernetes 会自动滚动更新 `web-client` Pod 使新配置生效。

## 方案一：Cloudflare Tunnel（推荐）

适合无公网 IP 或不想在路由器开放入站端口的部署环境，在运行 `skynet_agent` 的同一台宿主机运行 `cloudflared`：

1. 在 Cloudflare Zero Trust 控制台创建 Tunnel 并在宿主机安装运行 `cloudflared`。
2. 在该 Tunnel 的 **Public Hostname** 中新增一条规则：
   - **Subdomain / Domain**：例如 `skynet.example.com`
   - **Service Type**：`HTTP`
   - **URL**：`127.0.0.1:18788`
3. 在 `server/.deploy.env` 写入并执行 `SKIP_BUILD=1 ./server/start.sh`：
   ```dotenv
   PUBLIC_ORIGIN=https://skynet.example.com
   REAL_IP_HEADER=CF-Connecting-IP
   ```

注意事项：

- **严禁配置兜底通配规则指向 `18788`**：Tunnel 中仅按精确公网域名配置 Public Hostname（如 `skynet.example.com`），不要使用通配符或将最末条 catch-all 规则指向 `127.0.0.1:18788`（catch-all 保持 `http_status:404`）。
- **不要给主域名开启阻塞式 Cloudflare Access 登录页或交互式挑战**：Web 浏览器虽可跳转认证，但 iOS / macOS 原生客户端直连 `/auth/*` 与 `/agent` 时无法完成第三方网页登录跳转，会被直接拦截。
- **上传体积边界**：Cloudflare 免费版单次请求体上限为 `100 MiB`，平台 `/apps/` 通道上限 `64 MiB` 与 Agent 业务文件上传上限 `50 MiB` 均在其允许范围内。

## 方案二：Nginx Proxy Manager（NPM）

> **k3s 80/443 端口前置检查（方案二与方案三必看）**：k3s 默认内置 Traefik Ingress Controller 并经 ServiceLB 占用宿主机 `80` / `443` 端口。若在同一宿主机部署 NPM、Nginx 或 Caddy 监听 `80`/`443`，必须先关闭 k3s 内置 Traefik（在 `/etc/rancher/k3s/config.yaml` 中加入 `disable: ["traefik"]`，或在安装 k3s 时传入 `--disable=traefik` 并重启 `k3s`），否则外网流量会被 Traefik 抢先接管。方案一（Cloudflare Tunnel）采用主动出站连接，不监听 `80`/`443`，不受此影响。

适合已有公网 IP / 端口转发，希望通过图形界面申请并续期 Let's Encrypt 证书的场景：

1. **同机运行网络模式**：NPM 与 `skynet_agent` 部署在同一宿主机时，请为 NPM 容器启用 `network_mode: host`，使其可以直接访问宿主机 `127.0.0.1:18788`（第一层暂不要求对外暴露 `18788` 到非回环网卡）。
2. 在 NPM 中新增 **Proxy Host**：
   - **Details**：Domain Names 仅填写精确公网域名（如 `skynet.example.com`，勿设通配符；并在 NPM Settings 中保持 Default Site 为 `404 Page` 或 `Close Connection`，绝不转发至 `18788`——NPM 按精确 `server_name` 匹配该站点，且 `web-client` 已在入口端拒绝携带反代转发头访问本机回环或 `.localhost` 域），Scheme 选 `http`，Forward Hostname / IP 填 `127.0.0.1`，Forward Port 填 `18788`，开启 **Websockets Support**。
   - **SSL**：申请或选择对应证书，开启 **Force SSL**（推荐同时开启 HTTP/2 Support）。
   - **Advanced**：填入以下 4 行配置，保证 64 MiB 流式传输不缓冲、WebSocket 长连接不被提前断开（注意：不要在 NPM 的 Advanced 顶层填写 `proxy_set_header`，因为 NPM 模板内置的 `location /` 自带 `proxy_set_header` 会覆盖父级继承）：
     ```nginx
     client_max_body_size 64m;
     proxy_request_buffering off;
     proxy_buffering off;
     proxy_read_timeout 3600s;
     ```
3. 在 `server/.deploy.env` 写入并执行 `SKIP_BUILD=1 ./server/start.sh`：
   ```dotenv
   PUBLIC_ORIGIN=https://skynet.example.com
   REAL_IP_HEADER=X-Forwarded-For
   ```
   若对外使用非标准 HTTPS 端口（例如 `https://skynet.example.com:8443`），`PUBLIC_ORIGIN` 须包含端口；`web-client` 已兼容旧版 NPM（2.16.0 及更早版本）转发 `Host` 时省略端口的行为，并会自动向 Gateway 回填规范 `Host`。

### Cloudflare 套 NPM（双层反代）的真实 IP 信任前提

如果前端走 Cloudflare 代理、后端再经 NPM 转发至 `127.0.0.1:18788`，只有满足以下**任一强信任条件**时，才可将 `REAL_IP_HEADER` 设为 `CF-Connecting-IP`：

- NPM 不对外开放公网入站端口，所有外网流量**仅经由 Cloudflare Tunnel 私有回源**到达内网 NPM；或
- NPM 严格校验**站点专属自定义回源客户端证书**（Custom / Per-Zone Authenticated Origin Pulls）。

若使用 **Cloudflare Tunnel 私有回源至 NPM**，Tunnel 的 Public Hostname **必须指向 NPM 的 HTTPS 端口（`https://<内网地址>:443`）**并配置匹配的 TLS Server Name，切勿指向 `http://...:80`——否则 NPM 会向下游转发 `X-Forwarded-Proto: http` 导致 `web-client` 返回 `403`，在 NPM 开启 **Force SSL** 时还会触发 301 重定向死循环。

切勿仅依赖「防火墙仅放行 Cloudflare 公开回源 IP 网段」或「全局共享 AOP 证书」就信任 `CF-Connecting-IP`——这两项由多个 Cloudflare 客户共享，无法证明请求确实经过你自己的站点。若无法满足上述条件，建议改为**方案一（Cloudflare Tunnel 直连 `127.0.0.1:18788`）**以减少转发层级并闭合信任链。

## 方案三：通用 Nginx / Caddy

与方案二相同，在 k3s 同机监听 `80`/`443` 前请先关闭 k3s 内置 Traefik（见方案二顶部提示）。

### 通用 Nginx

同机 Nginx 反代必须同时做到两点：
1. **严格拒绝非预期域名**：添加独立的 `default_server` 块直接断开未知域名/IP 直连（避免本 `server` 块退化为 443 默认站点）；
2. **显式固定规范公网 `Host` 并清洗转发头**：将 `Host` 固定写为与 `PUBLIC_ORIGIN` 一致的规范权威地址（如 `skynet.example.com`，非标端口写 `skynet.example.com:8443`，切勿透传 `$http_host`），并用 `$remote_addr` 覆盖 `X-Forwarded-For`（切勿使用 `$proxy_add_x_forwarded_for` 透传客户端伪造的左侧 IP）：

```nginx
# 兜底拒绝所有未匹配域名与公网 IP 直连，防止请求落入下方业务 server 块
server {
    listen 443 ssl http2 default_server;
    ssl_reject_handshake on;
}

server {
    listen 443 ssl http2;
    server_name skynet.example.com;

    ssl_certificate     /path/to/fullchain.pem;
    ssl_certificate_key /path/to/privkey.pem;

    client_max_body_size 64m;

    location / {
        proxy_pass http://127.0.0.1:18788;
        proxy_http_version 1.1;
        proxy_set_header Host skynet.example.com;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
```

对应 `server/.deploy.env`：

```dotenv
PUBLIC_ORIGIN=https://skynet.example.com
REAL_IP_HEADER=X-Forwarded-For
```

### Caddy

同机 Caddy 默认仅匹配显式声明的站点域名、自动申请证书与支持 WebSocket 并设置标准转发头；显式固定上游 `Host` 并关闭响应缓冲即可：

```caddyfile
skynet.example.com {
    reverse_proxy 127.0.0.1:18788 {
        header_up Host skynet.example.com
        flush_interval -1
    }
}
```

对应 `server/.deploy.env` 设置 `PUBLIC_ORIGIN=https://skynet.example.com`（`REAL_IP_HEADER` 保持默认 `X-Forwarded-For`）。

## WireGuard 等私有 VPN 访问说明

Web（`window.isSecureContext`）与 Apple 原生客户端（`ServerOrigin`）对所有非本机回环地址均强制要求精确 `https://`（拒绝明文 `http://`）。因此通过 WireGuard、Tailscale 等私有网络访问时，同样需要在同机运行支持 HTTPS 证书的反向代理（反代监听 WireGuard 网卡地址并配置有效证书，上游仍指向 `127.0.0.1:18788`），再在 `server/.deploy.env` 中配置对应 `PUBLIC_ORIGIN`。

## 客户端连接方式

- **Web 端**：浏览器直接访问 `https://skynet.example.com` 并登录。服务端检测到上游 `X-Forwarded-Proto: https` 后自动为 `skynet_session_v1` Cookie 附加 `Secure` 属性（完整属性 `Path=/; HttpOnly; SameSite=Strict; Secure`）。
- **macOS / iOS 原生端**：在登录页服务器地址栏填写 `https://skynet.example.com`（底层 WebSocket 自动走 `wss://skynet.example.com/agent` 并使用 Bearer 令牌鉴权，无需单独开放 `18787`）。

## 上线安全核对单

对外暴露前逐项确认：

1. **已完成首次超管注册且使用高强度密码**：首次超管注册依赖启动日志中的随机 `bootstrap_key`，上线前先在服务器完成首个超级管理员注册。
2. **确认公开注册关闭**：除非明确需要对外开放注册，否则保持「设置 → 用户管理」中的公开注册为关闭状态。
3. **验证外网登录限流已生效**：开启 `PUBLIC_ORIGIN` 后，`web-client` 会对外网 `/auth/login` 与 `/auth/register` 额外施加按 IPv4 单地址与 IPv6 `/64` 网段的严格限流（`12r/m`，`burst=6`），防止单来源耗尽 Gateway 全局密码额度。
4. **防火墙封禁内部端口**：确保云安全组与宿主机防火墙禁止公网访问 `18788`、`18787`、`18790` 及任何 K8s 内部端口。
5. **实测交付检查**：
   - 测试环境可运行 `sh server/tests/integration/external_access_smoke.sh` 验证隔离集群下模拟 HTTPS 回源（不含公网 TLS）的 `Secure` Cookie、原生 Bearer 明文 WS Upgrade(101) 与双向帧收发、`/apps/` `64 MiB` 放行与超限 `413` 边界以及真实沙盒 Pod 访问矩阵；完整 `64 MiB` 流式上传校验见 `make client-e2e`。
   - 实际服务器上线后，使用真机完成真实公网 HTTPS/WSS 建连、iOS 前台 Wi-Fi ↔ 4G/5G 切网恢复、macOS 与 Web 同域登录，以及 Agent 项目文件 `50 MiB` 上传成功与超限拒收核验。

## 常见错误速查

| 现象 / 状态码 | 常见原因 | 排查与处理 |
| --- | --- | --- |
| 首页 `302` 重定向循环 | 反代误将上游 `Host` 改写为 `127.0.0.1:<端口>` 或未固定规范公网 `Host`，或 `Cloudflare Tunnel` 误指向开启了 Force SSL 的 NPM `80` 端口 | 确认反代固定发送与 `PUBLIC_ORIGIN` 一致的规范 `Host` 且绝不写 `localhost` / `127.0.0.1`；使用 Cloudflare Tunnel 回源 NPM 时必须指向 `https://...:443`；本机直接访问 `http://localhost:<端口>/` 检查是否 200 |
| `404` / 证书不对 / 请求未进反代 | 同机 k3s 默认内置 Traefik 占用了宿主机 `80`/`443` 端口 | 在 `/etc/rancher/k3s/config.yaml` 添加 `disable: ["traefik"]` 并重启 `k3s`，确认 `80`/`443` 由 NPM / Nginx / Caddy 监听 |
| `403 Forbidden` | 访问域名或端口与 `PUBLIC_ORIGIN` 不一致；反代未传 `X-Forwarded-Proto: https`；反代把转发头透传到 `localhost` / `127.0.0.1`；跨站 `Origin`；直接向 `127.0.0.1` 发起 `/auth/*`、`/agent` 或 `/apps/*`；访问已移除的旧主站 `skynet-<端口>.localhost`；外网请求 `/auth/test-ticket`；或 `LOCAL_ENTRY_CIDR` 与集群实际来源不匹配 | 核对实际浏览器地址、`server/.deploy.env` 的 `PUBLIC_ORIGIN` 与 `LOCAL_ENTRY_CIDR`；确认反代转发 `X-Forwarded-Proto: https` 与规范 `Host`；查看 `kubectl -n skynet-agent-core logs deploy/web-client`（排查时勿打印 Cookie、授权头或启动链接凭据） |
| `413 Content Too Large` | 反代默认上传体上限过小（如 Nginx 默认 `1m`），或业务文件超过 Agent `50 MiB` / 通道 `64 MiB` 上限 | 在 NPM Advanced 或 Nginx 中显式设置 `client_max_body_size 64m;`；单文件业务上传保持在 `50 MiB` 以内 |
| `429 Too Many Requests` | 单 IP 或同 `/64` IPv6 短时登录/注册超限（客户端显示「尝试过于频繁，请稍后再试」）；或 `REAL_IP_HEADER` 配置错误导致所有外网用户被记到同一反代 IP 下共享限流额度 | 核对 `REAL_IP_HEADER` 与反代拓扑（Cloudflare Tunnel 用 `CF-Connecting-IP`，直连 NPM / Nginx / Caddy 用 `X-Forwarded-For`） |
| WebSocket 频繁断开或无法建连 | 反代未开启 WebSocket 升级头转发，或读超时小于 Gateway 25 秒心跳周期 | NPM 勾选 **Websockets Support**；Nginx 补齐 `Upgrade`/`Connection` 与 `proxy_read_timeout 3600s;`；确认未开启拦截原生端的 Cloudflare Access 页面 |
| 更新后页面或入口规则未生效（过期镜像） | 仅改配置或本地镜像未重新推送，Pod 仍在运行旧版 `web-client` 镜像 | 检查 `curl -sS -H 'Host: localhost:18788' http://127.0.0.1:18788/host-version.json` 与 `client/apps/host/package.json` 版本号；按需重建并推送镜像后等待 `deploy/web-client` 滚动就绪 |
| 点击「打开测试版」提示不支持 | 当前通过非回环外网域名访问 | 属第一层预期边界；需要人工浏览器访问独立测试版时请在服务器本机回环入口打开，Agent 集群内浏览器沙盒自测不受影响 |
