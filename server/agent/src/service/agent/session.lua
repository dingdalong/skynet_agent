local Agent = require("agent.agent")
local class = require("class")
local error_code = require("error_code")
local enum = require("enum")
local skynet = require("skynet")
local Run = require("agent.run")
local Provider = require("agent.model_provider")
local Tools = require("agent.tools")
local crypt = require("skynet.crypt")
local log = require("log")
local config = require("etc.cfg").agent

local DISPLAY_FRAME_BUDGET = 192 * 1024
local MESSAGE_OVERHEAD = 6

---@class agent.session.Message
---@field id string
---@field role integer
---@field content string
---@field created_at integer
---@field status integer
---@field run_id string?
---@field error table?
---@field ret integer?
---@field tool_calls agent.ToolCall[]?
---@field reasoning llm.ReasoningBlock[]?
---@field replies table[]?

---@class agent.session.AgentSession
---@field new fun(self: agent.session.AgentSession, owner: agent.App, model_id: string, existing_id: string?, cloud_project: string?): agent.session.AgentSession
---@field owner agent.App
---@field id string
---@field sequence integer
---@field title string
---@field updated_at integer
---@field revision integer
---@field messages agent.session.Message[]
---@field agent agent?
---@field model_id string
---@field provider_revision string?
---@field run agent.Run?
---@field pending_runs table<agent.Run, boolean>
---@field pending_delta table? 尚未广播的同一消息块增量
---@field cloud_project string? 云端项目名称
---@field project_id string?
---@field needs_workspace boolean
---@field write_lock function
---@field recovery_notice string?
---@field read_only boolean
---@field unloaded boolean
---@field saved_context llm.Message[]
---@field background_tools table<string, boolean>
---@field storage_failed boolean
local AgentSession = class()

local function make_id(prefix)
    return string.format("%s-%s-%s", prefix, crypt.hexencode(crypt.randomkey()), tostring(skynet.genid()))
end

local function now_ms()
    return os.time() * 1000
end

local function failure(code, message, retryable)
    log.info("agent.session", "request", "拒绝请求 code=%d reason=%s", code, message)
    return { ret = code, error = { message = message, retryable = retryable or false } }
end

local function session_title(text)
    local normalized = text:gsub("%s+", " "):match("^%s*(.-)%s*$")
    local length = utf8.len(normalized)
    if length and length > config.session_title_length then
        return normalized:sub(1, utf8.offset(normalized, config.session_title_length + 1) - 1) .. "…"
    end
    return normalized
end

local function encode_message_size(msg)
    local protobuf = require("helper.protobuf")
    protobuf.attach()
    return #protobuf.encode("skynet.agent.v1.ChatMessage", msg)
end

local function truncate_text(text, max_bytes)
    if Tools.truncate_utf8 then
        return Tools.truncate_utf8(text, max_bytes)
    end
    if type(text) ~= "string" then return "", false end
    if #text <= max_bytes then return text, false end
    local marker = "\n…（展示已截断）"
    if max_bytes <= #marker then return "", true end
    return text:sub(1, max_bytes - #marker) .. marker, true
end

local function cap_tool(tool)
    if Tools.cap_tool_display then
        return Tools.cap_tool_display(tool)
    end
    return table.deep_copy(tool)
end

---为单条 ChatMessage 的展示副本执行硬字节预算（默认 ≤ 192 KiB），仅裁剪副本，不影响模型历史。
---@param original agent.session.Message
---@param budget integer?
---@return agent.session.Message, integer
function AgentSession.fit_message(original, budget)
    budget = budget or DISPLAY_FRAME_BUDGET
    local msg = table.deep_copy(original)
    if type(msg.tool_calls) == "table" then
        for i, tool in ipairs(msg.tool_calls) do
            msg.tool_calls[i] = cap_tool(tool)
        end
    end
    local size = encode_message_size(msg)
    if size <= budget then
        return msg, size
    end

    -- 1. 优先丢弃较早工具的 diff 预览。
    for _, tool in ipairs(msg.tool_calls or {}) do
        if type(tool.patch_diffs) == "table" and #tool.patch_diffs > 0 then
            tool.patch_diffs = nil
            tool.patch_diff_omitted = true
            size = encode_message_size(msg)
            if size <= budget then return msg, size end
        end
    end

    -- 2. 按顺序收缩较早工具的输出与参数预览。
    for _, tool in ipairs(msg.tool_calls or {}) do
        local changed = false
        if type(tool.output) == "string" and #tool.output > 256 then
            tool.output = truncate_text(tool.output, 256)
            tool.truncated = true
            changed = true
        end
        if type(tool.arguments) == "string" and #tool.arguments > 256 then
            tool.arguments = truncate_text(tool.arguments, 256)
            tool.truncated = true
            changed = true
        end
        if changed then
            size = encode_message_size(msg)
            if size <= budget then return msg, size end
        end
    end

    -- 3. 按顺序收缩较早思考块预览。
    for _, block in ipairs(msg.reasoning or {}) do
        if type(block.text) == "string" and #block.text > 256 then
            block.text = truncate_text(block.text, 256)
            size = encode_message_size(msg)
            if size <= budget then return msg, size end
        end
    end

    -- 4. 进一步压缩工具与思考辅助字段，再按剩余预算裁剪正文与 replies。
    for _, tool in ipairs(msg.tool_calls or {}) do
        if type(tool.output) == "string" and #tool.output > 0 then
            tool.output = ""
            tool.truncated = true
        end
        if type(tool.arguments) == "string" and #tool.arguments > 64 then
            tool.arguments = truncate_text(tool.arguments, 64)
            tool.truncated = true
        end
        if type(tool.changed_files) == "table" and #tool.changed_files > 4 then
            tool.changed_files = { tool.changed_files[1], tool.changed_files[2], tool.changed_files[3], "…" }
            tool.truncated = true
        end
        if type(tool.permission_reason) == "string" and #tool.permission_reason > 128 then
            tool.permission_reason = truncate_text(tool.permission_reason, 128)
        end
        if type(tool.error) == "string" and #tool.error > 128 then
            tool.error = truncate_text(tool.error, 128)
        end
    end
    for _, block in ipairs(msg.reasoning or {}) do
        if type(block.text) == "string" and #block.text > 64 then
            block.text = truncate_text(block.text, 64)
        end
    end
    size = encode_message_size(msg)
    if size <= budget then return msg, size end

    local raw_content = type(msg.content) == "string" and msg.content or ""
    local raw_replies = type(msg.replies) == "table" and msg.replies or {}
    msg.content = ""
    msg.replies = {}
    local base_size = encode_message_size(msg)
    while base_size > budget - 512 and type(msg.reasoning) == "table" and #msg.reasoning > 0 do
        table.remove(msg.reasoning, 1)
        base_size = encode_message_size(msg)
    end
    while base_size > budget - 512 and type(msg.tool_calls) == "table" and #msg.tool_calls > 1 do
        table.remove(msg.tool_calls, 1)
        base_size = encode_message_size(msg)
    end
    local text_budget = math.max(0, budget - base_size - 64)
    if #raw_replies > 0 then
        local content_cap = math.floor(text_budget / 2)
        local replies_cap = text_budget - content_cap
        msg.content = truncate_text(raw_content, content_cap)
        local kept = {}
        local remaining = replies_cap
        for i = #raw_replies, 1, -1 do
            local reply = raw_replies[i]
            local overhead = 16
            if remaining <= overhead then break end
            local text = truncate_text(reply.text or "", remaining - overhead)
            table.insert(kept, 1, { position = reply.position, text = text })
            remaining = remaining - (#text + overhead)
        end
        msg.replies = kept
    else
        msg.content = truncate_text(raw_content, text_budget)
    end
    size = encode_message_size(msg)
    while size > budget and type(msg.replies) == "table" and #msg.replies > 0 do
        table.remove(msg.replies, 1)
        size = encode_message_size(msg)
    end
    if size > budget then
        local trim = size - budget + 16
        msg.content = truncate_text(msg.content, math.max(0, #msg.content - trim))
        size = encode_message_size(msg)
    end
    return msg, size
end

---@param owner agent.App
---@param model_id string
---@param existing_id string?
---@param cloud_project string?
function AgentSession:ctor(owner, model_id, existing_id, cloud_project)
    self.owner = owner
    self.id = existing_id or make_id("session")
    self.sequence = 0
    self.cloud_project = cloud_project
    self.project_id = nil
    self.needs_workspace = false
    self.write_lock = require("skynet.queue")()
    self.recovery_notice = nil
    self.read_only = false
    self.unloaded = false
    self.saved_context = {}
    self.background_tools = {}
    self.storage_failed = false
    self.title = "新的会话"
    self.updated_at = now_ms()
    self.pending_delta = nil
    self.revision = 0
    self.messages = {}
    self.model_id = model_id
    self.provider_revision = nil
    self.run = nil
    self.pending_runs = owner.pending_runs
    self.agent = nil
    if not existing_id then self:open_agent() end
end

function AgentSession:permission_model_id(model_id)
    local provider = self.owner.model_provider
    local id = provider and provider.permission_model_id
    if id and id ~= "" then return id end
    return model_id
end

function AgentSession:open_agent()
    local owner, model_id = self.owner, self.model_id
    local workspace, item = require("agent.projects").cloud(owner, self.cloud_project, self.project_id)
    self.project_id = item.id
    local container_project
    if config.tools.project_containers then
        container_project = require("agent.workspace").binding(config.tools.workspace_root,
            owner.identity.user_id, item)
        workspace = "/workspace"
    end
    self.agent = Agent:new(Provider.resolve(owner.model_provider, model_id), owner.prompt_templates, {
        workspace = workspace,
        container_project = container_project,
        project_name = item and (item.display_name or item.cloud_project),
        tools = config.tools,
        tool_registry = owner.tool_registry,
        project_instructions_max_bytes = config.project_instructions_max_bytes,
        permission_llm = Provider.resolve(owner.model_provider, self:permission_model_id(model_id)),
        permission = config.permission,
        owner = self,
        session_id = self.id,
    })
    self.provider_revision = owner.model_provider.revision
    -- 已恢复且已有上下文的会话不再重新读取根目录 AGENTS.md，维持原会话前缀稳定。
    if #self.saved_context > 0 then
        self.agent.project_loaded = true
    end
    for _, context_item in ipairs(self.saved_context) do
        self.agent.messages[#self.agent.messages + 1] = context_item
    end
end

function AgentSession:record(kind, data)
    if type(data.tool) == "table" then
        -- 执行器仍会更新同一条工具记录，先冻结本次已完成的部分。
        local tool = table.copy(data.tool)
        data.tool = tool
        if kind == "result" and tool.status == "running" then self.background_tools[tool.id] = true end
    end
    return self.write_lock(require("agent.persistence").append, self, kind, data)
end

---@param text any
---@return boolean
function AgentSession.valid_text(text)
    return type(text) == "string" and text ~= "" and #text <= config.max_message_length and utf8.len(text) ~= nil
end

-- 一个版本对应一次对外可见的更新；读取快照前先结清增量，避免重连后重复追加文字。
function AgentSession:_flush_delta()
    local pending = self.pending_delta
    if not pending then return end
    self.pending_delta = nil
    self.revision = self.revision + 1
    local body = { session_id = self.id, message_id = pending.message_id, revision = self.revision }
    local text = table.concat(pending.chunks)
    if pending.block then
        body.block = pending.block
        body.block.text = text
        self.owner:publish("AgentReasoningDeltaNtf", body)
    else
        body.run_id, body.position, body.delta = pending.run_id, pending.position, text
        self.owner:publish("AgentMessageDeltaNtf", body)
    end
end

local DELTA_SLICE_MAX = 32768

---@param text string
---@param max_bytes integer
---@return string, string
local function take_utf8_prefix(text, max_bytes)
    if #text <= max_bytes then return text, "" end
    local cut = max_bytes
    while cut > 0 do
        local byte = text:byte(cut)
        if byte < 128 then
            break
        elseif byte >= 192 then
            local char_len = byte < 224 and 2 or byte < 240 and 3 or 4
            if cut + char_len - 1 <= max_bytes then
                cut = cut + char_len - 1
            else
                cut = cut - 1
            end
            break
        end
        cut = cut - 1
    end
    if cut <= 0 then cut = max_bytes end
    return text:sub(1, cut), text:sub(cut + 1)
end

---@param run agent.Run
---@param position integer?
---@param delta string
---@param block llm.ReasoningBlock?
function AgentSession:_queue_delta(run, position, delta, block)
    if #delta > DELTA_SLICE_MAX then
        local rest = delta
        while #rest > DELTA_SLICE_MAX do
            local head
            head, rest = take_utf8_prefix(rest, DELTA_SLICE_MAX)
            local slice_block = block and table.copy(block) or nil
            if slice_block then slice_block.status = "streaming" end
            self:_queue_delta(run, position, head, slice_block)
            self:_flush_delta()
        end
        delta = rest
    end
    local pending = self.pending_delta
    if pending and (pending.run_id ~= run.id or pending.position ~= position
            or (pending.block and pending.block.id) ~= (block and block.id)) then
        self:_flush_delta()
        pending = nil
    end
    if not pending then
        pending = { run_id = run.id, message_id = run.message_id, position = position, chunks = {}, bytes = 0 }
        self.pending_delta = pending
        skynet.timeout(10, function()
            if self.pending_delta == pending then self:_flush_delta() end
        end)
    end
    pending.chunks[#pending.chunks + 1] = delta
    pending.bytes = pending.bytes + #delta
    if block then pending.block = table.copy(block) end
    if pending.bytes >= 16384 or (block and block.status ~= "streaming") then self:_flush_delta() end
end

---@param start integer
---@param messages agent.session.Message[]
---@return table
function AgentSession:_build_snapshot(start, messages)
    local notice = self.recovery_notice
    if not notice and not self.unloaded and not Provider.contains(self.owner.model_provider, self.model_id) then
        notice = "原模型不可用，请重新选择"
    end
    if not notice and self.needs_workspace then notice = "原项目目录不可用，请恢复原目录或新建会话" end
    return {
        needs_workspace = self.needs_workspace,
        session = {
            id = self.id,
            title = self.title,
            updated_at = self.updated_at,
            revision = self.revision,
            message_start = start,
            messages = messages,
            run_id = self.run and self.run.id or "",
            cancelling = self.run and self.run.cancelled or false,
        },
        recovery_notice = notice,
        read_only = self.read_only or self.storage_failed,
        cloud_project = self.cloud_project,
        model_id = self.model_id,
        permission_model_id = self:permission_model_id(self.model_id),
    }
end

---@param start integer?
---@param finish integer?
---@return table
function AgentSession:snapshot(start, finish)
    self:_flush_delta()
    if start == 0 and finish == 0 then
        return self:_build_snapshot(0, {})
    end
    local explicit = start ~= nil or finish ~= nil
    finish = finish or #self.messages
    start = start or math.max(0, finish - 2)
    local messages, sizes = {}, {}
    for i = start + 1, finish do
        local fitted, size = AgentSession.fit_message(self.messages[i], DISPLAY_FRAME_BUDGET)
        messages[#messages + 1] = fitted
        sizes[#sizes + 1] = size
    end
    -- 最近 2 条消息合计超 192 KiB 时，状态通知与响应自动降级为仅携带最近 1 条。
    if not explicit and #messages == 2 and (sizes[1] + sizes[2] + MESSAGE_OVERHEAD * 2 > DISPLAY_FRAME_BUDGET) then
        start = finish - 1
        messages = { messages[2] }
    end
    return self:_build_snapshot(start, messages)
end

-- 按 protobuf 编码后真实字节以 192 KiB 为预算切页；单条大消息已裁剪至 ≤ 192 KiB 并独占一页。
function AgentSession:history(before)
    self:_flush_delta()
    local finish = before == 0 and #self.messages or before
    if finish > #self.messages then
        return failure(error_code.invalid_param, "历史位置已变化，请重新打开会话")
    end
    local start, bytes = finish, 0
    local reversed = {}
    while start > 0 and finish - start < 20 do
        local fitted, size = AgentSession.fit_message(self.messages[start], DISPLAY_FRAME_BUDGET)
        local entry_size = size + MESSAGE_OVERHEAD
        if start < finish and bytes + entry_size > DISPLAY_FRAME_BUDGET then break end
        reversed[#reversed + 1] = fitted
        bytes, start = bytes + entry_size, start - 1
    end
    local messages = {}
    for i = #reversed, 1, -1 do
        messages[#messages + 1] = reversed[i]
    end
    return { ret = error_code.succ, chat_session = self:_build_snapshot(start, messages) }
end

function AgentSession:_publish()
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentSessionUpdatedNtf", { chat_session = self:snapshot() })
end

---@param model_id string
---@return table
function AgentSession:set_model(model_id)
    local provider = self.owner.model_provider
    if not Provider.contains(provider, model_id) then return failure(error_code.invalid_param, "模型不在可选清单中") end
    if self.read_only or self.storage_failed then return failure(error_code.fail, "会话仅可阅读") end
    self:record("model", { model_id = model_id })
    if self.agent and (not self.run or self.provider_revision == provider.revision) then
        self.agent:set_llm(Provider.resolve(provider, model_id),
            Provider.resolve(provider, self:permission_model_id(model_id)))
        self.provider_revision = provider.revision
    end
    self.model_id = model_id
    self:_publish()
    return { ret = error_code.succ, chat_session = self:snapshot() }
end

function AgentSession:_on_reasoning(run, block, delta)
    self:_queue_delta(run, block.position, delta, block)
end

---@param args table
---@return table
function AgentSession:send_message(args)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if self.run then return failure(error_code.server_busy, "该会话仍在生成", true) end
    local provider = self.owner.model_provider
    if not provider then return failure(error_code.fail, "Agent 管理员尚未配置模型服务") end
    if not Provider.contains(provider, self.model_id) then
        return failure(error_code.invalid_param, "原模型不可用，请重新选择")
    end
    if self.agent and self.provider_revision ~= provider.revision then
        self.agent:set_llm(Provider.resolve(provider, self.model_id),
            Provider.resolve(provider, self:permission_model_id(self.model_id)))
        self.provider_revision = provider.revision
    end
    if self.sequence > 0 and self.cloud_project then
        self.needs_workspace = not pcall(require("agent.projects").cloud, self.owner, self.cloud_project,
            self.project_id)
    end
    if self.needs_workspace or not self.agent and not pcall(self.open_agent, self) then
        return failure(error_code.fail, "请检查模型、恢复原项目目录或新建会话")
    end
    local text = args.text
    local retry_id = args.retry_run_id or ""
    local previous = self.messages[#self.messages]
    if retry_id ~= "" then
        if not previous or previous.run_id ~= retry_id or previous.status ~= enum.message_status.failed
            or not previous.error or not previous.error.retryable then
            return failure(error_code.invalid_param, "该消息已不能重试")
        end
        text = self.messages[#self.messages - 1].content
    end
    if not self.valid_text(text) then
        return failure(error_code.invalid_param, "消息格式无效或内容过长")
    end
    local run = Run:new()
    ---@cast run agent.Run
    run.id = make_id("run")
    run.owner = self
    run.session_id = self.id
    run.retry = retry_id ~= ""
    if retry_id == "" then
        self.messages[#self.messages + 1] = {
            id = make_id("message"),
            role = 1,
            content = text,
            created_at = now_ms(),
            status = enum.message_status.completed,
        }
        run.assistant = {
            id = make_id("message"), role = 2, created_at = now_ms(), reasoning = {}, tool_calls = {}, replies = {}
        }
        self.messages[#self.messages + 1] = run.assistant
    else
        run.assistant = previous
        for _, blocks in ipairs({ previous.reasoning or {}, previous.tool_calls or {}, previous.replies or {} }) do
            for _, block in ipairs(blocks) do
                run.message_position = math.max(run.message_position, block.position or 0)
            end
        end
    end
    run.message_id = run.assistant.id
    run.assistant.content = run.retry and run.assistant.content or ""
    run.assistant.status = enum.message_status.streaming
    run.assistant.run_id = run.id
    run.assistant.error = nil
    run.assistant.ret = nil
    self.title = session_title(text)
    self.updated_at = now_ms()
    self.run = run
    self.pending_runs[run] = true
    local saved, save_error = pcall(self.record, self, "ask", {
        run = run.id,
        message = run.message_id,
        text = text,
        user_message = self.messages[#self.messages - 1].id,
        time = self.updated_at,
        model_id = self.model_id,
        cloud_project = self.cloud_project,
        project_id = self.project_id,
        title = self.title,
        retry = run.retry,
    })
    if not saved then
        run:log_failure("save_question", save_error)
        self.run = nil
        self.pending_runs[run] = nil
        return failure(error_code.call_fail, "提问未确认，请重新同步会话", true)
    end
    self:_publish()
    local response = { ret = error_code.succ, chat_session = self:snapshot() }
    skynet.fork(function() self:_run_request(run, text) end)
    return response
end

---@param run agent.Run
---@param delta string
---@param position integer?
function AgentSession:_on_delta(run, delta, position)
    if run.cancelled then error(Run.error("llm_cancelled", "用户已取消生成"), 0) end
    run.assistant.content = run.assistant.content .. delta
    self:_queue_delta(run, position, delta)
end

---@param message_id string
---@param record table
function AgentSession:_on_tool_update(message_id, record)
    local display = cap_tool(record)
    if self.background_tools[record.id] and record.status ~= "running" then
        self.background_tools[record.id] = nil
        self:record("tool_end", { run = record.run_id, id = record.id, tool = display })
    end
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentToolUpdatedNtf", {
        session_id = self.id,
        message_id = message_id,
        tool = display,
        revision = self.revision,
    })
end

---@param run agent.Run
---@param text string
function AgentSession:_run_request(run, text)
    local replies_by_key, reasoning_by_key = {}, {}
    local function on_text(delta, key)
        if run.cancelled then error(Run.error("llm_cancelled", "用户已取消生成"), 0) end
        local position
        if key then
            local block = replies_by_key[key]
            if not block then
                block = { position = run:next_position(), text = "" }
                replies_by_key[key] = block
                run.assistant.replies = run.assistant.replies or {}
                run.assistant.replies[#run.assistant.replies + 1] = block
            end
            block.text = block.text .. delta
            position = block.position
        end
        self:_on_delta(run, delta, position)
    end
    local function on_reasoning(delta, key, complete)
        if run.cancelled then return end
        local block = reasoning_by_key[key]
        if not block then
            block = {
                id = key,
                run_id = run.id,
                model_id = self.model_id,
                text = "",
                position = run:next_position(),
                status = "streaming",
            }
            reasoning_by_key[key] = block
            run.assistant.reasoning = run.assistant.reasoning or {}
            run.assistant.reasoning[#run.assistant.reasoning + 1] = block
        end
        block.text = block.text .. delta
        if complete then block.status = "completed" end
        self:_on_reasoning(run, block, delta)
    end

    local ok, result, err = xpcall(function()
        return self.agent:chat(text, on_text, run, on_reasoning)
    end, debug.traceback)
    -- 终态先整理已收到的正文与思考并一次落盘，再释放占用。
    local assistant = run.assistant
    if assistant.replies and #assistant.replies > 0 then
        local chunks = {}
        for _, reply in ipairs(assistant.replies) do chunks[#chunks + 1] = reply.text end
        assistant.content = table.concat(chunks)
    end
    local terminal_block_status
    if run.cancelled then
        assistant.status = enum.message_status.cancelled
        terminal_block_status = "cancelled"
    elseif not ok or not result then
        run:log_failure(run.stage, ok and err or result)
        assistant.status = enum.message_status.failed
        assistant.ret = error_code.call_fail
        assistant.error = { message = "对话请求失败，请稍后重试", retryable = true }
        terminal_block_status = "failed"
    else
        assistant.status = enum.message_status.completed
        terminal_block_status = "completed"
        if not assistant.replies or #assistant.replies == 0 then assistant.content = result end
    end
    for _, block in ipairs(assistant.reasoning or {}) do
        if block.status == "streaming" then
            block.status = terminal_block_status
            self:_on_reasoning(run, block, "")
        end
    end
    self.updated_at = now_ms()
    local saved, save_error = pcall(self.record, self, "finish", {
        status = assistant.status,
        run = run.id,
        time = self.updated_at,
        content = assistant.content,
        error = assistant.error,
        reasoning = assistant.reasoning,
        replies = assistant.replies,
    })
    self.run = nil
    self.pending_runs[run] = nil
    if not saved then
        run:log_failure("save_finish", save_error)
        assistant.status = enum.message_status.failed
        assistant.error = { message = "保存结果未确认，请重新同步", retryable = false }
    end
    self:_publish()
end

---@param args table
---@return table
function AgentSession:cancel_run(args)
    if type(args.run_id) ~= "string" or args.run_id == "" then
        return failure(error_code.invalid_param, "生成任务 ID 无效")
    end
    local run = self.run
    if run and run.id == args.run_id and not run.cancelled then
        run.cancelled = true
        self:_publish()
        run:cancel()
    end
    return { ret = error_code.succ }
end

function AgentSession:close()
    if not self.agent then return end
    self.agent:close()
end

return AgentSession
