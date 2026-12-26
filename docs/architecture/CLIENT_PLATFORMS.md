# 客户端平台接入

宿主与子应用共享 Astryx 官方组件和主题。系统能力通过平台适配接入。详见[客户端设计规范](../design/CLIENT_DESIGN.md)。
平台支持以实际原生构建和体验验收为准；依赖图打包、公共内核测试不等于完整客户端支持。

## 共享边界

| 目录 | 职责 |
| --- | --- |
| `client/packages/workspace` | Astryx 桌面、Dock、后台、分屏与几何预览 |
| `client/packages/ui` | 共享轻量 UI 原语、InfoPopover 与可选 S1 液态玻璃材质入口 |
| `client/packages/host-bridge` | 与 UI 框架无关的通信接口、快照缓存、订阅租约 |
| `client/packages/contracts` | 命令、快照、能力与子应用协作契约 |
| `client/packages/app-sdk` | Web 表现桥接、快照订阅、协议帧编解码、Astryx 主题与错误边界 |
| `client/packages/app-runtime` | 同步 Actor 运行时抽象定义 |
| `client/packages/agent-client` | Agent 二进制协议、会话、流式任务与恢复状态机 |
| `client/packages/tokens` | 单一设计令牌源与生成的主题样式 |
| `client/native/core` | 平台无关的 C++ 状态规则与 C ABI |
| `client/native/apple` | 苹果平台资源所有者与 Actor，macOS 进程及 iOS 内置 VM 适配 |
| `client/packages/web-host` | 浏览器宿主 Worker、IndexedDB、网关与应用运行时 |
| `client/apps/host` | 平台启动、工作区页面、独立 WebView 合成和系统窗口 |
| `client/apps/host/web` | 浏览器入口、标签页租约和 iframe 合成 |
| `client/builtins` | React 界面与同步 TypeScript 子应用业务 |

可信工作区只加载包内资源，订阅宿主快照，报告面板矩形。平台容器按应用身份保留独立子应用视图。
子应用 SDK 使用宿主注入的 `__skynetTransport`，不依赖 WKWebView 全局接口；
当前苹果适配在文档启动前绑定 WK 消息处理器，其他平台接入相同传输契约。
分屏几何预览使用共享 TypeScript，最终命令由 C++ 状态机验证；没有第二套 Swift 状态机。

C++ 核心当前只迁入工作区状态转换。原生 HostCore 仍持有连接、任务、存储和进程；
这些资源不随 React/WebView 重载、退订而释放。后续按实际平台需要逐步迁移通用管理规则，
保持各平台的资源所有权。

## 支持与验证等级

| 平台 | 入口/维护方 | 接入状态 |
| --- | --- | --- |
| macOS | SwiftUI / WebKit | Apple Development 自动签名 App（启用 Data Protection Keychain） |
| iOS / iPadOS | UIKit / WebKit | iPhone/iPad 模拟器。真机待验收 |
| Android、Windows、Linux | 待选定 | 需实现宿主与隔离适配 |
| Web | Linux Chromium / React DOM | Linux 默认，内置设置、应用中心、Agent、分屏与目录 `.skapp` 动态安装 |

macOS 与 Web 应用中心支持获取、更新、卸载目录中的客户端包。
所有平台都可以浏览获批目录并打开内置应用，iOS/iPadOS 不安装、更新或卸载目录包。
以上限制不影响管理员从 iOS/iPadOS 的应用中心审批或管理服务端应用。

运行 `make client-platforms` 查询构建入口的真实支持状态，`make client-doctor` 查询锁定版本。
构建入口在依赖安装、子应用构建及启动界面前拒绝未知、待接入或错误构建环境的目标。
不得将其他平台请求自动回退到 macOS，不为未接入平台生成假包或空适配器。

## 验证与构建

### Chromium Web

在已初始化且已批准运行 Agent 的部署上执行 `make dev PLATFORM=web`，用 Chromium 打开命令打印的回环地址。Web 登录固定连接同源 `/agent`，不要求填写网关地址。远端部署可用 SSH 隧道转发 Web 页面端口，本入口不用于公网发布。

Web 提供设置、应用中心、远程 Agent、分屏以及目录 `.skapp` 的获取、校验、运行、更新与卸载，可在浏览器中注册首个超级管理员、管理账号并审批服务端应用。不执行本机任务；已安装的目录 `.skapp` 包按分发来源持久化至 IndexedDB，业务代码运行在独立受限 Worker、UI 运行在 `/catalog-frame.html` 严格 CSP 约束的不透明源沙盒 iframe 内（Worker 与 iframe 故障隔离不等同于 macOS 原生独立进程隔离）。一个浏览器存储范围内只允许一个活动标签页，其他标签页关闭占用后可手动重试。

`make client-build PLATFORM=web` 导出 Web 产物；`make client-test PLATFORM=web` 在独立容器运行 Linux Chromium；`make test-live PLATFORM=web` 在同一日常部署验证在线版本和真实模型。流程见[验收手册](../ACCEPTANCE.md)。Web 生命周期和凭据边界见[客户端运行时](CLIENT_RUNTIME.md)。

`make client-core-test` 使用 CMake/CTest 独立验证公共 C++ 内核和 C ABI。
CI 的 `client-core.yml` 提供 macOS、Linux、Windows 编译测试矩阵；未实际运行的 CI 不计作验证。

完整客户端使用 `make client-build PLATFORM=macos`，开发入口为 `make dev PLATFORM=macos`。构建默认自动检测本机唯一 `Apple Development` 证书（或通过 `SKYNET_APPLE_TEAM` 指定开发团队），嵌入描述文件与 `keychain-access-groups` 权限，使重编译继续继承 Data Protection Keychain 凭据与系统权限；无证书、存在多张证书或设置 `SKYNET_APPLE_TEAM=none` 时退回本地 ad-hoc 签名。
其他平台完成宿主与资源适配、构建及实际验收后，才登记为 supported。
本机入口封装平台工具链；未来全平台发布由各操作系统构建执行器汇总产物，
不承诺一台 macOS 主机原生构建所有桌面平台。

### iPhone 与 iPad

`make install PLATFORM=ios` 安装锁定的依赖。Xcode 工程随仓库维护。
`make dev PLATFORM=ios` 构建并启动模拟器；`SKYNET_IOS_DEVICE` 可指定设备名称或 UDID。
`make client-build PLATFORM=ios` 生成 `client/dist/ios-simulator/Skynet Agent.app`，
同一包支持 iPhone 与 iPad。`make client-test PLATFORM=ios` 运行当前模拟器的原生集成测试。
实际交互使用 Computer Use 验收。

`make client-archive PLATFORM=ios` 生成 `client/dist/ios/Skynet Agent.xcarchive`；
默认未签名。配置 `SKYNET_APPLE_TEAM` 后使用本机已有开发团队与签名配置，
不自动创建证书、下载描述文件或上传。真机安装、TestFlight 和 App Store 分发需团队签名及单独验收。
最低系统版本为 iOS/iPadOS 16.4。新增 Web 特性须核对系统 WebKit 的支持情况。当前实测运行时见任务验收记录，最低版本兼容性未单独验收。

UIKit Scene 持有 HostCore；安全区和键盘剩余高度由原生根容器提供。
iPhone 窄屏显示单应用，iPad 宽屏支持内部双应用分屏，按实际内容宽度决定布局。
系统多窗口尚未开放，内部多应用与 iPad 系统窗口是不同层级。

移动端只运行随 App 交付的可信内置应用，各自使用独立 JavaScriptCore VM 和串行队列。
能力明确为 `in-process`；没有 macOS 的进程、内存配额及强制终止保证。
计算超时会撤销权限并拒绝重开该应用，需重新启动客户端。
系统后台时保存已提交状态、关闭 VM 和连接；回前台时通过已存会话令牌续接并恢复服务器快照（仅令牌失效或被拒时退回登录页），不重放有副作用任务。
内部切换应用则保留业务和连接。

移动端只操作服务端云端项目，不安装动态 `.skapp`。
真机连接开发机时填写可达服务器地址，不能使用手机自身的回环地址。

### App Store 发行边界

首轮 iOS 实现只交付内置功能，不把 macOS 的动态安装或 shell 执行能力搬到手机。
若以后需要在线分发新的内部应用，必须单独评估 Apple 的 2.5.2、4.7 及原生 API 暴露规则，
不能把解释器或 WebView 当作自动获得动态代码分发许可。
桌面/Dock 是本应用内的工作区，不能替换系统主屏幕或拦截系统手势。
2.5.8 还限制替代桌面/主屏幕环境；“仅在应用内”不等于已确认满足这一条款，
发行前需结合最终交互、功能说明与审查结果确认，当前布局不作通过审核的保证。
原生后台只申请完成状态收尾所需的短时间，不声明无限后台运行。
模拟器通过不代表审核通过。发行前还需真机验收、签名、隐私披露和正式审查资料。
开发网关已支持密码认证与权限管理。面向公网发行前，仍需完成生产 TLS/WSS 部署、防滥用限流、连接配额和安全审计。部署边界见[配置说明](../CONFIGURATION.md#部署边界)。

依据：[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)、
[UIKit 后台执行](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time)。

## 能力与体验

原生与 Web 快照声明真实能力。当前 macOS 支持分屏、动态目录包安装和独立业务进程，Web 支持分屏、动态目录包安装和 Worker 隔离，iOS 支持分屏与进程内内置应用，平台能力来自可信宿主，不由子应用自报。
各端统一操作服务端云端项目工作目录。

共享同一导航语义，按宽度、安全区和输入方式重排布局。平台动画实现共享参数和最终状态语义。
验收使用 Release 包、实际交互、辅助功能和减少动态效果，并采集性能数据；
公共测试与平台清单不是视觉流畅度证据。
