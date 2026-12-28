# Skynet Agent

一个支持多端访问的 AI Agent 工作台，集成了云端智能体对话、项目工作区、应用中心与多用户权限管理。

> 项目仍在开发阶段，尚未正式发布。

## 核心功能

- **云端 AI Agent**：支持多会话并行、实时流式回答、模型切换、取消与失败重试；按项目维护云端工作空间，可在服务端执行任务并查看完整操作记录。
- **多端工作台**：提供桌面、Dock、后台切换与双应用分屏体验，支持 macOS、Linux 浏览器以及 iPhone/iPad 模拟器。
- **应用中心与权限管理**：内置应用目录与服务启停审批，支持多用户体系及按应用独立分配管理权限。

## 快速开始

### 1. 准备环境

准备 Git、Make、Docker（含 Buildx）以及标准 Kubernetes 运行环境（本地推荐标准 `k3s` + `kubectl` + 本机私有镜像仓库）。在 macOS 上运行原生客户端还需 Node.js、pnpm 与完整 Xcode。

### 2. 获取代码并初始化

```bash
git clone --recurse-submodules git@github.com:dingdalong/skynet_agent.git
cd skynet_agent
make install
```

### 3. 启动服务端

推荐使用宿主机一次性本地网页向导 `./server/setup-ui.sh`（直接监听本机 Web 入口端口 `127.0.0.1:18788`，如需自定义可用 `WEB_CLIENT_PORT=19088 ./server/setup-ui.sh`）选择全套内置模式（`local`）或外部依赖模式（`external-local`）并完成引导部署；也可直接运行 `./server/start.sh` 以默认内置模式启动。首次部署时会在 `<project>-core` Namespace 中按“已存在不覆盖”原则自动生成 `skynet-cluster-key`、`skynet-mongo-config` 与 `skynet-gitea-admin` Secret，由 App Center、Gateway、App Builder 与内置 MongoDB/Gitea 统一只读挂载读取，无需手动配置密码环境变量。`Agent` 已通过 `APP_CENTER_PLATFORM_APPS` 声明为平台应用，启动时由 App Center 自动登记并批准上线。

- **本机安装与同端口交接**：运行 `./server/setup-ui.sh` 后，在浏览器打开终端输出的精确本机 IPv4 启动链接（`http://127.0.0.1:<端口>/#<启动凭据>`），首屏立即可见并显示内联环境检查进度。部署与就绪核验全部通过后，向导自动移交端口并跳转至 `http://localhost:<端口>/`（存在镜像转发缺失或临时资源清理等待处理告警时会暂停自动跳转并保留手动进入按钮），同时把目标项目、双命名空间、上下文与集群 UID 绑定写入 `DEPLOY_ENV_FILE`（日常默认 `server/.deploy.env`，自定义项目须指定独立文件路径）；新终端仅指定同一部署文件即可重启、查询和停止，切错集群或模式冲突会自动拦截。
- **维护、取消与关闭网页**：若目标项目的正式入口已在运行，终端会在核对集群与入口归属并获明确确认后才带版本前提暂停入口。单纯关闭网页不会撤销已提交任务或退出维护，终端仍会输出最终结果并在收尾后释放项目锁；写入正式配置前可点击「取消安装」或按 Ctrl+C 停止构建进程组并核实恢复原入口，已开始写入后不再接受取消或自动恢复。`./server/setup-ui.sh`、`./server/start.sh` 与 `./server/control.sh stop|force-stop|hotfix` 按规范项目名共享本机互斥锁，`./server/control.sh status` 始终保持只读可用。

```bash
./server/setup-ui.sh   # 推荐：本地网页向导选择内置或外部依赖模式并部署
# 或直接以默认内置模式启动（仅适用于全新内置安装或与当前集群一致的日常重启）：
./server/start.sh
```

### 4. 打开客户端并完成首次配置

在另一终端启动客户端：

```bash
make dev
```

- **打开方式**：macOS 会自动打开原生应用（默认本机地址 `127.0.0.1:18787`，远程直接填域名或 `https://` 地址）；Web 端统一访问 `http://localhost:18788/`（输入 `http://127.0.0.1:18788/` 会 302 跳转至同端口 `localhost`，无需填写服务器地址）。
- **注册首个管理员**：首次安装完成时向导终端会自动打印对应集群上下文与核心命名空间的取 key 命令（默认 `kubectl -n skynet-agent-core logs deploy/gateway`），在日志中查看本次启动的「首次超管注册 key」并在客户端完成注册；已初始化的环境不重复提示。
- **配置模型并开始使用**：Agent 启动后已自动处于「运行中」，在「Agent 设置 → 模型服务」填写服务地址、API Key 和模型清单。其他用户点击「刷新模型」即可开始对话，或由 Agent 协助开发、测试并提交上架新的独立业务应用。

### 5. 日常服务管理

```bash
./server/control.sh status      # 查看运行状态
./server/control.sh stop        # 正常停止服务
./server/control.sh force-stop  # 强制停止服务
```

## 文档

- 面向开发者的构建、测试、热修与新应用接入见[开发指南](docs/DEVELOPMENT.md)。
- 环境变量与部署项见[配置说明](docs/CONFIGURATION.md)。
- 通过同机反代或 Cloudflare Tunnel 开启外网 HTTPS 访问见[外网安全访问部署指南](docs/EXTERNAL_ACCESS.md)。
- 架构与更多专题见[文档索引](docs/README.md)。

## 许可证

[MIT](LICENSE)
