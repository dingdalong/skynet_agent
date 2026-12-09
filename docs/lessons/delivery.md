# 构建、平台与开发工具

[返回经验索引](../../LESSONS.md)

<a id="l-037"></a>

### L-037 安装项目扩展后检查实际生效的作用域

核对项目来源、有效配置、模型可见技能及运行时工具。对照项目外的状态，辨别管理清单里仍列出的禁用项。 [AGENTS.md](../../AGENTS.md)、[config.toml](../../.codex/config.toml)

Verified · Seen: 2× (2026-11-06, 2026-11-10)

<a id="l-046"></a>

### L-046 验证签名时检查整个 macOS App bundle

可执行文件的签名不覆盖所有资源。对实际产物执行 `codesign --verify --deep --strict`，随后使用 [L-095](#l-095) 的启动检查。 [macos.mjs](../../client/tooling/macos.mjs)

Verified · Seen: 1× (2026-11-07)

<a id="l-052"></a>

### L-052 跨进程读取的证据文件要原子发布

截断后写入会让读者拿到空文件或半份 JSON。先在同目录完成写入再替换，让独立进程在写入期间持续读取验证。 [prompts_spec.lua](../../server/agent/tests/unit/prompts_spec.lua)、[Workspace.swift](../../client/native/apple/Sources/SkynetHostCore/Workspace.swift)

Verified · Seen: 1× (2026-11-08)

<a id="l-094"></a>

### L-094 用完整的新目录替换带摘要的内置资源

叠加复制会留下旧哈希文件，导致清单与实际内容不符。从已有旧资源的产物更新，再启动并校验包。 [copy-resources.mjs](../../client/tooling/copy-resources.mjs)

Verified · Seen: 1× (2026-11-13)

<a id="l-095"></a>

### L-095 直接启动新构建且已完成签名的 macOS App

dyld 对嵌入框架与动态库的校验发生在启动时，仅 `codesign` 通过不代表能够运行。构建后直接启动产物验证运行与界面，发行签名、Hardened Runtime 与公证按发行流程另验。 [macos.mjs](../../client/tooling/macos.mjs)、[编码与协作规范.md](../../client/编码与协作规范.md)

Verified · Seen: 1× (2026-11-13)

<a id="l-097"></a>

### L-097 扩展配置变更后在新服务进程验证

管理界面显示启用时，已运行的服务进程仍可能沿用旧启动环境。重新加载承载工具的客户端，以只读查询确认本项目实际连接到期望服务。 [AGENTS.md](../../AGENTS.md)、[config.toml](../../.codex/config.toml)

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

### L-140 按仓库不可变摘要比对与锁定的镜像要关闭构建证明

BuildKit 默认附带的构建证明含构建时间，导致同一份源码每次推送的仓库 manifest digest（`@sha256:...`）都会变化，审批比对与交付探针因此认为本次构建尚未提交。App Center 通过 `crane digest` 将审批镜像与沙盒镜像统一锁定为仓库不可变 `@sha256` 摘要，参与审批比对的镜像构建加 `--provenance=false`，用连续两次构建推送得到相同摘要验证。 [agent/makefile](../../server/agent/makefile)、[client_package_extract.lua](../../server/app_center/deploy/client_package_extract.lua)

Verified · Seen: 2× (2026-12-02, 2026-12-08)

<a id="l-141"></a>

### L-141 苹果 Data Protection Keychain 需要匹配签名与模拟器放行

macOS 使用 `kSecUseDataProtectionKeychain` 时，ad-hoc 签名无法稳定继承凭据与系统权限，需要 Apple Development 自动签名、声明 `keychain-access-groups`，并在外层封签前用 `EXPANDED_CODE_SIGN_IDENTITY` 签名嵌入 helper；iOS 模拟器构建传 `CODE_SIGNING_ALLOWED=NO` 会触发 `OSStatus -34018`，需改用模拟器 ad-hoc 签名（`CODE_SIGN_IDENTITY=-`、`CODE_SIGNING_REQUIRED=NO`）。 [macos.mjs](../../client/tooling/macos.mjs)、[ios.mjs](../../client/tooling/ios.mjs)、[copy-resources.mjs](../../client/tooling/copy-resources.mjs)

Verified · Seen: 1× (2026-12-03)

<a id="l-155"></a>

### L-155 本机开 Fake-IP 模式 TUN 会触发全出网 `NetworkPolicy` 拦截模型与外网域名

`NetworkPolicy` 与浏览器代理按 `isBlockedIp` 统一封禁 RFC 2544 网段 `198.18.0.0/15`；本机若开启 Fake-IP 模式 TUN，容器内 DNS 会把外网与模型域名解析为 `198.18.x.x` 导致出网报 `Connection refused`。本地开发应关闭 TUN 并由 `deploy/docker-build.sh`（`BUILD_PROXY=auto`）透传系统代理加速构镜像，或将代理 DNS 切为真实 IP 模式。 [docker-build.sh](../../deploy/docker-build.sh)、[k8s_compiler.lua](../../server/app_center/src/lualib/k8s_compiler.lua)、[proxy.mjs](../../server/agent/deploy/browser/proxy.mjs)

Verified · Seen: 1× (2026-12-08)

<a id="l-160"></a>

### L-160 BuildKit `Dockerfile` 中 `COPY --from=<stage>` 不允许引用后文定义的阶段

新版 BuildKit（buildx 0.39+）严格禁止前向引用后面才声明的构建阶段，且仅构建靠后目标（如 Mac 默认只构 `check`）时不会触发前置目标（如 `web-test`）的校验，跨平台构建才会暴露失败。共用工具须抽成位于所有消费阶段之前的独立阶段，并用 `docker buildx build --check --target <stage>` 校验阶段图。 [client/Dockerfile](../../client/Dockerfile)

Verified · Seen: 1× (2026-12-09)
