# Dock Liquid Glass 光学标定与回归工具集

本目录存放 **开发验收专用** 的 Liquid Glass 程序化光学标定工具链，用于针对 macOS 27 原生 `NSGlassEffectView (.clear)` 进行统一 sRGB 像素对齐、分区域去稀释误差评估、5 阶段数值自动标定、正式宽窄屏几何实测、亚像素平移探测与正式打包组件实拍。

- **零运行时依赖**：本目录不进入任何正式客户端打包产物（`dist/workspace`、`dist/web`、macOS/iOS App）。
- **单一真源**：`calibrator.ts` 与 `eval-render.ts` 直接导入正式着色器 `../../packages/ui/src/liquidGlassCore.ts`，确保标定与正式运行（Dock、桌面顶栏与 `<LiquidGlassRegion>`）完全一致。
- **二进制产物隔离**：所有生成的测试图、原生真值截图、对照图与 JSON 报告均写入已 gitignore 的 `client/test-artifacts/liquid-glass/` 子目录。

## 文件清单

| 文件                                                            | 作用                                                                                                                                                                                                                                                                         |
| --------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `run-calibration.sh`                                            | 一键端到端复现脚本：从全新空目录执行资源拷贝、测试图生成、原生采集/归一化、5 阶段 GPU 标定、批量对照渲染、正式组件实测/实拍与图表合成                                                                                                                                        |
| `make-srgb-charts.swift`                                        | 生成 4 套显式 `CGColorSpace.sRGB` 2560×1600（2× Retina）光学测试图（含严格隔离验证图 `chart-validation.png`）                                                                                                                                                                |
| `native-optical.swift`                                          | 在真机 macOS 27 聚焦窗口（`window.colorSpace = .sRGB`）中渲染原生 `NSGlassEffectView`（`.clear` / `.regular`），支持原有 `grid` / `val` / `real` / `prod-wide`（92/236/596pt）/ `prod-narrow`（92/228/296pt）及 `--borderless` + `custom:<spec.json>` 实测胶囊尺寸与圆角布局 |
| `normalize-srgb.swift`                                          | 将窗口抓图统一归一化到显式 `CGColorSpace.sRGB`，消除显示器 ICC 配置差异                                                                                                                                                                                                      |
| `baselines.ts`                                                  | 保留 `v4`（标定前）、`Cal-R2`（第 2 轮）、`Cal-R3`（阶段 1A 历史基线，28pt pad + 4-tap FD 法线）与实验性 `S2` 13 点模糊核，用于多方对照与历史基线复现                                                                                                                        |
| `calibrator.ts`                                                 | 5 阶段 GPU 自动标定器：区分并同条件实测 `v4`、`Cal-R2`、`Cal-R3 (1A Historical, 28pt pad)` 与正式 `S1 (Unified E2 Optics, 2pt pad)`，输出分区域误差、亚像素平移波动与正式宽度 GPU 耗时（`calibration-result.json`）                                                          |
| `wk-calibrator.swift` / `wk-calibrator.html`                    | 在真机 macOS `WKWebView`（Metal WebGL）中运行 `calibrator.ts`                                                                                                                                                                                                                |
| `eval-render.ts` / `wk-eval-batch.swift` / `wk-eval-batch.html` | 使用正式 `S1`（`LIQUID_GLASS_ACTIVE_PARAMS`）与历史基线（`v4`、`Cal-R2`、`Cal-R3 (1A Historical)`）批量渲染全部测试图、真实壁纸、正式宽窄屏与 3 行亚像素平移序列                                                                                                             |
| `measure-production-dock.swift`                                 | 加载正式打包 `workspace/index.html`，实测 `Launchers.tsx` 在宽屏与窄屏下的 `getBoundingClientRect()` 与 `borderRadius`                                                                                                                                                       |
| `capture-prod-app.swift`                                        | 加载正式打包 `skynet agent test.app/Contents/Resources/workspace`，实拍 6 套壁纸与窄屏真实 Dock                                                                                                                                                                              |
| `make-eval-visuals.swift`                                       | 从实测图像与 `calibration-result.json` 动态读取全部指标，按严格 1:1 原比例合成对照图（含 `S1 vs Cal-R3(1A)` 留出对照）、误差热力图、六组光学曲线图、3 行亚像素探测图与正式组件实拍总览                                                                                       |
| `dynamic/`                                                      | 阶段 1B Dock 动态标定与正式组件交互复现工具集（原生主动拖拽采集/追踪/曲线拟合 + 正式 `<Launchers />` + `S1` 全场景 `WKWebView` 验证与 1:1 图表生成），详见 [dynamic/README.md](dynamic/README.md)                                                                            |
| `shared/`                                                       | 阶段 3D.5 共享 S1 与公共 UI 验收工具集（真实折射负对照、区域动态增删与纯位置变化、滑块竞态/取消、真实 `app-bootstrap.ts` 沙盒 iframe 跨应用快照同步、图片引用释放与 `app-toolchain` 6 组合模板依赖校验）                                                                     |
| `compare/`                                                      | 顶栏可读性诊断与三方液态玻璃对照实验工具集（A 正式 S1 / B LiquidUI / C macOS 原生 `NSGlassEffectView`），支持显式 sRGB 顶栏+Dock 压力图、双引擎（WKWebView + 本机硬件 Metal Chromium）采集与分项性能基准，及回环交互评审页                                                   |

## 资源源路径

- **6 套真实壁纸**：`client/packages/workspace/src/artwork/{forest,coast,dusk}-{light,dark}.webp`
- **正式内置图标**：`client/packages/tokens/artwork/{agent,settings,app-center}.webp`
- **正式打包工作区**：`client/test-artifacts/macos/skynet agent test.app/Contents/Resources/workspace`（由 `make macos-test-app` 生成，缺失时回退至 `client/dist/workspace`）

## 全新空目录一键复现（macOS 27 真机）

### 方式一：完整端到端（含实时采集 14 张 macOS 27 原生真值图）

调用终端需在「系统设置 → 隐私与安全性 → 录屏与系统录音」中获得授权，以便 `screencapture -x -o -l <window_id>` 抓取聚焦态 `NSGlassEffectView`：

```bash
make macos-test-app
bash client/tooling/liquid-glass-calibration/run-calibration.sh \
    client/test-artifacts/liquid-glass/cleanroom
```

### 方式二：复用同系统版本已采集的原生 sRGB 真值图（无终端录屏权限环境）

```bash
make macos-test-app
bash client/tooling/liquid-glass-calibration/run-calibration.sh \
    client/test-artifacts/liquid-glass/cleanroom \
    --reuse-native client/test-artifacts/liquid-glass/optical
```

脚本会自动完成以下 7 步并写入全新空目录：

1. 从 `packages/workspace/src/artwork/*.webp` 与 `packages/tokens/artwork/*.webp` 复制壁纸和图标，并复制 `wk-calibrator.html`、`wk-eval-batch.html` 至临时静态目录。
2. 编译运行 `make-srgb-charts.swift`，生成 4 套显式 sRGB 2560×1600 光学测试图。
3. 编译 `native-optical.swift` 与 `normalize-srgb.swift`，抓取并归一化全部 14 张原生 `.clear` 真值图（或复用指定目录的同版本 sRGB 真值图）。
4. 启动临时本地 HTTP 服务，使用 `esbuild` 打包 `calibrator.ts` 并在真机 `WKWebView` 中运行 5 阶段自动标定，输出 `calibration-result.json`（显式区分 `Cal-R3 (1A Historical)` 与 `S1 (Production)`）。
5. 打包运行 `eval-render.ts`，渲染 `v4`、`Cal-R2`、`Cal-R3 (1A Historical)` 与 `S1` 全部对照图及 3 行亚像素平移序列。
6. 运行 `measure-production-dock.swift` 输出 `production-dock-geometry.json`，并运行 `capture-prod-app.swift` 实拍正式打包组件的 6 套壁纸与窄屏画面。
7. 运行 `make-eval-visuals.swift`，动态读取 `calibration-result.json` 与全部实测 PNG 生成严格 1:1 原比例可视化报告。

## 动态标定与 1B 正式交互复现

详见 [dynamic/README.md](dynamic/README.md)，支持从全新空目录一键执行原生主动拖拽轨迹拟合与正式 `<Launchers />` + `S1` 全量交互验证。

## 共享 S1 与公共 UI 复现验证（3D.5）

从全新空目录一键执行 WKWebView、Chromium、真实 `app-bootstrap.ts` 沙盒 iframe、Docker `app-toolchain` 双模板 6 组合及 16 项定向负向变异自检：

```bash
bash client/tooling/liquid-glass-calibration/shared/run-shared-verify.sh \
    client/test-artifacts/liquid-glass/shared-cleanroom \
    --chromium --toolchain --negative-test
```

## 顶栏可读性与三方液态玻璃对照实验（`compare/`）

面向正式顶栏与 3 图标 Dock 的三方同条件对照工具：

- **样本 A（正式 S1）**：直接挂载正式 `<Launchers />`（宽屏 1280×800 注入 `--window-controls-end: 72px`、窄屏 430×800 紧凑态），通过构建期代理注入压力图而不改动产品代码；测默认 `35` 及两端 `0`、`100`。
- **样本 B（外部 LiquidUI）**：隔离加载上游预构建产物，不进入正式依赖或锁文件：
    - 来源：`https://github.com/Leo66Gao/Liquid-Glass`
    - 锁定提交：`01f29ff73e0e64cae9b8481ed23d9cc4cb596c75`（`liquidui@0.4.0`）
    - 压缩包 SHA-256：`44341896c0ace1de6aad49a30ac1441bff4322b2ea3e65c0b71dbd4d7f98ac13`
    - 许可证：MIT（解包保留 `LICENSE` 至隔离运行目录，禁用任何安装与构建脚本）
- **样本 C（macOS 原生）**：调用 `native-optical.swift --borderless` 按实测 DOM 几何 JSON 采集 `NSGlassEffectView`（`.regular` / `.clear`）无字光学底板并经 `normalize-srgb.swift` 归一化到 sRGB（每次切场显式重申应用激活与 key 窗口、校验 `active=1 key=1`、连续双帧稳态检查、Clear 清晰信号门禁与宽/窄窗口隔离及窄屏先采交叉校验）。仅作底板折射与同前景叠图参照，不含原生 vibrancy 自动变色。
- **样本 D（局部增强候选，`compare/candidate.tsx`）**：仅因任务 2 测出正式 S1 (35) 在深色壁纸 `⌘K`（`2.79~3.44:1`）及压力图（`1.0~2.3:1`）存在可复现差距而触发。保留 `dusk`（暮色）作为未参与调优的留出复验壁纸，单因素分列验证：
    - `d-token`（D1）：仅将顶栏及设置预览胶囊内次要文字令牌重映射到 Astryx 主前景语义令牌 `--color-text-primary`，零着色器改动、零 Dock 改动；
    - `d-scrim`（D2）：仅对顶栏及设置预览激活态 S1 胶囊叠加单层语义表面轻衬底（浅色 44% / 深色 52% `--color-background-surface`），保留边缘折射、不改全局默认强度 `35` 或 Dock 默认值。
    - 同时复用正式 `<AppearanceSection />` 单独核验桌面与设置预览一致性、浅深切换、减少透明度、增强对比度、减少动效与无 WebGL 回退。
- **样本 E（S1 光学改进实验与消融构建，`compare/opticsVariants.mjs` / `compare/opticsSweep.ts`）**：在不修改任何正式产品代码的前提下，通过 esbuild `onLoad` 钩子仅在内存里对当前正式 `client/packages/ui/src/liquidGlassCore.ts` 执行严格单次命中（`matchCount === 1`）的最小差异替换并校验源码 SHA-256。内置无差异对照组 `e-identity`（逐像素 `MAE = 0`）、单因素消融（`e-ablate-2a` / `e-ablate-2b` / `e-ablate-2c` / `e-ablate-2d`）、旧版 `e-legacy-calr3` 历史对照与边光探索项（`e-2d-hairline` / `e-2d-rim`），支持 30–92px 多高度与 0.25px 亚像素探针、滑块 `0/20/35/60/100` 重影检查、Dock 1/3/6 槽位及真 `prefers-contrast: more` / `WEBGL_lose_context` 恢复验收。

### 运行命令（仓库根目录）

```bash
# 全量运行（生成显式 sRGB 压力图 -> WKWebView -> 宿主机硬件 Chromium -> macOS 原生采集 -> 汇总报告）
node client/tooling/liquid-glass-calibration/compare/run.mjs

# 对已有采集目录单独重生成报告与 1:1 局部裁切图
node client/tooling/liquid-glass-calibration/compare/report.ts client/test-artifacts/liquid-glass/compare/<run>

# 启动仅回环监听的本机交互评审页（含盲选随机顺序与原尺寸切换；可指定 optics-final 等目录）
node client/tooling/liquid-glass-calibration/compare/run.mjs --preview client/test-artifacts/liquid-glass/compare/optics-final

# 复现正式 S1 与单因素消融 / 历史对照实验及性能回归（复用同机原生基线）
node client/tooling/liquid-glass-calibration/compare/run.mjs \
  --optics-sweep "e-identity,e-ablate-2c,e-legacy-calr3" \
  --recommended e-identity \
  --with-perf --with-full-audit \
  --reuse-baseline client/test-artifacts/liquid-glass/compare/optics-task1 \
  --out client/test-artifacts/liquid-glass/compare/optics-verify
```

### 报告指标口径与门禁

- **固定掩膜对比度（`compare/report.ts`）**：通过纯白底+纯黑字固定高对比掩膜图锁定字形/图标覆盖区（向内 1px 腐蚀排除抗锯齿边缘），再从同布局真实成图与 `visibility: hidden` 无前景底图分别提取实测前景与底板像素计算 WCAG 2.1 对比度；以 `min(P10, 最差局部窗口均值)` 判定门槛（文字 `4.5:1`、图标 `3.0:1`），禁止用全图均值掩盖局部失败，也不会在低对比糊底场景漏检。
- **光学分区与物理计量（`compare/optics.ts` / `compare/optics.test.ts`，随 `make client-check` 自动执行）**：按 2× 像素中心与正式 S1 圆角矩形精确 SDF 划分为外侧 0–1px、内侧 0–1px、1–4px、4–中、中央、整个轮廓内与四角 7 个区域（旧 4px 内缩矩形统计单独保留），按引擎分列对比原生 Clear；另测 `stress-grid` 周期斜线与 `optics-ramp` 非重复单斜线直边位移、黑白阶跃 10%–90% 过渡宽、亮边/外暗线灰度、9 块灰阶与饱和色块偏差，以及独立未见复验图 `optics-unseen.png`。
- **自动异常拦截（`compare/report.test.ts`，随 `make client-check` 自动执行）**：自动识别并拦截隐藏前景引起底板材质变化（`MAE > 3.5` 标为不可比）、几何偏差 `> 1px`、裸背景色域/裁切失配、CSS 回退冒充 WebGL、软件渲染冒充硬件计时、非活跃磨砂窗口冒充 Clear、空白/损坏图像及样本缺失。
- **性能分列口径**：首次真冷启与热缓存重挂载分列；热态 `topbar-motion` / `dock-motion` 3 轮×45 帧的 `rAF` 间隔、主线程脚本耗时、WebGL `drawArrays` 与 LiquidUI Worker 分项耗时及 `subscribeFrames` 呈现间隔严格分列，不与 `calibrator.ts` 批量绘制加同步 `readPixels` 耗时混算。

所有输出写入已 gitignore 的独立目录 `client/test-artifacts/liquid-glass/compare/<run>/`（报告入口为 `<run>/web/report.html` 与 `<run>/report.json`）。
