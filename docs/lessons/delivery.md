# 构建、平台与开发工具

[返回经验索引](../../LESSONS.md)

<a id="l-012"></a>

### L-012 清理接口前核对使用者和文档承诺

从线上入口、公开协议和集成文档核对实际职责。测试是唯一调用者时，区分对公共能力的测试与仅为测试添加的接口。 [编码与协作规范.md](../../编码与协作规范.md)、[隐式约定.md](../../server/隐式约定.md)

Verified · Seen: 1× (2026-11-05)

<a id="l-037"></a>

### L-037 安装项目扩展后检查实际生效的作用域

核对项目来源、有效配置、模型可见技能及运行时工具。对照项目外的状态，辨别管理清单里仍列出的禁用项。 [AGENTS.md](../../AGENTS.md)、[config.toml](../../.codex/config.toml)

Verified · Seen: 2× (2026-11-06, 2026-11-10)

<a id="l-046"></a>

### L-046 验证签名时检查整个 macOS App bundle

可执行文件的签名不覆盖所有资源。对实际产物执行 `codesign --verify --deep --strict`，随后使用 L-095 的启动检查。 [macos.mjs](../../client/tooling/macos.mjs)

Verified · Seen: 1× (2026-11-07)

<a id="l-052"></a>

### L-052 跨进程读取的证据文件要原子发布

截断后写入会让读者拿到空文件或半份 JSON。先在同目录完成写入再替换，让独立进程在写入期间持续读取验证。 [prompts_spec.lua](../../server/tests/unit/prompts_spec.lua)、[Workspace.swift](../../client/native/apple/Sources/SkynetHostCore/Workspace.swift)

Verified · Seen: 1× (2026-11-08)

<a id="l-064"></a>

### L-064 异步模式切换验收要等业务结果

选项的即时值会早于宿主授权和服务器确认。在草稿选择项目后，检查首条消息确认的实际会话项目，拒绝时检查失败结果，取消时等待对应运行的终态。 [agent-client.test.ts](../../client/tooling/agent-client.test.ts)、[CLIENT_AGENT.md](../../docs/architecture/CLIENT_AGENT.md)

Verified · Seen: 1× (2026-11-09)

<a id="l-089"></a>

### L-089 测试变更沿实际受影响的服务端流程验收

覆盖真实进程、网络探针、控制命令和异常清理，按改动涉及的端与子系统选择回归入口。 [编码与协作规范.md](../../server/编码与协作规范.md)、[DEVELOPMENT.md](../../docs/DEVELOPMENT.md)

Verified · Seen: 1× (2026-11-13)

<a id="l-094"></a>

### L-094 用完整的新目录替换带摘要的内置资源

叠加复制会留下旧哈希文件，导致清单与实际内容不符。从已有旧资源的产物更新，再启动并校验包。 [copy-resources.mjs](../../client/tooling/copy-resources.mjs)

Verified · Seen: 1× (2026-11-13)

<a id="l-095"></a>

### L-095 直接启动新构建且已完成本地签名的 App

dyld 对嵌入框架的校验发生在启动时。本地构建需从产物验证启动和界面，发行签名、Hardened Runtime 与公证按发行流程另验。 [编码与协作规范.md](../../client/编码与协作规范.md)

Verified · Seen: 1× (2026-11-13)

<a id="l-096"></a>

### L-096 界面验收按实际授权使用输入设备

后台检查失败时先确认是否获准占用前台输入。工具受限时记录未验收的操作。锁屏交互需要单独授权和实际验证。 [编码与协作规范.md](../../client/编码与协作规范.md)

Verified · Seen: 1× (2026-11-13)

<a id="l-097"></a>

### L-097 扩展配置变更后在新服务进程验证

管理界面显示启用时，已运行的服务仍可能使用旧环境。重新加载承载工具的客户端，以只读查询确认本项目实际连接到期望服务。 [AGENTS.md](../../AGENTS.md)、[config.toml](../../.codex/config.toml)

Verified · Seen: 1× (2026-11-13)

<a id="l-099"></a>

### L-099 先隔离平台依赖，再开放平台构建入口

逐平台核对宿主、运行时与隔离能力，再启用对应构建。 [CLIENT_PLATFORMS.md](../../docs/architecture/CLIENT_PLATFORMS.md)、[platforms.test.ts](../../client/tooling/platforms.test.ts)

Verified · Seen: 1× (2026-11-13)

<a id="l-100"></a>

### L-100 Swift 包增加 C/C++ 依赖时验证最终 Xcode 工程

Swift 模块的外部消费者也需要头文件和 module map。用实际 App 工程编译导入路径。 [module.modulemap](../../client/native/core/include/module.modulemap)

Verified · Seen: 1× (2026-11-13)

<a id="l-101"></a>

### L-101 原生目录移动后用干净构建核对头文件

独立编译桥接头检查相对包含路径，再从干净的构建目录编译最终消费者，排除旧缓存遮蔽缺失依赖。 [shim.h](../../client/native/apple/Sources/AgentRuntime/shim.h)、[Package.swift](../../client/native/Package.swift)

Verified · Seen: 1× (2026-11-13)

<a id="l-111"></a>

### L-111 Hosted 测试复用 App 已链接的静态核心

同一静态核心被装入两次会产生类型或运行时身份冲突。设置 `TEST_HOST`、`BUNDLE_LOADER` 和模块搜索路径，再从测试 bundle 使用宿主实现。 [MobileHostTests.swift](../../client/apps/host/ios/SkynetHostTests/MobileHostTests.swift)

Verified · Seen: 1× (2026-11-14)

<a id="l-112"></a>

### L-112 最低平台版本同时满足原生框架和系统 WebKit

检查 Swift 包、WebView 及官方组件的最低系统要求，再同步 Xcode 工程和平台支持文档。 [CLIENT_PLATFORMS.md](../../docs/architecture/CLIENT_PLATFORMS.md)、[Package.swift](../../client/native/Package.swift)

Verified · Seen: 1× (2026-11-14)

<a id="l-140"></a>

### L-140 按镜像 ID 比对的构建要关闭构建证明

Docker 使用 containerd 镜像存储时，BuildKit 默认附带的构建证明含构建时间，同样的输入每次构建都得到新的镜像 ID，交付探针因此认为本次构建尚未提交。参与审批比对的镜像构建加 `--provenance=false`，用连续两次构建得到相同 ID 验证。 [build-agent.sh](../../server/deploy/build-agent.sh)

Verified · Seen: 1× (2026-12-02)

<a id="l-141"></a>

### L-141 苹果 Data Protection Keychain 需要匹配签名与模拟器放行

macOS 使用 `kSecUseDataProtectionKeychain` 时，ad-hoc 签名无法稳定继承凭据与系统权限，需要 Apple Development 自动签名、声明 `keychain-access-groups`，并在外层封签前用 `EXPANDED_CODE_SIGN_IDENTITY` 签名嵌入 helper；iOS 模拟器构建传 `CODE_SIGNING_ALLOWED=NO` 会触发 `OSStatus -34018`，需改用模拟器 ad-hoc 签名（`CODE_SIGN_IDENTITY=-`、`CODE_SIGNING_REQUIRED=NO`）。 [macos.mjs](../../client/tooling/macos.mjs)、[ios.mjs](../../client/tooling/ios.mjs)、[copy-resources.mjs](../../client/tooling/copy-resources.mjs)

Verified · Seen: 1× (2026-12-03)
