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
| `user`         | `.gateway` 按 `username` 隔离持有的用户身份、权限快照与连接集合 |

```mermaid
flowchart LR
    Registry["App Center 节点"] -->|"目录版本与应用监听地址"| G["Gateway 单实例 .gateway"]
    G -->|"仅密码派生"| SC[".scrypt"]
    G -->|"1:N（按 username 隔离）"| U["user"]
    G -->|"1:N"| N["connection 订阅"]
    G -->|"app_id、代次、身份与原始字节"| E["Agent 容器的 app_endpoint"]
    E -->|"独立发送协程直推通知"| G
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

每个 Skynet 容器内的 `main` 持有该节点的协议和服务地址。Kubernetes 在 `<project>-core` Namespace 的 `base` 清单中运行 App Center、App Builder（仅暴露集群口 `18096`）、Sandbox Manager、Gateway 与 `web-client`，`local` overlay 附加内置 MongoDB 8.0、内置 Gitea 28.5 与本机回环入口转发 `local-entry`，`external-local` overlay 仅附加 `local-entry` 并对接外部 MongoDB/Gitea，按依赖就绪顺序完成连接。
每个节点在业务服务之前启动本机唯一的 `.database`，通过 Skynet 原生 MongoDB 驱动建立连接。各服务通过本机 RPC 读写集合，关服时在业务服务退出后断开连接。
首次批准时，App Center 先校验必填运行参数、上架资料与 AI 审查匹配关系，再由本机 `.database` 按 `app_<request_id>` 确定性创建或刷新专属账号并验证建库（在目标库创建空集合 `_app_center`），最后一次写入 `approved`、`settings`、`registration_key` 和 `database`（审批版本与目录响应仅携带公开字段，`secret` 仅返回 `configured`；主镜像与沙盒镜像的 `crane` 锁定以及路径过滤的客户端包提取校验已在封闭构建提交或平台应用启动对账阶段完成）。创建或写回失败时申请仍待审，重试会幂等刷新同一账号并完成写入；拒绝审批时若该应用尚未绑定数据库，幂等撤销 `app_<request_id>` 残留账号，并在原待审镜像失去全部引用时精准单点回收对应 Gitea OCI 镜像版本。

所有独立业务应用统一由 App Center 单向调度零 RBAC / 零数据库 / 零 Gitea 管理员凭据的独立构建服务 `App Builder`（`<project>-core`，仅监听集群口 `:18096`，严格 Egress 策略禁止访问 App Center 与公网）封闭构建上线：批准立项后 App Center 在 Gitea 专属私有组织幂等建仓、保护 `main` 分支并签发三类带实例短哈希且核对归属 ID 的机器人（每应用 `bot-<inst>-<app_hash>`、全局只读拉镜 `bot-pull-<inst>`、全局推镜 `bot-push-<inst>`）；Agent 主容器通过 `agent_filesystem`（`O_NOFOLLOW`）与私有裸仓 `git-sandbox` 以 `<= 512 MiB` `git bundle` 仅同步 `main`（沙盒零凭据、零访问 Gitea）；构建时由 App Center `building_apps` 覆盖全链路并与清槽/下架互斥，调 `App Builder` 的 `build_from_git` 验证 `git merge-base --is-ancestor`、复用共享 `platform.app_source_filter` 校验源码、预检测试槽额度（超额直返 `quota_exceeded`，由 App Center 在短锁重检后统一建单）、在无网零凭据扩展 `git-sandbox` 内完成封闭前端编译，再以两步独立 `crane`（基础仓读 + `bot-push-<inst>` 推 Gitea OCI Registry）产出不可变 `@sha256` 摘要；落盘测试槽与测试槽换新/清槽/驳回/批准新正式版时，在 `not self.uncertain[app_id]` 保护下精准单点回收无引用镜像。测试槽日志由 App Center 代码层硬限仅允许应用管理员读取 `app-test-<hash>-*` Pod。上架前 AI 辅助审查的 Agent 对话工具 `ai_review_release` 与应用中心测试槽详情一键触发统一共用 App Center 单飞运行态（仅内存态、不广播全站通知）直调内置 Agent 专属注册服务 `@ai_reviewer`，由 Agent 裸仓直读 Gitea 原始 blob 并按安全增量或 `<= 100 KiB × 8` 确定性分批完成全栈审查，最后经 `platform_submit_release` 复用同一份可信报告提交待审。

App Center 从 MongoDB 加载审批、测试槽记录与期望启停状态，在 `<project>-apps` Namespace 按批准的仓库 `@sha256` 摘要分别编排正式槽（`prod`：`app-<hash>`、`skynet.io/role=app`、`vol-<app-hash>`）与测试槽（`test`：`app-test-<hash>`、`skynet.io/role=app-test`、`app_test_<hex>` 专属库、`vol-test-<app-hash>` 与独立 `Secret`），清单字段、配额基线与网络隔离规则见[应用部署清单与双槽编排](../CONFIGURATION.md#应用部署清单与双槽编排)。编排器生成稳定虚 IP 的 ClusterIP Service（`publishNotReadyAddresses: true`，避免 CoreDNS 缓存指向已销毁 Pod）、`Recreate` Deployment、单 PVC、不可变内容哈希 `Secret`（内容不变直接复用；参数变更则新建并切换 Deployment `secretRef` 触发重建，再按 `skynet.io/env-hash!=<当前值>` 清理旧 `Secret`）与全出网 `NetworkPolicy`，注入 `CLUSTER_BIND_HOST=0.0.0.0` 与固定集群端口 `APP_CLUSTER_PORT=18090` 并返回应用 Service DNS 主机名 `host`，应用注册上报端口后拼装 `host:port`（通过 1 秒 `register` 心跳携带 `slot` 维持双槽在线状态与路由）。Gateway 只持有用户管理协议，由单实例 `.gateway` 接收应用目录并按 `(slot, app_id, endpoint, generation)` 缓存本机代理。

停用时先带 60 秒超时排空应用（`drain` 超时记录 `drain_timeout` 后直接缩容），随后将 Deployment 缩容为 0，由 K8s GC 经 `ownerReferences` 自动清理该应用 Pod 名下的全部沙盒 Pod，并保留原库、账号、PVC、Gitea 仓库、镜像与运行参数。下架经服务端锁内核对统一随机 `expected_lifecycle_id == doc.lifecycle_id`（同时防过期误删业务应用与重新登记的内置 Agent）及管理员强确认后，统一按 `AppCatalog.has_pending_removal` 推进清理并可跨故障重试收敛：删除测试槽与正式槽全部 K8s 资源、撤销账号并删除正式库与测试库、前置核对组织/仓库/机器人全部归属 ID 通过后再删除 OCI 镜像包（单轮超限可重试）、Gitea 仓库与单仓机器人，并清空运行参数、立项状态、测试额度及所有用户的该应用管理员权限。重新立项或重新登记时生成全新随机 `lifecycle_id` 与全新资源。

App Center 与平台级 `Sandbox Manager` 节点分别在运行镜像内置校验 SHA-256 的静态 `kubectl`（App Center 另带 `crane`），经 `process_launcher` 非阻塞调用 Kubernetes API 与 `kubectl exec -i`（所有业务应用零特权、不持有集群凭证或 `docker.sock`）。`Sandbox Manager` 按 `epoch + revision` 与 App Center 拉推对账沙盒策略，在 `<project>-apps` 按同生共死模板创建 `sb-` 沙盒 Pod，并受集群级 `ValidatingAdmissionPolicy` 强制约束边界。

提交镜像时，应用中心在应用锁外经路径过滤的 `crane export` 提取可选的客户端包到 `<root>/.tmp/`，不阻塞目录查询与关服。归档总量、逐项大小、条目数和提取时间均受限，校验完成后核对摘要，进入应用锁原子落盘至 `<root>/<app_id>/<digest>`，并通过同一份申请记录审批镜像摘要和客户端包。目录按应用 ID 分页：公开目录 `catalog` 仅返回已批准未下架应用的公开摘要（`app_id`、名称、在线状态、运行版本与可选客户端包摘要），不暴露镜像、部署参数、测试槽或审批详情；完整管理视图 `services` 仅返回给应用中心管理员、该应用管理员或待审立项的申请人本人。即使服务暂停，已批准且未下架的客户端包仍可由已登录账号按摘要、路径和偏移分块读取。

落盘、提交和运行期清理按应用加锁；启动时清理残留的 `<root>/.tmp/`。已下架应用的新待审包与未下架的已批准包都要保留。数据库写入未确认时暂停清理，直到可以重新核对记录。
正常关服时，`Node:close` 按逆序逐个关闭业务服务：服务进入关服状态后先拒绝新业务（放行 `closing_commands` 声明的收尾与协调命令，如 App Center 的 `directory` 心跳与 `register`），调用可选的 `begin_close` 通知在途长命令尽快退出，等待在途命令结束后再调用单阶段 `close`。App Center 在 `begin_close` 中冻结运维变更（令等待应用注册的请求立即失败退出），在 `close` 中并发排空并缩容应用，将最后通知送达在线的 Gateway，随后逆序关闭 `.database`。
应用注册和网关获取目录有就绪期限。正常关闭保留服务 VM 至进程结束，全部清理成功时退出 0；某个服务清理失败时不继续关闭后续服务，进程保持存活等待人工处理重试（K8s 宽限期满后由 kubelet 强制终止）；
卡住时的强制停止统一由 Kubernetes 执行（`control.sh force-stop` 强制缩容/删 Pod）。容器原地重启由 Kubelet 负责，Pod 丢失重建由 ReplicaSet 控制器负责。

### 服务目录与模块加载

服务端采用三层结构：跨项目通用底座 `server/skynet_base`、`skynet_agent` 平台定制层 `server/platform_sdk` 与五个互不依赖的独立项目 `server/gateway`、`server/app_center`、`server/app_builder`、`server/sandbox_manager`、`server/agent`；跨节点平台测试位于 `server/tests`。

通用底座的目录分层、服务托管壳、预加载扩展与模块加载规则见 [通用底座使用指南](../../server/skynet_base/README.md) 及 [开发模式与目录归纳](../../server/skynet_base/docs/patterns.md)，本平台定制扩展见 [平台扩展层说明](../../server/platform_sdk/README.md)。各业务与平台节点职责如下：

| 目录 / 服务                                     | 职责                                                        |
| ----------------------------------------------- | ----------------------------------------------------------- |
| `gateway/src/main.lua`、`gateway/src/service/{database,scrypt,gateway}/` | 账号库命令、无状态密码派生服务、单 VM 网关服务（监听、HTTP `/auth/*`、应用流式 HTTP `/apps/*`、WS Upgrade 鉴权、会话与权限管理、应用路由） |
| `app_center/src/main.lua`、`app_center/src/service/{app_center,database}/` | 应用申请与审批、Gitea 托管与三类归属隔离机器人、统一 `lifecycle_id` 下架、通用 K8s 编排启停、精准镜像回收、超管基础设施配置与专属库分配/撤销 |
| `app_builder/src/main.lua`、`app_builder/src/service/app_builder/` | 零 RBAC/零数据库/零管理员凭据的独立封闭构建服务：仅集群口 `18096` 受理 `build_from_git`，校 `main` 祖先、共用 `app_source_filter` 防夹带、扩展 `git-sandbox` 封闭编译并经两步独立 `crane` 推镜 Gitea |
| `sandbox_manager/src/main.lua`、`sandbox_manager/src/service/sandbox_manager/` | 平台级沙盒策略对账、TCP 自有帧代理、租约池管理与受 VAP 约束的沙盒 Pod 生命周期 |
| `agent/src/main.lua`、`agent/src/service/{agent,ai_reviewer,database,llm_limiter}/` | 复用 `app_host` 启动 Agent 服务池、专属集群注册服务 `@ai_reviewer` 与节点级全局 LLM 并发叫号机 `.llm_limiter`，管理会话、异步协作调度、裸仓 `git bundle` 同步、全栈增量/分批 AI 审查、模型与工具 |

### 启停边界与热更新

初始化只能执行一次。服务就绪前拒绝业务命令。关闭由初始化所有者发起并保持幂等，等待在途命令和并发关闭调用通过 `skynet.wait`/`wakeup` 唤醒。
`close` 成功表示清理完成，重复调用返回同一次结果。关闭期间拒绝新业务，仅允许
`closing_commands` 显式登记的收尾与协调命令，例如 App Center 关服排空期间的 `directory` 心跳与 `register`。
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
服务主体也通过稳定模块表热修（如经 `control.sh hotfix` 热修服务入口 `init.lua`）。
`node` 导出稳定的 `Node` 类表，公共运行期方法的缺陷修复同样可经热修请求文件广播到 `.main` 生效；测试容器中亦可用 `skynet_console` 的 `inject <addr> <file>` 向指定实例注入脚本。
节点启动回调只执行一次，不保存在节点实例中；业务编排与公共启动流程的调整通过重启生效。
节点始终启用控制文件（目录由 `NODE_CONTROL_DIR` 指定，默认 `/tmp`），不定时扫盘；项目、平台层与底座的模块名冲突在镜像构建期由 `check_modules.lua` 检查。
节点在控制文件轮询中检查热修请求文件 `skynet-hotfix`：首行是请求编号，其余每行一个相对节点工作目录的文件。
`helper.hotfix_watch` 按显式文件列表执行单条串行流程：校验路径并映射到模块名（排除 `hotfix.lua` 中声明的不可热修模块）→ 仅编译校验全部候选源码（不执行代码）→ 统一清一次 `codecache` → 向 `.main` 及全部已就绪业务服务广播 `HOTFIX` → 汇总结果并原子写回 `skynet-hotfix-result`。
状态 `ok` 表示请求文件全部生效；`rejected` 表示尚未向任何服务派发（文件不支持热修、语法预检失败或节点正在关闭）；`failed` 表示派发后存在失败或部分更新。`control.sh hotfix` 据此恢复原文件，`failed` 时再请求一次把已更新的服务换回原代码。
模块映射覆盖库、服务主体和私有模块：服务入口 `service/<name>/init.lua` 映射为 `<name>`，子目录 `init.lua` 映射为父模块名，基础目录文件映射为短模块名。不可热修名单统一维护在 `hotfix.lua` 中。
服务不单独记录热修日志，由协调者按批次统一输出一次汇总。各 VM 的更新结果独立，不保证跨 VM 同时生效。
节点关闭先通知协调者停止受理并等待在途批次结束，之后再逆序关闭业务服务。

### 内部 RPC 与节点控制

节点内 RPC 调用语义（`rpc.call` / `call_timeout` / `call_no_timeout` / `send`）与不重试约定见 [服务与 RPC 手册](../../server/skynet_base/docs/service-and-rpc.md)。

所有节点默认通过 `NODE_CONTROL_DIR` 下的控制文件就绪、停服和热修；仅在显式配置 `SKYNET_DEBUG_CONSOLE_PORT` 时启动回环调试控制台（不加入 `Node.services`），用于测试与排查。操作入口见[服务管理](../DEVELOPMENT.md#服务管理)。
工作服务使用 `.agent_1` 等注册名，单实例服务使用 `.gateway`、`.scrypt`、`.database`。状态查询并行收集服务状态，失联服务显示 `unavailable`。

## 连接与内部消息

```mermaid
sequenceDiagram
    participant C as 客户端（唯一 1 条宿主 WS）
    participant G as Gateway 单实例 .gateway
    participant S as .scrypt
    participant P as agent (.app_endpoint)
    C->>G: POST /auth/login（账号密码）
    G->>S: derive(password, salt)
    S-->>G: hash
    G-->>C: 200（Web 写 Path=/ Cookie；原生返 Bearer token + gateway_version）
    C->>G: GET /agent Upgrade（带 Cookie 或 Bearer）
    G-->>C: 101 Switching Protocols（已绑定用户身份与权限）
    C->>G: AgentSnapshotReq
    G->>P: 本地校验到期与权限后按应用转发
    P-->>G: 模型、会话、项目
    G-->>C: AgentSnapshotRes
    C->>G: AgentChatReq(session_id?, text, model_id?)
    G->>P: 转发绑定的用户身份和请求
    P->>P: 查找或创建 AgentSession，登记本轮生成
    P->>G: 独立发送协程批量直推 publish_batch(app_id, generation, key, items)
    G-->>C: 已包含首条消息的 AgentSessionUpdatedNtf
    P-->>G: AgentChatRes 业务结果
    G-->>C: 任务已接受及 ChatSession
    P->>G: publish_batch
    G-->>C: AgentMessageDeltaNtf / AgentSessionUpdatedNtf
```

`.gateway` 在单端口上先只读 ≤ 8 KiB 请求头，按路径分流 HTTP `/auth/*`、应用流式 HTTP `/apps/<app_id>/...` 与 WebSocket Upgrade `/agent`，通过 `handshake_timeout_ticks` 单阶段超时覆盖请求头读取；具体鉴权端点、令牌与会话过期策略见[外部消息格式](#外部消息格式)。WebSocket 建连后，`.gateway` 运行单一定时心跳循环（`ping_interval_ticks = 2500`，每 25 秒对全体已连接客户端发送协议层 `Ping`），并在入站帧（含 `Pong`、业务帧与对端 `Ping`）刷新 `last_activity_at`；连续超过 `pong_timeout_ticks = 6000`（60 秒，实际检出窗口 60–85 秒）无入站活跃的连接由单飞回收器在二次核对最新活跃时间后执行清理，防止写库等待期间误踢恢复连接或重入叠扫。`web-client` Nginx 对 `/auth/` 与 `/agent` 提供入口频率保护（超限返 `429`），配置 `PUBLIC_ORIGIN` 启用外网访问后，按 `REAL_IP_HEADER` 还原真实来访地址并对 `/auth/login`、`/auth/register` 叠加按单 IPv4 与 IPv6 `/64` 的严格限流（详见[外网安全访问部署指南](../EXTERNAL_ACCESS.md)）；`.gateway` 内保留全局密码与 `resume` 兜底限流保护认证队列。

普通登录不会自动创建账号。`AuthStore` 内部不设后台定时协程（仅 `AppRouter` 保留常驻 1 秒目录轮询协程）：WS Upgrade 上线时若持久化会话距上次写库超 1 小时则顺延 `expires_at`；`POST /auth/resume` 对健康会话仅只读校验，遇到已过期、已失效或失权会话时会调用 `_revoke_session` 写库删除并踢连；在线热路径读内存会话与权限（`/apps/*` 同步校验 `absolute_expires_at`），不中断已在线活跃连接，该会话最后一条连接断开时先留在内存回写 `expires_at` 并在写库返回且计数仍为 0 时释放（离线 0 残留），正常关服时统一回写。登出、淘汰、改权限在写库后于同一 VM 内同步踢出连接或更新 `user.permissions`（并撤销失权应用关联的测试票据与测试会话）且推送 `UserManagementChangedNtf`；客户端权限保存统一经 `UserManagementSetPermissionsReq/Res` 单条请求在串行写队列内先重新鉴权并按集合核对原角色与显式授权基线（不一致则拒绝覆盖，要求先加载最新权限）、再在目标账号临时副本上校验全部变更（上限 128 项应用变更、保留超级管理员原有显式授权且不允许同时修改应用列表、禁止降级最后一名超管）后以单次数据库替换落盘；若首次超管、公开注册开关或权限写入遇数据库超时结果未知，则记录 `dirty_permissions` 脏标记并在数据库恢复后的下一次访问自动回读对账，返回“保存结果待确认”提示交客户端按稳定 `user_id` 核对。系统角色有普通用户、系统管理员和超级管理员；所有非保留业务应用（含应用中心、Agent 及已立项独立业务应用）的管理权限按应用单独授予，超级管理员自动拥有全部应用管理权限。

每次接入生成独立 `connection_id`，所有状态回调均检查当前连接对象身份，连接清理至多发生一次。单实例 `.gateway` 直接从 App Center 获取路由快照、按 `(slot, app_id, endpoint, generation)` 缓存集群代理，并通过 `skynet.fork` 异步派发每条业务请求（单连接在途上限 64，超限返回独立限流错误码 `too_many_requests`）避免阻塞读帧循环；同时通过 `http.websocket` 原生 `handle.warning` 回调监控写缓冲，待发缓冲达到 16 MiB 时先摘除连接再以 `socket.shutdown` 立刻释放积压缓冲。

单实例 `.gateway` 的离线容量压测脚本位于 `server/gateway/tests/bench/`，可通过 `make -C server/gateway bench-gateway` 复现；如后续突破单节点上限，可通过前端多节点水平扩展承载。
应用节点完成 Cluster 握手后进入路由表，并通过 1 秒 `register` 心跳维持在线状态及获取 Gateway 集群地址（原地重启由 Kubelet 负责、Pod 丢失重建由 ReplicaSet 控制器负责）。其 `app_endpoint` 解码消息并按 `FNV-1a32(用户名) % N + 1` 选择 Actor，N 为应用配置的实例数。
应用通知写入 `app_endpoint` 的有界队列（满时丢弃最旧），由独立发送协程按最多 32 条且总载荷不超过 192 KiB 合批，经 `publish_batch` 直推 Gateway `.gateway`（校验 `app_id + generation + key`）；Gateway 不可达时客户端按 `revision` 缺口拉快照恢复。Skynet Cluster 通过底座层的 `clusteragent.lua` / `clustersender.lua` 包装器统一将 `socket.lwrite` 指向 `socket.write`，保证大包与小包同优先级严格保序。

管理员停用应用时，主服先撤回新请求的路由，Agent 取消在途任务、等待发送协程带超时推完缓存通知后退出，App Center 随后将 Deployment 缩容为 0 并清空全部沙盒 Pod。再次启用时生成新的代次，沿用专属库和 PVC，Gateway 的登录会话不受影响。
Agent 再次启用或重启后，在用户首次发出业务请求时读取已保存的会话，不续跑中断的任务。没有收到结果的工具调用会标为执行中断。下架经二次确认后彻底删除全部 K8s 资源与 PVC、撤销账号并删除专属库，重新批准时分配全新的空库与新 PVC。
应用中心将期望的启用状态写入 MongoDB 的 `skynet_agent.app_center`。启用的应用 Pod 意外终止时，Kubelet / ReplicaSet 控制器自动原地重启或重建 Pod，新实例启动后主动向 App Center 注册自动恢复路由；关服时并发排空并缩容全部应用。单独重启 Gateway 会断开当前 WebSocket 连接，但所有登录会话均持久化保存在平台库 `user_sessions` 中（仅存令牌 SHA-256 摘要，以 `persistent` 区分持久化与临时会话），Gateway 恢复后客户端可自动免登录重连（本地 `web-client` 通过 CoreDNS 动态解析无需重启），且不会停止运行中的 Agent。

Agent 服务校验路由来源和用户 ID，再从 `agent.handler.REQUEST` 动态查找方法。
返回结果只发给请求连接。应用通知由 `.gateway` 按应用代次、密钥和用户推送到已访问该应用的活跃连接。
协议命名见[公共隐式约定](../../隐式约定.md#公共协议)，handler 与分发规则见
[服务端隐式约定](../../server/隐式约定.md)。
未知应用、应用下线或远端调用失败会收到与原 `app_id` 和请求编号匹配的路由错误。

## 配置与传输

配置加载、监听地址、服务实例数、模型与工具参数统一见[配置说明](../CONFIGURATION.md)。
模型请求使用从发送到流结束的总截止时间，包含停滞流；超时后关闭
供应商连接并释放该会话的本轮占用。客户端发送命令只等待接受确认，任务通过推送跟踪。

`helper.protobuf.load` 只由 main 执行。消费者初始化时 `attach` 共享只读 schema，再由各自 VM 中的
`network.protocol` 对象建立本地类型映射。require 顶层不进行文件读取或切换 Protobuf 状态。
main 在整个进程生命周期内存活，不提前释放 schema。

### Protobuf 编解码

Gateway 加载 `gateway.proto`（汇集 `user_management/schema.proto`）。App Center 加载 `app_center/schema.proto`，由自己的节点处理目录与审批请求（启动时自动对账并批准配置项 `platform_apps` 声明的平台应用）。客户端宿主的 `platform.proto` 汇集用户管理与应用中心的协议。业务应用加载由 App Center 按镜像必填 `/opt/skynet/deploy.json` 的 `main.schema` 统一注入的 `APP_SCHEMA` 入口，例如 `agent/schema.proto`。

业务服务在初始化阶段调用 `attach()`，随后按完整消息类型名编解码，例如：

```lua
local protobuf = require("helper.protobuf")

-- 接入本节点 main 持有的协议。
protobuf.attach()

local data = protobuf.encode("skynet.agent.v1.UserManagementSelfReq", {})
local message = protobuf.decode("skynet.agent.v1.UserManagementSelfReq", data)
```

`network.protocol` 管理节点内的类型哈希。新增应用协议时，发布应用客户端并更新其容器。主服可持续运行。

## 外部消息格式

Agent 的会话、执行和业务类型位于 `common/proto/agent/`。客户端 App 和对应服务端节点各带一份兼容的协议。
固定二进制向量和真实网络检查入口见[开发指南](../DEVELOPMENT.md#测试与验收)。

每帧是 `类别 u8 | 请求编号 u32 | app_id 长度 u8 | app_id ASCII | 载荷`，整数使用网络字节序。
类别 1、2、3 分别表示请求、响应、通知。其载荷为 `完整消息名 FNV-1a32 u32 | Protobuf 字节`。
类别 4 表示平台路由错误，载荷为 `错误码 u8 | UTF-8 说明`。App ID 长度为 1–63 字节，采用小写字母、数字和单个连字符分段，以字母开头。
WebSocket 传输上限以 [common/proto/wire.json](../../common/proto/wire.json) 为唯一真源（`max_frame_bytes`、`fragment_chunk_bytes`、`max_message_bytes`），不做动态协商。不超过 `fragment_chunk_bytes` 的公共帧零开销原样直发；超过 `fragment_chunk_bytes` 且不超过 `max_message_bytes` 的公共帧按固定 9 字节头（`marker=5 u8 | total_len u32 | offset u32`）拆成不超过 `fragment_chunk_bytes` 的连续二进制 WebSocket 帧，在接收端顺序重组后再解公共帧。

请求消息 ID 从 1 严格递增，达到 `2^32 - 1` 后关闭连接，服务端忽略已处理 ID。
普通响应复用请求 ID；`Ntf` 主动推送使用 ID 0，不进入请求的 pending 表。
`ret` 与 `common/enum/error_code.lua` 一致，1 为成功。错误详情与供应商堆栈只记录在服务器。

| 请求                                                   | 成功内容                           |
| ------------------------------------------------------ | ---------------------------------- |
| `AgentSnapshotReq(cursor?)`                            | 按 192 KiB 真实编码预算分页返回用户设置、云端项目和会话摘要；未完时附带 `next_cursor` |
| `AgentSessionHistoryReq(session_id, before?)` | 按时间从早到晚排列的一页消息 |
| `AgentChatReq(session_id?, text, model_id?, attachment_paths?)` | 接受确认和 `ChatSession`（运行中且无待答问题时自动转为 `steer` 排队，运行中插话拒绝携带附件） |
| `AgentQuestionAnswerReq(session_id, run_id, call_id, answers)` | 提交 `ask_user` 问答结果，唤醒当前任务并返回更新后的 `ChatSession` |
| `AgentMessageCancelReq(session_id, run_id)`                 | 取消已确认（级联取消全部运行中子任务并等待退出），任务退出后再推送终态 |
| `AgentTaskCancelReq(session_id, run_id, task_id)`           | 强校验 `task_id` 格式后精准取消该异步任务的独立子 `Run`，不影响主任务与兄弟任务 |
| `AgentSessionModelSetReq(session_id, model_id)`             | 更新后的 `ChatSession`             |
| `AgentSessionUpdateReq(session_id, title\|pinned)`          | 更新 `sessions` 权威元数据并返回更新后的 `ChatSession` |
| `AgentSessionForkReq(session_id, anchor_message_id, mode)`  | 校验完整轮次边界后按 `1..cutoff_seq` 逐条复制 `history` 并最后写 `sessions`（附 `forked_from`）返回新分支 `ChatSession`；允许末尾损坏的 `read_only`（非 `storage_failed`）会话在首个损坏/缺号前从有效前缀分叉 |
| `AgentSessionRewindReq(session_id, anchor_message_id, mode, text?)` | 在临时会话回放有效前缀并完成项目、模型与附件准备后，向 `history` 末尾单次追加带顶层 `rewind_to = keep_seq` 的新 `ask`（不改写或删除旧历史），同步元数据并替换内存会话发起新轮次 |
| `AgentWorkspaceRollbackReq(session_id, checkpoint_id, expected_tree_id)` | 强校验 40 位 `expected_tree_id` 与本项目实时三步重建树严格一致且同项目无运行中任务后，先拍 `bak-*` 备份快照再在同一一次性索引下非强制还原受控工作区文件、写后校验并落盘 `rollback` 事件 |
| `AgentSteerCancelReq(session_id, run_id, steer_id)`         | 撤回尚未被 `drain_steers()` 注入的排队插话（已注入时明确提示拒绝） |
| `AgentSteerEditReq(session_id, run_id, steer_id, text)`     | 修改尚未被 `drain_steers()` 注入的排队插话正文（已注入时明确提示拒绝） |
| `AgentSessionSearchReq(query, limit?, scope?)`              | 在用户锁外通过部分索引按不可变 `scope` 前置过滤并由 `rewind_filter` 算出有效区间，仅按 `created_at` 倒序流式检索有效历史正文（跳过作废序号且不占 500 预算、安全阀 5000）并返回带 `project_id` 的去重命中片段 |
| `AgentUsageSummaryReq(scope, range)`                        | 在用户锁外按视角与时间窗聚合 `usage_daily` 用量（`scope="all"` 仅管理员） |
| `AgentCustomSkillsListReq` / `SaveReq` / `DeleteReq`        | 查询、保存与删除用户个人纯文本自定义技能（拒绝与平台内置技能重名，上限 24 条、单条 ≤ 64 KiB） |
| `AgentWorkflow*Req` / `Res` / `Ntf`                         | 用户级 `agent.workflow` 模块承载工作台项目、立项审批、角色内核配置、里程碑、任务审批/暂停/恢复/开工确认/验收/打回/在途变更/拆分/作废/人工恢复/旧沙盒销毁确认及指挥官变更提案全套协议；方案阶段全程只读沙盒 + DB 真源，编码阶段强制任务独占可写沙盒与两步派发/退出销毁屏障，启动后由 `main.lua` 异步 4 来源分批经 `.app_endpoint` 恢复未完成操作与排队任务 |

登录、注册、续期、退出、测试票据兑换和注册状态查询统一走 Gateway 的同源 HTTP 端点 `POST /auth/status`、`POST /auth/login`、`POST /auth/register`、`POST /auth/resume`、`POST /auth/test-ticket`、`POST /auth/logout`（要求 `X-Skynet-Auth: 1` 请求头，校验 `Sec-Fetch-Site` 及 `Origin` 与 `Host` 一致，并限制正文 ≤ 8 KiB）：
主域（本机 `http://localhost:<port>` 或配置的公网 HTTPS 域名）禁用 `/auth/test-ticket`；独立测试子域（`skynet-test-<12-hex-app-hash>-<port>.localhost`）仅放行 `/auth/{test-ticket,status,resume,logout}`、`/agent` 与 `/apps/<app_id>/...` 并禁用 `/auth/{login,register}`。一次性 `test_ticket`（15 分钟有效）经 `POST /auth/test-ticket` 兑换为绑定 `test_scope = { app_id, as_admin }` 的 2 小时临时 HttpOnly Cookie 会话，Gateway 路由仅放行目标测试槽 `app-test-<hash>`、目标应用的测试目录 `AppCenterListReq` 与测试包 `AppCenterClientPackageFileReq`，不顶掉主站登录态与正式版 IndexedDB 数据。
Web 端通过带版本后缀的 Cookie 持有会话（`Path=/; HttpOnly; SameSite=Strict`，不设置 Domain，HTTPS 下附带 `Secure`；后续变更 Path/Domain 须递增版本后缀）：本机 `localhost` 主站由 `HttpAuth.resolve_cookie_name` 依据入口校验后转发的规范 `Host` 端口集中选用 `skynet_session_v1_<port>`（默认 HTTP 端口 80 为 `skynet_session_v1_80`，畸形本机 Host 拒绝而不回退，忽略 `X-Forwarded-Host`），公网 HTTPS 域名与独立测试子域维持 `skynet_session_v1`；请求中含多枚 Cookie 时仅精确读取本端口名称，退出与明确过期仅清除本端口 Cookie，临时故障不清。响应体返回 `gateway_version` 而不返回原始令牌；原生端通过 `X-Skynet-Auth-Mode: bearer`（登录/注册）与 `Authorization: Bearer <token>`（续期/退出/WS Upgrade）收发令牌，浏览器请求（含 `Origin` 或除 `Sec-Fetch-Mode` 外的 `Sec-Fetch-*` 头）禁止使用 Bearer 模式。
所有登录会话（含勾选与未勾选「保持登录状态」，由 `persistent` 字段区分）统一持久化在平台库 `user_sessions`（仅保存 32 字节不透明令牌的 SHA-256 摘要，不轮换）；持久化会话 7 天空闲过期、30 天重新认证上限，临时会话 24 小时重新认证上限（均在重连、续期及 `/apps/*` 鉴权时校验，不中断已在线活跃连接）；单账号的常规会话与测试会话分池各保留最多 32 条（合计最多 64 条），优先淘汰离线会话、再按最近活跃时间最老淘汰，Gateway 重启后均保持有效直至自然过期或显式退出。
WebSocket 在 HTTP Upgrade 阶段直接验 Cookie 或 Bearer 令牌并绑定身份，用户管理请求直接由已认证的宿主连接发送，接口见[用户管理协议](../../common/proto/user_management/schema.proto)。

### 应用流式 HTTP 文件通道

面向大文件、图片与流式归档，Gateway 开放零具体应用逻辑的通用流式 HTTP 通道 `/apps/<app_id>/<subpath>`（拒绝 `app-center`、`user-management`），复用现有集群口 `18082` 经 `app_endpoint` 的 `http_open` / `http_write` / `http_finish` / `http_read` / `http_abort` 按 `256 KiB` 分块流式转发至目标用户所属业务工作服务（未实现 `handle_http_open` 的应用直接返回 `404` JSON）：

- **通用鉴权、响应头白名单与纯内存在线直查**：所有写操作（`POST` / `PUT` / `DELETE`）强制要求同源及 `X-Skynet-Auth: 1`；浏览器及测试子域禁用 Bearer；Cookie 认证的 `GET` 仅放行 `Sec-Fetch-Site: same-origin`（拒绝 `none`、缺失与跨站，一律 `403`）；原生端经 `Authorization: Bearer <token>` 认证。Gateway 仅按令牌纯内存检索当前已通过 WebSocket 在线的会话（零 DB 查询、零登录限流消耗、不修改连接引用计数；离线返回 `401`），按 `test_scope` 自动路由正式槽或测试槽并实时校验管理权限（撤权立刻 `403`）。业务应用响应头按严格白名单透传（仅放行单值 `Content-Type`、`Content-Disposition`、`Cache-Control`、`ETag`、`Last-Modified`，缺省 `Cache-Control` 补 `private, no-store`，剥离 `Set-Cookie` 等一切非白名单头），并由 Gateway 与 Nginx `/apps/` 统一无条件输出 `Content-Security-Policy: sandbox`、`X-Content-Type-Options: nosniff`、`X-Frame-Options: DENY` 与 `Referrer-Policy: no-referrer`。
- **上传边界、并发上限与拒收排空**：仅支持 `GET` / `POST` / `PUT` / `DELETE`；带请求体的上传必须提供明确 `Content-Length`（上限 `64 MiB`，超限在读体前返 `413`），拒绝 `Transfer-Encoding: chunked` 或缺失长度（返 `411`）。活跃 HTTP 流全局上限 `32`、单用户上限 `4`（超限返 `429`），全链路不设固定总时长上限，统一按「连续 `30s` 无进展才断开」（上行每次读重置 `30s` 空闲超时；Agent 侧保留 `30` 分钟空闲兜底防止网关崩溃遗留孤儿流），会话退出或关服时立即中止在途流并发送 `http_abort`。仅对已通过登录鉴权且已占用流名额后由应用提前拒收的 `POST`/`PUT`（如超配额 `413`、大图 `413`、重名 `409`），在写出完整错误响应后按单次读 `5s` 空闲超时排空剩余请求体至剩余 `Content-Length` 或对端先关连（EOF），排空期间继续占原有流名额，关服或流中止时立即停止，确保大文件被拒时客户端稳定读到 JSON 错误而非 `TCP RST`；占名额前的拒收（`401`/`403`/`404`/`405`/`411`/头判 `413`/`429`/`503`）直接关闭不排空。
- **事件驱动下行背压与断连保护**：响应头由网关直接按 HTTP/1.1 输出（已知 `content_length` 输出精确 `Content-Length`，未知长度如流式归档输出 `Transfer-Encoding: chunked`）。下行注册 `socket.warning` 与 `socket.onclose`：写缓冲达到 `2 MiB` 时暂停 `http_read`，缓冲排空收到 `size = 0` 立即唤醒恢复；暂停期间每 `5s` 通过 `socket.netstat()` 检查该连接已发送字节（`write`）与待发缓冲（`wbuffer`），有进展即续期，连续 `30s` 无任何字节发出才强制 `socket.shutdown` 断连并调用 `http_abort`；若下行中途发生业务或 RPC 错误，直接关闭底层 socket 且绝不输出 chunked 结束帧 `0\r\n\r\n`。

`AgentSnapshot` 按 192 KiB 真实 protobuf 编码字节预算分页返回 `projects` 与 `chat_sessions`：首页附带 `models`、`default_model_id`、`permission_model_id`、`subagent_model_id` 与 `max_message_length`（UTF-8 字节上限），未返回完时通过 `next_cursor` 指向下一页，客户端透明续拉并合并期间缓冲的推送。`chat_sessions` 是 `ChatSession` 列表，允许为空；每项的 `session` 为 `SessionState`，
包含会话身份、标题、revision、运行状态、活跃协作任务 `active_tasks` 与待命提示 `waiting_summary`，摘要的消息列表为空；完整历史加载后，`model_id`、`permission_model_id`、`subagent_model_id` 为该会话的实际模型 ID。
快照的 `models` 提供公开模型清单，`default_model_id` 用于新草稿；快照中的 `permission_model_id` 与 `subagent_model_id`
为空时分别表示权限判断与只读子智能体跟随会话选择，否则使用指定模型。

`AgentChatReq.session_id` 缺省或空串时，先校验文本和模型参数，再创建会话并发送首条消息。
非空但不存在的会话 ID 返回失败，不创建会话。`model_id` 仅在首次创建时生效。当目标会话已有活跃任务且未在取消或等待 `ask_user` 回答时，`AgentChatReq` 自动作为中途插话（`steer`）加入内存队列 `SessionState.pending_steers`（上限 5 条）并广播快照；待当前工具批次结束或模型无工具准备收尾前统一排空，写入持久化 `steer` 事件（带递增 `position`）、记录至 `ChatMessage.steers` 并向模型上下文尾部追加真实用户消息（`source = "user"`）。未注入的 `pending_steers` 仅存运行期内存，取消时清空，服务重启中断后提示用户重新发送。
`AgentChatRes`、`AgentQuestionAnswerRes`、`AgentSessionModelSetRes` 与 `AgentSessionUpdatedNtf` 统一通过 `chat_session` 返回会话元数据和最近两条消息；若最近两条消息合计超过 192 KiB，自动降级为仅携带最近一条。
`AgentSessionUpdatedNtf` 在开始生成、模型切换、提问挂起/作答、插话排队/注入、上下文压缩状态变更、取消请求和最终完成时更新会话状态。
`AgentMessageDeltaNtf` 携带会话、任务、消息 ID、增量和递增会话版本。
历史请求省略 `before` 或传 0 时返回最近一页。下一次传回本页的 `message_start`，读到 0 即达开头。
每页最多 20 条，按 protobuf 编码后的真实字节以 192 KiB 为预算切页；单条工具展示记录限制在 32 KiB 以内，整条 `ChatMessage` 展示副本也严格受 192 KiB 预算约束（只裁剪展示副本，不影响模型历史）。消息状态分为生成中、完成、停止和失败。
时间为毫秒时间戳，业务 ID 为不透明字符串；`run_id` 跨连接稳定，与线路请求编号分离。

网关 WebSocket 传输上限严格执行 [wire.json](../../common/proto/wire.json)（服务端明文 `ws` 经不让出的 `socket.write` 同步连续发送分片，天然不穿插且无需发包队列）：超过 `max_frame_bytes` 的入站单帧由底层 WebSocket 协议层直接断开；声明整包超过 `max_message_bytes` 或分片载荷超限以 1009 关闭；文本帧以 1003 关闭；无效公共帧或畸形/乱序/穿插分片以 1007 关闭；错误帧方向以 1008 关闭；出站方向若业务响应超过 `max_message_bytes`，记录日志并返回路由错误（通知超限时记录日志并丢弃）。
应用节点校验业务类型哈希和 `Req` 后缀。列表与文件分发仍保持显式分页/分块边界（App Center 目录按 [wire.json](../../common/proto/wire.json) 的 192 KiB 分页，Agent 快照与历史消息按 192 KiB 真实编码预算分页，客户端包按 192 KiB 分块下载），薄分片层专门兜底单条大原子消息（如大文本、图片与多媒体），避免每个子应用各自重复实现分包。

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
会话标题（`title`）、置顶（`pinned`）、标题锁定（`title_locked`）、自动标题标记（`title_auto_generated`）与分叉血缘（`forked_from`）仅以 `sessions` 集合为唯一真源，不写入 `history` 且重放历史时绝不覆写（重放恢复 `updated_at` 时取 `sessions` 与历史中的较晚值，避免新分叉会话沉底）；首轮首次提问写入首句兜底标题，后续对话不覆写，首轮完成后异步发起独立无工具、不重试的 10 秒轻量 LLM 请求自动总结标题（若用户已手工改名锁定则放弃覆盖）。会话分叉（`AgentSessionForkReq`）支持从任意已完整落盘轮次（含已压缩会话的压缩点之前，以及末尾损坏但非 `storage_failed` 的 `read_only` 会话在首个缺号/版本不匹配/JSON 损坏前的有效前缀）按 `cutoff_seq` 分批逐条复制父会话原始 `history` 事件至新 `session_id`（避开 MongoDB 16 MiB 单文档上限），校验重放完整（且新会话必然非 `read_only`）后按保留任务清单经 `task_files.clone_session` 将分叉点前的任务报告/日志（`.skynet-tasks/<src_sid>/`）与宿主机上下文快照（`session-contexts/<src_sid>/`）独立复制到新会话目录并按需在尾部追加 `fork_tasks` 路径迁入环境提示（不改写历史前缀以保 Prompt Cache，回放卡片路径自动映射至当前会话目录，删除父会话不影响分支阅读报告与独立追问），最后写入 `sessions` 元数据（复制中途失败不暴露半成品元数据并清理残留事件与分叉文件）；分支原样继承截至分叉点的上下文、消息与 `plan`，独立拆分 `session_id`、`title`（`（分支）`）、`updated_at`、`pinned = false`、`title_locked = false`、`forked_from`，并彻底隔离 `run`、`pending_question`、`pending_steers`、`Tools`、`Runtime` 与浏览器上下文。`history` 事件记录顶层写入 `created_at`、截断至 `16 KiB` 的 `search_text`（覆盖 `ask`/`response`/`steer`）及追加式重发时的顶层 `rewind_to`（不写入 `payload`），配合 `(user_id, created_at)`、`(user_id, session_id, seq)` 与仅含重发记录的部分索引 `user_session_rewind_seq`（`(user_id, session_id, seq, rewind_to)`，`partialFilterExpression: { rewind_to: { $exists: true } }`），由 `.agent` 与 `.database` 共用纯 Lua 模块 `rewind_filter.lua` 统一计算有效区间：重放（`restore_session` 先检全部物理序号/主键/版本/重发合法性，仅解码有效记录）、分叉与重发统一扫描定位（按有效区间早停，禁止作废轮次作为锚点，`clone_history` 透传顶层 `rewind_to`）、锁外全文搜索（`AgentSessionSearchReq` 仅按 `created_at` 倒序流式读取并跳过作废行且不占预算、回查 `sessions` 走 `_id.$in` 主键）及流式 Markdown 导出（`GET /sessions/export?session_id=<id>` 先锁 `max_seq` 再读重发记录并仅输出有效区间）均保持一致语义。`Store.reload` 直接按 `_id` 读取一次 `sessions` 权威元数据，避免过期内存覆盖最新标题。
最新可重试失败轮次由客户端以原提问文本与原附件路径列表新起一轮 `AgentChatReq`，保留原失败轮次历史并分配新的消息 ID 与 `run_id`，不做原位替换。用户身份保存在平台库。Agent 通过本节点的 `.database` 在专属库中保存 `app_settings`（管理员模型与存储上限配置）、`settings`（用户偏好与项目资料）、`sessions` 和 `history`，
登录恢复直接按 `user_id` 查询 `sessions` 元数据集合，展开会话时按需分页重放 `history`。首条提问包含会话格式版本，每条事件带独立版本。
完整工具请求写入成功后才派发，结果写入成功后才继续调用模型。恢复时将缺少结果的请求标为执行中断，要求模型核查副作用。
未知版本和上下文缺口会让受影响的会话只读，其余会话独立恢复。

## 安全与验证

控制台仅在回环地址监听。WebSocket 路径在握手阶段校验，模型密钥只通过管理员设置请求写入，不随响应或快照返回。
Gateway 使用密码认证，限制密码尝试，并在服务端校验权限。远程接入由反向代理提供 WSS 并管理证书，直接使用明文 WS 时仅允许监听本机回环或 K8s 注入的 `POD_IP`。

测试入口、真实模型凭据和产物位置见[测试与验收](../DEVELOPMENT.md#测试与验收)，
验收层级以[公共编码与协作规范](../../编码与协作规范.md#测试用例)为准，
服务端验证要求见[服务端编码与协作规范](../../server/编码与协作规范.md#测试用例)。

## 工具执行与权限

`server/agent/src/service/agent/` 统一保存 Agent、模型封装、工具、工作区和权限代码。
权限检查按风险分级执行，受审动作交由 `permission/llm_judge.lua` 独立判断（免检范围、极简安检单与结构化输出约束见[独立权限判断](PROMPTS.md#独立权限判断)）。判断模型与主模型分别持有客户端，请求超时互不修改；失败、格式无效或信息不足时拒绝执行，不产生人工审批请求。

内置工具在 `tools/buildin/` 中实现并返回模型可见的 `spec`、准备动作的 `prepare` 和执行动作的 `execute`，由 `agent.tools` 静态注册并校验；新增工具修改注册列表后随服务重启生效。
会话共享工具注册表，各自持有工作目录、权限模型和服务端工具运行时（`agent.tools.runtime`），所有调用都经 `agent.tools` 检查权限。

`read_file` 在工作区容器进程内逐级校验符号链接并按行读取普通文本文件，同时支持按魔数识别工作区内 `≤ 2 MiB` 的 PNG/JPEG/WebP/GIF 图片（拒绝 SVG/普通二进制/超限文件）并经 `agent.media_image` 统一多模态图片管线将图片原子复制为不可变副本 `.skynet-attachments/read-<16hex>-<safe_name>` 返回尺寸与路径引用（原图随后被覆写亦不篡改历史），`browser` 截图（`.skynet-attachments/browser-<16hex>-...`）与通用视频查看工具 `inspect_video`（`.skynet-attachments/video-<16hex>-<idx>_t<ts>s.jpg`）复用同一套不可变副本管线且全路径**零 Base64 落库**，仅在内存水合给支持识图的模型并经 `ToolCall.image_paths` 下发前端预览，压缩时保留本轮工具图片、将更早轮次图片转为文字占位。`inspect_video` 免权限审查且支持并发，在无网络 `workspace-sandbox --tcp=` 中以严格参数数组调用 `ffprobe`/`ffmpeg`（强制 `O_NOFOLLOW` 与魔数校验仅放行 MP4/WebM/MOV `≤ 50 MiB`），单次硬限最多 8 帧、长边 `≤ 1024px`、总帧字节 `≤ 3 MiB`、超时 `20s`，抽出的 JPEG 直接原子落盘至 `.skynet-attachments/`，沙盒 stdout 仅返回极小 JSON 元数据从而彻底绕开 2 MiB 内部帧通道上限。`web_fetch` 为受权限审查的串行公网抓取工具（避免并发撞权限模型单客户端 `llm_client_busy`），在工作区沙盒中复用 `deploy/browser/net_guard.mjs` 校验公网 IP 并按已校验 IP 直连（含 TLS SNI 与证书域名校验防 DNS 换址），每跳重验最多 5 次重定向、15 秒超时、2 MiB 原始/解压上限、拒绝二进制并将 HTML 清洗为 ≤ 32 KiB 的 Markdown；支持官方联网搜索的模型在 `openai_responses` 适配器中按模型级 `web_search` 开关注入 `{ type = "web_search" }`、推送「正在联网搜索…」状态并解析保存安全 `http`/`https` 引用 `ChatMessage.citations`（切回不支持搜索的模型时自动剥离历史 `web_search_call`）。`find_files` 与 `grep_search` 在无网络 Landlock 沙盒中以参数数组直接调用 `rg`（ripgrep）完成工作区文件查找与代码搜索（默认遵守 `.git`、`.gitignore` 并排除 `.skynet-attachments`，故默认自动跳过含 `*` 忽略规则的 `.skynet-tasks/`；当 `path` 显式指入 `.skynet-tasks` 时自动追加 `--no-ignore` 仍排除 `.git` 以支持检索任务报告；`glob` 仅匹配文件名并交由 `rg` 原生过滤；遍历期局部无权限子目录保留已获结果并标记 `partial`）；`read_file`、`inspect_video`、`find_files` 与 `grep_search` 均免权限审查并声明 `supports_parallel`，同轮连续只读调用受并发上限节流后并发执行并按原始顺序落盘。`read_skill` 从会话按 `平台内置 > 个人全局 > 项目级` 合并的有效纯文本技能表按名读取（免审并发）；`update_plan` 为免权限审查的独占纯展示进度工具（提交 1–12 步 `{ title, status }` 落盘 `plan` 事件并经 `SessionState.plan` 广播，声明 `abort_batch_on_error = false` 使参数小错不阻断同轮后续其他工具执行；新一轮提问时自动清空已全部结束的旧计划）；`ask_user` 独占串行且免权限审查，校验 1–4 题与每题 2–5 个选项后将工具状态置为 `waiting_user`、发布 `SessionState.pending_question` 并挂起协程等待 `AgentQuestionAnswerReq`，收到有效回答后将结构化结果交回模型续跑；取消或服务关闭立即唤醒协程释放资源。

**异步协作任务调度器、无状态只读子智能体与后台命令**：每轮 `Run` 挂载 `agent.scheduler`（单轮合计活跃上限 `5`，其中后台命令上限 `3`），每个异步任务分配独立子 `Run`（带 `identity`），互不覆盖模型请求与进程句柄，支持精准单停（`cancel_task` / `AgentTaskCancelReq`）与主停止/报错时的 `cancel_all` → `await_all_stopped` 级联清理；异常中断或重启 `settle_tasks` 未终结的任务会向主上下文补入一条 `role = "developer"`、`source = "environment"` 客观中断提醒（仅含 `task_id`、类型、状态、`output_path` 与是否可断点续跑，绝不含未审查正文）。异步任务终态通知与非终态监控告警经收件箱落盘 `task_notification`（非终态带 `non_terminal = true`，重启回放不误标终结）后以 `source = "task_event"` 与不可信边界标签注入主上下文（严禁标成 `"user"`；`Compaction.split` 保护末尾尚未被主模型回复的 `task_event` 与同批 `steer`）。主 Agent 无工具调用但仍有运行中任务时进入零 Token 休眠待命，任一任务完成、监控告警或用户插话立即唤醒；也可显式调用独占工具 `wait_tasks` 原地挂起等待 `all`/`any` 或 `delay_seconds`（0 Token、无多余主模型请求，无活跃任务且无时长立即返回）。只读子智能体（`spawn_subagent` / `message_subagent`，免审并发）直接复用 `Agent` 类（`llm_purpose = "subagent"`、`prompt_mode = "subagent"`、默认 `max_steps = 100` 超步禁工具总结，设为 `0` 表示不限步数）与共享会话 `Runtime`（`Runtime:start` 放行即原子占槽，全部非后台短操作主 Agent 优先排队，关闭时唤醒全部排队者），白名单限定 `read_file`（含读图与零 Base64 副本水合）、`find_files`、`grep_search`、`read_skill`、`get_test_logs` 并跟随所选模型开启官方 `web_search`；按轮不可变报告（上限 `256 KiB`）按需落盘于 `.skynet-tasks/<sid>/<tid>-t<turn>.md`（自动生成 `.skynet-tasks/.gitignore` 内容 `*`），完整上下文快照以保空数组 `cjson`（`decode_array_with_array_mt(true)`）存放在容器不可见的宿主机目录 `<workspace_root>/<hex(user_id)>/session-contexts/<sid>/<tid>-t<turn>.json`（每步所有工具结果写完后通过 `on_step_complete` 原子落盘轻快照并在首次落盘成功时发布 `task_event(resumable = true)`；取消、报错或 Pod 重启后可经 `message_subagent` 零改动前序前缀直接断点续跑以保留 Prompt Cache；上下文上限 `4 MiB`，轮末落盘前超限先自动执行 `Compaction` 压缩再存，仅压缩后仍超限时标 `resumable = false`），天然支持跨轮/跨重启追问与回退/分叉隔离；删会话在删数据库记录前经 `pcall` 用 `O_NOFOLLOW` 的 `list_dir_in_root`/`remove_in_root` 清理任务文件（失败仅记日志不锁死账号）。`exec_command` 保持独占、权限审查与首写检查点，通过单可选参数 `wait_ms`（`0`=立即转后台，`1–60000`=先同步等、超时原子将进程从主 `Run` 移交至独立子 `Run` 并冻结原工具卡片；未传 `timeout_ms` 默认 5 分钟、后台上限 30 分钟）由容器内 `task.lua` 以 `O_NOFOLLOW` 边跑边写 2 MiB 日志至 `.skynet-tasks/<sid>/<tid>.log`（`wait_ms` 内同步退出自动清理临时日志）。

**四类任务统一两层监控与误报无害机制（`agent.monitor`）**：统一覆盖主 Agent（`main`，默认 `600s` 长周期，不做暂停状态机，快照如实透传当前阶段及等待 `wait_tasks`/`ask_user` 状态）、只读子智能体（`subagent`，静默 `90s` / 周期 `180s`）、后台命令（`command`，静默 `60s` / 周期 `180s`）与前台长耗时工具（`tool`：`exec_command`/`browser`，静默 `60s` / 周期 `120s`）。第 1 层由免费时间/进度/截断/连错触发器驱动（正常短任务零模型调用），触发后将有界紧凑快照（固定尾部输出、时间戳与去噪签名）交给应用级无状态监控壳（独立 `monitor_run`、使用管理员独立配置的 `monitor_model_id` 与 `monitor_reasoning_effort`——空思考深度显式传 `false` 彻底关闭思考、经 `.llm_limiter` `normal` 队列、`no_retry`、`15s` 硬超时、fail-open 且单对象同时至多 1 个在途巡检），按结构化 JSON 返回 `continue`（静默更新 200 字节备忘）或 `intervene`（投递非约束性建议）。监控严格贯彻误报无害：绝不强杀进程/子任务/主轮次、绝不改终态、绝不打断 `ask_user`；所有发往主模型的告警均带 `source = "task_event"`、200 字节上限与「可能存在误报，由主 Agent 自行核实决策」声明（后台任务唤醒主 Agent、`main` 步间注入温和自检提示、`tool` 仅推中性瞬态 `status_notice` 并在恢复输出或退出时自动清零），辅以指数退避、单对象最多 `3` 次告警硬上限、终态自动丢弃过期告警与主轮次结束未消费提示不落库；每个监控实例通过 Lua 5.5 `<close>` 句柄、`Run:cancel()` 级联清理与 `Scheduler:await_all_stopped()` 等待在途监控协程排空实现三重防漏销毁。`deploy_test_app`（支持 `reset` 清库重置与 `as_admin` 视角）、`get_test_logs`、`ai_review_release`（免权限审查，由服务端从测试槽不可变 `@sha256` 镜像抽码并在独立无状态上下文执行 `R1`–`R7` 辅助审查并持久化报告）与 `submit_release`（支持面向审批管理员的可选 `exception_note`）面向独立业务应用交付闭环：先经 App Center 鉴权签发一次性 `build_ticket`、再将 `skynet-app pack` 产物上传至独立 `App Builder` 完成校验与 `crane append` 叠层推镜、由构建器直报 `@sha256` 摘要并拉起独立测试槽（`app-test-<hash>`）、返回测试子域链接供 `browser` 端到端验收，验收并完成 `ai_review_release` 后将不可变测试槽镜像晋升为正式发布待审申请。`exec_command` 以非交互方式在隔离工作区容器中运行 bash（超时结束前台进程组并返回已有输出），`apply_patch` 在容器内直接处理文本补丁，`browser` 在服务端隔离浏览器容器中通过 Playwright 操作和验收网页；写与执行类工具继续独占串行执行，若任一独占步骤失败或被拒绝，则跳过同轮剩余工具调用并将结果交回模型决策。

每轮首次执行 `apply_patch`、`exec_command` 或 `browser` 工具时，在无副作用准备及权限审查通过之后、`runtime:execute` 之前，Agent 主进程经 `process_launcher` + Landlock `git-sandbox`（仅只读放行系统路径与 `/dev/urandom`，仅读写放行 `/dev/null`、当前项目目录与对应影子库目录，全禁网络并设 `PR_SET_NO_NEW_PRIVS`）在项目目录外 `<workspace_root>/<hex(user_id)>/checkpoints/<storage_key>.git`（工作区沙盒不可访问）基于一次性临时索引拍摄影子 Git 快照（建点进入 `repo_lock` 时自动清理强杀残留的 `index.lock`/`HEAD.lock`/`packed-refs.lock`、`refs/checkpoints/*.lock` 与 `tmp/` 残留），写入持久引用 `refs/checkpoints/<checkpoint_id>`（防 `git gc` 回收，首次以全零旧值原子锚定 `baseline` 且写失败仅记日志不阻塞本轮、缺失时优先取最早现存 `cp-*` 补建，淘汰旧检查点时保护本次刚建引用，保留最近 50 个检查点）并确认落盘 `checkpoint` 历史事件后关联至该轮用户消息 `ChatMessage.checkpoint_id`；建点或落盘失败、30 秒超时或期间取消时拒绝进入写盘执行（项目/Git/超时失败按独占工具失败补齐结果并跳过同批后续调用，落盘未确认则置会话 `storage_failed` 不可写并中止本轮）。快照扫描清单上限 16 MiB 并通过递归 glob pathspec 硬排除 `.git`、`node_modules`、`.skynet-attachments`、`.skynet-tasks`（优先级高于 `.gitignore` 取反规则，末步仅查硬排除目录断言为空），同时跳过 `.gitignore` 忽略项、超过 `10 MiB` 的大文件、嵌套子 `.git` 仓库、无读权限文件/目录（经 `posix.unistd.access` 检查）及 FIFO 等特殊文件类型；`deploy_test_app` 的临时打包归档写入 `.skynet-tasks/` 避免残留进快照。只读改动汇总与单文件差异经用户锁外的流式 HTTP 接口 `GET /files/changes`（含完整 `restored_count`/`deleted_count`、`tree_id` 与合并后的 `skipped_paths` 未还原清单）与 `GET /files/change-diff`（必传 40 位小写 hex `tree_id`，重命名文件可选 `old_path`，严格按 `400` 参数/格式校验 → `404` 项目或基线不存在 → `409` 本项目影子库中 `tree_id^{tree}` 已回收顺序判定，响应补齐 `base_checkpoint_id` 与 `tree_id`；单文件差异直接复用既有树对象并强制全局 `--literal-pathspecs` + `-M` + `--`，不重扫工作区、不写索引、不建查看引用，支持多设备/多窗口独立查看）返回；预览与一键回滚（`AgentWorkspaceRollbackReq`）共用三步建树与 `16 MiB` 改动统计上限：影子库 `info/attributes` 禁用换行与属性转换保护 CRLF，基于唯一一次性索引先 `read-tree <目标>` 并经 `checkout-index` 批量导出转写目标树各级 `.gitignore`（目录名转义与去 BOM，普通文件读取失败直接中止），对目标已有但须跳过的超 `10 MiB` 大文件、嵌套子仓库、不可读文件/目录及 FIFO 等特殊文件按每批 200 分批标记 `--assume-unchanged` 并归入 `skipped_paths`，对未跟踪项先按当前规则筛选，再经独立 `--exclude-from` 过滤目标规则（避免工作区 `!` 取反规则覆盖目标子目录忽略规则）并逐路径排除嵌套仓库与受限项；先通过预期树校验与非空改动检查再写入 `bak-*` 备份引用，对齐 `HEAD` 后在同一一次性索引下执行非强制 `checkout --no-overwrite-ignore --detach` 并做写后树与 `diff-files` 校验，部分失败写入部分回滚环境说明并返回 `chat_session` 与 `backup_checkpoint_id`，回滚事件落库未确认如实返回只读快照与 `backup_checkpoint_id`（前端自动发轻量 `AgentSessionHistoryReq(before=0)` 触发重载恢复）；删除项目时在用户锁内经 `GitCheckpoint.remove_repo` 持 `repo_lock` 同步清理对应影子仓库，防止并发复活僵尸目录。
`common/native/agent_runtime/` 是服务端与 macOS 宿主共用的 C 核心，统一补丁、文件访问与进程监督。
平台层的两个 Lua 绑定位于 `server/platform_sdk/native/`，将文件和进程操作接入 Skynet。
`process_launcher` 由 `server/platform_sdk` 构建并监督进程组，在控制连接关闭时终止子进程。C 变更需重新构建和重启。

首条 `AgentChatReq` 通过 `cloud_project` 和 `project_id` 绑定已创建的云端项目及其代次。服务端校验身份并锁定会话项目，续聊和重试只需会话 ID。
`AgentCloudProjectCreateReq` 按账号创建命名项目，重复请求复用目录。项目名通过响应和 `AgentCloudProjectCreatedNtf` 返回，重连通过快照同步。项目文件可跨会话使用，历史、任务和进程按会话隔离。项目规则从当前项目目录读取。

部署中，无特权的 Agent 通过 `skynet.socket.open` 直连平台 `Sandbox Manager`（`<project>-core` Service TCP `:18091`，集群端口 `:18092`），首包鉴权为 `len:u32 + JSON`（校验 `app_id`、应用随机令牌、已批准模板、租约键、通道名、`maxConcurrent` 与按挂载名映射的受限 `mount_subpaths` `[a-z0-9/_-]`），支持 `op = "exec"`（租约就绪后先回发 `KIND_META = 5` 实例坐标 `(lease_hash, pod_name, pod_uid)` 再接收 `KIND_STDIN` 执行载荷的两步屏障）、`op = "release"` 与精确实例 `op = "release_confirm"`（绑定 `(pod_name, pod_uid)` 防止延迟清理误删同租约新 Pod，通过带标签范围筛选的 `pods` 列表查询严格核实目标 UID 彻底消失且禁止 `--force` 强删，共享实例销毁时向同实例其余活跃执行发出 `sandbox_instance_destroyed` 帧），随后通过自有帧 `kind:u8 | len:u32 | data`（`1=stdout`、`2=stderr`、`3=exit`、`4=stdin`、`5=meta`、`6=error`）收发双向流式数据。`Sandbox Manager` 启动时自动清扫孤儿沙盒 Pod，租约池以集群状态为准（新租约满容量先于 K8s 查询快速返回 `sandbox_capacity_full`，按租约锁引用计数、复用前核对当前应用 Pod `owner.uid` 与 `mount_subpaths` 冲突、三态查询 `alive`/`dead`/`unknown`、按租约标签删除失败留表 `doomed` 重试，并通过 `<close>` 守卫保证执行计数归零），在 `<project>-apps` 创建或复用同生共死沙盒 Pod（`sb-<app-hash>-<lease8>-<rand6>`，`restartPolicy: Never`，同 Pod 内 `runner` 与 `browser` 共享回环网络命名空间，镜像须以 `tini` 作 1 号进程回收孤儿进程，单 Pod 进程数由 kubelet `pod-max-pids` 约束，所有出网 Pod 均受统一 `isBlockedIp` `NetworkPolicy` 阻断私网与 `169.254.0.0/16` 元数据地址），每个沙盒 Pod 通过 `metadata.ownerReferences` 登记到当前运行的应用 Pod（`kind: Pod`、`name` 以 `app-<app-hash>-` 开头、`controller: false`、`blockOwnerDeletion: false`）并写入 `skynet.io/owner-uid` 标签。`<project>-apps` 命名空间叠加 `pod-security.kubernetes.io/enforce: baseline` 与按项目前缀区分的集群级 `ValidatingAdmissionPolicy`，强制约束 `sandbox-manager` ServiceAccount：仅允许创建带 `skynet.io/role=sandbox`、名以 `sb-<app-hash>-` 开头且 `ownerReferences` 唯一指向 `app-<app-hash>-` Pod 的沙盒 Pod、卷白名单仅允许 `emptyDir` 与精确匹配 `vol-<app-hash>` 的 PVC、强制 `@sha256` 镜像与非 root `65532:65532` 只读根文件系统及 `drop ALL`，且禁止对非 `sb-` 应用主 Pod 发起 `pods/exec`。沙盒容器统一注入 `SKYNET_SANDBOX_TCP_PORTS`（来自已批准模板的 `egressPorts`），工作区 `runner` 与外部引擎模板按 `mountAppVolumes` 挂载同一应用 PVC `vol-<app-hash>` 的对应授权子路径（`/workspace` 按模板区分读写或 `readOnly: true`、`/cli-state` 仅挂当前内核子目录、Codex 的 `/proj-state` 独立挂载至 `<user>/project-cli-state/<storage_key>/codex`），工具准备、规则读取、二进制写入与补丁均在 `task.lua` 进程内直接完成并在写出响应后立即刷新退出 0（不空等 `stdin`）；外部 CLI 经 `kernel_exec.lua` 使用绝对二进制路径通过 `agent_process.spawn(..., with_stdin = true)` 双向桥接，仅在 `child:poll()` 返回且子进程标准流管道彻底 EOF 后输出带匹配 `exec_nonce` 的 `skynet_exec_terminated` 结束帧并退出 0；Shell 命令经 `process_launcher` 与 `workspace-sandbox`（Landlock ABI ≥ 6 执行 `SKYNET_SANDBOX_TCP_PORTS` 出站端口白名单与信号/抽象 Unix socket 作用域隔离）执行。客户端取消时外部内核优先走协议级优雅取消（如 `turn/interrupt` / `session/cancel`），超时再由 `Sandbox Manager` 关闭 `kubectl exec -i` 的 `stdin` 并按精确实例确认销毁。

`browser` 伴随容器与 `runner` 同 Pod 同生共死并共享回环网络命名空间，可直接访问 `runner` 内 `setsid nohup` 启动的本地预览服务，不挂载 `/workspace`，且因 `daemon.mjs` 懒启动 Chromium，空载内存开销极低。容器内直接将 `daemon.sock` 置于 `/tmp` 临时文件系统，由一请求一进程的 `bridge.mjs` 经 `kubectl exec -i` 桥接：写完响应立即退出，客户端取消触发 `stdin EOF` 时立即断连 `daemon.sock`，由 `daemon.mjs` 自行重置该聊天会话的 `BrowserContext`。浏览器守护进程支持跨 `srcdoc` `iframe` 生成会话内单调递增的 `@eN` 交互元素引用、采集控制台与页面错误，并通过内置代理读取 `SKYNET_SANDBOX_TCP_PORTS`、`isBlockedIp` 与单源解析注入的 `SKYNET_BROWSER_PLATFORM_WEB_TARGET`（来自模板 `internalTargets: ["platform_web"]`）：严格仅转发 `skynet-test-<12-hex>-<port>.localhost` 测试子域到集群 `web-client`，阻断本机主站 `localhost` / `127.0.0.1`、公网域名、已移除的旧主站 `skynet-<port>.localhost`、所有私网 IP 与非白名单端口；整个沙盒 Pod 通过 `ownerReferences` 挂在当前应用 Pod 名下，共享统一 `idleTimeoutSeconds`（默认 300 秒）空闲回收，任一容器退出时整 Pod 销毁重建，删除项目走 `op=release`，停用、发版或下架导致应用 Pod 消失时由 K8s 垃圾回收自动清空全部沙盒 Pod。

工具执行集成测试在 Linux 开发镜像内通过 TCP 自有帧假 `Sandbox Manager` 与 Landlock `workspace-sandbox` 验证白名单、令牌校验、超时取消、`setsid` 后台进程与 `apply_patch`；容器验收脚本经真实 `Sandbox Manager` 核对同生共死沙盒组、防越权拒绝、`bridge.mjs` 取消重置与空闲回收。
文件写入使用目录句柄逐级检查、拒绝符号链接并原子替换单个文件；多文件操作失败时报告已完成的部分。

`ChatMessage.tool_calls` 保存工具记录，`AgentToolUpdatedNtf` 更新单条记录并推进会话 revision；`ChatMessage.tasks` 保存协作任务展示卡片（纳入 `fit_message` 192 KiB 硬字节预算裁剪），`AgentTaskUpdatedNtf` 增量推送单任务状态与 `waiting_summary` 并推进会话 revision。
Web 与原生核心均检查版本连续性，出现缺口重新获取当前会话基线，重复或迟到通知不覆盖新状态。

## 会话模型与思考流

模型清单、默认模型、权限判断模型、子智能体模型、任务监控模型（`monitor_model_id`）及任务监控思考深度（`monitor_reasoning_effort`，默认留空关闭不思考）、全局并发上限（默认 `10`）和服务凭据由 Agent 管理员配置，保存在 Agent 专属库的 `app_settings` 集合中。节点启动时在 `.database` 就绪后、对外接流量前拉起节点单例叫号机 `.llm_limiter`（启动读库失败即退出 fail-closed，之后仅听管理员保存配置的 `set_limit` 通知；`Base:stream` 与外部内核驱动在单次执行前经不限时 `skynet.call` 领号、获号后起算超时并用 `<close>` 幂等还号，退避等待期自动释放槽位，主对话/权限/压缩/审查走 `high` 队列，优先于 `subagent`、`monitor` 与 `workflow` 的 `normal` 队列出队）。Agent 经 `agent/kernel/{registry,native,external_base,event_mapper,agy,codex}.lua` 统一抽象 `native`、`agy`（`agy acp` 常规对话 + `agy -p --output-format stream-json --json-schema` 结构化输出）与 `codex`（`codex app-server` 长驻协议，按 `account/read` 预检、单轮 `ephemeral` 与严格仅取 `phase == "final_answer"` 解析 `outputSchema`）三套内核及能力矩阵；`cli_auth.lua` 持久化外部引擎授权状态、模型清单与 Codex 单并发预写锁 `codex.active_exec`（通过数据库条件 `$unset` `clear_field_if` 按 `exec_id` 精确清零，重启残留 `running`/`unconfirmed` 阻断全部 Codex 入口直至精确实例 `release_confirm` 确认销毁，全链路开启 `suppress_raw_stderr_log` 严禁凭据与原始 stderr 入日志）。外部内核并发工具以独立 `external_tool_start` / `external_tool_result` 实时落库，并在终态 `response`、`finish`、新 `ask`、历史末尾四类边界与分叉扫描中独立结算而不破坏 `native` 语义；外部写轮次前同步拍摄 `git-sandbox` 检查点。Agent 快照只包含公开模型描述与三内核授权摘要。`AgentSessionModelSetReq/Res` 按会话设置模型，
`ChatSession` 包装同时返回当前模型、权限模型与子智能体模型 ID。切换不取消正在进行的模型请求，后续请求获取最新配置快照。
`agent.llm.base` 统一管理模型配置、客户端生命周期、三类按花钱风险分级的自动退避重试、回调派发与用量日志；
`server/agent/src/service/agent/llm/openai/client.lua` 经 `transport.lua` 与 `sse.lua` 访问 Responses API（`POST <base_url>/responses`）：HTTPS 连接由 `server/agent/native/agent_tls.c`（`luaclib/agent_tls.so`）基于 OpenSSL 启用 `SSL_VERIFY_PEER` 与系统根证书校验（区分 `[TLS_CERT_ERROR]` 证书校验失败与握手期断网），并按目标主机自动执行 DNS 主机名（含 SNI）或 IP SAN 严格比对；流式边读边解析且每次请求同时持有总截止时间、SSE 200 流空闲看门狗（`agent.llm.stream_idle_timeout_ms`，默认 `90000` 毫秒，收到任意非空字节即续期，超期关闭流返回 `llm_stream_idle_timeout`）与取消句柄。
主对话、权限判断、上下文压缩与 AI 复核共用 `agent.llm.retry` 分级规则（未列出错误默认 fail-closed 不重试）：配置错误、证书校验失败、`400`/`401`/`403`/`404`/`422`、`insufficient_quota` 等欠费错误与 `context_length_exceeded` 立即失败不重试；已吐出流式增量后断线、SSE 空闲超时（`llm_stream_idle_timeout`）或发包后超过 `paid_failure_threshold_ms`（默认 30 秒）的失败（含超时与慢 504）至多自动重试 `paid_max_retries` 次（默认 1 次），且已吐字场景先经快照撤回界面上尚未落库的半截思考与正文；DNS 失败、建连失败、TLS 握手断网、HTTP `408`/`429`、`usage_limit_reached`（滚动额度限流）与 30 秒内返回的 `500`/`502`/`503`/`504` 按阶梯指数退避（默认 `1s..60s` + ±25% 抖动，遵循 `Retry-After` 上限 15 分钟）持续重试直至恢复或用户点停止（无取消入口的后台请求及任务监控显式关闭重试）。等待期间通过 `SessionState.status_notice` 推送瞬态重试状态，用户点停止或关服立即唤醒睡眠退出；每次重试前重新加载最新供应商配置并按新模型重新计算思考深度等请求参数，使等待期间切换模型或管理员修复配置立即生效。
主模型与权限模型各持有独立客户端实例，单次 HTTP 请求的取消状态由 `Base.Request` 管理，类表从模块导出以支持原位热修。`agent.Run` 管理整轮任务与结构化错误码日志。

服务端按 run ID 记录失败阶段和结构化错误码。在 Agent 日志中查找 `run=<任务 ID>`，
`stage=load_project` 表示读取项目规则，`stage=request_model` 表示请求模型，
`save_` 开头的阶段表示写入会话记录。原因保留结构化错误码和已校验的供应商错误码，
省略原始响应、对话正文和项目路径。重试使用新的 run ID。

助手消息按首次出现的顺序展示主模型的思考、正文片段、工具、协作任务组（`ChatMessage.tasks`）、上下文压缩分隔标记（`ChatMessage.compactions`）与已注入中途插话（`ChatMessage.steers`）。位置在消息内递增，
同一次模型响应发起的工具共享一个位置并折叠成组。工具状态更新沿用原位置。
`AgentReasoningDeltaNtf.block.text` 为新增文本，
终态通知可携带空文本；客户端按块身份追加，沿用会话 revision 去重和缺口恢复。
实时通知、会话快照和历史分页使用相同的位置。取消和失败保留已收到的思考和正文，
重试追加新的块并保留原尝试。
主模型原始输出用于上下文续接。工具记录通过 `AgentToolUpdatedNtf` 提供检查权限、执行和终态，
并在 `permission_allowed` 保存最终是否允许、在 `permission_reason` 保存判定理由；判定期间任务停止时两者都不记录。展开工具后，「权限判定」先显示已允许或已拒绝，再显示理由；权限拒绝的工具沿用失败状态，「失败原因」显示权限拒绝。

公共提示和工具定义保持稳定，会话环境位于公共前缀之后，历史与工具结果只追加。
模型支持可选配置 `context_window`（未配或为 `0` 时采用服务端默认窗口）。当会话上下文估算达到触发阈值或主请求撞上 `context_length_exceeded` 时，服务端在轮开始（追加新问题前）或轮中（工具结果写完后）自动执行缓存友好型上下文压缩：复用冻结前缀、上一次主请求的输入历史与原有 `tools` 发起摘要请求，原样保留最后一步与近期真实用户原话，用防注入交接外壳（`source = "compaction"`）注入摘要，先写 `compaction` 历史记录再替换内存上下文并重置 `run.context_count`。单轮连续压缩受次数上限保护，压缩中途取消会移除未落盘的进行中标记，已落盘的压缩结果不随后续失败回滚且在重启后逐字节还原。
应用、项目规则、压缩摘要和直接用户输入的来源保存在内部历史中，发送供应商请求前去除内部来源字段。
直连客户端使用 `cjson` 编码一次请求体并直接流式解析 SSE 响应；模型用量按主模型、权限判断、上下文压缩、自动标题、AI 审查、子智能体（`subagent`）、任务监控（`monitor`）与工作台编排（`workflow`）全 8 类用途统一在 `Base:stream` 经 `usage.lua` 单次无重发 `$inc` 写入专属库 `usage_daily`（同时 `$set username`，超时失败仅记日志不阻断对话、防重复计数），并将子智能体与任务监控消耗一并汇总进所属主轮次 `ChatMessage.usage`，命中以供应商实际返回的 cached tokens 为准。`AgentUsageSummaryReq` 在用户串行锁外直接查询 `.database` 聚合返回，`scope = "all"` 按 fail-closed 严格校验管理员权限。

## 项目资料与删除

Agent 按登录账号保存云端项目的显示名称与置顶状态。侧栏管理请求按项目标识定位，云端项目删除后同名重建会得到新标识。同账号设备收到变更通知后获取最新快照。

删除前校验确认时的会话数及任务状态，再记录删除意图、调用 `Runtime.release_all` 释放全部工作区及外部引擎沙盒模板、清理所属历史、影子 Git 仓库、项目目录及 `<user>/project-cli-state/<storage_key>` 独立 CLI 状态目录，并发布变更。服务重启可继续未完成的清理。
