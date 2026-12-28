# Skynet 液态玻璃设计系统交互展示台

面向设计评审与体验选型的**轻量交互工作台**（仅用于本地开发评审，不进入任何正式客户端打包产物）。

## 作用

在不改动任何正式产品代码的前提下，直接挂载真实的 `@astryxdesign/core`、`AppearanceSection`（含真实 S1 统一 E2 缩略图预览）、`InfoPopover`、`LiquidGlass` 及宿主 `PanelToolbar` 结构，实时对照：

1. **跨文档浮层与菜单统一磨砂**：复现当前“宿主菜单磨砂、子应用菜单与 `InfoPopover` 实底”的真实断层，一键切换为共享磨砂候选，并同步验证 Agent 模型选择 `Popover` 与危险确认 `AlertDialog` 保持实底不被误伤。
2. **宿主窗口工具栏胶囊微调**：对照单窗、双窗分屏（左活动 / 右非活动）与 `430px` 窄屏下，现有扁平胶囊与候选微光胶囊的层次与溢出菜单。
3. **基础控件官方原样核验**：直观操作 Astryx `0.7.17` 原生 `Switch`、`Slider`（连续与离散）、`SegmentedControl`、`DropdownMenu`、`InfoPopover`、`AlertDialog`，附对应 LiquidUI 官网参考链接与实时交互日志。

## 启动方式（仓库根目录）

```bash
# 打包并启动本地回环预览服务（默认 http://127.0.0.1:18795/，Ctrl+C 退出并释放端口）
node client/tooling/liquid-glass-calibration/design-system/run.mjs

# 指定端口
node client/tooling/liquid-glass-calibration/design-system/run.mjs --port 18895

# 仅验证 esbuild 打包（不常驻服务）
node client/tooling/liquid-glass-calibration/design-system/run.mjs --build-only
```

所有构建产物均写入已 gitignore 的 `client/test-artifacts/liquid-glass/design-system/preview/`。
