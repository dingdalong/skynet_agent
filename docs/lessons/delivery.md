# 构建、平台与开发工具

[返回经验索引](../../LESSONS.md)

<a id="l-037"></a>

### L-037 变更项目扩展配置后在重启后的新进程核对实际作用域

管理界面显示启用时，已运行的服务仍可能沿用旧环境或全局禁用状态。重新加载承载工具的客户端，核对项目来源、模型可见技能及只读查询返回的目标服务。 [AGENTS.md](../../AGENTS.md)、[config.toml](../../.codex/config.toml)

Verified · Seen: 2× (2026-11-06, 2026-11-10)

<a id="l-046"></a>

### L-046 验证 macOS App 签名时检查整包并直接启动触发 dyld 校验

只验主可执行文件会漏掉嵌入资源，且 dyld 对嵌入框架的校验发生在启动时。对产物执行 `codesign --verify --deep --strict` 后再直接启动验证界面。 [macos.mjs](../../client/tooling/macos.mjs)

Verified · Seen: 1× (2026-11-07)

<a id="l-052"></a>

### L-052 跨进程读取的证据文件要原子发布

截断后写入会让读者拿到空文件或半份 JSON。先在同目录完成写入再替换，让独立进程在写入期间持续读取验证。 [prompts_spec.lua](../../server/agent/tests/unit/prompts_spec.lua)、[Workspace.swift](../../client/native/apple/Sources/SkynetHostCore/Workspace.swift)

Verified · Seen: 1× (2026-11-08)

<a id="l-094"></a>

### L-094 用完整的新目录替换带摘要的内置资源

叠加复制会留下旧哈希文件，导致清单与实际内容不符。从已有旧资源的产物更新，再启动并校验包。 [copy-resources.mjs](../../client/tooling/copy-resources.mjs)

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

<a id="l-140"></a>

### L-140 按镜像 ID 比对的构建要关闭构建证明

Docker 使用 containerd 镜像存储时，BuildKit 默认附带的构建证明含构建时间，同样的输入每次构建都得到新的镜像 ID，交付探针因此认为本次构建尚未提交。参与审批比对的镜像构建加 `--provenance=false`，用连续两次构建得到相同 ID 验证。 [agent/makefile](../../server/agent/makefile)

Verified · Seen: 1× (2026-12-02)

<a id="l-141"></a>

### L-141 苹果 Data Protection Keychain 需要匹配签名与模拟器放行

macOS 使用 `kSecUseDataProtectionKeychain` 时，ad-hoc 签名无法稳定继承凭据与系统权限，需要 Apple Development 自动签名、声明 `keychain-access-groups`，并在外层封签前用 `EXPANDED_CODE_SIGN_IDENTITY` 签名嵌入 helper；iOS 模拟器构建传 `CODE_SIGNING_ALLOWED=NO` 会触发 `OSStatus -34018`，需改用模拟器 ad-hoc 签名（`CODE_SIGN_IDENTITY=-`、`CODE_SIGNING_REQUIRED=NO`）。 [macos.mjs](../../client/tooling/macos.mjs)、[ios.mjs](../../client/tooling/ios.mjs)、[copy-resources.mjs](../../client/tooling/copy-resources.mjs)

Verified · Seen: 1× (2026-12-03)
