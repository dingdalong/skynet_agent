# Skynet Agent

基于 Skynet 与 Lua 的 Agent 服务端，搭配 Astryx 工作区与独立 Web 子应用。
客户端提供桌面、Dock、设置、Agent 对话、后台与双应用分屏。
Agent 支持会话恢复、流式消息、模型选择、取消、失败重试及服务器工具记录（含隔离 Playwright 浏览器验收工具）。
服务端保留多会话、流式对话、模型选择、工具执行与权限管理能力。

项目尚未发布。服务端使用密码认证，按系统角色和应用管理权限控制访问。
账号、应用目录以及 Agent 聊天记录和偏好保存在 MongoDB，登录会话保存在 Gateway 内存。
项目文件保存在服务端工作卷。
客户端支持 macOS、iPhone/iPad 模拟器和 Linux Chromium Web，真机与发行签名另行验收。

## 快速开始

在 macOS 或 Linux 上准备 Make、Docker、Buildx 和 Compose v2。在 Mac 构建原生 App 还需 Node.js、pnpm 和完整 Xcode。详见[开发指南](docs/DEVELOPMENT.md)。

```bash
git clone --recurse-submodules git@github.com:dingdalong/skynet_agent.git
cd skynet_agent
make install
make check
```

使用本机网关时，在仓库根目录启动服务端并提交 Agent 镜像。

```bash
./server/start.sh
# 首次部署 Agent 时提交本地镜像，命令会返回申请编号
./server/app_center/appctl submit --app-id agent --name Agent --image skynet-agent-app:local
```

正式部署前将 `compose.yaml` 中的 `SKYNET_CFG_CHANNEL` 改为 `release`，并在启动环境中导出自己的 `MONGO_ROOT_PASSWORD`。已有 MongoDB 数据卷须使用原口令。

在另一终端运行 `make dev`。Mac 打开原生客户端，Linux 使用 Chromium 打开命令打印的本机 Web 地址，默认是 `http://127.0.0.1:18788`。
原生端的本机默认网关是 `ws://127.0.0.1:18787/agent`。Web 固定使用页面同源的 `/agent`，只需填写账号和密码。Agent 自动使用这份身份。
网关尚未初始化时，按[首次创建账号](docs/DEVELOPMENT.md#首次创建账号)从 Gateway 日志获取注册 key，注册首个超级管理员。
用该账号打开「应用中心 → 服务管理」，批准待审的 Agent 申请。状态变为「运行中」后，由 Agent 管理员在「Agent 设置 → 模型服务」保存服务地址、API Key 和模型清单。其他用户点击「刷新模型」即可开始对话。
空库启动时，MongoDB、App Center、Gateway 和 Web 会启动，Agent 尚未运行。应用目录、审批和期望启停状态保存在 MongoDB 中，重启会恢复之前的选择。其他应用使用相同的提交流程，见[接入新应用](docs/DEVELOPMENT.md#接入新应用)。
服务管理使用 `./server/control.sh status|stop|force-stop`，不停服热修使用 `./server/control.sh hotfix`。macOS 客户端通过系统菜单或 `⌘Q` 退出。
连接配置、权限范围与恢复规则见 [Agent 客户端](docs/architecture/CLIENT_AGENT.md)。
`make build` 构建服务端及当前平台的默认客户端。Mac 生成原生 App，Linux 生成 `client/dist/web`，供 Chromium 使用。
在 Linux 上开发、从 Mac 连接网关，见[跨环境开发](docs/DEVELOPMENT.md#跨环境开发)。
运行 iOS 使用 `make install PLATFORM=ios`、`make dev PLATFORM=ios`；
指定 iPad、归档及能力边界见[平台接入](docs/architecture/CLIENT_PLATFORMS.md)。

## 文档

- [开发指南](docs/DEVELOPMENT.md)：环境、运行、构建、测试与服务管理。
- [验收手册](docs/ACCEPTANCE.md)：回归命令、日常与独立部署验收、测试资源回收和交付报告。
- [配置说明](docs/CONFIGURATION.md)：渠道、模型、工具权限与偏好。
- [客户端运行时](docs/architecture/CLIENT_RUNTIME.md)：表现分离、Actor、生命周期与并发规则。
- [网关架构](docs/architecture/AGENT_GATEWAY.md)：服务、会话、协议与工具执行。
- [客户端设计规范](docs/design/CLIENT_DESIGN.md)：Astryx 主题、工作区分屏与多平台交互。
- [客户端开发](client/README.md)：宿主、独立应用包与构建入口。
- [仓库公共规范](AGENTS.md)：公共约束与分层阅读入口。
- [编码与协作规范](编码与协作规范.md)：公共开发约定与验收要求。
- [客户端规范](client/AGENTS.md)：客户端架构、编码与调用约定入口。
- [服务端规范](server/AGENTS.md)：服务端架构、编码与请求分发约定入口。

更多专题见[文档索引](docs/README.md)。

## 许可证

[MIT](LICENSE)
