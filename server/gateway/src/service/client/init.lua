local User = require("client.user")
local class = require("class")
local rpc = require("rpc")
local skynet = require("skynet")
local log = require("log")
local error_code = require("error_code")
local usernames = require("username")
local Frame = require("network.frame")
local Protocol = require("network.protocol")
local pools = require("etc.cfg").agent_gateway.instance

local function registered_source(pool, address)
    for index = 1, pools[pool] do
        if skynet.localname("." .. pool .. "_" .. index) == address then return true end
    end
    return false
end

---@class client.Connection
---@field user client.User
---@field websocket integer
---@field logind integer
---@field targets table<string, string>
---@field session string
---@field agent boolean

---@class client.Service
---@field users table<string, client.User>
---@field connections table<string, client.Connection>
---@field apps table<string, table>
---@field cursors table<string, { generation: string, cursor: integer }>
---@field revision integer
---@field center integer?
---@field codec network.Protocol
local ClientService = class()

ClientService.commands = {
    open = true,
    handle_request = true,
    disconnect = true,
    publish = true,
    sync_routes = true,
    user_management_changed = true,
    session_expired = true,
}
ClientService.initializing_commands = { sync_routes = true }
ClientService.closing_commands = { disconnect = true }

function ClientService:ctor()
    self.users = {}
    self.connections = {}
    self.cursors = {}
    self.apps = {}
    self.revision = 0
    self.center = nil
    self.codec = Protocol:new()
end

function ClientService:sync_routes(context, snapshot)
    assert(context.source == self.center, "应用目录来源无效")
    if snapshot.revision <= self.revision then return true end
    local apps, changes = {}, {}
    for _, definition in ipairs(snapshot.apps) do
        local id = definition.app_id
        assert(not apps[id] and Frame.valid_app(id), "应用目录无效")
        apps[id] = definition
        local previous = self.apps[id]
        if not previous or previous.enabled ~= definition.enabled or previous.transition ~= definition.transition then
            changes[#changes + 1] = definition.notification
        end
    end
    for id, previous in pairs(self.apps) do
        if not apps[id] then
            changes[#changes + 1] = previous.offline_notification
        end
    end
    self.apps, self.revision = apps, snapshot.revision
    for id, state in pairs(self.connections) do
        for app, generation in pairs(state.targets) do
            local current = apps[app] and apps[app].generation
            if current and current ~= generation then state.targets[app] = nil end
        end
        for _, notification in ipairs(changes) do
            rpc.send(state.websocket, "send_response", id, 0, "app-center", Frame.notification, notification)
        end
    end
    return true
end

function ClientService:init()
    self.codec:init("user-management")
    self.center = assert(skynet.localname(".app_routes"))
    local code, snapshot = rpc.call(self.center, "subscribe")
    assert(code == error_code.succ and snapshot, "获取应用路由失败")
    self:sync_routes({ source = self.center }, snapshot)
    log.info("client", "init", "应用路由已加载")
end

function ClientService:open(context, id, websocket_address, identity, session, agent)
    if not registered_source("logind", context.source) or not registered_source("websocket", websocket_address) then
        log.failure("client", "open", "登录或连接服务来源无效")
        return nil
    end
    assert(not self.connections[id], "连接已经绑定 client 服务")
    local name = identity.username
    if not name or usernames.normalize(name) ~= name or type(identity.user_id) ~= "string" then return nil end
    local user = self.users[name]
    if not user then
        user = User:new(identity)
        self.users[name] = user
    end
    assert(user.identity.user_id == identity.user_id, "登录身份与当前连接不一致")
    local state = {
        user = user,
        websocket = websocket_address,
        logind = context.source,
        targets = {},
        session = session,
        agent = agent == true,
    }
    user.connections[id] = state
    self.connections[id] = state
    return user.identity
end

local PLATFORM_REQUESTS = {
    UserManagementSelfReq = true,
    UserManagementListReq = true,
    UserManagementCreateReq = true,
    UserManagementSetSystemRoleReq = true,
    UserManagementSetAppAdminReq = true,
    UserManagementRegistrationReq = true,
    UserManagementSetRegistrationReq = true,
}

function ClientService:_platform(state, id, message_id, app_id, body)
    local ok, name, args = pcall(self.codec.decode_body, self.codec, body, "Req")
    if not ok or not (app_id == "user-management" and PLATFORM_REQUESTS[name]
            or app_id == "login" and (name == "LoginAgentTicketReq" or name == "LoginLogoutReq")) then
        if app_id == "login" then
            rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, "连接已登录")
        else
            rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.routing_error,
                string.char(error_code.invalid_param) .. "未知用户管理请求")
        end
        return
    end
    local code, response = rpc.call_timeout(800, ".user_manager", "platform_request", state.session, name, args)
    if self.connections[id] ~= state then return end
    if code ~= error_code.succ or not response then
        response = { ret = error_code.call_fail, error = { message = "用户管理操作未确认，请刷新后重试", retryable = true } }
    end
    local result = self.codec:encode_body(name:gsub("Req$", "Res"), response)
    if name == "LoginLogoutReq" and response.ret == error_code.succ then
        rpc.call(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
        self:_close_session(state.user, state.session, "已退出登录")
        return
    end
    rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
end

function ClientService:handle_request(context, id, message_id, app_id, body)
    local state = self.connections[id]
    if not state or context.source ~= state.websocket then return end
    local function failed(code, reason)
        rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.routing_error,
            string.char(code) .. reason)
    end
    if state.agent and app_id ~= "agent" then
        return failed(error_code.invalid_param, "Agent 专用连接不能访问其他应用")
    end
    if app_id == "login" or app_id == "user-management" then
        return self:_platform(state, id, message_id, app_id, body)
    end
    local app = self.apps[app_id]
    if not app then return failed(error_code.invalid_param, "未知应用") end
    local draining = app.transition == "disabling" or app.transition == "disable_failed"
    if not app.address or (not app.enabled and not (draining and state.targets[app_id] == app.generation)) then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    local session_code, active, administrator = rpc.call(".user_manager", "session", state.session, app_id)
    if self.connections[id] ~= state then return end
    if session_code ~= error_code.succ then return failed(error_code.call_fail, "无法确认应用权限") end
    if not active then
        rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, "登录会话已过期，请重新登录")
        return
    end
    local identity = state.user.identity
    local request_identity = {
        username = identity.username,
        user_id = identity.user_id,
        administrator = administrator ==
            true
    }
    state.targets[app_id] = app.generation
    local code, result
    if app_id == "app-center" then
        code, result = rpc.call_no_timeout(app.address, "request", app.generation, request_identity, id, body)
    else
        code, result = rpc.call(app.address, "request", app.key, app.generation, request_identity, id, body, draining)
    end
    if self.connections[id] ~= state then return end
    local current = self.apps[app_id]
    if state.targets[app_id] ~= app.generation or not current or current.generation ~= app.generation then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    if code ~= error_code.succ or type(result) ~= "string" then return failed(error_code.call_fail, "应用请求失败") end
    rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
end

function ClientService:user_management_changed(context, username)
    assert(context.source == skynet.localname(".user_manager"), "权限通知来源无效")
    local user = self.users[username]
    if not user then return end
    local body = self.codec:encode_body("UserManagementChangedNtf", {})
    for id, state in pairs(user.connections) do
        rpc.send(state.websocket, "send_response", id, 0, "user-management", Frame.notification, body)
    end
end

function ClientService:_close_session(user, token, reason)
    for id, state in pairs(user.connections) do
        if state.session == token then
            rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, reason)
        end
    end
end

function ClientService:session_expired(context, username, token)
    assert(context.source == skynet.localname(".user_manager"), "会话通知来源无效")
    local user = self.users[username]
    if user then self:_close_session(user, token, "登录会话已过期，请重新登录") end
end

function ClientService:publish(context, app_id, generation, username, body, connection_id, cursor)
    assert(context.source == self.center, "应用通知来源无效")
    local app = self.apps[app_id]
    if not app or app.generation ~= generation then return false end
    local last = self.cursors[app_id]
    if last and last.generation == generation and cursor <= last.cursor then return true end
    self.cursors[app_id] = { generation = generation, cursor = cursor }
    local user = self.users[username]
    if not user then return true end
    for id, state in pairs(user.connections) do
        if state.targets[app_id] == generation and (not connection_id or id == connection_id) then
            rpc.send(state.websocket, "send_response", id, 0, app_id, Frame.notification, body)
        end
    end
    return true
end

function ClientService:disconnect(context, id)
    local state = self.connections[id]
    if not state or (context.source ~= state.websocket and context.source ~= state.logind) then return end
    self.connections[id] = nil
    state.user.connections[id] = nil
    for app_id, generation in pairs(state.targets) do
        local app = self.apps[app_id]
        if app_id ~= "app-center" and app and app.address and app.generation == generation then
            rpc.send(app.address, "disconnect", app.key, generation, state.user.identity, id)
        end
    end
end

return ClientService
