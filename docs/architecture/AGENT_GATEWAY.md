# Agent WebSocket 网关

本文说明运行机制与接口。环境、启动、测试和热修操作见[开发指南](../DEVELOPMENT.md)，
参数、可用值与部署边界见[配置说明](../CONFIGURATION.md)。

## 边界

网关通过 WebSocket 提供接口。模型对话、会话历史、模型配置和 API Key 位于服务端，
Agent 容器启动时创建配置数量的 `agent` 服务，每个实例在独立 Skynet Lua VM 中运行。
同一用户名的所有连接路由到同一实例。账号保存在平台库，Agent 的会话历史、偏好和项目元数据保存在 Agent 专属 MongoDB 库。
云端项目文件保存在工作卷。在线连接和运行中的生成任务属于内存状态。
客户端断开连接不会删除历史，也不会自动停止服务端生成。客户端 Agent 通过宿主持有的二进制 WebSocket 接入。
业务缓存与重连规则见[Agent 客户端](CLIENT_AGENT.md)。
用户名区分大小写，长度为 1–32 个 Unicode 字符。

## 术语与职责

| 名称           | 含义                                                   |
| -------------- | ------------------------------------------------------ |
| `client`       | 在已登录连接与应用服务之间路由请求、响应和通知 |
| `connection`   | 单条网络连接及用户订阅                                 |
| `agent`        | 常驻应用服务，管理分配到本实例的用户上下文 |
| `Chat`         | Agent 应用内的会话集合、请求编排与通知 |
| `AgentSession` | 单个会话，保存展示消息、模型选择与生成任务             |
| `ChatSession`  | 单会话协议包装，包含会话状态及模型 ID                  |
| `Agent`        | 模型调用与历史管理对象，由 `agent.agent` 导出          |
| `user`         | `.router` 按 `username` 隔离持有的用户身份、权限快照与连接集合 |

```mermaid
flowchart LR
    Registry["App Center 节点"] -->|"目录版本与应用监听地址"| R["Gateway 单实例 .router"]
    R -->|"1:N（按 username 隔离）"| U["user"]
    R -->|"1:N"| N["connection 订阅"]
    R -->|"app_id、代次、身份与原始字节"| E["Agent 容器的 app_endpoint"]
    E -->|"独立发送协程直推通知"| R
    E -->|"按用户名固定路由"| P["agent 服务池中的一个实例"]
    P -->|"1:N"| B["用户的 Agent 上下文"]
    B --> H["Chat"]
    H -->|"1:N"| S["AgentSession"]
    S -->|"1:1"| A["🧠 Agent"]
```

服务池实例数表示承载容量；连接数、用户数与智能体数分别描述。每个会话持有一个 Agent。
`config.agent`、`agent_gateway`、`skynet.agent.v1` 和 `/agent` 继续用于智能体业务配置或协议命名。
登录返回用户身份。Agent 客户端随后请求 `AgentSnapshotReq`，实例在首个请求时建立该用户的应用上下文。
每个实例在节点启动时读取一次提示词模板。收到没有 `session_id` 的
首条 `AgentChatReq` 后，才创建绑定所选项目的 AgentSession 和 Agent，并立即开始该轮生成。
模板在创建 Agent 时与工具、权限和工作目录配置一起传入。
基础行为、运行时环境与项目规则分别组装，详见 [Agent 提示词](PROMPTS.md)。

## 服务生命周期

### 节点编排与数据库分配

每个 Skynet 容器内的 `main` 持有该节点的协议和服务地址。Compose 等 MongoDB 就绪后启动 App Center，其注册接口就绪后启动 Gateway。
每个节点在业务服务之前启动本机唯一的 `.database`，通过 Skynet 原生 MongoDB 驱动建立连接。各服务通过本机 RPC 读写集合，关服时在业务服务退出后断开连接。
首次批准时，App Center 先用 Docker `retain` 保留待批镜像，再由本机 `.database` 按 `app_<request_id>` 确定性创建或刷新专属账号并验证建库（在目标库创建空集合 `_app_center`）。
成功后，App Center 一次写入 `database` 和批准版本。创建或写回失败时申请仍待审，重试会幂等刷新同一账号并完成写入；拒绝审批时若该应用尚未绑定数据库，幂等撤销 `app_<request_id>` 残留账号。
启动时 App Center 通过 0600 临时请求文件（子进程读后即删）与 Compose `-f -` 主服务覆盖层将凭据只交给主服务，业务节点从 `config.database` 获取连接参数。
停用、重启和升级沿用原库。下架时撤销专属账号并保留旧库数据。重新批准时分配新库。

App Center 从 MongoDB 加载审批和期望启停状态，按批准的镜像 ID 管理 Docker 容器。批准时先给镜像加上应用专用的 `<Compose 项目>-app-<应用 ID>:approved` 标签，再写入批准版本。之后重建同名镜像，已批准的版本也不会被 Docker 删除。下一次批准会把这个标签移到新版本。
App Center 统一经 Docker Compose 启停全部应用：`<manifest_root>/<app_id>/compose.yaml` 存在时作为基础清单并叠加 `-f -` 主服务覆盖层（通过 `${APP_IMAGE}` 传入获批镜像 ID，仅向主服务叠加数据库与注册凭据，并统一主服务的容器名、平台标签和主机网络，外部卷由部署脚本或测试夹具预先创建）；未挂载清单的应用在内存生成默认单服务 Compose 定义经 `-f -` 启停。Agent 的清单留在 `server/agent/deploy/compose.yaml`，由根 `compose.yaml` 只读挂载给 App Center，并通过 `APP_ENVIRONMENT` 按 `app_id` 传入 `APP_INSTANCES`、`AGENT_TOOL_TCP_PORTS`、`AGENT_BLOCKED_TCP_PORTS` 与 `AGENT_STORAGE_LIMIT_MIB`。停用时先带 60 秒超时排空应用（`drain` 超时记录 `drain_timeout` 后直接走 `docker stop` 强停，非 0 退出记日志不卡死），再停止伴随服务并回收临时项目容器。下架会移除该组的容器、网络和控制卷，保留项目工作卷。Gateway 只持有登录与用户管理协议，由单实例 `.router` 接收应用目录并按 `(app_id, endpoint)` 缓存本机代理。

应用中心和项目执行服务通过 Docker socket 使用 Docker Engine 和 Compose，封装位于 `server/server_template/src/lualib/docker/`。应用中心负责整组启停。项目执行服务用 Lua 串行分配容器，每条命令独立转发输入输出，并在命令结束时释放占用。执行服务和项目工具通过 LuaPOSIX 操作 Unix socket、交互终端和进程信号。Docker 构建时使用与运行时相同的 Lua 解释器及头文件编译这些绑定。

提交镜像时，应用中心在应用锁外从不启动的临时容器提取可选的客户端包到 `<root>/.tmp/`，不阻塞目录查询与关服。归档总量、逐项大小、条目数和提取时间均受限，归档库只读取条目，不负责解包写盘；校验完成后合并单次批量 `sha256sum` 核对摘要，进入应用锁原子落盘至 `<root>/<app_id>/<digest>`，并通过同一份申请记录审批镜像和客户端包。目录按应用 ID 分页。即使服务暂停，已批准且未下架的客户端包仍可由已登录账号按摘要、路径和偏移分块读取。

落盘、提交和运行期清理按应用加锁；启动时清理残留的 `<root>/.tmp/` 与临时提取容器。已下架应用的新待审包与未下架的已批准包都要保留。数据库写入未确认时暂停清理，直到可以重新核对记录。
正常关服时，`Node:close` 按逆序对各业务服务调用单阶段 `close`。关服期间拒绝新业务，但允许各服务在 `closing_commands` 中声明仍需受理的收尾与协调命令（例如 App Center 的 `directory` 心跳与 `register`，Gateway 的断线清理与延迟接入回收）。App Center 在 `close` 中冻结运维变更、排空应用并将最后通知送达在线的 Gateway，随后逆序关闭 `.database`。
应用注册和网关获取目录有就绪期限，失败的应用按退避间隔重试。正常关闭保留服务 VM 至进程结束。清理成功退出 0，清理失败退出 1；
卡住时的强制停止统一由外部容器管理器执行（`control.sh force-stop` 的 `docker kill`）。进程重启由外部管理器负责。

### 服务目录与模块加载

服务端拆分为共享底座 `server/server_template` 与三个互不依赖的独立项目 `server/gateway`、`server/app_center`、`server/agent`；跨节点平台测试位于 `server/tests`。

| 目录 / 服务                                     | 职责                                                        |
| ----------------------------------------------- | ----------------------------------------------------------- |
| `server_template/src/lualib/base/service.lua`   | 命令白名单（布尔集合）、上下文、初始化、状态、单阶段关闭、异常边界、热修注册 |
| `server_template/src/service/init.lua`          | 根据 loader 提供的服务名加载业务主体                        |
| `server_template/src/lualib/base/node.lua`      | 公共初始化、控制文件轮询、服务登记、启动失败回收、状态汇总、单阶段关服 |
| `server_template/src/lualib/base/app_host.lua` / `app_main.lua` | 通用应用节点启动宿主（数据库、协议、业务池、集群监听与 `.app_endpoint`） |
| `server_template/src/service/database/base.lua` | 通用 MongoDB 连接基类与基础读写命令；各项目 `database/init.lua` 通过元表继承扩展索引和专用命令 |
| `server_template/src/lualib/base/rpc.lua`       | 固定 Lua 协议、有超时与无超时调用、状态码、完整多返回值     |
| `server_template/src/lualib/helper/`            | Protobuf 加载与接入、服务池轮询与固定路由、节点版本读取、请求驱动热修协调器 |
| `server_template/src/service/app_endpoint/`     | 应用节点 Cluster 握手（首参显式验 `key`）、消息编解码、有界队列直推通知和排空 |
| `gateway/src/main.lua`                          | 加载登录与用户管理协议，按依赖顺序启动 5 类网关服务              |
| `gateway/src/service/{gateway,websocket,router,user_manager,database}/` | 网关监听、连接与登录编排（含 `lualib/http_auth.lua`）、单实例应用路由与本地会话守卫、账号与会话管理、账号库命令 |
| `app_center/src/{main,submit}.lua`、`app_center/src/service/{app_center,database}/` | 应用申请与审批、通用容器启停、心跳判活、路由发布与专属库分配/撤销 |
| `agent/src/main.lua`、`agent/src/service/{agent,database}/` | 复用 `app_host` 启动 Agent 服务池，管理会话、模型、工具与本地存储上限策略 |

`server_template/src/service/init.lua` 是公共业务入口，统一调用 `service.start(SERVICE_NAME)`。
独立脚本和 Skynet 内置服务优先于公共入口。业务服务入口统一放在各项目 `src/service/<name>/init.lua`（`require("agent")` 直接命中 `src/service/agent/init.lua`）。节点内的实例仍使用 `.agent_1` 等地址。
每个服务的私有模块和资源与入口同目录，按模块名加载，例如 `agent.session` 和 `agent.agent`。
`server_template/src/lualib` 保存公共框架、配置加载器、Docker 封装与协议编解码，各项目 `src/lualib` 仅放本项目私有库（如 `gateway/src/lualib/username.lua`、`app_center/src/lualib/app_environment.lua`）。各节点的 `main` 通过 `node.init(callback)` 定制业务启动，
回调接收节点实例；`node` 先完成公共初始化，再执行回调，最后进入就绪状态。
`node` 复用服务基础层的初始化与命令分发，统一管理进程生命周期，业务服务清单由 main 决定。
节点实例的 `launch(name, count, params, registered_name)` 默认按服务名和编号注册；
单实例可指定注册名，网关的 `.gateway` 由 main 显式传入。
基础目录加入搜索路径后，以 `class`、`rpc`、`service` 等短名加载模块。
Skynet 每个服务 VM 和 Busted 都先执行统一预加载脚本，将 `luaext.table` 的复制方法扩展到标准库，
业务代码直接调用 `table.copy`、`table.deep_copy`。
业务类的 `commands` 是布尔集合 `{ cmd = true }`，执行时动态查找同名方法；`ctor` 和私有方法不会直接暴露。
方法第一参是 `{source, session}` 上下文，后面是业务参数。基础层只对同步调用发送返回值，
返回格式为 `状态码, 业务结果...`；Lua 异常会被记录并转换为 `call_fail`。

### 启停边界与热更新

初始化只能执行一次。服务就绪前拒绝业务命令。关闭由初始化所有者发起并保持幂等，等待在途命令和并发关闭调用通过 `skynet.wait`/`wakeup` 唤醒。
`close` 成功表示清理完成，重复调用返回同一次结果。关闭期间拒绝新业务，仅允许
`closing_commands` 显式登记的收尾与协调命令，例如回收迟到的接入 fd、断线清理和 App Center 关服排空期间的 `directory` 心跳。
在途命令异常也会释放计数。每个 Agent 服务继续跟踪分配到本实例的所有用户的离线生成任务。

关服与用户取消都会主动关闭模型和权限判断响应流，并终止当前轮涉及的命令，等待生成协程收尾。
工具调用与结果属于会话历史；副作用发生后失败或取消不会丢弃已执行事实，用户可基于已有历史继续提问。
云端项目按账号存储。所有云端项目按不可变项目 ID 统一持久化在账号的 `projects-by-id/<存储键>` 目录中，项目显示名称、稳定标识和文件位置分别管理。重启后会话按保存的项目重新打开目录，目录丢失时保留历史。
命令执行由独立的工作区容器承载，超时或取消时终止整组进程；浏览器会话按项目隔离运行，关服时同步回收。
底层 HTTP 建连、TLS 握手与读响应头共享单次截止时间，并向 `Run` 暴露可取消句柄，取消或超时立即关闭底层连接；
关服等待不另设截止时间。请求上下文通过稳定 Client 类传给 HTTP 兼容层，
各请求互不串扰。
基础层不对整个服务加串行锁，因为同一服务中的其他连接及跨服务回调必须继续运行。
长期对象的状态保存在实例中，方法位于模块导出的稳定类表，长期回调通过 `self:method()` 查找实现。
结构、接口、schema 和配置变化通过重启发布；后续兼容的缺陷修复才使用热修。
已进入执行的方法继续运行旧字节码，新方法调用使用更新后的实现；服务、对象和数据不会重建。
服务主体也通过稳定模块表热修，例如 `dbgcmd .gateway HOTFIX gateway`。
`node` 导出稳定的 `Node` 类表，公共运行期方法的缺陷修复可使用 `dbgcmd .main HOTFIX node`。
节点启动回调只执行一次，不保存在节点实例中；业务编排与公共启动流程的调整通过重启生效。
节点始终启用控制文件（目录由 `NODE_CONTROL_DIR` 指定，默认 `/tmp`），不定时扫盘；项目与模板的模块名冲突在镜像构建期由 `check_modules.lua` 检查。
节点在控制文件轮询中检查热修请求文件 `skynet-hotfix`：首行是请求编号，其余每行一个相对节点工作目录的文件。
`helper.hotfix_watch` 按显式文件列表执行单条串行流程：校验路径并映射到模块名（排除 `hotfix.lua` 中声明的不可热修模块）→ 编译全部候选源码（L-032，不执行代码）→ 统一清一次 `codecache` → 向 `.main` 及全部已就绪业务服务广播 `HOTFIX` → 汇总结果并原子写回 `skynet-hotfix-result`。
状态 `ok` 表示请求文件全部生效；`rejected` 表示尚未向任何服务派发（文件不支持热修、语法预检失败或节点正在关闭）；`failed` 表示派发后存在失败或部分更新。`control.sh hotfix` 据此恢复原文件，`failed` 时再请求一次把已更新的服务换回原代码。
模块映射覆盖库、服务主体和私有模块：服务入口 `service/<name>/init.lua` 映射为 `<name>`，子目录 `init.lua` 映射为父模块名，基础目录文件映射为短模块名。不可热修名单统一维护在 `hotfix.lua` 中。
服务不单独记录热修日志，由协调者按批次统一输出一次汇总。各 VM 的更新结果独立，不保证跨 VM 同时生效。
节点关闭先通知协调者停止受理并等待在途批次结束，之后再逆序关闭业务服务。

### 内部 RPC 与节点控制

内部调用使用 `rpc.call`、`call_no_timeout` 和 `send`。`call` 有默认超时，`call_no_timeout`
用于无超时等待服务初始化和清理完成。RPC 不自动重试：超时表示调用方停止等待，远端仍可能完成。
`send` 成功仅表示消息已交给 Skynet，不能当作远端执行确认。

所有节点默认通过 `NODE_CONTROL_DIR` 下的控制文件就绪、停服和热修；仅在显式配置 `SKYNET_DEBUG_CONSOLE_PORT` 时启动回环调试控制台（不加入 `Node.services`），用于测试与排查。操作入口见[服务管理](../DEVELOPMENT.md#服务管理)。
工作服务使用 `.agent_1`、`.websocket_1` 等注册名，单实例服务使用 `.gateway`、`.router`、`.user_manager`、`.database`。状态查询并行收集服务状态，失联服务显示 `unavailable`。

## 连接与内部消息

```mermaid
sequenceDiagram
    participant C as 客户端
    participant G as gateway
    participant W as websocket
    participant D as Gateway 的 .user_manager
    participant R as Gateway 单实例 .router
    participant P as agent (.app_endpoint)
    G->>W: accept(fd, address)
    C->>W: LoginReq(ticket)
    W->>R: call open(ticket, connection_id)
    R->>D: call login(ticket)
    D-->>R: 身份、会话、权限快照与版本号、到期时间
    R-->>W: 用户身份
    W-->>C: LoginRes
    C->>W: AgentSnapshotReq
    W->>R: send handle_request(username, connection_id, ...)
    R->>P: 本地校验到期与权限后按应用转发
    P-->>R: 模型、会话、项目
    R-->>W: AgentSnapshotRes
    W-->>C: AgentSnapshotRes
    C->>W: AgentChatReq(session_id?, text, model_id?)
    W->>R: send handle_request(username, connection_id, ...)
    R->>P: 转发绑定的用户身份、连接 ID 和请求
    P->>P: 查找或创建 AgentSession，登记本轮生成
    P->>R: 独立发送协程批量直推 publish_batch(app_id, generation, key, items)
    R->>W: send send_response(AgentSessionUpdatedNtf)
    W-->>C: 已包含首条消息的 ChatSession
    P-->>R: AgentChatRes 业务结果
    R->>W: send send_response(AgentChatRes)
    W-->>C: 任务已接受及 ChatSession
    P->>R: publish_batch
    R->>W: 向该用户已使用此应用的连接推送更新
    W-->>C: AgentMessageDeltaNtf / AgentSessionUpdatedNtf
```

WebSocket 在握手完成后才登记 `connections`，按连接是否已登录分流：未登录时由当前连接的读协程同步调用 `.router:open(ticket, connection_id)`（由 `.router` 向 `.user_manager` 消费一次性票据并加防撤销/版本屏障，其他连接仍并发处理），返回后再写 `LoginRes`；登录后带 `username` 异步转发给单实例 `.router`。

普通登录不会自动创建账号。建连时 `.user_manager` 把 `{ user_id, session_id, 权限, perm_version, 到期时间 }` 交给 `.router`，`.router` 按 `session_id` 聚合该会话下的多条连接（如宿主与 Agent 共享滑动窗口），业务热路径完全在本地检查到期与管理员权限（不调用 `.user_manager`），每小时将活跃持久化会话批量同步发给 `.user_manager` 刷新 `last_used_at`（失败时保留待刷记录并在关服时排空）。登出、淘汰、改权限由 `.user_manager` 主动推送给 `.router` 立即生效并同步摘除目标连接。系统角色有普通用户、系统管理员和超级管理员；应用中心和 Agent 的管理权限按应用单独授予，超级管理员自动拥有两项权限。
绑定先于成功响应，客户端收到成功响应后可以立即发送业务消息。失败时先同步写响应，再关闭连接；连接断开或写入失败由 WebSocket 通知 `.router` 并清理用户连接（最后一条连接断开时释放用户条目）。

每次接入生成独立 `connection_id`，服务之间用该标识操作连接，fd 只用于本地 socket。
迟到回调、超时回调和写队列执行前都检查连接对象身份，避免 fd 复用时影响新连接。
连接移除与 `.router` 断线通知至多发生一次。握手与登录共享一条登录超时计时器，覆盖未完成握手的连接。

WebSocket 提供以下通用命令，第一参均为基础层上下文：

- `send_response(connection_id, message_id, app_id, kind, body)` 添加公共帧头后串行写入，写完返回 `true`。
- `close_connection(connection_id, code, reason)`：移除连接、通知 `.router` 并关闭；重复操作无副作用。

WebSocket 校验公共帧类别和请求编号。单实例 `.router` 直接从 App Center 获取路由快照、按 `(app_id, endpoint)` 缓存集群代理，除路由表外所有用户状态均按 `username` 隔离；所有用户/连接入口显式携带 `username`，便于后续按 `username` 哈希水平切分。

单实例 `.router` 容量基线（压测脚本位于 `server/gateway/tests/bench/`，可通过 `make -C server/gateway bench-router` 离线复现；Linux `aarch64` 容器，Skynet `thread=8`，4 个模拟 WebSocket VM、100 在线用户，经真实本机 `clusterd`/`clusterproxy` 往返，通过 `debug STAT` 采样 `cpu` 与 `mqlen`）：

| 压测场景 | 吞吐 | `.router` CPU 占用 | `.router` `mqlen`（均值 / 峰值） |
| --- | --- | --- | --- |
| 100 用户混合负载（512 B 请求 + 256 B 流式通知 32 条合批） | 820 req/s + 4,895 ntf/s | 0.046 core | 5.0 / 38 |
| `publish_batch` 合批推送峰值（32 条/批，256 B/条） | 378,205 ntf/s | 0.375 core | 0.8 / 4 |
| 100 用户连续请求饱和（512 B 请求经 Cluster 往返） | 39,787 req/s | 0.556 core | 56.1 / 99 |

单实例 `.router` 在百人并发流式场景下 CPU 占用不足 0.05 核；仅当线上持续观察到单实例 CPU 长期高于 0.5 核或 `mqlen` 持续堆积时，再按 `username` 拆分为多实例路由池。
应用节点完成 Cluster 握手后进入路由表，并通过 1 秒 `register` 心跳续活（超时 5 秒触发 App Center 自动拉起）及获取 Gateway 集群地址。其 `app_endpoint` 解码消息并按 `FNV-1a32(用户名) % N + 1` 选择 Actor，N 为应用配置的实例数。
应用通知写入 `app_endpoint` 的有界队列（满时丢弃最旧），由独立发送协程按最多 32 条且总载荷不超过 192 KiB 合批，经 `publish_batch` 直推 Gateway `.router`（校验 `app_id + generation + key`，不强绑旧 `boot`）；Gateway 不可达时客户端按 `revision` 缺口拉快照恢复。

管理员停用应用时，主服先撤回新请求的路由，Agent 取消在途任务、等待发送协程带超时推完缓存通知后退出，App Center 通过 Docker 确认退出状态。再次启用时生成新的代次，沿用专属库和工作卷，Gateway 的登录会话不受影响。
Agent 再次启用或重启后，在用户首次发出业务请求时读取已保存的会话，不续跑中断的任务。没有收到结果的工具调用会标为执行中断。下架后再批准分配新的空库，旧库和工作卷仍保留。
应用中心将期望的启用状态写入 MongoDB 的 `skynet_agent.app_center`。启用的应用意外退出时，App Center 通过心跳超时发现并重启容器，等待新实例通过注册握手；关服时并发停用全部应用。单独重启 Gateway 会断开当前 WebSocket 连接，但所有登录会话均持久化保存在平台库 `user_sessions` 中（仅存令牌 SHA-256 摘要，以 `persistent` 区分持久化与临时会话），Gateway 恢复后客户端可自动免登录重连，且不会停止运行中的 Agent。

Agent 服务校验路由来源和用户 ID，再从 `agent.handler.REQUEST` 动态查找方法。
返回结果只发给请求连接。应用通知由 `.router` 按应用代次、密钥、用户和目标连接筛选投递。
协议命名见[公共隐式约定](../../隐式约定.md#公共协议)，handler 与分发规则见
[服务端隐式约定](../../server/隐式约定.md)。
重复登录以 1008 关闭。未知应用、应用下线或远端调用失败会收到与原 `app_id` 和请求编号匹配的路由错误。

## 配置与传输

配置加载、监听地址、服务实例数、模型与工具参数统一见[配置说明](../CONFIGURATION.md)。
模型请求使用从发送到流结束的总截止时间，包含停滞流；超时后关闭
供应商连接并释放该会话的本轮占用。客户端发送命令只等待接受确认，任务通过推送跟踪。

`helper.protobuf.load` 只由 main 执行。消费者初始化时 `attach` 共享只读 schema，再由各自 VM 中的
`network.protocol` 对象建立本地类型映射。require 顶层不进行文件读取或切换 Protobuf 状态。
main 在整个进程生命周期内存活，不提前释放 schema。

### Protobuf 编解码

Gateway 加载 `gateway.proto`，它汇集 `login.proto` 和 `user_management/schema.proto`。App Center 加载 `app_center/schema.proto`，由自己的节点处理目录与审批请求。客户端宿主的 `platform.proto` 汇集 Gateway 与 App Center 的协议。业务应用加载镜像内 `APP_SCHEMA` 指定的入口，例如 `agent/schema.proto`。

业务服务在初始化阶段调用 `attach()`，随后按完整消息类型名编解码，例如：

```lua
local protobuf = require("helper.protobuf")

-- 接入本节点 main 持有的协议。
protobuf.attach()

local data = protobuf.encode("skynet.agent.v1.LoginReq", {
    ticket = "one-time-ticket",
})
local message = protobuf.decode("skynet.agent.v1.LoginReq", data)
```

`network.protocol` 管理节点内的类型哈希。新增应用协议时，发布应用客户端并更新其容器。主服可持续运行。

## 外部消息格式

Agent 的会话、执行和业务类型位于 `common/proto/agent/`。客户端 App 和对应服务端节点各带一份兼容的协议。
固定二进制向量和真实网络检查入口见[开发指南](../DEVELOPMENT.md#测试与验收)。

每帧是 `类别 u8 | 请求编号 u32 | app_id 长度 u8 | app_id ASCII | 载荷`，整数使用网络字节序。
类别 1、2、3 分别表示请求、响应、通知。其载荷为 `完整消息名 FNV-1a32 u32 | Protobuf 字节`。
类别 4 表示平台路由错误，载荷为 `错误码 u8 | UTF-8 说明`。App ID 长度为 1–63 字节，采用小写字母、数字和单个连字符分段，以字母开头。
WebSocket 负责消息边界、长度和分片重组，业务层不额外增加长度字段。

请求消息 ID 从 1 严格递增，达到 `2^32 - 1` 后关闭连接，服务端忽略已处理 ID。
普通响应复用请求 ID；`Ntf` 主动推送使用 ID 0，不进入请求的 pending 表。
`ret` 与 `common/enum/error_code.lua` 一致，1 为成功。错误详情与供应商堆栈只记录在服务器。

| 请求                                                   | 成功内容                           |
| ------------------------------------------------------ | ---------------------------------- |
| `LoginReq(ticket)`                                     | 用 HTTP `/auth/*` 或 `LoginAgentTicketReq` 签发的一次性票据绑定 WebSocket 连接，返回用户身份和网关版本 |
| `LoginAgentTicketReq`                                  | 已登录的宿主取得供内置 Agent 建连的一次性票据 |
| `AgentSnapshotReq(cursor?)`                            | 按 192 KiB 真实编码预算分页返回用户设置、云端项目和会话摘要；未完时附带 `next_cursor` |
| `AgentSessionHistoryReq(session_id, before?)` | 按时间从早到晚排列的一页消息 |
| `AgentChatReq(session_id?, text, model_id?)`           | 接受确认和 `ChatSession`           |
| `AgentMessageCancelReq(session_id, run_id)`                 | 取消已确认，任务退出后再推送终态   |
| `AgentSessionModelSetReq(session_id, model_id)`             | 更新后的 `ChatSession`             |

登录、注册、续期、退出和注册状态查询统一走 Gateway 的同源 HTTP 端点 `POST /auth/status`、`POST /auth/login`、`POST /auth/register`、`POST /auth/resume`、`POST /auth/logout`（要求 `X-Skynet-Auth: 1` 请求头，校验 `Sec-Fetch-Site` 及 `Origin` 与 `Host` 一致，并限制正文 ≤ 8 KiB）：
Web 端通过 `HttpOnly` + `SameSite=Strict`（HTTPS 下附带 `Secure`）Cookie（仅发送到 `/auth/` 路径）持有会话，响应体不返回原始令牌；原生端通过 `X-Skynet-Auth-Mode: bearer`（登录/注册）与 `Authorization: Bearer <token>`（续期/退出）收发令牌，浏览器请求（含 `Origin` 或 `Sec-Fetch-*` 头）禁止使用 Bearer 模式。
所有登录会话（含勾选与未勾选「保持登录状态」，由 `persistent` 字段区分）统一持久化在平台库 `user_sessions`（仅保存 32 字节不透明令牌的 SHA-256 摘要，不轮换）；持久化会话 7 天空闲过期、30 天绝对过期，临时会话最长 24 小时过期；单账号按持久化与临时分别保留最多 32 条会话，互不淘汰，Gateway 重启后均保持有效直至自然过期或显式退出。
按[登录协议](../../common/proto/login.proto)，WebSocket 建连后仅通过 `LoginReq(ticket)` 消费一次性票据完成绑定。用户管理请求由已登录的宿主连接发送，接口见[用户管理协议](../../common/proto/user_management/schema.proto)。

`AgentSnapshot` 按 192 KiB 真实 protobuf 编码字节预算分页返回 `projects` 与 `chat_sessions`：首页附带 `models`、`default_model_id` 与 `permission_model_id`，未返回完时通过 `next_cursor` 指向下一页，客户端透明续拉并合并期间缓冲的推送。`chat_sessions` 是 `ChatSession` 列表，允许为空；每项的 `session` 为 `SessionState`，
包含会话身份、标题、revision 和运行状态，摘要的消息列表为空；完整历史加载后，`model_id`、`permission_model_id` 为该会话的实际模型 ID。
快照的 `models` 提供公开模型清单，`default_model_id` 用于新草稿；快照中的 `permission_model_id`
为空时表示权限模型跟随会话选择，否则使用指定模型。

`AgentChatReq.session_id` 缺省或空串时，先校验文本和模型参数，再创建会话并发送首条消息。
非空但不存在的会话 ID 返回失败，不创建会话。`model_id` 仅在首次创建时生效。
`AgentChatRes`、`AgentSessionModelSetRes` 与 `AgentSessionUpdatedNtf` 统一通过 `chat_session` 返回会话元数据和最近两条消息；若最近两条消息合计超过 192 KiB，自动降级为仅携带最近一条。
`AgentSessionUpdatedNtf` 在开始生成、模型切换、取消请求和最终完成时更新会话状态。
`AgentMessageDeltaNtf` 携带会话、任务、消息 ID、增量和递增会话版本。
历史请求省略 `before` 或传 0 时返回最近一页。下一次传回本页的 `message_start`，读到 0 即达开头。
每页最多 20 条，按 protobuf 编码后的真实字节以 192 KiB 为预算切页；单条工具展示记录限制在 32 KiB 以内，整条 `ChatMessage` 展示副本也严格受 192 KiB 预算约束（只裁剪展示副本，不影响模型历史）。消息状态分为生成中、完成、停止和失败。
时间为毫秒时间戳，业务 ID 为不透明字符串；`run_id` 跨连接稳定，与线路请求编号分离。

网关只接受单帧不超过 256 KiB（含公共帧头）的二进制请求帧，不提供业务层分片或动态上限协商。超过 256 KiB 的入站帧由底层 WebSocket 协议层直接拒绝并断开连接；文本帧以 1003 关闭，无效公共帧以 1007 关闭，错误帧方向以 1008 关闭；出站方向若业务响应超过 256 KiB，记录日志并返回路由错误（通知超限时记录日志并丢弃）。
应用节点校验业务类型哈希和 `Req` 后缀。未绑定时只接受 `LoginReq(ticket)`，其他业务请求先返回登录错误，再以 1008 关闭。App Center 目录按 64 KiB 分页，Agent 快照与历史消息均按 192 KiB 真实编码预算分页，客户端包分块下载上限固定为 192 KiB，确保所有业务消息天然落在 256 KiB 单帧边界内。

## 客户端请求与取消

客户端采用 Astryx 工作区与独立 Web 子应用，运行时与表现的所有权、Actor 消息及订阅生命周期见
[客户端运行时](CLIENT_RUNTIME.md)。宿主持有网络连接，Agent 客户端运行时管理请求与会话缓存。
页面重建只替换订阅。

服务端请求按线路消息编号配对，业务 run_id 跨连接稳定。通知可以先于请求响应到达，
客户端接入时须按真实会话与任务编号合并，不按文本猜测请求归属。
会话快照包含版本、部分回答和任务状态；增量出现版本缺口时重新获取会话摘要和当前会话最近一页。

每个会话最多一个生成，不同会话可以并发。生成任务由该用户的 Agent 服务持有，全部连接离线后仍继续执行。
停止按会话和任务 ID 定位，确认不表示资源已释放，任务退出后广播停止终态。
取消已结束任务幂等成功，不存在的会话返回失败；服务关闭时取消任务并等待上游资源释放。

历史保留全部轮次，模型上下文保留已完成响应和已执行工具事实；流式中间片段不落盘，仅用于实时显示，终态（完成、取消或失败）一次落盘并保留已收到的思考与正文。
最新可重试失败轮次由客户端以原提问文本新起一轮 `AgentChatReq`，保留原失败轮次历史并分配新的消息 ID 与 `run_id`，不做原位替换。用户身份保存在平台库。Agent 通过本节点的 `.database` 在专属库中保存 `settings`、`sessions` 和 `history`，
登录恢复直接按 `user_id` 查询 `sessions` 元数据集合，展开会话时按需分页重放 `history`。首条提问包含会话格式版本，每条事件带独立版本。
完整工具请求写入成功后才派发，结果写入成功后才继续调用模型。恢复时将缺少结果的请求标为执行中断，要求模型核查副作用。
未知版本和上下文缺口会让受影响的会话只读，其余会话独立恢复。

## 安全与验证

控制台仅在回环地址监听。WebSocket 路径在握手阶段校验，模型密钥只通过管理员设置请求写入，不随响应或快照返回。
Gateway 使用密码认证，限制密码尝试，并在服务端校验权限。远程接入由反向代理提供 WSS 并管理证书，直接使用 WS 时仅监听本机回环。

测试入口、真实模型凭据和产物位置见[测试与验收](../DEVELOPMENT.md#测试与验收)，
验收层级以[公共编码与协作规范](../../编码与协作规范.md#测试用例)为准，
服务端验证要求见[服务端编码与协作规范](../../server/编码与协作规范.md#测试用例)。

## 工具执行与权限

`server/agent/src/service/agent/` 统一保存 Agent、模型封装、工具、工作区和权限代码。
权限检查按风险分级执行：工作区内不含删除的 `apply_patch` 与 `browser` 中除 `navigate`、`evaluate` 以外的交互动作直接免检放行，非法浏览器协议在 `browser.lua` 参数校验阶段直接拦截；`exec_command`、`browser.navigate`、`browser.evaluate` 及含删除的 `apply_patch` 交由 `permission/llm_judge.lua` 通过 Responses API 结构化输出（`json_schema` 返回 `{ allowed, reason }`）独立判断。
判断模型与主模型分别持有客户端，请求超时互不修改。安检单严格限定为最近 1–3 条真实用户原文、可选 `reason` 意图、最近 3–5 步工具摘要（绝不含工具输出正文或项目规则）以及本次完整动作。
判断结果只对应本次动作和实际权限；失败、格式无效或信息不足时拒绝执行，不产生人工审批请求。

内置工具在 `tools/buildin/` 中实现并返回模型可见的 `spec`、准备动作的 `prepare` 和执行动作的 `execute`，由 `agent.tools` 静态注册并校验；新增工具修改注册列表后随服务重启生效。
会话共享工具注册表，各自持有工作目录、权限模型和服务端工具运行时（`agent.tools.runtime`），所有调用都经 `agent.tools` 检查权限。

`exec_command` 以非交互方式在隔离工作区容器中运行 bash（超时结束前台进程组并返回已有输出），`apply_patch` 在容器内直接处理文本补丁，`browser` 在服务端隔离浏览器容器中通过 Playwright 操作和验收网页。
`common/native/agent_runtime/` 是服务端与 macOS 宿主共用的 C 核心，统一补丁、文件访问与进程监督。
模板的两个 Lua 绑定位于 `server/server_template/native/`，将文件和进程操作接入 Skynet。
`process_launcher` 由 `server/server_template` 构建并监督进程组，在控制连接关闭时终止子进程。C 变更需重新构建和重启。

首条 `AgentChatReq` 通过 `cloud_project` 和 `project_id` 绑定已创建的云端项目及其代次。服务端校验身份并锁定会话项目，续聊和重试只需会话 ID。
`AgentCloudProjectCreateReq` 按账号创建命名项目，重复请求复用目录。项目名通过响应和 `AgentCloudProjectCreatedNtf` 返回，重连通过快照同步。项目文件可跨会话使用，历史、任务和进程按会话隔离。项目规则从当前项目目录读取。

Docker 部署中，Agent 通过 `luaposix` 直连私有 Unix socket（`broker.sock`）并交给 `skynet.socket.bind` 收发，向项目执行服务申请执行。执行服务通过 `docker/engine.lua` 的原生 Unix socket HTTP 客户端直接调用 Docker Engine API 按需创建并启动工作区容器（基于干净的 `agent-workspace` 镜像，仅含 `bash`/`git`/`python3`、`workspace-sandbox` 与 `task.lua`，不含 `/opt/skynet` 服务端源码），容器按 `<项目>-ws-<短编号>` 命名，`io.skynet.project-name` 标签保留完整的侧栏显示名，重名时自动加长后缀。同一账号的同一项目按完整标识复用实例。每个容器通过 Docker volume subpath 单独挂载本项目到 `/workspace`，使用非 root、只读根文件系统、降权和 `/tmp` 临时挂载。工具准备、规则读取、二进制写入与补丁均在 `task.lua` 进程内直接执行；Shell 命令经 `process_launcher` 与 `workspace-sandbox`（Landlock ABI ≥ 6 执行 `AGENT_TOOL_TCP_PORTS` 出站 TCP 端口白名单与 `AGENT_BLOCKED_TCP_PORTS` 内部禁连清单，以及信号/抽象 Unix socket 作用域隔离）执行。本地预览服务可通过 `setsid nohup … >/tmp/preview.log 2>&1 &` 脱离命令进程组在容器内运行，并通过 `browser` 工具验收。最后一个操作结束 60 秒后回收容器，移除项目时先回收容器再清理文件。执行服务下线时工具调用失败，重启后清理本部署遗留的执行容器。

当会话调用 `browser` 工具时，项目执行服务另行通过 Docker Engine API 按需创建隔离的 `browser` 容器（基于 `agent-browser` 镜像，命名 `<项目>-browser-<短编号>`，内置 Playwright 与无头 Chromium），与所属项目的 `workspace` 容器共享网络命名空间以便直接访问项目内的回环预览端口，同时不挂载 `/workspace` 目录，保持非 root、只读根文件系统、降权及内存/进程数限额运行。浏览器控制套接字（`daemon.sock`）存放在独立的 `browser-control` 卷中，由执行器在启动前创建按实例隔离的子目录并赋权给 `65532:65532`，仅挂给对应浏览器容器与执行器，执行器直连 `daemon.sock` 收发并在销毁浏览器容器时同步删除子目录。浏览器守护进程按聊天会话隔离 `BrowserContext`，支持跨 `srcdoc` `iframe` 生成会话内单调递增的 `@eN` 交互元素引用、采集控制台与页面错误，并通过内置代理阻止 SSRF、私网地址与平台内部端口；单个动作设有整体截止时间，操作超时或被取消时自动关闭并重置该会话的浏览器上下文，避免页面死循环阻塞后续操作。截图原图保留在会话历史中，开启「支持图片输入」的模型随请求收到原图，关闭该能力的模型只收到本次请求的纯文本说明（权限判断历史中脱敏为 `[页面截图]`），指定工作区相对路径时经项目容器拒绝符号链接后安全写入。包含浏览器的项目租约空闲回收周期与浏览器会话寿命对齐（5 分钟），移除项目或执行服务下线时按先 `browser` 后 `workspace` 的顺序回收；会话关闭时仅清理仍存活的浏览器容器，不触发容器重建。

工具执行集成测试在 Linux 开发镜像内通过本地执行器夹具与 Landlock `workspace-sandbox` 验证 TCP 白名单、超时取消、`setsid` 后台进程与 `apply_patch`；容器验收脚本进一步核对干净工作区镜像与 `browser-control` 子目录回收。
文件写入使用目录句柄逐级检查、拒绝符号链接并原子替换单个文件；多文件操作失败时报告已完成的部分。

`ChatMessage.tool_calls` 保存工具记录，`AgentToolUpdatedNtf` 更新单条记录并推进会话 revision。
Web 与原生核心均检查版本连续性，出现缺口重新获取当前会话基线，重复或迟到通知不覆盖新状态。

## 会话模型与思考流

模型清单、默认模型和服务凭据由 Agent 管理员配置，保存在 Agent 专属库的 `app_settings` 集合中。Agent 快照只包含公开模型描述。`AgentSessionModelSetReq/Res` 按会话设置模型，
`ChatSession` 包装同时返回当前模型和实际权限模型 ID。切换不取消正在进行的模型请求，后续请求获取最新配置快照。
`agent.llm.base` 统一管理模型配置、客户端生命周期、回调派发与用量日志；
`server/agent/src/service/agent/llm/openai/client.lua` 经 `transport.lua` 与 `sse.lua` 访问 Responses API（`POST <base_url>/responses`）：HTTPS 连接由 `server/agent/native/agent_tls.c`（`luaclib/agent_tls.so`）基于 OpenSSL 启用 `SSL_VERIFY_PEER` 与系统根证书校验，并按目标主机自动执行 DNS 主机名（含 SNI）或 IP SAN 严格比对；流式边读边解析且每次请求持有独立截止时间与取消句柄。
主模型与权限模型各持有独立客户端实例，单次 HTTP 请求的取消状态由 `Base.Request` 管理，类表从模块导出以支持原位热修。`agent.Run` 管理整轮任务与结构化错误码日志。

服务端按 run ID 记录失败阶段和结构化错误码。在 Agent 日志中查找 `run=<任务 ID>`，
`stage=load_project` 表示读取项目规则，`stage=request_model` 表示请求模型，
`save_` 开头的阶段表示写入会话记录。原因保留结构化错误码和已校验的供应商错误码，
省略原始响应、对话正文和项目路径。重试使用新的 run ID。

助手消息按首次出现的顺序展示主模型的思考、正文片段和工具。位置在消息内递增，
同一次模型响应发起的工具共享一个位置并折叠成组。工具状态更新沿用原位置。
`AgentReasoningDeltaNtf.block.text` 为新增文本，
终态通知可携带空文本；客户端按块身份追加，沿用会话 revision 去重和缺口恢复。
实时通知、会话快照和历史分页使用相同的位置。取消和失败保留已收到的思考和正文，
重试追加新的块并保留原尝试。
主模型原始输出用于上下文续接。工具记录通过 `AgentToolUpdatedNtf` 提供检查权限、执行和终态，
并在 `permission_allowed` 保存最终是否允许、在 `permission_reason` 保存判定理由；判定期间任务停止时两者都不记录。展开工具后，「权限判定」先显示已允许或已拒绝，再显示理由；权限拒绝的工具沿用失败状态，「失败原因」显示权限拒绝。

公共提示和工具定义保持稳定，会话环境位于公共前缀之后，历史与工具结果只追加。
根项目规则在会话开始时读取一次，后续修改在新开会话生效。
应用、项目规则和直接用户输入的来源保存在内部历史中，发送供应商请求前去除内部来源字段。
权限模型使用独立提示词与 Responses API 结构化输出（`json_schema`），按极简安检单提供最近 1–3 条真实用户原文、最近 3–5 步工具摘要、可选 `reason` 意图与本次完整动作，绝不包含工具返回正文或项目规则。
直连客户端使用 `cjson` 编码一次请求体并直接流式解析 SSE 响应。
模型用量按主模型与权限模型分别记录；命中以供应商实际返回的 cached tokens 为准。

## 项目资料与删除

Agent 按登录账号保存云端项目的显示名称与置顶状态。侧栏管理请求按项目标识定位，云端项目删除后同名重建会得到新标识。同账号设备收到变更通知后获取最新快照。

删除前校验确认时的会话数及任务状态，再记录删除意图、清理所属历史和项目目录，并发布变更。服务重启可继续未完成的清理。
