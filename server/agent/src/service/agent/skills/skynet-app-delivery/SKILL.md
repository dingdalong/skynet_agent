---
name: skynet-app-delivery
description: Skynet 独立应用从需求对齐、脚手架初始化、本地离线自检打包到验证交付的标准操作手册。
---

# Skynet 独立应用开发与交付操作手册

## 1. 开发前先对齐关键决策

接到新应用需求时：
- 先评估是否存在关键分叉（如数据模型、核心页面交互、权限范围、是否需要持久化或外部网络）。
- 如有未决问题，调用 `ask_user` 一次性给出清晰的结构化选项与推荐默认项；与用户确认方案后连续完成实现、测试与自检，不要频繁中断。
- 动手写代码前，先按需调用 `read_skill("skynet-app-server")` 与 `read_skill("skynet-app-client")` 核对两端约束。

## 2. 使用工作区离线工具链初始化骨架

工作区容器内置统一命令 `skynet-app`（完全离线，无需联网装依赖）：

```bash
skynet-app init <app-id> <应用中文名>
```

示例：`skynet-app init demo-notes 便签`

初始化后会在当前工作区生成 `server/` 与 `client/` 标准应用骨架（具体目录与文件约定见 `skynet-app-server` 与 `skynet-app-client`）。

> 如工作区已有既有项目，先用 `find_files` / `read_file` 查看现有目录结构，不要覆盖已有代码。

## 3. 实现与离线自检闭环

按以下顺序迭代：
1. **先定协议与部署清单**：在 `server/proto/<app-id>/schema.proto` 定义全部 `*Req` / `*Res` / `*Ntf` 消息，核对 `server/deploy.json` 中的 `main.schema`、`memoryMiB`、`egress` 与 `settings`。修改 `.proto` 后运行 `skynet-app check` 会自动同步更新 `client/src/protocol.json` 并静态编译 CSP 安全的编解码器。
2. **实现服务端与单测**：编写 `server/src/service/<service_name>/init.lua`（含 `database.app` 持久化与多用户隔离）并在 `server/tests/unit/` 补齐 Busted 单元测试。
3. **实现前端 Actor 与 UI**：完善 `client/manifest.json`、`client/src/runtime.ts` 与基于 Astryx 的 `client/src/view.tsx`（含空态、加载态、错误反馈与窄屏适配）。
4. **运行完整离线自检**：
   ```bash
   skynet-app check
   ```
   `skynet-app check` 依次校验：
   - `server/deploy.json` 格式与安全白名单（必填 `main.schema`、禁止 `sandboxes`、禁止覆盖平台保留键）
   - `server/VERSION` 与 `client/manifest.json` 一致性及规范性（含已声明 `store` 图片魔数、像素尺寸与体积）
   - 协议合法性（底座 `check_protocol.lua`）
   - Lua 跨层模块名冲突检查（底座 `check_modules.lua`）与语法检查
   - 服务端 Busted 单元测试
   - 客户端 TypeScript 类型检查（`tsc --noEmit`）与 Astryx 组件规范检查（`astryx doctor`）

   常规 `skynet-app check` 在测试槽开发期允许暂缺展示图或文字说明并给出提醒；准备提交正式上架前，请运行 **`skynet-app check --release`** 确认 6 项正式上架资料全部齐备。任何一项失败必须修复并重跑直至通过。

## 4. 提交并推送至平台 Gitea 受保护主分支 `main`

自检全部通过后，将源码提交到本地 `main` 分支并通过受控工具推送至平台 Gitea 私有仓库（沙盒无任何 Gitea Token，由主容器通过隔离裸仓 `git bundle` 完成，单仓历史上限 `512 MiB`）：

1. 首次拉取：在应用立项获批后调用 `app_repo(action="clone", app_id="<app-id>")`（空仓库会在工作区直接执行 `git init -b main`）；
2. 日常提交与推送：在工作区执行 `git add -A && git commit -m "..."`（确认工作区干净，不夹带 `package.json`/`vite.config.*`/`.env`/软链等白名单外文件；脚手架生成的 `client/tsconfig.json` 与 `client/src/protocol.json` 由平台构建时独立重生成），再调用 `app_repo(action="push", app_id="<app-id>")` 获取 40 位 `commit_sha`；
3. 拉取远端更新：调用 `app_repo(action="pull", app_id="<app-id>")` 快进合并远端 `main`。

## 5. 测试槽部署、浏览器验收与正式发布

使用内置的 5 个受控工具完成仓库同步、平台封闭编译、真实隔离验收、上架前 AI 审查与发布：
1. **立项、资源审批与平台封闭构建部署测试槽**：调用 `deploy_test_app(app_id, commit_sha?, name?, description?, app_dir?, reset?, as_admin?)`：
   - 若 `app_id` 尚未立项，会幂等提交立项申请并返回 `pending_create`；提醒用户在应用中心批准立项（即使发起者是管理员也须在应用中心人工批准）；
   - 立项获批后，先确保工作区干净并已用 `app_repo(push)` 将最新提交推送至 `main`，再调用 `deploy_test_app` 提交 40 位 `commit_sha`（不传时默认校验工作区干净并取当前 `main` 的 `HEAD`）；
   - 测试槽默认额度为 `512 MiB` 内存、关闭出网、无持久化存储卷；若 `deploy.json` 申请超出已批准额度，构建器会直接拦截返回 `pending_test_quota`（不编译不推镜），须等应用中心管理员批准后再调用 `deploy_test_app`；
   - 测试槽使用与正式版完全隔离的独立运行参数 `test_settings`（绝不读取正式槽机密参数）。若 `deploy.json` 声明了尚未配置的必填或机密参数，`deploy_test_app` 会先登记测试镜像并返回 `needs_test_settings`，提醒用户前往「应用中心 → 服务管理 → 应用详情 → 隔离测试槽」填写并保存测试参数后自动启动；
   - 立项、额度与必填测试参数均就绪且当前用户为该应用管理员时，平台独立构建器直接从 Gitea `main` 历史拉取原始源码并在隔离沙盒完成服务端校验与前端封闭编译，推镜至 Gitea 私有仓库并拉起隔离测试槽（等待上限 480 秒，超时请刷新应用中心测试槽状态核对 `build_id`/`commit_sha`）；
   - 如需清库重置测试数据再显式传 `reset: true`（**常规部署与回归默认不传 `reset`**，避免无故清空测试库与测试卷）；如需以普通用户视角验收权限隔离，传入 `as_admin: false`；
   - 成功时返回不可变 `commit_sha`、`@sha256` 摘要与一次性测试子域链接（`http://skynet-test-<hash>-<port>.localhost:<port>/#test-ticket=...`）。
2. **真实浏览器端到端验收**：
   - 立即使用 `browser` 工具 `navigate` 打开返回的 `test_url`：Web 宿主会自动兑换 2 小时测试会话、下载并直接打开测试槽 `.skapp`；
   - 通过 `snapshot` / `click` / `fill` / `reload` / `wait` / `console` / `screenshot` 验证完整交互、刷新后的数据持久化、异常输入与视觉布局：
     - 验证刷新持久化请直接调用免审的 **`browser(action="reload")`**（依靠已兑换的测试会话 Cookie 恢复登录），**不要重复 `navigate` 一次性 `#test-ticket` 链接**；
     - 连续点击多个按钮（如按键面板、步骤按钮）优先用免审批量 **`click(refs=[...])`**（支持重复引用），减少反复快照与 `evaluate` 拼脚本；
   - 若服务端启动或运行异常，调用 `get_test_logs(app_id)` 查看测试槽 Pod 尾部日志定位修复，再重新 `skynet-app check` → `git commit` → `app_repo(push)` → `deploy_test_app`；
   - **补齐正式上架视觉素材与资料**：测试槽功能验收通过后，在浏览器打开真实核心界面截图（或导出清晰 PNG/WebP 界面展示图 `1–5` 张）保存至 `client/store/screenshots/`，并在 `client/store/icon.png`（或 `.webp`）准备好 `256–1024px` 正方形应用图标，同时在 `client/manifest.json` 补齐 `description`、`store.category`、`store.introduction`、`store.releaseNotes`、`store.icon`、`store.screenshots`，运行 `skynet-app check --release` 通过后 `git commit` → `app_repo(push)` → 再调用一次 `deploy_test_app` 将完整展示资料编入测试槽不可变镜像；验收完毕后调用 `browser` 的 `close` 关闭会话。
3. **上架前 AI 辅助审查**：
   - 完整测试槽镜像（含正式上架资料与展示图）验收通过后，调用免审工具 `ai_review_release(app_id)`，由 Agent 主容器裸仓直读 Gitea 对应 `commit_sha` 原始全栈源码（含前后端源码与 `app_meta`）执行安全与质量红线审查（`R1`–`R7`）；
   - 同一 `(commit_sha, image_id, reviewed_name)` 产出 `completed` 报告后不可重复刷覆盖。若报告指出真实漏洞或规范问题（如 `R1` 多用户越权、`R2` 缺少管理鉴权、`R4` 缺少查询上限或临时文件清理、`R7` 动态加载代码），先修复代码、重新 `skynet-app check --release` → `git commit` → `app_repo(push)` → `deploy_test_app`，再重新调用 `ai_review_release` 复核。
4. **提交正式发布**：
   - 确认审查通过，或虽有警示/高风险/未完成但确属合理例外时，调用 `submit_release(app_id, name?, exception_note?)` 将测试槽已审的同一个 `@sha256` 镜像提交为应用中心正式发布待审申请（服务端会强制校验 6 项上架展示资料齐备；合理例外时在 `exception_note` 中用简洁中文写明原因供审批管理员核实，勿与 `reason` 混淆；提交名称须与已审测试槽一致）；
   - 告知用户可在应用中心测试槽详情点击「打开测试版」人工复核（不顶掉主会话），确认 AI 报告、上架图标与展示图预览及权限清单后在应用中心批准正式发布。
