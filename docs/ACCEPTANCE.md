# 验收手册

## 1. 流程

```mermaid
flowchart TD
    A[日常迭代 · make check] --> B[任务收尾 · 验证本次业务的正常、边界和异常]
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
| 日常迭代 | `make check`。Mac 默认包含 Swift 和原生集成，Linux 默认包含 Chromium 夹具。 |
| 任务收尾 | 基础回归通过，从实际入口验证本次改动的正常、边界和异常流程。修复缺陷时先复现，再用相同场景回归。 |
| 公共协议、连接框架、跨子系统、阶段收尾或发布前 | `make check-full` 在基础回归之上增加服务端集成与 Docker 跨应用验收。界面改动另验实际操作。 |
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
| `make -C server check` / `make -C server test-integration` | 服务端全套检查或单独运行集成测试，覆盖生命周期、热修、工具进程及假模型网关。同一 Docker 主机的服务端集成串行运行，网关探针使用固定端口。 |
| `make -C server test-probe-support` | 检查探针等待、超时、断线与消息编号边界。 |
| `make client-check` | 共享客户端格式、类型、协议、令牌、导入边界、逻辑、C++ 核心及所选平台集成。 |
| `make client-test` | 所选平台集成。Mac 覆盖原生 JSC、权限、安装和连接生命周期。 |
| `make client-test PLATFORM=ios` | iPhone/iPad 模拟器、独立 JSC VM、移动权限、前后台和 WebKit 触控布局。 |
| `make client-test PLATFORM=web` | 隔离的 Chromium 与夹具 Gateway，验证面板重载和登录恢复。 |
| `make client-e2e` | 独立 Compose 项目的应用登记、路由、包分发、停用与恢复。需要 Docker socket 与宿主网络。 |
| `make check-full` | 依次执行基础回归、服务端集成、跨应用验收。 |
| `make build` / `make -C server build` | 构建两端或单独构建服务端镜像。Linux 默认客户端为 Web，Mac 默认为原生 App。 |
| `make test-live` / `make -C server test-live` | 完整日常交付入口，或单独核对运行镜像、登录与历史分页。 |
| `make macos-test-app` | 构建固定标识的本机界面验收 App。同一客户端工作区的依赖安装和原生构建串行。 |
| `make live-smoke` / `make live-smoke SCENARIO=web` | 独立部署的服务端或浏览器业务验收。 |
| `make test-clean` | 列出测试资源。指定项目的回收步骤见第 7 节。 |

真实模型探针使用 `server/.env` 或 `SKYNET_ENV_FILE` 中的模型配置，会产生实际用量。缺凭据、供应商不可用或协议错误时记录失败。假模型用于确定性的集成回归。

## 4. 准备验收账号

在本机的 `server/.env`（或 `SKYNET_ENV_FILE`）填写四个字段。管理员需要应用中心管理权限；普通账号专供对话、工作区与历史验收。账号创建入口见[首次创建账号](DEVELOPMENT.md#首次创建账号)。

```dotenv
SKYNET_TEST_ADMIN_USERNAME=
SKYNET_TEST_ADMIN_PASSWORD=
SKYNET_TEST_USERNAME=
SKYNET_TEST_PASSWORD=
```

Shell 中已导出的同名值优先。含美元符号、井号、空格或换行的值可用单引号包裹，内部单引号写作 `\'`。未加引号或使用双引号的值会进行变量插值。验收报告只写账号用途和结果。

## 5. Agent 交付

需要验证打包产物时先执行 `make build`。在日常服务运行时执行 `make test-live`。平台预检通过后，服务端探针核对当前工作区构建、已批准、正在运行的 Agent 镜像 ID，输出待审申请编号，用普通账号验证登录、最近消息和向前翻页。首次缺少历史时会调用真实模型建立一轮样本。

| 探针状态 | 处理 |
| --- | --- |
| 本次镜像尚未提交 | 执行 `./server/appctl submit --app-id agent --name Agent --image skynet-agent-app:local`，记录申请编号。自定义构建镜像时填写实际引用。 |
| 本次镜像待审 | 在应用中心的「服务管理」核对镜像 ID 并批准该申请。 |
| 待审申请指向其他镜像 | 核实申请用途，再决定是否驳回并提交本次镜像。 |
| 已批准但未运行 | 查看服务管理的启停状态，运行 `./server/control.sh status` 检查容器。 |

处理后重跑 `make test-live`。三个镜像 ID 一致并通过探针后，在同一 Gateway 完成界面验收。

- **Mac** 打开 `client/test-artifacts/macos/skynet agent test.app`，通过 Computer Use 登录并操作本次改动。例如验收历史分页，用有多页历史的会话向上翻到起点，检查消息顺序和终点提示。
- **Linux** 命令构建 Web、更新日常 web-client、比对在线和本次构建的版本并运行 Chromium 真实模型场景。再用浏览器操作工具打开命令打印的实际 Web 地址，完成本次业务。分别记录自动化结果和实际界面结果。
- 共享聊天及应用中心浏览、审批可以在 Web 验收。涉及 Mac 本地目录授权、客户端包获取或更新、本地开发包、原生菜单窗口时，单列 Mac 实机结果。界面工具不可用或缺对应平台时记录未验收项。[客户端平台能力](architecture/CLIENT_PLATFORMS.md)

## 6. 独立部署验收

停服、重启、下架、空库、故障注入和卷清理在独立 Compose 项目执行。`make live-smoke` 从空库验证服务端和真实模型工具链路；`make live-smoke SCENARIO=web` 额外从浏览器首次注册、审批、创建普通账号，验证真实任务和 Agent、Gateway 重启后的恢复。两种入口均自行分配测试端口，正常结束会回收资源。

## 7. 测试资源与清理

`skynet-test-` 前缀保留给测试。日常服务保持运行。测试被强杀后按以下顺序操作。

1. 运行 `make test-clean` 列出项目、资源数量及运行中的容器数。核对本次测试的宿主命令已经结束，保留其他仍在执行的测试。
2. **先停止运行器。** 对 `client-e2e`，从本轮终端输出找到「跨应用验收运行器 R 测试项目 P」，用 `docker ps --filter "name=^/R$"` 核对名称。若仍运行，执行 `docker stop R`，必要时用 `docker kill R`。将示例中的 R、P、Q 换成本轮实际名称。其他探针和一次性运行容器也须核对镜像、命令与本轮身份，仍在运行时先停止；独立 Chromium 容器随所属项目回收。
3. **先清 Q，再清 P。** 若同一运行器还打印了「测试项目 P 子项目 Q」，执行 `make test-clean PROJECT=Q`，成功后执行 `make test-clean PROJECT=P`。子项目的工作容器使用主项目的 Agent 镜像。只有主项目时直接回收 P。
4. 再次列出并核对结果；对同一项目重复回收应报告没有资源。回收入口使用 Make 命令行变量（包括通过 MAKEFLAGS 传递的命令行变量）。普通环境变量 `PROJECT` 仅用于环境传递，单独设置它时命令仍只列出。

回收先移除能重建容器的平台服务和 Agent 栈，再移除已核对归属的工作、提取、占位和浏览器容器，连同匿名卷一起删除。随后复查容器，回收网络、命名卷、测试镜像引用，并复查全部资源。容器、Compose 网络和卷按项目标签识别；外部工作卷按完整名称识别。镜像只解除测试生成的仓库与标签组合，同一镜像上的保留引用继续有效。与日常部署或其 Agent 子项目名称重叠的项目拒绝回收。

## 8. 交付报告

记录执行机器和平台、基础回归、接口探针、真实模型和实际界面场景的结果，分别列出失败及未验证项。记录实际 Gateway 和 Web 地址、Agent 镜像 ID、客户端版本和打开方式；待审时附申请编号及当前运行版本。端口 18787 和 18788 是默认示例。Mac 原生能力单列结果。最后说明本轮资源的回收结果、保留的日常服务和停止命令 `./server/control.sh stop`。
