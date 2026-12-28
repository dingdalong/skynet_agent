# 配置说明

服务端配置按项目拆分在 `server/<项目>/etc/cfg/`，通用配置加载器位于 `server/skynet_base/src/lualib/config/loader.lua`，平台统一强制入口位于 `server/platform_sdk/src/lualib/platform/config.lua`。客户端在宿主登录页填写网关地址、用户名和密码。首次启动时可注册首个超级管理员。
本文说明配置方式、可用值与生效条件；首次启动见[项目首页](../README.md#快速开始)。

## 部署配置（deploy/k8s）

Kubernetes 部署清单位于 `deploy/k8s/`（`base`、`components/{builtin-mongodb,builtin-gitea,local-entry}` 与 `overlays/{local,external-local}`），支持两种本地部署模式：

- `DEPLOY_MODE=local`（默认）：启动全套内置依赖（内置 MongoDB 8.0 StatefulSet + 内置 Gitea 28.5 rootless 含私有 OCI 镜像仓 + `local-entry` 回环转发）。
- `DEPLOY_MODE=external-local`：零内置 MongoDB/Gitea 容器与 PVC，对接外部 MongoDB（第一层暂不支持强制 TLS / `mongodb+srv://`）与外部 HTTPS Gitea（严格校验证书），要求外部依赖提供稳定 IPv4 地址或 CIDR（单 IP 自动转 `/32`）。

推荐使用宿主机本地向导 `./server/setup-ui.sh` 选择模式、实测外部 MongoDB 权限与外部 Gitea/OCI 连通性、原子更新 gitignored 部署配置文件（`DEPLOY_ENV_FILE`，默认 `server/.deploy.env`）与 K8s Secret 并执行 `./server/start.sh`。`./server/start.sh`、`./server/control.sh`、`./server/setup-ui.sh` 与安装向导共用 `server/deploy/deploy-env.sh`、`server/deploy/deploy-target.sh` 与 `server/deploy/project-name.sh` 解析配置并核验目标归属：

- **唯一配置解析与身份绑定**：显式环境变量 > 启用的部署文件 > 默认值；部署文件按白名单纯数据解析（禁用任意 shell 执行、拒绝未知键、协调变量与破坏记录边界的控制字符，格式错误或重复键立即报错）。向导首次确认后会把规范项目名（`APP_PROJECT`）、双命名空间（`CORE_NAMESPACE`/`APPS_NAMESPACE`）、已解析上下文（`KUBE_CONTEXT`）与集群 UID（`DEPLOY_CLUSTER_UID`，文件专属绑定项，禁止环境变量覆盖）持久化至 `DEPLOY_ENV_FILE`；已有文件绑定的身份与当前环境或集群不一致时拒绝操作，自定义项目必须使用独立的 `DEPLOY_ENV_FILE`，禁止覆盖日常默认 `server/.deploy.env`。新终端仅指定同一 `DEPLOY_ENV_FILE` 即可按原身份执行重启、查询与停服。
- **目标归属与非破坏性预检**：取得项目锁后先核查上下文、集群名、API 地址与 `kube-system` UID，再核查双命名空间归属标签（`CORE_NAMESPACE != APPS_NAMESPACE`，应用命名空间须保留 `pod-security.kubernetes.io/enforce: baseline`）以及项目的两组集群级 `ValidatingAdmissionPolicy` 与绑定（防止同名项目跨命名空间覆盖策略）。正式命名空间仅在确认不存在时按 `deploy/k8s/base/namespaces.yaml` 执行 `create`，绝不 `apply` 覆盖或接管突发同名空间；首次外部安装尚无核心命名空间时，MongoDB 权限探测改用随机临时命名空间并在结束后按 UID 校验清理。
- **分步引导与提交复核**：向导按模式分步展示（内置模式 3 步：`选择方式 → 确认安装 → 正在安装`；外部模式 5 步：`选择方式 → 数据库 → 代码和镜像仓 → 确认安装 → 正在安装`）。确认页自动复用本次首屏与外部实测的内存结果纯计算预览，不重复创建探测 Pod，且仅允许针对已核对的目标身份与差异提交；正式提交时同步占用互斥状态，按服务端实时集群状态复核目标身份、旧库与外部权限、迁移条件与镜像仓锁定，并汇总脱敏后的临时资源清理告警，不信任客户端自报的探测结果。数据库业务应用存在性判定由数据库直接计数，不向向导或浏览器传输全量应用 ID 列表。
- **维护确认、跨进程互斥与同端口交接**：`./server/setup-ui.sh` 与 `./server/start.sh` 共用 `server/deploy/deploy-lock.sh` 按规范项目名在宿主机建立原子目录互斥锁（冲突时列出持有者与核查步骤、绝不自动抢锁；向导子进程校验令牌复用父锁）。向导已移除旧 `SETUP_UI_PORT`，直接监听 `127.0.0.1:<WEB_CLIENT_PORT>`（自定义示例：`WEB_CLIENT_PORT=19088 ./server/setup-ui.sh`），终端以 URL 片段传递一次性随机启动凭据（首页不嵌凭据，所有 `/api/*` 严格校验精确 `127.0.0.1:<端口>` Host、Origin 与启动凭据，拒绝任意代理转发头）。重配前先在终端完成只读预检，若目标项目 `local-entry` 正在运行须经交互终端明确确认后才暂停入口并预先打印手动恢复命令；正式写入前取消（页面「取消安装并恢复入口」或终端 Ctrl+C）会校验原 `local-entry` 身份后恢复原副本数，写入后失败则明确报告阶段、不假装回滚也不盲目恢复旧入口。部署通过父子专用管道（fd 3 / fd 4）协调唯一一次 `start.sh`（先构建渲染 → 写入前最终复核并保存，通过写入许可传递核心命名空间 UID、Secret 版本与切出标记 → 应用核心清单 → 释放向导监听并保留进度流 → 应用并就绪 `local-entry`），随后按真实协议核对正式首页、`/host-version.json` 版本与 `POST /auth/status`，检测 `[::1]` 冲突，无待处理告警时自动 `location.replace` 进入 `http://localhost:<端口>/`；仅认证状态为 `setup_required` 时在终端打印带实际上下文与核心命名空间的取 key 命令，已初始化不重复提示。
- **双依赖联合核实与切换保护**：向导先查现场（对照 `app-center` 的 `DEPLOY_MODE`、两份活动 Secret、两份内置备份、两套工作负载、双 PVC 及数据库内部一致性；孤立 Gitea 卷、孤立备份、半写 Secret 或已有应用/账号缺初始化标记等矛盾状态一律阻断，绝不按首次安装补密码），再查应用和仓库（已有未下架业务应用或旧库不可达时，原 Gitea OCI 镜像仓完整逻辑地址与专属组织名必须已知且保持不变），最后按场景校验：
  - 首次内置（确认无任何历史痕迹）或原本内置依赖未变（如单纯改端口）直接放行，保留活动凭据、不套用历史备份；
  - 由内置切往外部时，先核实双卷 `Bound` 与挂载关系，将原项目名、PVC 名与 PVC UID 写入两份 `*-builtin-backup` Secret 注解并二次核实落盘，随后按对象 UID 与资源版本有条件替换活动 Secret（保留无关元数据、清除过期字段且备份标记不混入活动配置），仅在此次切出时停用旧内置工作负载并保留原卷；外部模式普通重配不覆盖内置备份也不清理临时恢复的内置服务；
  - 纯外部转首次内置仅在实测源端未初始化、无账号及业务应用、无保留内置卷与备份时放行；外部切回保留的内置服务时，须核对双卷 UID、双备份注解、双工作负载挂载与双 Service 实际后端，并在选择页经一次「验证并继续」依次调用 `/api/test-mongo` 与 `/api/test-gitea` 的内置只读分支（内置 Gitea 经已核实 `gitea-0` Pod 内部回环 `curl -K -` 通过 stdin 传参，零明文命令参数、不开放新端口也不放宽网络策略）；内部只读验证结果不可抵扣外部权限实测。离线、缺备份、缺原卷身份证据、同名卷重建或认证失败均在写入前阻断，离线恢复步骤见[开发指南](DEVELOPMENT.md#内置双卷离线恢复与半写入排查)。
- **端口、构建项与只读规则**：`GATEWAY_PORT`（默认 `18787`）、`WEB_CLIENT_PORT`（默认 `18788`）与 `GITEA_REGISTRY_ENTRY_PORT`（默认 `18790`）在两种模式下均须为 1–65535 的合法十进制端口且互不相同，仅在省略时取默认值（显式空串或非法值立即报错并指出来源）；旧端口以集群真实 `local-entry` 与 `local-entry-nginx` ConfigMap 为准（停服状态同样保留，缺失或矛盾即阻断，无旧入口不编造旧值）；清单渲染按资源与字段一次性精确映射，Gateway 宿主机入口端口可变而集群内部仍固定 18787。向导中 Web 入口端口固定只读，显式环境变量固定的项（含 `DEPLOY_MODE`、端口、`SKIP_BUILD`、`MONGO_EGRESS_CIDRS`、`GITEA_EGRESS_CIDRS` 等）只读拒绝页面改写；向导子进程以 `IGNORE_DEPLOY_ENV=1` 显式接收全部已确认的部署与构建参数（含 `OFFLINE`、`BUILD_PROXY`、`BASE_IMAGE_*`、`ENV_IMAGE_*`、`REGISTRY` 与外网项），代理等敏感值仅传构建子进程、不回显也不写入文件。向导持久化仅更新受管非机密项与身份绑定项，按模式清理失效专属项，保留文件中已有的合法未托管非机密配置。若设置 `IGNORE_DEPLOY_ENV=1`，部署文件不参与取值也不被覆盖（直接启动与管理命令仍可忽略已有文件，向导在维护前提示改用独立 `DEPLOY_ENV_FILE` 或取消忽略）。

直接运行 `./server/start.sh`（不经向导）仅处理两类安全场景：① 明确无旧 Secret、备份、数据卷与已有核心工作负载的全新内置安装（`local`）；② 与当前集群 `app-center` 的 `DEPLOY_MODE`、两份活动 Secret 及三个核心服务（`app-center`、`app-builder`、`gateway`）的 `skynet.io/infra-secret-rv` 注解完全一致的日常重启或普通端口调整（不要求数据库在线）。首次外部安装、切换依赖模式、存在半写入 Secret、残留内置 PVC 缺少对应 Secret 或 `infra-secret-rv` 不一致时，直接启动会在首次变更前中止并提示通过 `./server/setup-ui.sh` 核验；外部模式普通重启不会清理管理员临时恢复的内置工作负载，仅在向导明确确认内置切外部时才停清旧内置工作负载并保留旧 PVC。以下部署变量可通过同名环境变量或部署文件覆盖（`DEPLOY_CLUSTER_UID` 除外，仅允许由部署文件记录）。

| 变量 | 用途与可用值 |
| --- | --- |
| `DEPLOY_MODE` | 本地部署模式：`local`（默认，全套内置）或 `external-local`（外部 MongoDB 与外部 Gitea） |
| `APP_PROJECT` | K8s 部署项目前缀，默认 `skynet-agent`（对应 `<project>-core` 与 `<project>-apps` 双 Namespace）；`skynet-test-` 前缀留给测试 |
| `CORE_NAMESPACE` / `APPS_NAMESPACE` | 可选覆写核心与应用双 Namespace 名，默认分别为 `<project>-core`、`<project>-apps` |
| `REGISTRY` / `LOCAL_REGISTRY_PUSH` | 集群内拉取平台基础镜像使用的仓库地址（默认 `registry.skynet-registry.svc:15000`）与宿主机推送地址（默认 `127.0.0.1:15000`） |
| `BUILD_PROXY` | 可选 Docker 镜像构建代理（[deploy/docker-build.sh](../deploy/docker-build.sh)）：默认 `auto`（优先读 `HTTP_PROXY`/`HTTPS_PROXY`，macOS 下自动读取已启用的系统代理并映射为 `host.docker.internal`），设为 `off` 禁用或填写显式代理 URL；本地私仓自动加入 `NO_PROXY` |
| `BASE_IMAGE_MODE` / `ENV_IMAGE_MODE` | 第 1 层底座与第 2 层领域环境镜像策略：默认 `auto`（优先本机按版本复用，缺失时有仓拉取、无仓本地编一次），可选 `local`、`pull`、`prebuilt` |
| `BASE_IMAGE_REGISTRY` / `ENV_IMAGE_REGISTRY` | 可选预制环境镜像仓库前缀（默认留空仅走本机复用；接入内网私仓或远程仓时填写前缀） |
| `OFFLINE` / `EXPORT_PLATFORM` | `OFFLINE=1` 启用纯离线构建与测试（强制 `prebuilt` + 关闭代理 + `--network=none`）；`EXPORT_PLATFORM` 可指定 `make -C server export-env` 导出的目标架构（如 `linux/amd64`） |
| `GATEWAY_PORT` | 本地 `local-entry` 转发到 Gateway 的主机回环端口，默认 18787 |
| `WEB_CLIENT_PORT` | 本地 `local-entry` 与 `web-client` 对外 Web 页面及同源 `/agent` 代理端口，默认 18788 |
| `GITEA_REGISTRY_ENTRY_PORT` | `local-entry` 转发到内置 Gitea OCI 镜像仓的回环端口（默认 18790，两种模式均校验、保留并渲染），配合 k3s `/etc/rancher/k3s/registries.yaml` 供节点拉取业务子应用镜像 |
| `PUBLIC_ORIGIN` | 可选外网单一 HTTPS 访问来源（如 `https://skynet.example.com` 或 `https://skynet.example.com:8443`，默认留空即纯本机模式；域名自动规范小写并去掉 `:443`，拒绝 `http://`、路径、通配符与回环地址）；`./server/setup-ui.sh` 重跑时自动无损保留 |
| `REAL_IP_HEADER` | `PUBLIC_ORIGIN` 非空时 `web-client` 还原客户端真实 IP 的请求头：默认 `X-Forwarded-For`，可选 `CF-Connecting-IP`（拒绝 `X-Real-IP` 等其他值）；`./server/setup-ui.sh` 重跑时自动无损保留 |
| `LOCAL_ENTRY_CIDR` | K8s 中 `local-entry` 到达 `web-client` 与 `gateway` 的精确单主机 IPv4 `/32` 来源地址（默认 `10.42.0.1/32`，启动期拒绝宽网段与非 IPv4）；`./server/setup-ui.sh` 重跑时自动无损保留 |
| `MONGO_EGRESS_CIDRS` / `GITEA_EGRESS_CIDRS` | `external-local` 模式必填的外部 MongoDB 与外部 Gitea 稳定 IPv4/CIDR 列表（单 IP 自动转 `/32`），用于放行业务应用/构建器/Agent 主容器出网并将外部 Gitea 网段从沙盒公网白名单 `except` 中排除 |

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
| `GATEWAY_HOST`、`GATEWAY_PORT`、`POD_IP` | Gateway 明文监听地址仅允许回环地址或 K8s downward API 注入的 `POD_IP`（未设置时默认 `127.0.0.1`），端口由进程/清单环境变量 `GATEWAY_PORT` 配置 |
| `APP_CENTER_PORT`、`GATEWAY_CLUSTER_PORT`、`APP_BUILDER_CLUSTER_PORT`、`SANDBOX_MANAGER_PORT`、`SANDBOX_MANAGER_CLUSTER_PORT`、`MONGO_PORT` | 平台核心组件内部集群/服务端口与 MongoDB 端口（App Builder 仅暴露内部集群口 `18096` 供 App Center 单向调用） |
| `APP_VOLUME_ACCESS_MODE`、`APP_STORAGE_CLASS` | App Center 为业务应用创建的私有 PVC 访问模式（默认 `ReadWriteOnce`，多节点共享卷可选 `ReadWriteMany`）与可选 StorageClass 名（通过 K8s 清单/overlay 注入给 `app-center`） |
| `CLUSTER_BIND_HOST`、`APP_CLUSTER_PORT` | 节点 Skynet Cluster 绑定地址（默认 `127.0.0.1`，K8s 下注入 `0.0.0.0`）与应用集群端口（默认随机 `0`，K8s 下注入固定 `18090`） |
| `APP_CENTER_ADDR`、`GATEWAY_CLUSTER_ADDR`、`SANDBOX_MANAGER_CLUSTER_ADDR`、`APP_BUILDER_CLUSTER_ADDR` | 完整 `host:port` 集群地址（K8s 清单中指向 `<service>.<project>-core.svc:<port>` 短域名） |
| `MONGO_CONFIG_DIR`、`GITEA_ADMIN_DIR` | 平台节点统一挂载的只读配置目录：`/mongo-config/`（`skynet-mongo-config`，含 `host`/`port`/`authdb`/`name`/`username`/`password` 及可选 `egress_cidrs`）与 `/gitea-admin/`（`skynet-gitea-admin`，含 `url`/`org`/`registry_host`/`insecure`/`username`/`password`/`token` 及可选 `egress_cidrs`）；外部模式下管理员在「设置 → 基础设施」轮换的外部 Gitea 凭据持久化在 `platform_settings` 中作为运行期唯一凭据真源 |
| `CLUSTER_KEY_FILE` | Gateway、App Center、App Builder 与 Sandbox Manager 共享密钥文件，默认 `/cluster/gateway.key` |
| `APP_PROJECT`、`CORE_NAMESPACE`、`APPS_NAMESPACE` | 平台项目前缀（默认 `skynet-agent`）及核心/应用双 Namespace 名（`<project>-core` / `<project>-apps`） |
| `CLIENT_PACKAGE_ROOT` | App Center 保存待审与已批准客户端包的目录，须为安全绝对路径，默认 `/client-packages` |
| `AGENT_WORKSPACE_ROOT` | Agent 云端工作目录的根路径，默认 `/work` |
| `SANDBOX_MANAGER_ADDR`、`APP_SANDBOX_TOKEN` | 由 App Center 自动注入给声明了 `sandboxes` 模板的应用主容器：分别指定平台 Sandbox Manager 的完整 `host:port` 地址与应用专属 32 字节随机鉴权令牌 |
| `SKYNET_SANDBOX_TCP_PORTS`、`SKYNET_BROWSER_PLATFORM_WEB_TARGET`、`SKYNET_BROWSER_PLATFORM_WEB_ENTRY_PORT` | 由 Sandbox Manager 按已批准模板的 `egressPorts` 与 App Center 解析后的 `internalTargets`（如 `platform_web`）自动注入沙盒容器，作为工作区 Landlock 与浏览器代理的唯一出网/内部入口目标与对外测试端口真源 |
| `APP_ID`、`APP_SCHEMA`、`APP_SLOT`、`APP_REGISTRATION_KEY` | 应用稳定标识、独立协议入口、测试槽标识（仅测试槽注入 `APP_SLOT=test`，正式槽缺省即 `prod`）与注册密钥。均由 App Center 编排器经应用专属不可变 Secret 注入（`APP_SCHEMA` 取自镜像必填 `/opt/skynet/deploy.json` 的 `main.schema`） |
| `PLATFORM_WEB_TARGET`、`WEB_ENTRY_PORT` | 集群内 Web 入口目标地址（用于单源换算 `internalTargets: ["platform_web"]`）与对外 Web 入口端口（用于签发 `skynet-test-<hash>-<port>.localhost` 测试链接） |
| `APP_BUILDER_BASE_IMAGE`、`CRANE_INSECURE` | App Builder 使用的无特权 `crane append` 业务底座镜像（默认 `registry.skynet-registry.svc:15000/skynet-platform-sdk-app:local`）；`CRANE_INSECURE` 仅作用于本地 HTTP 平台基础镜像仓，向 Gitea OCI Registry 推送镜像使用各自独立的 `insecure` 与只写机器人凭据 |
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

各节点完整默认数值与校验边界以源码 `common.lua` / `schema.lua` 为唯一真源（[gateway](../server/gateway/etc/cfg/schema.lua)、[app_center](../server/app_center/etc/cfg/schema.lua)、[app_builder](../server/app_builder/etc/cfg/schema.lua)、[sandbox_manager](../server/sandbox_manager/etc/cfg/schema.lua)、[agent](../server/agent/etc/cfg/schema.lua)）；下表仅列跨节点配置契约与关键安全约束：

| 配置 | 契约与关键约束 |
| --- | --- |
| `runtime.{control_dir,debug_console_port,log_level}` | 控制文件目录（非根安全绝对路径，由 `NODE_CONTROL_DIR` 覆盖）、可选回环调试控制台端口（`SKYNET_DEBUG_CONSOLE_PORT`）与日志级别（`SKYNET_LOG_LEVEL`） |
| `database.service` | 本节点启动的数据库服务名（通用默认 `database.base`，业务应用默认 `database.app`） |
| `cluster.{auth,bind_host,port,peers,key_file,exposed}` | 平台经 `platform.config.load` 强制要求 `cluster.auth == "allowlist"`，绑定地址/端口/对端地址/只读共享密钥与暴露白名单见各节点配置 |
| `protocol.agent_gateway_schema_dir` | 公共 protobuf schema 目录路径 |
| `agent_gateway.{socket,pod_ip,handshake_timeout_ticks,ping_interval_ticks,pong_timeout_ticks}` | 明文监听地址仅允许回环地址或 K8s 注入的 `pod_ip`（禁止通配符 `0.0.0.0`/`::`），`socket.path` 以 `/` 开头；`handshake_timeout_ticks` 覆盖 HTTP 请求头读取超时；`ping_interval_ticks`（默认 `2500`，`0` 关闭）与 `pong_timeout_ticks`（默认 `6000`，须大于心跳间隔）控制协议层 WebSocket 心跳与半开僵尸连接回收 |
| `app_center.{project,core_namespace,apps_namespace,user_authdb,client_package_root,client_package_timeout_ticks,sandbox_manager_addr,platform_apps}` | 平台项目前缀与双 Namespace、业务账号认证库（`app_credentials`）、客户端包存储安全绝对路径与提取超时、Sandbox Manager 地址及启动自动对账批准的 `platform_apps` 清单 |
| `sandbox_manager.{listen_host,port,apps_namespace}` | 监听地址允许回环、`0.0.0.0` 或 `POD_IP`（K8s 清单默认部署为 `0.0.0.0`）；`apps_namespace` 留空时自动按 `APP_PROJECT` 派生 `<project>-apps` |
| `application.instances` | 每个应用节点的业务实例数；可在镜像 `/opt/skynet/deploy.json` 的 `settings` 声明 `APP_INSTANCES` 并在应用中心调整 |

### 应用部署清单与双槽编排

平台 `<project>-core` Namespace 在 `base` 清单中运行 App Center、App Builder（零 RBAC、零数据库、仅暴露集群口 `18096`）、Sandbox Manager、Gateway 与普通 ClusterIP Pod `web-client`；`local` overlay 附加内置 MongoDB 8.0（StatefulSet）、内置 Gitea 28.5（StatefulSet，提供受保护 `main` 仓库与私有 OCI 镜像仓）与本机回环入口转发 `local-entry`，`external-local` overlay 仅附加 `local-entry` 并对接外部 MongoDB/Gitea。`skynet-mongo-config`、`skynet-gitea-admin` 与 `skynet-cluster-key` 以只读 K8s `Secret` 挂载；业务子应用 Pod 统一挂载只读拉镜 `imagePullSecrets`（`skynet-apps-gitea-pull`）。
WebSocket 传输上限以 [common/proto/wire.json](../common/proto/wire.json) 为唯一真源，不提供运行时配置项，详见[公共隐式约定](../隐式约定.md#公共协议)。

应用协议入口、资源能力、运行参数与沙盒模板统一由镜像内必填只读文件 `/opt/skynet/deploy.json` 按严格白名单声明：
- **主容器与卷**：必填 `main.schema`（由 App Center 统一注入 `APP_SCHEMA`）、单主容器内存上限、是否出网（`egress`）、最多一个私有 PVC 挂载路径（正式槽 `vol-<app-hash>` / 测试槽 `vol-test-<app-hash>`）；
- **运行参数（`settings`）**：纯字符串参数，支持 `title`、`default`、`secret`、`required`（审批时填齐缺失必填项，`secret` 永不回显明文；参数白名单拦截平台保留键与 `LD_` 前缀）；
- **沙盒模板（`sandboxes`，仅限 `platform_apps` 声明）**：同生共死沙盒模板，含 `@sha256` 锁定镜像、非 root `65532:65532`、同 PVC 多挂载声明 `mountAppVolumes`（如 `/workspace`、`/cli-state`、`/proj-state`，支持按挂载分别指定只读 `readOnly`）、出网端口 `egressPorts`、逻辑内部目标 `internalTargets`（如 `["platform_web"]`，由 App Center 按自身配置单源解析并同时下发给沙盒 `NetworkPolicy` 与 `Sandbox Manager` 环境变量）与通道命令。

App Center 通过 `crane` 锁定主镜像与全部沙盒镜像的不可变 `@sha256` 摘要，在 `<project>-apps` Namespace（启用 `pod-security.kubernetes.io/enforce: baseline` 与默认拒绝兜底 `apps-default-deny`）编译 ClusterIP Service（`publishNotReadyAddresses: true`）、`Recreate` Deployment、单 PVC、不可变内容哈希 `Secret`（`app-<app-hash>-env-<sha256_10>`，`immutable: true`，统一注入 `APP_ID`、`APP_SCHEMA`、运行参数、按键排序的 `APP_DATABASE_CONFIG` 与 `APP_REGISTRATION_KEY`，测试槽额外注入 `APP_SLOT=test`）及全出网 `NetworkPolicy`（应用仅允许访问 Gateway 集群端口 `18082`，无法触达明文 HTTP/WS 端口；主 Pod 在 `egress: false` 时仍放行 DNS 与平台核心端口，声明 `internalTargets` 的沙盒额外放行对应内部目标如 `web-client`，开启 `egress` / `egressPorts` 时统一按 `isBlockedIp` 封禁内网与云元数据 `169.254.0.0/16`）。非平台独立业务应用（正式槽与测试槽）的主容器额外强制开启只读根文件系统（`readOnlyRootFilesystem: true`，阻断运行期篡改 `src/*.lua` 触发热修绕过代码审查）、挂载按需占用的 `/tmp` `emptyDir`（初始限额 `2Gi`）并设置 CPU 配额（`requests: 50m`、`limits: 1`）；平台内置应用（`platform_apps`）保持原样不受此限制。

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
用 Compass 查看内置库时，先通过 `kubectl -n skynet-agent-core port-forward statefulset/mongodb 27017:27017` 临时转发端口，再填写本机地址、用户名 `root`、认证库 `admin`，密码通过 `kubectl -n skynet-agent-core get secret skynet-mongo-config -o jsonpath='{.data.password}' | base64 -d` 获取。超级管理员亦可在客户端「设置 → 基础设施」只读查看当前部署模式与连接脱敏摘要、执行 MongoDB `ping` 连通检测，并在 `external-local` 模式下在线轮换外部 Gitea 管理员凭据。

### 模型与会话

Agent 模型、重试、异步任务调度与统一监控的配置项默认值与取值范围以 [agent/etc/cfg/common.lua](../server/agent/etc/cfg/common.lua) 与 [agent/etc/cfg/schema.lua](../server/agent/etc/cfg/schema.lua) 为唯一真源，核心分组含义如下：

- **云端存储与会话基础（`agent.*`）**：`storage_limit_mib` 为全站账号默认云端项目存储上限（由 `AGENT_STORAGE_LIMIT_MIB` 覆盖，管理员调整值存于 Agent 专属库 `app_settings`）；`max_message_length` 为单条输入 UTF-8 字节上限（随快照下发客户端）；`session_title_length` 控制首句兜底标题长度；`project_instructions_max_bytes` 为根目录项目规则字节上限（`0` 关闭自动加载）。
- **模型请求与分级重试（`agent.llm.*`）**：覆盖请求总超时（`request_timeout_ticks`）、SSE 200 空闲看门狗（`stream_idle_timeout_ms`，`0` 关闭）、退避延迟与 `Retry-After` 上限（`retry_base_delay_ms` / `retry_max_delay_ms` / `retry_after_max_ms` / `retry_max_elapsed_ms`）、「可能已花钱」阈值与重试上限（`paid_failure_threshold_ms` / `paid_max_retries`）、默认上下文窗口（`default_context_window`）以及全局并发默认上限（`max_concurrent_requests`，管理员覆盖值存于 `app_settings`）。
- **异步协作任务与两层监控（`agent.tasks.*`）**：控制单轮并发任务与后台命令数上限（`max_active_tasks` / `max_background_commands`）、只读子智能体步数上限（`subagent_max_steps`，`0` 不限步数）以及四类任务（`main` / `subagent` / `command` / `tool`）监控开关与静默/周期巡检秒数（`monitor_*`）。
- **外部 CLI 引擎（`agent.cli.*`）**：配置外部内核单轮与授权超时（`turn_timeout_ms` / `auth_timeout_ms`），以及 `agy_max_concurrent`、`codex_oauth_max_concurrent`（默认 `1`，阶段 1 统一对 Codex 全部轮次与授权变更走单并发互斥锁，保护凭据变更一致性）与预留的 `codex_apikey_max_concurrent` 并发上限。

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

工具与权限运行参数（`agent.tools.*`、`agent.permission.timeout_ticks`）默认值与范围以 [agent/etc/cfg/common.lua](../server/agent/etc/cfg/common.lua) 与 [agent/etc/cfg/schema.lua](../server/agent/etc/cfg/schema.lua) 为唯一真源：包括平台 Sandbox Manager 地址与鉴权令牌（由 `SANDBOX_MANAGER_ADDR` / `APP_SANDBOX_TOKEN` 注入）、沙盒模板名（`sandbox_template`）、云端工作区根路径（`workspace_root`，安全绝对路径，由 `AGENT_WORKSPACE_ROOT` 覆盖）、前台与后台命令执行期限（`timeout_ms` / `background_timeout_ms`）、会话并发进程上限与输出上限（`max_processes` / `max_output_bytes`），以及独立权限判断超时（`permission.timeout_ticks`）。

所有 `_ticks` 字段单位为厘秒，工具执行的 `timeout_ms` 单位为毫秒。工具调用次数不设上限。
权限检查按风险分级自动执行，不转交人工审批；具体免检范围、独立权限模型与安检单边界见[独立权限判断](architecture/PROMPTS.md#独立权限判断)。

所有工具与外部 CLI 引擎统一由平台 `Sandbox Manager` 调度在同生共死项目沙盒组（`workspace` 含 `runner` + `browser`，以及 `agy-rw`/`agy-ro`/`codex-rw`/`codex-ro`/`cli-auth` 外部引擎模板）内执行：根文件系统只读，按模板 `mountAppVolumes` 分别控制 `/workspace`（读写或只读 `EROFS`）、用户级 `/cli-state` 与独立于源码目录的 Codex 项目级 `/proj-state`（`<workspace_root>/<hex(user_id)>/project-cli-state/<storage_key>/codex`）及 `/tmp`，工作区基础镜像在 `server/env/Dockerfile` 预装 `git`/`ripgrep`/`ffmpeg` 与锁定版本未修改官方 `agy`/`codex` CLI，出站 TCP 端口由 `deploy.json` 声明并由平台注入 `SKYNET_SANDBOX_TCP_PORTS` 统一约束（宿主机 Linux 内核需 ≥ 6.12 支持 Landlock ABI 6）。Agent 主容器在 `server/env/Dockerfile` 预装 `git` 并通过 Landlock `git-sandbox` 在 `<workspace_root>/<hex(user_id)>/checkpoints/<storage_key>.git` 执行影子快照与回滚，严禁工作区沙盒触碰影子库。
项目文件独立保留在磁盘卷，不随清空聊天历史或服务端重启自动删除。

执行、取消和重试机制见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

在「Agent → Agent 设置」查看当前账号的云端项目目录占用，不含聊天历史。
Agent 管理员可以调整所有账号统一适用的云端存储上限，或恢复部署默认值。
用量达到或超过上限时拒绝新建云端项目；上传聊天附件或项目文件前同样执行软配额检查，详情见[云端项目文件管理](architecture/CLIENT_AGENT.md#云端项目文件管理)。已有项目可以继续查看、下载、发起会话或移除。
移除项目会同步删除项目目录及其中的所有文件，不删除共享卷，也不按闲置时间清理项目文件。

## 客户端偏好

外观可选跟随系统、浅色和深色；壁纸可选海岸、暮色和森林；液态玻璃强度（`glassIntensity`）可选 `0–100`（默认 `35`，系统启用减少透明度或增强对比度时自动退回实底）；减少动态效果为开关。
这些设置由原生宿主原子保存，保存成功后统一发布到工作区与各应用。
存储不可用时拒绝变更并显示反馈。系统主题与减少动态效果参与界面适配。
macOS 宿主将数据保存在 Application Support 下的 `Skynet Agent` 目录。每个应用只能通过宿主访问自己的状态。

宿主持有已登录用户的身份。Agent 和应用中心使用同一登录信息。退出登录后可更换服务器或用户名。
普通应用网络来源须列入 manifest 的 `networkOrigins`。远程服务器地址统一为精确 `https` 来源（底层 WebSocket 自动走 `wss` 并连接 `/agent`）。
远程服务器来源授权由原生宿主保存。
连接、快照合并与中断规则见 [Agent 客户端](architecture/CLIENT_AGENT.md)。

## 部署边界

`web-client` 作为 `base` 清单中的普通 ClusterIP Pod 随 `server/start.sh` 启动并监听 `0.0.0.0:18788`（供集群内沙盒与宿主机入口统一访问），也可用 `make dev PLATFORM=web` 单独重建更新；其 Nginx 反向代理除 `/auth/` 与 `/agent` 外，同步透传 `/apps/` 通用流式文件通道（关闭请求与响应缓冲，上传体上限与流超时以[应用流式 HTTP 文件通道](architecture/AGENT_GATEWAY.md#应用流式-http-文件通道)为准）；本机回环入口由 `local` overlay 中的 `local-entry` 以极薄 `hostNetwork` TCP 转发仅监听 `127.0.0.1` 的 Web 端口与原生 Gateway 流端口，按 CoreDNS 动态解析转发到普通 Pod `web-client` 与 `gateway.<project>-core.svc`，沿用服务端的 `APP_PROJECT` 和入口端口，不接收数据库或模型凭据。远端开发只需转发对应回环端口的 SSH 隧道。

本机回环连接允许明文（默认 `http`/`ws`），其他地址必须使用加密连接（`https`/`wss`），由反向代理终止 TLS 后转发到网关。
模型密钥保存在 Agent 专属库中，管理员表单仅支持写入。

Gateway 使用密码认证，限制密码尝试，并在服务端校验系统角色和应用管理权限。
未配置 `PUBLIC_ORIGIN` 时，系统处于纯本机模式，所有非本机域名在 `web-client` 入口直接返回 `403`。开启外网访问时，推荐由同机第三方反向代理或 Cloudflare Tunnel 终结 TLS 后转发至 `127.0.0.1:18788`：`web-client` 结合 `LOCAL_ENTRY_CIDR` 强制隔离沙盒 Pod 与主域/外网域，依据 `REAL_IP_HEADER`（`X-Forwarded-For` 或 `CF-Connecting-IP`，关闭 `real_ip_recursive`）还原真实来访地址，并按单 IPv4 与 IPv6 `/64` 网段对 `/auth/login`、`/auth/register` 施加严格限流（`12r/m`，`burst=6`）；详细部署步骤与安全核对单见[外网安全访问部署指南](EXTERNAL_ACCESS.md)。
账号与登录会话保存在平台库（`user_sessions` 仅存令牌 SHA-256 摘要），Agent 聊天记录和偏好按用户 ID 保存在 Agent 专属 MongoDB 库。项目文件与聊天记录独立保存。
