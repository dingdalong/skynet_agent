---
name: skynet-app-client
description: Skynet 独立应用前端 .skapp 清单、同步 Actor runtime.ts、Gateway 通道通信与 Astryx UI 规范。
---

# Skynet 独立应用客户端开发规范

## 1. 目录结构

```text
client/
├── manifest.json       # .skapp 应用清单（打包后生成文件 SHA-256 哈希）
├── store/              # 商店上架视觉素材目录（不进 Vite 打包，直接进入 .skapp/store/）
│   ├── icon.png        # 正方形应用图标（PNG/WebP，256–1024px，≤ 512 KiB，正式上架必填）
│   └── screenshots/    # 1–5 张真实界面展示图（PNG/WebP/JPEG，每张 ≤ 2 MiB，正式上架必填）
│       └── 01.png
├── index.html          # 页面入口（UTF-8 + viewport-fit=cover + color-scheme）
├── tsconfig.json       # 由 skynet-app init 自动生成，含 @skynet/* 路径别名
└── src/
    ├── protocol.json   # 由 skynet-app init/check/pack 按 server/proto 自动同步生成（勿手写）
    ├── runtime.ts      # 同步 Actor 业务状态机（运行在宿主隔离运行时中）
    ├── view.tsx        # React 表现层（仅使用 Astryx 组件）
    └── styles.css      # 可选，仅补充布局/排版微调，不覆写 Astryx 令牌
```

## 2. 清单 `client/manifest.json` 与上架展示资料规范

```json
{
  "schemaVersion": 1,
  "minimumHostVersion": 1,
  "stateVersion": 1,
  "id": "demo-notes",
  "name": "便签",
  "version": "0.1.0",
  "description": "轻量云端便签，支持多端同步与标签整理。",
  "store": {
    "category": "productivity",
    "introduction": "随时记录灵感与待办事项，支持标签分类与多端实时同步。",
    "releaseNotes": "首次发布：支持创建、编辑、标签检索与云端同步。",
    "icon": "store/icon.png",
    "screenshots": [
      "store/screenshots/01-home.png"
    ]
  },
  "permissions": ["gateway", "user.identity"],
  "networkOrigins": [],
  "actions": {}
}
```

- `id` 必须与服务端 `app_id` 完全一致；`version` 必须为 `X.Y.Z` 语义化版本；`description` 为一句话简介（正式上架必填 `4–120` 字符）。
- **正式上架 6 项必填资料**（测试槽开发阶段可先跑通后再补齐真实截图，但 `skynet-app check --release` 与 `submit_release` 会强制校验）：
  - `description`：一句话简介（`4–120` 字符，不含换行）。
  - `store.category`：固定分类白名单之一：`productivity`（效率工具）、`developer`（开发调试）、`utilities`（实用工具）、`media`（创作与媒体）、`collaboration`（沟通协作）、`information`（信息与阅读）、`lifestyle`（生活与娱乐）。
  - `store.introduction`：详细介绍（`10–2000` 字符，支持 `\n` 分段）。
  - `store.releaseNotes`：版本更新说明（`4–500` 字符，支持 `\n` 分段）。
  - `store.icon`：`store/` 下的正方形 **PNG / WebP** 图标（`256×256`–`1024×1024` px，≤ `512 KiB`，满幅铺满不带透明圆角外框，由平台统一按 23% 圆角裁切，严禁 SVG/JPEG）。
  - `store.screenshots`：`store/` 下 `1–5` 张真实界面展示图（**PNG / WebP / JPEG**，短边 ≥ `480px`、长边 `640–3840px`、宽高比 `0.45–2.2`、单张 ≤ `2 MiB`，严禁 SVG/GIF/动态 WebP）。
- 名称、一句话简介、分类、详细介绍与更新说明须如实反映应用实际功能，避免触碰上架审查 **R5** 欺骗红线；`permissions` 与 `networkOrigins` 严格按最小权限声明，避免触碰 **R3** 权限冗余或滥用红线。
- 仅按需声明最小权限：
  - `gateway`：通过宿主唯一 WebSocket 连接向本应用服务端发送 Protobuf 请求并接收实时推送，同时复用宿主代理的 `/apps/<app_id>/...` 流式 HTTP 文件与媒体通道（推荐，无需额外鉴权）。
  - `user.identity`：读取当前登录用户的 `userId`、`username` 和 `url`。
  - `network`：仅当需要直连外部精确 `wss://` 域名时声明，并配合 `networkOrigins`。
- **禁止**在普通业务应用中声明 `host.*` 宿主保留权限。
- 如声明导出 `actions`，每个 `input`/`output` JSON Schema 若为 `object` 必须显式设置 `"additionalProperties": false`。
- `.skapp` 打包大小上限：清单 `manifest.json` ≤ `64 KiB`、单文件 ≤ `16 MiB`、整包 ≤ `64 MiB`。

## 3. 同步 Actor `src/runtime.ts` 与 Gateway 通信

- `runtime.ts` 使用 `defineApp`（`@skynet/app-runtime`）导出默认应用定义：
  - `initialState()`：返回可 JSON 序列化的初始状态（禁止函数、类实例、Map/Set）。
  - `start?(state)`：仅在业务实例首次启动时执行一次。注意此时网关通道可能尚未就绪，首次加载数据建议在收到 `$gateway` 在线状态后触发。
  - `reduce(state, command)`：**必须是纯同步函数**（严禁 `async`/Promise/DOM/fetch），返回 `{ state, result?, effects? }`。
- **状态持久化**：宿主默认自动保存每次 `reduce` 提交的 `state`，**不需要**声明 `storage` 权限；单应用 `state` 上限约 `1 MiB`（声明 `gateway` 时略高），列表等业务数据应以服务端为准。仅希望在本次登录期间留在内存、不落盘的顶层临时字段，在 `manifest.json` 的 `sessionDefaults` 中声明初始值。
- **平台只读 SDK 参考路径**：如需核对 `@skynet/app-sdk`、`@skynet/app-runtime` 或 `@skynet/contracts` 的准确导出与类型定义，直接用 `read_file` / `find_files` / `grep_search` 查阅 `/opt/skynet/client/packages`（搜索时请指定该子目录，不要扫整个 `/opt/skynet`），无需走 `exec_command`。
- **Protobuf 编解码与静态编译（严格 CSP 安全）**：
  - `skynet-app init` / `check` / `pack` 会自动从 `server/proto/<main.schema>` 同步生成 `client/src/protocol.json`，并在打包 `runtime.js` 时静态预编译无 `eval` 编解码器（兼容 Web Worker 严格 CSP 与 Apple JSC）。
  - **字段命名映射规则**：`server/proto` 中的 `snake_case` 字段（如 `created_at`、`user_id`、`error_message`）在生成的 `protocol.json` 与前端 TypeScript 编解码对象中自动转为 **`camelCase`**（`createdAt`、`userId`、`errorMessage`）；前端 `encodeBody` 入参和 `decodeBody` 解码结果均使用 `camelCase`，服务端 Lua 仍按 `.proto` 原样使用 `snake_case`。
  - 在 `runtime.ts` 中通过 `@skynet/app-sdk/protocol` 创建编解码器：
    ```ts
    import { createCodec, gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
    import schema from "./protocol.json";

    const APP_ID = "demo-notes";
    const { encodeBody, decodeBody } = createCodec([
        { id: APP_ID, schema, namespace: "skynet.agent.v1" },
    ]);
    ```
- **通过 `gateway.request` 效果发请求**：`input` 必须只传 `{ data }`（由 `encodeBody` 返回的 Base64 编码体）：
  ```ts
  const data = encodeBody("DemoNotesListReq", {}, APP_ID, gatewayMaxMessageBytes);
  effects: [
      {
          id: "list-notes:1",
          kind: "gateway.request",
          input: { data },
      },
  ]
  ```
- **处理宿主回调命令**：
  - 用户身份通知（声明 `user.identity` 权限时启动阶段投递）：`command.type === "$user"`，`payload` 为 `{ userId: string, username: string, url: string }`。
  - 网关状态与主动推送：`command.type === "$gateway"`，其中 `payload` 为：
    - 状态变化：`{ kind: "status", status: "online" | "offline", message?: string }` — 变为 `"online"` 时拉取或刷新列表；
    - 服务端推送：`{ kind: "notification", app: string, data: string }` — 调用 `decodeBody(APP_ID, 3, payload.data)` 解码 `*Ntf`（`kind = 3`）。
  - 请求响应回调：`command.type === "$effect"`，其中 `payload` 为 `{ id: string, value?: { data?: string }, error?: string }` — 调用 `decodeBody(APP_ID, 2, payload.value.data)` 解码 `*Res`（`kind = 2`）。

## 4. Astryx UI、常用能力与交互规范（`src/view.tsx`）

- 视图层通过 `@skynet/app-sdk` 的 `app.command(type, payload)` 向 `runtime.ts` 发指令，通过 `@skynet/app-sdk/react` 的 `useAppSnapshot<State>()` 订阅状态，并用 `<AppBoundary>` 包裹根组件。
- **复用官方 Neutral 主题与中文语言包，禁止另设主题或自建控件层**：`<AppBoundary>` 已统一注入锁定版本的 Astryx Neutral 预编译主题、中文语言包与深浅色/减少动态效果适配。**禁止**在子应用中再次包裹 `<Theme>` / `<I18nProvider>`、导入 `@astryxdesign/theme-*`、调用 `defineTheme` 派生或覆写主题令牌，也不要在官方组件外再包装一套私有控件库或用 CSS 重画控件。
- **液态玻璃材质分级与默认继承**：`<AppBoundary>` 已通过共享样式自动为官方 `DropdownMenu` / `MoreMenu` 与 `@skynet/ui` 的 `<InfoPopover>` 赋予跟随用户「液态玻璃」质感滑块的统一磨砂材质，并在系统开启降低透明度或增强对比度时自动退回实底（深色 `<InfoPopover>` 已做高对比衬底校准）。阅读正文、代码、表格、表单、复杂交互 `Popover`、`Dialog` 与危险确认 `AlertDialog` 必须保持稳定实底；**禁止**在 `styles.css` 手写 `backdrop-filter`、叠加多层磨砂或引入第三方液态玻璃库。`Switch`、`Slider`、`SegmentedControl` 直接沿用 Astryx 官方默认交互；仅当确需在可控图片背景上叠加轻量悬浮操作时才按需引入 `@skynet/ui` / `@skynet/ui/s1`，普通页面不引入 S1 着色器。
- **读取用户身份与管理权限**：声明 `user.identity` 后，视图层可从 `useAppSnapshot()` 读取 `snapshot?.user`（`{ userId, username, url }`）；不要依赖 `snapshot?.systemRole`（macOS 宿主仅下发给内置设置应用），若界面需要区分本应用管理员身份，由服务端根据 `identity.administrator` 在业务接口返回。
- **文件上传、下载与图片预览（复用 `gateway` 权限）**：
  - 视图层使用 `@skynet/app-sdk` 的 `http.request`、`http.upload`、`http.download`、`http.assetUrl` 与 `AppHttpError`：`path` 必须以 `/` 开头、不能含 `..` 或非法编码，宿主自动代理到 `/apps/<app_id><path>`，单次上传上限 `64 MiB`。
  - 渲染服务端图片使用 `@skynet/app-sdk/react` 的 `useAppAssetUrl(path)`，返回 `{ url, loading, error, status, retry }`（自动管理资源释放；加载失败时可用 `retry` 实现“重新加载”按钮）。
- **严禁**在视图层直接建立 WebSocket/fetch、创建 Worker 或跨应用读写数据。
- **先查官方布局、页面模板与组合示例再动手**（工作区内置离线 `astryx` CLI，**全局参数 `--zh` 必须写在子命令前面**，**不要运行输出中的 `npx` 命令**）：
  - 布局与评审原则：`astryx --zh docs layout`、`astryx --zh docs is-my-code-good`。
  - 按任务找官方模板或组合示例：`astryx --zh build "<任务描述>"`、`astryx --zh template <模板名>`（参考其页面框架、间距与响应方式后接回本应用 `Layout` / `AppBoundary`，不照搬外层壳或额外依赖）。
  - 查单个组件 Props：`astryx --zh component <Name> --props`（或先 `astryx search <关键词>` 再查 `--props`）。
- **按任务组织界面与只使用官方组件（`@astryxdesign/core`）**：
  - 结构与层次：外层用 `Layout`（`height="fill"`，短表单/详情起手 `contentWidth="40rem"`，混合内容 `60rem`）+ `LayoutHeader`（单个 `<Heading level={1}>`）+ `LayoutContent`（`isScrollable`）；同一页保持单一主动作（`variant="primary"`），同一操作不放重复常驻入口。
  - 控件选型：图文浏览用单列 `List`（主标题 `Heading` + 14px 次级说明 + 独立尾部按钮），多列对比用 `Table`，编辑用 `FormLayout` + `RadioList` / `CheckboxInput` / `TextInput` / `Selector` / `Switch`，独立区块才用 `Card`（避免卡片嵌卡片）。
  - 完整状态覆盖：加载中用 `Spinner` / `Skeleton`；空态用 `EmptyState` 给出明确下一步；断网或失败用 `Banner` 并附可执行的「重试」按钮；正常填表不用黄色警告，提交期间用 `isLoading` / `isDisabled` 防重入。
  - Props 与中文排版：`Button`、`Badge`、`Tabs` 等文案走 `label`（`Text`、`Heading` 走 children）；布尔属性以 `is` / `has` 开头；输入控件用 `value` + `onChange`。正文保持默认 14px，辅助说明最小 12px（`type="supporting"` / `size="sm"`），**禁止**使用低于 12px 的字号（`size="xsm"` / `2xs` / `3xs` / `4xs` / `--font-size-xs`）或将 `type="code"` 缩至 `size="sm"`。
  - **禁止手写原生 `<div>`、`<span>`、`<button>`、`<input>`**，也不要硬编码亮/暗色值；所有可见文案、占位符、按钮和报错均使用清晰简洁的中文。
- **宽窄屏与真实体验核对**：使用响应容器宽度布局，长中英文与路径设置 `overflowWrap: "anywhere"` 或合理 `maxLines`，避免溢出或遮挡；交付前除确保 `skynet-app check`（自动同步 `protocol.json`、边界检查、`tsc --noEmit` 与 `astryx doctor --built`）零错误外，还需在测试槽实际打开页面核对宽窄屏、浅深色、长中文、空态、断网和失败重试。
