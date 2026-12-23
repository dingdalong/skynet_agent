# 客户端运行时

客户端由 Astryx Web 工作区、受限子应用 WebView 和 JavaScriptCore 业务运行时组成。
macOS 每应用独立进程，iOS/iPadOS 每个可信内置应用独立 VM 与串行队列，属于进程内隔离。
当前内置设置、应用中心与 Agent。启动宿主时先向网关登录，成功后开放工作区。
声明并获得 `user.identity` 权限的应用在启动时收到 `$user`，其快照中的 `user` 包含用户名、用户 ID 和网关地址。
应用中心通过宿主登录连接请求目录，管理员详情只返回给该应用的管理员。内置设置通过宿主连接管理账号，双端宿主仅对内置 `settings` 开放 `user-management.*`（含合并提交角色与应用增删的单一写请求 `user-management.setPermissions`），拒绝其他子应用调用。退出登录时释放应用进程和连接，并撤销当前登录会话。
Agent 已接入服务器云端项目、流式任务、模型选择、`ask_user` 提问卡片、`steer` 运行中插话、内置开发 Skills、独立应用测试槽验证与正式发布提审、取消与失败重试。
业务协议和恢复规则见 [Agent 客户端](CLIENT_AGENT.md)。
UI 规格见[客户端设计规范](../design/CLIENT_DESIGN.md)。
公共代码、能力边界和实际平台支持见[平台接入](CLIENT_PLATFORMS.md)。

工作区表现位于 `packages/workspace`，由平台入口注入原生视图与通信。
`packages/host-bridge` 只缓存快照并管理界面订阅，不依赖 React 或持有原生资源。
工作区状态转换由 `native/core` 的公共 C++ 实现，macOS 的 Swift 适配只转换数据；
持久化、Actor 与连接的所有权仍在 `native/apple` 的原生 HostCore 中。

Web 宿主由专用 Worker 持有连接、应用状态与工作区 C++ Wasm。主线程只合成界面，使用不透明源的受限 iframe（`sandbox="allow-scripts allow-forms"`）与严格 CSP 展现内置及目录动态安装的 `.skapp` 应用。每个应用代次拥有独立业务 Worker，超时可终止。Worker 没有独立权限或内存配额；浏览器构建与离线工具链均预生成静态协议编解码器，不为运行时动态编译放开 CSP。

重载 iframe 只换界面租约，不释放业务 Worker 或连接。整页刷新或重新打开浏览器后，Web 宿主通过同源 `POST /auth/resume`（携带 `HttpOnly` Cookie）恢复登录，并在 WebSocket Upgrade 阶段直接建连，会话令牌永不暴露给前端脚本或浏览器存储。明确退出或服务端明确拒绝恢复会清除 Cookie，临时断网或服务端暂时不可用不会清除并允许重试。所有登录会话均持久化于平台库，Gateway 重启后仍可自动恢复登录，Agent 自身重启后恢复已保存历史，不重放中断工作。

IndexedDB 事务完成才算提交。关闭应用时取消尚未开始写入的转换，等待已开启的事务结束，再允许新代次读盘。关闭期间提交的状态保留，未开始的效果不发出，由下次启动处理 `$interrupted`。

## 所有权与数据流

原生 AppDelegate 创建并持有 HostCore。受信任的宿主页面订阅工作区，每个子应用页面只订阅所属应用。
界面持有租约，不能释放业务进程、存储或连接。纯 TypeScript runtime 接受状态与消息，
同步返回新状态、结果和效果请求。状态与资源不保存在 React 组件中。

```mermaid
flowchart LR
    Shell[Astryx 工作区] -->|工作区命令| Host[原生 HostCore]
    View[子应用 WebView] -->|身份绑定租约| Host
    Host -->|有序消息和状态| Actor[每应用 JSC Actor]
    Actor -->|新状态及效果请求| Host
    Host --> Store[原子状态存储]
    Host --> Broker[连接与动作代理]
    Broker -->|结果重新入队| Host
    Host -->|版本化快照| View
    Host -->|工作区快照| Shell
```

HostCore 的可变状态全部归属于单一串行队列。每个应用有自己的 FIFO 邮箱和运行时代次；
不同应用可以在各自运行时同时计算，同一应用一次只执行一条状态转换。UI 不创建业务 worker。
原生资源异步完成后回到同一队列，校验应用代次与任务身份，禁止直接修改状态。

每次状态转换先校验动作输出与效果，再原子写入应用状态，成功后发布快照并开始效果。
存储失败拒绝提交，保留此前状态。异步完成仍通过同步 reducer 处理，不能在 reducer 内等待网络或调用其他应用。
一个慢应用不会占用另一个应用的串行执行队列。HostCore 的所有者队列不执行子应用 JavaScript。

## 生命周期

| 操作 | 业务与资源 | 表现 |
| --- | --- | --- |
| 返回桌面、后台、分屏 | 保留进程、任务与连接 | 保留已打开应用的表现缓存，改变可见性与容器矩形 |
| 内存压力 | 保留业务与资源 | 丢弃隐藏表现；再次进入重新订阅和载入 |
| 重载工作区或子应用界面 | 原生宿主、业务进程与连接保留 | 重载的页面重新订阅快照 |
| 关闭内部应用 | 结束进程，关闭资源，保留已提交数据 | 释放内容 |
| 运行时崩溃或超限 | 终止所属进程和连接，拒绝在途命令 | 显示故障，关闭应用后可重新打开 |
| 安装更新 | 先验证和探测，再替换包；关闭旧代次 | 按版本重新创建界面 |
| 移除应用 | 关闭运行时，删除包与权限，保留数据 | 从桌面与工作区移除 |
| 退出登录或重新启动宿主 | 关闭子应用并释放账号资源 | 登录后进入桌面，后台列表为空，恢复该账号的图标排列与外观 |

打开的应用、面板和分屏比例仅在本次登录内保留。安装的应用包和安装权限属于设备。
宿主使用 Gateway 地址和服务端用户 ID 为每个账号分配独立的设置和子应用存储，包括未申请用户身份权限的应用。
应用可在清单的 `sessionDefaults` 中声明仅在本次登录保留的顶层状态字段及其初始值；宿主将这些字段留在内存中。

上表的独立进程监督与动态包管理适用于 macOS。iOS 只运行随包交付的可信内置应用，
没有公开的任意 JS 线程强杀接口；超时只撤销逻辑权限并隔离该应用的重开入口，
不能保证阻止进程内的持续计算或内存分配。
进入整个 iOS App 的系统后台时关闭业务 VM 与连接，保留已提交状态和中断任务；
回前台重建之前运行的应用并恢复服务器快照，不自动重发聊天或工具。
内部返回桌面、后台列表或切换应用仍保留 VM 与连接。服务器拥有实际开发任务，
手机挂起不会影响服务端任务。iOS 不开放动态包安装能力。

租约身份由原生绑定，子应用不能在 JSON 中冒充另一个应用。detach 后旧租约不能发新命令；
已经接收的命令仍由业务所有者完成，响应不会投递给失效界面。重新订阅不重放命令。
快照携带运行时代次和提交序号，SDK 拒绝过期状态。

表现缓存以应用身份保持，隐藏时禁用输入、辅助功能和键盘焦点，不卸载原生 WebView。
共享工作区的稳定场景容器统一拥有矩形与显隐，平台动画位于容器内部。
平台容器将共享可见状态直接映射为原生 hidden，不另存显示规则；
透明度、输入和辅助功能标记与其保持一致，隐藏不会卸载 WebView。
缓存保留、场景激活与过渡动画分别管理，动画的完成或清理不能修改场景的最终可见性。
关闭、包版本变化、表现重载与内存压力才释放相应缓存；缓存不能拥有业务资源。
每次新 Web 文档载入前，宿主注入所属应用的最新快照和文档身份，首屏直接使用已保存状态与主题。
内置应用通过 SDK 向面板工具栏发布操作名称、选项与选中状态。宿主按原生视图和文档身份回送已声明的操作，子应用沿用自己的命令和权限执行。视图重新载入时清除旧声明。
宿主布局上报通过 `overlays[].input` 显式区分浮层输入方式：`window`（模态弹窗、命令面板、菜单与自动关闭弹层）将整窗输入交给宿主并阻断底层子应用；`area`（`Toast` 与未识别浮层的保守默认）仅在自身矩形内将输入交给宿主，其余区域照常透传给子应用；`none`（`Tooltip` 与纯展示拖拽预览）不拦截输入，原生端在保持视觉圆角镂空的同时让矩形内点击与滚动直达下方子应用，Web 端对位于浏览器顶层（`topLayer: true`）且设置 `pointer-events: none` 的 `none` 浮层不开洞以保证穿透，非顶层浮层仍开洞以避免被 iframe 遮挡。多类浮层重叠时按更严格级别（`window` > `area` > `none`）生效。Apple 宿主并在首次加载及系统无障碍显示变更时向工作区推送 `workspace:accessibility`（同步 `reduceTransparency` 至根元素 `data-reduce-transparency`），Web 端结合媒体查询响应系统减少透明度与增强对比度设置。
WebKit 与业务初始化并行，SDK 等待初始化状态提交后发送 `view.ready`；
可见文档额外等待绘制帧，后台文档不依赖可能暂停的帧回调。
原生校验当前文档身份后显示内容，旧文档的就绪信号不能揭开新文档。
揭开内容后通知原生无障碍布局变化，让辅助功能及时发现异步载入的 Web 控件。
界面载入超时显示重载入口，不重启业务或重放命令。

任务使用应用、代次、ID 和本次执行令牌定位。取消使令牌失效，迟到结果无法提交；
取消不能撤销已经发生的外部副作用。待处理 ID 与业务状态一起保存。进程重启后通过
`$interrupted` 通知应用，不自动重放任务；应用决定如何展示中断并由用户明确重试。

## 应用契约与协作

`client/packages/contracts` 定义 manifest、快照、命令、效果和动作。应用源码分为：

- `manifest.json`：稳定 ID、版本、最低宿主版本、状态版本、权限、精确网络来源和导出动作。
- `src/runtime.ts`：纯同步状态转换，可导出带输入、输出 schema 的动作。
- `src/view.tsx`：Web 界面，通过 SDK 订阅状态和请求命令。

当前支持 `gateway.request`、`socket.open`、`socket.send`、`socket.close`、`timer.wait` 和 `apps.call` 效果。
任何在清单中声明并获得 `gateway` 权限的平台子应用（含内置 Agent 及未来扩展应用）均可通过 `gateway.request` 复用宿主唯一一条已鉴权 WebSocket 连接：宿主强制以该子应用的真实 `app_id` 封装公共帧，并将该应用的推送通知及平台上下线状态经内部命令 `$gateway` 投递给子应用，子应用无需单独建连或二次鉴权。
同样要求 `gateway` 权限的大文件与媒体传输统一经 `@skynet/app-sdk` 的 `http.request`、`http.upload`、`http.download`、`http.assetUrl`（及 React Hook `useAppAssetUrl`）由宿主代理访问网关 `/apps/<app_id>/...`（服务端限额与鉴权规则见[应用流式 HTTP 文件通道](AGENT_GATEWAY.md#应用流式-http-文件通道)）：两端宿主均为每个应用强制校验路径边界并实施上限 `3` 的本地 FIFO 并发队列，避免一屏缩略图触发服务端 `429`，并统一不设固定总时长上限（改为无进展超时：Web 端上传不设总时长帽、非上传请求响应头 `45s` 超时、响应流每块 `30s` 无进展超时，Apple 端 `URLSession` 设 `timeoutIntervalForRequest = 35s`、`timeoutIntervalForResource = 24h`）；在途 HTTP 传输仅在会话关闭（登出、会话失效、切换账号）时取消，不在 WebSocket 瞬时重连时中断；Web 端由宿主 Worker 携带同源 Cookie 执行请求与 `Blob` 传输，下载经 Worker 校验路径后由主线程通过同源 `<a download>` 触发浏览器原生流式落盘（零 JS 内存缓冲），图片预览在子应用 iframe 内通过 `blob:` URL 渲染（内置应用 CSP `img-src` 放行 `blob:`），非 `2xx` 响应透传真实 HTTP 状态码供 `http.assetUrl` 抛出 `AppHttpError`、`useAppAssetUrl` 返回 `{ url, loading, error, status, retry }`；Apple 端（macOS/iOS）上传走 4 步背压分块 JSON 协议（`http.uploadBegin` / `Chunk` / `Commit` / `Abort`，每块 `256 KiB`、30s 空闲清理临时文件）经 `URLSession.uploadTask(fromFile:)` 流式发送，下载经 `URLSession.downloadTask` 配合 macOS `NSSavePanel` 或 iOS 系统导出面板流式落盘，预览经受控 `skynet-app://<appId>/_http/...` 协议由 `AppAssets` 代理并仅对安全光栅图片（PNG/JPEG/WebP/GIF）保留 MIME；macOS `AppWebView` 实现 `runOpenPanelWith` 支持网页 `FileInput` 调起原生文件选择框。
`socket.send` 在 `text` 与 base64 `data` 之间二选一，收包使用相同字段区分帧类型；
可以绑定 `connectionId` 拒绝旧连接发送。宿主与 Gateway 之间的唯一连接按共享 [wire.json](../../common/proto/wire.json) 执行透明分片重组（上限与格式见[公共隐式约定](../../隐式约定.md#公共协议)，子应用无感知）；第三方应用的原生 `ResourceBroker` 外部直连仍保持单帧 256 KiB 上限。
`timer.wait` 由宿主执行，按应用和 key 管理，替换同 key 时旧任务收到失败；退出应用时清理。
计时范围和并发数量有硬限制，不能在 reducer 或 Web 页面持有业务重连计时器。
网络权限需要 manifest 声明并得到安装授权；仅允许精确 `wss` 来源及显式回环 `ws`。
宿主登录新的远程网关时弹出原生确认框。原生端通过 Gateway 的 `POST /auth/{status,login,register,resume,logout}` 端点（Bearer 模式）获取会话令牌并在唯一宿主 WebSocket 的 HTTP Upgrade 头携带 `Authorization: Bearer <token>` 完成鉴权；Web 端经 `Path=/; HttpOnly; SameSite=Strict` Cookie 自动在同源 WS Upgrade 阶段完成鉴权。会话令牌仅由宿主层管理，未勾选「保持登录状态」时仅留在原生宿主内存，勾选后保存在苹果 Data Protection Keychain（仅本机、解锁后可读、绑定规范化网关地址），不轮换，子应用永远不可见。
宿主唯一 WebSocket 遇到网络抖动或 Gateway 重启时原地退避重连，保留已打开的子应用界面与草稿并向子应用广播 `$gateway` 的 `offline`/`online` 状态；仅在确认会话失效（原生 HTTP 401 或 Web 补调 `/auth/resume` 确认 `rejected`）或主动登出时才清理账号上下文。
外部外网连接由 ResourceBroker 持有，不因 WebView 卸载而关闭。
应用可定义同步 `start(state)`，在业务进程加载并处理上次中断后执行一次；
安装探测和界面订阅不会执行它。恢复连接等启动效果仍遵循先持久提交、后执行的规则。
运行时构建注入纯 JavaScript 的标准文本编解码实现，补足 JavaScriptCore 的环境差异；
不导出文件或网络对象。

跨应用调用必须同时满足调用方声明、用户授权和目标动作存在。原生校验输入和输出，
返回值不符合 schema 时不提交目标状态。schema 使用封闭子集，未知关键字、无效类型及边界在安装时拒绝，
不静默忽略。对象必须禁止额外字段。宿主偏好只授予内置设置，应用管理只授予内置应用中心。

Agent 未来通过相同的结构化动作发现、调用和组合应用，不通过模拟点击执行业务。
新增原生能力必须同步实现契约、宿主校验、资源清理和拒绝测试；仅新增 TypeScript 类型不算完成。

## 安装、存储与隔离

应用包是 `.skapp` 目录，包含 manifest、业务 JS 和 Web 静态资源，不支持原生扩展。
开发者使用 `client/tooling/create-app.mjs`（或工作区 `skynet-app init`）创建源码，再使用 `build-apps.mjs`（或 `skynet-app pack`）打包。
macOS 与 Web 均可从应用中心获取获批的目录 `.skapp` 包。包内文件使用摘要清单校验，拒绝链接、越界路径、
未登记文件、禁止的 `host.*` 权限、大小超限与不支持的宿主或状态版本。

安装在宿主管理目录（macOS Application Support）或浏览器 IndexedDB（Web，按分发来源与 `app_id` 隔离，通过单事务原子写入包字节与安装记录）中暂存、复验，再用独立业务进程或独立 Worker 加载探测。宿主绑定获批清单摘要、确认时的已装摘要和授权的网络来源。完成探测后，宿主原子保存活跃包引用和授权。探测失败、取消或超时时保留旧应用及数据。
Web 端已验证目录应用的 `ui/` 表现层在 `sandbox="allow-scripts allow-forms"` 的 `/catalog-frame.html` 不透明源沙盒 iframe 中渲染：服务端对该入口下发 `script-src 'self' blob:`、`connect-src 'none'`、`base-uri 'none'`、`form-action 'none'`、`frame-src 'none'`、`object-src 'none'` 严格 CSP，宿主完成 `catalog.frameReady` 握手后通过 `catalog.init` 注入剥离危险标签与事件属性后的页面结构、最新快照与 `app-bootstrap.js`，并仅将清单已核验的包内脚本通过临时 `blob:` URL 加载执行（载入后即撤销），内联或外域脚本均被拦截。
同一应用的获取、更新和卸载互斥。下载持续没有进展或整次安装超过总时长时，宿主给出失败结论；页面等待宿主结论，失败后的迟到分块不会再提交。启动时，与包不符或包已损坏的安装记录会被移除，数据保留，可重新安装。更新后，已打开的面板按新包重新载入。
设备上由应用中心安装的包来自同一个 Gateway。登录地址统一解析为规范化的 `http(s)://` 源地址（支持省略协议直接填域名或回环主机，自动小写主机名、去掉默认端口和末尾斜杠，拒绝业务路径与 `ws(s)://`）作为账号存储与分发来源的标识，底层再自动派生 `/auth/*` 与 `ws(s)://.../agent`；不同主机名或端口仍视为不同 Gateway。对外部包，应用状态和未完成任务还按应用 ID 和发布来源区分。同来源更新和重装可保留状态，换来源不继承。内置应用保持原状态键。
此版本不执行状态格式迁移，所有包使用受支持的状态版本。数据保存在宿主 Application Support 中，
应用仅得到自己的 JSON 状态，不能直接读写文件或其他应用数据。

每个业务进程只有 JavaScriptCore 与受限 JSON 通道，不导出文件、网络和原生对象。
macOS 沙盒默认拒绝写入、联网与新建进程，仅允许启动与运行系统框架所需读取。
监督器限制消息、邮箱、任务、连接及运行应用数量，执行超时终止进程。
内存限制通过采样进程驻留内存后终止实现，是监测预算，不是操作系统硬配额。

WebView 使用独立临时数据存储、固定应用资源来源、CSP 与导航限制；网络和原生调用只能经过宿主。
WebKit 可能共享渲染进程，因此这里的每应用独立进程保证针对业务执行。
Web 表现可使用 React 错误边界恢复渲染错误；WebKit 退出时显示原生重载入口。

摘要证明文件完整性，不代表开发者身份。目录安装信任已登录 Gateway 上完成的审批。
签名分发、自动更新、公证和不受信任包市场尚未实现。
其他平台必须接入对应进程、权限、资源和安装适配器后单独验收。
Web worker 或错误边界不能描述成与 macOS 进程及沙盒相同的隔离等级。

## 检查与调试

原生工作区、Web 生命周期和真实聊天的验收方式见[验收手册](../ACCEPTANCE.md)。

原生错误写入统一日志并带应用身份；业务异常保留 JSC 错误，监督器报告超时、退出或内存原因。
排查时核对应用 ID、代次、提交序号和任务 ID，不记录凭据与聊天正文。
截图和测试证据统一写入忽略的 `client/test-artifacts/`，不维护像素基线。

首屏性能以全新 WebView 测量，和保留界面的复开分别记录。`AppSurface startup` 按请求、
创建、开始导航、文档提交、加载完成与内容揭开记录累计耗时，以区分业务初始化、
WebKit 进程启动与页面执行。模拟器的辅助功能检查可能增加 WebKit 初始化成本；
需要用相同设备、相同构建做对照，并以真机 Release 结果决定是否预热或调整缓存。
不以关闭辅助功能、共享应用身份或使用私有 WebKit API 换取启动速度。
