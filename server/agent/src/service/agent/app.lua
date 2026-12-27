local class = require("class")
local rpc = require("rpc")
local AgentSession = require("agent.session")
local log = require("log")
local error_code = require("error_code")
local handler = require("agent.handler")
local Provider = require("agent.model_provider")
local KernelRegistry = require("agent.kernel.registry")
local CliAuth = require("agent.cli_auth")
local config = require("etc.cfg").agent

local SNAPSHOT_FRAME_BUDGET = 192 * 1024
local SNAPSHOT_ENTRY_OVERHEAD = 8

local function encoded_size(type_name, value)
    local protobuf = require("helper.protobuf")
    protobuf.attach()
    return #protobuf.encode(type_name, value)
end

---@class agent.App
---@field model_provider agent.ModelProvider?
---@field model_provider_loaded boolean
---@field default_model string? 用户偏好
---@field default_reasoning_effort string? 用户默认思考深度偏好
---@field tool_registry agent.ToolRegistry
---@field skill_registry agent.SkillRegistry?
---@field custom_skills agent.SkillEntry[] 个人纯文本自定义技能清单
---@field identity table
---@field router integer
---@field project_catalog table
---@field pending_runs table<agent.Run, boolean>
---@field active_streams table<string, table>
---@field sessions table<string, agent.session.AgentSession>
---@field session_order string[]
---@field prompt_templates agent.PromptTemplates
---@field closed boolean
local App = class()

local function failure(code, message, retryable)
    log.info("agent.app", "request", "拒绝请求 code=%d reason=%s", code, message)
    return { ret = code, error = { message = message, retryable = retryable or false } }
end

function App:ctor(identity, router, templates, tool_registry, skill_registry)
    self.tool_registry = tool_registry
    self.skill_registry = skill_registry
    self.custom_skills = {}
    self.identity = { user_id = identity.user_id, username = identity.username }
    self.router = router
    self.project_catalog = { records = {} }
    self.default_model = nil
    self.default_reasoning_effort = nil
    self.model_provider = nil
    self.model_provider_loaded = false
    self.pending_runs = {}
    self.active_streams = {}
    self.sessions = {}
    self.session_order = {}
    self.prompt_templates = templates
    self.cli_auth_status = CliAuth.default_status()
    self.cli_auth_state = CliAuth.new_runtime_state()
    self.workflow = require("agent.workflow"):new(self)
    self.closed = false
end

function App:default_model_id()
    if Provider.contains(self.model_provider, self.default_model) then return self.default_model end
    return self.model_provider and self.model_provider.default_model_id or ""
end

---@param model_id string?
---@return string
function App:default_reasoning_effort_for(model_id)
    local target = model_id and model_id ~= "" and model_id or self:default_model_id()
    if not Provider.contains(self.model_provider, target) then return "" end
    return Provider.resolve_reasoning_effort(self.model_provider, target, self.default_reasoning_effort)
end

local function build_snapshot_kernels(self)
    local kernels = {}
    local default_native_model = self:default_model_id()
    kernels[#kernels + 1] = {
        type = "native",
        display_name = KernelRegistry.display_name("native"),
        authorized = self.model_provider ~= nil,
        auth_mode = self.model_provider and "provider" or "",
        account_label = self.model_provider and "平台模型服务" or "",
        status = self.model_provider and "authorized" or "unauthorized",
        message = self.model_provider and "" or "Agent 管理员尚未配置模型服务",
        capabilities = KernelRegistry.capabilities("native"),
        models = Provider.public(self.model_provider),
        default_model_id = default_native_model,
        busy = false,
        quota_summary = "",
    }
    for _, k in ipairs(CliAuth.KERNELS) do
        local view = CliAuth.view_kernel(self, k)
        local display = KernelRegistry.display_name(k)
        local models = {}
        for _, m in ipairs(view.models or {}) do
            models[#models + 1] = {
                id = m.id,
                name = m.name or m.id,
                image_input = m.image_input == true,
                context_window = m.context_window or 0,
                reasoning_efforts = m.reasoning_efforts or {},
                provider_id = k,
                provider_name = display,
                model_id = m.id,
                web_search = false,
                fast_mode_supported = m.fast_mode_supported == true,
            }
        end
        kernels[#kernels + 1] = {
            type = k,
            display_name = display,
            authorized = view.authorized == true,
            auth_mode = view.auth_mode or "",
            account_label = view.account_label or "",
            status = view.status or "unauthorized",
            message = view.message or "",
            capabilities = KernelRegistry.capabilities(k),
            models = models,
            default_model_id = view.default_model_id or "",
            busy = view.busy == true,
            quota_summary = view.quota_summary or "",
        }
    end
    return kernels
end

local function resolve_external_model_and_effort(
    self,
    kernel_type,
    requested_model_id,
    requested_effort,
    requested_fast_mode
)
    local view = CliAuth.view_kernel(self, kernel_type)
    if view.status == "locked_unconfirmed" then
        return nil, nil, false, error_code.fail, view.message
    end
    if not view.authorized then
        return nil, nil, false, error_code.fail, "请先在设置中完成该外部内核授权"
    end
    local model_id = (type(requested_model_id) == "string" and requested_model_id ~= "")
        and requested_model_id or CliAuth.default_model_id(self, kernel_type)
    local model_entry = nil
    if type(view.models) == "table" and #view.models > 0 then
        model_entry = CliAuth.find_model(self, kernel_type, model_id)
        if not model_entry then
            return nil, nil, false, error_code.invalid_param, "模型不在可选清单中"
        end
    end
    local effort = type(requested_effort) == "string" and requested_effort or ""
    if effort ~= "" then
        if not CliAuth.is_valid_external_effort(effort) then
            return nil, nil, false, error_code.invalid_param, "无效的思考深度"
        end
        if model_entry and type(model_entry.reasoning_efforts) == "table" then
            if #model_entry.reasoning_efforts == 0 then
                effort = ""
            else
                local supported = false
                for _, item in ipairs(model_entry.reasoning_efforts) do
                    if item == effort then
                        supported = true; break
                    end
                end
                if not supported then
                    return nil, nil, false, error_code.invalid_param, "当前模型不支持该思考深度"
                end
            end
        end
    elseif model_entry then
        effort = CliAuth.resolve_external_effort(model_entry, "")
    end
    local fast_mode = requested_fast_mode == true
    if fast_mode and model_entry and model_entry.fast_mode_supported ~= true then
        return nil, nil, false, error_code.invalid_param, "当前模型不支持快速模式"
    end
    return model_id, effort, fast_mode, nil, nil
end

function App:snapshot(cursor)
    cursor = cursor or ""
    local phase, after
    if cursor == "" then
        phase, after = "p", ""
    else
        phase, after = cursor:match("^([ps]):(.*)$")
        if not phase then return nil, "快照分页游标无效" end
    end
    local all_projects = require("agent.projects").list(self)
    local available_by_id = {}
    local available_chat_by_name = {}
    for _, item in ipairs(all_projects) do
        if not item.removed then
            if type(item.id) == "string" and item.id ~= "" then
                available_by_id[item.id] = true
            end
            if (item.scope or "chat") == "chat" and item.cloud_project then
                available_chat_by_name[item.cloud_project] = true
            end
        end
    end
    for _, session in pairs(self.sessions) do
        if type(session.project_id) == "string" and session.project_id ~= "" then
            session.needs_workspace = not available_by_id[session.project_id]
        elseif session.cloud_project then
            session.needs_workspace = not available_chat_by_name[session.cloud_project]
        end
    end
    table.sort(all_projects, function(a, b) return (a.id or "") < (b.id or "") end)

    local session_ids = {}
    for id in pairs(self.sessions) do
        session_ids[#session_ids + 1] = id
    end
    table.sort(session_ids)

    local is_first_page = cursor == ""
    local default_model_id = is_first_page and self:default_model_id() or ""
    local result = {
        user_id = self.identity.user_id,
        username = self.identity.username,
        projects = {},
        chat_sessions = {},
        models = is_first_page and Provider.public(self.model_provider) or {},
        default_model_id = default_model_id,
        permission_model_id = is_first_page
            and (self.model_provider and self.model_provider.permission_model_id or "") or "",
        subagent_model_id = is_first_page
            and (self.model_provider and self.model_provider.subagent_model_id or "") or "",
        next_cursor = "",
        max_message_length = is_first_page and config.max_message_length or 0,
        default_reasoning_effort = is_first_page and self:default_reasoning_effort_for(default_model_id) or "",
        default_context_window = is_first_page and config.llm.default_context_window or 0,
        kernels = is_first_page and build_snapshot_kernels(self) or {},
    }
    local used = encoded_size("skynet.agent.v1.AgentSnapshot", result)
    local count = 0

    if phase == "p" then
        local last_project_id
        for _, item in ipairs(all_projects) do
            local key = item.id or ""
            if key > after or (after == "" and key == "") then
                local item_size = encoded_size("skynet.agent.v1.AgentProject", item) + SNAPSHOT_ENTRY_OVERHEAD
                if count > 0 and used + item_size > SNAPSHOT_FRAME_BUDGET then
                    result.next_cursor = "p:" .. last_project_id
                    return result
                end
                result.projects[#result.projects + 1] = item
                used = used + item_size
                count = count + 1
                last_project_id = key
            end
        end
        phase, after = "s", ""
    end

    local last_session_id
    for _, id in ipairs(session_ids) do
        if id > after then
            local summary = self.sessions[id]:snapshot(0, 0)
            local item_size = encoded_size("skynet.agent.v1.ChatSession", summary) + SNAPSHOT_ENTRY_OVERHEAD
            if count > 0 and used + item_size > SNAPSHOT_FRAME_BUDGET then
                result.next_cursor = "s:" .. (last_session_id or "")
                return result
            end
            result.chat_sessions[#result.chat_sessions + 1] = summary
            used = used + item_size
            count = count + 1
            last_session_id = id
        end
    end

    return result
end

function App:publish(name, args)
    return rpc.send(self.router, "publish", self.identity.username, name, args)
end

---@param args table
---@return table
function App:chat(args)
    if args.session_id and args.session_id ~= "" then
        local session = self.sessions[args.session_id]
        if not session then return failure(error_code.fail, "会话不存在或已经失效") end
        if session.scope == "workbench" and session.workflow_role ~= "planner" then
            return failure(error_code.invalid_param, "工作台自动执行步骤会话不支持手动发送消息或插话")
        end
        if (args.cloud_project or "") ~= "" or (args.project_id or "") ~= "" then
            return failure(error_code.invalid_param, "已有会话的项目已固定")
        end
        if type(args.kernel_type) == "string" and args.kernel_type ~= ""
            and args.kernel_type ~= (session.kernel_type or KernelRegistry.DEFAULT) then
            return failure(error_code.invalid_param, "已有会话的内核已固定")
        end
        return session:send_message(args)
    end
    local ok_kernel, kernel_type = pcall(KernelRegistry.normalize, args.kernel_type)
    if not ok_kernel then
        return failure(error_code.invalid_param, "不支持的 Agent 内核类型")
    end
    local has_attachments = type(args.attachment_paths) == "table" and #args.attachment_paths > 0
    if not AgentSession.valid_text(args.text, has_attachments) then
        return failure(error_code.invalid_param, "消息格式无效或内容过长")
    end
    local model_id, resolved_effort, resolved_fast_mode = nil, "", false
    if kernel_type == KernelRegistry.DEFAULT then
        if not self.model_provider then return failure(error_code.fail, "Agent 管理员尚未配置模型服务") end
        model_id = args.model_id
        if not model_id or model_id == "" then model_id = self:default_model_id() end
        if not Provider.contains(self.model_provider, model_id) then
            return failure(error_code.invalid_param, "模型不在可选清单中")
        end
        local requested_effort = type(args.reasoning_effort) == "string" and args.reasoning_effort or ""
        if requested_effort ~= "" then
            if not Provider.is_valid_reasoning_effort(requested_effort) then
                return failure(error_code.invalid_param, "无效的思考深度")
            end
            if not Provider.supports_reasoning_effort(self.model_provider, model_id, requested_effort) then
                return failure(error_code.invalid_param, "当前模型不支持该思考深度")
            end
        end
        resolved_effort = requested_effort ~= ""
            and requested_effort
            or Provider.resolve_reasoning_effort(self.model_provider, model_id, self.default_reasoning_effort)
    else
        local ext_code, ext_msg
        model_id, resolved_effort, resolved_fast_mode, ext_code, ext_msg = resolve_external_model_and_effort(
            self, kernel_type, args.model_id, args.reasoning_effort, args.fast_mode
        )
        if ext_code then
            return failure(ext_code, ext_msg)
        end
    end
    local project = args.cloud_project ~= "" and args.cloud_project or nil
    local requested_project_id = type(args.project_id) == "string" and args.project_id ~= "" and args.project_id or nil
    if not project and not requested_project_id then
        return failure(error_code.invalid_param, "请选择一个工作项目")
    end
    local Projects = require("agent.projects")
    local found, _, project_item
    if requested_project_id then
        found, _, project_item = pcall(Projects.by_id, self, requested_project_id)
    else
        found, _, project_item = pcall(Projects.cloud, self, project, nil, "chat")
    end
    if not found or not project_item then return failure(error_code.invalid_param, "云端项目不可用，请重新选择") end
    if (project_item.scope or "chat") == "workbench" then
        return failure(error_code.invalid_param, "工作台项目不支持新建普通对话，请通过工作台入口发起规划或任务")
    end
    local ok, session = pcall(
        AgentSession.new,
        AgentSession,
        self,
        model_id,
        nil,
        project_item.cloud_project,
        resolved_effort,
        kernel_type,
        resolved_fast_mode,
        { project_id = project_item.id, scope = "chat" }
    )
    if not ok then
        log.failure("agent.app", "chat 创建 Agent 失败", session)
        return failure(error_code.call_fail, "创建 Agent 失败", true)
    end
    self.sessions[session.id] = session
    table.insert(self.session_order, 1, session.id)
    local result = session:send_message(args)
    if result.ret ~= error_code.succ and #session.messages == 0 and session.sequence == 0 then
        pcall(session.close, session)
        self.sessions[session.id] = nil
        if self.session_order[1] == session.id then
            table.remove(self.session_order, 1)
        end
    end
    return result
end

---@param args table
---@return table
function App:cancel_message(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行任务请通过工作台暂停/取消接口停止")
    end
    return session:cancel_run(args)
end

---@param args table
---@return table
function App:cancel_task(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行任务请通过工作台暂停/取消接口停止")
    end
    return session:cancel_task(args)
end

---@param args table
---@return table
function App:answer_question(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行步骤不支持手动回答提问")
    end
    return session:answer_question(args)
end

---@param args table
---@return table
function App:set_session_model(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行步骤会话不支持手动切换模型")
    end
    return session:set_model(args.model_id, args.reasoning_effort, args.fast_mode)
end

---@param args table
---@return table
function App:update_session(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    return session:update_meta(args)
end

---@param raw_title string?
---@return string
local function make_fork_title(raw_title)
    local base = type(raw_title) == "string" and (raw_title:match("^%s*(.-)%s*$") or "") or ""
    if base == "" then base = "会话" end
    local suffix = "（分支）"
    if #base >= #suffix and base:sub(- #suffix) == suffix then
        return base
    end
    local max_chars = 64 - (utf8.len(suffix) or 4)
    local char_len = utf8.len(base)
    if char_len and char_len > max_chars then
        local cut = utf8.offset(base, max_chars + 1)
        if cut then base = base:sub(1, cut - 1) end
    end
    local max_bytes = 255 - #suffix
    if #base > max_bytes then
        base = require("agent.tools").utf8_prefix(base, max_bytes)
    end
    return base .. suffix
end

---@param args table
---@return table
function App:fork_session(args)
    local parent = self.sessions[args.session_id]
    if not parent then return failure(error_code.fail, "会话不存在或已经失效") end
    if parent.storage_failed then
        return failure(error_code.fail, "会话写入状态未确认，无法分叉")
    end
    if parent.needs_workspace then
        return failure(error_code.fail, "原项目目录不可用，请先重建项目目录")
    end
    if parent.run then
        return failure(error_code.server_busy, "当前会话有任务正在执行，请等待完成或停止后再分叉", true)
    end
    if parent.scope == "workbench" then
        return failure(error_code.invalid_param, "工作台会话不支持分叉")
    end
    local parent_kernel = parent.kernel_type or KernelRegistry.DEFAULT
    if not KernelRegistry.capabilities(parent_kernel).supports_fork then
        return failure(error_code.invalid_param, "当前会话内核不支持分叉")
    end
    local anchor_message_id = type(args.anchor_message_id) == "string" and args.anchor_message_id or ""
    if anchor_message_id == "" then
        return failure(error_code.invalid_param, "缺少分叉锚点消息标识")
    end
    local mode = type(args.mode) == "string" and args.mode ~= "" and args.mode or "after"
    if mode ~= "after" and mode ~= "before" then
        return failure(error_code.invalid_param, "无效的分叉模式")
    end

    local Store = require("agent.persistence")
    local ok_loc, cutoff_seq, loc_err = pcall(
        Store.locate_fork_cutoff,
        self.identity.user_id,
        parent.id,
        anchor_message_id,
        mode,
        { allow_valid_prefix = parent.read_only == true }
    )
    if not ok_loc then
        log.failure("agent.app", "fork locate_cutoff session=" .. parent.id, cutoff_seq)
        return failure(error_code.call_fail, "读取会话历史失败，请稍后重试", true)
    end
    if not cutoff_seq then
        return failure(error_code.invalid_param, loc_err or "无法从所选位置分叉")
    end

    local crypt = require("skynet.crypt")
    local skynet = require("skynet")
    local dst_session_id = string.format("session-%s-%s", crypt.hexencode(crypt.randomkey()), tostring(skynet.genid()))
    local fork_time_ms = os.time() * 1000
    local inherit_model_id
    local inherit_effort
    if parent_kernel == KernelRegistry.DEFAULT then
        inherit_model_id = (self.model_provider and Provider.contains(self.model_provider, parent.model_id))
            and parent.model_id or nil
        inherit_effort = inherit_model_id and parent:effective_reasoning_effort() or nil
    else
        local view = CliAuth.view_kernel(self, parent_kernel)
        local has_catalog = type(view.models) == "table" and #view.models > 0
        if not has_catalog or CliAuth.find_model(self, parent_kernel, parent.model_id) then
            inherit_model_id = parent.model_id ~= "" and parent.model_id or nil
            inherit_effort = inherit_model_id and (parent.reasoning_effort or "") or nil
        end
    end
    if self.closed then
        return failure(error_code.server_busy, "应用服务已下线", true)
    end
    local ok_fork, forked = pcall(Store.fork_session, self, parent.id, dst_session_id, cutoff_seq, {
        title = make_fork_title(parent.title),
        forked_from = {
            session_id = parent.id,
            title = parent.title or "会话",
            message_id = anchor_message_id,
        },
        updated_at = fork_time_ms,
        kernel_type = parent_kernel,
        model_id = inherit_model_id,
        reasoning_effort = inherit_effort,
    })
    if not ok_fork then
        log.failure("agent.app", "fork_session src=" .. parent.id .. " dst=" .. dst_session_id, forked)
        return failure(error_code.call_fail, "创建会话分支未确认，请重试", true)
    end

    self.sessions[forked.id] = forked
    table.insert(self.session_order, 1, forked.id)
    table.sort(self.session_order, function(a, b)
        local sa, sb = self.sessions[a], self.sessions[b]
        if (sa.pinned == true) ~= (sb.pinned == true) then
            return sa.pinned == true
        end
        local x, y = sa.updated_at, sb.updated_at
        return x > y or x == y and a < b
    end)
    local snap = forked:snapshot()
    self:publish("AgentSessionUpdatedNtf", { chat_session = snap })
    return { ret = error_code.succ, chat_session = snap }
end

---@param args table
---@return table
function App:cancel_steer(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行步骤会话不支持手动管理插话")
    end
    return session:cancel_steer(args)
end

---@param args table
---@return table
function App:edit_steer(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" and session.workflow_role ~= "planner" then
        return failure(error_code.invalid_param, "工作台自动执行步骤会话不支持手动管理插话")
    end
    return session:edit_steer(args)
end

---@param args table
---@return table
function App:rewind_session(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" then
        return failure(error_code.invalid_param, "工作台会话不支持原地回退重发")
    end
    return session:rewind_and_resend(args)
end

---@param args table
---@return table
function App:rollback_workspace(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    if session.scope == "workbench" then
        return failure(error_code.invalid_param, "工作台项目禁止普通会话回滚，请通过工作台正式入口操作")
    end
    return session:rollback_workspace(
        args.checkpoint_id,
        args.expected_tree_id,
        { require_expected_tree = true }
    )
end

function App:close()
    pcall(CliAuth.close, self)
    if next(self.active_streams) then
        require("agent.files_http").abort_all_streams(nil, self)
    end
    local succeeded = true
    for id, session in pairs(self.sessions) do
        local ok, err = pcall(session.close, session)
        if not ok then
            log.failure("agent.app", "close session=" .. id, err)
            succeeded = false
        end
    end
    return succeeded
end

local needs_provider = {
    AgentSnapshotReq = true,
    AgentChatReq = true,
    AgentSessionForkReq = true,
    AgentSessionRewindReq = true,
    AgentSessionModelSetReq = true,
    AgentPreferenceSetReq = true,
    AgentWorkflowProjectCreateReq = true,
    AgentWorkflowProjectUpdateReq = true,
    AgentWorkflowPlannerOpenReq = true,
    AgentWorkflowTaskApproveReq = true,
    AgentWorkflowTaskResumeReq = true,
    AgentWorkflowTaskConfirmStartReq = true,
    AgentWorkflowTaskRejectAcceptanceReq = true,
    AgentWorkflowTaskRecoverNeedsHumanReq = true,
}

function App:handle_request(name, args, administrator)
    local method = assert(handler.REQUEST[name], "未知 Agent 请求")
    local first_history = name == "AgentSessionHistoryReq" and not self.model_provider_loaded
    if first_history or needs_provider[name]
        or administrator and (name == "AgentModelProviderGetReq"
            or name == "AgentModelProviderSetReq"
            or name == "AgentModelProviderFetchModelsReq") then
        local ok, doc = pcall(require("agent.persistence").model_provider)
        if not ok then
            log.failure("agent.model_provider", "load request=" .. name, doc)
            return { ret = error_code.call_fail, error = { message = "模型服务配置读取失败，请重试", retryable = true } }
        end
        self.model_provider = doc
        self.model_provider_loaded = true
        if self.closed then
            return failure(error_code.server_busy, "应用服务已下线", true)
        end
    end
    return method(self, args, administrator == true)
end

return App
