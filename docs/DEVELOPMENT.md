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
| `server/app_builder` | 独立的 App Builder 项目（单向零管理员凭据 `build_from_git`：校 `main` 祖先、封闭 `git-sandbox` 编译与两步独立 `crane` 推镜 Gitea） |
| `server/sandbox_manager` | 独立的 Sandbox Manager 项目（平台沙盒 Pod 调度、策略对账与流式帧代理） |
| `server/agent` | 独立的 Agent 项目（对话、工具运行时、裸仓 `git bundle` 同步、专属 `@ai_reviewer` 审查服务与隔离沙盒/浏览器镜像） |
| `deploy/k8s` | Kubernetes Kustomize 部署清单（`base`、`components/{builtin-mongodb,builtin-gitea,local-entry}` 与 `overlays/{local,external-local}`） |
| `deploy/setup-ui` | 宿主机一次性本地网页安装向导（`./server/setup-ui.sh`，零 npm 依赖，仅监听 `127.0.0.1`） |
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

启动源码副本前核对 `APP_PROJECT`、端口与 Kubernetes `kubectl` 当前上下文；若在独立 Git worktree 中经本地 `file://` 镜像初始化嵌套子模块，执行 `git -c protocol.file.allow=always submodule update --init --recursive`。
macOS 复制工具可能在 Linux 上留下 `._*` 元数据文件，格式化和 Docker 构建会忽略它们，无需先清理。

Linux 上直接运行 `make build`、`make check` 和 `make -C server test-integration`。这些命令不使用复制过来的 Mac 二进制、Node 依赖或 CMake 缓存。首次构建需要联网，并默认使用 Docker 的本机架构。Web 构建整份更新 `client/dist/web`，已有苹果 App 和归档不受影响。Linux 默认的 `make check` 也会运行 Chromium 夹具。服务端单节点集成测试由 Docker 启动独立 MongoDB，带库集成通过共享该 MongoDB 容器回环隔离固定端口并支持并发运行，结束时回收测试容器与卷；跨应用与沙盒验收运行在 `k3s` 集群的独立项目双 Namespace 中。

在 Linux 运行 `./server/start.sh` 后，可以在 Mac 执行 `ssh -N -L 127.0.0.1:28787:127.0.0.1:18787 user@linux-host`，再用 Mac 客户端连接 `127.0.0.1:28787`。Gateway 不需要改成对外监听。MongoDB 数据存放在 K8s PVC 中，不会随项目目录复制。

## 查看和发布版本

登录后打开「设置 → 关于」。第一组显示宿主客户端（`Skynet Agent`）与本次登录的 `Gateway` 发布号，下面按子应用列出本机客户端与 App Center 确认在线的服务端发布号，并保留「本机内置 / 未在线 / 未上报 / 检查失败」等状态区分。日常界面与一键复制的版本信息仅展示发布号（客户端取 `version`，服务端仅在展示边界去掉 `stamp-version.sh` 末尾的 `+12 位十六进制` 摘要后缀，保留预发布标识），不改变线上原值、包摘要与升级判定。客户端与服务端独立发布，版本号可以不同。

排障需要核对完整 `发布号+构建短码` 或包摘要时，通过以下位置获取：

- **客户端宿主日志**：Web 宿主控制台（`[web-host] versions.*`）与 Apple 宿主系统日志（`subsystem=app.skynet.agent, category=HostCore`）会在初始化、登录连接、查询在线版本以及应用安装/更新/卸载节点记录宿主、Gateway 与各应用的完整 `发布号+构建短码` 与包摘要，不额外拉取目录，也不记录用户输入或凭据。
- **应用中心服务管理**：运维在「应用中心 → 服务管理」核对待审与已批准的镜像、`@sha256` 镜像摘要与客户端包摘要。
- **服务端构建与热修日志**：容器内 `VERSION` 与节点日志保留完整的 `发布号+12 位短码`，热修记录见节点日志中的 `answer_hotfix_request`。

版本维护规则：

- 宿主发布号维护在 `client/apps/host/package.json`，macOS、iOS 和 Web 共用。构建时根据宿主代码、工作区和网关协议生成短码。
- 子应用客户端的发布号维护在各自的 `manifest.json`。宿主从已安装清单及其中的文件摘要识别具体构建，同发布号不同包在应用中心标注「有新构建」。
- 服务端各项目在根目录维护自己的 `VERSION`（如 `server/gateway/VERSION`、`server/app_center/VERSION`、`server/agent/VERSION`）。新应用镜像在复制完代码后调用 `../skynet_base/deploy/stamp-version.sh VERSION`，将本镜像中项目文件的摘要追加到发布号。
- 发布号 `x.y.z` 按产品变更的性质递增：大版本变化升 `x`，新功能升 `y`，现有功能的优化、调整和修复升 `z`。升高一位时将后面的位归零。只调整实际受影响的组件。

## 服务管理

Chromium Web 开发入口使用 `make dev PLATFORM=web`，在浏览器打开它打印的实际页面地址。`server/start.sh` 启动后内置 Agent 会通过 `platform_apps` 自动入驻并上线；首次部署直接打开 Web [首次创建账号](#首次创建账号)，登录即可配置模型服务并使用 Agent。

Web 启动、状态检查、停止与真实验收沿用平台的 `APP_PROJECT`。单独停止本地代理可执行 `kubectl -n <project>-core scale deploy/web-client --replicas=0`；`./server/control.sh stop` 停止同一项目的整套服务。通过 SSH 访问时转发启动命令打印的 Web 页面端口（支持本地不同端口转发，例如 `28788 -> 18788`），浏览器会经该端口代理连接 Gateway。本机 Web 正式入口统一使用 `http://localhost:<端口>/`（输入 `http://127.0.0.1:<端口>/` 会 302 跳转至同端口 `localhost`），各本机端口通过 `skynet_session_v1_<端口>` Cookie 防止同浏览器多实例相互覆盖。

```bash
./server/control.sh status
./server/control.sh stop
./server/control.sh force-stop
./server/control.sh hotfix <gateway|app-center|sandbox-manager|平台应用ID> <源码文件>...
```

`hotfix` 的用法见[不停服热修](#不停服热修)。

`./server/start.sh`（或通过一次性网页向导 `./server/setup-ui.sh` 经 `server/deploy/deploy-lock.sh` 宿主机项目互斥锁与父子管道两阶段交接拉起）构建并推送平台、`skynet-platform-sdk-app` 业务底座、`app-builder`（含离线前端编译工具链与扩展 `git-sandbox`）与 Agent 镜像至本地基础镜像仓；直接运行 `./server/start.sh` 不等待向导信号，整份清单一次应用。`setup-ui.sh`、`start.sh` 与 `control.sh stop|force-stop|hotfix` 按规范项目名共享固定在 `/tmp/skynet-deploy-locks-<uid>` 下的本机原子互斥锁（不随终端 `TMPDIR` 漂移），仅锁所有者可释放，释放失败会明确告警并以非零退出；`control.sh status` 保持只读可用。

在 `local` 模式下于 `<project>-core` 按“已存在不覆盖”生成随机 `skynet-cluster-key`、`skynet-mongo-config` 与 `skynet-gitea-admin` Secret 并拉起内置 MongoDB 与 Gitea，在 `external-local` 模式下校验外部 Secret、清理旧内置工作负载（保留旧 PVC）并按稳定 CIDR 同步出网策略，按序部署全部核心工作负载与本机回环入口 `local-entry` 并等待就绪（各核心工作负载、会话库与应用记录恢复机制见[服务生命周期](architecture/AGENT_GATEWAY.md#服务生命周期)与[配置说明](CONFIGURATION.md#应用部署清单与双槽编排)）。

**向导维护、取消与异常中断处理**：
- 若原有 `local-entry` 正在运行（`replicas > 0`），向导在锁获取前即接管 `SIGINT`/`SIGTERM`，终端确认后会复核集群 UID、入口 UID、规格与资源版本并带 `--current-replicas` / `--resource-version` 前提暂停入口、保存回执；原先已停（`replicas = 0`）则保持停止，绝不擅自扩容。
- 启动脚本在独立进程组中运行：写入正式配置前，网页取消或 `Ctrl+C` 会终止整组脚本及构建派生进程，并在核实对象 UID、规格代次与 `replicas = 0` 后带最新资源版本前提恢复原入口；写入决定一旦做出，拒绝网页取消，终端信号会等待在途脚本安全结束且绝不自动恢复旧入口。关闭浏览器标签页仅停止该连接推送，已提交任务继续执行，终端输出脱敏结果并可靠释放互斥锁。
- 若暂停时缩放回执丢失（单凭 `replicas = 0` 无法证明由本次暂停）、恢复前检测到外部规格或副本变更，或无法确认子进程组已停止，向导绝不强制扩容或抢锁：其中子进程未确认停止时会保留互斥锁并输出进程与锁目录核查步骤，写入后失败会列出已完成与未完成步骤并要求人工核对 Secret、部署文件与 Pod 日志后再决定下一步。

### 内置双卷离线恢复与半写入排查

由 `local` 切往 `external-local` 时，向导会先备份并核实 `skynet-mongo-config-builtin-backup` 与 `skynet-gitea-admin-builtin-backup`（在注解中记录原项目名、PVC 名与 PVC UID），随后停用内置 `mongodb` 与 `gitea` 工作负载并保留两块原卷（`mongo-data-mongodb-0` 与 `gitea-data-gitea-0`）。外部模式普通重配与重启不会覆盖备份或清理已恢复的内置工作负载。

当需要从 `external-local` 切回保留的内置服务，而向导提示 `BUILTIN_SERVICES_OFFLINE` 时，可选择先取消并恢复外部入口，或按以下步骤人工只读拉起原内置双服务供向导核实（**全程不修改外部活动 Secret `skynet-mongo-config` / `skynet-gitea-admin`**，禁止自动挂载、清卷或借首次注册绕过）：

1. **备份并核对双卷与备份身份**（将 `<core_ns>`、`<project>` 与 `<ctx>` 替换为实际目标）：
   ```bash
   kubectl --context <ctx> -n <core_ns> get pvc mongo-data-mongodb-0 gitea-data-gitea-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,UID:.metadata.uid,VOLUME:.spec.volumeName
   kubectl --context <ctx> -n <core_ns> get secret skynet-mongo-config-builtin-backup skynet-gitea-admin-builtin-backup -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.annotations.skynet\.io/backup-project}{"\t"}{.metadata.annotations.skynet\.io/backup-pvc-name}{"\t"}{.metadata.annotations.skynet\.io/backup-pvc-uid}{"\n"}{end}'
   kubectl --context <ctx> -n <core_ns> get pod -o wide  # 确认没有任何 Pod 正在挂载上述两块 PVC（独占挂载）
   ```
   确认两块 PVC 均为 `Bound` 且 UID 与两份备份注解中的 `skynet.io/backup-pvc-uid` 完全一致；切回前建议先对宿主机存储目录做一次冷备份。

2. **使用备份 Secret 临时拉起受限双服务（禁初始化 / 禁建账号 / 禁迁移）**：
   保持 `selector`、`serviceName` 与 `volumeClaimTemplates` 与 [内置 MongoDB 清单](../deploy/k8s/components/builtin-mongodb/mongodb.yaml)、[内置 Gitea 清单](../deploy/k8s/components/builtin-gitea/gitea.yaml)完全一致（以便向导通过后由正式清单原地接管），但挂载 `*-builtin-backup` Secret，并在启动命令中**拒绝空卷初始化、拒绝 `gitea migrate` 与 `admin user create`**：
   - MongoDB 临时核验 StatefulSet：启动前校验 `test -f /data/db/WiredTiger || exit 1` 后直接 `exec mongod --auth --bind_ip_all`，不传 `MONGO_INITDB_ROOT_*`；配合 `Service/mongodb` 与受限 `NetworkPolicy/mongodb-ingress`（仅放行 `skynet.io/setup-probe: "true"`）。
   - Gitea 临时核验 StatefulSet：挂载 `skynet-gitea-admin-builtin-backup`，启动命令仅校验 `test -f "${GITEA_APP_INI}" && test -f "${GITEA__database__PATH}" || exit 1` 后直接 `exec /usr/local/bin/gitea -c "${GITEA_APP_INI}" web`（跳过 `docker-setup.sh`、`migrate` 与 `admin user create`）；配合 `Service/gitea` 与 `NetworkPolicy/gitea-ingress`（不开放额外端口，向导仅通过 `kubectl exec -i gitea-0` 在 Pod 内部回环只读校验）。

3. **等待就绪并重跑向导完成切换**：
   确认 `mongodb-0` 与 `gitea-0` 均 `Ready` 且挂载原卷后，重新运行 `./server/setup-ui.sh`，在选择页点击「验证并继续」完成内置 MongoDB 与 Gitea 双端只读核验，核对差异确认后即由正式清单原地接管并恢复活动 Secret。

4. **若决定放弃切回并保持外部模式**：
   停用并删除本次人工拉起的临时 `statefulset/gitea`、`service/gitea`、`networkpolicy/gitea-ingress`、`statefulset/mongodb`、`service/mongodb`、`networkpolicy/mongodb-ingress`（**切勿删除两块 PVC 与两份 `*-builtin-backup` Secret**），然后继续使用外部模式。

**写入中途失败（半写入）核查清单**：
若在备份、替换 Secret、同步 `platform_settings` 或保存部署文件之间中断，按终端列出的已完成与未完成步骤逐项核对后再重开向导（不自动续写或回滚）：
- 两份活动 Secret：`kubectl --context <ctx> -n <core_ns> get secret skynet-mongo-config skynet-gitea-admin -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.resourceVersion}{"\n"}{end}'`
- 两份备份 Secret 与两块 PVC：`skynet-mongo-config-builtin-backup`、`skynet-gitea-admin-builtin-backup`、`mongo-data-mongodb-0`、`gitea-data-gitea-0`
- 部署文件（`DEPLOY_ENV_FILE`）中的 `DEPLOY_MODE`、`DEPLOY_CLUSTER_UID` 与三端口
- 核心服务配置版本：`kubectl --context <ctx> -n <core_ns> get deploy app-center app-builder gateway -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.template.metadata.annotations.skynet\.io/infra-secret-rv}{"\n"}{end}'`（若仅此注解与两份 Secret 版本不一致，切勿手工补丁注解，应先确认实际目标后经 `./server/setup-ui.sh` 重新核验部署）
- 外部模式下的 `skynet_agent.platform_settings`（`_id = "gitea_admin_creds"`）是否与当前外部 Gitea 凭据一致。

单独重启或重建 Gateway Pod 会断开现有 WebSocket 连接，但已落盘的登录会话仍然有效，客户端会自动免登录重连（`web-client` 经 CoreDNS 动态解析无需重启），运行中的 Agent 也不会因此停止。Agent 重启会中断在途任务，用户再次访问时恢复已保存的历史，不自动续跑任务。

`stop` 分四步有序停服：先停入口、`app-builder`、`sandbox-manager` 与 `app-center`（在 `app-center` 90 秒宽限期且 Gateway 与 MongoDB 在线的窗口内尽量排空并缩容应用），随后兜底缩容剩余应用并清理残留沙盒，再依次停止 Gateway 与 MongoDB（全程保留 PVC 与 Secret 数据）。
`force-stop` 强制缩容并删除本项目运行中的 Pod。使用自定义 `APP_PROJECT` 时，管理命令使用相同的项目前缀。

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
- **下架**经管理员核对应用生命周期标识（`expected_lifecycle_id`）并二次强确认后彻底清理：排空并删除正式槽与测试槽关联的 Deployment、Service、Secret、NetworkPolicy、沙盒 Pod 与 PVC、撤销账号并删除正式库与测试库、删除对应 Gitea 源码仓库、OCI 镜像包与单仓机器人、清空正式参数与独立测试参数（含密钥），并同步清除立项状态、测试资源额度与所有用户的该应用管理员权限（同时吊销相关测试会话）。重新立项与上架批准后会分配全新随机 `lifecycle_id`、新仓库、全新空库与新 PVC。

Agent 的沙盒服务和临时容器如何协作，见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

### 验证日常 Agent 版本

按[验收手册](ACCEPTANCE.md#5-agent-交付)核对镜像并完成实际界面验收。

## 接入新应用

新应用的目录布局、三检规范以及平台配置入口见 [通用底座使用指南](../server/skynet_base/README.md) 与 [平台扩展层说明](../server/platform_sdk/README.md)（`/opt/skynet/deploy.json` 字段与双槽配额规范见[配置说明](CONFIGURATION.md#应用部署清单与双槽编排)）。所有独立业务应用统一经以下平台闭环交付：

1. **立项审批与仓库分配（双入口同通道）**：在「应用中心 → 服务管理 → 新建应用」填写 `app_id`、名称与简介，或由 Agent 调用 `deploy_test_app` 自动触发立项申请（同一待审申请幂等复用）。批准立项后，App Center 自动授予申请人该应用管理员权限，并在 Gitea 专属私有组织中幂等创建应用仓库、开启 `main` 分支保护（禁止强推与删分支）及签发单仓读写机器人（`bot-<inst>-<app_hash>`）。
2. **工作区裸仓 `git bundle` 同步与离线自检**：沙盒全程不持有 Git 凭据且无法访问 Gitea；Agent 通过受控工具 `app_repo(clone|pull|push)` 由主容器经 `agent_filesystem`（`O_NOFOLLOW`）与私有临时 `--bare` 裸仓在 `git-sandbox` 内校验解包 `<= 512 MiB` 的全量 `HEAD` bundle，仅同步受保护 `main` 分支；工作区内用 `skynet-app init` / `skynet-app check` 完成离线脚手架与自检。
3. **单向零管理员凭据封闭构建、测试额度审批与测试槽验证**：Agent 校验工作区干净后提交 40 位 `commit_sha` 调用 `deploy_test_app`（用户等待上限 `480s`），由 App Center 单向调用内部集群口 `18096` 的 `App Builder`：以单仓机器人拉取 `main` 并校验 `git merge-base --is-ancestor` → 复用共享 `platform.app_source_filter` 拦截夹带与软链 → 预检测试槽额度（超默认基线即直返 `quota_exceeded`，由 App Center 统一创建 `test_quota` 申请单）→ 在扩展 `git-sandbox`（0 TCP、零凭据环境）内完成 Lua/Proto 校验与封闭前端编译 → 通过两步独立 `crane`（平台基础仓读 + `bot-push-<inst>` 推送至 Gitea OCI Registry）产出不可变 `@sha256` 摘要并落盘测试槽；旧测试槽镜像在失去全部引用后精准单点回收。应用管理员可在应用中心「隔离测试槽」详情点击「运行 AI 审查」经 Agent 专属 `@ai_reviewer` 裸仓直读 Gitea 源码完成全栈安全预检（增量或 `<= 100 KiB × 8` 分批），并通过「打开测试版」（`apps.openTest`）在独立测试子域验证。
4. **晋升正式发布审批**：AI 审查通过后调用 `submit_release` 提交待审申请（直接复用测试槽同三元组 `(commit_sha, image_id@sha256, reviewed_name)` 的可信报告，无需管理员重跑）。管理员在「应用中心 → 服务管理」核对提交哈希、审查模式/差异摘要、镜像摘要与 6 项上架展示资料后批准上线；首次获批分配正式专属库和账号并默认启用，后续升级沿用正式库、PVC 与既有参数（内部编排、不可变哈希 Secret 与建库机制见[节点编排与数据库分配](architecture/AGENT_GATEWAY.md#节点编排与数据库分配)）。

如需同时分发客户端，将编译后的 `.skapp` 目录放入归档的 `client/`（叠层映射到镜像 `/opt/skynet/client/`），确保对应位置直接包含 `manifest.json`。包 ID 和名称必须与申请一致。镜像仍需包含会按协议注册的服务。清单上限为 64 KiB，单文件上限为 16 MiB，整包上限为 64 MiB。完整清单摘要用于下载与包校验，前 12 位作为构建短码记录在宿主日志与服务管理详情中（「设置 → 关于」界面仅展示发布号）。
构建器与 App Center 按宿主的安装规则校验：`actions`、`files` 和 `sessionDefaults` 须为 JSON 对象，动作 schema 使用宿主支持的封闭子集。包内路径只用字母、数字和 `._@+~-`，忽略大小写后不能重名，也不能与目录同名。

分发与安全边界的回归由 `make check-full` 覆盖：服务端离线单元测试完整覆盖构建器、客户端包格式与大小校验、双槽与测试会话规则，K8s 验收在独立双 Namespace 项目中经真实 `App Builder` 验证双入口立项、票据防重放、非平台应用拒访、代表性非法包拒绝且暂存目录零残留、双槽隔离与测试槽日志权限、目录分页、重启后的包保留、固定 192 KiB 分块下载完整文件、按 [wire.json](../common/proto/wire.json) 边界的直发与透明分片重组，以及 VAP 准入拦截、全出网 `NetworkPolicy`、浏览器沙盒 `internalTargets: ["platform_web"]` 仅放行测试子域并阻断主域、Landlock ABI 6、Gateway 重建无重启恢复和真实 Chromium Web 宿主动态获取/运行/升级/卸载与 `apps.openTest` 测试子域隔离验收。Mac 原生集成与 Web Chromium 夹具另外覆盖获取、更新、卸载重装、`apps.openTest` 宿主边界、超时与中途退出不提交，以及跨分发来源被拒。界面验收用 `make macos-test-app` 或 Web 客户端连接日常 Gateway，在「应用中心」获取、更新、打开测试版和卸载应用，在「服务管理」核对立项与发布审批记录，「设置 → 应用」只读查看。iOS 只验证浏览、隐藏「打开测试版」入口和无法动态安装的说明。

停用、下架与数据保留规则见[停用与下架](#停用与下架)，编排与路由握手内部机制见[节点编排与数据库分配](architecture/AGENT_GATEWAY.md#节点编排与数据库分配)。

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

目标仅支持可写根文件系统的平台节点（`gateway`、`app-center`、`sandbox-manager`）与平台应用（如 `agent`）；启用只读根文件系统（`readOnlyRootFilesystem: true`）的 `app-builder` 与非平台独立业务应用不支持 `control.sh hotfix`，需通过重新构建或发版更新。文件写仓库内的相对路径，只能是 `server/skynet_base/src`、`server/platform_sdk/src` 或该节点项目 `src` 下、容器里已有的 Lua 文件。脚本先校验全部文件并备份 Pod 里的原文件，再用 `kubectl cp` 拷入目标容器（拷入的文件统一改为所有用户可读，非 root 运行的应用也能加载），随后单次进入容器写入请求文件并等待节点回写结果。全部生效时打印「已生效」。

没有全部生效时，命令打印原因并以非 0 退出，同时恢复容器里的原文件，坏文件不会留到下次重启。请求被节点拒绝时（文件不支持热修、语法预检查失败、节点正在关闭），各服务没有变化，只恢复文件；派发后出现运行错误或部分服务更新失败时，脚本再发一次热修，把已更新的服务换回原代码；这次也失败会提示查看节点日志，必要时重启该 Pod。等待结果超时不做恢复，需要按节点日志处理。

拷入的文件保存在当前 Pod 容器的可写层。Pod 被重建后恢复镜像中的源码，例如 `control.sh stop` 后重新启动，或在应用中心重新启用、升级应用。所以同一修改要随后发布新镜像。镜像构建短码（记录在容器 `VERSION` 与宿主/节点日志中）保持不变，热修记录见节点日志中的 `answer_hotfix_request`。

在线与本地集群统一通过上述 `control.sh hotfix`（节点控制文件 `skynet-hotfix`）触发批次热修；在启用了 `skynet_console` 的测试容器中，也可通过 `inject <addr> <file>` 向指定实例注入 Lua 脚本（例如 `inject .main <script>`）执行验证或调试。

热修日志由节点汇总，包含实际更新文件、失败实例或部分更新结果。批次预检查、回滚和稳定方法表机制见
[网关架构](architecture/AGENT_GATEWAY.md#服务生命周期)。

## 测试与验收

命令、适用平台和交付要求见[验收手册](ACCEPTANCE.md)。
