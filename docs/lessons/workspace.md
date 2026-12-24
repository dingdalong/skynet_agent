# 工作区与界面验收

[返回经验索引](../../LESSONS.md)

<a id="l-036"></a>

### L-036 切换外观后检查实际主题和控件配色

跟随系统时，同一偏好在不同系统外观下会得到不同结果。分别核对宿主、子应用、表单控件和禁用态的前景与背景。 [CLIENT_DESIGN.md](../../docs/design/CLIENT_DESIGN.md)、[WebViewTests.swift](../../client/native/apple/Tests/SkynetHostCoreTests/WebViewTests.swift)

Verified · Seen: 1× (2026-11-06)

<a id="l-051"></a>

### L-051 有限动效的终态与过渡帧分别验收

控件已启用、布局已提交时，颜色和矩形仍可能在变化。先等实际过渡结束再量终态，验证中断或反向接管时则单独取受控中间帧。11 月 8 日读到中间色，10 日将 900px 面板量成约 887px，12 日分屏几何断言读到过渡位置。旧证据可查 `git show 8986035:LESSONS.md`。 [workspace-presentation.test.ts](../../client/tooling/workspace-presentation.test.ts)

Promoted · Seen: 3× (2026-11-08, 2026-11-10, 2026-11-12)

<a id="l-077"></a>

### L-077 验证分屏时把桌面作为一个正式区域

从当前应用形成“应用＋桌面”，再从该桌面打开第二个应用。覆盖两侧吸附、越过确认距离收起、拉回撤销及从后台恢复。 [CLIENT_DESIGN.md](../../docs/design/CLIENT_DESIGN.md)、[geometry.test.ts](../../client/tooling/geometry.test.ts)

Verified · Seen: 2× (2026-11-12, 2026-11-13)

<a id="l-091"></a>

### L-091 验收原生工作区动画时同时看成像和同流程采样

辅助功能树可见时，合成层仍可能透明。用实际窗口确认过渡有画面，按相同操作比较采样开销，记录中断与减少动态效果时的终态。 [WorkspaceHost.swift](../../client/apps/host/apple/WorkspaceHost.swift)、[CLIENT_DESIGN.md](../../docs/design/CLIENT_DESIGN.md)

Verified · Seen: 1× (2026-11-13)

<a id="l-109"></a>

### L-109 宽度重排和高度不足分别验收

横向断点只解决列布局。明确安全区、键盘剩余高度和滚动区域，在矮窗口、分屏和键盘展开时核对输入与发送是否可达。 [CLIENT_DESIGN.md](../../docs/design/CLIENT_DESIGN.md)、[styles.css](../../client/builtins/agent/src/styles.css)

Verified · Seen: 1× (2026-11-14)

<a id="l-114"></a>

### L-114 左右面板和手势命中使用同一容器的几何

显式计算两侧矩形和分隔区域。折叠侧宽度归零，拖动以同一坐标系换算，覆盖窄宽与吸附端点。 [geometry.ts](../../client/packages/workspace/src/geometry.ts)、[geometry.test.ts](../../client/tooling/geometry.test.ts)

Verified · Seen: 1× (2026-11-14)

<a id="l-115"></a>

### L-115 手势松开时提交最后一次已接受的预览

最后一次 move 与松手可能落在同一次渲染之前。同步保存预览并用同一份状态绘制、提交和撤销，覆盖没有下一次渲染的释放。 [geometry.test.ts](../../client/tooling/geometry.test.ts)、[Workspace.tsx](../../client/packages/workspace/src/Workspace.tsx)

Verified · Seen: 1× (2026-11-14)

<a id="l-143"></a>

### L-143 定位 Astryx `Toolbar` 末槽时避开末尾 `<template>` 与 `[popover]` 节点

`<Toolbar>` 末尾由 `useKeyboardHint` 渲染 `<template>` 哨兵并在无 portal 目标时紧跟 `<div popover="manual">`，`:not([popover]):last-of-type` 会因 `:last-of-type` 先按标签计数而失效。应使用低优先级 `> div:where(:not([popover]):not(:first-child))` 定位末槽，避免优先级超过 `> div:has(> .astryx-overflow-list)`。 [launcher.css](../../client/packages/workspace/src/launcher.css)

Verified · Seen: 1× (2026-12-07)

<a id="l-146"></a>

### L-146 同步 Astryx `<Theme>` 根节点 `data-astryx-reduced-motion` 时须依赖 `appearance`

`<Theme>` 切换浅深外观时会覆写根节点上的 `data-astryx-reduced-motion` 属性。父级同步该属性的 effect 必须把 `appearance` 加入依赖数组，并在切换外观后检查减少动态效果仍生效。 [react.tsx](../../client/packages/app-sdk/src/react.tsx)

Verified · Seen: 1× (2026-12-07)

<a id="l-147"></a>

### L-147 应用内减少动态效果应归零 `--duration-*` 令牌，不要对 `*` 设 `0.01ms`

对 `*` 施加 `transition-duration: 0.01ms !important` 会让原本无过渡的元素在离屏 `WKWebView` 中启动并冻结过渡。应改为归零 Astryx `--duration-*` 令牌，仅对依赖 `transitionend` 卸载的 `[data-toast-id]` 保留 `0.01ms`。 [viewport.css](../../client/packages/app-sdk/src/viewport.css)

Verified · Seen: 1× (2026-12-07)

<a id="l-148"></a>

### L-148 调整 Astryx `ResizeHandle` 拖拽热区时操作 `> :first-child`

Astryx `ResizeHandle` 的 `[role="separator"]` 元素本身是 1px 可见线体，实际命中热区在其子元素 `> :first-child`。调整热区宽度或指针样式时须作用于 `> :first-child`，并用真实点击拖拽验证。 [launcher.css](../../client/packages/workspace/src/launcher.css)

Verified · Seen: 1× (2026-12-07)

<a id="l-149"></a>

### L-149 触屏列表滚动模式下须卸载 `usePanGesture` 附着

`usePanGesture` 会将 `pan-x` 与容器内联的 `pan-y` 求交为 `none`，导致触屏设备无法纵向滚动列表。在列表滚动模式下应条件卸载该手势附着，并在触屏视图验证纵向滚动。 [Workspace.tsx](../../client/packages/workspace/src/Workspace.tsx)

Verified · Seen: 1× (2026-12-07)

<a id="l-168"></a>

### L-168 Astryx `AspectRatio` 内避免带 `onClick` 的 `Thumbnail` 及 `Carousel` 百分比宽度

带 `onClick` 的 `<Thumbnail>` 会在外层包一层无高度约束的按压包裹节点，且 `<Carousel>` 的弹性子项内若使用含 `%` 的宽度（如 `min(30rem, 100%)`），在 WebKit 与 Chromium 下都会导致内部 `<AspectRatio>` 塌缩为 `0×0`（SSR 与静态单测不可见）。交互式展示图卡片应以 `<ClickableCard width="100%">` 包裹 `<AspectRatio>` 与纯展示 `<Thumbnail>`；单图直出、多图放进 `<Carousel>` 时只使用确定单位（`rem`/`vw`），并在真实渲染界面核对可见尺寸。 [AppCenterViews.tsx](../../client/builtins/app-center/src/AppCenterViews.tsx)

Verified · Seen: 1× (2026-12-25)
