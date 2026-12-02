# 开发指南

首次启动见[项目首页](../README.md#快速开始)，服务端配置见[配置说明](CONFIGURATION.md)。
除特别说明外，命令均在项目根目录执行。

## 环境准备

| 依赖 | 用途 |
| --- | --- |
| Git 与 GitHub SSH | 仓库及子模块 |
| Make、Docker Engine、Buildx 与 Compose v2 | 构建、排版和检查两端共享代码。运行 Agent 或真实网关验收须使用支持 API 1.47 的 Docker Engine。Skynet 节点使用 host 网络，Docker Desktop 需启用 host networking。 |
| 完整 Xcode、macOS/iOS SDK、Node.js 与 pnpm | Mac 上构建、签名和测试苹果宿主，用 Xcode 自带的 swift-format 排版和检查 Swift |
| C 编译器、归档工具、OpenSSL 开发文件 | 可选的宿主原生 Skynet、Lua C 模块和公共 C 核心构建 |

已有仓库补齐子模块：`git submodule update --init --recursive`。
应用中心、项目执行器和 Agent 使用 `server/3rd/luaposix` 子模块。Docker 在禁网构建步骤中用仓库的 Lua 5.5 头文件编译所需的原生模块，并逐个验证加载。这个步骤只用本地源码和 Debian 构建镜像中的工具链。
macOS 可通过 Homebrew 安装 OpenSSL；服务端默认从 Homebrew 查找，其他位置可指定
`OPENSSL_PREFIX`，或 `OPENSSL_INCLUDE_DIR`、`OPENSSL_LIB_DIR`。
服务端容器内的 Busted 使用项目自带的 Lua 5.5。若要原生构建服务端，运行 `make -C server -f toolchain.mk build`。

Lua 和 proto 在容器内使用 LuaLS 与 clang-format 排版。工具的安装层不依赖项目源码，修改 Lua 或测试文件不需要重新下载工具。编辑器若要得到相同结果，使用相同的工具版本和项目的 `.editorconfig`。
服务端工具版本见[服务端 Dockerfile](../server/Dockerfile)。客户端容器的 Node.js 版本见[客户端 Dockerfile](../client/Dockerfile)，pnpm 版本见[客户端 package.json](../client/package.json)，也可运行 `make client-doctor` 查询客户端锁定的工具版本。Swift 排版使用本机 Xcode 自带的 swift-format。

原生 Linux 测试使用 autoconf、bubblewrap 和用户 namespace。Docker 中的 Agent 工作目录沙盒使用 Landlock，要求 Docker 的 Linux 内核支持 ABI 6 或更高版本。

## 目录与日常命令

| 目录 | 内容 |
| --- | --- |
| `client/apps/host` | 平台启动、原生视图接线、macOS 窗口与 iOS Scene |
| `client/native` | 公共 C++ 状态规则、苹果平台宿主资源与原生集成测试 |
| `client/builtins` | 设置、应用中心与 Agent 对话，各自包含清单、同步业务与 Web 表现 |
| `client/packages` | 共享 Web 工作区、宿主桥、契约、SDK 与令牌 |
| `client/tooling` | 构建、应用包模板、边界检查、原生和 Web 验收 |
| `server` | Skynet 服务端及 Lua 单元、网络集成与真实模型测试 |
| `common` | 公共协议、测试向量及 C 工具核心 |

运行 `make install` 预热开发镜像。在 Mac 上还会安装原生构建与测试要用的项目依赖。服务端测试复用容器内的 Skynet 与 Lua 库。
`make dev` 在 Linux 默认构建和启动 Chromium Web，在 Mac 默认构建并启动 macOS 客户端。修改源码后重新执行。Mac 菜单“工作空间 / 重新载入界面”
重新载入包内工作区页面，保留子应用、连接和原生宿主资源。
进入工作区前先在宿主登录可用网关。Agent 和应用中心复用本次登录的用户身份。
业务接入边界和并发模型见[客户端运行时](architecture/CLIENT_RUNTIME.md)。

服务端独立执行 `make -C server build` 与 `./server/start.sh`；模型密钥按配置文档准备。
修改公共 C 核心后重新构建并重启；Lua 的兼容方法修复可使用下文热更新。

`make client-build PLATFORM=macos` 构建 macOS App，`make build` 同时构建服务端镜像。
`make dev PLATFORM=macos` 是统一的开发入口；不指定 PLATFORM 时根据当前操作系统选择。
`make client-platforms` 查询可构建状态，`make client-doctor` 查询锁定版本与构建主机。
显式指定未接入的平台，或在 Linux 使用仅支持原生客户端的命令，会直接失败。Linux 默认用 `make build` 或 `make client-build` 导出 Web 产物到 `client/dist/web`。
Mac 构建、运行或测试原生 App 前，Make 会先从同一份 Docker 构建导出 `client/dist/workspace` 和 `client/dist/builtins`。源码不变时打包层复用 BuildKit 缓存。宿主用 `tar` 解包，保留镜像里的文件权限，不套用镜像的属主和属组。导出只替换这两份共享资源，不会改动源码、App、归档或宿主短码。
`make client-core-test` 在 Docker 中独立验证公共 C++ 核心。
支持矩阵及后续接入门槛见[客户端平台接入](architecture/CLIENT_PLATFORMS.md)。
macOS 产物位于 `client/dist/macos/Skynet Agent.app`。
本机构建使用 ad-hoc 签名，不启用要求 Team ID 的 Hardened Runtime 库校验。
正式分发需配置同一开发者身份签名宿主与嵌入引擎、启用 Hardened Runtime 并公证。

iPhone/iPad 使用 `make install PLATFORM=ios`、`make dev PLATFORM=ios`；
`SKYNET_IOS_DEVICE` 可指定模拟器名字或 UDID。`make client-build PLATFORM=ios`
输出通用模拟器包，`make client-archive PLATFORM=ios` 输出默认未签名真机归档。
签名、发行边界与移动端资源生命周期见平台接入文档。iOS 不安装动态包或执行手机本地开发工具。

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

源码副本需要单独准备 `server/.env` 才能启动日常服务。
macOS 复制工具可能在 Linux 上留下 `._*` 元数据文件，格式化和 Docker 构建会忽略它们，无需先清理。

Linux 上直接运行 `make build`、`make check` 和 `make -C server test-integration`。这些命令不使用复制过来的 Mac 二进制、Node 依赖或 CMake 缓存。首次构建需要联网，并默认使用 Docker 的本机架构。Web 构建整份更新 `client/dist/web`，已有苹果 App 和归档不受影响。Linux 默认的 `make check` 也会运行 Chromium 夹具。服务端集成测试由宿主启动独立的 MongoDB，结束时回收测试卷。
同一个 Docker 主机上的服务端集成测试请串行运行，因为网关探针使用固定测试端口。
运行 Agent 前可用 `docker version` 检查 Server 的 API 版本。如果发行版自带的 Docker 低于 1.47，可使用 [Docker 官方安装说明](https://docs.docker.com/engine/install/)。

在 Linux 运行 `./server/start.sh` 后，可以在 Mac 执行 `ssh -N -L 127.0.0.1:28787:127.0.0.1:18787 user@linux-host`，再用 Mac 客户端连接 `ws://127.0.0.1:28787/agent`。Gateway 不需要改成对外监听。MongoDB 数据存放在 Docker 卷中，不会随项目目录复制。

## 查看和发布版本

登录后打开「设置 → 关于」。第一组显示宿主安装包和本次登录的 Gateway，下面按应用列出本机安装包和 App Center 确认在线的服务端。排查问题时记录完整的 `发布号+构建短码`，同一发布号下也能区分本地修改后的构建。客户端与服务端独立发布，版本号可以不同。

- 宿主发布号维护在 `client/apps/host/package.json`，macOS 和 iOS 共用。构建时根据宿主代码、工作区和网关协议生成短码。
- 子应用客户端的发布号维护在各自的 `manifest.json`。宿主从已安装清单及其中的文件摘要识别具体构建。
- 服务端各自维护服务目录下的 `VERSION`。新应用镜像在复制完代码后按 `server/Dockerfile` 的 Agent 目标调用 `stamp-version.sh`，将本镜像中项目文件的摘要追加到发布号。原生源码运行读取目录中的发布号。
- 发布号 `x.y.z` 按产品变更的性质递增：大版本变化升 `x`，新功能升 `y`，现有功能的优化、调整和修复升 `z`。升高一位时将后面的位归零。只调整实际受影响的组件。服务更新仍走镜像审批流程，运维在应用中心的「服务管理」核对待审和已批准的镜像 ID。

## 服务管理

Chromium Web 开发入口使用 `make dev PLATFORM=web`，在浏览器打开它打印的实际页面地址。接入已有部署时，先确认 Agent 已批准并运行。首次部署可从 Web [首次创建账号](#首次创建账号)，再按[首次部署 Agent](#首次部署-agent)通过 Web 应用中心批准 Agent。

Web 启动、状态检查、停止与真实验收沿用 Gateway 的 `SKYNET_ENV_FILE` 和 `COMPOSE_PROJECT_NAME`。从仓库根目录运行 `docker compose --env-file "${SKYNET_ENV_FILE:-server/.env}" stop web-client` 只停止 Web；`./server/control.sh stop` 停止同一项目的整套服务。通过 SSH 访问时转发启动命令打印的 Web 页面端口，浏览器会经该端口代理连接 Gateway。

```bash
./server/control.sh status
./server/control.sh stop
./server/control.sh force-stop
```

`./server/start.sh` 构建 Agent 镜像，启动 MongoDB、App Center、Gateway 和回环 Web 服务。Web 在 Gateway 就绪后单独启动；Web 启动失败时脚本报错退出，Gateway 保持运行，原生客户端不受影响。每个 Skynet 节点启动本机的 `.database`。Gateway 的用户管理服务在 `skynet_agent.user_accounts` 中保存账号和权限，在内存中管理登录会话。App Center 从 `skynet_agent.app_center` 读取应用记录，按期望状态恢复应用。

单独重启 Gateway 会清除登录会话，用户需要重新登录，运行中的 Agent 不会因此停止。Agent 重启会中断在途任务，用户再次访问时恢复已保存的历史，不自动续跑任务。

`stop` 让 App Center 在 Gateway 在线期间排空应用，随后关闭 Gateway 并回收基础容器。应用数据和管理员设置保存在命名卷中。
`force-stop` 强制结束本项目容器。使用自定义 `COMPOSE_PROJECT_NAME` 时，管理命令使用相同的项目名。

日志输出取决于 `server/etc/config` 的 logger 配置；网关错误输出到 stdout/stderr。
启动和关闭的内部机制见[服务生命周期](architecture/AGENT_GATEWAY.md#服务生命周期)。

### 首次创建账号

首次启动后，用 `docker compose --env-file server/.env logs gateway` 查看日志中的「首次超管注册 key」。客户端检测到 Gateway 尚未初始化时会显示「注册账号」。填写用户名、密码和「超级管理员 key」即可。密码长度须为 6–256 个 UTF-8 字节。第一个注册成功的账号是超级管理员。未完成注册就重启时，以最新启动日志为准。

登录后在「设置 → 用户管理」管理账号。系统角色有普通用户、系统管理员和超级管理员。超级管理员可以调整系统角色、分配应用管理权限和开关公开注册。系统会保留至少一名超级管理员。系统管理员只能管理普通用户，可以创建普通账号并给这些账号授予应用管理权限。公开注册默认关闭。开启后，新用户可用用户名和密码自行注册。

应用管理权限单独授予。应用中心管理员负责应用审批和启停，Agent 管理员负责设置统一适用的云端存储上限，两项权限互不替代。超级管理员自动拥有两项权限。

### 首次部署 Agent

在部署机提交 Agent 镜像：

```sh
./server/appctl submit --app-id agent --name Agent --image skynet-agent-app:local
```

用拥有应用中心管理权限的账号登录，在「应用中心 → 服务管理」批准申请。Agent 容器启动并注册后，网关开始转发请求。重启时 App Center 根据 MongoDB 中的批准版本和期望启停状态恢复应用。

### 停用与下架

- **停用后再启用**沿用原库和工作卷。Agent 恢复已保存的会话历史，不续跑被中断的任务。
- **下架后再批准**会用新的空库。下架会结束在途任务、移除容器并撤销旧库账号，但保留旧库和工作卷。

Agent 的项目执行服务和临时容器如何协作，见[工具执行与权限](architecture/AGENT_GATEWAY.md#工具执行与权限)。

### 验证日常 Agent 版本

Agent 更新后运行 `make -C server test-live`。通过环境变量 `SKYNET_TEST_ADMIN_USERNAME`、`SKYNET_TEST_ADMIN_PASSWORD` 提供独立的应用中心管理员验收账号，通过 `SKYNET_TEST_USERNAME`、`SKYNET_TEST_PASSWORD` 提供独立的普通验收账号。它构建当前工作区的 Agent，连接当前 Compose 项目正在使用的 Gateway，列出本次构建、已批准、运行中的镜像 ID，以及待审申请编号和对应的镜像 ID。版本一致后，用普通验收账号打开会话、读取最近一页并请求更早的消息。首次没有历史时会用真实模型创建一轮样本，后续复用同一用户的数据。测试结束后服务继续运行。涉及模型调用时，用专用账号发送一条新消息验证本次版本。交付时记录实际 Gateway 地址、版本及客户端打开方式；完成手动验收后可用 `./server/control.sh stop` 停止日常服务。

完成 Agent 端到端验收还需执行 `make macos-test-app`，通过 Computer Use 直接打开 `client/test-artifacts/macos/skynet agent test.app`，登录上一步输出的 Gateway 地址并操作本次改动涉及的功能。例如验收历史分页时，选择有多页历史的专用测试账号，打开会话，确认首屏显示最近的消息，再向上翻到开头，核对更早的消息和分页终点。记录实际看到的结果。

要专门验证 Agent 重启前后的真实模型续聊，在仓库根目录执行 `server/tests/integration/live_smoke.sh`。该脚本使用独立的 Compose 项目和测试端口；结束时只清理本轮资源。

若本次镜像尚未提交，使用上面的 `appctl submit` 命令。若待审申请指向本次镜像，在应用中心批准它。若待审的是其他镜像，先核对那条申请的用途，再决定是否驳回。

## 接入新应用

在新镜像中复用 `server/Dockerfile` 的 `app` 阶段。外部项目可先在本仓库执行 `docker build -f server/Dockerfile --target app -t skynet-app-base .`，再以 `FROM skynet-app-base` 构建自己的镜像。
将 `.proto` 放在 `../common/proto/`，将应用入口放在 `src/service/app/<模块>/init.lua`。模块名取 `app_id` 并将连字符换成下划线。构建时运行 `bin/lua deploy/check_protocol.lua <app_id> <协议入口>`。
Actor 提供 `handle_request`、`disconnect`、`drain`，通知通过本节点的 `app_endpoint.publish` 发送。客户端应用用自己的描述建立编解码器。完整示例在 `server/tests/fixtures/echo/`。

在镜像中通过 `ENV APP_SCHEMA` 指定协议入口，可选 `APP_INSTANCES` 指定 Actor 数量。在运行 App Center 的部署机执行：

```sh
docker build -f server/Dockerfile --target echo-fixture -t skynet-echo:local .
./server/appctl submit --app-id echo --name Echo --image skynet-echo:local
```

命令返回申请编号。用应用中心管理员账号打开「应用中心 → 服务管理」，核对镜像、镜像 ID 和可选客户端包后批准或拒绝。首次获批时分配专属库和账号，默认启用。更新审批期间原版本继续服务，批准后沿用原库和之前的启停选择。

如需同时分发客户端，在构建应用镜像时把 `.skapp` 目录内容复制到 `/opt/skynet/client/`，确保对应位置直接包含 `manifest.json`。包 ID 和名称必须与申请一致。镜像仍需包含会按协议注册的服务。清单上限为 64 KiB，单文件上限为 16 MiB，整包上限为 64 MiB。完整清单摘要用于下载，前 12 位是界面显示的构建短码。
提交时按 macOS 宿主的安装规则校验：`actions`、`files` 和 `sessionDefaults` 须为 JSON 对象，动作 schema 使用宿主支持的封闭子集。包内路径只用字母、数字和 `._@+~-`，忽略大小写后不能重名，也不能与目录同名。

分发链路的回归由 `make check-full` 覆盖：Docker 验收在独立项目中把 Gateway 消息上限设为 64 KiB，校验各类无效包被拒绝且不留暂存目录、临时容器和匿名卷，并覆盖目录分页、重启后的包保留和按偏移下载完整文件。Mac 上的原生集成另外覆盖获取、更新、卸载重装、超时与中途退出不提交，以及跨分发来源被拒。界面验收用 `make macos-test-app` 连接日常 Gateway，在「应用中心」获取、更新和卸载测试应用，在「服务管理」核对审批记录，「设置 → 应用」只读查看。Web 与 iOS 只验证浏览和无法动态安装的说明。

停用、下架与数据保留规则见[停用与下架](#停用与下架)。

App Center 按已批准的镜像 ID 启动容器，并注入 `APP_ID` 和注册凭据。应用加载协议与 Actor 后在本机回环地址监听随机端口，向 App Center 的 Cluster 端口报到。握手通过后 Gateway 安装路由。已在运行的应用直接与 Gateway 通信。

## 热更新

热更新仅用于兼容的缺陷修复。新增功能、公开接口、配置、schema、持久数据格式、
第三方库与 C 模块变更通过重新构建或重启生效，完整编码约束见[服务端编码与协作规范](../server/编码与协作规范.md#热更新编码规范)。

`develop` 渠道在业务服务启动完成后监听该节点的 `src`。Compose 默认把源码打入镜像，本机源码改动需要重新构建对应镜像。使用源码绑定挂载的开发环境中，保存已有模块的兼容方法修改即可热修；
其他渠道不自动监听。启用监听器，以及新增或删除源码文件后，需要重启。

原生开发节点也可通过 Skynet `debug_console` 对指定实例手动发送模块名：

```text
dbgcmd .client_1 HOTFIX client client.user
```

目标使用以 `.` 开头的注册名或以 `:` 开头的数字地址。库文件映射到模块名，基础模块使用短名，
服务主体使用服务名，服务私有模块带服务名前缀，例如 `agent.handler`、`client.user`。手动命令只作用于指定 VM；
`skipped` 表示该 VM 未加载对应模块，不能据此判断其他实例已更新。

热修日志由节点汇总，包含实际更新文件、失败实例或部分更新结果。批次预检查、重试和稳定方法表机制见
[网关架构](architecture/AGENT_GATEWAY.md#服务生命周期)。

## 测试与验收

验收频率遵循[编码与协作规范](../编码与协作规范.md#测试用例)。

| 命令 | 覆盖 |
| --- | --- |
| `make format` | 格式化本次改动的自有 Lua、proto 和共享客户端源码，更新协议和令牌生成文件。Mac 另处理 Swift，Linux 跳过 Swift |
| `make format SCOPE=all` | 格式化全部共享源码，跳过第三方库和构建产物 |
| `make -C server check-format` | 检查服务端文件和公共协议的行尾格式，不覆盖仓库根目录或 `docs/` 下的文档 |
| `make check` | 自动格式化本次共享改动并运行两端基础检查。生成文件只检查，不重写。Mac 默认运行 Swift 与原生测试，Linux 默认运行 Chromium 夹具 |
| `make -C server check` | 服务端格式检查、容器内单元测试和集成测试 |
| `make client-check` | 格式、TypeScript、协议和令牌生成文件、导入边界、共享逻辑和 C++ 核心。Mac 另做 Swift 严格检查与原生测试 |
| `make client-test` | 实际 JSC 子进程、权限、更新、故障、任务与本地 WebSocket 生命周期。macOS 同时运行公共 C 核心测试 |
| `make client-test PLATFORM=ios` | 模拟器内独立 JSC VM、移动权限、前后台恢复与真实 WebKit 触控布局 |
| `make client-test PLATFORM=web` | 独立项目内的 Linux Chromium、夹具 Gateway、面板重载与登录恢复 |
| `make web-test-live` | 用 `SKYNET_TEST_USERNAME` 与 `SKYNET_TEST_PASSWORD` 在日常部署验收 Web 和真实模型 |
| `sh server/tests/integration/live_smoke.sh web` | 以空库和独立端口在 Web 注册、审批、创建普通账号，完成真实任务并验证恢复 |
| `make client-e2e` | 用独立 Compose 项目验证应用登记、请求与通知、协议冲突、停用和故障恢复 |
| `make macos-test-app` | 构建固定标识的 macOS 测试 App，供实际界面验收 |
| `make check-full` | 两个平台都运行基础回归、服务端集成及 Docker 跨应用验收。Mac 另运行原生集成，Linux 跳过 Swift 和原生测试 |
| `make -C server test-live` | 容器内的网关探针核对 Agent 镜像、登录和历史分页；界面步骤通过 Computer Use 执行 |
| `make build` | 构建服务端镜像和默认客户端。Mac 构建原生 App，Linux 导出 Web 产物 |

服务端集成覆盖 Protobuf 跨 VM、生命周期、RPC、管理命令、热修、工具进程与假模型网关。
运行 `make client-e2e` 做 Docker 跨应用验收。它使用开发镜像里的 Docker CLI、Compose、jq 和 OpenSSL，需要本地 Docker socket 和 host 网络，不依赖宿主安装这些工具或 Node.js。验收容器以宿主用户身份只读挂载仓库，使用独立的 Compose 项目和端口，结束时回收测试项目的容器和卷。
网络探针与 HTTP/SSE 假模型均使用 Lua，运行在独立 Skynet 进程，通过真实网络访问被测服务。
Shell 包装负责启动、日志与进程回收；自动热修测试只修改临时源码副本。
仅修改服务端测试或脚本时，验收相应服务端流程，无需运行客户端 E2E。
`make -C server test-probe-support` 单独验证探针的响应等待、超时恢复、断线与消息编号边界。
真实模型探针读取 `server/.env` 或 `SKYNET_ENV_FILE`，使用已有模型配置并产生实际用量。
缺少凭据、供应商失败或协议不兼容时明确失败，不回退假模型。

工作区 E2E 不代表真实聊天已验收。
连接生命周期测试使用独立回环 WebSocket 服务核对物理连接身份，不依赖真实模型。
Agent 业务按规范从页面连接真实网关、模型并检查结果页面。
其他平台首次支持时分别验收；共享界面的日常体验以 macOS App 为主。

同一客户端工作区的依赖安装和原生构建串行执行。
使用 `make macos-test-app` 构建的 `skynet agent test.app`，通过 Computer Use 验收工作区交互、WebView 和偏好持久化。
截图、性能报告与脱敏证据统一写入被忽略的 `client/test-artifacts/`，不维护像素基线。
