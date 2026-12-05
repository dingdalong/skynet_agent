local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local cluster = require("skynet.cluster")
local crypt = require("skynet.crypt")
local nodes = require("network.nodes")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")
local usernames = require("username")
local Frame = require("network.frame")
local Protocol = require("network.protocol")

local PERSISTENT_SLIDING_SECONDS = 7 * 24 * 60 * 60
local TOUCH_FLUSH_TICKS = 3600 * 100
local TOUCH_URGENT_WINDOW_SECONDS = 2 * 3600

local PLATFORM_REQUESTS = {
    UserManagementSelfReq = true,
    UserManagementListReq = true,
    UserManagementCreateReq = true,
    UserManagementSetSystemRoleReq = true,
    UserManagementSetAppAdminReq = true,
    UserManagementRegistrationReq = true,
    UserManagementSetRegistrationReq = true,
}

---@class router.Connection
---@field id string 连接 ID
---@field username string 所属用户名
---@field websocket integer 承载该连接的 websocket 服务地址
---@field targets table<string, string> 已访问应用的代次绑定
---@field session string 会话 ID
---@field persistent boolean 是否为持久化会话
---@field last_used_at integer 本地记录的最近活跃时间戳（Unix 秒）
---@field expires_at integer 当前滑动过期时间戳（Unix 秒）
---@field last_reported_expires integer 上次上报给 user_manager 的滑动过期时间
---@field absolute_expires_at integer 绝对过期上限时间戳（Unix 秒）
---@field agent boolean 是否为 Agent 专用连接

---@class router.UserState
---@field identity { user_id: string, username: string }
---@field permissions { system_role: string, app_admin_ids: string[]? }?
---@field connections table<string, router.Connection>

---@class router.Service
---@field users table<string, router.UserState> 按 username 隔离的用户连接与本地权限状态
---@field apps table<string, table> 应用路由表
---@field proxies table<string, { endpoint: string, address: integer }> 按 (app_id, endpoint) 缓存的集群代理
---@field pending_touches table<string, integer> 待每小时批量异步刷盘的活跃会话 ID -> 最近活跃秒数
---@field center integer? App Center 集群代理
---@field key string? 集群共享密钥
---@field boot string? 本次 Gateway 启动代次
---@field epoch string? App Center 当前纪元
---@field version integer 已安装的路由快照版本号
---@field refresh boolean 是否存在未建连应用需在下次目录心跳重拉
---@field closed boolean 节点是否已进入关闭状态
---@field apply_queue function 串行应用路由快照的队列
---@field codec network.Protocol 用户管理与登录平台协议编解码器
local Router = class()

Router.commands = {
    open = true,
    handle_request = true,
    disconnect = true,
    update = true,
    publish = true,
    user_permissions_changed = true,
    session_expired = true,
}
Router.closing_commands = { disconnect = true }

local function is_app_admin(permissions, app_id)
    if not permissions then return false end
    if permissions.system_role == "super_admin" then return true end
    for _, granted in ipairs(permissions.app_admin_ids or {}) do
        if granted == app_id then return true end
    end
    return false
end

function Router:ctor()
    self.users = {}
    self.apps = {}
    self.proxies = {}
    self.pending_touches = {}
    self.center = nil
    self.key = nil
    self.boot = nil
    self.epoch = nil
    self.version = 0
    self.refresh = false
    self.closed = false
    self.apply_queue = queue()
    self.codec = Protocol:new()
end

function Router:_resolve_proxy(id, endpoint)
    local cached = self.proxies[id]
    if cached and cached.endpoint == endpoint then
        return true, cached.address
    end
    local ok, address = pcall(nodes.application, id, endpoint)
    if ok then
        self.proxies[id] = { endpoint = endpoint, address = address }
        return true, address
    end
    self.proxies[id] = nil
    return false
end

function Router:_install(snapshot)
    if self.epoch == snapshot.epoch and (self.version > snapshot.revision
            or self.version == snapshot.revision and not self.refresh) then
        return true
    end
    local apps, changes, refresh = {}, {}, false
    for _, definition in ipairs(snapshot.apps) do
        local id = definition.app_id
        assert(not apps[id] and Frame.valid_app(id), "应用目录无效")
        local app = table.copy(definition)
        if id ~= "app-center" then
            if app.endpoint then
                local ok, address = self:_resolve_proxy(id, app.endpoint)
                if ok then
                    app.address = address
                else
                    app.enabled, app.notification, refresh = false, app.offline_notification, true
                end
            else
                self.proxies[id] = nil
            end
        end
        apps[id] = app
        local previous = self.apps[id]
        if not previous or previous.enabled ~= app.enabled or previous.transition ~= app.transition then
            changes[#changes + 1] = app.notification
        end
    end
    for id, previous in pairs(self.apps) do
        if not apps[id] then
            self.proxies[id] = nil
            changes[#changes + 1] = previous.offline_notification
        end
    end
    self.apps, self.epoch, self.version, self.refresh = apps, snapshot.epoch, snapshot.revision, refresh
    for _, user in pairs(self.users) do
        for id, state in pairs(user.connections) do
            for app_id, generation in pairs(state.targets) do
                local current = apps[app_id] and apps[app_id].generation
                if current and current ~= generation then state.targets[app_id] = nil end
            end
            for _, notification in ipairs(changes) do
                rpc.send(state.websocket, "send_response", id, 0, "app-center", Frame.notification, notification)
            end
        end
    end
    return true
end

function Router:_apply(snapshot)
    return self.apply_queue(self._install, self, snapshot)
end

function Router:_flush_touches()
    local batch = {}
    for session_id, last_used_at in pairs(self.pending_touches) do
        batch[#batch + 1] = { id = session_id, last_used_at = last_used_at }
    end
    if #batch == 0 then return end
    self.pending_touches = {}
    rpc.send(".user_manager", "touch_sessions", batch)
end

function Router:init()
    self.codec:init("user-management")
    self.key, self.boot = nodes.key(), crypt.hexencode(crypt.randomkey())
    cluster.register("gateway")
    local deadline = skynet.now() + 1500
    local snapshot
    repeat
        local ok, address = pcall(cluster.proxy, "center", "@center")
        if ok then
            self.center = address
            local code, directory = rpc.call(self.center, "directory", self.key, self.boot)
            if code == error_code.succ then snapshot = directory end
        end
        if not snapshot then skynet.sleep(20) end
    until snapshot or skynet.now() >= deadline
    assert(snapshot, "应用目录未就绪")
    self:_apply(snapshot)
    skynet.fork(function()
        while not self.closed do
            skynet.sleep(100)
            if self.closed then break end
            local epoch = self.epoch
            local revision = self.refresh and 0 or self.version
            local result, next_snapshot = rpc.call(self.center, "directory", self.key, self.boot, epoch, revision)
            if result == error_code.succ and next_snapshot and epoch == self.epoch then
                self:_apply(next_snapshot)
            end
        end
    end)
    skynet.fork(function()
        while not self.closed do
            skynet.sleep(TOUCH_FLUSH_TICKS)
            if self.closed then break end
            self:_flush_touches()
        end
    end)
    log.info("router", "init", "网关路由已就绪")
end

function Router:close()
    self.closed = true
    self:_flush_touches()
    return true
end

function Router:update(_, key, boot, snapshot)
    assert(key == self.key and boot == self.boot)
    if self.epoch ~= snapshot.epoch then return false end
    return self:_apply(snapshot)
end

function Router:open(_, username, id, websocket_address, identity, session_info)
    if type(username) ~= "string" or usernames.normalize(username) ~= username
        or type(identity) ~= "table" or identity.username ~= username
        or type(identity.user_id) ~= "string"
        or type(session_info) ~= "table" or type(session_info.session) ~= "string"
        or math.type(websocket_address) ~= "integer" or websocket_address <= 0
    then
        return nil
    end
    local user = self.users[username]
    if not user then
        user = {
            identity = { username = identity.username, user_id = identity.user_id },
            permissions = session_info.permissions,
            connections = {},
        }
        self.users[username] = user
    else
        assert(user.identity.user_id == identity.user_id, "登录身份与当前连接不一致")
        if session_info.permissions then user.permissions = session_info.permissions end
    end
    assert(not user.connections[id], "连接已经绑定路由")
    local now = os.time()
    local expires_at = session_info.expires_at or (now + PERSISTENT_SLIDING_SECONDS)
    local absolute_expires_at = session_info.absolute_expires_at or expires_at
    user.connections[id] = {
        id = id,
        username = username,
        websocket = websocket_address,
        targets = {},
        session = session_info.session,
        persistent = session_info.persistent == true,
        last_used_at = now,
        expires_at = expires_at,
        last_reported_expires = expires_at,
        absolute_expires_at = absolute_expires_at,
        agent = session_info.agent == true,
    }
    return user.identity
end

function Router:_close_session(user, session_id, reason)
    for id, state in pairs(user.connections) do
        if state.session == session_id then
            rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, reason)
        end
    end
end

function Router:_platform(user, state, id, message_id, app_id, body)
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
    if self.users[user.identity.username] ~= user or user.connections[id] ~= state then return end
    if code ~= error_code.succ or not response then
        response = { ret = error_code.call_fail, error = { message = "用户管理操作未确认，请刷新后重试", retryable = true } }
    end
    local result = self.codec:encode_body(name:gsub("Req$", "Res"), response)
    if name == "LoginLogoutReq" and response.ret == error_code.succ then
        rpc.call(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
        self:_close_session(user, state.session, "已退出登录")
        return
    end
    rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
end

function Router:handle_request(context, username, id, message_id, app_id, body)
    local user = self.users[username]
    local state = user and user.connections[id]
    if not state or context.source ~= state.websocket then return end
    local now = os.time()
    if now >= state.expires_at or now >= state.absolute_expires_at then
        rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, "登录会话已过期，请重新登录")
        return
    end
    if state.persistent and now > state.last_used_at then
        state.last_used_at = now
        state.expires_at = math.min(now + PERSISTENT_SLIDING_SECONDS, state.absolute_expires_at)
        self.pending_touches[state.session] = math.max(self.pending_touches[state.session] or 0, now)
        if state.last_reported_expires - now < TOUCH_URGENT_WINDOW_SECONDS then
            state.last_reported_expires = state.expires_at
            self:_flush_touches()
        end
    end
    local function failed(code, reason)
        rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.routing_error,
            string.char(code) .. reason)
    end
    if state.agent and app_id ~= "agent" then
        return failed(error_code.invalid_param, "Agent 专用连接不能访问其他应用")
    end
    if app_id == "login" or app_id == "user-management" then
        return self:_platform(user, state, id, message_id, app_id, body)
    end
    local app = self.apps[app_id]
    if not app then return failed(error_code.invalid_param, "未知应用") end
    local draining = app.transition == "disabling" or app.transition == "disable_failed"
    local has_target = app_id == "app-center" and self.center ~= nil or app.address ~= nil
    if not has_target or (not app.enabled and not (draining and state.targets[app_id] == app.generation)) then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    local request_identity = {
        username = user.identity.username,
        user_id = user.identity.user_id,
        administrator = is_app_admin(user.permissions, app_id),
    }
    state.targets[app_id] = app.generation
    local code, result
    if app_id == "app-center" then
        code, result = rpc.call_no_timeout(self.center, "request", self.key, self.boot,
            app.generation, request_identity, id, body)
    else
        code, result = rpc.call(app.address, "request", app.key, app.generation, request_identity, id, body, draining)
    end
    if self.users[username] ~= user or user.connections[id] ~= state then return end
    local current = self.apps[app_id]
    if state.targets[app_id] ~= app.generation or not current or current.generation ~= app.generation then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    if code ~= error_code.succ or type(result) ~= "string" then
        return failed(error_code.call_fail, "应用请求失败")
    end
    rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
end

function Router:user_permissions_changed(_, username, permissions)
    local user = self.users[username]
    if not user then return end
    if permissions then user.permissions = permissions end
    local body = self.codec:encode_body("UserManagementChangedNtf", {})
    for id, state in pairs(user.connections) do
        rpc.send(state.websocket, "send_response", id, 0, "user-management", Frame.notification, body)
    end
end

function Router:session_expired(_, username, session_id)
    local user = self.users[username]
    if user then self:_close_session(user, session_id, "登录会话已过期，请重新登录") end
end

function Router:publish(_, app_id, generation, key, username, body, connection_id)
    local app = self.apps[app_id]
    if not app or app_id == "app-center" or app.generation ~= generation
        or not app.key or app.key ~= key then
        return false
    end
    local user = self.users[username]
    if not user then return true end
    for id, state in pairs(user.connections) do
        if state.targets[app_id] == generation and (not connection_id or id == connection_id) then
            rpc.send(state.websocket, "send_response", id, 0, app_id, Frame.notification, body)
        end
    end
    return true
end

function Router:disconnect(context, username, id)
    local user = self.users[username]
    local state = user and user.connections[id]
    if not state or context.source ~= state.websocket then return end
    user.connections[id] = nil
    if not next(user.connections) then
        self.users[username] = nil
    end
    for app_id, generation in pairs(state.targets) do
        local app = self.apps[app_id]
        if app_id ~= "app-center" and app and app.address and app.generation == generation then
            rpc.send(app.address, "disconnect", app.key, generation, user.identity, id)
        end
    end
end

return Router
