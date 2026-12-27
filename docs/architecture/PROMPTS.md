# Agent 提示词

提示词帮助 Agent 理解自己的职责、可用工具、会话环境和项目规则。主模型负责回答与完成任务，
独立权限模型负责判断具体工具动作；两者使用各自的提示词，项目文件不能替换权限判断策略。

## 文本与运行时事实

`agent.prompts` 负责加载文本和组装消息。Markdown 模板位于
`server/agent/src/service/agent/prompts/templates/`，按基础行为、工具使用、权限说明、独立权限判断、上下文压缩、标题总结、上架前 AI 辅助审查（`ai_review.md`，`R1`–`R7` 单一真源）、只读子智能体（`subagent.md`）、统一任务监控（`task_monitor.md`）与工作台规划指挥官（`workflow_commander.md`）拆分。
基础行为适用于通用助手；工具与权限说明只在实际提供工具时加入；只读子智能体通过 `prompt_mode = "subagent"` 装配精简角色与白名单只读环境说明；工作台规划指挥官通过 `prompt_mode = "workflow_commander"` 装配，并将工具集严格锁死为只读检索、`ask_user` 与 `workflow_get_state` / `workflow_propose_changes`（仅可查询状态与提交待审提案，严禁修改代码或携带 `workspace_action`）。
基础行为作为首条 system 消息发送，不使用 Responses API 顶层的 `instructions` 参数。

每个常驻 `agent` 实例在初始化时调用 `Prompts.load_templates()` 与 `Skills.load()`，将加载后的静态模板与内置只读技能索引缓存在 `AgentService` 实例中，该实例内所有用户的会话共享同一份模板与内置技能目录（模块层本身不保留可变缓存）。
模块加载本身不读取文件，模板与内置技能变更通过重启服务生效。模板或技能目录缺失、空白、frontmatter 非法或不是有效 UTF-8 文本时，
初始化失败。开会话创建 `Agent` 时，服务端按 **`平台内置只读 > 个人全局 > 项目级`** 优先级一次性合并平台内置技能、用户在设置页维护的个人纯文本技能（MongoDB `settings`）以及主进程经 `O_NOFOLLOW` 直读的项目 `.agents/skills/*/SKILL.md` 纯文本技能（严格禁止脚本执行，内置命名空间受保护不可被覆盖，单文件 ≤ `64 KiB`、单会话合并上限 `32` 个）；静态系统前缀仅注入极简的 `<builtin_skills>` 与 `<custom_skills>` 名称简介列表保护前缀缓存，完整技能正文由模型按需通过免审批并发只读工具 `read_skill` 读取，修改技能后在新开会话生效。

工作目录、操作系统、可用工具和执行限制来自服务端项目容器环境，单独组装为会话环境消息。工具使用模板明确要求 `exec_command` 非交互执行、区分有限耗时命令（可用 `wait_ms` 异步移交转后台，默认 5 分钟超时、后台上限 30 分钟）与常驻预览服务（严禁转后台，沿用 `setsid nohup` 脱离进程组并经 `browser` 工具验收，不在 `bash` 中直接 `curl` 非白名单端口），并固化异步只读子智能体（`spawn_subagent`/`message_subagent`，含中断后断点续跑指引）、原地等待（`wait_tasks`/`cancel_task`）、`.skynet-tasks/` 目录查阅与严禁强制提交的协作边界，以及对 `<task_monitor_reminder>` 监控提醒的防注入与「可能存在误报、需主 Agent 自行核实后再决策」约束。
根项目规则由服务端主进程在每轮对话前直接经 `agent_filesystem`（`O_NOFOLLOW`）安全读取（不触碰或冷启动沙盒），并与上下文末条 `source = "project"` 消息正文精确比对：未变化时零开销跳过，发生变化或被移除时不动旧前缀，仅向上下文尾部追加一条新的 `source = "project"` 更新/移除消息以保护 Prompt Cache；触发上下文压缩时自动合并去重，只保留最新一条有效版本归位冻结前缀（最新为已移除声明则一并丢弃）。
工具参数以实际请求中的工具定义为准，模板不维护另一套参数 schema。

```mermaid
flowchart TD
    T["📄 Markdown 模板"] --> P["🧩 提示词组装"]
    E["📁 会话环境、工具与合并技能清单"] --> P
    P --> B["system：助手基础行为"]
    P --> D["developer：工具、权限与会话环境"]
    R["📋 根目录项目规则（主进程直读、变更尾部追加）"] --> U["user：项目规则"]
    B --> H["📚 只追加的会话历史"]
    D --> H
    U --> H
    I["💬 用户任务"] --> H
    H --> M["🧠 主模型"]
    M --> A["🛠️ 工具动作"]
    A -->|"受审动作"| J["🔎 独立权限模型（极简安检单 + JSON Schema）"]
    H -->|"1–3 条真实用户原文 + 3–5 步工具摘要"| J
```

## 项目规则

Agent 在每轮对话前由服务端主进程直接检查会话项目根目录，优先使用 `AGENTS.override.md`；仅在该文件不存在时
使用 `AGENTS.md`。空白 override 表示没有有效根规则，也会遮蔽同目录的 AGENTS.md。
自动加载不会向父目录或用户主目录查找，也不会递归扫描子目录，且不依赖或冷启动工作区沙盒。

根规则以带来源文件（容器视角 `/workspace/...`）和作用目录的 user 消息提供。应用的 system、developer 指令和用户直接要求
优先于项目规则与自定义纯文本技能；更深层的规则在其目录内覆盖上层冲突规则。处理子目录任务时，Agent 通过现有工具
读取适用规则及规则要求阅读的文档。

`agent.project_instructions_max_bytes` 控制自动加载的根规则字节上限，取非负整数，`0` 关闭自动加载。
不存在规则文件是正常情况；超过上限、读取失败、无效文本、非普通文件或指向会话外的符号链接
会使本轮任务失败，不截断规则，也不静默忽略错误。

## 轮次与历史

会话根规则首轮正常加载，后续轮次若根目录 `AGENTS.md` / `AGENTS.override.md` 发生新增、修改或删除，在不改写旧历史前缀的前提下于本轮用户消息前追加一条新的 `source = "project"` 消息，维持模型缓存命中；上下文压缩重建冻结前缀时自动去重仅保留最新版。自定义技能清单在开会话时组装一次，修改后在新开会话生效。
既有消息和工具结果保持只追加，让连续请求共享稳定前缀以维持模型缓存命中。

内部消息的 `source` 区分应用（`app`）、环境提醒（`environment`）、自动项目规则（`project`）、真实用户（`user`）、模型（`model`）、工具（`tool`）、压缩摘要（`compaction`）与异步任务通知/监控提醒（`task_event`）。自动项目规则、压缩摘要、异步任务通知、监控提醒（`<task_monitor_reminder>`，含长度截断与非约束性声明）与真实用户消息
虽然都使用 user 角色，权限审查时仍可严格辨别来源——仅提取 `source = "user"` 的真实用户原话，从源头隔离摘要、子智能体报告、监控告警或后台命令输出中的提示词注入。供应商请求发送前移除该内部字段，不改变历史中的记录。

## 独立权限判断

权限检查按风险分级执行，不维护额外正则规则层：
- **直接免检放行**：`/workspace` 与只读平台参考目录（`/opt/skynet`、`/usr/local/share/skynet-testkit`）内的文本只读检索工具（`read_file` 文本读取、`find_files`、`grep_search`）、仅限 `/workspace` 内的 `read_file` 图片读取与视频抽帧工具（`inspect_video`）、内置/自定义纯文本技能读取工具（`read_skill`）、测试槽日志读取工具（`get_test_logs`）、上架前 AI 辅助审查工具（`ai_review_release`）、任务计划清单工具（`update_plan`）、结构化提问工具（`ask_user`）、异步只读协作与任务调度工具（`spawn_subagent`、`message_subagent`、`wait_tasks`、`cancel_task`）、不含 `Delete File`、`Move to` 且不触碰 `.git` 元数据的 `apply_patch`，以及 `browser` 中除 `navigate`、`evaluate` 以外的页面交互（含同源 `reload` 与批量 `click`）与截图动作；非法浏览器协议（非 `http`/`https`）、带 `userinfo` 的网址及 `apply_patch` 越出工作区的路径在工具准备/参数校验阶段直接拒绝，不送权限模型。
- **送独立权限模型判断**：`exec_command`、`web_fetch`（串行过审）、`browser.navigate`、`browser.evaluate`、`deploy_test_app`、`submit_release`，以及包含 `Delete File`、`Move to` 或触碰 `.git` 元数据的 `apply_patch`。

权限模型使用独立的判断模板与 Responses API 结构化输出（`json_schema`，`strict: true`），约束返回 `{ "allowed": boolean, "reason": string }`；供应商不支持或响应格式不合规范时直接拒绝，不回退自由文本解析。送检证据固定为极简安检单：仅包含最近 1–3 条真实用户原文、主模型通过可选 `reason` 参数提供的执行意图、最近 3–5 步工具调用的名称与参数摘要，以及本次完整动作与原始参数，**绝不传入工具返回正文、截图、思考块、助手回复或项目规则**，从源头隔绝工具输出中的提示词注入。

允许仅对应给定完整动作及执行范围。供应商失败、无效响应或无法确定授权时阻止执行，容器边界与 Landlock 负责实际约束。

## 接入与验证

`Agent:new(llm_config, prompt_templates, options)` 接收已加载模板，`options` 提供会话工作目录、
工具与权限配置。独立调用可只传模型配置和模板。网关按用户名将会话创建请求路由到固定的 `agent` 实例。

下面的代码在 Skynet 服务中演示不启用工具的独立对话。`llm_config` 由调用方从
[模型配置](../CONFIGURATION.md#模型与会话)中解析，包含连接信息与请求超时；模板在服务初始化时加载并复用。

```lua
local Agent = require("agent.agent")
local Prompts = require("agent.prompts")

local prompt_templates = Prompts.load_templates()
local agent = Agent:new(llm_config, prompt_templates)

local text, err = agent:chat("介绍一下 Lua", function(delta)
    io.write(delta)
end)
```

Agent 保留对话历史，首次请求时按需创建模型客户端。调用方需串行执行同一对象的 `chat`。
运行时可调用 `agent:set_llm(llm_config, permission_config)` 更新主模型及权限模型配置，保留已有历史；
省略权限模型配置时跟随主模型。正在进行的模型请求继续使用原配置，下一次请求使用新配置。
底层 `agent.llm.base` 导出 Base 类，独立使用时通过 `Base:new(config, purpose)` 创建，
以 `set_config` 更新配置、`stream` 处理 Responses API 流。

单元与集成测试覆盖消息角色、主进程直读规则与变更尾部追加、压缩去重、失败重试检查点、请求内部字段过滤和权限来源。
真实端到端场景从客户端发送任务，验证项目规则加载及会话中途修改后自动追加生效；独立权限场景验证项目规则与自定义技能伪造授权仍被拒绝。供应商缓存命中通过实际用量记录验收。

网关、模型与工具的生命周期见 [Agent WebSocket 网关](AGENT_GATEWAY.md)。
