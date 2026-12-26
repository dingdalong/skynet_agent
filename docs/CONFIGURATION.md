# 配置说明

服务端配置按项目拆分在 `server/<项目>/etc/cfg/`，通用配置加载器位于 `server/skynet_base/src/lualib/config/loader.lua`，平台统一强制入口位于 `server/platform_sdk/src/lualib/platform/config.lua`。客户端在宿主登录页填写网关地址、用户名和密码。首次启动时可注册首个超级管理员。
本文说明配置方式、可用值与生效条件；首次启动见[项目首页](../README.md#快速开始)。

## 部署配置（deploy/k8s）

Kubernetes 部署清单位于 `deploy/k8s/`（`base` 与 `overlays/local`）。首次通过 `./server/start.sh` 部署时，脚本先校验所有节点已启用 kubelet `podPidsLimit`，再在 `<project>-core` Namespace 中按“已存在不覆盖”原则自动创建高熵随机 MongoDB `root` 密码 `Secret`（`skynet-mongo-root`）与集群共享密钥 `Secret`（`skynet-cluster-key`），MongoDB、App Center 与 Gateway 统一以只读挂载读取 `/mongo-secret/root.password`；以下部署变量可通过同名环境变量覆盖。

| 变量 | 用途与可用值 |
| --- | --- |
| `APP_PROJECT` | K8s 部署项目前缀，默认 `skynet-agent`（对应 `<project>-core` 与 `<project>-apps` 双 Namespace）；`skynet-test-` 前缀留给测试 |
| `CORE_NAMESPACE` / `APPS_NAMESPACE` | 可选覆写核心与应用双 Namespace 名，默认分别为 `<project>-core`、`<project>-apps` |
| `REGISTRY` / `LOCAL_REGISTRY_PUSH` | 集群内拉取镜像使用的仓库地址（默认 `registry.skynet-registry.svc:15000`）与宿主机推送地址（默认 `127.0.0.1:15000`） |
| `BUILD_PROXY` | 可选 Docker 镜像构建代理（[deploy/docker-build.sh](../deploy/docker-build.sh)）：默认 `auto`（优先读 `HTTP_PROXY`/`HTTPS_PROXY`，macOS 下自动读取已启用的系统代理并映射为 `host.docker.internal`），设为 `off` 禁用或填写显式代理 URL；本地私仓自动加入 `NO_PROXY` |
| `BASE_IMAGE_MODE` / `ENV_IMAGE_MODE` | 第 1 层底座与第 2 层领域环境镜像策略：默认 `auto`（优先本机按版本复用，缺失时有仓拉取、无仓本地编一次），可选 `local`、`pull`、`prebuilt` |
| `BASE_IMAGE_REGISTRY` / `ENV_IMAGE_REGISTRY` | 可选预制环境镜像仓库前缀（默认留空仅走本机复用；接入内网私仓或远程仓时填写前缀） |
| `OFFLINE` / `EXPORT_PLATFORM` | `OFFLINE=1` 启用纯离线构建与测试（强制 `prebuilt` + 关闭代理 + `--network=none`）；`EXPORT_PLATFORM` 可指定 `make -C server export-env` 导出的目标架构（如 `linux/amd64`） |
| `GATEWAY_PORT` | 本地 `local-entry` 转发到 Gateway 的主机回环端口，默认 18787 |
| `WEB_CLIENT_PORT` | 本地 `local-entry` 与 `web-client` 对外 Web 页面及同源 `/agent` 代理端口，默认 18788 |
| `APP_CENTER_PORT`、`GATEWAY_CLUSTER_PORT`、`APP_BUILDER_PORT` | App Center 集群口（默认 18081）、Gateway 集群口（默认 18082）与独立 App Builder 上传口（默认 18095） |
| `SANDBOX_MANAGER_PORT`、`SANDBOX_MANAGER_CLUSTER_PORT` | 平台 Sandbox Manager 的 TCP 服务端口（默认 18091）与 Cluster 端口（默认 18092） |
| `MONGO_PORT` | MongoDB 服务端口，默认 27017（集群内经 `mongodb.<project>-core.svc.cluster.local` 访问） |
| `APP_VOLUME_ACCESS_MODE` / `APP_STORAGE_CLASS` | 应用私有 PVC 访问模式（默认 `ReadWriteOnce`，多节点共享卷可选 `ReadWriteMany`）与可选 StorageClass 名（留空使用集群默认） |

### k3s 节点进程数限额（pod-max-pids）

Kubernetes Pod 规格不提供单容器进程数限制，单 Pod 进程数上限由集群节点 kubelet 统一约束。部署前须在每个 `k3s` 节点的 `/etc/rancher/k3s/config.yaml` 中加入以下配置并重启 `k3s`（如 `systemctl restart k3s`）：

```yaml
kubelet-arg:
  - "pod-max-pids=2048"
```

`./server/start.sh` 启动前会自动检查每个节点的 `podPidsLimit`（`/api/v1/nodes/<node>/proxy/configz`），未配置或小于等于 `0` 时直接中止并给出提示。沙盒镜像统一以 `tini` 作 1 号进程回收孤儿进程。

### 进程和镜像环境变量

以下变量由节点镜像或 Kubernetes 清单/编排器设置，在对应 Linux 容器内生效。

| 变量 | 用途与生效范围 |
| --- | --- |
| `GATEWAY_HOST`、`POD_IP` | Gateway 明文监听地址仅允许回环地址或 K8s downward API 注入的 `POD_IP`（未设置时默认 `127.0.0.1`） |
| `CLUSTER_BIND_HOST`、`APP_CLUSTER_PORT` | 节点 Skynet Cluster 绑定地址（默认 `127.0.0.1`，K8s 下注入 `0.0.0.0`）与应用集群端口（默认随机 `0`，K8s 下注入固定 `18090`） |
| `APP_CENTER_ADDR`、`GATEWAY_CLUSTER_ADDR`、`SANDBOX_MANAGER_CLUSTER_ADDR` | 完整 `host:port` 集群地址（K8s 下指向 `<service>.<project>-core.svc.cluster.local:<port>`） |
| `MONGO_HOST`、`MONGO_USERNAME`、`MONGO_ROOT_PASSWORD_FILE` | 平台节点连接 MongoDB 的主机名、用户名（默认 `root`）与只读 `root` 密码文件路径（K8s 下挂载 `/mongo-secret/root.password`，读取时去掉末尾换行） |
| `CLUSTER_KEY_FILE` | Gateway、App Center 与 Sandbox Manager 共享密钥文件，默认 `/cluster/gateway.key` |
| `APP_PROJECT`、`CORE_NAMESPACE`、`APPS_NAMESPACE` | 平台项目前缀（默认 `skynet-agent`）及核心/应用双 Namespace 名（`<project>-core` / `<project>-apps`） |
| `CLIENT_PACKAGE_ROOT` | App Center 保存待审与已批准客户端包的目录，须为安全绝对路径，默认 `/client-packages` |
| `AGENT_WORKSPACE_ROOT` | Agent 云端工作目录的根路径，默认 `/work` |
| `SANDBOX_MANAGER_ADDR`、`APP_SANDBOX_TOKEN` | 由 App Center 自动注入给声明了 `sandboxes` 模板的应用主容器：分别指定平台 Sandbox Manager 的完整 `host:port` 地址与应用专属 32 字节随机鉴权令牌 |
| `SKYNET_SANDBOX_TCP_PORTS`、`SKYNET_BROWSER_PLATFORM_WEB_TARGET` | 由 Sandbox Manager 按已批准模板的 `egressPorts` 与 App Center 解析后的 `internalTargets`（如 `platform_web`）自动注入沙盒容器，作为工作区 Landlock 与浏览器代理的唯一出网/内部入口真源 |
| `APP_ID`、`APP_SCHEMA`、`APP_SLOT` | 应用稳定标识、独立协议入口与运行槽位（`prod` 或 `test`）。均由 App Center 编排器统一注入（`APP_SCHEMA` 取自镜像必填 `/opt/skynet/deploy.json` 的 `main.schema`） |
| `APP_BUILDER_ADDR`、`PLATFORM_WEB_TARGET`、`WEB_ENTRY_PORT` | 独立 App Builder 上传地址（默认 `app-builder.<core-ns>.svc:18095`，同时注入给平台应用）、集群内 Web 入口目标地址（用于单源换算 `internalTargets: ["platform_web"]`）与对外 Web 入口端口（用于签发 `skynet-test-<hash>-<port>.localhost` 测试链接） |
| `APP_BUILDER_BASE_IMAGE`、`APP_BUILDER_TARGET_REGISTRY` | App Builder 使用的无特权 `crane append` 业务底座镜像（默认 `registry.skynet-registry.svc:15000/skynet-platform-sdk-app:local`）与目标推送仓库前缀 |
| `APP_CENTER_PLATFORM_APPS` | JSON 数组，显式声明由 App Center 启动初始化自动对账并批准的平台应用列表（元素为 `{ app_id, name, image }`）；仅此列表中的应用允许在 `deploy.json` 中声明 `sandboxes` |
| `SKYNET_CFG_OVERRIDE` | 可选的 Lua 覆盖配置文件路径；测试容器通过它加载各项目 `tests/fixtures/config.lua` |
| `NODE_CONTROL_DIR` | 节点控制文件（`skynet-ready`、`skynet-stop`、`skynet-hotfix`、`skynet-hotfix-result`）所在目录，默认 `/tmp` |
| `SKYNET_DEBUG_CONSOLE_PORT` | 可选的 Skynet 回环调试控制台端口（1–65535）。未设置时不启动 `skynet_console`，仅供测试与排查使用 |
| `SKYNET_LOG_LEVEL` | 可选的节点日志级别（`debug` / `info` / `warn` / `error`，默认 `info`），覆盖 `runtime.log_level` |
| `SSL_CERT_FILE`、`SSL_CERT_DIR` | OpenSSL 根证书文件或目录路径。Agent 发起 HTTPS 模型请求时默认校验系统根证书；对接自建私有 CA 模型网关时，可将私有根证书打入 Agent 镜像的系统信任库，或在镜像 `/opt/skynet/deploy.json` 的 `settings` 中声明后于应用中心配置 |

## 配置加载顺序

各项目的 `etc/cfg/init.lua` 调用平台层的 `platform.config.load(schema)`（内部包装底座 `config.loader`），按 **默认值（`common.lua`）→ 可选覆盖文件（`SKYNET_CFG_OVERRIDE`）→ 环境变量** 的顺序深度合并，并按底座、平台与项目 schema 统一校验。
配置在进程启动时加载，变更后重启。
环境变量的读取仅在配置初始化层进行，业务代码通过配置模块获取值。

Skynet 线程与启动配置位于各项目的 `etc/config`，平台搜索路径统一经 `server/platform_sdk/etc/config.path` 组合 `server/skynet_base/etc/config.path` 提供。各工作池的实例数未指定时取工作线程数，
也可在覆盖配置文件中分别覆盖。

### 底座与平台配置

| 配置                                | 可用值与含义                         |
| ----------------------------------- | ------------------------------------ |
| `runtime.control_dir`               | 安全绝对路径（非根目录），默认 `/tmp`，由 `NODE_CONTROL_DIR` 覆盖 |
| `runtime.debug_console_port`        | 可选的 1–65535 整数，由 `SKYNET_DEBUG_CONSOLE_PORT` 覆盖；仅监听回环地址 |
| `runtime.log_level`                 | 可选的 `debug`、`info`、`warn` 或 `error`（默认 `info`），由 `SKYNET_LOG_LEVEL` 覆盖 |
| `database.service`                  | 本节点启动的数据库服务名，默认 `database.base` |
| `cluster.auth`                      | 必填跨节点鉴权模式：底座支持 `"none"`（免鉴权直通，禁止同时配置 `cluster.exposed`）或 `"allowlist"`（按 `cluster.exposed` 白名单拦截）；本平台经 `platform.config.load` 强制要求 `"allowlist"` |
| `cluster.bind_host`、`cluster.port`、`cluster.peers`、`cluster.key_file`、`cluster.exposed` | 节点集群绑定地址、监听端口、对端完整地址表、共享密钥路径及暴露命令白名单 |
| `protocol.agent_gateway_schema_dir` | 非空 schema 目录路径                 |
| `agent_gateway.socket.host`         | 回环地址或 K8s 注入的 `POD_IP`        |
| `agent_gateway.socket.port`         | 1–65535 的整数                       |
| `agent_gateway.socket.path`         | 以 `/` 开头的 WebSocket 路径         |
| `app_center.project` / `core_namespace` / `apps_namespace` | 平台项目前缀（默认 `skynet-agent`）与核心/应用双 Namespace 名 |
| `app_center.user_authdb`            | 业务应用专属账号的 MongoDB 认证库，默认 `app_credentials` |
| `app_center.client_package_root`    | 客户端包存储的安全绝对路径，默认 `/client-packages`，由 `CLIENT_PACKAGE_ROOT` 提供 |
| `app_center.client_package_timeout_ticks` | 100–12000 的整数；客户端包归档提取截止时间 |
| `app_center.sandbox_manager_addr`   | 合法的 `host:port` 地址，由 `SANDBOX_MANAGER_ADDR` 提供 |
| `app_center.platform_apps`          | 启动自动对账并批准的平台应用列表（由 `APP_CENTER_PLATFORM_APPS` JSON 覆盖，默认空数组） |
| `sandbox_manager.listen_host` / `port` / `apps_namespace` | Sandbox Manager 监听地址（回环或 `POD_IP`）、端口（默认 `18091`）与目标应用 Namespace |
| `application.instances`             | 每个应用节点的业务实例数，范围 1–32。可在镜像 `/opt/skynet/deploy.json` 的 `settings` 声明 `APP_INSTANCES` 并在应用中心调整 |
| `agent_gateway.handshake_timeout_ticks` | 正整数；HTTP 请求头读取超时时间 |

### 应用部署清单与双槽编排

平台 `<project>-core` Namespace 在 `base` 清单中运行 MongoDB（StatefulSet）、App Center、App Builder（零 RBAC、零数据库）、Sandbox Manager、Gateway 与普通 ClusterIP Pod `web-client`，`local` overlay 附加极薄本机回环入口转发 `local-entry`。MongoDB 数据与客户端包分别使用 PVC 持久化，`skynet-mongo-root` 与 `skynet-cluster-key` 以只读 K8s `Secret` 挂载。
WebSocket 传输上限以 [common/proto/wire.json](../common/proto/wire.json) 为唯一真源，不提供运行时配置项，详见[公共隐式约定](../隐式约定.md#公共协议)。

应用协议入口、资源能力、运行参数与沙盒模板统一由镜像内必填只读文件 `/opt/skynet/deploy.json` 按严格白名单声明：
- **主容器与卷**：必填 `main.schema`（由 App Center 统一注入 `APP_SCHEMA`）、单主容器内存上限、是否出网（`egress`）、最多一个私有 PVC 挂载路径（正式槽 `vol-<app-hash>` / 测试槽 `vol-test-<app-hash>`）；
- **运行参数（`settings`）**：纯字符串参数，支持 `title`、`default`、`secret`、`required`（审批时填齐缺失必填项，`secret` 永不回显明文；参数白名单拦截平台保留键与 `LD_` 前缀）；
- **沙盒模板（`sandboxes`，仅限 `platform_apps` 声明）**：同生共死沙盒模板，含 `@sha256` 锁定镜像、非 root `65532:65532`、出网端口 `egressPorts`、逻辑内部目标 `internalTargets`（如 `["platform_web"]`，由 App Center 按自身配置单源解析并同时下发给沙盒 `NetworkPolicy` 与 `Sandbox Manager` 环境变量）与通道命令。

App Center 通过 `crane` 锁定主镜像与全部沙盒镜像的不可变 `@sha256` 摘要，在 `<project>-apps` Namespace（启用 `pod-security.kubernetes.io/enforce: baseline` 与默认拒绝兜底 `apps-default-deny`）编译 ClusterIP Service（`publishNotReadyAddresses: true`）、`Recreate` Deployment、单 PVC、不可变内容哈希 `Secret`（`app-<app-hash>-env-<sha256_10>`，`immutable: true`，统一注入 `APP_ID`、`APP_SCHEMA`、运行参数、按键排序的 `APP_DATABASE_CONFIG` 与 `registration_key`）及全出网 `NetworkPolicy`（应用仅允许访问 Gateway 集群端口 `18082`，无法触达明文 HTTP/WS 端口；主 Pod 与各沙盒模板 `sb-<app-hash>-<template>` 分别按标签放行 DNS、平台端口与 `egressPorts`，统一按 `isBlockedIp` 封禁内网与云元数据 `169.254.0.0/16`，`egress: false` 仅放行 DNS）。非平台独立业务应用（正式槽与测试槽）的主容器额外强制开启只读根文件系统（`readOnlyRootFilesystem: true`，阻断运行期篡改 `src/*.lua` 触发热修绕过代码审查）、挂载按需占用的 `/tmp` `emptyDir`（初始限额 `2Gi`）并设置 CPU 配额（`requests: 50m`、`limits: 1`）；平台内置应用（`platform_apps`）保持原样不受此限制。

独立测试槽默认基线仅允许 `512 MiB` 内存、禁止出网、无持久化卷，超出基线须经应用中心管理员批准 `test_quota`（构建器在推镜前即预检拦截，编排器同步硬兜底）；测试槽使用独立的 `test_settings` 参数存储，绝不继承正式槽参数与密钥，可在应用中心测试槽详情中由应用管理员单独配置并在清槽或下架时一并清空。业务应用的数据库连接、注册凭据与运行参数统一经 `<project>-apps` 专属 `Secret` 注入（业务节点从 `config.database` 读取，专属账号在 `app_credentials` 认证，仅有自己数据库的 `readWrite` 权限）。编排生命周期、热更新参数重建、停用与下架清理及沙盒零特权边界见[节点编排与数据库分配](architecture/AGENT_GATEWAY.md#节点编排与数据库分配)和[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

### MongoDB 账号关系

```mermaid
flowchart LR
    gateway["Gateway"] -->|使用| root["root · 在 admin 认证"]
    center["App Center"] -->|使用| root
    root -->|访问账号和权限| users[("skynet_agent.user_accounts")]
    root -->|保存登录会话摘要| sessions[("skynet_agent.user_sessions")]
    root -->|访问注册开关| settings[("skynet_agent.platform_settings")]
    root -->|保存审批和数据库分配记录| apps[("skynet_agent.app_center")]
    root -->|创建和授权| account["业务 App 专属账号"]
    account -->|readWrite| data[("该 App 专属库")]
    root -->|可管理| data
```

账号可由首次超级管理员注册、系统管理员创建，或在开放公开注册后由用户自行注册。Gateway 重启后，已注册账号仍保有同一个 `user_id`。
用 Compass 查看所有库时，先通过 `kubectl -n skynet-agent-core port-forward statefulset/mongodb 27017:27017` 临时转发端口，再填写本机地址、用户名 `root`、认证库 `admin`，密码通过 `kubectl -n skynet-agent-core get secret skynet-mongo-root -o jsonpath='{.data.root\.password}' | base64 -d` 获取。

### 模型与会话

| 配置                                   | 可用值与含义                                                    |
| -------------------------------------- | --------------------------------------------------------------- |
| `agent.storage_limit_mib`              | 1–4294967295 的整数；所有账号统一适用的默认云端存储上限（MiB），由 `AGENT_STORAGE_LIMIT_MIB` 提供，管理员覆盖值保存在 Agent 专属库 `app_settings` |
| `agent.llm.request_timeout_ticks`      | 正整数；覆盖发送到流结束的请求总时长                            |
| `agent.llm.stream_idle_timeout_ms`     | `0`（关闭）或 `10000–600000` 的整数；SSE 200 流打开后的空闲看门狗超时毫秒，超时关闭流并纳入「可能已花钱」类自动重试，默认 `90000` |
| `agent.llm.retry_base_delay_ms`        | 100–60000 的整数；LLM 自动退避重试初始等待毫秒，默认 `1000`     |
| `agent.llm.retry_max_delay_ms`         | 1000–600000 的整数；LLM 自动退避重试最大等待毫秒（`≥ retry_base_delay_ms`），默认 `60000` |
| `agent.llm.retry_after_max_ms`         | 1000–3600000 的整数；`Retry-After` 响应头等待上限毫秒，默认 `900000` |
| `agent.llm.paid_failure_threshold_ms`  | 1000–600000 的整数；请求发出后超过该时长失败归入「可能已花钱」类，默认 `30000` |
| `agent.llm.paid_max_retries`           | 0–2 的整数；「可能已花钱」失败的最大自动重试次数，默认 `1`      |
| `agent.llm.retry_max_elapsed_ms`       | 0–86400000 的整数；第 3 类重试总时长上限毫秒，`0` 表示不设上限（默认 `0`） |
| `agent.llm.default_context_window`     | 1–4000000 的整数；模型未配置上下文窗口时的默认窗口大小（tokens） |
| `agent.llm.max_concurrent_requests`    | 1–100 的整数；全局 LLM 并发请求数上限默认值（默认 `10`），管理员覆盖值保存于 `app_settings` |
| `agent.tasks.max_active_tasks`         | 1–20 的整数；单会话同一轮最多同时运行的异步协作任务数（默认 `5`） |
| `agent.tasks.max_background_commands`  | 1–10 的整数；单会话最多同时运行的后台命令数（默认 `3`），不大于 `max_active_tasks` |
| `agent.tasks.subagent_max_steps`       | 0–500 的整数；单个只读子智能体单轮最大工具步数熔断上限（默认 `100`，`0` 表示不限步数），超步触发禁工具总结收尾 |
| `agent.tasks.monitor_enabled`          | 布尔值；是否启用主/子智能体、后台命令与前台长耗时工具统一两层任务监控，默认 `true` |
| `agent.tasks.monitor_command_silent_seconds` | 15–600 的整数；后台命令与前台流式工具（`exec_command`）无新输出触发首检秒数，默认 `60` |
| `agent.tasks.monitor_command_periodic_seconds` | 60–1800 的整数；后台命令持续输出时的周期巡检秒数，默认 `180` |
| `agent.tasks.monitor_tool_periodic_seconds` | 30–1800 的整数；前台长耗时工具（`exec_command` / `browser`）周期巡检秒数，默认 `120` |
| `agent.tasks.monitor_subagent_silent_seconds` | 30–600 的整数；只读子智能体无步进触发首检秒数，默认 `90` |
| `agent.tasks.monitor_subagent_periodic_seconds` | 60–1800 的整数；只读子智能体持续运行时的周期巡检秒数，默认 `180` |
| `agent.tasks.monitor_main_periodic_seconds` | 120–3600 的整数；主 Agent 整轮长周期巡检秒数，默认 `600`（不暂停，快照如实透传等待态） |
| `agent.max_message_length`             | 1–4294967295 的整数；客户端单条消息输入上限（UTF-8 字节），由服务端通过快照下发给客户端 |
| `agent.session_title_length`           | 正整数；会话标题长度上限                                        |
| `agent.project_instructions_max_bytes` | 非负整数；根项目规则的字节上限，`0` 关闭自动加载                |

#### 模型服务

Agent 管理员在「Agent 设置 → 模型服务」按供应商分类管理模型服务（1–16 个供应商，单供应商可启用 1–64 个模型，全局启用的模型总数上限为 128 个）。
每个供应商配置名称（最多 64 字节）、API 模式（服务端注册表预留 `openai_responses`、`openai_chat`、`anthropic`、`gemini`，当前已实现并可选 `openai_responses`）、HTTP 或 HTTPS 基础地址（可含路径前缀，OpenAI Responses 模式下请求时分别追加 `/responses` 与 `/models`）、API Key 以及供应商级 5 档思考深度（`low`、`medium`、`high`、`xhigh`、`max`，新建默认全选，全不选表示该供应商不支持思考）。HTTPS 连接严格校验服务端证书与主机名/IP，默认使用容器系统根证书；若对接自建私有 CA 网关，须将私有根证书装入镜像或通过 `SSL_CERT_FILE` / `SSL_CERT_DIR` 指定。新增供应商和变更服务地址时须填写 API Key，地址不变时留空沿用已存密钥。
管理员可在供应商内点击「获取模型列表」由服务端只读代理拉取远端模型（10 秒超时、2 MiB 上限、最多返回 500 个去重模型）并勾选启用，也可通过「手动添加模型」兜底补充；同一供应商下模型 ID 唯一（最多 256 字节，跨供应商允许同名模型，系统内部以 `<provider_id>/<model_id>` 隔离），显示名称最多 128 字节，并可配置「支持图片输入」（`image_input`，可用值 `true`、`false`，缺省为 `false`）、「支持官方联网搜索」（`web_search`，可用值 `true`、`false`，缺省为 `false`；开启后在 OpenAI Responses 请求中注入官方 `web_search` 工具，由模型供应商云端发起搜索，独立于工作区沙盒出网策略）和可选的「上下文窗口」（`context_window`，可用值 `0` 或 `1–4000000` 的整数，留空或 `0` 时采用 `agent.llm.default_context_window`）。工具截图的原图保留在会话历史中。关闭图片输入的模型收到本次请求的纯文本说明，切回开启图片输入的模型后，同一张历史截图会随请求提供。
全局默认模型必须在已启用的模型清单中，权限判断模型、子智能体模型与任务监控模型（`monitor_model_id`）均可从清单选择或留空跟随会话模型；「任务监控思考深度」（`monitor_reasoning_effort`）默认留空表示关闭不思考（显式传 `false` 不发 `reasoning` 参数），设为非空档位时若任务监控模型固定则须在该模型所属供应商支持档位内，跟随会话模型时运行期按实际模型自动对齐最接近支持档位；「全局最大并发请求数」（1–100，默认 `10`）由节点级叫号机 `.llm_limiter` 全局排队生效（不拒绝、主对话优先于子智能体与任务监控），管理员保存后立即生效且跨重启持久保留。

设置以 `schema_version = 2` 保存在 Agent 专属库，管理界面只显示密钥配置状态。两人同时编辑时，后保存的一方重新加载后再提交。
新会话优先使用仍可用的个人偏好。已有会话在下一轮读取新配置，原模型移除后需重新选择。
首次配置前可以查看历史。管理员保存后，用户打开输入框下方的模型菜单，点顶栏右侧的「刷新模型」即可获取按供应商分组的新清单。

对话与模型生命周期见[会话模型与思考流](architecture/AGENT_GATEWAY.md#会话模型与思考流)，
根规则选择、超限与读取失败行为见[项目规则](architecture/PROMPTS.md#项目规则)。

### 工具与权限

| 配置                             | 可用值与含义                                                   |
| -------------------------------- | -------------------------------------------------------------- |
| `agent.tools.sandbox_addr`       | 合法的 `host:port` 地址；平台 Sandbox Manager 的 TCP 地址，默认 `127.0.0.1:18091`，由 `SANDBOX_MANAGER_ADDR` 注入 |
| `agent.tools.sandbox_token`      | 可选非空字符串；应用沙盒鉴权令牌，由 App Center 通过 `APP_SANDBOX_TOKEN` 注入 |
| `agent.tools.sandbox_template`   | 非空字符串；使用的沙盒模板名，默认 `workspace` |
| `agent.tools.workspace_root`     | 非空路径；云端工作目录根路径，可由 `AGENT_WORKSPACE_ROOT` 提供 |
| `agent.tools.timeout_ms`         | 1–3600000 的整数；前景工具进程默认执行期限与上限，单位毫秒（默认 5 分钟） |
| `agent.tools.background_timeout_ms` | 1–3600000 的整数（且 `≥ agent.tools.timeout_ms`）；`exec_command` 传入 `wait_ms` 转后台时的显式 `timeout_ms` 上限，单位毫秒（默认 30 分钟，未传 `timeout_ms` 仍默认 5 分钟） |
| `agent.tools.max_processes`      | 1–64 的整数；会话进程数量上限（默认 `8`，非后台短操作满槽主 Agent 优先排队） |
| `agent.tools.max_output_bytes`   | 4096–4194304 的整数；输出字节上限                              |
| `agent.permission.timeout_ticks` | 1–12000 的整数；独立权限判断超时                               |

所有 `_ticks` 字段单位为厘秒，工具执行的 `timeout_ms` 单位为毫秒。工具调用次数不设上限。
权限检查按风险分级自动执行，不转交人工审批；具体免检范围、独立权限模型与安检单边界见[独立权限判断](architecture/PROMPTS.md#独立权限判断)。

所有工具统一由平台 `Sandbox Manager` 调度在同生共死项目沙盒组（`runner` + `browser`）内执行：根文件系统只读，仅 `/workspace` 与 `/tmp` 可写，工作区基础镜像在 `server/env/Dockerfile` 预装 `git`/`ripgrep`/`ffmpeg`，出站 TCP 端口由 `deploy.json` 声明并由平台注入 `SKYNET_SANDBOX_TCP_PORTS` 统一约束（宿主机 Linux 内核需 ≥ 6.12 支持 Landlock ABI 6）。Agent 主容器在 `server/env/Dockerfile` 预装 `git` 并通过 Landlock `git-sandbox` 在 `<workspace_root>/<user_id>/checkpoints/<storage_key>.git` 执行影子快照与回滚，严禁工作区沙盒触碰影子库。
项目文件独立保留在磁盘卷，不随清空聊天历史或服务端重启自动删除。

执行、取消和重试机制见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

在「Agent → Agent 设置」查看当前账号的云端项目目录占用，不含聊天历史。
Agent 管理员可以调整所有账号统一适用的云端存储上限，或恢复部署默认值。
用量达到或超过上限时拒绝新建云端项目；上传聊天附件或项目文件前同样执行软配额检查，详情见[云端项目文件管理](architecture/CLIENT_AGENT.md#云端项目文件管理)。已有项目可以继续查看、下载、发起会话或移除。
移除项目会同步删除项目目录及其中的所有文件，不删除共享卷，也不按闲置时间清理项目文件。

## 客户端偏好

外观可选跟随系统、浅色和深色；壁纸可选海岸、暮色和森林；减少动态效果为开关。
这些设置由原生宿主原子保存，保存成功后统一发布到工作区与各应用。
存储不可用时拒绝变更并显示反馈。系统主题与减少动态效果参与界面适配。
macOS 宿主将数据保存在 Application Support 下的 `Skynet Agent` 目录。每个应用只能通过宿主访问自己的状态。

宿主持有已登录用户的身份。Agent 和应用中心使用同一登录信息。退出登录后可更换服务器或用户名。
普通应用网络来源须列入 manifest 的 `networkOrigins`。远程服务器地址统一为精确 `https` 来源（底层 WebSocket 自动走 `wss` 并连接 `/agent`）。
远程服务器来源授权由原生宿主保存。
连接、快照合并与中断规则见 [Agent 客户端](architecture/CLIENT_AGENT.md)。

## 部署边界

`web-client` 作为 `base` 清单中的普通 ClusterIP Pod 随 `server/start.sh` 启动并监听 `0.0.0.0:18788`（供集群内沙盒与宿主机入口统一访问），也可用 `make dev PLATFORM=web` 单独重建更新；其 Nginx 反向代理除 `/auth/` 与 `/agent` 外，同步透传 `/apps/` 通用流式文件通道（关闭请求与响应缓冲，上传体上限与流超时以[应用流式 HTTP 文件通道](architecture/AGENT_GATEWAY.md#应用流式-http-文件通道)为准）；本机回环入口由 `local` overlay 中的 `local-entry` 以极薄 `hostNetwork` TCP 转发仅监听 `127.0.0.1` 的 Web 端口与原生 Gateway 流端口，按 CoreDNS 动态解析转发到普通 Pod `web-client` 与 `gateway.<project>-core.svc.cluster.local`，沿用服务端的 `APP_PROJECT` 和入口端口，不接收数据库或模型凭据。远端开发只需转发对应回环端口的 SSH 隧道。

本机回环连接允许明文（默认 `http`/`ws`），其他地址必须使用加密连接（`https`/`wss`），由反向代理终止 TLS 后转发到网关。
模型密钥保存在 Agent 专属库中，管理员表单仅支持写入。

Gateway 使用密码认证，限制密码尝试，并在服务端校验系统角色和应用管理权限。
密码尝试限流与回环 `web-client` Nginx 的 `limit_req`（本机或 SSH 隧道流量均显示为 `127.0.0.1`、共享同一份入口配额）都不是公网按客户端 IP 隔离的连接配额；面向公网或远程多客户端部署时，按客户端 IP 对 `/auth/` 与 `/agent` 限流应配置在终结 TLS、直连 Gateway 的外部反向代理上，并补齐防滥用措施与安全审计。
账号与登录会话保存在平台库（`user_sessions` 仅存令牌 SHA-256 摘要），Agent 聊天记录和偏好按用户 ID 保存在 Agent 专属 MongoDB 库。项目文件与聊天记录独立保存。
