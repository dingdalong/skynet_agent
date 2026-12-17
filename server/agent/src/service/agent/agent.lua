local class = require("class")
local skynet = require("skynet")
local Base = require("agent.llm.base")
local Run = require("agent.run")
local prompts = require("agent.prompts")
local project = require("agent.prompts.project")

local DEFAULT_MAX_PARALLEL_TOOLS = 4

---@class agent
---@field new fun(self: agent, llm_config: llm.Config, templates: agent.PromptTemplates, options: agent.Options?): agent
---@field llm llm.Base
---@field permission_llm_config llm.Config
---@field project_loaded boolean 会话根规则是否已加载
---@field project_label llm.Message?
---@field messages llm.Message[]
---@field options agent.Options?
---@field tools agent.Tools?
---@field running boolean?

---@class agent.Options
---@field workspace string
---@field session_id string
---@field tool_registry agent.ToolRegistry
---@field tools agent.ToolConfig
---@field permission agent.PermissionConfig
---@field permission_llm llm.Config?
---@field owner agent.session.AgentSession?
---@field project_instructions_max_bytes integer?
---@field prompt_templates agent.PromptTemplates?
---@field project table?
---@field runtime agent.tools.Runtime?
---@field project_name string?

local Agent = class()

---@param llm_config llm.Config
---@param templates agent.PromptTemplates
---@param options agent.Options?
function Agent:ctor(llm_config, templates, options)
    assert(type(llm_config) == "table", "Agent 的 LLM 配置必须是 table")

    self.project_loaded = false
    self.project_label = nil
    self.options = options and table.copy(options) or nil
    if self.options then self.options.prompt_templates = templates end
    self.permission_llm_config = table.deep_copy(options and options.permission_llm or llm_config)
    self.llm = Base:new(llm_config, "main")
    self.tools = nil
    self.running = false
    local facts = options and {
        workspace = options.workspace,
        tools = options.tool_registry.specs,
        permission = options.permission,
        tool_config = options.tools,
    } or nil
    self.messages = prompts.initial_messages(templates, facts)
    if options and options.project_name then
        self.project_label = { role = "user", source = "app", content = "当前云端项目: " .. options.project_name }
        self.messages[#self.messages + 1] = self.project_label
    end
end

---@param llm_config llm.Config
---@param permission_config llm.Config?
function Agent:set_llm(llm_config, permission_config)
    assert(type(llm_config) == "table", "Agent 的 LLM 配置必须是 table")
    self.permission_llm_config = table.deep_copy(permission_config or llm_config)
    self.llm:set_config(llm_config)
    if self.tools then self.tools:set_llm(self.permission_llm_config) end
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

---保存单个工具结果并追加到模型上下文。
---@param call llm.Message
---@param record agent.ToolCall?
---@param result table
---@param run agent.Run
---@param messages llm.Message[]
local function commit_tool_result(call, record, result, run, messages)
    local tools_mod = require("agent.tools")
    if run.owner then
        run.stage = "save_tool_result"
        run.owner:record("result", {
            run = run.id,
            id = call.call_id,
            result = result,
            tool = record and tools_mod.cap_tool_display(record) or nil,
        })
    end
    messages[#messages + 1] = {
        type = "function_call_output",
        call_id = call.call_id,
        output = tools_mod.format_model_output(result),
        source = "tool",
    }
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

    local function launch()
        if launching then return end
        launching = true
        while active < limit and next_index <= count do
            local index = next_index
            next_index = next_index + 1
            if run.cancelled then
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
    return records, results
end

---@param user_input string
---@param on_text_delta llm.OnTextDelta
---@param run agent.Run
---@param on_reasoning_delta llm.OnReasoningDelta?
---@return string|nil
---@return agent.Error|string|nil
function Agent:_chat(user_input, on_text_delta, run, on_reasoning_delta)
    assert(
        type(user_input) == "string" and user_input ~= "",
        "Agent 的用户消息不能为空"
    )
    assert(type(on_text_delta) == "function", "Agent 的文本回调必须是函数")

    run.stage = "initialize_tools"
    if self.options and not self.tools then
        self.tools = require("agent.tools"):new(self.options, self.permission_llm_config)
    end
    local messages = table.copy(self.messages)
    local text = {}
    local project_loaded = self.project_loaded
    -- 会话根目录规则仅在会话开始时读取一次，后续轮次不再重读或改写前缀。
    if self.tools and not project_loaded then
        run.stage = "load_project"
        local ok_rules, instructions = pcall(self.tools.runtime.project, self.tools.runtime, run,
            self.options.project_instructions_max_bytes or 32768)
        if not ok_rules then
            if Run.is_error(instructions) then error(instructions, 0) end
            error(Run.error("project_rules_error", tostring(instructions)), 0)
        end
        local rule_message = project.message(instructions)
        if rule_message then messages[#messages + 1] = rule_message end
        project_loaded = true
    end
    messages[#messages + 1] = { role = "user", content = user_input, source = "user" }
    local callbacks = {
        on_text = on_text_delta,
        on_reasoning = on_reasoning_delta,
    }
    while true do
        run.stage = "request_model"
        local options = self.tools and { tools = self.options.tool_registry.specs, parallel_tool_calls = true } or nil
        local ok, reply, err, response = pcall(self.llm.stream, self.llm,
            table.copy(messages), callbacks, run, options)
        if not ok or reply == nil then
            if not ok then
                return nil,
                    Run.is_error(reply) and reply or Run.error("llm_call_failed", "调用 LLM 失败: " .. tostring(reply))
            end
            return nil, err or Run.error("llm_request_failed", "LLM 请求失败")
        end
        if run and run.cancelled then
            return nil, Run.error("llm_cancelled", "用户已取消生成")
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
        if run.owner then
            -- 每次完整模型响应只追加本轮新增的上下文。
            local items = {}
            for i = start + 1, #messages do items[#items + 1] = messages[i] end
            run.stage = "save_response"
            run.owner:record("response", {
                run = run.id,
                items = items,
                text = reply,
                calls = response.calls,
                tool_position = tool_position,
            })
            run.context_count = #messages
        end
        if #response.calls == 0 then
            self.messages, self.project_loaded = messages, project_loaded
            return table.concat(text)
        end
        assert(self.tools, "Agent 没有启用工具")
        -- 从第一条工具调用开始保留事实，失败和取消不再回滚已经发生的动作。
        self.messages, self.project_loaded = messages, project_loaded
        local context = { user_input = user_input, history = messages }
        local failed_call_name = nil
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
                    }, run, messages)
                end
            elseif batch.parallel and #batch.calls > 1 then
                run.stage = "execute_tool"
                local records, results = execute_parallel_batch(self, batch.calls, context, run, tool_position)
                for index, call in ipairs(batch.calls) do
                    commit_tool_result(call, records[index], results[index], run, messages)
                end
            else
                local call = batch.calls[1]
                run.stage = "execute_tool"
                local record, result
                if run.cancelled then
                    result = { ok = false, error = "任务已停止" }
                else
                    record = append_tool_record(call, tool_position, run)
                    result = self.tools:execute(call, context, run, record)
                end
                commit_tool_result(call, record, result, run, messages)
                if not run.cancelled and not batch.parallel and exclusive_tool_failed(record, result) then
                    failed_call_name = call.name
                end
            end
        end
        if run.cancelled then
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end
    end
end

---@param user_input string
---@param on_text_delta llm.OnTextDelta
---@param run agent.Run?
---@param on_reasoning_delta llm.OnReasoningDelta?
---@return string|nil, agent.Error|string|nil
function Agent:chat(user_input, on_text_delta, run, on_reasoning_delta)
    assert(type(user_input) == "string" and user_input ~= "", "Agent 的用户消息不能为空")
    assert(type(on_text_delta) == "function", "Agent 的文本回调必须是函数")
    assert(not self.running, "Agent 已有任务正在执行")
    run = run or Run:new()
    self.running = true
    local ok, text, err = xpcall(function()
        return self:_chat(user_input, on_text_delta, run, on_reasoning_delta)
    end, debug.traceback)
    self.running = false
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
