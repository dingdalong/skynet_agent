# 文档索引

首次了解和运行项目，请从[项目首页](../README.md)开始。

## 开发与配置

- [开发指南](DEVELOPMENT.md)：环境准备、开发运行、构建、测试、服务管理与热修操作。
- [验收手册](ACCEPTANCE.md)：回归命令、日常与独立部署验收、测试资源回收和交付报告。
- [配置说明](CONFIGURATION.md)：K8s 部署配置、环境变量、模型、工具权限和客户端连接。
- [外网安全访问部署指南](EXTERNAL_ACCESS.md)：通过同机第三方反代或 Cloudflare Tunnel 暴露单一 HTTPS 入口、真实 IP 限流与安全核对单。
- [独立子应用上架安全与质量规范](APP_RELEASE_SPEC.md)：独立业务子应用全生命周期准入、R1–R7 审查边界、盲区声明与人工终审原则。
- [编码与协作规范](../编码与协作规范.md)：计划展示格式、代码风格、审查细项和测试验收要求。
- [隐式约定](../隐式约定.md)：跨端命名、组件版本、公共协议与 Lua 枚举约定。
- [仓库公共规范](../AGENTS.md)：跨项目协作与评审原则、本项目约定与分层阅读入口。
- [客户端规范](../client/AGENTS.md)：客户端架构、开发与验收要求。
- [服务端规范](../server/AGENTS.md)：服务端架构、开发与热更新要求。
- [Skynet 通用底座使用指南](../server/skynet_base/README.md)：`skynet_base` 镜像分层、独立接入与按主题拆分的开发模式与 SDK 手册（`server/skynet_base/docs/`）及底座经验库（`server/skynet_base/LESSONS.md`）。
- [平台扩展层说明](../server/platform_sdk/README.md)：`platform_sdk` 平台配置入口、业务应用端点、公共二进制协议、K8s 控制面库与跨端原生扩展。
- [项目经验](../LESSONS.md)：按主题查找已验证的经验和强制检查。

## 架构与接口

- [客户端运行时](architecture/CLIENT_RUNTIME.md)：Actor、表现订阅、生命周期与并发规则。
- [客户端平台接入](architecture/CLIENT_PLATFORMS.md)：支持平台、构建入口与发行边界。
- [Agent 客户端](architecture/CLIENT_AGENT.md)：会话、流式任务、服务器连接与恢复边界。
- [Agent WebSocket 网关](architecture/AGENT_GATEWAY.md)：服务生命周期、会话同步、二进制协议和工具执行。
- [Agent 提示词](architecture/PROMPTS.md)：提示词、项目规则、对话历史与 Agent 接入示例。
- [共用工具运行时](../common/native/agent_runtime/README.md)：服务端工具与客户端子进程使用的公共 C 核心。

## 客户端设计

- [客户端设计规范](design/CLIENT_DESIGN.md)：Astryx 主题、工作区交互和原生验收。
- [客户端开发](../client/README.md)介绍 Astryx 工作区、独立应用包与开发入口。
