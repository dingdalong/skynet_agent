# 配置说明

服务端配置按项目拆分在 `server/<项目>/etc/cfg/`，共享加载与校验器位于 `server/server_template/src/lualib/config/loader.lua`。客户端在宿主登录页填写网关地址、用户名和密码。首次启动时可注册首个超级管理员。
本文说明配置方式、可用值与生效条件；首次启动见[项目首页](../README.md#快速开始)。

## 部署配置（compose.yaml）

数据库连接与服务端口由根目录的 Compose 清单配置。正式部署在启动前设置独立的 MongoDB root 口令。已有数据卷每次启动都要提供原口令。带变量表达式的端口和口令可以用同名 shell 变量覆盖。

| 变量                   | 用途与可用值                                                                             |
| ---------------------- | ---------------------------------------------------------------------------------------- |
| `COMPOSE_PROJECT_NAME` | 指定独立的 Compose 项目名，默认 `skynet-agent`；`skynet-test-` 前缀留给测试 |
| `AGENT_STORAGE_LIMIT_MIB` | 所有账号统一适用的 Agent 默认云端存储上限，单位 MiB，默认 `10240`，范围 1–4294967295。经 `APP_ENVIRONMENT` 传给 Agent，每个账号分别统计用量。 |
| `GATEWAY_PORT` | 主机回环端口，默认 18787 |
| `WEB_CLIENT_PORT` | Web 页面与同源 `/agent` 代理的主机回环端口，默认 18788 |
| `APP_CENTER_PORT`、`GATEWAY_CLUSTER_PORT` | 两个基础节点的本机 Cluster 端口，默认分别为 18081、18082。每套部署须使用独立的可用端口。 |
| `MONGO_PORT` | MongoDB 在主机回环地址上的端口，默认 18083。Compose 部署中 Gateway 与 App Center 固定通过 `127.0.0.1` 连接。 |
| `MONGO_ROOT_PASSWORD` | 实例管理员 `root` 的密码，认证库为 `admin`。Compose 将此密码提供给 MongoDB、Gateway 和 App Center。 |
| `APP_MANIFEST_ROOT` | App Center 读取部署方 Compose 清单的只读目录，默认 `/manifests`。所有应用统一经 Docker Compose 启停；存在 `<manifest_root>/<app_id>/compose.yaml` 时以此为主清单并叠加主服务配置，不存在时在内存生成默认单服务 Compose 定义经 `-f -` 启停。 |
| `APP_ENVIRONMENT` | 交给 App Center 的 JSON 对象，按 `app_id` 为对应应用注入附加环境变量（同时用于主服务环境和 Compose 变量插值），只放非机密配置。禁止覆盖平台保留键，也不能使用 `PATH`、`HOME` 及 `DOCKER_`、`COMPOSE_`、`LD_` 开头的变量，以免改变 App Center 执行的 Docker 命令。根 `compose.yaml` 默认将 `APP_INSTANCES`、`AGENT_TOOL_TCP_PORTS`、`AGENT_BLOCKED_TCP_PORTS` 与 `AGENT_STORAGE_LIMIT_MIB` 组装给 `agent`。 |
| `APP_INSTANCES` | Agent 的 Actor 数量，范围 1–32。自定义应用可在镜像或 `APP_ENVIRONMENT` 中单独设置。 |
| `AGENT_TOOL_TCP_PORTS` | 工作区容器与隔离浏览器允许连接的出站 TCP 端口，逗号分隔，默认 `53,80,443`。禁止包含 `AGENT_BLOCKED_TCP_PORTS` 中的平台内部端口。 |
| `AGENT_BLOCKED_TCP_PORTS` | 工作区沙箱与隔离浏览器禁止访问的平台内部 TCP 端口，逗号分隔。默认自动跟随 `18000` 及部署时的 `APP_CENTER_PORT`、`GATEWAY_CLUSTER_PORT`、`MONGO_PORT`（默认 `18000,18081,18082,18083`）。 |

### 进程和镜像环境变量

以下变量由节点镜像或部署编排设置，在对应 Linux 容器内生效。

| 变量 | 用途与生效范围 |
| --- | --- |
| `GATEWAY_HOST` | Gateway 的监听地址，未设置时为 `127.0.0.1`。日常 Compose 使用回环监听。 |
| `MONGO_HOST` | 平台节点连接 MongoDB 的地址，默认 `127.0.0.1`。 |
| `CLUSTER_KEY_FILE` | Gateway 和 App Center 使用的共享密钥文件，默认 `/cluster/gateway.key`。 |
| `APP_PROJECT` | App Center 归属的平台 Compose 项目名，由根 `compose.yaml` 从 `COMPOSE_PROJECT_NAME` 传入，默认 `skynet-agent`。 |
| `CLIENT_PACKAGE_ROOT` | App Center 保存待审与已批准客户端包的目录，须为安全绝对路径，默认 `/client-packages`。 |
| `AGENT_WORKSPACE_ROOT` | Agent 云端工作目录的根路径，默认 `/work`。部署自定义项目工作卷时传入其容器内挂载路径。 |
| `AGENT_BROKER_SOCKET` | Agent 直连项目执行服务的 Unix socket 路径，默认 `/run/skynet-project/broker.sock`。 |
| `APP_ID`、`APP_SCHEMA` | 应用稳定标识与独立协议入口。`APP_ID` 由部署脚本注入，`APP_SCHEMA` 在应用镜像中设置。 |
| `SKYNET_CFG_OVERRIDE` | 可选的 Lua 覆盖配置文件路径；测试容器通过它加载各项目 `tests/fixtures/config.lua`。 |
| `NODE_CONTROL_DIR` | 节点控制文件（`skynet-ready`、`skynet-stop`、`skynet-hotfix`、`skynet-hotfix-result`）所在目录，默认 `/tmp`。同容器运行多节点时各自指定独立目录。 |
| `SKYNET_DEBUG_CONSOLE_PORT` | 可选的 Skynet 回环调试控制台端口（1–65535）。未设置时不启动 `debug_console`，仅供测试与排查使用。 |
| `SSL_CERT_FILE`、`SSL_CERT_DIR` | OpenSSL 根证书文件或目录路径。Agent 发起 HTTPS 模型请求时默认校验系统根证书；对接自建私有 CA 模型网关时，可将私有根证书打入 Agent 镜像的系统信任库，或在 `APP_ENVIRONMENT` 中为 `agent` 设置这两个变量指向挂载的根证书文件/目录。 |

## 配置加载顺序

各项目的 `etc/cfg/init.lua` 调用模板的 `config.loader.load(schema)`，按 **默认值（`common.lua`）→ 可选覆盖文件（`SKYNET_CFG_OVERRIDE`）→ 环境变量** 的顺序深度合并，并按模板和项目 schema 统一校验。
配置在进程启动时加载，变更后重启。
环境变量的读取仅在配置初始化层进行，业务代码通过配置模块获取值。

Skynet 线程与启动配置位于各项目的 `etc/config`，共享搜索路径统一由 `server/server_template/etc/config.path` 提供。各工作池的实例数未指定时取工作线程数，
也可在覆盖配置文件中分别覆盖。

### 模板与平台配置

| 配置                                | 可用值与含义                         |
| ----------------------------------- | ------------------------------------ |
| `runtime.control_dir`               | 安全绝对路径（非根目录），默认 `/tmp`，由 `NODE_CONTROL_DIR` 覆盖 |
| `runtime.debug_console_port`        | 可选的 1–65535 整数，由 `SKYNET_DEBUG_CONSOLE_PORT` 覆盖；仅监听回环地址 |
| `database.service`                  | 本节点启动的数据库服务名，默认 `database.base` |
| `cluster.port`、`cluster.peers`、`cluster.key_file`、`cluster.exposed` | 节点集群监听端口、对端节点表、共享密钥路径及暴露命令白名单 |
| `protocol.agent_gateway_schema_dir` | 非空 schema 目录路径                 |
| `agent_gateway.socket.host`         | 非空监听地址                         |
| `agent_gateway.socket.port`         | 1–65535 的整数                       |
| `agent_gateway.socket.path`         | 以 `/` 开头的 WebSocket 路径         |
| `app_center.project`                | 平台 Compose 项目名，默认 `skynet-agent`，由 `APP_PROJECT` 提供 |
| `app_center.user_authdb`            | 业务应用专属账号的 MongoDB 认证库，默认 `app_credentials` |
| `app_center.client_package_root`    | 客户端包存储的安全绝对路径，默认 `/client-packages`，由 `CLIENT_PACKAGE_ROOT` 提供 |
| `app_center.client_package_timeout_ticks` | 100–12000 的整数；客户端包归档提取截止时间 |
| `app_center.manifest_root`          | 安全绝对路径，默认 `/manifests`，由 `APP_MANIFEST_ROOT` 提供 |
| `app_center.app_environment`        | 按 `app_id` 映射的环境变量对象，由 `APP_ENVIRONMENT` 提供，禁止覆盖平台保留键 |
| `application.instances`             | 每个应用节点的业务实例数，范围 1–32。环境变量 `APP_INSTANCES` 优先于覆盖配置文件 |
| `agent_gateway.handshake_timeout_ticks` | 正整数；HTTP 请求头读取超时时间 |

平台 Compose 项目运行 MongoDB、App Center 和 Gateway。MongoDB 使用 `mongo-data` 卷持久保存数据和账号。首次初始化时，MongoDB 用 `MONGO_ROOT_PASSWORD` 创建实例管理员。复用已有数据卷时填写该账号的当前密码，改密时同步更新 MongoDB 和启动环境。`cluster-key` 卷供 App Center 和 Gateway 使用，`client-packages` 卷供 App Center 持久化待审和已批准的客户端包。
WebSocket 传输上限以 [common/proto/wire.json](../common/proto/wire.json) 为唯一真源，不提供运行时配置项，详见[公共隐式约定](../隐式约定.md#公共协议)。

按 Agent 的 [Compose 清单](../server/agent/deploy/compose.yaml)（由根 `compose.yaml` 只读挂载到 App Center 的 `/manifests/agent/compose.yaml`），`<平台项目名>_agent-work` 外部卷由 `server/start.sh` 或测试夹具预先创建，挂载到 Agent 的 `/work`，下架后仍保留。`project-control` 卷用于 Agent 与项目执行服务之间的连接，`browser-control` 卷由执行器按浏览器实例分子目录挂载控制 socket，两者均随应用组移除。临时工作区与浏览器容器由执行器直连 Docker Engine API 按需创建，见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

业务容器的数据库连接由部署脚本经 `-f -` 主服务覆盖层通过 `APP_DATABASE_CONFIG` 注入，业务节点从 `config.database` 读取。专属账号在 `app_credentials` 认证，仅有自己数据库的 `readWrite` 权限。审批时如何分配和撤销专属库，见[节点编排与数据库分配](architecture/AGENT_GATEWAY.md#节点编排与数据库分配)。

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
用 Compass 查看所有库时，填写本机实例地址、用户名 `root`、认证库 `admin`，密码使用 `MONGO_ROOT_PASSWORD` 对应的值。

### 模型与会话

| 配置                                   | 可用值与含义                                                    |
| -------------------------------------- | --------------------------------------------------------------- |
| `agent.storage_limit_mib`              | 1–4294967295 的整数；所有账号统一适用的默认云端存储上限（MiB），由 `AGENT_STORAGE_LIMIT_MIB` 提供，管理员覆盖值保存在 Agent 专属库 `app_settings` |
| `agent.llm.request_timeout_ticks`      | 正整数；覆盖发送到流结束的请求总时长                            |
| `agent.max_message_length`             | 1–4294967295 的整数；客户端单条消息输入上限（UTF-8 字节），由服务端通过快照下发给客户端 |
| `agent.session_title_length`           | 正整数；会话标题长度上限                                        |
| `agent.project_instructions_max_bytes` | 非负整数；根项目规则的字节上限，`0` 关闭自动加载                |

#### 模型服务

Agent 管理员在「Agent 设置 → 模型服务」配置支持 Responses API、流式输出和工具调用的服务。
填写 HTTP 或 HTTPS 基础地址，可含路径前缀，请求时追加 `/responses`。HTTPS 连接严格校验服务端证书与主机名/IP，默认使用容器系统根证书；若对接自建私有 CA 网关，须将私有根证书装入镜像或通过 `SSL_CERT_FILE` / `SSL_CERT_DIR` 指定。首次配置和变更地址时须填写 API Key。
地址不变时留空沿用已存密钥。模型清单包含 1–32 个唯一 ID 和显示名称，分别最多为 256 和 128 个 UTF-8 字节。每个模型可配置「支持图片输入」（`image_input`，可用值 `true`、`false`，缺省为 `false`）。工具截图的原图保留在会话历史中。关闭图片输入的模型收到本次请求的纯文本说明，切回开启图片输入的模型后，同一张历史截图会随请求提供。
默认模型必须在清单中，权限判断模型可从清单选择或跟随会话模型。

设置保存在 Agent 专属库，管理界面只显示密钥配置状态。两人同时编辑时，后保存的一方重新加载后再提交。
新会话优先使用仍可用的个人偏好。已有会话在下一轮读取新配置，原模型移除后需重新选择。
首次配置前可以查看历史。管理员保存后，用户打开输入框下方的模型菜单，点顶栏右侧的「刷新模型」即可获取新清单。

对话与模型生命周期见[会话模型与思考流](architecture/AGENT_GATEWAY.md#会话模型与思考流)，
根规则选择、超限与读取失败行为见[项目规则](architecture/PROMPTS.md#项目规则)。

### 工具与权限

| 配置                             | 可用值与含义                                                   |
| -------------------------------- | -------------------------------------------------------------- |
| `agent.tools.broker_socket`      | 非空路径；项目执行服务 Unix socket 路径，默认 `/run/skynet-project/broker.sock`，可由 `AGENT_BROKER_SOCKET` 提供 |
| `agent.tools.workspace_root`     | 非空路径；云端工作目录根路径，可由 `AGENT_WORKSPACE_ROOT` 提供 |
| `agent.tools.tcp_ports`          | 可选，逗号分隔端口列表；允许工作区与隔离浏览器连接的出站 TCP 端口，可由 `AGENT_TOOL_TCP_PORTS` 提供，禁止与 `blocked_tcp_ports` 重叠 |
| `agent.tools.blocked_tcp_ports`  | 逗号分隔端口列表；工作区沙箱与浏览器禁止连接的平台内部端口，默认 `18000,18081,18082,18083`，可由 `AGENT_BLOCKED_TCP_PORTS` 提供 |
| `agent.tools.timeout_ms`         | 1–3600000 的整数；工具进程执行期限，单位毫秒                   |
| `agent.tools.max_processes`      | 1–64 的整数；会话进程数量上限                                  |
| `agent.tools.max_output_bytes`   | 4096–4194304 的整数；输出字节上限                              |
| `agent.permission.timeout_ticks` | 1–12000 的整数；独立权限判断超时                               |

所有 `_ticks` 字段单位为厘秒，工具执行的 `timeout_ms` 单位为毫秒。工具调用次数不设上限。
权限检查按风险分级自动执行，不转交人工审批；具体免检范围、独立权限模型与安检单边界见[独立权限判断](architecture/PROMPTS.md#独立权限判断)。

所有工具统一在项目工作区容器内执行：根文件系统只读，仅 `/workspace` 与 `/tmp` 可写，出站 TCP 端口受 `AGENT_TOOL_TCP_PORTS` 白名单与 `AGENT_BLOCKED_TCP_PORTS` 内部禁连清单双重约束（宿主机 Linux 内核需 ≥ 6.12 支持 Landlock ABI 6）。
项目文件独立保留在磁盘卷，不随清空聊天历史或服务端重启自动删除。

执行、取消和重试机制见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

在「Agent → Agent 设置」查看当前账号的云端项目目录占用，不含聊天历史。
Agent 管理员可以调整所有账号统一适用的云端存储上限，或恢复部署默认值。
用量达到或超过上限时只拒绝新建云端项目。已有项目可以继续读写、发起会话或移除。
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

Chromium Web 随 `server/start.sh` 启动，也可用 `make dev PLATFORM=web` 单独重建。沿用服务端的 `COMPOSE_PROJECT_NAME` 和 Gateway 端口。nginx 只监听 Web 回环端口，接入现有 Gateway，不接收数据库或模型凭据。远端开发只需转发 Web 页面端口的 SSH 隧道。

本机回环连接允许明文（默认 `http`/`ws`），其他地址必须使用加密连接（`https`/`wss`），由反向代理终止 TLS 后转发到网关。
模型密钥保存在 Agent 专属库中，管理员表单仅支持写入。

Gateway 使用密码认证，限制密码尝试，并在服务端校验系统角色和应用管理权限。
密码尝试限流与回环 `web-client` Nginx 的 `limit_req`（本机或 SSH 隧道流量均显示为 `127.0.0.1`、共享同一份入口配额）都不是公网按客户端 IP 隔离的连接配额；面向公网或远程多客户端部署时，按客户端 IP 对 `/auth/` 与 `/agent` 限流应配置在终结 TLS、直连 Gateway 的外部反向代理上，并补齐防滥用措施与安全审计。
账号与登录会话保存在平台库（`user_sessions` 仅存令牌 SHA-256 摘要），Agent 聊天记录和偏好按用户 ID 保存在 Agent 专属 MongoDB 库。项目文件与聊天记录独立保存。
