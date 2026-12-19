# 客户端开发规范

本文件及同目录配套文档补充[仓库公共规范](../AGENTS.md)，适用于客户端开发。
端内开发和验收查[编码与协作规范](编码与协作规范.md)相应章节。涉及宿主交互、应用协作、权限、应用包或恢复等运行契约时查[隐式约定](隐式约定.md)。

## 架构与体验

- 客户端使用 React DOM 和 Astryx 官方组件构建宿主工作区与独立 Web 子应用。macOS 与 iOS 入口均在 `apps/host`。
- 客户端开发遵循[客户端运行时规范](../docs/architecture/CLIENT_RUNTIME.md)，UI 开发前同时阅读
  [客户端设计规范](../docs/design/CLIENT_DESIGN.md)；资源所有权、调用与恢复规则见本目录隐式约定。
- 宿主、子应用与模板共用下方 Astryx 托管规范和同一套官方组件。工作区按可用宽度支持分屏。组件缺口按客户端设计规范单独记录。
- macOS、iPhone/iPad 模拟器已接入，iOS 真机与 App Store 发行尚未验收。
  Linux 默认使用仅回环访问的 Chromium Web，浏览器宿主和 iframe 合成位于 `packages/web-host` 和 `apps/host/web`。本地 `k3s` 部署中 `web-client`（Nginx）作为普通 ClusterIP Pod 监听 `0.0.0.0:18788`，由同目录 `local-entry` 极薄 `hostNetwork` 转发监听 `127.0.0.1` 的 Web 端口与原生 Gateway 流转发端口，并经 CoreDNS 动态解析转发至普通 Pod `gateway.<project>-core.svc.cluster.local`。
  其他平台接入前必须实现对应的宿主、资源与隔离适配器。
- 当前内置设置、应用中心与 Agent 对话。宿主登录后统一向获得 `user.identity` 权限的应用提供用户身份。
  Agent 支持云端项目工作目录、流式消息、模型选择、`ask_user` 提问卡片、`steer` 运行中插话、取消和重试，以及通过内置 Skills、独立测试槽与审批流程完成独立应用的端到端开发与发布。

<!-- ASTRYX:START -->
Astryx v0.7.17 · 174 components
CLI: run every command as `pnpm exec astryx <cmd>` (shown below as `astryx ...`).

SETUP (once, in app entry e.g. main.tsx) — without these, components render unstyled:
  import "@astryxdesign/core/reset.css";
  import "@astryxdesign/core/astryx.css";

WORKFLOW — start every page from a template, never from scratch:
1. `astryx build "<idea>"` — names the template to scaffold from and the parts it lacks.
2. `astryx template <name> <path>` — scaffold it; keep its frame, gap and padding; replace the content.
3. `astryx component <Name>` to read props before using one; `astryx template <Block>` prints a block example to read for a part it lacks. Astryx names differ from other libraries: buttons, badges, tokens and tabs take their text in `label` (Text, Heading and Link take children), booleans start with `is` or `has` (`isOpen`, `isDisabled`), and every input takes `value` and `onChange`.
Changing an existing page? Keep it: skip step 2 and add components inside its sections; read a block example when it helps.
Before you deliver a build, run `astryx doctor --built <dir>`; don't deliver it if it fails.

RULES:
- No <div> — components handle all layout and spacing.
- Read `astryx docs layout` before changing a template's frame.
- Dense data = rows (Table, List/Item), not Card-wrapped lists. Badge = counts only.
- Style with component props first, then tokens (var(--color-*|--spacing-*|--radius-*)). No raw hex/px. No StyleX/Tailwind compiler here — don't use xstyle/utility classes directly. Some templates use StyleX and need a compiler plugin; see `astryx docs styling-overview`.
- THEMES: palettes and custom colors go through the theme, never :root overrides; so does a denser or roomier app (`editor set <name> spacing tight`), never gap and padding changes page by page. A change to one kind of part (the sidebar, its selected item, the gaps in a form) is a theme change too, not props on one page: `editor how "<ask>"` names the `set … --on <part>` line. No app yet: `astryx experimental theme preview app <dir>` makes a starter app that shows the theme. To make or change a theme (colors, fonts, corners, spacing, a look from a picture), prefer the experimental theme editor over hand-written theme files: `astryx experimental theme editor new <name> --like neutral`, then `editor set <name> <thing> <value>` or `editor how "<what you want>"`; wire it with `astryx theme add <name>`; after each change look at it with `astryx experimental theme editor show <name> --png` (takes pictures of real components) and open the PNGs it writes; a theme change is not done until you have looked at the pictures. In code, extend an imported theme to customize it; `theme eject <slug>` only forks source. See `astryx docs theme`.
- SELF-CHECK: re-read the file; replace any raw <div>/<span>, imported .css/@apply, or hardcoded #hex/px with the component or a token.

`astryx help` lists every command. Key ones beyond the workflow:
  search "<query>"   find any component / hook / doc / template
  discover <words>   integrations you could add
  docs <topic>       getting-started, principles, tokens, theme … (`astryx docs` lists all)
  docs cli           commands and API reference
  docs authoring     build an integration package, and every field it holds
  upgrade --from <old version> --apply   run after a dependency bump
To remove this block, run `astryx init --remove-agents`, which removes it from the agent files at the project root and in the folder you run it in; from any other file it leaves, delete everything from ASTRYX:START to ASTRYX:END.
<!-- ASTRYX:END -->
