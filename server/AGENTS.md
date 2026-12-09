# 服务端开发规范

本文件及同目录配套文档补充[仓库公共规范](../AGENTS.md)，适用于服务端开发。
开始服务端任务前，一次性读取并遵循：

- [编码与协作规范.md](编码与协作规范.md)
- [隐式约定.md](隐式约定.md)

## 项目边界与架构

- `server/` 下分为五个目录加跨节点测试目录：`server_template` 是共享底座，`gateway`、`app_center`、`sandbox_manager`、`agent` 是四个互不依赖的独立项目，`server/tests` 仅放跨节点平台测试；集群部署清单统一维护在仓库根目录的 `deploy/k8s/`（含 `base` 与 `overlays/local`）。
- 业务项目只能依赖 `server_template` 与 `common`，禁止跨项目引用源码、配置、部署清单或协议。App Center 与 Sandbox Manager 均不包含任何具体应用的专属逻辑或清单；应用统一通过镜像内 `/opt/skynet/deploy.json` 声明受限主容器、运行参数与沙盒模板。
- 服务端基于 Skynet 框架，使用 Lua 5.5 开发，使用 Sumneko 风格为字段、函数、关键步骤补充中文注释。
- Lua 底座编码模式、目录与配置红线、热更新约束及共享 SDK 能力地图统一维护在[模板使用与部署指南](server_template/README.md)与 `server/server_template/docs/`（热修约束见[热更新编码规范](server_template/docs/patterns.md#五热更新编码规范)，配合 `skynet-server-template` Skill 按需查阅）。
- 服务生命周期、连接、会话与工具执行的架构见[网关架构](../docs/architecture/AGENT_GATEWAY.md)，
  环境与配置入口见[配置说明](../docs/CONFIGURATION.md)。
- 客户端接口开放和 handler 分发遵循本目录隐式约定，公共协议遵循仓库公共隐式约定。
