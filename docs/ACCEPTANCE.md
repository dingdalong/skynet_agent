# 验收手册

## 1. 流程

```mermaid
flowchart TD
    A[日常迭代 · 改单端跑单端基础检查 / 跨端跑 make check] --> B[任务收尾 · make check 与本次业务的正常、边界和异常]
    B --> CI[推送与 PR · GitHub Actions 自动跑服务端全套与跨平台客户端]
    B --> C[跨端或发布 · make check-full]
    C --> D[发布或打包配置变更 · make build 并验证产物]
    B --> E[Agent 交付 · make test-live]
    E --> F[核对本次、批准、运行的 Agent 镜像并验证历史分页]
    F --> M[macOS · 打开固定测试 App 完成本次场景]
    F --> W[Web · 更新在线版本、运行 Chromium，再操作日常 Web]
    B --> I[重启或空库场景 · 独立部署 live-smoke]
    I --> R[回收本次资源并报告结果]
    M --> R
    W --> R
```

## 2. 按时机选命令

| 时机 | 执行与通过条件 |
| --- | --- |
| 日常迭代 | 按受影响端执行基础回归：仅改服务端跑 `make -C server check-basic`，仅改客户端跑 `make client-check`（Mac 默认含 Swift 和原生集成，Linux 默认含 Chromium 夹具）；改动 `common` 或跨端时跑 `make check`。 |
| 任务收尾 | `make check` 两端基础回归通过，从实际入口验证本次改动的正常、边界和异常流程。修复缺陷时先复现，再用相同场景回归。 |
| 推送与 PR（云端 CI） | GitHub Actions 按改动路径自动触发：`server-ci` 执行 `make -C server check`（格式、SDK 自检、单测及并行集成），`client-ci` 在 `SKYNET_TEST_TIMEOUT_SCALE=2` 下并行执行 Linux `make client-check`（含 Chromium）、macOS 原生测试与 iOS 模拟器测试，`client-core` 覆盖三端 C++ 核心。K8s 跨应用隔离、真实模型与实机界面留在本地验收。 |
| 公共协议、连接框架、跨子系统、阶段收尾或发布前 | `make check-full` 在基础回归之上增加服务端集成与 K8s 跨应用（含 VAP、全出网 NetworkPolicy 与安全边界）验收。界面改动另验实际操作。 |
| 发布前，或生产资源、打包、权限、签名变更 | `make build` 构建服务端镜像和所选客户端，并验证最新产物。 |
| Agent 交付 | 按第 5 节执行 `make test-live` 并完成对应界面场景。 |

## 3. 命令速查

从仓库根目录执行。单独调整服务端测试或脚本时，用受影响的服务端实际流程验收。

| 命令 | 用途 |
| --- | --- |
| `make format` / `make format SCOPE=all` | 格式化本次改动或全部共享源码，更新协议和令牌生成文件。Mac 另处理 Swift。 |
| `make -C server check-format` | 检查服务端与公共协议文件格式。 |
| `make check` | 自动格式化本次共享改动并运行两端基础检查，检查生成文件与源码一致。 |
| `make -C server check-basic` | 服务端格式和单元回归，包括公共协议、二进制向量和原生工具核心。 |
| `make -C server check` / `make -C server test-integration` | 服务端全套检查或单独运行并发集成测试，覆盖生命周期、热修、跨节点 `cluster.auth`、工具进程及假模型网关。带库集成通过共享独立 MongoDB 容器回环隔离固定端口。 |
| `make -C server test-probe-support` | 检查探针等待、超时、断线与消息编号边界。 |
| `make client-check` | 共享客户端格式、类型、协议、令牌、导入边界、逻辑、C++ 核心及所选平台集成。 |
| `make client-test` | 所选平台集成。Mac 覆盖原生 JSC、权限、安装和连接生命周期。 |
| `make client-test PLATFORM=ios` | iPhone/iPad 模拟器、独立 JSC VM、移动权限、前后台和 WebKit 触控布局。 |
| `make client-test PLATFORM=web` | 隔离的 Chromium 与夹具 Gateway，验证面板重载和登录恢复。 |
| `make client-e2e` | 独立双 Namespace（`<project>-core` / `<project>-apps`）K8s 跨应用验收：平台应用自动批准、双入口立项审批、`App Builder` 票据防重放与 `crane append` 无特权叠层构建、双槽隔离与测试槽日志、测试子域 `apps.openTest` 与浏览器沙盒 `internalTargets` 边界、随机 MongoDB 密码 Secret、`deploy.json` 校验与 Secret 版本同步重建、VAP 准入拦截、全出网 NetworkPolicy 与 Gateway 入口隔离、Landlock ABI 6、ReplicaSet 自愈、包分发、热修、停用保留与下架彻底清除。需要标准 `k3s`（启用 NetworkPolicy）、`kubectl` 与私有镜像仓库。 |
| `make check-full` | 依次执行基础回归、服务端集成、跨应用验收。 |
| `make build` / `make -C server build` | 构建两端或单独构建服务端镜像。Linux 默认客户端为 Web，Mac 默认为原生 App。 |
| `make test-live` / `make -C server test-live` | 完整日常交付入口，或单独核对运行镜像、登录与历史分页。 |
| `make macos-test-app` | 构建固定标识的本机界面验收 App。同一客户端工作区的依赖安装和原生构建串行。 |
| `make live-smoke` / `make live-smoke SCENARIO=web` | 独立部署的服务端或浏览器业务验收。 |
| `make test-clean` | 列出测试资源。指定项目的回收步骤见第 8 节。 |

客户端集成与端到端测试支持通过环境变量 `SKYNET_TEST_TIMEOUT_SCALE` 统一缩放等待超时（可用值 `1`–`5`，本机默认 `1`，GitHub Actions `client-ci` 默认 `2`，非法值立即报错退出），并在 `make client-test`（Web / macOS / iOS）、`make client-e2e` 与 `make live-smoke SCENARIO=web` 链路中自动透传并在日志首行打印生效倍率。

真实模型验收使用日常 Agent 已保存的配置，会产生实际用量。独立部署将该配置通过标准输入交给首次配置探针或 Web 表单。退出前检查本轮日志和 Web 产物中的密钥泄漏。缺少配置或服务不可用时报告失败。

## 4. 准备验收账号

所有真实 Gateway 与 K8s 测试统一以[验收账号脚本](../server/tests/integration/test_accounts.sh)为唯一账号真源：管理员为 `skynet-test-admin`，主普通用户为 `skynet-test-user`。

- **日常回环部署**：在「设置 → 用户管理」预先创建上述两个账号（`skynet-test-admin` 授予应用中心和 Agent 两项应用管理权限，`skynet-test-user` 为普通用户，步骤见[首次创建账号](DEVELOPMENT.md#首次创建账号)）。允许连接日常部署的探针（`local_agent_probe`、`web-live-test`）只做登录，绝不自动注册账号。
- **独立隔离测试（`APP_PROJECT=skynet-test-*`）**：复用同一组用户名（多用户隔离场景派生 `skynet-test-` 前缀账号，独立部署每次生成随机密码）。`server/tests/integration/runner.lua` 对隔离探针强制校验 `APP_PROJECT` 以 `skynet-test-` 开头，防止误连日常部署写入测试账号。

## 5. Agent 交付

需要验证打包产物时先执行 `make build`；改动 Agent 代码后须先执行 `./server/start.sh` 将最新镜像推入本地私仓并完成滚动更新，再在日常服务运行时执行 `make test-live`。平台预检通过后，服务端探针核对「上次 `start.sh` 推送至私仓的最新镜像摘要 / 已批准 / 正在运行」三个 Agent 镜像 ID 是否一致，输出待审申请编号，用普通账号验证登录、最近消息和向前翻页。首次缺少历史时会调用真实模型建立一轮样本。

| 探针状态 | 处理 |
| --- | --- |
| 本次镜像未同步或版本落后 | 重新执行 `./server/start.sh` 推送最新平台与 Agent 镜像，由 App Center 按 `APP_CENTER_PLATFORM_APPS` 启动自动对账批准并滚动更新。 |
| 本次镜像待审 | 在应用中心的「服务管理」核对镜像 ID 并批准该申请。 |
| 待审申请指向其他镜像 | 核实申请用途，再决定是否驳回并提交本次镜像。 |
| 已批准但未运行 | 查看服务管理的启停状态，运行 `./server/control.sh status` 检查容器。 |

处理后重跑 `make test-live`。三个镜像 ID 一致并通过探针后，在同一 Gateway 完成界面验收。

- **Mac** 打开 `client/test-artifacts/macos/skynet agent test.app`，通过 Computer Use 登录并操作本次改动。例如验收历史分页，用有多页历史的会话向上翻到起点，检查消息顺序和终点提示。
- **Linux** 命令构建 Web、更新日常 web-client、比对在线和本次构建的版本并运行 Chromium 真实模型场景。再用浏览器操作工具打开命令打印的实际 Web 地址，完成本次业务。分别记录自动化结果和实际界面结果。
- 共享聊天及应用中心浏览、审批可以在 Web 验收。涉及客户端包获取或更新、原生菜单窗口时，单列 Mac 实机结果。界面工具不可用或缺对应平台时记录未验收项。[客户端平台能力](architecture/CLIENT_PLATFORMS.md)

## 6. 界面视觉、权限与跨平台核对

界面改造与发布前除自动化检查外，须按以下维度做实机核对（仅通过 `check` / `doctor` 不能声称体验验收完成，截图统一写入忽略目录 `client/test-artifacts/`，不维护像素基线）：

| 维度 | 必查场景与通过条件 |
| --- | --- |
| 视觉与主题 | 复查桌面（森林浅/深色、默认 3 应用全在 Dock 无常驻文字与自定义主屏+Dock 分布、已装目录子应用真实图标）、应用中心探索（分类筛选、精选推荐、宽屏双列/窄屏单列、长中英文、缺图立方体回退）与详情页（首屏多图画廊与灯箱、介绍/新功能/权限/信息）、权限编辑（640px 居中短表单、单复选 0px 左对齐、超管收起应用列表）、设置导航与关于（单折叠入口、仅发布号、日志留完整构建码、应用列表真实图标）、服务参数（正式/测试/待审独立范围、上架资料预览与就绪清单、人类可读标题与单次默认值）、Agent 任务全程（未选项目、模板草稿、首发、步骤合并、辅助文件区与设置页）；覆盖浅深色、三套壁纸、减少透明度、增加对比度与减少动态效果。 |
| 窗口与响应 | 核对 `375 × 380` 矮窗、`390 × 844` 手机、`420` 窄屏、`719 / 720 × 650` 临界宽度、`1280 × 800` 及左右分屏不同比例；跨越 `720px` 时窄屏抽屉自动收起，打开辅助页或调宽不丢失草稿与阅读位置；移动端另验真实软键盘与安全区避让。 |
| 权限与异常 | 以测试超管编辑普通账号：本地改两项不发请求、取消无残留 Toast 且按 `user_id` 恢复焦点、保存走单条 `user-management.setPermissions` 一次提交；核对并发冲突（禁用保存并将提示滚入矮窗视野、加载最新权限后再提交）、保存结果待确认对账、撤权即时生效、离线重连、切账号与退出恢复。 |
| 平台分工 | Web 通过 `make client-test PLATFORM=web` 及日常浏览器核对；macOS 通过 `make macos-test-app` 构建固定测试 App 核对原生交互与窗口；iPhone/iPad 模拟器验证旋转、触控、软键盘与分屏；未执行的平台或无授权项在交付报告中单列为未验证项。 |

## 7. 独立部署验收

停服、重启、下架、空库、故障注入和 PVC/Namespace 清理在独立项目前缀的双 Namespace（`<project>-core` / `<project>-apps`）执行。两种入口都分配独立入口端口，从日常 Agent 读取模型配置，经标准输入完成测试部署的首次保存。退出前扫描探针输出、Pod 日志，以及 Web 场景的浏览器产物，再回收本次全部 Namespace、PVC 与集群级 VAP 资源。

- `make live-smoke` 验证真实模型调用工具和重启后继续对话。清单中有第二个模型时，将它临时设为权限判断模型，按同一次运行的用量记录核对两个模型都实际收到了请求。
- `make live-smoke SCENARIO=web` 从浏览器首次注册、审批、创建普通账号，并通过「Agent 设置 → 模型服务」保存配置，再验证真实任务和 Agent、Gateway 重启后的恢复。
- **安装向导与同端口交接验收**：使用独立 `APP_PROJECT=skynet-test-*`、独立 `DEPLOY_ENV_FILE` 与空闲三端口运行 `./server/setup-ui.sh`，依次验证：① 固定部署身份与互斥锁（`DEPLOY_ENV_FILE` 绑定项目、双命名空间、上下文与 `DEPLOY_CLUSTER_UID`，拒绝重复启动、自定义项目写默认文件与旧 `SETUP_UI_PORT`，新终端仅指定同一文件即可 `status`/`stop`/直启 `start.sh` 且切错集群或模式冲突自动拦截）；② 精确 `http://127.0.0.1:<端口>/#<启动凭据>` 打开向导（缺凭据/`localhost`/代理头均拒绝，首页不嵌凭据，片段入内存即清除，首屏立即可见，重检失败作废旧确认，确认页纯计算零联网，浏览器分步交互与异步时序已纳入 `make client-test PLATFORM=web`）；③ 内置新装两步确认完成两阶段管道交接并自动跳转 `http://localhost:<端口>/`（存在待处理告警时暂停跳转并保留手动入口），终端仅在 `setup_required` 时打印带实际上下文与核心命名空间的取 key 命令，注册超管进入工作区且正式页无安装接口；④ 已有服务重配的终端维护确认、可核实版本前提暂停与恢复、写前取消与终端信号终止进程组并恢复原副本、写入后拒绝取消与不自动恢复、关闭网页任务继续并释放锁以及改端口差异提示；⑤ 独立项目双实例（例如 `localhost:P1` 与 `localhost:P2`）同浏览器分别登录互不覆盖，与直接运行 `./server/start.sh` 不等待向导；⑥ 有授权独立外部依赖时核对 `external-local` 权限、网段、正式网络策略、两份含 PVC UID 注解的内置备份与保留卷、离线阻断与取消恢复外部入口、按[开发指南](DEVELOPMENT.md#内置双卷离线恢复与半写入排查)人工离线恢复后单按钮验证切回内置并复核原账号与仓库可读，以及已有业务应用时禁止变更镜像仓或组织。
- **本机 + 外部 HTTPS 反代双入口并行验收**：在独立隔离部署上配置 `PUBLIC_ORIGIN=https://<主机>[:<端口>]`，使用同机 HTTPS 反代与受信测试证书（不降低浏览器证书校验），并行打开 `http://localhost:<端口>/` 与 `https://<主机>[:<端口>]/` 两个独立测试用户会话，验证登录、刷新、打开应用、带查询参数的站内按钮、文件预览与上传下载、WSS 连接与重连、公网零本机请求、停止外层反代后本机仍可用，以及维护期间公网无法访问或操作向导接口。未具备授权外部网络环境或证书时，在交付报告中如实单列未验收项，不用模拟回源替代真实 HTTPS。

## 8. 测试资源与清理

`skynet-test-` 前缀保留给测试。日常服务保持运行。测试被强杀后按以下顺序操作。

1. 运行 `make test-clean` 列出测试项目及其残留的 K8s Namespace、集群级 VAP、Docker 测试运行器容器与临时测试镜像引用。核对本次测试的宿主命令已经结束，保留其他仍在执行的测试。
2. **先停止运行器。** 对 `client-e2e`，从本轮终端输出找到「跨应用验收运行器 R 测试项目 P」，用 `docker ps --filter "name=^/R$"` 核对名称。若仍运行，执行 `docker stop R`，必要时用 `docker kill R`。将示例中的 R、P 换成本轮实际名称。其他探针和一次性运行容器也须核对身份，仍在运行时先停止。
3. **回收测试项目。** 执行 `make test-clean PROJECT=P` 删除 `<P>-apps`、`<P>-core` Namespace（连同其下全部 Pod、PVC、Secret 与 NetworkPolicy）、带 `<P>-` 前缀的集群级 `ValidatingAdmissionPolicy` / `ValidatingAdmissionPolicyBinding`，以及对应测试容器与镜像标签。
4. 再次列出并核对结果；对同一项目重复回收应报告没有资源。回收入口使用 Make 命令行变量（包括通过 MAKEFLAGS 传递的命令行变量）。普通环境变量 `PROJECT` 仅用于环境传递，单独设置它时命令仍只列出。

与日常部署项目前缀重叠的项目拒绝回收。

## 9. 交付报告

记录执行机器和平台、基础回归、接口探针、真实模型和实际界面场景的结果，分别列出失败及未验证项。记录实际 Gateway 和 Web 地址、Agent 镜像 ID、客户端版本和打开方式；待审时附申请编号及当前运行版本。端口 18787 和 18788 是默认示例。Mac 原生能力单列结果。最后说明本轮资源的回收结果、保留的日常服务和停止命令 `./server/control.sh stop`。
