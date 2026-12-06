local class = require("class")
local rpc = require("rpc")
local AgentSession = require("agent.session")
local log = require("log")
local error_code = require("error_code")
local handler = require("agent.handler")
local Provider = require("agent.model_provider")

---@class agent.App
---@field model_provider agent.ModelProvider?
---@field model_provider_loaded boolean
---@field default_model string? 用户偏好
---@field tool_registry agent.ToolRegistry
---@field identity table
---@field router integer
---@field project_catalog table
---@field pending_runs table<agent.Run, boolean>
---@field sessions table<string, agent.session.AgentSession>
---@field session_order string[]
---@field prompt_templates agent.PromptTemplates
---@field closed boolean
local App = class()

local function failure(code, message, retryable)
    log.info("agent.app", "request", "拒绝请求 code=%d reason=%s", code, message)
    return { ret = code, error = { message = message, retryable = retryable or false } }
end

function App:ctor(identity, router, templates, tool_registry)
    self.tool_registry = tool_registry
    self.identity = { user_id = identity.user_id, username = identity.username }
    self.router = router
    self.project_catalog = { records = {} }
    self.default_model = nil
    self.model_provider = nil
    self.model_provider_loaded = false
    self.pending_runs = {}
    self.sessions = {}
    self.session_order = {}
    self.prompt_templates = templates
    self.closed = false
end

function App:default_model_id()
    if Provider.contains(self.model_provider, self.default_model) then return self.default_model end
    return self.model_provider and self.model_provider.default_model_id or ""
end

function App:snapshot()
    local projects = require("agent.projects").list(self)
    local available = {}
    for _, item in ipairs(projects) do
        if not item.removed then available[item.cloud_project] = true end
    end
    for _, session in pairs(self.sessions) do
        if session.cloud_project then session.needs_workspace = not available[session.cloud_project] end
    end
    local chat_sessions = {}
    for _, id in ipairs(self.session_order) do
        chat_sessions[#chat_sessions + 1] = self.sessions[id]:snapshot(0, 0)
    end
    return {
        user_id = self.identity.user_id,
        username = self.identity.username,
        projects = projects,
        chat_sessions = chat_sessions,
        models = Provider.public(self.model_provider),
        default_model_id = self:default_model_id(),
        permission_model_id = self.model_provider and self.model_provider.permission_model_id or "",
    }
end

function App:publish(name, args, id)
    return rpc.send(self.router, "publish", self.identity.username, name, args, id)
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
    if not AgentSession.valid_text(args.text) then
        return failure(error_code.invalid_param, "消息格式无效或内容过长")
    end
    if not self.model_provider then return failure(error_code.fail, "Agent 管理员尚未配置模型服务") end
    local model_id = args.model_id
    if not model_id or model_id == "" then model_id = self:default_model_id() end
    if not Provider.contains(self.model_provider, model_id) then
        return failure(error_code.invalid_param, "模型不在可选清单中")
    end
    local project = args.cloud_project ~= "" and args.cloud_project or nil
    if not project then
        return failure(error_code.invalid_param, "请选择一个工作项目")
    end
    local found = pcall(require("agent.projects").cloud, self, project, args.project_id)
    if not found then return failure(error_code.invalid_param, "云端项目不可用，请重新选择") end
    local ok, session = pcall(AgentSession.new, AgentSession, self, model_id, nil, project)
    if not ok then
        log.failure("agent.app", "chat 创建 Agent 失败", session)
        return failure(error_code.call_fail, "创建 Agent 失败", true)
    end
    self.sessions[session.id] = session
    table.insert(self.session_order, 1, session.id)
    return session:send_message(args)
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
function App:set_session_model(args)
    local session = self.sessions[args.session_id]
    if not session then return failure(error_code.fail, "会话不存在或已经失效") end
    return session:set_model(args.model_id)
end

function App:close()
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

function App:handle_request(id, name, args, administrator)
    local method = assert(handler.REQUEST[name], "未知 Agent 请求")
    local first_history = name == "AgentSessionHistoryReq" and not self.model_provider_loaded
    if first_history or needs_provider[name]
        or administrator and (name == "AgentModelProviderGetReq" or name == "AgentModelProviderSetReq") then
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
    return method(self, args, id, administrator == true)
end

return App
