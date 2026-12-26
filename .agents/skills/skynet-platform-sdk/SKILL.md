---
name: skynet-platform-sdk
description: 在开发、重构或扩展 skynet_agent 服务端项目（gateway、app_center、app_builder、sandbox_manager、agent、新业务应用或 platform_sdk/skynet_base）时使用，用于导航通用底座 skynet-base 与本仓平台层 platform_sdk 能力、决定新代码放本地/platform_sdk/skynet_base，以及执行跨项目复用巡检。纯客户端改动或简单文案修改不启用。
metadata:
  short-description: 引导复用 skynet_base 底座与 platform_sdk 平台层并防止重复造轮子
---

# `skynet-platform-sdk` 开发与复用引导

本仓服务端采用**三层结构**：业务节点（`gateway` / `app_center` / `app_builder` / `sandbox_manager` / `agent`）→ 本仓定制层 [server/platform_sdk/README.md](../../../server/platform_sdk/README.md) → 跨项目通用底座 [server/skynet_base/README.md](../../../server/skynet_base/README.md)。

> 通用底座规范、编码红线与 `SB-*` 经验指引以底座自带 Skill [skynet-base](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准。

## 1. 先按需查能力，再动手写代码

| 你要做什么 | 先读哪里 |
| --- | --- |
| 通用 Skynet 节点/服务/RPC/`base_error`/热修/`config.loader`/`database.base`/`cluster.auth`/`helper/*` | [skynet-base Skill](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 与 `server/skynet_base/docs/` |
| `platform.config.load`、`platform.app_host`、`.app_endpoint`、`database.app`、`network/{frame,fragments,protocol}`、`k8s/*`、`helper.process_runner`、跨端 `agent_runtime` 与测试脚手架 | [server/platform_sdk/README.md](../../../server/platform_sdk/README.md) |
| 服务端第 2 层领域预制环境镜像（`libarchive`、`kubectl`/`crane`、工作区与浏览器基础镜像）及离线流（`export-env` / `import-env` / `OFFLINE=1` / `dev-shell`） | [server/env/Dockerfile](../../../server/env/Dockerfile) · [开发指南](../../../docs/DEVELOPMENT.md) · [配置说明](../../../docs/CONFIGURATION.md) |
| 新业务应用接入、`/opt/skynet/deploy.json` 与上线运维 | [开发指南](../../../docs/DEVELOPMENT.md) · [配置说明](../../../docs/CONFIGURATION.md) |

## 2. 放业务节点、`platform_sdk` 还是 `skynet_base`？

1. **纯 Lua/Skynet 通用能力**（不含平台协议、`common/`、`app_center` 等本仓专有语义，未来游戏服也能直接复用）：进入 `server/skynet_base/` 并跑 `check_base_sdk.py`。
2. **本平台跨 ≥ 2 个节点共用**（含平台协议、应用宿主、K8s 编排、`agent_runtime` 跨端 C 能力）：放入 `server/platform_sdk/` 并同步更新 [server/platform_sdk/README.md](../../../server/platform_sdk/README.md)；本仓服务端专属的系统包与外部下载依赖（`libarchive`、`kubectl`/`crane`、工作区系统包、Playwright/Chromium）统一冻结在 [server/env/Dockerfile](../../../server/env/Dockerfile)。
3. **仅单节点用到或需求易变**：留在对应节点 `src/service/<name>/` 或 `src/lualib/`，切勿过早抽象。

## 3. 本平台强制红线

- **统一配置入口与安全边界**：本仓 5 个节点与 `etc/app` 的 `etc/cfg/init.lua` 一律调用 `require("platform.config").load(schema)`，强制 `cluster.auth == "allowlist"`（拒绝 `"none"`）。
- **外部进程红线**：外部命令统一走 `helper.process_runner`（Skynet 内必传 `skynet = skynet`）。
- **分层预制环境与零联网构建红线**：所有 `apt-get`、`curl`、`npm`、`playwright` 等外网下载只允许出现在第 1 层 `server/skynet_base/Dockerfile` 或第 2 层 [server/env/Dockerfile](../../../server/env/Dockerfile)；`platform_sdk` 与全部业务节点 Dockerfile 严禁联网（构建期强制 `BUILD_NETWORK=none`）。无网内网开发走 `make -C server export-env` / `import-env` + `OFFLINE=1`。
- **底座纯净度与 Submodule 纪律**：严禁在 `server/skynet_base/` 引入本仓专属路径、模块名或字面量，也严禁为其开设本仓定制分支；就地修改底座前先 `git -C server/skynet_base switch main`，遵循 [防分叉与四步联调纪律](../../../server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律)。

## 4. 自检与定期跨节点整合巡检

```bash
python3 server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py
python3 -B .agents/skills/skynet-platform-sdk/scripts/test_check_platform_sdk.py
python3 .agents/skills/skynet-platform-sdk/scripts/check_platform_sdk.py
python3 .agents/skills/skynet-platform-sdk/scripts/check_platform_sdk.py --audit
```

常规模式自动检查：① `platform_sdk` 资产文档覆盖；② 根文档（`AGENTS.md`、`README.md`、`编码与协作规范.md`、`隐式约定.md`、`LESSONS.md`）、服务端规范（`server/AGENTS.md`、`server/编码与协作规范.md`、`server/隐式约定.md`）、`client/AGENTS.md`、`platform_sdk` 文档与 `docs/**/*.md` 的 LF 末尾单换行、链接、锚点及禁止硬编码源码行号；③ 跳过 Lua 字符串字面量并完整剥离行/块注释后拦截平台层与业务节点的 `socket.bind`，以及除精确白名单（`platform/config.lua` 的 `skynet.getenv`、`helper/process_runner.lua` 的 `os.getenv`）外所有平台与业务 `src/` 中的 `os.getenv` / `skynet.getenv`。
