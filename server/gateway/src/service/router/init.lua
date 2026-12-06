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
local REVOKED_BARRIER_TICKS = 60 * 100

local PLATFORM_REQUESTS = {
    UserManagementSelfReq = true,
    UserManagementListReq = true,
    UserManagementCreateReq = true,
    UserManagementSetSystemRoleReq = true,
    UserManagementSetAppAdminReq = true,
    UserManagementRegistrationReq = true,
    UserManagementSetRegistrationReq = true,
}

---@class router.SessionState
---@field id string 会话 ID
---@field persistent boolean 是否为持久化会话
---@field last_used_at integer 本地记录的最近活跃时间戳（Unix 秒）
---@field expires_at integer 当前滑动过期时间戳（Unix 秒）
---@field last_reported_expires integer 上次确认上报给 user_manager 的滑动过期时间
---@field absolute_expires_at integer 绝对过期上限时间戳（Unix 秒）
---@field count integer 绑定到此会话的活跃连接数

---@class router.Connection
---@field id string 连接 ID
---@field username string 所属用户名
---@field websocket integer 承载该连接的 websocket 服务地址
---@field targets table<string, string> 已访问应用的代次绑定
---@field session string 会话 ID
---@field agent boolean 是否为 Agent 专用连接

---@class router.UserState
---@field identity { user_id: string, username: string }
---@field permissions { system_role: string, app_admin_ids: string[]? }?
---@field perm_version integer 已应用的权限快照单调版本号
---@field sessions table<string, router.SessionState> 按 session_id 聚合的活跃会话状态
---@field connections table<string, router.Connection>

---@class router.Service
---@field users table<string, router.UserState> 按 username 隔离的用户连接与本地权限状态
---@field connection_users table<string, string> 按 connection_id 反查所属用户名（用于超时断连清理）
---@field revoked_sessions table<string, integer> 近期已吊销的 session_id 到期屏障（ticks）
---@field apps table<string, table> 应用路由表
---@field proxies table<string, { endpoint: string, address: integer }> 按 (app_id, endpoint) 缓存的集群代理
---@field pending_touches table<string, { username: string, last_used_at: integer, expires_at: integer }> 待刷盘的活跃会话
---@field flushing_touches boolean 是否正在执行一次活跃会话刷盘
---@field user_manager integer? 本机 .user_manager 服务地址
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
    publish_batch = true,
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
    self.connection_users = {}
    self.revoked_sessions = {}
    self.apps = {}
    self.proxies = {}
    self.pending_touches = {}
    self.flushing_touches = false
    self.user_manager = nil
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

function Router:_prune_revoked()
    local now = skynet.now()
    for session_id, expires in pairs(self.revoked_sessions) do
        if expires <= now then self.revoked_sessions[session_id] = nil end
    end
end

function Router:_flush_touches()
    if self.flushing_touches then return end
    local snapshot = self.pending_touches
    local batch = {}
    for session_id, entry in pairs(snapshot) do
        batch[#batch + 1] = { id = session_id, last_used_at = entry.last_used_at }
    end
    if #batch == 0 then return end
    self.pending_touches = {}
    self.flushing_touches = true
    local code, _, confirmed = rpc.call(".user_manager", "touch_sessions", batch)
    self.flushing_touches = false
    if code == error_code.succ and confirmed ~= false then
        for session_id, entry in pairs(snapshot) do
            local user = self.users[entry.username]
            local session = user and user.sessions[session_id]
            if session then
                session.last_reported_expires = math.max(session.last_reported_expires, entry.expires_at)
            end
        end
        return
    end
    log.failure("router", "flush_touches", "code=" .. tostring(code))
    for session_id, entry in pairs(snapshot) do
        local current = self.pending_touches[session_id]
        if not current or entry.last_used_at > current.last_used_at then
            self.pending_touches[session_id] = entry
        end
    end
end

function Router:_poll_directory()
    self:_prune_revoked()
    local epoch = self.epoch
    local revision = self.refresh and 0 or self.version
    local result, next_snapshot = rpc.call(self.center, "directory", self.key, self.boot, epoch, revision)
    if result == error_code.succ and next_snapshot and epoch == self.epoch then
        self:_apply(next_snapshot)
    end
end

function Router:init()
    self.codec:init("user-management")
    self.user_manager = skynet.localname(".user_manager")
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
            local ok, err = pcall(self._poll_directory, self)
            if not ok then log.failure("router", "poll_directory", err) end
        end
    end)
    skynet.fork(function()
        while not self.closed do
            skynet.sleep(TOUCH_FLUSH_TICKS)
            if self.closed then break end
            local ok, err = pcall(self._flush_touches, self)
            if not ok then log.failure("router", "flush_touches", err) end
        end
    end)
    log.info("router", "init", "网关路由已就绪")
end

function Router:close()
    self.closed = true
    local wait_deadline = skynet.now() + 300
    while self.flushing_touches and skynet.now() < wait_deadline do
        skynet.sleep(1)
    end
    self:_flush_touches()
    return true
end

function Router:update(_, key, boot, snapshot)
    assert(key == self.key and boot == self.boot)
    if self.epoch ~= snapshot.epoch then return false end
    return self:_apply(snapshot)
end

function Router:_detach_connection(user, id, state)
    user.connections[id] = nil
    self.connection_users[id] = nil
    local session = user.sessions[state.session]
    if session then
        session.count = session.count - 1
        if session.count <= 0 then
            user.sessions[state.session] = nil
        end
    end
    if not next(user.connections) then
        self.users[user.identity.username] = nil
    end
    for app_id, generation in pairs(state.targets) do
        local app = self.apps[app_id]
        if app_id ~= "app-center" and app and app.address and app.generation == generation then
            rpc.send(app.address, "disconnect", app.key, generation, user.identity, id)
        end
    end
end

function Router:open(context, ticket, id)
    local websocket_address = context and context.source
    if type(ticket) ~= "string" or ticket == ""
        or type(id) ~= "string" or id == ""
        or math.type(websocket_address) ~= "integer" or websocket_address <= 0
    then
        return { ret = error_code.invalid_param, error = { message = "无效登录请求" } }
    end
    local code, login = rpc.call(".user_manager", "login", ticket)
    if code ~= error_code.succ or type(login) ~= "table" then
        return { ret = error_code.call_fail, error = { message = "暂时无法确认用户身份", retryable = true } }
    end
    if login.ret ~= error_code.succ then
        return login
    end
    local identity = login.identity
    local username = identity and identity.username
    if self.closed or type(username) ~= "string" or usernames.normalize(username) ~= username
        or type(identity.user_id) ~= "string" or type(login.session) ~= "string"
    then
        return { ret = error_code.call_fail, error = { message = "客户端上下文初始化失败", retryable = true } }
    end
    local revoked_until = self.revoked_sessions[login.session]
    if revoked_until and revoked_until > skynet.now() then
        return { ret = error_code.fail, error = { message = "登录会话已过期，请重新登录" } }
    end
    local perm_version = math.tointeger(login.perm_version) or 0
    local user = self.users[username]
    if not user then
        user = {
            identity = { username = identity.username, user_id = identity.user_id },
            permissions = login.permissions,
            perm_version = perm_version,
            sessions = {},
            connections = {},
        }
        self.users[username] = user
    else
        assert(user.identity.user_id == identity.user_id, "登录身份与当前连接不一致")
        if login.permissions and perm_version >= user.perm_version then
            user.permissions = login.permissions
            user.perm_version = perm_version
        end
    end
    assert(not user.connections[id] and not self.connection_users[id], "连接已经绑定路由")
    local now = os.time()
    local expires_at = login.expires_at or (now + PERSISTENT_SLIDING_SECONDS)
    local absolute_expires_at = login.absolute_expires_at or expires_at
    local session = user.sessions[login.session]
    if not session then
        session = {
            id = login.session,
            persistent = login.persistent == true,
            last_used_at = now,
            expires_at = expires_at,
            last_reported_expires = expires_at,
            absolute_expires_at = absolute_expires_at,
            count = 0,
        }
        user.sessions[login.session] = session
    else
        session.last_used_at = math.max(session.last_used_at, now)
        session.expires_at = math.max(session.expires_at, expires_at)
        session.last_reported_expires = math.max(session.last_reported_expires, expires_at)
        session.absolute_expires_at = math.max(session.absolute_expires_at, absolute_expires_at)
    end
    session.count = session.count + 1
    user.connections[id] = {
        id = id,
        username = username,
        websocket = websocket_address,
        targets = {},
        session = login.session,
        agent = login.agent == true,
    }
    self.connection_users[id] = username
    return { ret = error_code.succ, identity = user.identity }
end

function Router:_close_session(user, session_id, reason)
    local doomed = {}
    for id, state in pairs(user.connections) do
        if state.session == session_id then
            doomed[#doomed + 1] = state
        end
    end
    for _, state in ipairs(doomed) do
        self:_detach_connection(user, state.id, state)
        rpc.send(state.websocket, "close_connection", state.id, error_code.websocket_policy_violation, reason)
    end
end

function Router:_platform(user, state, id, message_id, app_id, body)
    local ok, name, args = pcall(self.codec.decode_body, self.codec, body, "Req")
    if not ok or not (app_id == "user-management" and PLATFORM_REQUESTS[name]
            or app_id == "login" and name == "LoginAgentTicketReq") then
        if app_id == "login" then
            self:_detach_connection(user, id, state)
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
    rpc.send(state.websocket, "send_response", id, message_id, app_id, Frame.response, result)
end

function Router:handle_request(context, username, id, message_id, app_id, body)
    local user = self.users[username]
    local state = user and user.connections[id]
    if not state or context.source ~= state.websocket then return end
    local session = user.sessions[state.session]
    local now = os.time()
    if not session or now >= session.expires_at or now >= session.absolute_expires_at then
        self:_detach_connection(user, id, state)
        rpc.send(state.websocket, "close_connection", id, error_code.websocket_policy_violation, "登录会话已过期，请重新登录")
        return
    end
    if session.persistent and now > session.last_used_at then
        session.last_used_at = now
        session.expires_at = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
        local pending = self.pending_touches[session.id]
        if not pending or now > pending.last_used_at then
            self.pending_touches[session.id] = {
                username = username,
                last_used_at = now,
                expires_at = session.expires_at,
            }
        end
        if session.last_reported_expires - now < TOUCH_URGENT_WINDOW_SECONDS and not self.flushing_touches then
            skynet.fork(function()
                local ok, err = pcall(self._flush_touches, self)
                if not ok then log.failure("router", "urgent_flush_touches", err) end
            end)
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

function Router:user_permissions_changed(context, username, permissions, version)
    if self.user_manager and context.source ~= self.user_manager then return end
    local user = self.users[username]
    if not user then return end
    local incoming = math.tointeger(version) or 0
    if incoming > 0 and incoming < user.perm_version then return end
    if permissions then
        user.permissions = permissions
        if incoming > user.perm_version then user.perm_version = incoming end
    end
    local body = self.codec:encode_body("UserManagementChangedNtf", {})
    for id, state in pairs(user.connections) do
        rpc.send(state.websocket, "send_response", id, 0, "user-management", Frame.notification, body)
    end
end

function Router:session_expired(context, username, session_id)
    if self.user_manager and context.source ~= self.user_manager then return end
    if type(session_id) == "string" and session_id ~= "" then
        self.revoked_sessions[session_id] = skynet.now() + REVOKED_BARRIER_TICKS
        self.pending_touches[session_id] = nil
    end
    local user = self.users[username]
    if user then self:_close_session(user, session_id, "登录会话已过期，请重新登录") end
end

function Router:_deliver_notification(app_id, generation, username, body, connection_id)
    local user = self.users[username]
    if not user then return end
    for id, state in pairs(user.connections) do
        if state.targets[app_id] == generation and (not connection_id or id == connection_id) then
            rpc.send(state.websocket, "send_response", id, 0, app_id, Frame.notification, body)
        end
    end
end

function Router:publish(_, app_id, generation, key, username, body, connection_id)
    local app = self.apps[app_id]
    if not app or app_id == "app-center" or app.generation ~= generation
        or not app.key or app.key ~= key then
        return false
    end
    self:_deliver_notification(app_id, generation, username, body, connection_id)
    return true
end

function Router:publish_batch(_, app_id, generation, key, items)
    local app = self.apps[app_id]
    if not app or app_id == "app-center" or app.generation ~= generation
        or not app.key or app.key ~= key or type(items) ~= "table" then
        return false
    end
    for _, item in ipairs(items) do
        if type(item) == "table" and type(item.username) == "string" and type(item.body) == "string" then
            self:_deliver_notification(app_id, generation, item.username, item.body, item.connection)
        end
    end
    return true
end

function Router:disconnect(context, username, id)
    local name = username or self.connection_users[id]
    local user = name and self.users[name]
    local state = user and user.connections[id]
    if not state or context.source ~= state.websocket then return end
    self:_detach_connection(user, id, state)
end

return Router
