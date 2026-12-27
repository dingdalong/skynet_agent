local class = require("class")
local skynet = require("skynet")
local Base = require("agent.llm.base")
local Compaction = require("agent.compaction")
local Run = require("agent.run")
local prompts = require("agent.prompts")
local project = require("agent.prompts.project")

local DEFAULT_MAX_PARALLEL_TOOLS = 4

---@class agent
---@field new fun(self: agent, llm_config: llm.Config, templates: agent.PromptTemplates, options: agent.Options?): agent
---@field llm llm.Base
---@field templates agent.PromptTemplates
---@field permission_llm_config llm.Config
---@field project_loaded boolean 会话根规则是否已加载
---@field project_label llm.Message?
---@field messages llm.Message[]
---@field last_input_tokens number? 最近一次主请求真实 input_tokens
---@field last_usage_count integer? 最近一次主请求发送时的消息条数
---@field options agent.Options?
---@field tools agent.Tools?
---@field running boolean?

---@class agent.Options
---@field workspace string
---@field session_id string
---@field tool_registry agent.ToolRegistry
---@field skill_registry agent.SkillRegistry?
---@field tools agent.ToolConfig
---@field permission agent.PermissionConfig
---@field permission_llm llm.Config?
---@field owner agent.session.AgentSession?
---@field project_instructions_max_bytes integer?
---@field prompt_templates agent.PromptTemplates?
---@field project table?
---@field project_root string?
---@field runtime agent.tools.Runtime?
---@field shared_runtime boolean? 复用宿主 Runtime 时关闭 Agent 绝不关闭底层 Runtime
---@field project_name string?
---@field llm_purpose string? 默认 "main"，子智能体传 "subagent"
---@field prompt_mode "main"|"subagent"|nil 提示词装配模式
---@field max_steps integer? 可选最大工具步数上限（0 表示不限制，子智能体默认 100）
---@field initial_history llm.Message[]? 追问时接在 source=="app" 前缀之后的还原历史
---@field on_step_complete (fun(messages: llm.Message[], step_count: integer, summary: table))? 步末全部工具结果落库并追加后回调
---@field refresh_llm_for_retry (fun(target_agent: agent, purpose: string): llm.Config?, agent.Error?)?

local Agent = class()

---@param llm_config any
local function assert_llm_config(llm_config)
    assert(type(llm_config) == "table", "Agent 的 LLM 配置必须是 table")
    assert(math.type(llm_config.context_window) == "integer" and llm_config.context_window > 0,
        "Agent 的 LLM 配置必须提供有效的正整数 context_window")
end

---@param llm_config llm.Config
---@param templates agent.PromptTemplates
---@param options agent.Options?
function Agent:ctor(llm_config, templates, options)
    assert_llm_config(llm_config)

    self.project_loaded = false
    self.project_label = nil
    self.templates = templates
    self.last_input_tokens = nil
    self.last_usage_count = nil
    self.options = options and table.copy(options) or nil
    if self.options then self.options.prompt_templates = templates end
    self.permission_llm_config = table.deep_copy(options and options.permission_llm or llm_config)
    local llm_purpose = (options and type(options.llm_purpose) == "string" and options.llm_purpose ~= "")
        and options.llm_purpose or "main"
    self.llm = Base:new(llm_config, llm_purpose)
    self.tools = nil
    self.running = false
    local facts = options and {
        workspace = options.workspace,
        tools = options.tool_registry.specs,
        skills = options.skill_registry,
        permission = options.permission,
        tool_config = options.tools,
        prompt_mode = options.prompt_mode,
    } or nil
    self.messages = prompts.initial_messages(templates, facts)
    if options and options.project_name then
        self.project_label = { role = "user", source = "app", content = "当前云端项目: " .. options.project_name }
        self.messages[#self.messages + 1] = self.project_label
    end
    if options and type(options.initial_history) == "table" and #options.initial_history > 0 then
        for _, item in ipairs(options.initial_history) do
            if type(item) == "table" and item.source ~= "app" then
                self.messages[#self.messages + 1] = item
            end
        end
        self.project_loaded = true
    end
end

---@param llm_config llm.Config
---@param permission_config llm.Config?
function Agent:set_llm(llm_config, permission_config)
    assert_llm_config(llm_config)
    local prev = self.llm.config
    local same_model_surface = prev
        and (prev.api_mode or "") == (llm_config.api_mode or "")
        and prev.model == llm_config.model
        and prev.base_url == llm_config.base_url
        and prev.api_key == llm_config.api_key
        and prev.context_window == llm_config.context_window
        and (prev.image_input == true) == (llm_config.image_input == true)
    self.permission_llm_config = table.deep_copy(permission_config or llm_config)
    self.llm:set_config(llm_config)
    if not same_model_surface then
        self.last_input_tokens = nil
        self.last_usage_count = nil
    end
    if self.tools then self.tools:set_llm(self.permission_llm_config) end
end

---估算当前会话上下文占用的 token 数（优先基于最近一次真实 input_tokens 加上后续增量消息）。
---@param messages llm.Message[]?
---@param extra_user_input string|llm.Message|nil
---@return integer
function Agent:estimate_context_tokens(messages, extra_user_input)
    local list = messages or self.messages
    local tools_specs = self.options and self.options.tool_registry and self.options.tool_registry.specs or nil
    return Compaction.estimate_context(list, tools_specs, self.last_input_tokens, self.last_usage_count, extra_user_input)
end

---按工具 supports_parallel 声明把本轮调用切分为共享并发批次与独占串行批次，保持原始顺序。
---@param tools agent.Tools
---@param calls llm.Message[]
---@return { parallel: boolean, calls: llm.Message[] }[]
local function partition_tool_batches(tools, calls)
    local batches = {}
    for _, call in ipairs(calls) do
        local parallel = tools:supports_parallel(call.name) == true
        local last = batches[#batches]
        if parallel and last and last.parallel then
            last.calls[#last.calls + 1] = call
        else
            batches[#batches + 1] = { parallel = parallel, calls = { call } }
        end
    end
    return batches
end

---@param call llm.Message
---@param tool_position integer?
---@param run agent.Run
---@return agent.ToolCall
local function append_tool_record(call, tool_position, run)
    local record = {
        id = call.call_id,
        name = call.name,
        arguments = call.arguments,
        status = "pending",
        output = "",
        run_id = run.id,
        position = tool_position,
        changed_files = {},
    }
    run.assistant.tool_calls = run.assistant.tool_calls or {}
    run.assistant.tool_calls[#run.assistant.tool_calls + 1] = record
    return record
end

---保存单个工具结果并追加到模型上下文（落盘剥离内部字段与 Base64，内存按不可变副本水合）。
---@param call llm.Message
---@param record agent.ToolCall?
---@param result table
---@param run agent.Run
---@param messages llm.Message[]
---@param project_root string?
local function commit_tool_result(call, record, result, run, messages, project_root)
    local tools_mod = require("agent.tools")
    local MediaImage = require("agent.media_image")
    local clean_result = MediaImage.strip_result_for_persistence(result)
    if run.owner then
        run.stage = "save_tool_result"
        run.owner:record("result", {
            run = run.id,
            id = call.call_id,
            result = clean_result,
            tool = record and tools_mod.cap_tool_display(record) or nil,
        })
    end
    messages[#messages + 1] = MediaImage.build_tool_output_item(project_root, call.call_id, clean_result, {
        run_id = run.id,
    })
    run.context_count = #messages
end

---判断独占工具是否执行失败或被权限拒绝（用于阻断同轮后续依赖步骤继续盲目执行）。
---@param record agent.ToolCall?
---@param result table?
---@return boolean
local function exclusive_tool_failed(record, result)
    if record and (record.status == "failed" or record.status == "denied") then
        return true
    end
    if type(result) == "table" and (result.ok == false or (result.exit_code ~= nil and result.exit_code ~= 0)) then
        return true
    end
    return false
end

---在并发槽位上限内共享并发执行同一批次工具，待整批收尾后返回有序结果。
---@param self agent
---@param batch_calls llm.Message[]
---@param context table
---@param run agent.Run
---@param tool_position integer?
---@return agent.ToolCall[], table[]
local function execute_parallel_batch(self, batch_calls, context, run, tool_position)
    local count = #batch_calls
    local records, results = {}, {}
    for index = 1, count do
        records[index] = append_tool_record(batch_calls[index], tool_position, run)
    end

    local max_processes = self.options and self.options.tools and self.options.tools.max_processes or
        DEFAULT_MAX_PARALLEL_TOOLS
    local limit = math.max(1, math.min(DEFAULT_MAX_PARALLEL_TOOLS, max_processes))
    local waiter = coroutine.running()
    local waiting = false
    local launching = false
    local next_index = 1
    local active = 0
    local completed = 0
    local fatal_barrier_err = nil

    local function launch()
        if launching then return end
        launching = true
        while active < limit and next_index <= count do
            local index = next_index
            next_index = next_index + 1
            if run.cancelled or fatal_barrier_err then
                records[index].status = "cancelled"
                results[index] = { ok = false, error = "任务已停止" }
                completed = completed + 1
            else
                active = active + 1
                local call = batch_calls[index]
                local record = records[index]
                skynet.fork(function()
                    local ok, res = xpcall(function()
                        return self.tools:execute(call, context, run, record)
                    end, debug.traceback)
                    if ok then
                        results[index] = res
                    elseif Run.is_error(res) and (res.code == "meta_persist_failed" or res.code == "sandbox_capacity_full") then
                        fatal_barrier_err = fatal_barrier_err or res
                        record.status = "failed"
                        record.error = res.message or res.code
                        results[index] = { ok = false, error = record.error }
                    else
                        record.status = "failed"
                        record.error = "工具执行失败"
                        results[index] = { ok = false, error = tostring(res) }
                    end
                    active = active - 1
                    completed = completed + 1
                    launch()
                    if completed >= count and waiting then
                        waiting = false
                        skynet.wakeup(waiter)
                    end
                end)
            end
        end
        launching = false
    end

    launch()
    while completed < count do
        waiting = true
        skynet.wait(waiter)
    end
    if fatal_barrier_err then
        error(fatal_barrier_err, 0)
    end
    return records, results
end

---@param user_input string
---@param on_text_delta llm.OnTextDelta
---@param run agent.Run
---@param on_reasoning_delta llm.OnReasoningDelta?
---@param attachments table[]?
---@param turn_opts table?
---@return string|nil
---@return agent.Error|string|nil
function Agent:_chat(user_input, on_text_delta, run, on_reasoning_delta, attachments, turn_opts)
    local has_attachments = type(attachments) == "table" and #attachments > 0
    assert(
        type(user_input) == "string" and (user_input ~= "" or has_attachments),
        "Agent 的用户消息不能为空"
    )
    assert(type(on_text_delta) == "function", "Agent 的文本回调必须是函数")
    local opts_turn = type(turn_opts) == "table" and turn_opts or nil

    local FilesHttp = require("agent.files_http")
    local Monitor = require("agent.monitor")
    local Scheduler = require("agent.scheduler")
    local is_subagent = (self.options and self.options.prompt_mode == "subagent") or run.is_subagent == true
    if not is_subagent and not run.scheduler then
        run.scheduler = Scheduler:new(run, self.options)
    end
    local _main_monitor <close> = (not is_subagent and run.owner) and Monitor.attach({
        kind = "main",
        title = "主对话任务",
        run = run,
        parent_run = run,
        scheduler = run.scheduler,
        session = run.owner,
        templates = self.templates,
        identity = run.identity or (run.owner.owner and run.owner.owner.identity),
        snapshot_state = function()
            return {
                stage = run.stage,
                waiting_user_question = run.pending_question ~= nil,
                waiting_tasks = run.stage == "wait_tasks" or (run.scheduler and run.scheduler.wait_mode ~= nil),
                current_tool = run.current_tool_name,
                active_tasks_summary = run.scheduler and run.scheduler:active_tasks_brief() or "",
            }
        end,
    }) or nil
    run.stage = "initialize_tools"
    if self.options and not self.tools then
        self.tools = require("agent.tools"):new(self.options, self.permission_llm_config)
    end
    local prev_llm_purpose = self.llm.purpose
    local prev_tools_registry = self.tools and self.tools.registry or nil
    local prev_runtime_lease = self.tools and self.tools.runtime and self.tools.runtime.lease_key_override or nil
    local prev_runtime_two_step = self.tools and self.tools.runtime and self.tools.runtime.two_step_barrier or nil
    local prev_runtime_meta_cb = self.tools and self.tools.runtime and self.tools.runtime.on_instance_meta or nil
    local prev_runtime_dispatched_cb = self.tools and self.tools.runtime
        and self.tools.runtime.on_sandbox_dispatched or nil
    local prev_runtime_exit_cb = self.tools and self.tools.runtime and self.tools.runtime.on_process_exit or nil
    local _turn_override_guard <close> = setmetatable({}, {
        __close = function()
            self.llm.purpose = prev_llm_purpose
            if self.tools then
                self.tools.registry = prev_tools_registry
                if self.tools.runtime then
                    self.tools.runtime.lease_key_override = prev_runtime_lease
                    self.tools.runtime.two_step_barrier = prev_runtime_two_step
                    self.tools.runtime.on_instance_meta = prev_runtime_meta_cb
                    self.tools.runtime.on_sandbox_dispatched = prev_runtime_dispatched_cb
                    self.tools.runtime.on_process_exit = prev_runtime_exit_cb
                end
            end
        end,
    })
    local _ = _turn_override_guard

    if opts_turn and type(opts_turn.llm_purpose) == "string" and opts_turn.llm_purpose ~= "" then
        self.llm.purpose = opts_turn.llm_purpose
    end
    if self.tools and opts_turn and type(opts_turn.tool_registry) == "table" then
        self.tools.registry = opts_turn.tool_registry
    end
    if self.tools and self.tools.runtime and opts_turn then
        if type(opts_turn.exclusive_lease_key) == "string" and opts_turn.exclusive_lease_key ~= "" then
            self.tools.runtime.lease_key_override = opts_turn.exclusive_lease_key
        end
        if opts_turn.two_step_barrier == true then
            self.tools.runtime.two_step_barrier = true
        end
        if type(opts_turn.on_instance_meta) == "function" then
            self.tools.runtime.on_instance_meta = opts_turn.on_instance_meta
        end
        if type(opts_turn.on_sandbox_dispatched) == "function" then
            self.tools.runtime.on_sandbox_dispatched = opts_turn.on_sandbox_dispatched
        end
        if type(opts_turn.on_process_exit) == "function" then
            self.tools.runtime.on_process_exit = opts_turn.on_process_exit
        end
    end

    local messages = table.copy(self.messages)
    local text = {}
    local project_loaded = self.project_loaded
    local project_root = self.options and self.options.project_root or nil
    -- 主进程直接安全读取项目根目录 AGENTS.md / AGENTS.override.md（不触碰沙盒），
    -- 与上下文末条 source=="project" 消息直比；仅在发生新增、修改或移除时向尾部追加更新消息。
    if type(project_root) == "string" and project_root ~= "" then
        run.stage = "load_project"
        local workspace_label = (self.options and type(self.options.workspace) == "string"
            and self.options.workspace ~= "") and self.options.workspace or "/workspace"
        local max_bytes = (self.options and self.options.project_instructions_max_bytes) or 32768
        local ok_rules, instructions = pcall(project.load, project_root, max_bytes, workspace_label)
        if not ok_rules then
            if Run.is_error(instructions) then error(instructions, 0) end
            error(Run.error("project_rules_error", tostring(instructions)), 0)
        end
        local rule_message = project.diff_message(messages, instructions)
        if rule_message then messages[#messages + 1] = rule_message end
        project_loaded = true
    end
    if opts_turn and type(opts_turn.role_instruction) == "string" and opts_turn.role_instruction ~= "" then
        messages[#messages + 1] = {
            role = "developer",
            source = "environment",
            content = opts_turn.role_instruction,
        }
    end
    local active_registry = (opts_turn and type(opts_turn.tool_registry) == "table" and opts_turn.tool_registry)
        or (self.tools and self.tools.registry)
        or (self.options and self.options.tool_registry)
    local tools_specs = self.tools and active_registry and active_registry.specs or nil
    local base_request_options = tools_specs and #tools_specs > 0
        and { tools = tools_specs, parallel_tool_calls = true } or nil
    local max_steps = self.options and math.tointeger(self.options.max_steps) or nil
    local llm_purpose = self.llm.purpose or "main"
    local output_schema = opts_turn and type(opts_turn.output_schema) == "table" and opts_turn.output_schema or nil
    local wrap_up_mode = false
    local function current_model_request_options()
        local effort = self.llm.config.reasoning_effort
        local has_effort = type(effort) == "string" and effort ~= ""
        local web_search = (not wrap_up_mode) and self.llm.config.web_search == true
        local active_base = (not wrap_up_mode) and base_request_options or nil
        if not has_effort and not web_search and not output_schema then
            return active_base
        end
        local opts = active_base and table.copy(active_base) or {}
        if has_effort then
            opts.reasoning_effort = effort
        end
        if web_search then
            opts.web_search = true
        end
        if output_schema then
            opts.output_schema = output_schema
        end
        return opts
    end
    local turn_has_response = false
    local auto_compact_disabled = false
    local consecutive_compactions = 0
    local current_user_msg = has_attachments
        and FilesHttp.build_user_message(project_root, user_input, attachments)
        or { role = "user", content = user_input, source = "user" }
    current_user_msg._turn_run_id = run.id
    local latest_user_input = has_attachments
        and FilesHttp.summarize_attachments_text(user_input, attachments)
        or user_input

    local function inject_pending_events_and_steers()
        if not run or run.cancelled then return false end
        local injected = false
        if run.scheduler and run.scheduler:has_pending_inbox() then
            local events = run.scheduler:drain_inbox()
            for _, event in ipairs(events) do
                -- 必须先落盘 task_notification，再入 messages，再推进 run.context_count，防止与同批 steer 一起漏持久化。
                if run.owner and type(run.owner.commit_task_notification) == "function" then
                    run.stage = "save_task_notification"
                    run.owner:commit_task_notification(run, event)
                end
                messages[#messages + 1] = {
                    role = "user",
                    content = event.content,
                    source = "task_event",
                    _turn_run_id = run.id,
                }
                run.context_count = #messages
                injected = true
            end
        end
        if type(run.drain_steers) == "function" then
            local drained = run:drain_steers()
            if drained then
                for _, steer in ipairs(drained) do
                    steer.position = run:next_position()
                    if run.owner then
                        run.stage = "save_steer"
                        run.owner:commit_steer(run, steer)
                    end
                    messages[#messages + 1] = {
                        role = "user",
                        content = steer.text,
                        source = "user",
                        _turn_run_id = run.id,
                    }
                    latest_user_input = steer.text
                    run.context_count = #messages
                    injected = true
                end
            end
        end
        if injected then
            self.messages, self.project_loaded = messages, project_loaded
            run.context_tokens = self:estimate_context_tokens(messages)
        end
        return injected
    end

    local function inject_pending_monitor_hints()
        if is_subagent or not run or run.cancelled or type(run.drain_monitor_hints) ~= "function" then
            return false
        end
        local hints = run:drain_monitor_hints()
        if not hints then return false end
        for index, hint in ipairs(hints) do
            local event = {
                event_id = string.format("%s:mainmon:%d:%d", run.id or "run", os.time(), index),
                task_id = "main",
                kind = "main",
                status = "running",
                turn = 1,
                title = "主对话任务",
                output_path = "",
                non_terminal = true,
                trigger = hint.trigger or "periodic",
                note = hint.note or "",
                suggestion = hint.suggestion or "",
                time = hint.time or (os.time() * 1000),
            }
            event.content = Scheduler.format_monitor_alert(event)
            if run.owner and type(run.owner.commit_task_notification) == "function" then
                run.stage = "save_task_notification"
                run.owner:commit_task_notification(run, event)
            end
            messages[#messages + 1] = {
                role = "user",
                content = event.content,
                source = "task_event",
                _turn_run_id = run.id,
            }
            run.context_count = #messages
        end
        self.messages, self.project_loaded = messages, project_loaded
        run.context_tokens = self:estimate_context_tokens(messages)
        return true
    end

    local function current_trigger_tokens()
        return Compaction.trigger_tokens(self.llm.config.context_window)
    end

    local function try_compact(mode, extra_user_input)
        local at_turn_start = not turn_has_response
        local detached_user = nil
        -- 首步尚未收到模型回复时撞上超长：先抽离新问题，按轮开始压缩旧历史后再加回，保住 has_question 校验与本轮图片。
        if mode == "emergency" and at_turn_start then
            local tail = messages[#messages]
            assert(tail == current_user_msg,
                "首步应急压缩时末尾消息必须是当前用户提问")
            detached_user = table.remove(messages)
            extra_user_input = current_user_msg
        end

        local outcome = Compaction.run(self, messages, {
            run = run,
            at_turn_start = at_turn_start,
            mode = mode,
            tools_specs = tools_specs,
            request_options = base_request_options,
            extra_user_input = extra_user_input,
            current_run_id = run.id,
        })

        if outcome.status == "completed" then
            -- 压缩记录已先落盘，再同步替换内存上下文并重置计数；后续本轮失败不回滚已落盘压缩。
            messages = outcome.messages
            self.messages = table.copy(outcome.messages)
            self.project_loaded = project_loaded
            run.context_count = #messages
            self.last_input_tokens = nil
            self.last_usage_count = nil
            run.context_tokens = self:estimate_context_tokens(messages)
            consecutive_compactions = consecutive_compactions + 1
            if outcome.after_tokens >= current_trigger_tokens()
                or Compaction.estimate_context_image_bytes(outcome.messages, detached_user)
                > Compaction.MAX_CONTEXT_IMAGE_BYTES
                or consecutive_compactions >= Compaction.MAX_CONSECUTIVE then
                auto_compact_disabled = true
            end
        elseif outcome.status == "failed" then
            auto_compact_disabled = true
        end

        if detached_user then
            messages[#messages + 1] = detached_user
        end
        return outcome
    end

    ---检查点统一入口（轮开始连同新问题一起估算；轮中在工具结果写完后估算；兼顾 token 阈值与 16 MiB 图片预算）。
    ---@param extra_user_input string|llm.Message|nil
    ---@return "completed"|"failed"|nil, agent.Error?
    local function check_proactive_compaction(extra_user_input)
        if auto_compact_disabled then return nil, nil end
        local estimated = Compaction.estimate_context(
            messages, tools_specs, self.last_input_tokens, self.last_usage_count, extra_user_input
        )
        local image_bytes = Compaction.estimate_context_image_bytes(messages, extra_user_input)
        if estimated < current_trigger_tokens() and image_bytes <= Compaction.MAX_CONTEXT_IMAGE_BYTES then
            return nil, nil
        end
        local outcome = try_compact("proactive", extra_user_input)
        if outcome.status == "cancelled" then
            return nil, outcome.err
        end
        if outcome.status == "completed" or outcome.status == "failed" then
            return outcome.status, nil
        end
        return nil, nil
    end

    -- 检查点 1（轮开始）：追加新问题前连同新问题大小与图片字节一起估算，超线则先压旧历史再追加新问题（保留本轮图片）。
    local step_compaction, cancel_err = check_proactive_compaction(current_user_msg)
    if cancel_err then return nil, cancel_err end

    messages[#messages + 1] = current_user_msg
    run.context_tokens = self:estimate_context_tokens(messages)
    local req_config = self.llm.config
    local callbacks = {
        on_text = on_text_delta,
        on_reasoning = on_reasoning_delta,
        on_rollback_partial = (run.owner and type(run.owner.rollback_partial_output) == "function")
            and function() run.owner:rollback_partial_output(run) end
            or (is_subagent and function() end or nil),
        on_retry_notice = (run.owner and type(run.owner.set_status_notice) == "function")
            and function(notice) run.owner:set_status_notice(run, notice) end or nil,
        on_status = (run.owner and type(run.owner.set_status_notice) == "function")
            and function(notice) run.owner:set_status_notice(run, notice) end or nil,
        refresh_attempt = function()
            local refresh_fn = self.options and type(self.options.refresh_llm_for_retry) == "function"
                and self.options.refresh_llm_for_retry or nil
            if refresh_fn then
                local refreshed_cfg, fatal_err = refresh_fn(self, llm_purpose)
                if fatal_err then
                    return nil, nil, fatal_err
                end
                req_config = refreshed_cfg or self.llm.config
                return refreshed_cfg, current_model_request_options(), nil
            end
            if run.owner and type(run.owner.refresh_llm_for_retry) == "function" then
                local refreshed_cfg, fatal_err = run.owner:refresh_llm_for_retry(self, llm_purpose)
                if fatal_err then
                    return nil, nil, fatal_err
                end
                req_config = refreshed_cfg or self.llm.config
                return refreshed_cfg, current_model_request_options(), nil
            end
            req_config = self.llm.config
            return self.llm.config, current_model_request_options(), nil
        end,
    }
    local step_count = 0
    while true do
        if run.cancelled then
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end
        -- 检查点 2（轮中）：工具结果写完后、下一次主模型请求之前检查阈值，并被动消费本步期间的主监控参考提示。
        if turn_has_response then
            inject_pending_monitor_hints()
            step_compaction, cancel_err = check_proactive_compaction(nil)
            if cancel_err then return nil, cancel_err end
        end

        step_count = step_count + 1
        if max_steps and max_steps > 0 and step_count > max_steps and not wrap_up_mode then
            wrap_up_mode = true
            messages[#messages + 1] = {
                role = "developer",
                source = "environment",
                content = "已达到最大调研步数上限，请立即基于目前掌握的事实输出最终结构化结论报告，不要再调用任何工具。",
            }
        end

        local reply, response
        while true do
            run.stage = "request_model"
            local input_count = #messages
            if run.owner and type(run.owner.mark_partial_output) == "function" then
                run.owner:mark_partial_output(run)
            end
            req_config = self.llm.config
            local value, err, resp = self.llm:stream(
                table.copy(messages), callbacks, run, current_model_request_options()
            )
            if value == nil then
                local call_err = err or Run.error("llm_request_failed", "LLM 请求失败")
                if not run.cancelled and Compaction.is_context_overflow(call_err) then
                    if not step_compaction then
                        local outcome = try_compact("emergency")
                        if outcome.status == "cancelled" then
                            return nil, outcome.err
                        end
                        step_compaction = outcome.status == "completed" and "completed" or "failed"
                        if step_compaction == "completed" then
                            goto retry_model_request
                        end
                    end
                    return nil, Run.error(
                        "context_length_exceeded",
                        "上下文已超出当前模型窗口，请新开会话或切换到更大窗口的模型",
                        "context_length_exceeded"
                    )
                end
                return nil, call_err
            end

            -- 若流式等待期间用户切换了模型，避免旧模型的 usage 覆盖新模型的清空基线；仅改思考深度时继续沿用。
            local same_model_surface = (self.llm.config.api_mode or "") == (req_config.api_mode or "")
                and self.llm.config.model == req_config.model
                and self.llm.config.base_url == req_config.base_url
                and self.llm.config.context_window == req_config.context_window
            if same_model_surface and not run.cancelled
                and resp and type(resp.usage) == "table" and type(resp.usage.input_tokens) == "number" then
                self.last_input_tokens = resp.usage.input_tokens
                self.last_usage_count = input_count
            end
            reply, response = value, resp
            break
            ::retry_model_request::
        end
        if run.cancelled then
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end
        if step_compaction ~= "completed" then
            consecutive_compactions = 0
        end
        run.stage = "process_response"
        response = response or { output = { { role = "assistant", content = reply } }, calls = {} }
        local tool_position = #response.calls > 0 and run:next_position() or nil
        local start = run.context_count or #self.messages
        text[#text + 1] = reply
        for _, item in ipairs(response.output) do
            item = table.copy(item)
            item.source = "model"
            messages[#messages + 1] = item
        end
        run.context_tokens = self:estimate_context_tokens(messages)
        if run.owner then
            -- 每次完整模型响应只追加本轮新增的上下文；多模态消息落库前统一剥离 Base64 仅存不可变路径元数据。
            local MediaImage = require("agent.media_image")
            local items = {}
            for i = start + 1, #messages do items[#items + 1] = MediaImage.strip_context_item(messages[i]) end
            run.stage = "save_response"
            run.owner:record("response", {
                run = run.id,
                items = items,
                text = reply,
                calls = response.calls,
                citations = response.citations,
                tool_position = tool_position,
            })
            if type(response.citations) == "table" and #response.citations > 0
                and type(run.owner.merge_citations) == "function" then
                run.owner:merge_citations(run, response.citations)
            end
            run.context_count = #messages
        end
        turn_has_response = true
        if #response.calls == 0 or wrap_up_mode then
            if not run.cancelled and inject_pending_events_and_steers() then
                -- 本轮未调工具但已有待处理任务事件或排队插话，注入后继续下一轮主模型请求。
            elseif not run.cancelled and run.scheduler and run.scheduler:has_active() then
                -- 仍有活跃异步任务：零 Token 休眠待命，任一任务完成或用户插话毫秒级唤醒。
                self.messages, self.project_loaded = messages, project_loaded
                run.stage = "wait_tasks"
                run.scheduler:sleep_until_event()
                if run.cancelled then
                    return nil, Run.error("llm_cancelled", "用户已取消生成")
                end
                if not inject_pending_events_and_steers() and not run.scheduler:has_active() then
                    run.finalizing = true
                    self.messages, self.project_loaded = messages, project_loaded
                    return table.concat(text)
                end
            else
                -- 原子切入收尾状态，防止落盘 finish 期间到达的新插话被静默丢弃。
                run.finalizing = true
                self.messages, self.project_loaded = messages, project_loaded
                return table.concat(text)
            end
        else
            assert(self.tools, "Agent 没有启用工具")
            -- 从第一条工具调用开始保留事实，失败和取消不再回滚已经发生的动作。
            self.messages, self.project_loaded = messages, project_loaded
            local context = { user_input = latest_user_input, history = messages }
            local failed_call_name = nil
            local step_tools = {}
            for _, batch in ipairs(partition_tool_batches(self.tools, response.calls)) do
                if not run.cancelled and failed_call_name then
                    -- 前序独占操作未成功（失败或被拒绝），跳过本轮剩余工具调用并交回模型决策。
                    local skip_reason = "前序操作（" .. failed_call_name .. "）未成功，已跳过本步骤"
                    for _, call in ipairs(batch.calls) do
                        local record = append_tool_record(call, tool_position, run)
                        record.status = "cancelled"
                        record.error = skip_reason
                        if self.tools.publish then self.tools:publish(run, record) end
                        commit_tool_result(call, record, {
                            ok = false,
                            skipped = true,
                            error = skip_reason,
                        }, run, messages, project_root)
                        step_tools[#step_tools + 1] = {
                            name = call.name,
                            status = "cancelled",
                            failed = true,
                            error = skip_reason,
                        }
                    end
                elseif batch.parallel and #batch.calls > 1 then
                    run.stage = "execute_tool"
                    local records, results = execute_parallel_batch(self, batch.calls, context, run, tool_position)
                    for index, call in ipairs(batch.calls) do
                        local rec, res = records[index], results[index]
                        commit_tool_result(call, rec, res, run, messages, project_root)
                        step_tools[#step_tools + 1] = {
                            name = call.name,
                            status = rec and rec.status or "completed",
                            failed = exclusive_tool_failed(rec, res),
                            error = (rec and rec.error)
                                or (type(res) == "table" and type(res.error) == "string" and res.error or nil),
                        }
                    end
                else
                    local call = batch.calls[1]
                    run.stage = "execute_tool"
                    run.current_tool_name = call.name
                    local record, result
                    if run.cancelled then
                        result = { ok = false, error = "任务已停止" }
                    else
                        record = append_tool_record(call, tool_position, run)
                        result = self.tools:execute(call, context, run, record)
                    end
                    run.current_tool_name = nil
                    commit_tool_result(call, record, result, run, messages, project_root)
                    step_tools[#step_tools + 1] = {
                        name = call.name,
                        status = record and record.status or "completed",
                        failed = exclusive_tool_failed(record, result),
                        error = (record and record.error)
                            or (type(result) == "table" and type(result.error) == "string" and result.error or nil),
                    }
                    local aborts_batch = type(self.tools.aborts_batch_on_error) ~= "function"
                        or self.tools:aborts_batch_on_error(call.name)
                    if not run.cancelled and not batch.parallel and aborts_batch
                        and exclusive_tool_failed(record, result) then
                        failed_call_name = call.name
                    end
                end
            end
            if run.cancelled then
                return nil, Run.error("llm_cancelled", "用户已取消生成")
            end
            run.context_tokens = self:estimate_context_tokens(messages)
            self.messages, self.project_loaded = messages, project_loaded
            local step_summary = {
                step = step_count,
                tools = step_tools,
                at = os.time(),
            }
            if _main_monitor then
                pcall(_main_monitor.on_step, _main_monitor, step_summary)
            end
            if self.options and type(self.options.on_step_complete) == "function" then
                pcall(self.options.on_step_complete, messages, step_count, step_summary)
            end
            inject_pending_events_and_steers()
        end
    end
end

---@param user_input string
---@param on_text_delta llm.OnTextDelta
---@param run agent.Run?
---@param on_reasoning_delta llm.OnReasoningDelta?
---@param attachments table[]?
---@param turn_opts table?
---@return string|nil, agent.Error|string|nil
function Agent:chat(user_input, on_text_delta, run, on_reasoning_delta, attachments, turn_opts)
    local has_attachments = type(attachments) == "table" and #attachments > 0
    assert(type(user_input) == "string" and (user_input ~= "" or has_attachments), "Agent 的用户消息不能为空")
    assert(type(on_text_delta) == "function", "Agent 的文本回调必须是函数")
    assert(not self.running, "Agent 已有任务正在执行")
    run = run or Run:new()
    self.running = true
    local _running_guard <close> = setmetatable({ agent = self }, {
        __close = function(guard)
            if guard.agent then
                guard.agent.running = false
                guard.agent = nil
            end
        end,
    })
    local _ = _running_guard

    local ok, text, err = xpcall(function()
        return self:_chat(user_input, on_text_delta, run, on_reasoning_delta, attachments, turn_opts)
    end, debug.traceback)
    if run.scheduler then
        local log = require("log")
        local function run_cleanup(stage, fn)
            local clean_ok, clean_err = xpcall(fn, debug.traceback)
            if not clean_ok then
                log.failure(
                    "agent.agent",
                    string.format("session=%s run=%s stage=%s", tostring(run.session_id), tostring(run.id), stage),
                    clean_err
                )
            end
            return clean_ok
        end

        local abnormal = (not ok) or (text == nil) or run.cancelled
        if abnormal then
            run_cleanup("cancel_all", function() run.scheduler:cancel_all() end)
            run_cleanup("await_all_stopped", function() run.scheduler:await_all_stopped() end)
        else
            run_cleanup("await_all_stopped", function() run.scheduler:await_all_stopped() end)
            if run.cancelled then
                abnormal = true
                run_cleanup("cancel_all_reentrant", function() run.scheduler:cancel_all() end)
                run_cleanup("await_all_stopped_reentrant", function() run.scheduler:await_all_stopped() end)
            end
        end

        if abnormal then
            run_cleanup("interruption_reminder", function()
                local interrupted = run.scheduler:unnotified_interruption_tasks()
                if #interrupted > 0 then
                    local note = require("agent.scheduler").build_interruption_reminder(interrupted)
                    if note then
                        if run.owner and type(run.owner.commit_task_interruption) == "function" then
                            run.owner:commit_task_interruption(run, note, interrupted)
                        end
                        self.messages[#self.messages + 1] = {
                            role = "developer",
                            source = "environment",
                            content = note,
                        }
                        run.context_count = #self.messages
                    end
                end
            end)
        end
    end
    if not ok then
        if Run.is_error(text) then return nil, text end
        return nil, text
    end
    return text, err
end

function Agent:close()
    if self.tools then
        self.tools:close(); self.tools = nil
    end
end

return Agent
