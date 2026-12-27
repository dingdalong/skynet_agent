local class = require("class")

local MAX_PENDING_STEERS = 5
local STEER_MERGE_SEPARATOR = "\n\n"
local MAX_OTHER_TEXT_BYTES = 4096

---@class agent.Error
---@field code string 可公开的结构化错误码
---@field message string 内部诊断说明（不直接写入外发日志）
---@field provider_code string? 经白名单校验的供应商错误码
---@field _retry_meta table? 仅供内部重试策略分类使用的运行期元数据（不外发、不落库）

---@class agent.QuestionOption
---@field label string
---@field description string

---@class agent.UserQuestion
---@field id string
---@field question string
---@field multi_select boolean
---@field options agent.QuestionOption[]

---@class agent.PendingQuestion
---@field run_id string
---@field call_id string
---@field questions agent.UserQuestion[]

---@class agent.QuestionAnswer
---@field question_id string
---@field selected string[]
---@field other_text string

---@class agent.SteerMessage
---@field id string
---@field text string
---@field created_at integer
---@field position integer

---@class agent.Run
---@field new fun(self: agent.Run): agent.Run
---@field cancelled boolean
---@field is_subagent boolean
---@field scheduler agent.Scheduler?
---@field waiting_summary string
---@field llm_request llm.Request?
---@field permission_request llm.Request?
---@field executions table<string, agent.ToolRuntime> 按运行或进程 ID 取消调用
---@field id string?
---@field session_id string?
---@field owner agent.session.AgentSession?
---@field message_id string?
---@field user_message agent.session.Message?
---@field assistant agent.session.Message
---@field _partial_mark table?
---@field _replies_by_key table<string, table>?
---@field _reasoning_by_key table<string, table>?
---@field close_error string?
---@field stage string 当前执行阶段，只用于服务端诊断
---@field message_position integer
---@field context_count integer?
---@field context_tokens integer?
---@field pending_question agent.PendingQuestion?
---@field question_waiter thread?
---@field question_answers agent.QuestionAnswer[]?
---@field retry_waiter thread?
---@field status_notice string
---@field usage table?
---@field identity table?
---@field pending_steers agent.SteerMessage[]
---@field pending_monitor_hints table[]
---@field monitors table<string, table>
---@field current_tool_name string?
---@field finalizing boolean 任务是否已进入收尾阶段（拒绝新插话避免丢失）
---@field kernel_canceller (fun(run: agent.Run))? 外部内核协议级优雅取消回调（优先于直接断 socket）
---@field termination_state "not_started"|"confirmed_exited"|"confirmed_destroyed"|"unconfirmed"|nil
---@field terminated boolean
---@field terminated_waiters thread[]
local Run = class()

Run.STEER_MERGE_SEPARATOR = STEER_MERGE_SEPARATOR

Run.MAX_PENDING_STEERS = MAX_PENDING_STEERS

local VALID_TERMINATION_STATES = {
    not_started = true,
    confirmed_exited = true,
    confirmed_destroyed = true,
    unconfirmed = true,
}

---结构化错误元表，保持模块级稳定引用以兼容热更新。
Run.Error = {
    __tostring = function(self)
        return self.message or self.code
    end,
}

local provider_codes = {
    invalid_api_key = true,
    authentication_error = true,
    insufficient_quota = true,
    insufficient_balance = true,
    insufficient_credits = true,
    billing_hard_limit_reached = true,
    account_deactivated = true,
    usage_limit_reached = true,
    invalid_request_error = true,
    invalid_request = true,
    model_not_found = true,
    context_length_exceeded = true,
    rate_limit_exceeded = true,
    server_error = true,
    internal_error = true,
    server_overloaded = true,
    max_output_tokens = true,
    content_filter = true,
}

---供应商可自由填写错误码，未知值和自由文本一样可能含有敏感内容。
---@param value any
---@return string?
function Run.provider_code(value)
    return provider_codes[value] and value or nil
end

---@param code string
---@param message string?
---@param provider_code any
---@return agent.Error
function Run.error(code, message, provider_code)
    assert(type(code) == "string" and code:match("^[a-z0-9_]+$"), "结构化错误码无效")
    local current = require("agent.run")
    return setmetatable({
        code = code,
        message = message or code,
        provider_code = current.provider_code(provider_code),
    }, current.Error)
end

---@param value any
---@return boolean
function Run.is_error(value)
    return type(value) == "table" and getmetatable(value) == require("agent.run").Error
end

---@param err any
---@return string
function Run.reason(err)
    if err == nil then return "missing_error" end
    if Run.is_error(err) then
        if err.provider_code and Run.provider_code(err.provider_code) then
            return err.code .. " " .. err.provider_code
        end
        return err.code
    end
    if type(err) == "string" then
        local line = err:match("^[^\r\n]*") or ""
        -- 未分类异常仅保留当前 VM 已加载的 Agent 模块源码位置，不暴露原始正文或路径。
        local module, number = line:match("src/service/agent/([%w_/]+)%.lua:(%d+):")
        if module and #number <= 6 and package.loaded["agent." .. module:gsub("/", ".")] then
            return "internal_error " .. module .. ".lua:" .. number
        end
        return "unclassified_error"
    end
    return "unclassified_error"
end

function Run:ctor()
    self.stage = "start"
    self.cancelled, self.executions = false, {}
    self.is_subagent = false
    self.scheduler = nil
    self.waiting_summary = ""
    self.llm_request = nil
    self.permission_request = nil
    self.close_error = nil
    self.id = nil
    self.session_id = nil
    self.message_id = nil
    self.user_message = nil
    self.assistant = { reasoning = {}, tool_calls = {}, replies = {}, compactions = {}, steers = {}, tasks = {} }
    self._partial_mark = nil
    self._replies_by_key = nil
    self._reasoning_by_key = nil
    self.owner = nil
    self.message_position = 0
    self.context_count = nil
    self.context_tokens = nil
    self.pending_question = nil
    self.question_waiter = nil
    self.question_answers = nil
    self.retry_waiter = nil
    self.status_notice = ""
    self.usage = nil
    self.identity = nil
    self.pending_steers = {}
    self.pending_monitor_hints = {}
    self.monitors = {}
    self.current_tool_name = nil
    self.finalizing = false
    self.kernel_canceller = nil
    self.termination_state = nil
    self.terminated = false
    self.terminated_waiters = {}
end

---注册外部内核协议级优雅取消处理器（取消时优先触发，不提前强断控制通道）。
---@param canceller (fun(run: agent.Run))?
function Run:set_kernel_canceller(canceller)
    self.kernel_canceller = type(canceller) == "function" and canceller or nil
end

---记录四态终止状态并唤醒全部等待退出屏障的协程。
---@param state "not_started"|"confirmed_exited"|"confirmed_destroyed"|"unconfirmed"
function Run:mark_terminated(state)
    assert(VALID_TERMINATION_STATES[state] == true, "无效的终止状态: " .. tostring(state))
    self.termination_state = state
    self.terminated = true
    if #self.terminated_waiters > 0 then
        local waiters = self.terminated_waiters
        self.terminated_waiters = {}
        local skynet = require("skynet")
        for _, co in ipairs(waiters) do
            skynet.wakeup(co)
        end
    end
end

---等待本轮执行到达明确四态终止状态（供回滚、重跑、释槽与启下任务前的退出屏障使用）。
---@param max_wait_ms integer?
---@return "not_started"|"confirmed_exited"|"confirmed_destroyed"|"unconfirmed"|nil
function Run:await_terminated(max_wait_ms)
    if self.terminated then
        return self.termination_state
    end
    if max_wait_ms == 0 then
        return nil
    end
    local skynet = require("skynet")
    local co = coroutine.running()
    local timed_out = false
    local timer_active = false
    if max_wait_ms ~= nil then
        timer_active = true
        skynet.timeout(math.max(1, math.ceil(max_wait_ms / 10)), function()
            if timer_active then
                timer_active = false
                timed_out = true
                skynet.wakeup(co)
            end
        end)
    end
    while not self.terminated and not timed_out do
        local exists = false
        for i = 1, #self.terminated_waiters do
            if self.terminated_waiters[i] == co then
                exists = true
                break
            end
        end
        if not exists then
            self.terminated_waiters[#self.terminated_waiters + 1] = co
        end
        skynet.wait(co)
    end
    timer_active = false
    for i = #self.terminated_waiters, 1, -1 do
        if self.terminated_waiters[i] == co then
            table.remove(self.terminated_waiters, i)
        end
    end
    return self.terminated and self.termination_state or nil
end

---@param stage string
---@param err any
function Run:log_failure(stage, err)
    require("log").info("agent.session", "run", "session=%s run=%s stage=%s reason=%s",
        self.session_id, self.id, stage, Run.reason(err))
end

function Run:next_position()
    self.message_position = self.message_position + 1
    return self.message_position
end

---@param call_id string
---@param questions agent.UserQuestion[]
---@return agent.QuestionAnswer[]?, string?
function Run:wait_question(call_id, questions)
    if self.cancelled then return nil, "任务已停止" end
    self.stage = "wait_question"
    self.pending_question = {
        run_id = self.id or "",
        call_id = call_id,
        questions = table.deep_copy(questions),
    }
    self.question_answers = nil
    self.question_waiter = coroutine.running()
    if self.owner then self.owner:_publish() end
    while not self.cancelled and self.question_answers == nil do
        require("skynet").wait(self.question_waiter)
    end
    local answers = self.question_answers
    self.pending_question = nil
    self.question_waiter = nil
    self.question_answers = nil
    if self.cancelled or not answers then
        return nil, "任务已停止"
    end
    return answers, nil
end

---@param raw_answers table
---@param questions agent.UserQuestion[]
---@return agent.QuestionAnswer[]?, string?
local function validate_answers(raw_answers, questions)
    if type(raw_answers) ~= "table" then
        return nil, "回答内容无效"
    end
    local by_id = {}
    for _, raw in ipairs(raw_answers) do
        if type(raw) ~= "table" or type(raw.question_id) ~= "string" or raw.question_id == "" then
            return nil, "回答缺少问题标识"
        end
        if by_id[raw.question_id] then
            return nil, "问题回答重复: " .. raw.question_id
        end
        by_id[raw.question_id] = raw
    end
    local expected_count = 0
    local normalized = {}
    for _, question in ipairs(questions) do
        expected_count = expected_count + 1
        local raw = by_id[question.id]
        if not raw then
            return nil, "请完整回答所有问题"
        end
        local valid_labels = {}
        for _, opt in ipairs(question.options) do
            valid_labels[opt.label] = true
        end
        local selected = {}
        local seen_selected = {}
        if raw.selected ~= nil then
            if type(raw.selected) ~= "table" then
                return nil, "选项回答格式无效"
            end
            for _, label in ipairs(raw.selected) do
                if type(label) ~= "string" or not valid_labels[label] then
                    return nil, "包含无效的选项: " .. tostring(label)
                end
                if not seen_selected[label] then
                    seen_selected[label] = true
                    selected[#selected + 1] = label
                end
            end
        end
        if not question.multi_select and #selected > 1 then
            return nil, "单选题只能选择一个选项"
        end
        local other_text = ""
        if raw.other_text ~= nil then
            if type(raw.other_text) ~= "string" or not utf8.len(raw.other_text) or raw.other_text:find("%z") then
                return nil, "补充说明必须为有效 UTF-8 文本"
            end
            other_text = raw.other_text:match("^%s*(.-)%s*$") or ""
            if #other_text > MAX_OTHER_TEXT_BYTES then
                return nil, "补充说明过长"
            end
        end
        if #selected == 0 and other_text == "" then
            return nil, "请为每个问题至少选择一个选项或填写补充说明"
        end
        normalized[#normalized + 1] = {
            question_id = question.id,
            selected = selected,
            other_text = other_text,
        }
    end
    local actual_count = 0
    for _ in pairs(by_id) do actual_count = actual_count + 1 end
    if actual_count ~= expected_count then
        return nil, "包含未知问题的回答"
    end
    return normalized, nil
end

---@param call_id string
---@param raw_answers table
---@param before_wake (fun())?
---@return boolean, string?
function Run:answer_question(call_id, raw_answers, before_wake)
    if self.cancelled then return false, "任务已停止" end
    local pending = self.pending_question
    if not pending or pending.call_id ~= call_id then
        return false, "当前没有待回答的匹配问题"
    end
    local normalized, err = validate_answers(raw_answers, pending.questions)
    if not normalized then
        return false, err
    end
    self.question_answers = normalized
    self.pending_question = nil
    local waiter = self.question_waiter
    self.question_waiter = nil
    if before_wake then before_wake() end
    if waiter then require("skynet").wakeup(waiter) end
    return true, nil
end

---计算排队插话按 `STEER_MERGE_SEPARATOR` 合并后的总字节数（支持新增试算或替换指定插话试算）。
---@param list agent.SteerMessage[]
---@param extra_text string?
---@param replace_id string?
---@param replace_text string?
---@return integer
local function merged_steer_bytes(list, extra_text, replace_id, replace_text)
    local total = 0
    local count = 0
    for _, item in ipairs(list) do
        local t = (replace_id ~= nil and item.id == replace_id) and replace_text or item.text
        if type(t) == "string" and #t > 0 then
            if count > 0 then total = total + #STEER_MERGE_SEPARATOR end
            total = total + #t
            count = count + 1
        end
    end
    if type(extra_text) == "string" and #extra_text > 0 then
        if count > 0 then total = total + #STEER_MERGE_SEPARATOR end
        total = total + #extra_text
    end
    return total
end

---@param steer agent.SteerMessage
---@param max_merged_bytes integer?
---@return boolean, string?, boolean?
function Run:enqueue_steer(steer, max_merged_bytes)
    if self.cancelled then return false, "正在停止当前任务，请稍候", false end
    if self.finalizing then return false, "当前任务正在收尾，请稍候重新发送", false end
    if self.pending_question then return false, "请先回答上方问题，或停止当前任务", false end
    if #self.pending_steers >= MAX_PENDING_STEERS then
        return false, "排队插话已达上限，请等待当前步骤完成", false
    end
    if type(max_merged_bytes) == "number" and max_merged_bytes > 0 then
        if merged_steer_bytes(self.pending_steers, steer.text) > max_merged_bytes then
            return false,
                string.format("排队插话合并后超过单条消息长度上限（%d 字节），请精简内容或等待本轮结束后发送",
                    max_merged_bytes),
                true
        end
    end
    self.pending_steers[#self.pending_steers + 1] = {
        id = steer.id,
        text = steer.text,
        created_at = steer.created_at,
        position = 0,
    }
    if self.scheduler then
        self.scheduler:wake_for_steer()
    end
    return true, nil, false
end

---@return agent.SteerMessage[]?
function Run:drain_steers()
    if #self.pending_steers == 0 then return nil end
    local drained = self.pending_steers
    self.pending_steers = {}
    return drained
end

---撤回尚未被 drain_steers() 注入的排队插话。
---@param steer_id string
---@return boolean, string?
function Run:cancel_steer(steer_id)
    if self.cancelled then return false, "任务已停止，无法撤回插话" end
    if self.finalizing then return false, "当前任务正在收尾，该插话已无法撤回" end
    for index, item in ipairs(self.pending_steers) do
        if item.id == steer_id then
            table.remove(self.pending_steers, index)
            return true, nil
        end
    end
    return false, "该插话已注入任务，无法撤回"
end

---修改尚未被 drain_steers() 注入的排队插话正文。
---@param steer_id string
---@param text string
---@param max_merged_bytes integer?
---@return boolean, string?, boolean?
function Run:edit_steer(steer_id, text, max_merged_bytes)
    if self.cancelled then return false, "任务已停止，无法修改插话", false end
    if self.finalizing then return false, "当前任务正在收尾，该插话已无法修改", false end
    local target = nil
    for _, item in ipairs(self.pending_steers) do
        if item.id == steer_id then
            target = item
            break
        end
    end
    if not target then
        return false, "该插话已注入任务，无法修改", false
    end
    if type(max_merged_bytes) == "number" and max_merged_bytes > 0 then
        if merged_steer_bytes(self.pending_steers, nil, steer_id, text) > max_merged_bytes then
            return false,
                string.format("修改后排队插话合并长度超过上限（%d 字节），已保留原内容", max_merged_bytes),
                true
        end
    end
    target.text = text
    return true, nil, false
end

---在退避等待期间可被 cancel() 或关服立即唤醒中断。
---@param delay_ms integer
---@return boolean completed 正常等满返回 true；等待前或等待期间被取消返回 false
function Run:wait_retry(delay_ms)
    if self.cancelled then return false end
    local ticks = math.max(1, math.ceil((delay_ms or 0) / 10))
    local skynet = require("skynet")
    assert(
        type(skynet.wait) == "function"
        and type(skynet.wakeup) == "function"
        and type(skynet.timeout) == "function",
        "Run:wait_retry 依赖 skynet.wait/wakeup/timeout"
    )
    local co = coroutine.running()
    local done = false
    self.retry_waiter = co
    skynet.timeout(ticks, function()
        if not done and self.retry_waiter == co then
            done = true
            self.retry_waiter = nil
            skynet.wakeup(co)
        end
    end)
    while not done and not self.cancelled do
        skynet.wait(co)
    end
    done = true
    if self.retry_waiter == co then
        self.retry_waiter = nil
    end
    return not self.cancelled
end

---@param mon_id string
---@param handle table
function Run:register_monitor(mon_id, handle)
    if self.cancelled then
        if type(handle) == "table" and type(handle.stop) == "function" then
            pcall(handle.stop, handle)
        end
        return
    end
    self.monitors[mon_id] = handle
end

---@param mon_id string
---@param handle table?
function Run:unregister_monitor(mon_id, handle)
    if handle == nil or self.monitors[mon_id] == handle then
        self.monitors[mon_id] = nil
    end
end

---@param hint table
function Run:enqueue_monitor_hint(hint)
    if self.cancelled or self.finalizing or type(hint) ~= "table" then return end
    if #self.pending_monitor_hints >= 3 then return end
    self.pending_monitor_hints[#self.pending_monitor_hints + 1] = hint
end

---@return table[]?
function Run:drain_monitor_hints()
    if #self.pending_monitor_hints == 0 then return nil end
    local drained = self.pending_monitor_hints
    self.pending_monitor_hints = {}
    return drained
end

function Run:cancel()
    self.cancelled = true
    self.pending_question = nil
    self.pending_steers = {}
    self.pending_monitor_hints = {}
    self.status_notice = ""
    self.waiting_summary = ""
    local monitors = self.monitors
    self.monitors = {}
    for _, mon in pairs(monitors) do
        if type(mon) == "table" and type(mon.stop) == "function" then
            pcall(mon.stop, mon)
        end
    end
    local waiter = self.question_waiter
    self.question_waiter = nil
    local retry_waiter = self.retry_waiter
    self.retry_waiter = nil
    if self.scheduler then
        pcall(self.scheduler.cancel_all, self.scheduler)
    end
    local main, permission = self.llm_request, self.permission_request
    local ok = not main or main:cancel()
    if permission and not permission:cancel() then ok = false end
    local canceller = self.kernel_canceller
    if type(canceller) == "function" then
        -- 外部内核统一走协议级优雅取消，不提前断掉底层控制通道。
        pcall(canceller, self)
    else
        for id, runtime in pairs(self.executions) do runtime:terminate(id) end
    end
    local skynet = require("skynet")
    if waiter then skynet.wakeup(waiter) end
    if retry_waiter then skynet.wakeup(retry_waiter) end
    self.close_error = main and main.close_error or permission and permission.close_error
    return ok
end

return Run
