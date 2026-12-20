# 服务端开发规范

本文件及同目录配套文档补充[仓库公共规范](../AGENTS.md)，适用于服务端开发。
端内开发和验收查[编码与协作规范](编码与协作规范.md)相应章节。涉及登录、路由、数据库、Agent 处理器、LuaPOSIX 或 Skynet 等运行契约时查[隐式约定](隐式约定.md)。

## 项目边界与架构

- `server/` 下采用三层架构加领域环境层与跨节点测试目录：`skynet_base` 是跨项目通用的纯净 Skynet 底座（第 1 层预制基础镜像），`server/env` 是本仓服务端第 2 层领域预制环境镜像层（继承底座并冻结 `libarchive`、`kubectl`/`crane`、工作区系统包与 Playwright/Chromium），`platform_sdk` 是 `skynet_agent` 专属平台定制层，`gateway`、`app_center`、`app_builder`、`sandbox_manager`、`agent` 是五个互不依赖的独立项目（均强制零联网构建），`server/tests` 仅放跨节点平台测试；集群部署清单统一维护在仓库根目录的 `deploy/k8s/`（含 `base` 与 `overlays/local`）。
- 业务项目只能依赖 `platform_sdk`、`skynet_base` 与 `common`，禁止跨项目引用源码、配置、部署清单或协议。App Center 与 Sandbox Manager 均不包含任何具体应用的专属逻辑或清单；应用统一通过镜像内 `/opt/skynet/deploy.json` 声明受限主容器、运行参数与沙盒模板。
- 服务端基于 Skynet 框架，使用 Lua 5.5 开发，使用 Sumneko 风格为字段、函数、关键步骤补充中文注释。
- 通用底座编码模式、目录与配置红线、热更新约束及共享 SDK 能力地图统一维护在[通用底座使用指南](skynet_base/README.md)与 `server/skynet_base/docs/`（热修约束见[热更新编码规范](skynet_base/docs/patterns.md#五热更新编码规范)），本仓平台定制层能力见[平台扩展层说明](platform_sdk/README.md)（配合 [skynet-platform-sdk](../.agents/skills/skynet-platform-sdk/SKILL.md) 与 [skynet-base](skynet_base/.agents/skills/skynet-base/SKILL.md) Skill 按需查阅）。
- 服务生命周期、连接、会话与工具执行的架构见[网关架构](../docs/architecture/AGENT_GATEWAY.md)，
  环境与配置入口见[配置说明](../docs/CONFIGURATION.md)。
- 客户端接口开放和 handler 分发遵循本目录隐式约定，公共协议遵循仓库公共隐式约定。
