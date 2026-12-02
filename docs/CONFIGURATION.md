# 配置说明

服务端配置位于 `server/etc/cfg/`。客户端在宿主登录页填写网关地址、用户名和密码。首次启动时可注册首个超级管理员。
本文说明配置方式、可用值与生效条件；首次启动见[项目首页](../README.md#快速开始)。

## 环境文件

将 `server/.env.example` 复制为 `server/.env`，填写模型 API Key，并设置 MongoDB 实例管理员的密码。
`server/start.sh` 将它作为 Compose 环境文件读取。只有 Compose 或部署脚本明确传递的变量才会进入相应容器。不提交真实密钥。

| 变量                   | 用途与可用值                                                                             |
| ---------------------- | ---------------------------------------------------------------------------------------- |
| `SKYNET_ENV_FILE`      | 启动脚本读取的环境文件路径；未指定时读取 `server/.env`，需在启动脚本前设置               |
| `COMPOSE_PROJECT_NAME` | 指定独立的 Compose 项目名，默认 `skynet-agent`；`skynet-test-` 前缀留给测试 |
| `SKYNET_TEST_ADMIN_USERNAME` | 具有应用中心管理权限的验收账号 |
| `SKYNET_TEST_ADMIN_PASSWORD` | 管理员验收密码 |
| `SKYNET_TEST_USERNAME` | 用于对话与历史验收的普通账号 |
| `SKYNET_TEST_PASSWORD` | 普通验收账号密码 |
| `SKYNET_CFG_CHANNEL`   | 渠道文件名，省略时使用 `develop`；以字母开头，仅含字母、数字、下划线，且渠道文件必须存在 |
| `DEEPSEEK_API_KEY`     | App Center 在创建内置 Agent 容器时传入的模型密钥 |
| `DEEPSEEK_BASE_URL`    | 开发渠道的模型服务地址                                                                   |
| `DEEPSEEK_MODEL`       | 开发渠道的模型名称及新会话默认模型 ID；该 ID 必须存在于模型清单                          |
| `AGENT_STORAGE_LIMIT_MIB` | 所有账号统一适用的默认云端存储上限，单位 MiB，范围 1–4294967295。每个账号分别统计用量。 |
| `GATEWAY_PORT` | 主机回环端口，默认 18787 |
| `WEB_CLIENT_PORT` | Web 页面与同源 `/agent` 代理的主机回环端口，默认 18788 |
| `APP_CENTER_PORT`、`GATEWAY_CLUSTER_PORT` | 两个基础节点的本机 Cluster 端口，默认分别为 18081、18082。每套部署须使用独立的可用端口。 |
| `MONGO_HOST`、`MONGO_PORT` | Gateway、App Center 与业务 App 使用的 MongoDB 实例地址，默认 `127.0.0.1:18083`。 |
| `MONGO_ROOT_PASSWORD` | 实例管理员 `root` 的密码，认证库为 `admin`。Compose 将此密码提供给 MongoDB、Gateway 和 App Center。 |
| `APP_INSTANCES` | 内置 Agent 的 Actor 数量，范围 1–32。自定义应用可在镜像中单独设置。 |
| `AGENT_TOOL_TCP_PORTS` | 容器内默认沙盒工具可连接的 TCP 端口，逗号分隔，默认 `53,80,443`。预留节点控制与 Cluster 端口 `18000,18081,18082`。 |

密钥由服务端持有，不传给客户端。当前接入 DeepSeek；模型服务需要支持项目使用的 Responses API、
流式输出与工具调用，不能仅凭 OpenAI 兼容的声明判断可用性。

验收账号支持 Compose 环境文件引号规则，显式导出的同名变量优先。含特殊字符的值见[验收手册](ACCEPTANCE.md#4-准备验收账号)。

### 进程和镜像环境变量

以下变量不会从 `server/.env` 传入日常部署的容器。以原生方式运行时，在对应进程的环境中设置。自定义容器部署时，由镜像或编排显式传入。

| 变量 | 用途与生效范围 |
| --- | --- |
| `GATEWAY_HOST` | Gateway 的监听地址，未设置时为 `127.0.0.1`。日常 Compose 不从环境文件覆盖它。 |
| `AGENT_WORKSPACE_ROOT` | Agent 云端工作目录的根路径。日常部署用镜像设置的 `/work`，该路径挂载项目工作卷。 |
| `AGENT_SANDBOX_BACKEND` | 取 `native` 或 `landlock`。通用配置回退到 `native`，日常 Agent 镜像使用 `landlock`。 |
| `APP_ID`、`APP_SCHEMA` | 应用稳定标识与独立协议入口。`APP_ID` 由部署脚本注入，`APP_SCHEMA` 在应用镜像中设置。 |

## 渠道与配置加载

`server/etc/cfg/init.lua` 根据渠道选择 `channel/<name>.lua`，与 `common.lua` 深度合并并统一校验。
渠道中的 `agent.models` 整体替换公共模型清单。配置在进程启动时加载，变更后重启。
环境变量的读取仅在配置初始化层进行，业务代码通过配置模块获取值。

Skynet 线程与启动配置位于 `server/etc/config`。各工作池的实例数未指定时取工作线程数，
也可在渠道配置中分别覆盖。

### 运行与网关

| 配置                                | 可用值与含义                         |
| ----------------------------------- | ------------------------------------ |
| `runtime.control_port`              | 1–65535 的整数；控制台仅监听回环地址 |
| `runtime.executable_search_path`    | 工具子进程的可执行文件搜索路径字符串 |
| `protocol.agent_gateway_schema_dir` | 非空 schema 目录路径                 |
| `agent_gateway.socket.host`         | 非空监听地址                         |
| `agent_gateway.socket.port`         | 1–65535 的整数                       |
| `agent_gateway.socket.path`         | 以 `/` 开头的 WebSocket 路径         |
| `agent_gateway.socket.max_message_bytes` | 65536–4294967295 的整数。单条完整业务消息的字节上限，包含公共帧头。 |
| `app_center.agent_storage_limit_mib` | 1–4294967295 的整数。所有账号统一适用的默认云端存储上限，由 `AGENT_STORAGE_LIMIT_MIB` 提供。 |
| `application.instances`             | 每个应用节点的业务实例数，范围 1–32。容器指定的 `APP_INSTANCES` 优先于渠道默认值 |
| `agent_gateway.instance.client`     | 1–32 的整数                          |
| `agent_gateway.instance.logind`     | 1–32 的整数                          |
| `agent_gateway.instance.websocket`  | 1–32 的整数                          |
| `agent_gateway.login_timeout_ticks` | 正整数；未完成登录连接的存活时间     |

平台 Compose 项目运行 MongoDB、App Center 和 Gateway。MongoDB 使用 `mongo-data` 卷持久保存数据和账号。首次初始化时，MongoDB 用 `MONGO_ROOT_PASSWORD` 创建实例管理员。复用已有数据卷时填写该账号的当前密码，改密时同步更新 MongoDB 和环境文件。`cluster-key` 卷供 App Center 和 Gateway 使用。

App Center 使用 `client-packages` 卷保存待审和已批准的客户端包。容器内卷挂载位置由 `CLIENT_PACKAGE_ROOT` 指向，必须是安全的绝对路径。归档提取截止时间由 `app_center.client_package_timeout_ticks` 控制。
Gateway 通过 `GATEWAY_MAX_MESSAGE_BYTES` 配置已登录会话的单条业务消息上限，最小为 65536 字节。

按 Agent 的 [Compose 清单](../server/deploy/agent/compose.yaml)，`<平台项目名>_agent-work` 卷挂载到 Agent 的 `/work`，下架后仍保留。`project-control` 卷用于 Agent 与项目执行服务之间的连接，随应用组移除。临时项目容器见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

业务容器的数据库连接由部署脚本通过 `APP_DATABASE_CONFIG` 注入，业务节点从 `config.database` 读取。专属账号在 `app_credentials` 认证，仅有自己数据库的 `readWrite` 权限。审批时如何分配和归档专属库，见[节点编排与数据库分配](architecture/AGENT_GATEWAY.md#节点编排与数据库分配)。

### MongoDB 账号关系

```mermaid
flowchart LR
    gateway["Gateway"] -->|使用| root["root · 在 admin 认证"]
    center["App Center"] -->|使用| root
    root -->|访问账号和权限| users[("skynet_agent.user_accounts")]
    root -->|访问注册开关和云端存储策略| settings[("skynet_agent.platform_settings")]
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
| `agent.llm.api_key`                    | 模型密钥；设置时须为非空字符串                                  |
| `agent.llm.base_url`                   | 非空模型服务地址                                                |
| `agent.llm.model`                      | 非空模型名称                                                    |
| `agent.llm.request_timeout_ticks`      | 正整数；覆盖发送到流结束的请求总时长                            |
| `agent.models`                         | 有序模型清单，每项提供非空的 `id`、`name`、`model`，ID 不可重复 |
| `agent.default_model_id`               | 模型清单中的 ID，指定新会话默认模型                             |
| `agent.max_message_length`             | 正整数；客户端输入文本长度上限                                  |
| `agent.session_title_length`           | 正整数；会话标题长度上限                                        |
| `agent.project_instructions_max_bytes` | 非负整数；根项目规则的字节上限，`0` 关闭自动加载                |

模型清单的每项可覆盖 `agent.llm` 的连接默认值。客户端只获得公开模型描述，可按会话选择模型。
运行中的模型请求继续使用已取得的配置，后续请求使用新选择；权限模型由下文配置决定。
对话与模型生命周期见[会话模型与思考流](architecture/AGENT_GATEWAY.md#会话模型与思考流)，
根规则选择、超限与读取失败行为见[项目规则](architecture/PROMPTS.md#项目规则)。

### 工具与权限

| 配置                             | 可用值与含义                                                   |
| -------------------------------- | -------------------------------------------------------------- |
| `agent.tools.workspace_root`     | 非空路径；云端工作目录根路径，可由 `AGENT_WORKSPACE_ROOT` 提供 |
| `agent.tools.timeout_ms`         | 1–3600000 的整数；工具进程执行期限，单位毫秒                   |
| `agent.tools.max_processes`      | 1–64 的整数；会话进程数量上限                                  |
| `agent.tools.max_output_bytes`   | 4096–4194304 的整数；输出字节上限                              |
| `agent.permission.rules_enabled` | `true` 或 `false`；是否启用规则拦截                            |
| `agent.permission.deny_patterns` | 可选字符串数组；每项为有效 Lua pattern，用于禁止规则           |
| `agent.permission.model_id`      | 可选模型清单 ID；省略时跟随会话模型                            |
| `agent.permission.timeout_ticks` | 1–12000 的整数；独立权限判断超时                               |

所有 `_ticks` 字段单位为厘秒，工具执行的 `timeout_ms` 单位为毫秒。工具调用次数不设上限。
规则只能阻止动作，通过规则后仍逐次调用独立权限模型；拒绝、失败或判断无效均不执行工具，
也不转交人工审批。关闭规则拦截不会关闭模型判断或系统沙盒。

工具参数 `sandbox_permissions` 可取 `use_default`、`require_escalated`；沙盒外执行需提供
`justification` 并通过权限判断。默认沙盒允许联网，写入限制在会话工作目录。
文件独立保留在磁盘，不随清空聊天历史或服务端重启自动删除。

macOS 客户端支持桌面执行目标、目录绑定和工具回执。Agent 停用期间可在原连接交付已发出工具请求的回执。
执行、取消、重试和授权机制见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

在「Agent → Agent 设置」查看当前账号的云端项目目录占用，不含本机文件和聊天历史。
Agent 管理员可以调整所有账号统一适用的云端存储上限，或恢复部署默认值。
用量达到或超过上限时只拒绝新建云端项目。已有项目可以继续读写、发起会话或移除。
移除项目会同步删除项目目录及其中的所有文件，不删除共享卷，也不按闲置时间清理项目文件。

## 客户端偏好

外观可选跟随系统、浅色和深色；壁纸可选海岸、暮色和森林；减少动态效果为开关。
这些设置由原生宿主原子保存，保存成功后统一发布到工作区与各应用。
存储不可用时拒绝变更并显示反馈。系统主题与减少动态效果参与界面适配。
macOS 宿主将数据保存在 Application Support 下的 `Skynet Agent` 目录。每个应用只能通过宿主访问自己的状态。

宿主持有已登录用户的身份。Agent 和应用中心使用同一登录信息。退出登录后可更换服务器或用户名。
普通应用网络来源须列入 manifest 的 `networkOrigins`。远程服务器使用精确 `wss` 来源。
本机目录、服务器来源授权和远程执行开关由原生宿主保存。
连接、快照合并与中断规则见 [Agent 客户端](architecture/CLIENT_AGENT.md)。

## 部署边界

Chromium Web 随 `server/start.sh` 启动，也可用 `make dev PLATFORM=web` 单独重建。沿用服务端的 `SKYNET_ENV_FILE`、`COMPOSE_PROJECT_NAME` 和 Gateway 端口。nginx 只监听 Web 回环端口，接入现有 Gateway，不接收数据库或模型凭据。远端开发只需转发 Web 页面端口的 SSH 隧道。

本机回环连接可使用 `ws://`，其他地址使用 `wss://`，由反向代理终止 TLS 后转发到网关。
模型密钥只由服务端使用，不写入客户端环境文件。

Gateway 使用密码认证，限制密码尝试，并在服务端校验系统角色和应用管理权限。
密码尝试限流不是公网连接配额。面向公网发布前仍需补充连接配额、防滥用措施和安全审计。
登录会话保存在 Gateway 内存，账号保存在平台库，Agent 聊天记录和偏好按用户 ID 保存在 Agent 专属 MongoDB 库。项目文件与聊天记录独立保存。
