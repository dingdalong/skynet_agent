---
name: skynet-server-template
description: 在开发、重构或扩展任意 Skynet 服务端项目（gateway、app_center、sandbox_manager、agent、新业务应用或 server_template 自身）时使用，用于检索模板 SDK 能力、判断新代码放本地还是进底座、遵循模板开发模式红线，以及执行定期底座整合巡检。纯客户端改动或简单文案修改不启用。
metadata:
  short-description: 引导复用与扩展 server_template 底座并防止重复造轮子
---

# `server_template` 开发与复用引导

本 Skill 只做按需导航、归属决策与巡检流程，不抄写源码明细。人类上手与部署入口在 [server/server_template/README.md](../../../server/server_template/README.md)，各主题能力地图与避坑边界统一维护在 `server/server_template/docs/`。

## 1. 动笔前按主题查地图（只读相关 1 份，再直读源码）

写服务端代码前，按任务类型只打开对应的主题手册，找到现成模块后再直接读源码核对最新签名，禁止黑灯瞎火盲写或重复造轮子：

| 本次要做什么 | 先读哪份主题手册 |
| --- | --- |
| 运行入口、决定代码放哪、扩展 `preload/luaext`、选 `class()`/继承、写 Sumneko 注释、热更新编码规范 | [patterns.md](../../../server/server_template/docs/patterns.md) |
| 启动节点、写 Skynet 服务或业务 Actor、节点内 `rpc.call*` 与并发重入 | [service-and-rpc.md](../../../server/server_template/docs/service-and-rpc.md) |
| 接入 `config.loader` 环境变量校验、通过 `.database` 读写或继承建索引 | [config-and-database.md](../../../server/server_template/docs/config-and-database.md) |
| 二进制帧/分片/Protobuf 协议、跨节点集群白名单与重连、控制面 `k8s/*` 工具 | [network-and-k8s.md](../../../server/server_template/docs/network-and-k8s.md) |
| `helper/*`（加密/哈希/protobuf/服务池/子进程）、共享 C 模块、`testkit/*` 与 `project.mk` | [helpers-native-and-testing.md](../../../server/server_template/docs/helpers-native-and-testing.md) |
| 新应用接入、`Dockerfile` 构建三检、`/opt/skynet/deploy.json` 与上线运维 | [README.md](../../../server/server_template/README.md) |

## 2. 放本地、增强旧模块、还是进 `server_template`？

1. **已有同类模块且职责一致、不含单业务假设**：优先**兼容增强现有模块**并补单测，不平行造第二套；若旧实现明显不适配，先提出整合重构方案，替换全部调用方后删旧代码。
2. **纯 Lua 标准库缺口**（极稳定、零业务语义，如 `table.*` / `string.*`）：放入 `server/server_template/src/lualib/luaext/<stdlib>.lua` 并在 `preload.lua` 预加载（接受不可热修代价）。
3. **跨节点通用基础设施**（加密、哈希、子进程、协议帧、K8s、配置校验器）：放入 `server/server_template/src/lualib/` 对应子目录。
4. **仅 1 个项目用到或需求易变**：**先留在当前业务项目的 `src/service/<name>/` 或 `src/lualib/`**，避免过早抽象污染底座。
5. **跨 ≥ 2 个独立服务端项目出现相同需求**：禁止复制粘贴，立即上提到 `server_template` 并统一合并两处。
6. **单项目专属逻辑与单项目 C 模块**：严禁放进 `server_template`。

## 3. 核心红线速检

- **路径与配置**：唯一路径真源 `server/server_template/etc/config.path`；`os.getenv` / `skynet.getenv` 只准进 `etc/cfg/` 与 `config.loader`。
- **类与注释**：有状态用 `class()` 且 `ctor` 显式声明全部字段，补齐具体 Sumneko `@class`/`@field` 注释（避免笼统 `table`）；无状态用纯模块表。
- **通信、管道与信号**：节点内统一 `rpc.call*`/`rpc.send`；协程让出防重入用 `skynet.queue` + `<close>` 守卫；外部命令走 `helper.process_runner`（Skynet 内必传 `skynet = skynet`），严禁在 Skynet 内对子进程管道用 `skynet.socket.bind`（`L-161`）；服务 VM 注册信号处理须保留 Skynet 既有处理（如 `SIGHUP`）。
- **热更新**：仅用于兼容缺陷修复，长期对象须方法与数据分离、不得缓存方法函数（详见 [热更新编码规范](../../../server/server_template/docs/patterns.md#五热更新编码规范)）。
- **跨端联动**：改动 `common/native/agent_runtime/` 时必须同步核对客户端消费端。

## 4. 同步更新与收尾校验

- **新建/改动派生节点**：核对 `app` vs `runtime` 镜像选择、保留构建期三检（`check_protocol.lua` → `check_modules.lua` → `stamp-version.sh`），节点 `makefile` 复用 `project.mk`。
- **改动/扩展 `server_template` 本身**：
  1. 核对全部受影响消费端（`gateway`、`app_center`、`sandbox_manager`、`agent`）；
  2. **同步更新对应 `server/server_template/docs/*.md`**（如增删主题文档，同步更新 `README.md` 与本 `SKILL.md` 的导航表）；
  3. 必跑防漂移自检与模板测试（跨项目影响升级 `make check` / `make check-full`）：

```bash
python3 .agents/skills/skynet-server-template/scripts/check_template_sdk.py
make -C server/server_template test
make -C server/server_template test-integration
```

## 5. 定期底座整合巡检流程

阶段收尾、连续数个功能提交后，或用户要求巡检时执行（默认只读输出提案，确认后再做无行为变更重构）：

1. 运行巡检脚本：`python3 .agents/skills/skynet-server-template/scripts/check_template_sdk.py --audit`。
2. 人工复核 4 项：重造模板轮子、跨 ≥ 2 个项目重复模块/函数、同职责碎片重叠、模板文档与源码漂移。
3. 先交付只读整理清单（拟上提/合并项、影响项目、预期净删代码），确认后再实施重构并回归验证。
