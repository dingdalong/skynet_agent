local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local cluster = require("skynet.cluster")
local nodes = require("platform.nodes")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")
local Frame = require("network.frame")
local Protocol = require("network.protocol")

local APP_REQUEST_TIMEOUT_TICKS = 1500
local PLATFORM_REQUESTS = {
    UserManagementSelfReq = true,
    UserManagementListReq = true,
    UserManagementCreateReq = true,
    UserManagementSetSystemRoleReq = true,
    UserManagementSetAppAdminReq = true,
    UserManagementRegistrationReq = true,
    UserManagementSetRegistrationReq = true,
}

---@class gateway.AppRouter
---@field new fun(self: gateway.AppRouter, gateway: gateway.Gateway): gateway.AppRouter
---@field gateway gateway.Gateway
---@field apps table<string, table> 应用路由表
---@field proxies table<string, { endpoint: string, address: integer }> 按 (app_id, endpoint) 缓存的集群代理
---@field center integer? App Center 集群代理
---@field key string? 集群共享密钥
---@field epoch string? App Center 当前纪元
---@field version integer 已安装的路由快照版本号
---@field refresh boolean 是否存在未建连应用需在下次目录心跳重拉
---@field apply_queue function 串行应用路由快照的队列
---@field codec network.Protocol 用户管理平台协议编解码器
local AppRouter = class()

local function is_app_admin(permissions, app_id)
    if not permissions then return false end
    if permissions.system_role == "super_admin" then return true end
    for _, granted in ipairs(permissions.app_admin_ids or {}) do
        if granted == app_id then return true end
    end
    return false
end

function AppRouter:ctor(gateway)
    self.gateway = gateway
    self.apps = {}
    self.proxies = {}
    self.center = nil
    self.key = nil
    self.epoch = nil
    self.version = 0
    self.refresh = false
    self.apply_queue = queue()
    self.codec = Protocol:new()
end

function AppRouter:_resolve_proxy(id, endpoint, generation)
    local cached = self.proxies[id]
    if cached and cached.endpoint == endpoint and cached.generation == generation then
        return true, cached.address
    end
    local ok, address = pcall(nodes.application, id, endpoint, true)
    if ok then
        self.proxies[id] = { endpoint = endpoint, generation = generation, address = address }
        return true, address
    end
    self.proxies[id] = nil
    return false
end

function AppRouter:_install(snapshot)
    if self.epoch == snapshot.epoch and (self.version > snapshot.revision
            or self.version == snapshot.revision and not self.refresh) then
        return true
    end
    local apps, changes, refresh = {}, {}, false
    for _, definition in ipairs(snapshot.apps) do
        local id = definition.app_id
        assert(not apps[id] and Frame.valid_app(id), "应用目录无效")
        local app = table.copy(definition)
        if id == "app-center" then
            app.address = self.center
            app.key = self.key
            app.no_timeout = true
        elseif app.endpoint then
            local ok, address = self:_resolve_proxy(id, app.endpoint, app.generation)
            if ok then
                app.address = address
            else
                app.enabled, app.notification, refresh = false, app.offline_notification, true
            end
        else
            self.proxies[id] = nil
        end
        apps[id] = app
        local previous = self.apps[id]
        if not previous or previous.enabled ~= app.enabled or previous.transition ~= app.transition
            or previous.generation ~= app.generation then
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
    local targets = {}
    for _, user in pairs(self.gateway.users) do
        for _, connection in pairs(user.connections) do
            for app_id, generation in pairs(connection.targets) do
                local current = apps[app_id] and apps[app_id].generation
                if current and current ~= generation then connection.targets[app_id] = nil end
            end
            targets[#targets + 1] = connection
        end
    end
    for _, connection in ipairs(targets) do
        for _, notification in ipairs(changes) do
            self.gateway:write_frame(connection, 0, "app-center", Frame.notification, notification)
        end
    end
    return true
end

function AppRouter:_apply(snapshot)
    return self.apply_queue(function()
        return self:_install(snapshot)
    end)
end

function AppRouter:_poll_directory()
    local epoch = self.epoch
    local revision = self.refresh and 0 or self.version
    local result, next_snapshot = rpc.call(self.center, "directory", self.key, epoch, revision)
    if result == error_code.succ and next_snapshot and epoch == self.epoch then
        self:_apply(next_snapshot)
    elseif result ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("center")
    end
end

function AppRouter:init()
    self.codec:init("user-management")
    self.key = nodes.key()
    cluster.register("gateway")
    local deadline = skynet.now() + 1500
    local snapshot
    repeat
        local ok, address = pcall(cluster.proxy, "center", "@center")
        if ok then
            self.center = address
            local code, directory = rpc.call(self.center, "directory", self.key)
            if code == error_code.succ then snapshot = directory end
        end
        if not snapshot then skynet.sleep(20) end
    until snapshot or skynet.now() >= deadline
    assert(snapshot, "应用目录未就绪")
    self:_apply(snapshot)
    skynet.fork(function()
        while not self.gateway.closing do
            skynet.sleep(100)
            if self.gateway.closing then break end
            local ok, err = pcall(self._poll_directory, self)
            if not ok then log.failure("gateway.router", "poll_directory", err) end
        end
    end)
    log.info("gateway.router", "init", "网关应用路由已就绪")
end

---@param key string
---@param snapshot table
---@return boolean
function AppRouter:update(key, snapshot)
    assert(key == self.key)
    if self.epoch ~= snapshot.epoch then return false end
    return self:_apply(snapshot)
end

---@return string
function AppRouter:encode_permissions_changed()
    return self.codec:encode_body("UserManagementChangedNtf", {})
end

function AppRouter:_handle_user_management(connection, message_id, body)
    local ok, name, args = pcall(self.codec.decode_body, self.codec, body, "Req")
    if not ok or not PLATFORM_REQUESTS[name] then
        self.gateway:write_frame(connection, message_id, "user-management", Frame.routing_error,
            string.char(error_code.invalid_param) .. "未知用户管理请求")
        return
    end
    local response = self.gateway.auth_store:platform_request(connection.session_id, name, args)
    if self.gateway.connections[connection.id] ~= connection then return end
    local encoded = self.codec:encode_body(name:gsub("Req$", "Res"), response)
    self.gateway:write_frame(connection, message_id, "user-management", Frame.response, encoded)
end

---@param connection gateway.Connection
---@param user gateway.UserState
---@param message_id integer
---@param app_id string
---@param body string
function AppRouter:handle_request(connection, user, message_id, app_id, body)
    local function failed(code, reason)
        self.gateway:write_frame(connection, message_id, app_id, Frame.routing_error, string.char(code) .. reason)
    end
    if app_id == "user-management" then
        return self:_handle_user_management(connection, message_id, body)
    end
    local app = self.apps[app_id]
    if not app then return failed(error_code.invalid_param, "未知应用") end
    if not app.address or not app.enabled then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    local auth_store = self.gateway.auth_store
    if auth_store:has_dirty_permissions(user.identity.username) then
        if not auth_store:reconcile_permissions(user.identity.username) then
            return failed(error_code.call_fail, "用户权限尚未同步，请稍后重试")
        end
    end
    local request_identity = {
        username = user.identity.username,
        user_id = user.identity.user_id,
        administrator = is_app_admin(user.permissions, app_id),
    }
    connection.targets[app_id] = app.generation
    local code, result, app_err
    if app.no_timeout then
        code, result, app_err = rpc.call_no_timeout(app.address, "request", app.key, app.generation, request_identity,
            body)
    else
        code, result, app_err = rpc.call_timeout(APP_REQUEST_TIMEOUT_TICKS, app.address, "request",
            app.key, app.generation, request_identity, body)
    end
    if self.gateway.connections[connection.id] ~= connection then return end
    local current = self.apps[app_id]
    if connection.targets[app_id] ~= app.generation or not current or current.generation ~= app.generation then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    if code == error_code.succ and result == nil and app_err == error_code.server_busy then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    if code ~= error_code.succ or type(result) ~= "string" then
        return failed(error_code.call_fail, "应用请求失败")
    end
    self.gateway:write_frame(connection, message_id, app_id, Frame.response, result)
end

---@param app_id string
---@param generation string
---@param key string
---@param items table
---@return boolean
function AppRouter:publish_batch(app_id, generation, key, items)
    local app = self.apps[app_id]
    if not app or app_id == "app-center" or app.generation ~= generation
        or not app.key or app.key ~= key or type(items) ~= "table" then
        return false
    end
    for _, item in ipairs(items) do
        if type(item) == "table" and type(item.username) == "string" and type(item.body) == "string" then
            local user = self.gateway.users[item.username]
            if user then
                local targets = {}
                for _, connection in pairs(user.connections) do
                    if connection.targets[app_id] == generation then
                        targets[#targets + 1] = connection
                    end
                end
                for _, connection in ipairs(targets) do
                    self.gateway:write_frame(connection, 0, app_id, Frame.notification, item.body)
                end
            end
        end
    end
    return true
end

return AppRouter
