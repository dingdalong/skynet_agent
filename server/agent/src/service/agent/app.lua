local class = require("class")
local rpc = require("rpc")
local AgentSession = require("agent.session")
local log = require("log")
local error_code = require("error_code")
local handler = require("agent.handler")
local Provider = require("agent.model_provider")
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
    local available = {}
    for _, item in ipairs(all_projects) do
        if not item.removed then available[item.cloud_project] = true end
    end
    for _, session in pairs(self.sessions) do
        if session.cloud_project then session.needs_workspace = not available[session.cloud_project] end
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
        next_cursor = "",
        max_message_length = is_first_page and config.max_message_length or 0,
        default_reasoning_effort = is_first_page and self:default_reasoning_effort_for(default_model_id) or "",
        default_context_window = is_first_page and config.llm.default_context_window or 0,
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
        if (args.cloud_project or "") ~= "" or (args.project_id or "") ~= "" then
            return failure(error_code.invalid_param, "已有会话的项目已固定")
        end
        return session:send_message(args)
    end
    local has_attachments = type(args.attachment_paths) == "table" and #args.attachment_paths > 0
    if not AgentSession.valid_text(args.text, has_attachments) then
        return failure(error_code.invalid_param, "消息格式无效或内容过长")
    end
    if not self.model_provider then return failure(error_code.fail, "Agent 管理员尚未配置模型服务") end
    local model_id = args.model_id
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
    local resolved_effort = requested_effort ~= ""
        and requested_effort
        or Provider.resolve_reasoning_effort(self.model_provider, model_id, self.default_reasoning_effort)
    local project = args.cloud_project ~= "" and args.cloud_project or nil
    if not project then
        return failure(error_code.invalid_param, "请选择一个工作项目")
    end
    local found = pcall(require("agent.projects").cloud, self, project, args.project_id)
    if not found then return failure(error_code.invalid_param, "云端项目不可用，请重新选择") end
    local ok, session = pcall(AgentSession.new, AgentSession, self, model_id, nil, project, resolved_effort)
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
    return session:cancel_run(args)
end

---@param args table
---@return table
function App:answer_question(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    return session:answer_question(args)
end

---@param args table
---@return table
function App:set_session_model(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    return session:set_model(args.model_id, args.reasoning_effort)
end

---@param args table
---@return table
function App:update_session(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    return session:update_meta(args)
end

function App:close()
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
    AgentSessionModelSetReq = true,
    AgentPreferenceSetReq = true,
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
