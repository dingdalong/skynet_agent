# 客户端宿主与运行时

[返回经验索引](../../LESSONS.md)

<a id="l-071"></a>

### L-071 后台文档的就绪和清理要有独立于动画帧的路径

隐藏的 WebView 可能暂停时间线。状态、主题和租约先同步，视图恢复时直接使用有效快照。验收覆盖文档隐藏后再显示。 [react.tsx](../../client/packages/app-sdk/src/react.tsx)、[CLIENT_RUNTIME.md](../../docs/architecture/CLIENT_RUNTIME.md)

Verified · Seen: 2× (2026-11-10, 2026-11-13)

<a id="l-093"></a>

### L-093 逐行 IPC 用真实双向 socket 验证短帧

短回复在长寿命连接上必须及时交付。按可用字节读取，保留半帧并限制帧大小，同时验证两个方向的消息。 [main.swift](../../client/native/apple/Sources/SkynetAppRuntime/main.swift)、[RuntimeProcess.swift](../../client/native/apple/Sources/SkynetHostCore/RuntimeProcess.swift)

Verified · Seen: 1× (2026-11-13)

<a id="l-098"></a>

### L-098 首屏渲染读取当前文档的状态和主题

主文档开始时注入快照和文档身份，首次布局应用主题。就绪信号只允许揭开对应视图的遮罩。覆盖重开、重载及旧信号晚到。 [bridge.ts](../../client/packages/app-sdk/src/bridge.ts)、[react.tsx](../../client/packages/app-sdk/src/react.tsx)、[AppSurface.swift](../../client/apps/host/macos/SkynetHost-macOS/AppSurface.swift)

Verified · Seen: 1× (2026-11-13)

<a id="l-105"></a>

### L-105 失效代次仍需完成原请求的资源收尾

晚到的回调按原请求完成或拒绝，回到所有者队列后再判断能否更新当前业务状态。验证取消后回调到达时在途计数能够排空。 [ResourceBroker.swift](../../client/native/apple/Sources/SkynetHostCore/ResourceBroker.swift)、[ProcessTests.swift](../../client/native/apple/Tests/SkynetHostCoreTests/ProcessTests.swift)

Verified · Seen: 1× (2026-11-14)

<a id="l-107"></a>

### L-107 长运行 JS helper 按消息释放临时对象

每条消息使用独立的 autoreleasepool，通过固定 JS 函数传数据，避免为每次输入重新编译脚本。持续收发并测量进程驻留内存。 [main.swift](../../client/native/apple/Sources/SkynetAppRuntime/main.swift)

Verified · Seen: 1× (2026-11-14)

<a id="l-136"></a>

### L-136 移植宿主时逐条对齐任务结束与邮箱溢出语义

任务在完成或取消的那一刻结束，二者只投递其一，不等提交成功才清除。邮箱溢出只丢弃当前事件，不判定整个应用失败。截止时间按应用帧上限选择，恢复登录只在服务端明确拒绝时清除令牌。新宿主用原生实现逐项对照，并为每条语义补行为测试。 [host-core.ts](../../client/packages/web-host/src/host-core.ts)、[web-host-core.test.ts](../../client/tooling/web-host-core.test.ts)、[HostCore.swift](../../client/native/apple/Sources/SkynetHostCore/HostCore.swift)

Verified · Seen: 1× (2026-12-02)

<a id="l-137"></a>

### L-137 安装类操作由宿主给出唯一结论，页面超时不代表操作结束

页面超时只结束页面等待，宿主仍可能在稍后完成替换。获取、更新、开发包安装和卸载由宿主按应用互斥，宿主掌管无进展超时和总时长，提交前复核令牌、账号、租约和 Gateway 会话；一旦回复失败就不再提交。验收覆盖慢下载超时与下载中途退出登录。 [HostCore.swift](../../client/native/apple/Sources/SkynetHostCore/HostCore.swift)、[bridge.ts](../../client/packages/app-sdk/src/bridge.ts)、[ProcessTests.swift](../../client/native/apple/Tests/SkynetHostCoreTests/ProcessTests.swift)

Verified · Seen: 1× (2026-12-02)

<a id="l-138"></a>

### L-138 授权、活跃包引用和数据归属要在同一个提交点里对齐

确认只比较权限名会漏掉新增网络来源；先存授权再换包，中途退出会得到旧包配新授权；状态只按应用 ID 存，换来源的同名应用会读到旧数据。确认覆盖权限和网络来源并由宿主按摘要锁定的清单复核，不可变包库加原子写入的安装记录作为唯一提交点，状态键带上发布来源。加载失败的记录要移除，否则会卡住分发来源且无法卸载。 [AppCatalog.swift](../../client/native/apple/Sources/SkynetHostCore/AppCatalog.swift)、[HostCore.swift](../../client/native/apple/Sources/SkynetHostCore/HostCore.swift)、[CLIENT_RUNTIME.md](../../docs/architecture/CLIENT_RUNTIME.md)

Verified · Seen: 1× (2026-12-02)

<a id="l-142"></a>

### L-142 独立 JSC 沙盒业务运行时避免顶层初始化 `Intl.Segmenter` 或依赖浏览器编码器

macOS `SkynetAppRuntime` 在严格沙盒化的 JavaScriptCore 中执行 `runtime.js`，顶层调用 `new Intl.Segmenter(...)` 会因无法读取 ICU 数据抛出 `TypeError: failed to initialize Segmenter` 并直接终止运行时。供业务运行时引用的共享工具模块对 UTF-8 字节计数使用纯 JS 计算，对 `Intl.Segmenter` 采用懒加载加 `try/catch` 回退到码点遍历，并在打包态 `ProcessTests` 与 `WebViewTests` 回归验证。 [selectors.ts](../../client/packages/agent-client/src/selectors.ts)、[format.ts](../../client/builtins/agent/src/format.ts)

Verified · Seen: 1× (2026-12-07)

<a id="l-163"></a>

### L-163 Nginx `proxy_pass` 会静默反分块小体积 `Transfer-Encoding: chunked` 请求

Nginx 默认开启请求体缓冲，收到小体积分块上传后会整包收齐并改写为普通 `Content-Length` 转发给上游，令直连网关集成测试通过的 `411` 分块拒绝逻辑在经由 Web 入口后静默失效。对禁止分块上传的反向代理路径须在 Nginx `location` 层显式拦截非 `identity` 的 `$http_transfer_encoding`（返回 `411`），并在经由 `web-client` 的 K8s E2E 中实测小分块体拒收。 [default.conf.template](../../client/apps/host/web/nginx/default.conf.template)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-20)

<a id="l-164"></a>

### L-164 Web Worker 中以 `this.fetcher(...)` 形式调用 `globalThis.fetch` 会抛 `Illegal invocation`

Vitest 假 `fetcher` 不检查 `this` 绑定，单测全部通过；进入真实浏览器 `WorkerGlobalScope` 后，把 `globalThis.fetch` 存为实例属性再以 `this.fetcher(...)` 调用会因接收者不是全局对象而抛出 `TypeError: Failed to execute 'fetch' on 'WorkerGlobalScope': Illegal invocation`。默认 `fetcher` 须包裹为 `(input, init) => globalThis.fetch(input, init)` 并在调用处解绑成局部变量 `const fetcher = this.fetcher`，单测中用检查 `this` 的严格桩函数回归防护。 [gateway-session.ts](../../client/packages/web-host/src/gateway-session.ts)、[web-host-core.test.ts](../../client/tooling/web-host-core.test.ts)

Verified · Seen: 1× (2026-12-20)

<a id="l-166"></a>

### L-166 Web 目录应用多段异步启动时持续推进 `catalog.init` 与 `__skynetInitialSnapshot` 快照

Web 目录应用经 `attach` → `/catalog-frame.html` → `catalog.frameReady` → `catalog.init` → `app-bootstrap.js` → `blob:` 业务脚本多段异步载入：`attach` 返回后后台 Worker 恢复出的新快照会先到于 `catalog.frameReady`，而 `document.attached` 补推的快照又会早于 `blob:` 脚本挂上 `skynet:message` 监听，若不把 `catalog.init` 替换为宿主最新快照并在 `app-bootstrap.js` 按代次/序号推进 `__skynetInitialSnapshot`，页面会永久停在空状态。升级或冷启动验收须通过路由暂扣 `catalog-frame.html` 等后台恢复后再放行来确定性回归。 [app-surface.ts](../../client/apps/host/web/app-surface.ts)、[app-bootstrap.ts](../../client/apps/host/web/app-bootstrap.ts)、[web-browser-test.mjs](../../client/tooling/web-browser-test.mjs)

Verified · Seen: 1× (2026-12-22)

<a id="l-167"></a>

### L-167 未挂载窗口的 `WKWebView` 命中点击前须推进挂起的有限 CSS 过渡

`WebHarness` 的 `WKWebView` 不挂载到可见窗口，处于 `visibilityState === "hidden"` 且 `!document.hasFocus()`，WebKit 会将 `@starting-style`（如 Drawer 滑入）与 `grid-template-rows`（如 SideNavItem 展开）等有限 CSS 过渡冻结在起帧，同时 Astryx `Toast` 会暂停自动隐藏计时器。测试点击引入 `elementFromPoint` 真实命中与 `inert` 校验时，须在 hidden 态先调用有限动画的 `anim.finish()` 推进终态，并在矮窗场景先关闭前序残留通知，避免误判正常界面为视口外或被遮挡。 [WebViewTests.swift](../../client/native/apple/Tests/SkynetHostCoreTests/WebViewTests.swift)

Verified · Seen: 1× (2026-12-22)
