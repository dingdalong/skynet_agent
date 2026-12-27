local Agent = require("agent.agent")
local Compaction = require("agent.compaction")
local class = require("class")
local error_code = require("error_code")
local enum = require("enum")
local skynet = require("skynet")
local Run = require("agent.run")
local Provider = require("agent.model_provider")
local Tools = require("agent.tools")
local KernelRegistry = require("agent.kernel.registry")
local CliAuth = require("agent.cli_auth")
local Usage = require("agent.usage")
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
---@field compactions agent.CompactionBlock[]?
---@field steers agent.SteerMessage[]?
---@field attachments table[]?
---@field tasks table[]?

---@class agent.session.AgentSession
---@field new fun(self: agent.session.AgentSession, owner: agent.App, model_id: string, existing_id: string?, cloud_project: string?, reasoning_effort: string?): agent.session.AgentSession
---@field owner agent.App
---@field id string
---@field sequence integer
---@field title string
---@field pinned boolean
---@field title_locked boolean
---@field title_auto_generated boolean
---@field forked_from table?
---@field has_session_meta boolean
---@field _title_generating boolean
---@field _title_run agent.Run?
---@field plan table[]
---@field updated_at integer
---@field revision integer
---@field messages agent.session.Message[]
---@field agent agent?
---@field kernel_type "native"|"agy"|"codex"
---@field kernel table?
---@field kernel_state table?
---@field model_id string
---@field reasoning_effort string
---@field context_tokens integer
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
---@field project_loaded boolean 会话是否已完成过首轮项目规则加载
---@field saved_context llm.Message[]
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

local function session_title(text, attachments)
    local source = text
    if type(source) ~= "string" or not source:match("%S") then
        source = require("agent.files_http").summarize_attachments_text(text, attachments)
    end
    local normalized = source:gsub("%s+", " "):match("^%s*(.-)%s*$")
    local length = utf8.len(normalized)
    if length and length > config.session_title_length then
        return normalized:sub(1, utf8.offset(normalized, config.session_title_length + 1) - 1) .. "…"
    end
    return normalized ~= "" and normalized or "新的会话"
end

local function encode_message_size(msg)
    local protobuf = require("helper.protobuf")
    protobuf.attach()
    return #protobuf.encode("skynet.agent.v1.ChatMessage", msg)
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
            msg.tool_calls[i] = Tools.cap_tool_display(tool)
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
            tool.output = Tools.truncate_utf8(tool.output, 256)
            tool.truncated = true
            changed = true
        end
        if type(tool.arguments) == "string" and #tool.arguments > 256 then
            tool.arguments = Tools.truncate_utf8(tool.arguments, 256)
            tool.truncated = true
            changed = true
        end
        if changed then
            size = encode_message_size(msg)
            if size <= budget then return msg, size end
        end
    end

    -- 2b. 收缩较早协作任务卡片的摘要与错误信息。
    for _, task in ipairs(msg.tasks or {}) do
        local changed = false
        if type(task.summary) == "string" and #task.summary > 128 then
            task.summary = Tools.truncate_utf8(task.summary, 128)
            changed = true
        end
        if type(task.error) == "string" and #task.error > 128 then
            task.error = Tools.truncate_utf8(task.error, 128)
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
            block.text = Tools.truncate_utf8(block.text, 256)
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
            tool.arguments = Tools.truncate_utf8(tool.arguments, 64)
            tool.truncated = true
        end
        if type(tool.changed_files) == "table" and #tool.changed_files > 4 then
            tool.changed_files = { tool.changed_files[1], tool.changed_files[2], tool.changed_files[3], "…" }
            tool.truncated = true
        end
        if type(tool.permission_reason) == "string" and #tool.permission_reason > 128 then
            tool.permission_reason = Tools.truncate_utf8(tool.permission_reason, 128)
        end
        if type(tool.error) == "string" and #tool.error > 128 then
            tool.error = Tools.truncate_utf8(tool.error, 128)
        end
    end
    for _, block in ipairs(msg.reasoning or {}) do
        if type(block.text) == "string" and #block.text > 64 then
            block.text = Tools.truncate_utf8(block.text, 64)
        end
    end
    for _, steer in ipairs(msg.steers or {}) do
        if type(steer.text) == "string" and #steer.text > 256 then
            steer.text = Tools.truncate_utf8(steer.text, 256)
        end
    end
    for _, task in ipairs(msg.tasks or {}) do
        if type(task.summary) == "string" and #task.summary > 0 then
            task.summary = ""
        end
        if type(task.error) == "string" and #task.error > 64 then
            task.error = Tools.truncate_utf8(task.error, 64)
        end
        if type(task.title) == "string" and #task.title > 64 then
            task.title = Tools.truncate_utf8(task.title, 64)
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
    while base_size > budget - 512 and type(msg.steers) == "table" and #msg.steers > 1 do
        table.remove(msg.steers, 1)
        base_size = encode_message_size(msg)
    end
    while base_size > budget - 512 and type(msg.citations) == "table" and #msg.citations > 0 do
        table.remove(msg.citations)
        base_size = encode_message_size(msg)
    end
    while base_size > budget - 512 and type(msg.tasks) == "table" and #msg.tasks > 1 do
        table.remove(msg.tasks, 1)
        base_size = encode_message_size(msg)
    end
    local text_budget = math.max(0, budget - base_size - 64)
    if #raw_replies > 0 then
        local content_cap = math.floor(text_budget / 2)
        local replies_cap = text_budget - content_cap
        msg.content = Tools.truncate_utf8(raw_content, content_cap)
        local kept = {}
        local remaining = replies_cap
        for i = #raw_replies, 1, -1 do
            local reply = raw_replies[i]
            local overhead = 16
            if remaining <= overhead then break end
            local text = Tools.truncate_utf8(reply.text or "", remaining - overhead)
            table.insert(kept, 1, { position = reply.position, text = text })
            remaining = remaining - (#text + overhead)
        end
        msg.replies = kept
    else
        msg.content = Tools.truncate_utf8(raw_content, text_budget)
    end
    size = encode_message_size(msg)
    while size > budget and type(msg.replies) == "table" and #msg.replies > 0 do
        table.remove(msg.replies, 1)
        size = encode_message_size(msg)
    end
    if size > budget then
        local trim = size - budget + 16
        msg.content = Tools.truncate_utf8(msg.content, math.max(0, #msg.content - trim))
        size = encode_message_size(msg)
    end
    while size > budget and type(msg.tasks) == "table" and #msg.tasks > 0 do
        table.remove(msg.tasks, 1)
        size = encode_message_size(msg)
    end
    return msg, size
end

---@param owner agent.App
---@param model_id string
---@param existing_id string?
---@param cloud_project string?
---@param reasoning_effort string?
---@param kernel_type string?
---@param fast_mode boolean?
---@param opts { project_id?: string, scope?: "chat"|"workbench", workflow_role?: string, workflow_project_id?: string, workflow_task_id?: string }?
function AgentSession:ctor(owner, model_id, existing_id, cloud_project, reasoning_effort, kernel_type, fast_mode, opts)
    opts = type(opts) == "table" and opts or {}
    self.owner = owner
    self.id = existing_id or make_id("session")
    self.sequence = 0
    self.cloud_project = cloud_project
    self.project_id = type(opts.project_id) == "string" and opts.project_id ~= "" and opts.project_id or nil
    self.scope = opts.scope == "workbench" and "workbench" or "chat"
    self.workflow_role = type(opts.workflow_role) == "string" and opts.workflow_role ~= "" and opts.workflow_role or nil
    self.workflow_project_id = type(opts.workflow_project_id) == "string" and opts.workflow_project_id ~= ""
        and opts.workflow_project_id or nil
    self.workflow_task_id = type(opts.workflow_task_id) == "string" and opts.workflow_task_id ~= ""
        and opts.workflow_task_id or nil
    self.needs_workspace = false
    self.write_lock = require("skynet.queue")()
    self.recovery_notice = nil
    self.read_only = false
    self.unloaded = false
    self.project_loaded = false
    self.saved_context = {}
    self.storage_failed = false
    self.title = "新的会话"
    self.pinned = false
    self.title_locked = false
    self.title_auto_generated = false
    self.forked_from = nil
    self.has_session_meta = false
    self._title_generating = false
    self._title_run = nil
    self.plan = {}
    self.updated_at = now_ms()
    self.pending_delta = nil
    self.revision = 0
    self.messages = {}
    self.kernel_type = KernelRegistry.normalize(kernel_type)
    self.fast_mode = fast_mode == true
    self.kernel = nil
    self.kernel_state = nil
    self.external_session_id = nil
    self.model_id = model_id
    self.reasoning_effort = reasoning_effort or ""
    self.context_tokens = 0
    self.provider_revision = nil
    self.run = nil
    self.pending_runs = owner.pending_runs
    self.agent = nil
    if not existing_id then self:open_agent() end
end

---@return string
function AgentSession:effective_reasoning_effort()
    if self.kernel_type ~= KernelRegistry.DEFAULT then
        return self.reasoning_effort or ""
    end
    local provider = self.owner.model_provider
    if provider and Provider.contains(provider, self.model_id) then
        return Provider.resolve_reasoning_effort(provider, self.model_id, self.reasoning_effort)
    end
    return self.reasoning_effort or ""
end

---@return integer
function AgentSession:current_context_tokens()
    if self.run and type(self.run.context_tokens) == "number" then
        return math.max(0, math.floor(self.run.context_tokens))
    end
    if self.agent then
        local estimated = self.agent:estimate_context_tokens()
        self.context_tokens = estimated
        return estimated
    end
    if type(self.context_tokens) == "number" and self.context_tokens > 0 then
        return math.max(0, math.floor(self.context_tokens))
    end
    if type(self.saved_context) == "table" and #self.saved_context > 0 then
        local tools_specs = self.owner.tool_registry and self.owner.tool_registry.specs or nil
        local estimated = Compaction.estimate_context(self.saved_context, tools_specs)
        self.context_tokens = estimated
        return estimated
    end
    return 0
end

---@return integer, integer, integer
function AgentSession:context_metrics()
    local window = config.llm.default_context_window
    if self.kernel_type ~= KernelRegistry.DEFAULT then
        local ext_model = CliAuth.find_model(self.owner, self.kernel_type, self.model_id)
        if ext_model and type(ext_model.context_window) == "number" and ext_model.context_window > 0 then
            window = ext_model.context_window
        end
        return self:current_context_tokens(), Compaction.trigger_tokens(window), window
    end
    local provider = self.owner.model_provider
    if self.agent and self.agent.llm and self.agent.llm.config and self.agent.llm.config.context_window then
        window = self.agent.llm.config.context_window
    elseif provider and Provider.contains(provider, self.model_id) then
        window = Provider.resolve(provider, self.model_id, false).context_window
    end
    return self:current_context_tokens(), Compaction.trigger_tokens(window), window
end

function AgentSession:permission_model_id(model_id)
    local provider = self.owner.model_provider
    local id = provider and provider.permission_model_id
    if id and id ~= "" then return id end
    return model_id
end

function AgentSession:subagent_model_id(model_id)
    local provider = self.owner.model_provider
    local id = provider and provider.subagent_model_id
    if id and id ~= "" then return id end
    return model_id
end

function AgentSession:monitor_model_id(model_id)
    local provider = self.owner and self.owner.model_provider
    local id = provider and provider.monitor_model_id
    if id and id ~= "" and Provider.contains(provider, id) then return id end
    return model_id
end

---解析任务监控壳所使用的模型与思考深度；monitor_reasoning_effort 为空时显式传 false 关闭思考（绝不回落默认 medium）。
---@return llm.Config?
function AgentSession:resolve_monitor_llm()
    local provider = self.owner and self.owner.model_provider
    if not provider then return nil end
    local target_model_id = self:monitor_model_id(self.model_id)
    if not Provider.contains(provider, target_model_id) then return nil end
    local raw_effort = type(provider.monitor_reasoning_effort) == "string" and provider.monitor_reasoning_effort or ""
    local effort_arg = raw_effort ~= "" and raw_effort or false
    local cfg = Provider.resolve(provider, target_model_id, effort_arg)
    cfg.request_timeout_ticks = 1500
    cfg.stream_idle_timeout_ms = 0
    return cfg
end

---在当前会话的保留历史中查找指定 task_id 的最新有效记录（自动遵循回退与分叉截断）。
---@param task_id string
---@return table?
function AgentSession:find_task_state(task_id)
    if type(task_id) ~= "string" or task_id == "" then return nil end
    if self.run and self.run.scheduler and self.run.scheduler.tasks[task_id] then
        return self.run.scheduler:snapshot_task(self.run.scheduler.tasks[task_id])
    end
    for msg_index = #self.messages, 1, -1 do
        local msg = self.messages[msg_index]
        if type(msg) == "table" and type(msg.tasks) == "table" then
            for task_index = #msg.tasks, 1, -1 do
                local card = msg.tasks[task_index]
                if type(card) == "table" and card.id == task_id then
                    return card
                end
            end
        end
    end
    return nil
end

---优先按不可变 `project_id` 定位项目目录与记录，杜绝同名跨 scope 串目录。
---@return string, table
function AgentSession:_resolve_project()
    local Projects = require("agent.projects")
    if type(self.project_id) == "string" and self.project_id ~= "" then
        return Projects.by_id(self.owner, self.project_id)
    end
    return Projects.cloud(self.owner, self.cloud_project, self.project_id, self.scope)
end

function AgentSession:open_agent()
    local owner, model_id = self.owner, self.model_id
    local project_root, item = self:_resolve_project()
    self.project_id = item.id
    local project = require("agent.workspace").binding(config.tools.workspace_root, owner.identity.user_id, item)
    if self.kernel_type ~= KernelRegistry.DEFAULT then
        self.kernel = KernelRegistry.create(self.kernel_type, {
            app = owner,
            session = self,
            binding = project,
            model_id = model_id,
            reasoning_effort = self.reasoning_effort or "",
            fast_mode = self.fast_mode == true,
            external_session_id = self.external_session_id,
        })
        return
    end
    local effort = self:effective_reasoning_effort()
    self.reasoning_effort = effort
    local Skills = require("agent.skills")
    local project_skills = Skills.load_project(project_root)
    local effective_skills = Skills.merge(owner.skill_registry, owner.custom_skills, project_skills)
    local is_commander = (self.scope == "workbench" and self.workflow_role == "planner")
    local effective_registry = owner.tool_registry
    if effective_registry then
        if is_commander then
            if owner._commander_tool_registry_src ~= effective_registry then
                owner._commander_tool_registry_src = effective_registry
                owner._commander_tool_registry = Tools.subset(effective_registry, Tools.WORKFLOW_COMMANDER_TOOLS)
            end
            effective_registry = owner._commander_tool_registry
        else
            if owner._standard_tool_registry_src ~= effective_registry then
                owner._standard_tool_registry_src = effective_registry
                owner._standard_tool_registry = Tools.without(effective_registry, Tools.WORKFLOW_ONLY_TOOLS)
            end
            effective_registry = owner._standard_tool_registry
        end
    end
    self.agent = Agent:new(Provider.resolve(owner.model_provider, model_id, effort), owner.prompt_templates, {
        workspace = "/workspace",
        project = project,
        project_root = project_root,
        project_name = item and (item.display_name or item.cloud_project),
        tools = config.tools,
        tool_registry = effective_registry,
        skill_registry = effective_skills,
        project_instructions_max_bytes = config.project_instructions_max_bytes,
        permission_llm = Provider.resolve(owner.model_provider, self:permission_model_id(model_id), false),
        permission = config.permission,
        prompt_mode = is_commander and "workflow_commander" or nil,
        owner = self,
        session_id = self.id,
    })
    self.provider_revision = owner.model_provider.revision
    -- 仅当历史中已落盘过完整响应时才跳过根目录 AGENTS.md，避免首轮 ask 崩溃恢复后永久漏读项目规则。
    if self.project_loaded then
        self.agent.project_loaded = true
    end
    local MediaImage = require("agent.media_image")
    for _, context_item in ipairs(self.saved_context) do
        self.agent.messages[#self.agent.messages + 1] = MediaImage.hydrate_context_item(project_root, context_item)
    end
    self.kernel = KernelRegistry.create(self.kernel_type, {
        agent = self.agent,
        tool_registry = effective_registry,
    })
end

function AgentSession:record(kind, data, doc_opts)
    if type(data.tool) == "table" then
        data.tool = table.copy(data.tool)
    end
    return self.write_lock(require("agent.persistence").append, self, kind, data, doc_opts)
end

---@param text any
---@param allow_empty boolean?
---@return boolean
function AgentSession.valid_text(text, allow_empty)
    if type(text) ~= "string" then return false end
    if text:find("%z") then return false end
    if text == "" then return allow_empty == true end
    return #text <= config.max_message_length and utf8.len(text) ~= nil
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

---@param run agent.Run
---@param position integer?
---@param delta string
---@param block llm.ReasoningBlock?
function AgentSession:_queue_delta(run, position, delta, block)
    if #delta > DELTA_SLICE_MAX then
        local rest = delta
        while #rest > DELTA_SLICE_MAX do
            local head
            head, rest = Tools.utf8_prefix(rest, DELTA_SLICE_MAX)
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
    local notice = self.recovery_notice or self.followup_notice
    if not notice and not self.unloaded then
        if self.kernel_type == KernelRegistry.DEFAULT then
            if not Provider.contains(self.owner.model_provider, self.model_id) then
                notice = "原模型不可用，请重新选择"
            end
        else
            local ext_view = CliAuth.view_kernel(self.owner, self.kernel_type)
            if ext_view.status == "locked_unconfirmed" then
                notice = ext_view.message
            elseif not ext_view.authorized then
                notice = "外部内核尚未授权或已过期，请在设置中重新授权"
            elseif type(ext_view.models) == "table" and #ext_view.models > 0
                and not CliAuth.find_model(self.owner, self.kernel_type, self.model_id) then
                notice = "原模型不可用，请重新选择"
            end
        end
    end
    if not notice and self.needs_workspace then notice = "原项目目录不可用，请恢复原目录或新建会话" end
    local context_tokens, context_compaction_tokens, context_window = self:context_metrics()
    local active_tasks = nil
    if self.run and self.run.scheduler then
        local list = {}
        for _, tid in ipairs(self.run.scheduler.task_order or {}) do
            local task = self.run.scheduler.tasks[tid]
            if task and task.status == enum.task_status.running then
                list[#list + 1] = self.run.scheduler:snapshot_task(task)
            end
        end
        if #list > 0 then active_tasks = list end
    end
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
            pending_question = self.run and self.run.pending_question
                and table.deep_copy(self.run.pending_question) or nil,
            pending_steers = self.run and #self.run.pending_steers > 0
                and table.deep_copy(self.run.pending_steers) or nil,
            plan = type(self.plan) == "table" and #self.plan > 0
                and table.deep_copy(self.plan) or nil,
            status_notice = self.run and self.run.status_notice or "",
            pinned = self.pinned == true,
            title_locked = self.title_locked == true,
            forked_from = self.forked_from and table.deep_copy(self.forked_from) or nil,
            active_tasks = active_tasks,
            waiting_summary = self.run and self.run.waiting_summary or "",
            scope = self.scope or "chat",
            workflow_role = self.workflow_role or "",
            workflow_project_id = self.workflow_project_id or "",
            workflow_task_id = self.workflow_task_id or "",
        },
        recovery_notice = notice,
        read_only = self.read_only or self.storage_failed,
        cloud_project = self.cloud_project,
        project_id = self.project_id or "",
        kernel_type = self.kernel_type or KernelRegistry.DEFAULT,
        kernel_capabilities = KernelRegistry.capabilities(self.kernel_type),
        model_id = self.model_id,
        permission_model_id = self.kernel_type == KernelRegistry.DEFAULT and self:permission_model_id(self.model_id) or
            "",
        subagent_model_id = self.kernel_type == KernelRegistry.DEFAULT and self:subagent_model_id(self.model_id) or "",
        reasoning_effort = self:effective_reasoning_effort(),
        fast_mode = self.fast_mode == true,
        context_tokens = context_tokens,
        context_compaction_tokens = context_compaction_tokens,
        context_window = context_window,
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

local MAX_MANUAL_TITLE_CHARS = 64
local MAX_MANUAL_TITLE_BYTES = 255
local TITLE_SUMMARY_INPUT_BYTES = 1000
local TITLE_SUMMARY_TIMEOUT_TICKS = 1000

---清洗 LLM 返回的自动标题：单行纯文本、去引号与前缀、限定 2–config.session_title_length 字符。
---@param raw any
---@return string?
function AgentSession.sanitize_generated_title(raw)
    if type(raw) ~= "string" then return nil end
    local line
    for candidate in raw:gmatch("[^\r\n]+") do
        local trimmed = candidate:match("^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then
            line = trimmed
            break
        end
    end
    if not line then return nil end
    -- 去除常见前缀、Markdown 包裹与成对引号/书名号（使用按字节前缀精确匹配，避免 Lua 字符集误拆多字节 UTF-8）。
    line = line:gsub("^#+%s*", "")
    local prefixes = { "标题：", "标题:", "標題：", "標題:", "Title:", "title:", "TITLE:" }
    local stripped = true
    while stripped do
        stripped = false
        line = line:match("^%s*(.-)%s*$") or ""
        for _, prefix in ipairs(prefixes) do
            if line:sub(1, #prefix) == prefix then
                line = line:sub(#prefix + 1)
                stripped = true
                break
            end
        end
    end
    local pairs_to_strip = {
        { '"', '"' }, { "'", "'" }, { "“", "”" }, { "‘", "’" },
        { "「", "」" }, { "『", "』" }, { "《", "》" }, { "【", "】" },
    }
    for _ = 1, 3 do
        line = (line:match("^%s*(.-)%s*$") or ""):gsub("^[*`_]+", ""):gsub("[*`_]+$", "")
        for _, pair in ipairs(pairs_to_strip) do
            local left, right = pair[1], pair[2]
            if #line >= #left + #right
                and line:sub(1, #left) == left
                and line:sub(- #right) == right then
                line = line:sub(#left + 1, #line - #right)
            end
        end
    end
    line = (line:gsub("%c", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or "")
    local char_len = utf8.len(line)
    if not char_len or char_len < 2 then
        return nil
    end
    local max_chars = math.max(config.session_title_length or 24, 2)
    if char_len > max_chars then
        local cut = utf8.offset(line, max_chars + 1)
        line = cut and line:sub(1, cut - 1) or line
        line = line:match("^%s*(.-)%s*$") or line
        char_len = utf8.len(line)
        if not char_len or char_len < 2 then return nil end
    end
    return line
end

---更新会话标题（重命名同时锁定自动标题）或置顶状态，直接落库 sessions 集合。
---@param args table
---@return table
function AgentSession:update_meta(args)
    if self.storage_failed then return failure(error_code.fail, "会话元数据状态异常，请先重新同步") end
    local fields, new_title, new_pinned
    if args.title ~= nil then
        if type(args.title) ~= "string" then
            return failure(error_code.invalid_param, "会话标题无效")
        end
        local trimmed = args.title:match("^%s*(.-)%s*$") or ""
        local char_len = utf8.len(trimmed)
        if trimmed == "" or not char_len or trimmed:find("%c")
            or #trimmed > MAX_MANUAL_TITLE_BYTES or char_len > MAX_MANUAL_TITLE_CHARS then
            return failure(error_code.invalid_param, "会话标题不能为空、不含控制字符且不超过 64 字")
        end
        new_title = trimmed
        fields = { title = trimmed, title_locked = true }
    elseif type(args.pinned) == "boolean" then
        new_pinned = args.pinned
        fields = { pinned = args.pinned }
    else
        return failure(error_code.invalid_param, "缺少有效的会话变更内容")
    end
    local ok_saved = self.write_lock(function()
        return require("agent.persistence").update_session_meta(self, fields, { upsert = false })
    end)
    if not ok_saved then
        return failure(error_code.call_fail, "保存会话设置未确认，请重试", true)
    end
    if new_title ~= nil then
        self.title = new_title
        self.title_locked = true
    elseif new_pinned ~= nil then
        self.pinned = new_pinned
    end
    self.has_session_meta = true
    self:_publish()
    return {
        ret = error_code.succ,
        chat_session = self.unloaded and self:snapshot(0, 0) or self:snapshot(),
    }
end

---首轮完成后异步调用无状态轻量 LLM 总结会话标题（不重试、超时 10s、不覆盖手动锁定标题）。
---@param user_text string
---@param assistant_text string
function AgentSession:_maybe_generate_title(user_text, assistant_text)
    if self.title_locked or self.title_auto_generated or self._title_generating then return end
    if self.read_only or self.storage_failed or self.owner.closed then return end
    local templates = self.owner.prompt_templates
    if type(templates) ~= "table" or type(templates.title_summary) ~= "string" then return end
    local provider = self.owner.model_provider
    if not provider then return end
    local target_model_id = Provider.contains(provider, self.model_id) and self.model_id or provider.default_model_id
    if not Provider.contains(provider, target_model_id) then return end

    self._title_generating = true
    local u_text = Tools.truncate_utf8(type(user_text) == "string" and user_text or "", TITLE_SUMMARY_INPUT_BYTES)
    local a_text = Tools.truncate_utf8(type(assistant_text) == "string" and assistant_text or "",
        TITLE_SUMMARY_INPUT_BYTES)
    skynet.fork(function()
        local title_run = Run:new()
        ---@cast title_run agent.Run
        title_run.id = make_id("title")
        title_run.session_id = self.id
        title_run.identity = self.owner.identity
        self._title_run = title_run
        local ok, err = pcall(function()
            if self.owner.closed or self.owner.sessions[self.id] ~= self or self.title_locked then return end
            local latest_provider = self.owner.model_provider or provider
            local model_id = Provider.contains(latest_provider, target_model_id)
                and target_model_id or latest_provider.default_model_id
            if not Provider.contains(latest_provider, model_id) then return end
            local llm_cfg = Provider.resolve(latest_provider, model_id, false)
            llm_cfg.request_timeout_ticks = TITLE_SUMMARY_TIMEOUT_TICKS
            local Prompts = require("agent.prompts")
            local LlmBase = require("agent.llm.base")
            local messages = Prompts.title_summary_messages(templates, u_text, a_text)
            local raw = LlmBase:new(llm_cfg, "title"):stream(
                messages,
                { on_text = function() end, no_retry = true },
                title_run,
                nil
            )
            if not raw or title_run.cancelled or self.owner.closed then return end
            local generated = AgentSession.sanitize_generated_title(raw)
            if not generated then return end
            self.write_lock(function()
                if self.owner.closed or self.owner.sessions[self.id] ~= self
                    or self.title_locked or self.title_auto_generated
                    or self.read_only or self.storage_failed then
                    return
                end
                local updated = require("agent.persistence").update_session_meta(
                    self,
                    { title = generated, title_auto_generated = true },
                    { upsert = false }
                )
                if updated then
                    self.title = generated
                    self.title_auto_generated = true
                    self.has_session_meta = true
                    self:_publish()
                end
            end)
        end)
        if self._title_run == title_run then self._title_run = nil end
        self._title_generating = false
        if not ok then
            log.info("agent.session", "title_summary", "session=%s skipped reason=%s", self.id, tostring(err))
        end
    end)
end

---@param model_id string?
---@param reasoning_effort string?
---@param fast_mode boolean?
---@return table
function AgentSession:set_model(model_id, reasoning_effort, fast_mode)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "会话仅可阅读") end
    if self.kernel_type ~= KernelRegistry.DEFAULT then
        local ext_view = CliAuth.view_kernel(self.owner, self.kernel_type)
        if ext_view.status == "locked_unconfirmed" then
            return failure(error_code.fail, ext_view.message)
        end
        if not ext_view.authorized then
            return failure(error_code.fail, "请先在设置中完成该外部内核授权")
        end
        local target_model_id = (type(model_id) == "string" and model_id ~= "") and model_id or self.model_id
        local ext_model = nil
        if type(ext_view.models) == "table" and #ext_view.models > 0 then
            ext_model = CliAuth.find_model(self.owner, self.kernel_type, target_model_id)
            if not ext_model then
                return failure(error_code.invalid_param, "模型不在可选清单中")
            end
        end
        local requested_effort = type(reasoning_effort) == "string" and reasoning_effort or ""
        if requested_effort ~= "" then
            if not CliAuth.is_valid_external_effort(requested_effort) then
                return failure(error_code.invalid_param, "无效的思考深度")
            end
            if ext_model and type(ext_model.reasoning_efforts) == "table" and #ext_model.reasoning_efforts > 0 then
                local supported = false
                for _, eff in ipairs(ext_model.reasoning_efforts) do
                    if eff == requested_effort then
                        supported = true; break
                    end
                end
                if not supported and target_model_id == self.model_id then
                    return failure(error_code.invalid_param, "当前模型不支持该思考深度")
                end
            end
        end
        local target_effort
        if ext_model then
            target_effort = CliAuth.resolve_external_effort(
                ext_model,
                requested_effort ~= "" and requested_effort or (self.reasoning_effort or "")
            )
        else
            target_effort = requested_effort ~= "" and requested_effort or (self.reasoning_effort or "")
        end
        local requested_fast = fast_mode == true
        if requested_fast and ext_model and ext_model.fast_mode_supported ~= true then
            return failure(error_code.invalid_param, "当前模型不支持快速模式")
        end
        local target_fast_mode = requested_fast and (not ext_model or ext_model.fast_mode_supported == true)
        local model_changed = target_model_id ~= self.model_id
        self:record("model", {
            model_id = target_model_id,
            reasoning_effort = target_effort,
            fast_mode = target_fast_mode,
        })
        if self.kernel and type(self.kernel.set_model) == "function" then
            self.kernel:set_model(target_model_id, target_effort, target_fast_mode)
        end
        self.model_id = target_model_id
        self.reasoning_effort = target_effort
        self.fast_mode = target_fast_mode
        if model_changed then
            self.context_tokens = 0
        end
        self:_publish()
        return { ret = error_code.succ, chat_session = self:snapshot() }
    end
    local provider = self.owner.model_provider
    local target_model_id = (type(model_id) == "string" and model_id ~= "") and model_id or self.model_id
    if not Provider.contains(provider, target_model_id) then
        return failure(error_code.invalid_param, "模型不在可选清单中")
    end
    local requested_effort = type(reasoning_effort) == "string" and reasoning_effort or ""
    if requested_effort ~= "" and not Provider.is_valid_reasoning_effort(requested_effort) then
        return failure(error_code.invalid_param, "无效的思考深度")
    end
    if requested_effort ~= "" and target_model_id == self.model_id
        and not Provider.supports_reasoning_effort(provider, target_model_id, requested_effort) then
        return failure(error_code.invalid_param, "当前模型不支持该思考深度")
    end
    local target_effort = Provider.resolve_reasoning_effort(
        provider,
        target_model_id,
        requested_effort ~= "" and requested_effort or self.reasoning_effort
    )
    local model_changed = target_model_id ~= self.model_id
    self:record("model", { model_id = target_model_id, reasoning_effort = target_effort })
    if self.agent and (not self.run or self.provider_revision == provider.revision) then
        self.agent:set_llm(
            Provider.resolve(provider, target_model_id, target_effort),
            Provider.resolve(provider, self:permission_model_id(target_model_id), false)
        )
        self.provider_revision = provider.revision
    end
    self.model_id = target_model_id
    self.reasoning_effort = target_effort
    if model_changed then
        self.context_tokens = 0
    end
    self:_publish()
    return { ret = error_code.succ, chat_session = self:snapshot() }
end

function AgentSession:_on_reasoning(run, block, delta)
    self:_queue_delta(run, block.position, delta, block)
end

---@param run agent.Run
---@param before_tokens integer
---@return agent.CompactionBlock
function AgentSession:begin_compaction(run, before_tokens)
    local block = {
        position = run:next_position(),
        status = "running",
        before_tokens = math.max(0, math.floor(before_tokens or 0)),
        after_tokens = 0,
    }
    run.assistant.compactions = run.assistant.compactions or {}
    run.assistant.compactions[#run.assistant.compactions + 1] = block
    self:_publish()
    return block
end

---@param run agent.Run
---@param block agent.CompactionBlock
---@param status "completed"|"failed"
---@param after_tokens integer
---@param saved_context llm.Message[]?
function AgentSession:finish_compaction(run, block, status, after_tokens, saved_context)
    local normalized_after = math.max(0, math.floor(after_tokens or 0))
    self:record("compaction", {
        run = run.id,
        position = block.position,
        status = status,
        before_tokens = block.before_tokens,
        after_tokens = normalized_after,
        context = status == "completed" and saved_context or nil,
    })
    block.status = status
    block.after_tokens = normalized_after
    if status == "completed" then
        run.context_tokens = normalized_after
        self.context_tokens = normalized_after
    end
    self:_publish()
end

---@param plan table[]?
---@return boolean
local function is_plan_finished(plan)
    if type(plan) ~= "table" or #plan == 0 then return false end
    for _, step in ipairs(plan) do
        if step.status ~= "done" and step.status ~= "skipped" then
            return false
        end
    end
    return true
end

---@param run agent.Run
---@param steps table[]
function AgentSession:set_plan(run, steps)
    if self.read_only or self.storage_failed then return end
    local copy = table.deep_copy(steps)
    self:record("plan", {
        run = run and run.id or "",
        steps = copy,
    })
    self.plan = copy
    self:_publish()
end

---@param run agent.Run
---@param steer agent.SteerMessage
function AgentSession:commit_steer(run, steer)
    self:record("steer", {
        run = run.id,
        id = steer.id,
        text = steer.text,
        time = steer.created_at,
        position = steer.position,
    })
    run.assistant.steers = run.assistant.steers or {}
    run.assistant.steers[#run.assistant.steers + 1] = {
        id = steer.id,
        text = steer.text,
        created_at = steer.created_at,
        position = steer.position,
    }
    self.updated_at = steer.created_at
    self:_publish()
end

---@param run agent.Run
---@param event agent.TaskInboxEvent
function AgentSession:commit_task_notification(run, event)
    self:record("task_notification", {
        run = run.id,
        event_id = event.event_id,
        task_id = event.task_id,
        kind = event.kind,
        status = event.status,
        turn = event.turn,
        title = event.title,
        output_path = event.output_path,
        non_terminal = event.non_terminal == true or nil,
        content = event.content,
        time = event.time or now_ms(),
    })
    self.updated_at = event.time or now_ms()
end

---@param run agent.Run
---@param note string
---@param interrupted_tasks table[]
function AgentSession:commit_task_interruption(run, note, interrupted_tasks)
    local task_ids = {}
    for _, task in ipairs(interrupted_tasks or {}) do
        if type(task.id) == "string" and task.id ~= "" then
            task_ids[#task_ids + 1] = task.id
        end
    end
    local now = now_ms()
    self:record("task_interruption", {
        run = run.id,
        task_ids = task_ids,
        content = note,
        time = now,
    })
    self.updated_at = now
end

---@param run agent.Run
---@param task_record table
function AgentSession:on_task_update(run, task_record)
    if self.run ~= run or type(task_record) ~= "table" then return end
    run.assistant.tasks = run.assistant.tasks or {}
    local copy = table.deep_copy(task_record)
    copy.run_id = run.id
    local copy_turn = math.tointeger(copy.turn_count) or 1
    local replaced = false
    for index, existing in ipairs(run.assistant.tasks) do
        if existing.id == copy.id and (math.tointeger(existing.turn_count) or 1) == copy_turn then
            run.assistant.tasks[index] = copy
            replaced = true
            break
        end
    end
    if not replaced then
        run.assistant.tasks[#run.assistant.tasks + 1] = copy
    end
    pcall(self.record, self, "task_event", {
        run = run.id,
        task = copy,
        time = now_ms(),
    })
    if self.run ~= run then return end
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentTaskUpdatedNtf", {
        session_id = self.id,
        message_id = run.message_id,
        task = table.deep_copy(copy),
        revision = self.revision,
        waiting_summary = run.waiting_summary or "",
    })
end

---@param run agent.Run
---@param summary string?
function AgentSession:set_waiting_summary(run, summary)
    if self.run ~= run then return end
    local normalized = type(summary) == "string" and summary or ""
    if run.cancelled and normalized ~= "" then return end
    if (run.waiting_summary or "") == normalized then return end
    run.waiting_summary = normalized
    self:_publish()
end

---准备新一轮提问（校验模型、项目工作区、文本与附件，并打开真实 Agent；纯内存/只读检查，不写数据库）。
---@param args table
---@return { text: string, attachments: table[]? }? prepared
---@return table? err_response
function AgentSession:_prepare_turn(args)
    local is_external = self.kernel_type ~= KernelRegistry.DEFAULT
    local provider = self.owner.model_provider
    local ext_model = nil
    if is_external then
        local ext_view = CliAuth.view_kernel(self.owner, self.kernel_type)
        if ext_view.status == "locked_unconfirmed" then
            return nil, failure(error_code.fail, ext_view.message)
        end
        if not ext_view.authorized then
            return nil, failure(error_code.fail, "请先在设置中完成该外部内核授权")
        end
        if type(ext_view.models) == "table" and #ext_view.models > 0 then
            ext_model = CliAuth.find_model(self.owner, self.kernel_type, self.model_id)
            if not ext_model then
                return nil, failure(error_code.invalid_param, "原模型不可用，请重新选择")
            end
        end
    else
        if not provider then return nil, failure(error_code.fail, "Agent 管理员尚未配置模型服务") end
        if not Provider.contains(provider, self.model_id) then
            return nil, failure(error_code.invalid_param, "原模型不可用，请重新选择")
        end
    end
    local text = args.text or ""
    local attachment_paths = type(args.attachment_paths) == "table" and args.attachment_paths or {}
    local has_attachments = #attachment_paths > 0
    if not self.valid_text(text, has_attachments) then
        return nil, failure(error_code.invalid_param, "消息格式无效或内容过长")
    end
    if not is_external and self.agent and self.provider_revision ~= provider.revision then
        local effort = self:effective_reasoning_effort()
        self.reasoning_effort = effort
        self.agent:set_llm(
            Provider.resolve(provider, self.model_id, effort),
            Provider.resolve(provider, self:permission_model_id(self.model_id), false)
        )
        self.provider_revision = provider.revision
    end
    if self.sequence > 0 and (self.project_id or self.cloud_project) then
        self.needs_workspace = not pcall(self._resolve_project, self)
    end
    local needs_open = is_external and (not self.kernel) or (not is_external and not self.agent)
    if self.needs_workspace or (needs_open and not pcall(self.open_agent, self)) then
        return nil, failure(error_code.fail, "请检查模型、恢复原项目目录或新建会话")
    end
    local attachments = nil
    if has_attachments then
        local ok_proj, project_root = pcall(self._resolve_project, self)
        if not ok_proj then
            return nil, failure(error_code.fail, "原项目目录不可用，请恢复原目录或新建会话")
        end
        local inspected, count_or_err = require("agent.files_http").inspect_chat_attachments(project_root,
            attachment_paths)
        if not inspected then
            return nil, failure(error_code.invalid_param, tostring(count_or_err or "附件校验失败"))
        end
        if count_or_err > 0 then
            if is_external then
                if ext_model and ext_model.image_input == false then
                    return nil, failure(error_code.invalid_param, "当前所选模型不支持图片输入，请切换支持识图的模型或移除图片附件")
                end
            else
                local resolved = Provider.resolve(provider, self.model_id)
                if resolved.image_input ~= true then
                    return nil, failure(error_code.invalid_param, "当前所选模型不支持图片输入，请切换支持识图的模型或移除图片附件")
                end
            end
        end
        attachments = inspected
    end
    if self.owner and self.owner.closed then
        return nil, failure(error_code.server_busy, "应用服务已下线", true)
    end
    return { text = text, attachments = attachments }, nil
end

---持久化单条 ask 事件并启动一次生成任务（普通发送与追加式重发共用）。
---@param prepared { text: string, attachments: table[]? }
---@param opts { rewind_to?: integer, on_committed?: fun() }?
---@return table? response
---@return boolean committed
function AgentSession:_persist_and_start_turn(prepared, opts)
    local text = prepared.text
    local attachments = prepared.attachments
    local is_first_effective_turn = (#self.messages == 0)
    local run = Run:new()
    ---@cast run agent.Run
    run.id = make_id("run")
    run.owner = self
    run.session_id = self.id
    run.identity = self.owner and self.owner.identity or nil
    local user_msg = {
        id = make_id("message"),
        role = 1,
        content = text,
        created_at = now_ms(),
        status = enum.message_status.completed,
        attachments = attachments and table.deep_copy(attachments) or nil,
    }
    self.messages[#self.messages + 1] = user_msg
    run.user_message = user_msg
    run.assistant = {
        id = make_id("message"),
        role = 2,
        created_at = now_ms(),
        reasoning = {},
        tool_calls = {},
        replies = {},
        compactions = {},
        steers = {},
        tasks = {},
    }
    self.messages[#self.messages + 1] = run.assistant
    run.message_id = run.assistant.id
    run.assistant.content = ""
    run.assistant.status = enum.message_status.streaming
    run.assistant.run_id = run.id
    run.assistant.error = nil
    run.assistant.ret = nil
    if is_first_effective_turn and not self.title_locked then
        self.title = session_title(text, attachments)
        self.title_auto_generated = false
    end
    if is_plan_finished(self.plan) then
        self.plan = {}
    end
    self.updated_at = now_ms()
    self.run = run
    self.pending_runs[run] = true
    local doc_opts = (type(opts) == "table" and opts.rewind_to ~= nil)
        and { rewind_to = opts.rewind_to } or nil
    local saved, save_error = pcall(self.record, self, "ask", {
        run = run.id,
        message = run.message_id,
        text = text,
        user_message = self.messages[#self.messages - 1].id,
        time = self.updated_at,
        kernel_type = self.kernel_type,
        model_id = self.model_id,
        reasoning_effort = self:effective_reasoning_effort(),
        fast_mode = self.fast_mode == true,
        cloud_project = self.cloud_project,
        project_id = self.project_id,
        scope = self.scope or "chat",
        attachments = attachments,
    }, doc_opts)
    if not saved then
        run:log_failure("save_question", save_error)
        self.run = nil
        self.pending_runs[run] = nil
        return failure(error_code.call_fail, "提问未确认，请重新同步会话", true), false
    end
    if type(opts) == "table" and type(opts.on_committed) == "function" then
        opts.on_committed()
    end
    if self.agent then
        run.context_tokens = self.agent:estimate_context_tokens(nil, text)
    end
    self:_publish()
    local response = { ret = error_code.succ, chat_session = self:snapshot() }
    skynet.fork(function() self:_run_request(run, text, attachments) end)
    return response, true
end

---@param args table
---@return table
function AgentSession:send_message(args)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if self.run then
        if self.run.cancelled then
            return failure(error_code.server_busy, "正在停止当前任务，请稍候", true)
        end
        if self.run.finalizing then
            return failure(error_code.server_busy, "当前任务正在收尾，请稍候重新发送", true)
        end
        if self.run.pending_question then
            return failure(error_code.server_busy, "请先回答上方问题，或停止当前任务", false)
        end
        if type(args.attachment_paths) == "table" and #args.attachment_paths > 0 then
            return failure(error_code.invalid_param, "运行中插话暂不支持携带图片或文件，请发送纯文本或等待当前任务完成后再发")
        end
        local text = args.text
        if not self.valid_text(text) then
            return failure(error_code.invalid_param, "消息格式无效或内容过长")
        end
        local steer_entry = {
            id = make_id("steer"),
            text = text,
            created_at = now_ms(),
            position = 0,
        }
        -- Codex 原生中途插话需收到 `turn/steer` RPC 明确确认后才提交历史：
        -- • accepted -> 提交插话历史并返回成功；
        -- • not_ready / rejected -> 复用 pending_steers 排队续发（若原轮已收尾/结束则不入失效队列）；
        -- • unconfirmed（响应丢失/超时）-> 绝不提交历史，也绝不自动重发可能已生效的指令。
        if self.kernel_type ~= KernelRegistry.DEFAULT and self.kernel
            and self.kernel:capabilities().supports_steer then
            local target_run = self.run
            local ok_steer, steer_err, steer_state = self.kernel:steer(target_run, text)
            if ok_steer then
                if self.run == target_run then
                    steer_entry.position = target_run:next_position()
                    local ok_commit, commit_err = pcall(self.commit_steer, self, target_run, steer_entry)
                    if not ok_commit then
                        log.failure("agent.session", "commit_external_steer session=" .. self.id, commit_err)
                    end
                end
                return { ret = error_code.succ, chat_session = self:snapshot() }
            end
            if steer_state ~= "not_ready" and steer_state ~= "rejected" then
                return failure(
                    error_code.call_fail,
                    steer_err or "插话请求已发出但未收到模型确认，为避免重复执行未自动重发，请等待本轮结束后核对",
                    false
                )
            end
            if self.run ~= target_run or target_run.cancelled or target_run.finalizing then
                if not self.run then
                    local prepared, prep_err = self:_prepare_turn(args)
                    if not prepared then return prep_err end
                    return self:_persist_and_start_turn(prepared)
                end
                return failure(error_code.server_busy, "当前任务正在收尾，请稍候重新发送", true)
            end
        end
        local max_merged = self.kernel_type ~= KernelRegistry.DEFAULT and config.max_message_length or nil
        local ok, err, invalid_param = self.run:enqueue_steer(steer_entry, max_merged)
        if not ok then
            return failure(
                invalid_param and error_code.invalid_param or error_code.server_busy,
                err or "排队插话已达上限，请等待当前步骤完成",
                not invalid_param
            )
        end
        self:_publish()
        return { ret = error_code.succ, chat_session = self:snapshot() }
    end
    self.followup_notice = nil
    local prepared, prep_err = self:_prepare_turn(args)
    if not prepared then return prep_err end
    local response = self:_persist_and_start_turn(prepared)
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
    local display = Tools.cap_tool_display(record)
    self:_flush_delta()
    self.revision = self.revision + 1
    self.owner:publish("AgentToolUpdatedNtf", {
        session_id = self.id,
        message_id = message_id,
        tool = display,
        revision = self.revision,
        context_tokens = self:current_context_tokens(),
    })
end

---在每轮首个可能修改项目文件的工具执行前自动在主进程拍摄影子检查点，关联到当前用户消息。
---仅当检查点引用与 checkpoint 历史事件均已确认落盘时返回 true；否则返回脱敏错误提示阻止本次写入。
---@param run agent.Run
---@return boolean ok, string? error_message, boolean? storage_failed
function AgentSession:ensure_turn_checkpoint(run)
    if self.run ~= run or run.cancelled then
        return false, "任务已停止", false
    end
    if self.read_only or self.storage_failed then
        return false, "数据库写入未确认，请重新同步", self.storage_failed == true
    end
    if not self.cloud_project then
        return false, "当前会话未关联项目目录，无法建立代码保护快照；请先打开项目后重试", false
    end
    local user_msg = run.user_message
    if not user_msg then
        return false, "当前轮次缺少关联提问记录，无法建立代码保护快照；请重新发送消息", false
    end
    if type(user_msg.checkpoint_id) == "string" and user_msg.checkpoint_id ~= "" then
        return true, nil, false
    end

    local ok_proj, project_root, item = pcall(self._resolve_project, self)
    if not ok_proj or not item or not item.storage_key then
        log.failure(
            "agent.git_checkpoint",
            "resolve_project session=" .. tostring(self.id) .. " project=" .. tostring(self.project_id or ""),
            Run.reason(project_root)
        )
        return false, "原项目目录不可用，无法建立代码保护快照；请检查项目是否存在后重试", false
    end

    local Workspace = require("agent.workspace")
    local GitCheckpoint = require("agent.git_checkpoint")
    local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, self.owner.identity.user_id, item
        .storage_key)
    local ok_cp, cp = pcall(GitCheckpoint.create, project_root, repo_dir)
    if not ok_cp or type(cp) ~= "table" or not cp.checkpoint_id then
        if not ok_cp and Run.is_error(cp)
            and (cp.code == "checkpoint_timeout"
                or cp.code == "checkpoint_list_too_large"
                or cp.code == "checkpoint_no_space") then
            log.failure(
                "agent.git_checkpoint",
                "create_" ..
                tostring(cp.code) .. " session=" .. tostring(self.id) .. " project=" .. tostring(item.id or ""),
                cp.code
            )
            return false, cp.message, false
        end
        local raw_text = type(cp) == "string" and cp:lower() or ""
        if raw_text:find("no space left on device", 1, true)
            or raw_text:find("disk quota exceeded", 1, true) then
            log.failure(
                "agent.git_checkpoint",
                "create_no_space session=" .. tostring(self.id) .. " project=" .. tostring(item.id or ""),
                Run.reason(cp)
            )
            return false, "项目存储空间不足，无法建立代码保护快照，已阻止修改文件；请先在文件面板清理大文件或无用目录后重试", false
        end
        log.failure(
            "agent.git_checkpoint",
            "create session=" .. tostring(self.id) .. " project=" .. tostring(item.id or ""),
            Run.reason(cp)
        )
        return false, "建立代码保护快照失败，已阻止修改文件；请稍后重试", false
    end

    if run.cancelled then
        return false, "任务已停止", false
    end

    local saved, save_err = pcall(self.record, self, "checkpoint", {
        run = run.id,
        user_message = user_msg.id,
        checkpoint_id = cp.checkpoint_id,
        time = now_ms(),
    })
    if not saved then
        log.failure(
            "agent.git_checkpoint",
            "record session=" .. tostring(self.id) .. " cp=" .. tostring(cp.checkpoint_id),
            Run.reason(save_err)
        )
        return false, "数据库写入未确认，请重新同步", self.storage_failed == true
    end

    -- 数据库确认写入后必须同步回填内存，避免取消竞态导致内存与库记录不一致。
    user_msg.checkpoint_id = cp.checkpoint_id
    self:_publish()
    if run.cancelled then
        return false, "任务已停止", false
    end
    return true, nil, false
end

---将当前会话所属项目工作区一键回滚到指定检查点（自动先拍回滚前备份快照并向模型上下文追加环境事实提醒）。
---@param checkpoint_id string
---@param expected_tree_id string?
---@param rollback_opts table?
---@return table
function AgentSession:rollback_workspace(checkpoint_id, expected_tree_id, rollback_opts)
    if self.read_only or self.storage_failed then
        return failure(error_code.fail, "历史不完整，请另开会话")
    end
    if self.needs_workspace or not self.cloud_project then
        return failure(error_code.fail, "原项目目录不可用，请先恢复项目目录")
    end
    local GitCheckpoint = require("agent.git_checkpoint")
    if not GitCheckpoint.valid_id(checkpoint_id) then
        return failure(error_code.invalid_param, "无效的检查点标识")
    end
    local require_expected = type(rollback_opts) == "table" and rollback_opts.require_expected_tree == true
    if require_expected or (expected_tree_id ~= nil and expected_tree_id ~= "") then
        if type(expected_tree_id) ~= "string" or #expected_tree_id ~= 40 or not expected_tree_id:match("^[0-9a-f]+$") then
            return failure(error_code.invalid_param, "预览凭据无效或缺失，请重新预览后再回滚")
        end
    end
    local ok_proj, project_root, item = pcall(self._resolve_project, self)
    if not ok_proj or not item or not item.storage_key then
        return failure(error_code.fail, "原项目目录不可用，请先恢复项目目录")
    end
    -- 同一项目下任意会话有任务在途时均拒绝回滚，避免并发写工作区造成状态撕裂（按不可变 project_id 匹配，杜绝同名跨 scope 误拦）。
    for _, peer in pairs(self.owner.sessions) do
        local same_project = false
        if type(peer.project_id) == "string" and peer.project_id ~= "" then
            same_project = (peer.project_id == item.id)
        elseif (peer.scope or "chat") == (item.scope or "chat") and peer.cloud_project == item.cloud_project then
            same_project = true
        end
        if peer.run and same_project then
            return failure(error_code.server_busy, "当前项目有任务正在执行，请先停止或等待完成后再回滚代码", true)
        end
    end

    if self.owner and self.owner.closed then
        return failure(error_code.server_busy, "应用服务已下线", true)
    end

    local Workspace = require("agent.workspace")
    local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, self.owner.identity.user_id, item
        .storage_key)
    local rb_opts = type(rollback_opts) == "table" and table.copy(rollback_opts) or {}
    if expected_tree_id ~= nil then
        rb_opts.expected_tree_id = expected_tree_id
    end
    local ok_rb, res = pcall(GitCheckpoint.rollback, project_root, repo_dir, checkpoint_id, rb_opts)
    if not ok_rb then
        log.failure("agent.git_checkpoint", "rollback session=" .. self.id .. " cp=" .. checkpoint_id, Run.reason(res))
        if Run.is_error(res)
            and (res.code == "checkpoint_timeout"
                or res.code == "checkpoint_list_too_large"
                or res.code == "checkpoint_no_space") then
            return failure(error_code.call_fail, res.message, res.code == "checkpoint_timeout")
        end
        local raw_text = type(res) == "string" and res:lower() or ""
        if raw_text:find("no space left on device", 1, true)
            or raw_text:find("disk quota exceeded", 1, true) then
            return failure(error_code.call_fail, "项目存储空间不足，无法执行代码回滚；请先在文件面板清理大文件或无用目录后重试", false)
        end
        return failure(error_code.call_fail, "回滚代码失败，请稍后重试", true)
    end
    if not res or res.ok ~= true then
        local out = failure(error_code.fail, (type(res) == "table" and res.error) or "目标检查点不存在或已过期")
        local backup_id = type(res) == "table" and type(res.backup_checkpoint_id) == "string"
            and res.backup_checkpoint_id or ""
        if backup_id ~= "" then
            out.backup_checkpoint_id = backup_id
        end
        if type(res) == "table" and (res.partial == true or backup_id ~= "") then
            local now = now_ms()
            local partial_note = string.format(
                "用户尝试将项目工作区代码回滚到检查点 %s，但执行中途受阻或状态校验未通过，工作区文件可能已部分变更（回滚前已自动保存备份检查点 %s）。继续操作前请重新核对当前工作区实际文件。",
                checkpoint_id,
                backup_id
            )
            local saved, save_err = pcall(self.record, self, "rollback", {
                checkpoint_id = checkpoint_id,
                backup_checkpoint_id = backup_id,
                restored_count = 0,
                deleted_count = 0,
                partial = true,
                time = now,
            })
            local env_item = { role = "developer", source = "environment", content = partial_note }
            if self.agent and type(self.agent.messages) == "table" then
                self.agent.messages[#self.agent.messages + 1] = env_item
            end
            self.saved_context[#self.saved_context + 1] = table.copy(env_item)
            if saved then
                self.updated_at = now
            else
                log.failure("agent.git_checkpoint", "record_partial_rollback session=" .. self.id .. " bak=" .. backup_id,
                    Run.reason(save_err))
            end
            self:_publish()
            out.chat_session = self:snapshot()
        end
        return out
    end

    local now = now_ms()
    local restored_count = res.restored_count or 0
    local deleted_count = res.deleted_count or 0
    local backup_id = res.backup_checkpoint_id or ""
    local note = string.format(
        "用户已将项目工作区代码回滚到检查点 %s（还原 %d 个文件、清理 %d 个新增文件；回滚前已自动保存备份检查点 %s）。继续操作前请重新核对当前工作区实际文件。",
        checkpoint_id,
        restored_count,
        deleted_count,
        backup_id
    )
    local saved, save_err = pcall(self.record, self, "rollback", {
        checkpoint_id = checkpoint_id,
        backup_checkpoint_id = backup_id,
        restored_count = restored_count,
        deleted_count = deleted_count,
        time = now,
    })
    if not saved then
        log.failure("agent.git_checkpoint", "record_rollback session=" .. self.id .. " bak=" .. backup_id,
            Run.reason(save_err))
        self:_publish()
        local out = failure(
            error_code.call_fail,
            string.format(
                "工作区代码已回滚，但回滚记录写入数据库未确认，请重新同步后再操作（备份检查点：%s）",
                backup_id
            ),
            false
        )
        out.chat_session = self:snapshot()
        out.backup_checkpoint_id = backup_id
        out.restored_count = restored_count
        out.deleted_count = deleted_count
        return out
    end
    local env_item = { role = "developer", source = "environment", content = note }
    if self.agent and type(self.agent.messages) == "table" then
        self.agent.messages[#self.agent.messages + 1] = env_item
    end
    self.saved_context[#self.saved_context + 1] = table.copy(env_item)
    self.updated_at = now
    self:_publish()
    return {
        ret = error_code.succ,
        chat_session = self:snapshot(),
        backup_checkpoint_id = backup_id,
        restored_count = restored_count,
        deleted_count = deleted_count,
    }
end

function AgentSession:set_status_notice(run, notice)
    if self.run ~= run then return end
    local normalized = type(notice) == "string" and notice or ""
    if (run.status_notice or "") == normalized then return end
    run.status_notice = normalized
    self:_publish()
end

---将本步模型响应返回的官方联网搜索引用合并去重到当前助手消息上（上限 32 条）。
---@param run agent.Run
---@param citations { url: string, title: string }[]?
function AgentSession:merge_citations(run, citations)
    if self.run ~= run or type(citations) ~= "table" or #citations == 0 then return end
    local assistant = run.assistant
    assistant.citations = assistant.citations or {}
    local seen = {}
    for _, existing in ipairs(assistant.citations) do
        if type(existing) == "table" and type(existing.url) == "string" then
            seen[existing.url] = true
        end
    end
    local changed = false
    for _, item in ipairs(citations) do
        if #assistant.citations >= 32 then break end
        if type(item) == "table" and type(item.url) == "string" and item.url ~= "" and not seen[item.url] then
            seen[item.url] = true
            assistant.citations[#assistant.citations + 1] = {
                url = item.url,
                title = type(item.title) == "string" and item.title ~= "" and item.title or item.url,
            }
            changed = true
        end
    end
    if changed then
        self:_publish()
    end
end

---在 LLM 重试前重读最新供应商配置与当前会话模型选择（绕过运行中 provider_revision 变化跳过同步的问题）。
---@param target_agent agent?
---@param purpose "main"|"permission"|"compaction"|"subagent"
---@return llm.Config?, agent.Error?
function AgentSession:refresh_llm_for_retry(target_agent, purpose)
    local ok_doc, latest_doc = pcall(require("agent.persistence").model_provider)
    if ok_doc and type(latest_doc) == "table" then
        self.owner.model_provider = latest_doc
        self.owner.model_provider_loaded = true
    end
    local provider = self.owner.model_provider
    if not provider then
        return nil, Run.error("llm_invalid_config", "Agent 管理员尚未配置模型服务")
    end
    if purpose == "subagent" then
        local sub_model_id = self:subagent_model_id(self.model_id)
        if not Provider.contains(provider, sub_model_id) then
            return nil, Run.error("llm_invalid_config", "子智能体模型不可用，请重新配置")
        end
        local sub_effort = Provider.resolve_reasoning_effort(provider, sub_model_id, self.reasoning_effort)
        local sub_cfg = Provider.resolve(provider, sub_model_id, sub_effort)
        local perm_model_id = self:permission_model_id(self.model_id)
        local perm_cfg = Provider.contains(provider, perm_model_id)
            and Provider.resolve(provider, perm_model_id, false) or nil
        if target_agent then
            target_agent:set_llm(sub_cfg, perm_cfg)
        end
        return sub_cfg, nil
    end
    local target_model_id = purpose == "permission" and self:permission_model_id(self.model_id) or self.model_id
    if not Provider.contains(provider, target_model_id) then
        return nil, Run.error("llm_invalid_config", "原模型不可用，请重新选择")
    end
    local effort = self:effective_reasoning_effort()
    self.reasoning_effort = effort
    local main_cfg = Provider.contains(provider, self.model_id)
        and Provider.resolve(provider, self.model_id, effort) or nil
    local perm_model_id = self:permission_model_id(self.model_id)
    local perm_cfg = Provider.contains(provider, perm_model_id)
        and Provider.resolve(provider, perm_model_id, false) or nil
    if target_agent and main_cfg then
        target_agent:set_llm(main_cfg, perm_cfg)
        self.provider_revision = provider.revision
    elseif self.agent and main_cfg then
        self.agent:set_llm(main_cfg, perm_cfg)
        self.provider_revision = provider.revision
    end
    if purpose == "permission" then
        return perm_cfg, nil
    end
    return main_cfg, nil
end

---@param run agent.Run
function AgentSession:mark_partial_output(run)
    if self.run ~= run then return end
    local assistant = run.assistant
    run._partial_mark = {
        content = assistant.content or "",
        replies_len = type(assistant.replies) == "table" and #assistant.replies or 0,
        reasoning_len = type(assistant.reasoning) == "table" and #assistant.reasoning or 0,
    }
end

---撤回本步尚未落库的半截流式正文与思考，并推送快照覆盖客户端显示，供第 2 类重试安全重发。
---@param run agent.Run
function AgentSession:rollback_partial_output(run)
    if self.run ~= run then return end
    local mark = run._partial_mark
    if not mark then return end
    self.pending_delta = nil
    local assistant = run.assistant
    if type(assistant.replies) == "table" then
        for i = #assistant.replies, mark.replies_len + 1, -1 do
            local removed = table.remove(assistant.replies, i)
            if run._replies_by_key and removed then
                for k, v in pairs(run._replies_by_key) do
                    if v == removed then run._replies_by_key[k] = nil end
                end
            end
        end
    end
    if type(assistant.reasoning) == "table" then
        for i = #assistant.reasoning, mark.reasoning_len + 1, -1 do
            local removed = table.remove(assistant.reasoning, i)
            if run._reasoning_by_key and removed then
                run._reasoning_by_key[removed.id] = nil
            end
        end
    end
    if type(assistant.replies) == "table" and #assistant.replies > 0 then
        local chunks = {}
        for _, reply in ipairs(assistant.replies) do chunks[#chunks + 1] = reply.text end
        assistant.content = table.concat(chunks)
    else
        assistant.content = mark.content
    end
    self:_publish()
end

---@param run agent.Run
---@param text string
---@param attachments table[]?
function AgentSession:_run_request(run, text, attachments)
    local _run_release_guard <close> = setmetatable({ session = self, target = run }, {
        __close = function(guard)
            local sess, target = guard.session, guard.target
            if not sess or not target then return end
            guard.session = nil
            guard.target = nil
            if sess.run == target then sess.run = nil end
            sess.pending_runs[target] = nil
        end,
    })
    local _ = _run_release_guard

    local replies_by_key, reasoning_by_key = {}, {}
    run._replies_by_key = replies_by_key
    run._reasoning_by_key = reasoning_by_key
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

    local ok, result, err
    local is_external = self.kernel and self.kernel.type ~= KernelRegistry.DEFAULT
    local external_tools_by_id = {}
    if is_external then
        -- 外部内核写轮次执行前必须先拍 `git-sandbox` 保护快照，防止无保护改写代码。
        local cp_ok, cp_err = self:ensure_turn_checkpoint(run)
        if not cp_ok then
            run:mark_terminated("not_started")
            ok, result, err = true, nil, Run.error("checkpoint_failed", cp_err or "建立代码保护快照失败，已阻止外部内核修改文件")
        else
            -- 收集尚未送达外部 CLI 的尾部环境事件（如工作区代码回滚提醒），在本轮提示词前透传，
            -- 仅在本轮成功追加 response 后自然消费（跨重启同样从 saved_context 尾部无损恢复，零新增状态）。
            local env_notes = {}
            local ctx_list = type(self.saved_context) == "table" and self.saved_context or nil
            if ctx_list then
                for i = #ctx_list, 1, -1 do
                    local item = ctx_list[i]
                    if type(item) == "table" and item.role == "developer" and item.source == "environment"
                        and type(item.content) == "string" and item.content ~= "" then
                        env_notes[#env_notes + 1] = item.content
                    else
                        break
                    end
                end
            end
            local external_text = text
            if #env_notes > 0 then
                for i = 1, math.floor(#env_notes / 2) do
                    env_notes[i], env_notes[#env_notes - i + 1] = env_notes[#env_notes - i + 1], env_notes[i]
                end
                external_text = "[系统环境提醒]\n" .. table.concat(env_notes, "\n") .. "\n\n" .. text
            end

            local outcome
            ok, outcome = xpcall(function()
                return self.kernel:run_turn({
                    text = external_text,
                    attachments = attachments,
                    mode = "workspace_write",
                }, run, {
                    on_text = function(key, delta)
                        on_text(delta, key)
                    end,
                    on_reasoning = function(key, delta, status)
                        on_reasoning(delta, key, status == "completed")
                    end,
                    on_status_notice = function(notice)
                        self:set_status_notice(run, notice)
                    end,
                    on_external_session = function(ext_id)
                        if type(ext_id) == "string" and ext_id ~= "" and ext_id ~= self.external_session_id then
                            self.external_session_id = ext_id
                            pcall(self.record, self, "external_session", {
                                run = run.id,
                                external_session_id = ext_id,
                                kernel_type = self.kernel_type,
                                time = now_ms(),
                            })
                            pcall(require("agent.persistence").update_session_meta, self, {
                                external_session_id = ext_id,
                            }, { upsert = false })
                        end
                    end,
                    on_tool_start = function(call_id, record)
                        local card = table.copy(record)
                        card.id = call_id
                        card.run_id = run.id
                        card.position = run:next_position()
                        card.status = card.status or "running"
                        run.assistant.tool_calls = run.assistant.tool_calls or {}
                        run.assistant.tool_calls[#run.assistant.tool_calls + 1] = card
                        external_tools_by_id[call_id] = card
                        pcall(self.record, self, "external_tool_start", {
                            run = run.id,
                            id = call_id,
                            tool = card,
                            time = now_ms(),
                        })
                        self:_on_tool_update(run.message_id, card)
                    end,
                    on_tool_update = function(call_id, record)
                        local card = external_tools_by_id[call_id]
                        if not card then return end
                        if record.output ~= nil then card.output = record.output end
                        if record.status ~= nil then card.status = record.status end
                        self:_on_tool_update(run.message_id, card)
                    end,
                    on_tool_complete = function(call_id, record, clean_result)
                        local card = external_tools_by_id[call_id]
                        if not card then
                            card = table.copy(record)
                            card.id = call_id
                            card.run_id = run.id
                            card.position = run:next_position()
                            run.assistant.tool_calls = run.assistant.tool_calls or {}
                            run.assistant.tool_calls[#run.assistant.tool_calls + 1] = card
                            external_tools_by_id[call_id] = card
                            pcall(self.record, self, "external_tool_start", {
                                run = run.id,
                                id = call_id,
                                tool = card,
                                time = now_ms(),
                            })
                        end
                        card.status = record.status or
                            (clean_result and clean_result.ok == false and "failed" or "completed")
                        if record.output ~= nil then card.output = record.output end
                        if record.exit_code ~= nil then card.exit_code = record.exit_code end
                        if record.changed_files ~= nil then card.changed_files = record.changed_files end
                        if record.error ~= nil then card.error = record.error end
                        local res_payload = type(clean_result) == "table" and clean_result or {
                            ok = card.status == "completed",
                            status = card.status,
                            output = card.output,
                            exit_code = card.exit_code,
                            changed_files = card.changed_files,
                            error = card.error,
                        }
                        pcall(self.record, self, "external_tool_result", {
                            run = run.id,
                            id = call_id,
                            tool = card,
                            result = res_payload,
                            time = now_ms(),
                        })
                        self:_on_tool_update(run.message_id, card)
                    end,
                    on_usage = function(usage)
                        run.usage = Usage.add(run.usage, usage)
                    end,
                })
            end, debug.traceback)
            if ok and type(outcome) == "table" then
                if outcome.ok then
                    result, err = outcome.text or "", nil
                    if not run.cancelled then
                        local final_text = result
                        local resp_items = {
                            {
                                role = "user",
                                content = text,
                                source = "user",
                                attachments = attachments and table.deep_copy(attachments) or nil,
                            },
                            {
                                role = "assistant",
                                content = final_text,
                                source = "assistant",
                            },
                        }
                        local ok_resp, resp_err = pcall(self.record, self, "response", {
                            run = run.id,
                            text = final_text,
                            calls = {},
                            items = resp_items,
                        })
                        if ok_resp then
                            for _, item in ipairs(resp_items) do
                                self.saved_context[#self.saved_context + 1] = item
                            end
                        else
                            result, err = nil, resp_err
                        end
                    end
                else
                    result, err = nil, outcome.error
                end
            else
                result, err = outcome, nil
            end
        end
    elseif self.kernel and (self.kernel.type ~= "native" or self.kernel.agent == self.agent) then
        local outcome
        ok, outcome = xpcall(function()
            return self.kernel:run_turn({
                text = text,
                attachments = attachments,
            }, run, {
                on_text = function(key, delta)
                    on_text(delta, key)
                end,
                on_reasoning = function(key, delta, status)
                    on_reasoning(delta, key, status == "completed")
                end,
                on_status_notice = function(notice)
                    self:set_status_notice(run, notice)
                end,
            })
        end, debug.traceback)
        if ok and type(outcome) == "table" then
            if outcome.ok then
                result, err = outcome.text or "", nil
            else
                result, err = nil, outcome.error
            end
        else
            result, err = outcome, nil
        end
    else
        ok, result, err = xpcall(function()
            return self.agent:chat(text, on_text, run, on_reasoning, attachments)
        end, debug.traceback)
        if not run.terminated then
            run:mark_terminated("confirmed_exited")
        end
    end
    -- 终态先整理已收到的正文与思考并一次落盘，再释放占用；整理异常只记日志，绝不阻塞 finish 落盘或泄漏 run。
    local assistant = run.assistant
    run.finalizing = true
    local dropped_steers = #(run.pending_steers or {})
    local terminal_block_status
    if run.cancelled then
        assistant.status = enum.message_status.cancelled
        terminal_block_status = "cancelled"
    elseif not ok or not result then
        local failure_err = ok and err or result
        run:log_failure(run.stage, failure_err)
        assistant.status = enum.message_status.failed
        assistant.ret = error_code.call_fail
        local err_code = Run.is_error(failure_err) and failure_err.code or nil
        local base_message = "对话请求失败，请稍后重试"
        local retryable = true
        if err_code == "context_length_exceeded" then
            base_message = "上下文已超出当前模型窗口，请新开会话或切换到更大窗口的模型"
        elseif err_code == "cli_auth_expired" then
            base_message = (type(failure_err.message) == "string" and failure_err.message ~= "")
                and failure_err.message or "外部引擎授权已过期，请前往「Agent 设置 → 外部引擎」重新登录"
            retryable = false
        elseif err_code == "codex_locked_unconfirmed" or err_code == "remote_stop_unconfirmed" then
            base_message = (type(failure_err.message) == "string" and failure_err.message ~= "")
                and failure_err.message or "远端沙盒退出状态未确认，请前往「Agent 设置 → 外部引擎」核查并销毁旧沙盒"
            retryable = false
        elseif err_code == "checkpoint_failed" then
            base_message = (type(failure_err.message) == "string" and failure_err.message ~= "")
                and failure_err.message or "建立代码保护快照失败，已阻止外部内核修改文件"
            retryable = false
        elseif err_code == "sandbox_capacity_full" then
            base_message = "沙盒容量已满，请稍后重试"
            retryable = true
        elseif err_code == "cli_rate_limited" then
            base_message = (type(failure_err.message) == "string" and failure_err.message ~= "")
                and failure_err.message or "外部引擎触发限流，请稍后重试"
            retryable = true
        end
        if dropped_steers > 0 then
            base_message = base_message
                .. string.format("（另有 %d 条排队插话未执行，请重新发送）", dropped_steers)
        end
        assistant.error = { message = base_message, retryable = retryable }
        terminal_block_status = "failed"
    else
        assistant.status = enum.message_status.completed
        terminal_block_status = "completed"
    end

    local final_context_tokens = self.context_tokens or 0
    local prep_ok, prep_err = xpcall(function()
        if assistant.replies and #assistant.replies > 0 then
            local chunks = {}
            for _, reply in ipairs(assistant.replies) do chunks[#chunks + 1] = reply.text end
            assistant.content = table.concat(chunks)
        elseif assistant.status == enum.message_status.completed then
            assistant.content = result
        end
        -- 移除未落盘的进行中压缩标记，保持内存展示与重启回放一致。
        if type(assistant.compactions) == "table" then
            for index = #assistant.compactions, 1, -1 do
                if assistant.compactions[index].status == "running" then
                    table.remove(assistant.compactions, index)
                end
            end
        end
        for _, block in ipairs(assistant.reasoning or {}) do
            if block.status == "streaming" then
                block.status = terminal_block_status
                self:_on_reasoning(run, block, "")
            end
        end
        assistant.usage = type(run.usage) == "table" and table.copy(run.usage) or nil
        final_context_tokens = self:current_context_tokens()
    end, debug.traceback)
    if not prep_ok then
        log.failure("agent.session", "prepare_finish session=" .. tostring(self.id) .. " run=" .. tostring(run.id),
            prep_err)
        if assistant.status == enum.message_status.completed
            and (type(assistant.content) ~= "string" or assistant.content == "")
            and type(result) == "string" then
            assistant.content = result
        end
    end

    local queued_external_steers = nil
    if is_external and assistant.status == enum.message_status.completed
        and type(run.pending_steers) == "table" and #run.pending_steers > 0 then
        queued_external_steers = table.deep_copy(run.pending_steers)
    end
    run.pending_question = nil
    run.pending_steers = {}
    run.pending_monitor_hints = {}
    run.status_notice = ""
    run.waiting_summary = ""
    self.updated_at = now_ms()
    self.context_tokens = final_context_tokens
    local saved, save_error = pcall(self.record, self, "finish", {
        status = assistant.status,
        run = run.id,
        time = self.updated_at,
        content = assistant.content,
        error = assistant.error,
        reasoning = assistant.reasoning,
        replies = assistant.replies,
        citations = (type(assistant.citations) == "table" and #assistant.citations > 0) and assistant.citations or nil,
        context_tokens = final_context_tokens,
        usage = assistant.usage,
    })
    if self.run == run then self.run = nil end
    self.pending_runs[run] = nil
    if not saved then
        run:log_failure("save_finish", save_error)
        assistant.status = enum.message_status.failed
        assistant.error = { message = "保存结果未确认，请重新同步", retryable = false }
    end
    local pub_ok, pub_err = xpcall(function() self:_publish() end, debug.traceback)
    if not pub_ok then
        log.failure("agent.session", "publish_finish session=" .. tostring(self.id) .. " run=" .. tostring(run.id),
            pub_err)
    end
    if saved and assistant.status == enum.message_status.completed then
        local title_ok, title_err = xpcall(function()
            local title_source = text
            if title_source == "" and attachments then
                title_source = require("agent.files_http").summarize_attachments_text(text, attachments)
            end
            self:_maybe_generate_title(title_source, assistant.content or "")
        end, debug.traceback)
        if not title_ok then
            log.failure("agent.session", "auto_title session=" .. tostring(self.id) .. " run=" .. tostring(run.id),
                title_err)
        end
        -- 外部内核（如 Agy 或尚未就绪/拒收原生插话的 Codex）排队中的 `pending_steers` 在本轮完成后自动续发。
        if queued_external_steers and #queued_external_steers > 0
            and not self.owner.closed and not self.storage_failed and not self.run then
            local parts = {}
            for _, item in ipairs(queued_external_steers) do
                if type(item.text) == "string" and item.text:match("%S") then
                    parts[#parts + 1] = item.text
                end
            end
            if #parts > 0 then
                local next_prompt = table.concat(parts, Run.STEER_MERGE_SEPARATOR)
                skynet.fork(function()
                    if not self.owner.closed and not self.run and self.owner.sessions[self.id] == self then
                        local ok_send, send_res = pcall(self.send_message, self, { text = next_prompt })
                        if not ok_send or type(send_res) ~= "table" or send_res.ret ~= error_code.succ then
                            local reason = (not ok_send and tostring(send_res))
                                or (type(send_res) == "table" and type(send_res.error) == "table"
                                    and type(send_res.error.message) == "string" and send_res.error.message ~= ""
                                    and send_res.error.message)
                                or "请手动重新发送"
                            log.failure(
                                "agent.session",
                                "auto_followup_steer session=" .. tostring(self.id),
                                reason
                            )
                            self.followup_notice = "排队插话自动续发失败：" .. reason .. "，请手动重新发送"
                            self:_publish()
                        end
                    end
                end)
            end
        end
    end
end

---@param args table
---@return table
function AgentSession:answer_question(args)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if type(args.run_id) ~= "string" or args.run_id == "" or type(args.call_id) ~= "string" or args.call_id == "" then
        return failure(error_code.invalid_param, "提问标识无效")
    end
    local run = self.run
    if not run or run.id ~= args.run_id then
        return failure(error_code.fail, "当前会话没有匹配的待回答问题")
    end
    if run.cancelled then
        return failure(error_code.fail, "任务已停止")
    end
    local response
    local ok, err = run:answer_question(args.call_id, args.answers, function()
        self:_publish()
        response = { ret = error_code.succ, chat_session = self:snapshot() }
    end)
    if not ok then
        return failure(error_code.invalid_param, err or "回答内容无效")
    end
    return response or { ret = error_code.succ, chat_session = self:snapshot() }
end

---@param args table
---@return table
function AgentSession:cancel_steer(args)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if type(args.run_id) ~= "string" or args.run_id == ""
        or type(args.steer_id) ~= "string" or args.steer_id == "" then
        return failure(error_code.invalid_param, "插话标识无效")
    end
    local run = self.run
    if not run or run.id ~= args.run_id then
        return failure(error_code.fail, "该插话已注入任务，无法撤回")
    end
    local ok, err = run:cancel_steer(args.steer_id)
    if not ok then
        return failure(error_code.fail, err or "该插话已注入任务，无法撤回")
    end
    self:_publish()
    return { ret = error_code.succ, chat_session = self:snapshot() }
end

---@param args table
---@return table
function AgentSession:edit_steer(args)
    if self.read_only or self.storage_failed then return failure(error_code.fail, "历史不完整，请另开会话") end
    if type(args.run_id) ~= "string" or args.run_id == ""
        or type(args.steer_id) ~= "string" or args.steer_id == "" then
        return failure(error_code.invalid_param, "插话标识无效")
    end
    local text = args.text
    if not self.valid_text(text) or not text:match("%S") then
        return failure(error_code.invalid_param, "插话内容不能为空且不能超过长度限制")
    end
    local run = self.run
    if not run or run.id ~= args.run_id then
        return failure(error_code.fail, "该插话已注入任务，无法修改")
    end
    local max_merged = self.kernel_type ~= KernelRegistry.DEFAULT and config.max_message_length or nil
    local ok, err, invalid_param = run:edit_steer(args.steer_id, text, max_merged)
    if not ok then
        return failure(
            invalid_param and error_code.invalid_param or error_code.fail,
            err or "该插话已注入任务，无法修改"
        )
    end
    self:_publish()
    return { ret = error_code.succ, chat_session = self:snapshot() }
end

---追加式重发：在临时会话回放有效前缀并校验就绪后，向 history 末尾原子追加单条带顶层 rewind_to 的 ask 事件。
---@param args table
---@return table
function AgentSession:rewind_and_resend(args)
    if not KernelRegistry.capabilities(self.kernel_type).supports_rewind then
        return failure(error_code.invalid_param, "当前外部内核会话不支持原地回退重发")
    end
    if self.read_only or self.storage_failed then
        return failure(error_code.fail, "历史不完整，请另开会话")
    end
    if self.needs_workspace then
        return failure(error_code.fail, "原项目目录不可用，请先重建项目目录")
    end
    if self.run then
        return failure(error_code.server_busy, "当前会话有任务正在执行，请等待完成或停止后再操作", true)
    end
    local anchor_message_id = type(args.anchor_message_id) == "string" and args.anchor_message_id or ""
    if anchor_message_id == "" then
        return failure(error_code.invalid_param, "缺少目标消息标识")
    end
    local mode = type(args.mode) == "string" and args.mode or ""
    if mode ~= "edit" and mode ~= "regenerate" then
        return failure(error_code.invalid_param, "无效的重发模式")
    end

    local provider = self.owner.model_provider
    if not provider then
        return failure(error_code.fail, "Agent 管理员尚未配置模型服务")
    end
    if not Provider.contains(provider, self.model_id) then
        return failure(error_code.invalid_param, "原模型不可用，请重新选择")
    end

    local Store = require("agent.persistence")
    local ok_loc, target, loc_err = pcall(
        Store.locate_rewind_target,
        self.owner.identity.user_id,
        self.id,
        anchor_message_id,
        mode
    )
    if not ok_loc then
        log.failure("agent.session", "rewind locate_target session=" .. self.id, target)
        return failure(error_code.call_fail, "读取会话历史失败，请稍后重试", true)
    end
    if not target then
        return failure(error_code.invalid_param, loc_err or "无法回退到此消息")
    end

    local next_text = mode == "edit" and (args.text or "") or (target.text or "")
    local attachment_paths = {}
    if type(target.attachments) == "table" then
        for _, item in ipairs(target.attachments) do
            if type(item) == "table" and type(item.path) == "string" and item.path ~= "" then
                attachment_paths[#attachment_paths + 1] = item.path
            end
        end
    end
    local has_attachments = #attachment_paths > 0
    if not self.valid_text(next_text, has_attachments) then
        return failure(error_code.invalid_param, "消息格式无效或内容过长")
    end

    -- 仅在临时会话中回放有效前缀并真实打开项目与 Agent，任何准备失败直接丢弃，原会话与历史零改动。
    local ok_build, temp = pcall(Store.build_rewind_session, self.owner, self, target.keep_seq, target.ranges)
    if not ok_build or not temp then
        log.failure("agent.session", "rewind build_session session=" .. self.id, temp)
        return failure(error_code.call_fail, "重建会话上下文失败，请稍后重试", true)
    end
    local prepared, prep_err = temp:_prepare_turn({
        text = next_text,
        attachment_paths = has_attachments and attachment_paths or nil,
    })
    if not prepared then
        pcall(temp.close, temp)
        return prep_err
    end

    local response, committed = temp:_persist_and_start_turn(prepared, {
        rewind_to = target.keep_seq,
        on_committed = function()
            temp.revision = math.max(temp.sequence - 1, self.revision)
            self.owner.sessions[self.id] = temp
            pcall(self.close, self)
        end,
    })
    if not committed then
        pcall(temp.close, temp)
        self.storage_failed = true
        self.recovery_notice = "数据库写入未确认，请重新同步"
        self:_publish()
        return response
    end
    return response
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
        run.pending_question = nil
        run.pending_steers = {}
        run.pending_monitor_hints = {}
        run.status_notice = ""
        run.waiting_summary = ""
        self:_publish()
        run:cancel()
    end
    return { ret = error_code.succ }
end

---精准取消当前运行中会话的单个异步协作任务（强校验 task_id，仅取消该任务独立子 Run）。
---@param args table
---@return table
function AgentSession:cancel_task(args)
    local TaskFiles = require("agent.task_files")
    if type(args.task_id) ~= "string" or not TaskFiles.valid_task_id(args.task_id) then
        return failure(error_code.invalid_param, "无效的任务标识")
    end
    local run = self.run
    if not run or not run.scheduler then
        return failure(error_code.fail, "当前会话没有运行中的协作任务")
    end
    if type(args.run_id) ~= "string" or args.run_id == "" then
        return failure(error_code.invalid_param, "生成任务 ID 无效")
    end
    if run.id ~= args.run_id then
        return failure(error_code.fail, "目标任务所属轮次已结束")
    end
    local ok, err = run.scheduler:cancel_task(args.task_id)
    if not ok then
        return failure(error_code.fail, err or "无法取消目标任务")
    end
    return { ret = error_code.succ }
end

---由工作台编排流水线驱动单轮执行：完整复用流式推送、工具卡片落库与终止屏障，
---但不拍普通 `cp-*` 快照（只读阶段禁写，编码阶段由流水线显式维护 `wf-<task_id>-base`）。
---@param req table
---@param opts { on_run_started?: fun(run: agent.Run), on_instance_meta?: fun(meta: table): boolean, string?, base_checkpoint_id?: string }?
---@return table outcome
---@return string? agent_run_id
function AgentSession:run_orchestrated_turn(req, opts)
    assert(type(req) == "table", "run_orchestrated_turn 缺少 req")
    opts = type(opts) == "table" and opts or {}
    local is_external = self.kernel_type ~= KernelRegistry.DEFAULT

    if not is_external then
        local provider = self.owner and self.owner.model_provider or nil
        if not provider then
            return {
                ok = false,
                error = Run.error("cli_failed", "Agent 管理员尚未配置模型服务"),
                error_kind = "cli_failed",
                dispatched_to_remote = false,
                termination_state = "not_started",
            }, nil
        end
        if not Provider.contains(provider, self.model_id) then
            return {
                ok = false,
                error = Run.error("cli_failed", "指定内置模型不可用"),
                error_kind = "cli_failed",
                dispatched_to_remote = false,
                termination_state = "not_started",
            }, nil
        end
        if self.agent and self.provider_revision ~= provider.revision then
            local effort = self:effective_reasoning_effort()
            self.reasoning_effort = effort
            self.agent:set_llm(
                Provider.resolve(provider, self.model_id, effort),
                Provider.resolve(provider, self:permission_model_id(self.model_id), false)
            )
            self.provider_revision = provider.revision
        end
    end

    local needs_open = (is_external and not self.kernel) or (not is_external and not self.agent)
    if needs_open then
        local ok_open, open_err = pcall(self.open_agent, self)
        if not ok_open then
            return {
                ok = false,
                error = Run.error("cli_failed", tostring(open_err or "初始化会话内核失败")),
                error_kind = "cli_failed",
                dispatched_to_remote = false,
                termination_state = "not_started",
            }, nil
        end
    end
    if not self.kernel then
        return {
            ok = false,
            error = Run.error("cli_failed", "会话内核实例缺失"),
            error_kind = "cli_failed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }, nil
    end

    local text = type(req.text) == "string" and req.text or ""
    local run = Run:new()
    ---@cast run agent.Run
    run.id = make_id("run")
    run.owner = self
    run.session_id = self.id
    run.identity = self.owner and self.owner.identity or nil
    run.is_orchestrated = true

    local user_msg = {
        id = make_id("message"),
        role = 1,
        content = text,
        created_at = now_ms(),
        status = enum.message_status.completed,
        checkpoint_id = (type(opts.base_checkpoint_id) == "string" and opts.base_checkpoint_id ~= "")
            and opts.base_checkpoint_id or nil,
    }
    self.messages[#self.messages + 1] = user_msg
    run.user_message = user_msg
    run.assistant = {
        id = make_id("message"),
        role = 2,
        created_at = now_ms(),
        reasoning = {},
        tool_calls = {},
        replies = {},
        compactions = {},
        steers = {},
        tasks = {},
        content = "",
        status = enum.message_status.streaming,
        run_id = run.id,
    }
    self.messages[#self.messages + 1] = run.assistant
    run.message_id = run.assistant.id
    self.updated_at = now_ms()
    self.run = run
    self.pending_runs[run] = true

    local _run_guard <close> = setmetatable({ session = self, target = run }, {
        __close = function(guard)
            local sess, target = guard.session, guard.target
            if not sess or not target then return end
            guard.session = nil
            guard.target = nil
            if sess.run == target then sess.run = nil end
            sess.pending_runs[target] = nil
        end,
    })
    local _ = _run_guard

    local ok_ask, ask_err = pcall(self.record, self, "ask", {
        run = run.id,
        message = run.message_id,
        text = text,
        user_message = user_msg.id,
        time = self.updated_at,
        kernel_type = self.kernel_type,
        model_id = self.model_id,
        reasoning_effort = self:effective_reasoning_effort(),
        fast_mode = self.fast_mode == true,
        cloud_project = self.cloud_project,
        project_id = self.project_id,
        scope = self.scope,
    })
    if not ok_ask then
        table.remove(self.messages)
        table.remove(self.messages)
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.is_error(ask_err) and ask_err or Run.error("db_unconfirmed", "保存步骤输入未确认"),
            error_kind = "db_unconfirmed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }, run.id
    end
    self:_publish()

    if type(opts.on_run_started) == "function" then
        pcall(opts.on_run_started, run)
    end

    local replies_by_key, reasoning_by_key = {}, {}
    run._replies_by_key = replies_by_key
    run._reasoning_by_key = reasoning_by_key
    local function on_text(delta, key)
        if run.cancelled then error(Run.error("llm_cancelled", "任务已取消"), 0) end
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

    local external_tools_by_id = {}
    local turn_req = table.copy(req)
    turn_req.is_orchestrated = true
    turn_req.disable_ask_user = true

    local cb = {
        on_text = function(key, delta)
            on_text(delta, key)
        end,
        on_reasoning = function(key, delta, status)
            on_reasoning(delta, key, status == "completed")
        end,
        on_status_notice = function(notice)
            self:set_status_notice(run, notice)
        end,
        on_instance_meta = opts.on_instance_meta,
        on_external_session = function(ext_id)
            if type(ext_id) == "string" and ext_id ~= "" and ext_id ~= self.external_session_id then
                self.external_session_id = ext_id
                pcall(self.record, self, "external_session", {
                    run = run.id,
                    external_session_id = ext_id,
                    kernel_type = self.kernel_type,
                    time = now_ms(),
                })
                pcall(require("agent.persistence").update_session_meta, self, {
                    external_session_id = ext_id,
                }, { upsert = false })
            end
        end,
        on_tool_start = function(call_id, record)
            local card = table.copy(record)
            card.id = call_id
            card.run_id = run.id
            card.position = run:next_position()
            card.status = card.status or "running"
            run.assistant.tool_calls = run.assistant.tool_calls or {}
            run.assistant.tool_calls[#run.assistant.tool_calls + 1] = card
            external_tools_by_id[call_id] = card
            pcall(self.record, self, "external_tool_start", {
                run = run.id,
                id = call_id,
                tool = card,
                time = now_ms(),
            })
            self:_on_tool_update(run.message_id, card)
        end,
        on_tool_update = function(call_id, record)
            local card = external_tools_by_id[call_id]
            if not card then return end
            if record.output ~= nil then card.output = record.output end
            if record.status ~= nil then card.status = record.status end
            self:_on_tool_update(run.message_id, card)
        end,
        on_tool_complete = function(call_id, record, clean_result)
            local card = external_tools_by_id[call_id]
            if not card then
                card = table.copy(record)
                card.id = call_id
                card.run_id = run.id
                card.position = run:next_position()
                run.assistant.tool_calls = run.assistant.tool_calls or {}
                run.assistant.tool_calls[#run.assistant.tool_calls + 1] = card
                external_tools_by_id[call_id] = card
                pcall(self.record, self, "external_tool_start", {
                    run = run.id,
                    id = call_id,
                    tool = card,
                    time = now_ms(),
                })
            end
            card.status = record.status or (clean_result and clean_result.ok == false and "failed" or "completed")
            if record.output ~= nil then card.output = record.output end
            if record.exit_code ~= nil then card.exit_code = record.exit_code end
            if record.changed_files ~= nil then card.changed_files = record.changed_files end
            if record.error ~= nil then card.error = record.error end
            local res_payload = type(clean_result) == "table" and clean_result or {
                ok = card.status == "completed",
                status = card.status,
                output = card.output,
                exit_code = card.exit_code,
                changed_files = card.changed_files,
                error = card.error,
            }
            pcall(self.record, self, "external_tool_result", {
                run = run.id,
                id = call_id,
                tool = card,
                result = res_payload,
                time = now_ms(),
            })
            self:_on_tool_update(run.message_id, card)
        end,
        on_usage = function(usage)
            run.usage = Usage.add(run.usage, usage)
        end,
    }

    local ok_call, outcome = xpcall(function()
        return self.kernel:run_turn(turn_req, run, cb)
    end, debug.traceback)
    if not ok_call or type(outcome) ~= "table" then
        if not run.terminated then
            run:mark_terminated("unconfirmed")
        end
        outcome = {
            ok = false,
            error = Run.error("cli_failed", "编排内核调用异常"),
            error_kind = "cli_failed",
            dispatched_to_remote = true,
            termination_state = run.termination_state or "unconfirmed",
        }
    end
    if not run.terminated then
        run:mark_terminated(outcome.termination_state or "confirmed_exited")
    end

    local assistant = run.assistant
    run.finalizing = true
    local terminal_block_status
    if run.cancelled then
        assistant.status = enum.message_status.cancelled
        terminal_block_status = "cancelled"
    elseif outcome.ok then
        assistant.status = enum.message_status.completed
        terminal_block_status = "completed"
        local final_text = type(outcome.text) == "string" and outcome.text or ""
        if assistant.replies and #assistant.replies > 0 then
            local chunks = {}
            for _, reply in ipairs(assistant.replies) do chunks[#chunks + 1] = reply.text end
            assistant.content = table.concat(chunks)
        else
            assistant.content = final_text
        end
        if is_external then
            local resp_items = {
                { role = "user",      content = text,       source = "user" },
                { role = "assistant", content = final_text, source = "assistant" },
            }
            pcall(self.record, self, "response", {
                run = run.id,
                text = final_text,
                calls = {},
                items = resp_items,
            })
            for _, item in ipairs(resp_items) do
                self.saved_context[#self.saved_context + 1] = item
            end
        end
    else
        assistant.status = enum.message_status.failed
        assistant.ret = error_code.call_fail
        local err_msg = (Run.is_error(outcome.error) and outcome.error.message)
            or (type(outcome.message) == "string" and outcome.message)
            or "编排步骤执行失败"
        assistant.error = { message = err_msg, retryable = false }
        terminal_block_status = "failed"
    end

    for _, block in ipairs(assistant.reasoning or {}) do
        if block.status == "streaming" then
            block.status = terminal_block_status
            self:_on_reasoning(run, block, "")
        end
    end
    assistant.usage = type(run.usage) == "table" and table.copy(run.usage) or nil
    self.updated_at = now_ms()
    pcall(self.record, self, "finish", {
        status = assistant.status,
        run = run.id,
        time = self.updated_at,
        content = assistant.content,
        error = assistant.error,
        reasoning = assistant.reasoning,
        replies = assistant.replies,
        context_tokens = self:current_context_tokens(),
        usage = assistant.usage,
    })
    if self.run == run then self.run = nil end
    self.pending_runs[run] = nil
    pcall(self._publish, self)
    return outcome, run.id
end

function AgentSession:close()
    if self._title_run then
        pcall(self._title_run.cancel, self._title_run)
        self._title_run = nil
    end
    if self.kernel then
        pcall(self.kernel.close, self.kernel)
        self.kernel = nil
        return
    end
    if not self.agent then return end
    self.agent:close()
end

return AgentSession
