# 开发指南

首次启动见[项目首页](../README.md#快速开始)，服务端配置见[配置说明](CONFIGURATION.md)。
除特别说明外，命令均在项目根目录执行。

## 环境准备

| 依赖 | 用途 |
| --- | --- |
| Git 与 GitHub SSH | 仓库及子模块 |
| Make、Docker Engine 与 Buildx | 构建服务端/客户端镜像、排版和运行离线单测与本地单节点集成测试。 |
| 标准 Kubernetes（本地推荐标准 `k3s` + `kubectl` + 本机私有镜像仓库） | 平台与业务应用的日常运行、沙盒调度、NetworkPolicy 与 VAP 准入隔离以及跨应用端到端验收；节点 Linux 内核须支持 Landlock ABI 6（≥ 6.12）并启用 NetworkPolicy 执行器（`k3s` 默认 `kube-router`）。 |
| 完整 Xcode、macOS/iOS SDK、Node.js 与 pnpm | Mac 上构建、签名和测试苹果宿主，用 Xcode 自带的 swift-format 排版和检查 Swift |
| C 编译器与归档工具 | 可选，用于单独调试公共 C 核心。[构建说明](../common/native/agent_runtime/README.md) |

已有仓库补齐或刷新嵌套子模块：`git submodule update --init --recursive`。`server/skynet_base` 为独立 Git Submodule（统一采用 **SHA-1** 对象格式、默认钉在稳定 tag，内含 5 个全 HTTPS `3rd/*` 子模块）。建议本机一次性配置全局防呆规则（HTTPS 拉取自动转 SSH 推送，并拦截未推送的子模块提交）：`git config --global url."git@github.com:dingdalong/".pushInsteadOf "https://github.com/dingdalong/"` 与 `git config --global push.recurseSubmodules check`。就地修改底座时按四步执行：`git -C server/skynet_base switch main` 本地联调验证 → 推 `skynet_base` `main` 确认 CI 变绿 → 打新 tag 并推送 → 业务仓 `checkout` 该 tag 后提交业务仓（完整纪律见 [skynet_base 防分叉纪律](../server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律)）。

在 macOS 或 Linux 开发机上，运行 `make -C server build` 构建服务端镜像，`make -C server check` 运行服务端单元和集成测试，`./server/start.sh` 启动日常部署。编译器、OpenSSL 开发文件和 Lua 5.5 均由 Linux 镜像提供。

底座和业务项目共用的 `luaposix` 子模块位于 `server/skynet_base/3rd/luaposix`。构建镜像用仓库的 Lua 头文件在禁网步骤中编译所需模块并验证加载。Busted 在测试镜像中使用同一套 Lua。

Lua 和 proto 在容器内使用 LuaLS 与 clang-format 排版。工具的安装层不依赖项目源码，修改 Lua 或测试文件不需要重新下载工具。编辑器若要得到相同结果，使用相同的工具版本和项目的 `.editorconfig`。
服务端工具版本见[服务端底座 Dockerfile](../server/skynet_base/Dockerfile)。客户端容器的 Node.js 版本见[客户端 Dockerfile](../client/Dockerfile)，pnpm 版本见[客户端 package.json](../client/package.json)，也可运行 `make client-doctor` 查询客户端锁定的工具版本。Swift 排版使用本机 Xcode 自带的 swift-format。

Agent 工具工作区运行在不含平台源码的干净 `agent-workspace` 只读容器中，并由 `workspace-sandbox` 施加 Landlock 网络端口白名单与信号/抽象 socket 作用域隔离，要求 Kubernetes 节点 Linux 内核支持 Landlock ABI 6 或更高版本。

## 目录与日常命令

| 目录 | 内容 |
| --- | --- |
| `client/apps/host` | 平台启动、原生视图接线、macOS 窗口与 iOS Scene |
| `client/native` | 公共 C++ 状态规则、苹果平台宿主资源与原生集成测试 |
| `client/builtins` | 设置、应用中心与 Agent 对话，各自包含清单、同步业务与 Web 表现 |
| `client/packages` | 共享 Web 工作区、宿主桥、契约、SDK 与令牌 |
| `client/tooling` | 构建、应用包模板、边界检查、原生和 Web 验收 |
| `server/skynet_base` | 跨项目通用的纯净 Skynet 底座（Lua 5.5、节点/服务/RPC/热修、`config.loader`、`database.base`、`skynet_crypto` 与第 1 层预制基础镜像） |
| `server/env` | `skynet_agent` 服务端第 2 层领域预制环境镜像（继承底座并冻结 `libarchive`、`kubectl`/`crane`、工作区系统包与 Playwright/Chromium，业务构建全零联网） |
| `server/platform_sdk` | `skynet_agent` 平台定制层（`platform.config`、`platform.app_host`、`.app_endpoint`、`database.app`、协议帧/K8s 库与 `agent_runtime` 绑定） |
| `server/gateway` | 独立的 Gateway 项目（登录、账号管理、连接与路由） |
| `server/app_center` | 独立的 App Center 项目（应用审批、双槽容器编排、客户端包与专属库分配） |
| `server/app_builder` | 独立的 App Builder 项目（核验构建票据、校验归档与 `crane append` 叠层推镜） |
| `server/sandbox_manager` | 独立的 Sandbox Manager 项目（平台沙盒 Pod 调度、策略对账与流式帧代理） |
| `server/agent` | 独立的 Agent 项目（对话、工具运行时与隔离沙盒/浏览器镜像） |
| `deploy/k8s` | Kubernetes Kustomize 部署清单（`base` 与 `overlays/local`） |
| `server/tests` | 跨节点平台集成测试与测试镜像 |
| `common` | 公共协议、测试向量及 C 工具核心 |

运行 `make install` 预热开发镜像。在 Mac 上还会安装原生构建与测试要用的项目依赖。服务端测试复用容器内的 Skynet 与 Lua 库。
`make dev` 在 Linux 默认构建和启动 Chromium Web，在 Mac 默认构建并启动 macOS 客户端。修改源码后重新执行。Mac 菜单“工作空间 / 重新载入界面”
重新载入包内工作区页面，保留子应用、连接和原生宿主资源。
进入工作区前先在宿主登录可用网关。Agent 和应用中心复用本次登录的用户身份。
业务接入边界和并发模型见[客户端运行时](architecture/CLIENT_RUNTIME.md)。

服务端独立执行 `make -C server build` 与 `./server/start.sh`；Agent 上线后由管理员配置模型服务。第 1 层底座镜像按干净 Git tag 本机跨项目复用，第 2 层领域环境镜像位于 `server/env/` 按内容哈希缓存，所有服务端业务镜像构建统一强制 `--network=none`。进入无网内网开发前，在有网机执行 `make -C server export-env` 导出离线归档，拷入内网执行 `make -C server import-env` 后即可带 `OFFLINE=1` 全程断网运行 `make -C server build`、`make -C server check` 与 `make -C server dev-shell`。
修改公共 C 核心后重新构建并重启；Lua 的兼容方法修复可使用下文热更新。

`make client-build PLATFORM=macos` 构建 macOS App，`make build` 同时构建服务端镜像。
`make dev PLATFORM=macos` 是统一的开发入口；不指定 PLATFORM 时根据当前操作系统选择。
`make client-platforms` 查询可构建状态，`make client-doctor` 查询锁定版本与构建主机。
显式指定未接入的平台，或在 Linux 使用仅支持原生客户端的命令，会直接失败。Linux 默认用 `make build` 或 `make client-build` 导出 Web 产物到 `client/dist/web`。
Mac 构建、运行或测试原生 App 前，Make 会先从同一份 Docker 构建导出 `client/dist/workspace` 和 `client/dist/builtins`。源码不变时打包层复用 BuildKit 缓存。宿主用 `tar` 解包，保留镜像里的文件权限，不套用镜像的属主和属组。导出只替换这两份共享资源，不会改动源码、App、归档或宿主短码。
`make client-core-test` 在 Docker 中独立验证公共 C++ 核心。
支持矩阵及后续接入门槛见[客户端平台接入](architecture/CLIENT_PLATFORMS.md)。
macOS 产物位于 `client/dist/macos/Skynet Agent.app`。
本机构建仅在检测到本机唯一一张 `Apple Development` 证书时自动签名（也可通过 `SKYNET_APPLE_TEAM` 指定开发团队）以启用 Data Protection Keychain；无证书、存在多张证书或设置 `SKYNET_APPLE_TEAM=none` 时退回 ad-hoc 签名。
正式分发需配置发布身份、启用 Hardened Runtime 并公证，详见[客户端平台接入](architecture/CLIENT_PLATFORMS.md)。

iPhone/iPad 使用 `make install PLATFORM=ios`、`make dev PLATFORM=ios`；
`SKYNET_IOS_DEVICE` 可指定模拟器名字或 UDID。`make client-build PLATFORM=ios`
输出通用模拟器包，`make client-archive PLATFORM=ios` 输出默认未签名真机归档。
签名、发行边界与移动端资源生命周期见平台接入文档。iOS 不安装动态包。

公共协议位于 `common/proto`，服务端和 Lua 网络探针直接加载 schema，无需生成测试代码。
修改协议后执行 `make check-full`，验证固定二进制向量、多 VM 编解码及真实网关交互。
Lua 静态诊断配置见 `.luarc.json`。

Node.js 与 pnpm 仅用于客户端开发，服务端构建与 Lua 测试独立运行。
客户端使用 `client/AGENTS.md` 中的 Astryx 托管规范与锁定 CLI，项目 MCP 复用同版本查询官方组件、布局与主题。分屏和多平台交互见[客户端设计规范](design/CLIENT_DESIGN.md)。
完整 Xcode 的路径由 `XCODE_DEVELOPER_DIR` 覆盖。

## 跨环境开发

复制项目时保留已初始化的子模块和脚本执行权限。可以复制完整目录，或用 `git clone --recurse-submodules` 获取干净源码。要复制未提交的源码改动又不带中间产物，可在发送端的仓库根目录用 Git 提供文件清单。直接把子模块的 `.gitignore` 当作 rsync 规则，可能漏掉已跟踪的源码。

```sh
{
    printf '.git/\0'
    git ls-files --recurse-submodules -z
    git ls-files --others --exclude-standard -z
    git submodule foreach --quiet --recursive 'printf "%s/.git\0" "$displaypath"'
} | rsync -ar --from0 --files-from=- ./ <目标目录>/
```

启动源码副本前核对 `SKYNET_PROJECT`、端口与 Kubernetes `kubectl` 当前上下文；若在独立 Git worktree 中经本地 `file://` 镜像初始化嵌套子模块，执行 `git -c protocol.file.allow=always submodule update --init --recursive`。
macOS 复制工具可能在 Linux 上留下 `._*` 元数据文件，格式化和 Docker 构建会忽略它们，无需先清理。

Linux 上直接运行 `make build`、`make check` 和 `make -C server test-integration`。这些命令不使用复制过来的 Mac 二进制、Node 依赖或 CMake 缓存。首次构建需要联网，并默认使用 Docker 的本机架构。Web 构建整份更新 `client/dist/web`，已有苹果 App 和归档不受影响。Linux 默认的 `make check` 也会运行 Chromium 夹具。服务端单节点集成测试由 Docker 启动独立 MongoDB，带库集成通过共享该 MongoDB 容器回环隔离固定端口并支持并发运行，结束时回收测试容器与卷；跨应用与沙盒验收运行在 `k3s` 集群的独立项目双 Namespace 中。

在 Linux 运行 `./server/start.sh` 后，可以在 Mac 执行 `ssh -N -L 127.0.0.1:28787:127.0.0.1:18787 user@linux-host`，再用 Mac 客户端连接 `127.0.0.1:28787`。Gateway 不需要改成对外监听。MongoDB 数据存放在 K8s PVC 中，不会随项目目录复制。

## 查看和发布版本

登录后打开「设置 → 关于」。第一组显示宿主安装包和本次登录的 Gateway，下面按应用列出本机安装包和 App Center 确认在线的服务端。排查问题时记录完整的 `发布号+构建短码`，同一发布号下也能区分本地修改后的构建。客户端与服务端独立发布，版本号可以不同。

- 宿主发布号维护在 `client/apps/host/package.json`，macOS 和 iOS 共用。构建时根据宿主代码、工作区和网关协议生成短码。
- 子应用客户端的发布号维护在各自的 `manifest.json`。宿主从已安装清单及其中的文件摘要识别具体构建。
- 服务端各项目在根目录维护自己的 `VERSION`（如 `server/gateway/VERSION`、`server/app_center/VERSION`、`server/agent/VERSION`）。新应用镜像在复制完代码后调用 `../skynet_base/deploy/stamp-version.sh VERSION`，将本镜像中项目文件的摘要追加到发布号。
- 发布号 `x.y.z` 按产品变更的性质递增：大版本变化升 `x`，新功能升 `y`，现有功能的优化、调整和修复升 `z`。升高一位时将后面的位归零。只调整实际受影响的组件。服务更新仍走镜像审批流程，运维在应用中心的「服务管理」核对待审和已批准的镜像 ID。

## 服务管理

Chromium Web 开发入口使用 `make dev PLATFORM=web`，在浏览器打开它打印的实际页面地址。`server/start.sh` 启动后内置 Agent 会通过 `platform_apps` 自动入驻并上线；首次部署直接打开 Web [首次创建账号](#首次创建账号)，登录即可配置模型服务并使用 Agent。

Web 启动、状态检查、停止与真实验收沿用平台的 `SKYNET_PROJECT`。单独停止本地代理可执行 `kubectl -n <project>-core scale deploy/web-client --replicas=0`；`./server/control.sh stop` 停止同一项目的整套服务。通过 SSH 访问时转发启动命令打印的 Web 页面端口，浏览器会经该端口代理连接 Gateway。浏览器打开回环入口后会跳到该入口端口专属的 skynet-端口号.localhost 主机名，各部署分别保存登录 Cookie。

```bash
./server/control.sh status
./server/control.sh stop
./server/control.sh force-stop
./server/control.sh hotfix <gateway|app-center|app-builder|sandbox-manager|应用ID> <源码文件>...
```

`hotfix` 的用法见[不停服热修](#不停服热修)。

`./server/start.sh` 构建并推送平台、`skynet-platform-sdk-app` 业务底座、`app-builder` 与 Agent 镜像至私有镜像仓库，在 `<project>-core` / `<project>-apps` 双 Namespace 中按“已存在不覆盖”生成随机 `skynet-mongo-root` 与 `skynet-cluster-key` Secret，按序部署 MongoDB、App Center、App Builder、Sandbox Manager、Gateway、普通 ClusterIP Pod `web-client` 和极薄宿主机回环转发 `local-entry` 并等待就绪。每个 Skynet 节点启动本机的 `.database`。Gateway 的用户管理服务在平台库 `skynet_agent.user_accounts` 中保存账号和权限，在 `skynet_agent.user_sessions` 中持久化所有登录会话（仅存令牌 SHA-256 摘要，用 `persistent` 区分持久化与临时会话，并按 `test_scope` 区分测试子域会话）。App Center 从 `skynet_agent.app_center` 读取应用记录，按期望状态恢复正式槽与测试槽应用。

单独重启或重建 Gateway Pod 会断开现有 WebSocket 连接，但已落盘的登录会话仍然有效，客户端会自动免登录重连（`web-client` 经 CoreDNS 动态解析无需重启），运行中的 Agent 也不会因此停止。Agent 重启会中断在途任务，用户再次访问时恢复已保存的历史，不自动续跑任务。

`stop` 让 App Center 在 Gateway 在线期间排空并缩容全部应用，随后停服并将平台工作负载缩容至 0（保留 PVC 与 Secret 数据）。
`force-stop` 强制缩容并删除本项目运行中的 Pod。使用自定义 `SKYNET_PROJECT` 时，管理命令使用相同的项目前缀。

日志输出取决于各项目 `etc/config` 的 logger 配置；网关错误输出到 stdout/stderr。
启动和关闭的内部机制见[服务生命周期](architecture/AGENT_GATEWAY.md#服务生命周期)。

### 首次创建账号

首次启动后，用 `kubectl -n skynet-agent-core logs deploy/gateway` 查看日志中的「首次超管注册 key」。客户端检测到 Gateway 尚未初始化时会显示「注册账号」。填写用户名、密码和「超级管理员 key」即可。密码长度须为 6–256 个 UTF-8 字节。第一个注册成功的账号是超级管理员。未完成注册就重启时，以最新启动日志为准。

登录后在「设置 → 用户管理」管理账号。系统角色有普通用户、系统管理员和超级管理员。超级管理员可以调整系统角色、分配应用管理权限和开关公开注册。系统会保留至少一名超级管理员。系统管理员只能管理普通用户，可以创建普通账号并给这些账号授予应用管理权限。公开注册默认关闭。开启后，新用户可用用户名和密码自行注册。

应用管理权限单独授予。应用中心管理员负责应用审批和启停，Agent 管理员负责模型服务和云端存储上限，两项权限互不替代。超级管理员自动拥有两项权限。

### 首次部署 Agent

Agent 已在 `deploy/k8s/base/app-center.yaml` 中通过 `APP_CENTER_PLATFORM_APPS` 声明为平台应用：执行 `./server/start.sh` 启动或升级后，App Center 在初始化时会自动对账并批准最新 Agent 镜像，分配专属库、注入 `APP_SCHEMA` 并拉起 Pod（无需手工提交或在页面点击批准）。Agent 管理员首次在「Agent 设置 → 模型服务」保存配置后即可对话。重启时 App Center 根据 MongoDB 中的批准版本和期望启停状态恢复应用。

### 停用与下架

- **停用后再启用**将 Deployment 缩容为 0 并清空沙盒，保留数据库账号、库数据、PVC 及运行参数（含密钥）。Agent 恢复已保存的会话历史，不续跑被中断的任务。
- **下架**经管理员二次确认后彻底清理：排空并删除正式槽与测试槽关联的 Deployment、Service、Secret、NetworkPolicy、沙盒 Pod 与 PVC、撤销账号并删除正式库与测试库、清空正式参数与独立测试参数（含密钥），并同步清除立项状态、测试资源额度与所有用户的该应用管理员权限（同时吊销相关测试会话）。重新立项与上架批准后会分配全新的空库与新 PVC。

Agent 的沙盒服务和临时容器如何协作，见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

### 验证日常 Agent 版本

按[验收手册](ACCEPTANCE.md#5-agent-交付)核对镜像并完成实际界面验收。

## 接入新应用

新应用的目录布局、三检规范以及平台配置入口见 [通用底座使用指南](../server/skynet_base/README.md) 与 [平台扩展层说明](../server/platform_sdk/README.md)（`/opt/skynet/deploy.json` 字段规范见[配置说明](CONFIGURATION.md)）。外部手工镜像导入通道已移除，所有独立业务应用统一经以下平台闭环交付：

1. **立项审批（双入口同通道）**：在「应用中心 → 服务管理 → 新建应用」填写 `app_id`、名称与简介，或由 Agent 调用 `deploy_test_app`（须过独立权限裁判）自动触发立项申请（同一待审申请幂等复用）。应用中心管理员批准立项后，App Center 经内部通道向 Gateway 为申请人授予该应用管理员权限（仅管理员在应用中心 UI 手动新建时自动批准；经 Agent 发起的新建立项一律须人工在应用中心批准）。
2. **工作区开发与离线自检**：在 Agent 云端项目工作区中使用内置 `skynet-app` 命令（`skynet-app init` / `skynet-app check` / `skynet-app pack`）基于只读 `skynet-platform-sdk-app` 底座树与 `skynet-client-toolchain` 离线完成脚手架初始化、协议/模块/Busted/TS/Astryx 自检与归档打包。
3. **无特权构建、测试额度审批与测试槽验证**：Agent 调用 `deploy_test_app`（须过独立权限裁判）向 App Center 申请一次性 `build_ticket`，将 `.tar.gz` 产物归档流式上传至独立零 RBAC / 零数据库的 `App Builder`（`:18095`）。构建器回查验证票据、基于 `skynet-platform-sdk-app` 底座树复验归档与 `.skapp` 清单，并在 `crane append` 推镜之前先向 App Center 预检测试槽资源额度（默认基线 `512 MiB` 内存、禁止出网、无持久化卷；超额时立即提交 `test_quota` 待审申请并返回 `pending_test_quota`，不向仓库推送无用镜像，等管理员在应用中心批准后再重试）。额度通过后构建器通过 `crane append` 叠层推镜并持同一票据将不可变 `@sha256` 摘要直报 App Center（绝不经模型转交）。测试槽拥有与正式槽完全隔离的独立参数 `test_settings`（绝不读取正式槽参数或密钥，清理测试槽或下架时一并清空）；若存在尚未配置的必填/机密测试参数，测试槽会先登记镜像并返回 `needs_test_settings`，由应用管理员在「应用中心 → 服务管理 → 应用详情 → 隔离测试槽」填写并保存测试参数后自动启动。App Center 在独立测试槽（`app-test-<hash>`、`app_test_<hex>` 专属库、独立 PVC 与 Secret）拉起测试服务并返回一次性测试子域链接 `http://skynet-test-<12-hex>-<port>.localhost:<port>/#test-ticket=...`：Agent 浏览器沙盒经单源 `internalTargets: ["platform_web"]` 直连测试子域验收；开发者也可在「应用中心 → 服务管理 → 应用详情」点击「打开测试版」（经宿主动作 `apps.openTest` 现签票据打开独立测试子域，不顶掉主站登录与正式版数据；撤权或下架时测试会话立即失效），通过 `get_test_logs` 查看测试槽日志或带 `reset: true` 清库重测。
4. **晋升正式发布审批**：测试通过后调用 `submit_release`（须过独立权限裁判）将测试槽已验证的不可变 `@sha256` 镜像提交为正式发布待审申请。用应用中心管理员账号打开「应用中心 → 服务管理」，核对镜像、仓库 `@sha256` 摘要、`deploy.json` 摘要和可选客户端包；若有必填运行参数需在审批页填齐后才能点击批准。首次获批时分配正式专属库和账号，默认启用；运行中修改参数会自动生成新的不可变内容哈希 Secret、切换 Deployment 引用触发重建并清理旧 Secret。更新审批期间原正式版本与测试槽互不干扰，批准后沿用正式库、PVC 与既有参数。

如需同时分发客户端，将编译后的 `.skapp` 目录放入归档的 `client/`（叠层映射到镜像 `/opt/skynet/client/`），确保对应位置直接包含 `manifest.json`。包 ID 和名称必须与申请一致。镜像仍需包含会按协议注册的服务。清单上限为 64 KiB，单文件上限为 16 MiB，整包上限为 64 MiB。完整清单摘要用于下载，前 12 位是界面显示的构建短码。
构建器与 App Center 按宿主的安装规则校验：`actions`、`files` 和 `sessionDefaults` 须为 JSON 对象，动作 schema 使用宿主支持的封闭子集。包内路径只用字母、数字和 `._@+~-`，忽略大小写后不能重名，也不能与目录同名。

分发与安全边界的回归由 `make check-full` 覆盖：服务端离线单元测试完整覆盖构建器、客户端包格式与大小校验、双槽与测试会话规则，K8s 验收在独立双 Namespace 项目中经真实 `App Builder` 验证双入口立项、票据防重放、非平台应用拒访、代表性非法包拒绝且暂存目录零残留、双槽隔离与测试槽日志权限、目录分页、重启后的包保留、固定 192 KiB 分块下载完整文件、192 KiB 直发与最大 4 MiB 透明分片重组，以及 VAP 准入拦截、全出网 `NetworkPolicy`、浏览器沙盒 `internalTargets: ["platform_web"]` 仅放行测试子域并阻断主域、Landlock ABI 6、Gateway 重建无重启恢复和真实 Chromium Web 宿主动态获取/运行/升级/卸载与 `apps.openTest` 测试子域隔离验收。Mac 原生集成与 Web Chromium 夹具另外覆盖获取、更新、卸载重装、`apps.openTest` 宿主边界、超时与中途退出不提交，以及跨分发来源被拒。界面验收用 `make macos-test-app` 或 Web 客户端连接日常 Gateway，在「应用中心」获取、更新、打开测试版和卸载应用，在「服务管理」核对立项与发布审批记录，「设置 → 应用」只读查看。iOS 只验证浏览、隐藏「打开测试版」入口和无法动态安装的说明。

停用、下架与数据保留规则见[停用与下架](#停用与下架)。

App Center 按已批准的仓库 `@sha256` 摘要在 `<project>-apps` Namespace 编排应用，并经不可变哈希 `Secret` 注入 `APP_ID`、`APP_SCHEMA`（来自镜像必填 `/opt/skynet/deploy.json` 的 `main.schema`）、固定集群端口 `APP_CLUSTER_PORT=18090`、`CLUSTER_BIND_HOST=0.0.0.0` 和注册凭据。应用加载协议与 Actor 后监听集群端口，向 App Center 报到。握手通过后 Gateway 按应用 Service DNS 与上报端口安装路由。已在运行的应用直接与 Gateway 通信。Agent 工作区内置离线 `skynet-app` 命令（`init` / `check` / `pack`），基于只读 `skynet-platform-sdk-app` 底座树与 `skynet-client-toolchain` 离线完成脚手架初始化、协议/模块/单测/TS/Astryx 自检与归档打包。

## 热更新

热更新仅用于兼容的缺陷修复。新增功能、公开接口、配置、schema、持久数据格式、
第三方库与 C 模块变更通过重新构建或重启生效，完整编码约束见[底座热更新编码规范](../server/skynet_base/docs/patterns.md#五热更新编码规范)。

热更新仅由 `./server/control.sh hotfix` 手动触发，容器内不定时扫盘。项目、平台层与底座之间的模块名冲突在镜像构建期由 `check_modules.lua` 检查，新增或删除源码文件通过重启生效。

### 不停服热修

Kubernetes 平台节点和 App Center 启动的应用都把源码打在镜像里。运行中的 Pod 可用 `control.sh hotfix` 热修，不需要挂载源码目录：

```bash
./server/control.sh hotfix gateway server/gateway/src/service/gateway/app_router.lua
./server/control.sh hotfix agent server/agent/src/service/agent/handler.lua server/platform_sdk/src/lualib/network/frame.lua server/skynet_base/src/lualib/base/rpc.lua
```

目标取 `gateway`、`app-center`、`app-builder`、`sandbox-manager` 或应用 ID。文件写仓库内的相对路径，只能是 `server/skynet_base/src`、`server/platform_sdk/src` 或该节点项目 `src` 下、容器里已有的 Lua 文件。脚本先校验全部文件并备份 Pod 里的原文件，再用 `kubectl cp` 拷入目标容器（拷入的文件统一改为所有用户可读，非 root 运行的应用也能加载），随后单次进入容器写入请求文件并等待节点回写结果。全部生效时打印「已生效」。

没有全部生效时，命令打印原因并以非 0 退出，同时恢复容器里的原文件，坏文件不会留到下次重启。请求被节点拒绝时（文件不支持热修、语法预检查失败、节点正在关闭），各服务没有变化，只恢复文件；派发后出现运行错误或部分服务更新失败时，脚本再发一次热修，把已更新的服务换回原代码；这次也失败会提示查看节点日志，必要时重启该 Pod。等待结果超时不做恢复，需要按节点日志处理。

拷入的文件保存在当前 Pod 容器的可写层。Pod 被重建后恢复镜像中的源码，例如 `control.sh stop` 后重新启动，或在应用中心重新启用、升级应用。所以同一修改要随后发布新镜像。「关于」中的构建短码仍是镜像的，热修记录见节点日志中的 `answer_hotfix_request`。

在线与本地集群统一通过上述 `control.sh hotfix`（节点控制文件 `skynet-hotfix`）触发批次热修；在启用了 `skynet_console` 的测试容器中，也可通过 `inject <addr> <file>` 向指定实例注入 Lua 脚本（例如 `inject .main <script>`）执行验证或调试。

热修日志由节点汇总，包含实际更新文件、失败实例或部分更新结果。批次预检查、回滚和稳定方法表机制见
[网关架构](architecture/AGENT_GATEWAY.md#服务生命周期)。

## 测试与验收

命令、适用平台和交付要求见[验收手册](ACCEPTANCE.md)。
