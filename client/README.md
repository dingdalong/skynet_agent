# Skynet 客户端

Astryx 工作区由原生和 Chromium 共用。原生端分别为工作区及子应用使用独立 WebView，浏览器端在页面中合成受限 iframe。
macOS 每应用独立 JavaScriptCore 进程；iOS 内置应用使用各自的 VM 与串行队列。
苹果平台通过原生 HostCore 使用存储、连接和动作，Web 通过宿主 Worker 提供这些能力。单个表现层重载不会释放宿主资源。
Node.js 只用于开发构建，不随 App 分发。

```text
apps/host/          macOS/iOS 入口、原生视图与平台接线
apps/host/web/      Chromium 入口与 iframe 合成
packages/web-host/ 浏览器宿主 Worker、网关、存储与应用运行时
native/apple/      苹果平台资源、Actor 与生命周期
native/core/       平台无关工作区状态规则
builtins/          设置、应用中心与 Agent 对话，各自包含 manifest、runtime 与 view
packages/workspace Astryx 桌面、Dock、后台与分屏工作区
packages/ui        共享轻量 UI 原语、InfoPopover 与可选 S1 液态玻璃材质入口
packages/host-bridge 与 UI 无关的宿主通信接口、快照缓存与订阅租约
packages/contracts 消息、清单和状态契约
packages/app-sdk   Web 表现桥接、快照订阅、Astryx 主题与错误界面
packages/app-runtime 同步 Actor 定义
packages/agent-client 二进制协议、会话、流式任务和恢复规则
packages/tokens    单一令牌源与生成主题
tooling/           构建、打包、架构检查、原生验收与应用模板
```

在项目根目录运行 `make install` 和 `make client-check`。Linux 与 macOS 都在 Docker 里检查共享代码，只有 Mac 会检查 Swift 和运行原生测试。
在 Mac 上用 `make dev` 构建并打开 App。各平台的测试入口与实际界面验收见[验收手册](../docs/ACCEPTANCE.md)。
共享资源始终在 Docker 中打包，Mac 只负责组装、签名、启动或测试原生 App。
`make client-build` 的产物位于 `client/dist/macos/Skynet Agent.app`，仅检测到本机唯一一张 `Apple Development` 证书时自动签名（也可通过 `SKYNET_APPLE_TEAM` 指定开发团队；无证书、存在多张证书或设为 `none` 时退回 ad-hoc 签名）；
公证与发布签名另行接入。

使用 `make install PLATFORM=ios` 安装 iOS 工程依赖，`make dev PLATFORM=ios`
运行 iPhone 模拟器；可用 `SKYNET_IOS_DEVICE` 指定 iPad 的名称或 UDID。
`make client-build PLATFORM=ios` 生成通用模拟器包，
`make client-archive PLATFORM=ios` 生成默认未签名的真机归档。
移动端仅运行随包内置应用，远程发送开发指令，不安装动态包或执行手机本地工具。
构建、能力与 App Store 发行边界见[平台接入](../docs/architecture/CLIENT_PLATFORMS.md)。

新增应用统一使用服务端审批后的应用中心目录分发 `.skapp` 包（开发工具链见 `tooling/create-app.mjs` 与 `tooling/build-apps.mjs`）。
包仅含 manifest、Web 资源与业务 JS；不支持原生扩展。子应用数据由宿主保存，
更新失败不会清除数据，移除包也会保留数据。

实现前遵循[客户端开发规范](AGENTS.md)，阅读[编码与协作规范](编码与协作规范.md)和[隐式约定](隐式约定.md)；
设计与运行时细节见[设计规范](../docs/design/CLIENT_DESIGN.md)与[运行时规范](../docs/architecture/CLIENT_RUNTIME.md)。
修改共享视觉后验证受影响的实际平台 App，浏览器预览和编译成功不代表原生体验通过。
