---
name: skynet-app-client
description: Skynet 独立应用前端 .skapp 清单、同步 Actor runtime.ts、Gateway 通道通信与 Astryx UI 规范。
---

# Skynet 独立应用客户端开发规范

## 1. 目录结构

```text
client/
├── manifest.json       # .skapp 应用清单（打包后生成文件 SHA-256 哈希）
├── index.html          # 页面入口（UTF-8 + viewport-fit=cover + color-scheme）
├── tsconfig.json       # 由 skynet-app init 自动生成，含 @skynet/* 路径别名
└── src/
    ├── runtime.ts      # 同步 Actor 业务状态机（运行在宿主隔离运行时中）
    ├── view.tsx        # React 表现层（仅使用 Astryx 组件）
    └── styles.css      # 可选，仅补充布局/排版微调，不覆写 Astryx 令牌
```

## 2. 清单 `client/manifest.json` 规范

```json
{
  "schemaVersion": 1,
  "minimumHostVersion": 1,
  "stateVersion": 1,
  "id": "demo-notes",
  "name": "便签",
  "version": "0.1.0",
  "description": "轻量云端便签应用。",
  "permissions": ["gateway", "user.identity"],
  "networkOrigins": [],
  "actions": {}
}
```

- `id` 必须与服务端 `app_id` 完全一致；`version` 必须为 `X.Y.Z` 语义化版本；`description` ≤ 120 字符。
- 仅按需声明最小权限：
  - `gateway`：通过宿主唯一 WebSocket 连接向本应用服务端发送 Protobuf 请求并接收实时推送（推荐，无需额外鉴权）。
  - `user.identity`：读取当前登录用户的 `userId`、`username` 和 `systemRole`。
  - `storage`：由宿主持久化业务状态。
  - `network`：仅当需要直连外部精确 `wss://` 域名时声明，并配合 `networkOrigins`。
- **禁止**在普通业务应用中声明 `host.*` 宿主保留权限。
- 如声明导出 `actions`，每个 `input`/`output` JSON Schema 若为 `object` 必须显式设置 `"additionalProperties": false`。

## 3. 同步 Actor `src/runtime.ts` 与 Gateway 通信

- `runtime.ts` 使用 `defineApp`（`@skynet/app-runtime`）导出默认应用定义：
  - `initialState()`：返回可 JSON 序列化的初始状态（禁止函数、类实例、Map/Set）。
  - `start?(state)`：仅在业务实例首次启动时执行一次，可发出初始 `gateway.request` 加载数据。
  - `reduce(state, command)`：**必须是纯同步函数**（严禁 `async`/Promise/DOM/fetch），返回 `{ state, result?, effects? }`。
- 通过 `gateway.request` 效果调用本应用服务端协议：
  ```ts
  effects: [
      {
          id: "list-notes",
          kind: "gateway.request",
          input: {
              name: "DemoNotesListReq",
              payload: {},
          },
      },
  ]
  ```
- 宿主执行完效果后会把结果作为内部命令回调给 `reduce`：
  - 请求回调：`command.type === "$effect"`，其中 `payload` 含 `{ id, value?, error? }`。
  - 服务端主动推送：`command.type === "$gateway"`，其中 `payload` 含 `{ name, value }`（例如 `name === "DemoNotesChangedNtf"`）。
  - 宿主会在重连或初始化后自动通知 `$gateway` 通道状态变化，注意在 `start` 或收到重连事件后刷新列表，保持前后端一致。

## 4. Astryx UI 与交互规范（`src/view.tsx`）

- 视图层通过 `@skynet/app-sdk` 的 `app.command(type, payload)` 向 `runtime.ts` 发指令，通过 `@skynet/app-sdk/react` 的 `useAppSnapshot<State>()` 订阅状态，并用 `<AppBoundary>` 包裹根组件。
- **严禁**在视图层直接建立 WebSocket/fetch、创建 Worker 或跨应用读写数据。
- **只使用 Astryx 组件（`@astryxdesign/core`）**：
  - 布局与容器：`Layout` / `LayoutHeader` / `LayoutContent` / `VStack` / `HStack` / `StackItem` / `Card` / `Drawer` / `Dialog` / `Surface`。
  - 排版与控件：`Heading` / `Text` / `Button` / `IconButton` / `TextField` / `TextArea` / `Select` / `Checkbox` / `Switch` / `Badge` / `Banner` / `EmptyState` / `List` / `Spinner`。
  - **禁止手写原生 `<div>`、`<span>`、`<button>`、`<input>`**，也不要硬编码亮/暗色值（使用 Astryx 语义令牌以自动适配浅色与深色模式）。
  - 所有用户可见提示、占位符、按钮和报错信息必须使用清晰简洁的中文。
- 窄屏与宽屏自适应：使用响应容器宽度布局，长文本设置 `overflowWrap: "anywhere"` 或合理 `maxLines`，避免溢出或遮挡。
- 运行 `skynet-app check` 会自动执行 `tsc --noEmit` 与 `astryx doctor --built`，必须确保零错误、零原生 DOM 违规。
