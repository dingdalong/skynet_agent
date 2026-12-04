local class = require("class")
local rpc = require("rpc")
local Chat = require("agent.chat")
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
---@field connections table<string, table>
---@field pending_runs table<agent.Run, boolean>
---@field chat agent.Chat
local App = class()

function App:ctor(identity, router, templates, tool_registry)
    self.tool_registry = tool_registry
    self.identity = { user_id = identity.user_id, username = identity.username }
    self.router = router
    self.connections = {}
    self.project_catalog = { records = {} }
    self.default_model = nil
    self.model_provider = nil
    self.model_provider_loaded = false
    self.blocked_settings = {}
    self.legacy_settings = {}
    self.pending_runs = {}
    self.chat = Chat:new(self, templates, self.pending_runs)
end

function App:default_model_id()
    if Provider.contains(self.model_provider, self.default_model) then return self.default_model end
    return self.model_provider and self.model_provider.default_model_id or ""
end

function App:snapshot()
    local projects = require("agent.projects").names(self)
    local available = {}
    for _, name in ipairs(projects) do available[name] = true end
    for _, session in pairs(self.chat.sessions) do
        if session.cloud_project then session.needs_workspace = not available[session.cloud_project] end
    end
    return {
        user_id = self.identity.user_id,
        username = self.identity.username,
        cloud_projects = projects,
        projects = require("agent.projects").list(self, projects),
        chat_sessions = self.chat:snapshot(),
        models = Provider.public(self.model_provider),
        default_model_id = self:default_model_id(),
        permission_model_id = self.model_provider and self.model_provider.permission_model_id or "",
    }
end

function App:publish(name, args, id)
    return rpc.send(self.router, "publish", self.identity.username, name, args, id)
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
    if first_history or needs_provider[name] or administrator and (name == "AgentModelProviderGetReq" or name == "AgentModelProviderSetReq") then
        local ok, doc = pcall(require("agent.persistence").model_provider)
        if not ok then
            log.failure("agent.model_provider", "load request=" .. name, doc)
            return { ret = error_code.call_fail, error = { message = "模型服务配置读取失败，请重试", retryable = true } }
        end
        self.model_provider = doc
        self.model_provider_loaded = true
    end
    local connection = self.connections[id]
    if not connection then
        connection = { id = id }
        self.connections[id] = connection
    end
    return method(self, args, connection, administrator == true)
end

function App:disconnect(id)
    self.connections[id] = nil
end

return App
