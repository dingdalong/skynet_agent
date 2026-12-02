local Agent = require("agent.agent")
local class = require("class")
local error_code = require("error_code")
local enum = require("enum")
local skynet = require("skynet")
local Run = require("agent.run")
local Provider = require("agent.model_provider")
local crypt = require("skynet.crypt")
local log = require("log")
local config = require("etc.cfg").agent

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
---@field new fun(self: agent.session.AgentSession, owner: agent.Chat, model_id: string): agent.session.AgentSession
---@field owner agent.Chat
---@field id string
---@field title string
---@field updated_at integer
---@field revision integer
---@field messages agent.session.Message[]
---@field agent agent
---@field model_id string
---@field provider_revision string?
---@field run agent.Run?
---@field pending_runs table<agent.Run, boolean>
---@field pending_delta table? 尚未广播的同一消息块增量
---@field cloud_project string? 云端项目名称，桌面会话使用 execution_target
---@field needs_workspace boolean
---@field execution_target table?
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

---@param owner agent.Chat
---@param model_id string
function AgentSession:ctor(owner, model_id, target, existing_id, cloud_project)
    self.owner = owner
    self.id = existing_id or make_id("session")
    self.sequence = 0
    self.cloud_project = cloud_project
    self.needs_workspace = false
    self.write_lock = require("skynet.queue")()
    self.recovery_notice = nil
    self.read_only = false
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
    self.execution_target = target
    if not existing_id then self:open_agent() end
end

function AgentSession:permission_model_id(model_id)
    local provider = self.owner.app.model_provider
    local id = provider and provider.permission_model_id
    if id and id ~= "" then return id end
    return model_id
end

function AgentSession:open_agent()
    local workspace
    local target, owner, model_id = self.execution_target, self.owner, self.model_id
    local item, container_project
    if target then
        workspace = target.directory
    else
        workspace, item = require("agent.projects").cloud(owner.app, self.cloud_project, self.project_id)
        self.project_id = item.id
        if config.tools.project_containers then
            container_project = require("agent.workspace").binding(config.tools.workspace_root,
                owner.app.identity.user_id, item)
            workspace = "/workspace"
        end
    end
    self.agent = Agent:new(Provider.resolve(owner.app.model_provider, model_id), owner.prompt_templates, {
        execution_target = target,
        workspace = workspace,
        container_project = container_project,
        project_name = item and (item.display_name or item.cloud_project),
        tools = config.tools,
        tool_registry = owner.app.tool_registry,
        project_instructions_max_bytes = config.project_instructions_max_bytes,
        permission_llm = Provider.resolve(owner.app.model_provider, self:permission_model_id(model_id)),
        permission = config.permission,
        owner = self,
        session_id = self.id,
    })
    self.provider_revision = owner.app.model_provider.revision
    local previous = self.saved_project
    if container_project and previous and previous.workspace ~= workspace then
        -- 已有会话的规则快照使用旧的物理目录，继续会话时按当前挂载点比较来源。
        local source = previous.path and previous.path:match("([^/]+)$")
        previous = { workspace = workspace, path = source and workspace .. "/" .. source, text = previous.text }
    end
    self.agent.project_instructions = previous
    for _, item in ipairs(self.saved_context) do self.agent.messages[#self.agent.messages + 1] = item end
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

---@param run agent.Run
---@param position integer?
---@param delta string
---@param block llm.ReasoningBlock?
function AgentSession:_queue_delta(run, position, delta, block)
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

---@return table
function AgentSession:snapshot(start, finish)
    self:_flush_delta()
    finish = finish or #self.messages
    start = start or math.max(0, finish - 2)
    local messages = {}
    for i = start + 1, finish do messages[#messages + 1] = table.deep_copy(self.messages[i]) end
    local notice = self.recovery_notice
    if not notice and not self.unloaded and not Provider.contains(self.owner.app.model_provider, self.model_id) then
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
        execution_target = self.execution_target,
        cloud_project = self.cloud_project,
        model_id = self.model_id,
        permission_model_id = self:permission_model_id(self.model_id),
    }
end

-- A large individual message occupies a page of its own.
function AgentSession:history(before)
    local finish = before == 0 and #self.messages or before
    if finish > #self.messages then
        return failure(error_code.invalid_param, "历史位置已变化，请重新打开会话")
    end
    local start, bytes = finish, 0
    local protobuf = require("helper.protobuf")
    protobuf.attach()
    while start > 0 and finish - start < 20 do
        local size = #protobuf.encode("skynet.agent.v1.ChatMessage", self.messages[start]) + 6
        if start < finish and bytes + size > 128 * 1024 then break end
        bytes, start = bytes + size, start - 1
    end
    return { ret = error_code.succ, chat_session = self:snapshot(start, finish) }
end

function AgentSession:_publish()
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentSessionUpdatedNtf", { chat_session = self:snapshot() })
end

---@param model_id string
---@return table
function AgentSession:set_model(model_id)
    local provider = self.owner.app.model_provider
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
function AgentSession:send_message(args, connection)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if self.run then return failure(error_code.server_busy, "该会话仍在生成", true) end
    local provider = self.owner.app.model_provider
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
        self.needs_workspace = not pcall(require("agent.projects").cloud, self.owner.app, self.cloud_project,
            self.project_id)
    end
    if self.needs_workspace or not self.agent and not pcall(self.open_agent, self) then
        return failure(error_code.fail, "请检查模型、恢复原项目目录或新建会话")
    end
    local text = args.text
    if self.execution_target then
        local ok, err = pcall(self.owner.app.desktop_connections.available, self.owner.app.desktop_connections,
            self.execution_target, connection and connection.device_id)
        if not ok then return failure(error_code.fail, tostring(err), true) end
    end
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
    run.source_device = connection and connection.device_id or ""
    run.owner = self
    run.session_id = self.id
    run.retry = retry_id ~= ""
    if retry_id == "" then
        self.messages[#self.messages + 1] = {
            id = make_id("message"),
            role = 1,
            content = text,
            created_at = now_ms(),
            status = enum.message_status
                .completed,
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
        target = self.execution_target,
        cloud_project = self.cloud_project,
        project_id = self.project_id,
        title = self.title,
        retry = run.retry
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
    if run.cancelled then error("用户已取消生成", 0) end
    run.assistant.content = run.assistant.content .. delta
    self:_queue_delta(run, position, delta)
end

---@param message_id string
---@param record table
function AgentSession:_on_tool_update(message_id, record)
    if self.background_tools[record.id] and record.status ~= "running" then
        self.background_tools[record.id] = nil
        self:record("tool_end", { run = record.run_id, id = record.id, tool = record })
    end
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentToolUpdatedNtf", {
        session_id = self.id,
        message_id = message_id,
        tool = table.deep_copy(record),
        revision = self.revision
    })
end

---@param run agent.Run
---@param text string
function AgentSession:_run_request(run, text)
    local ok, result, err = xpcall(function()
        return self.agent:chat(text, function(delta, position) self:_on_delta(run, delta, position) end, run)
    end, debug.traceback)
    -- 终态先释放占用，广播后到达的新请求才能立即开始下一轮。
    local assistant = run.assistant
    if assistant.replies and #assistant.replies > 0 then
        local chunks = {}
        for _, reply in ipairs(assistant.replies) do chunks[#chunks + 1] = reply.text end
        assistant.content = table.concat(chunks)
    end
    if run.cancelled then
        assistant.status = enum.message_status.cancelled
    elseif not ok or not result then
        run:log_failure(run.stage, ok and err or result)
        assistant.status = enum.message_status.failed
        assistant.ret = error_code.call_fail
        assistant.error = { message = "对话请求失败，请稍后重试", retryable = true }
    else
        assistant.status = enum.message_status.completed
        if not assistant.replies or #assistant.replies == 0 then assistant.content = result end
    end
    self.updated_at = now_ms()
    local saved, save_error = pcall(self.record, self, "finish", {
        status = assistant.status,
        run = run.id,
        time = self.updated_at,
        content = assistant.content,
        error = assistant.error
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

function AgentSession:stop_other_device_runs()
    if self.run and self.run.source_device ~= self.execution_target.device_id then self.run:cancel() end
    local tools = self.agent and self.agent.tools
    if tools then tools.runtime:stop_other_device_runs() end
end

function AgentSession:close()
    if not self.agent then return end
    self.agent:close()
end

return AgentSession
