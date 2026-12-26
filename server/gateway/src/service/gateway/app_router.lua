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
local crypto = require("helper.crypto")
local hashing = require("helper.hash")
local Permissions = require("gateway.permissions")

local APP_REQUEST_TIMEOUT_TICKS = 1500
local ALLOWED_TEST_APP_CENTER_HASHES = {
    [hashing.fnv1a32("skynet.agent.v1.AppCenterListReq")] = true,
    [hashing.fnv1a32("skynet.agent.v1.AppCenterClientPackageFileReq")] = true,
}
local PLATFORM_REQUESTS = {
    UserManagementSelfReq = true,
    UserManagementListReq = true,
    UserManagementCreateReq = true,
    UserManagementSetPermissionsReq = true,
    UserManagementRegistrationReq = true,
    UserManagementSetRegistrationReq = true,
}

---@class gateway.AppRouter
---@field new fun(self: gateway.AppRouter, gateway: gateway.Gateway): gateway.AppRouter
---@field gateway gateway.Gateway
---@field apps table<string, table> 正式槽应用路由表
---@field test_apps table<string, table> 测试槽应用路由表
---@field proxies table<string, { endpoint: string, address: integer, generation: string }> 正式槽集群代理缓存
---@field test_proxies table<string, { endpoint: string, address: integer, generation: string }> 测试槽集群代理缓存
---@field center integer? App Center 集群代理
---@field key string? 集群共享密钥
---@field epoch string? App Center 当前纪元
---@field version integer 已安装的路由快照版本号
---@field refresh boolean 是否存在未建连应用需在下次目录心跳重拉
---@field apply_queue function 串行应用路由快照的队列
---@field codec network.Protocol 用户管理平台协议编解码器
local AppRouter = class()

function AppRouter:ctor(gateway)
    self.gateway = gateway
    self.apps = {}
    self.test_apps = {}
    self.proxies = {}
    self.test_proxies = {}
    self.center = nil
    self.key = nil
    self.epoch = nil
    self.version = 0
    self.refresh = false
    self.apply_queue = queue()
    self.codec = Protocol:new()
end

function AppRouter:_resolve_proxy(id, endpoint, generation, slot)
    local cache = slot == "test" and self.test_proxies or self.proxies
    local cached = cache[id]
    if cached and cached.endpoint == endpoint and cached.generation == generation then
        return true, cached.address
    end
    local ok, address = pcall(nodes.application, id, endpoint, true, slot)
    if ok then
        cache[id] = { endpoint = endpoint, generation = generation, address = address }
        return true, address
    end
    cache[id] = nil
    return false
end

function AppRouter:_install_slot(definitions, prev_map, slot)
    local apps, changes, refresh = {}, {}, false
    for _, definition in ipairs(definitions or {}) do
        local id = definition.app_id
        assert(not apps[id] and Frame.valid_app(id), "应用目录无效")
        local app = table.copy(definition)
        if slot ~= "test" and id == "app-center" then
            app.address = self.center
            app.key = self.key
            app.no_timeout = true
        elseif app.endpoint then
            local ok, address = self:_resolve_proxy(id, app.endpoint, app.generation, slot)
            if ok then
                app.address = address
            else
                app.enabled, app.notification, refresh = false, app.offline_notification, true
            end
        else
            local cache = slot == "test" and self.test_proxies or self.proxies
            cache[id] = nil
        end
        apps[id] = app
        local previous = prev_map[id]
        if not previous or previous.enabled ~= app.enabled or previous.transition ~= app.transition
            or previous.generation ~= app.generation then
            changes[#changes + 1] = { app_id = id, notification = app.notification }
        end
    end
    local cache = slot == "test" and self.test_proxies or self.proxies
    for id, previous in pairs(prev_map) do
        if not apps[id] then
            cache[id] = nil
            changes[#changes + 1] = { app_id = id, notification = previous.offline_notification }
        end
    end
    return apps, changes, refresh
end

function AppRouter:_install(snapshot)
    if self.epoch == snapshot.epoch and (self.version > snapshot.revision
            or self.version == snapshot.revision and not self.refresh) then
        return true
    end
    local apps, changes, refresh = self:_install_slot(snapshot.apps, self.apps, "prod")
    local test_apps, test_changes, test_refresh = self:_install_slot(snapshot.test_apps, self.test_apps, "test")
    self.apps, self.test_apps = apps, test_apps
    self.epoch, self.version, self.refresh = snapshot.epoch, snapshot.revision, refresh or test_refresh
    local prod_targets, test_targets = {}, {}
    for _, user in pairs(self.gateway.users) do
        for _, connection in pairs(user.connections) do
            local scope = connection.test_scope
            local table_for_conn = scope and test_apps or apps
            for app_id, generation in pairs(connection.targets) do
                local current = table_for_conn[app_id] and table_for_conn[app_id].generation
                if current and current ~= generation then connection.targets[app_id] = nil end
            end
            if scope then
                test_targets[#test_targets + 1] = connection
            else
                prod_targets[#prod_targets + 1] = connection
            end
        end
    end
    for _, connection in ipairs(prod_targets) do
        for _, change in ipairs(changes) do
            self.gateway:write_frame(connection, 0, "app-center", Frame.notification, change.notification)
        end
    end
    for _, connection in ipairs(test_targets) do
        local scope_app = connection.test_scope.app_id
        for _, change in ipairs(test_changes) do
            if change.app_id == scope_app then
                self.gateway:write_frame(connection, 0, "app-center", Frame.notification, change.notification)
            end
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
    assert(type(self.key) == "string" and self.key ~= ""
        and type(key) == "string" and crypto.equals(key, self.key),
        "无效的集群凭据")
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
    local test_scope = connection.test_scope
    if test_scope then
        -- 测试会话严格只放行 3 类请求：目标应用测试槽、目录列表(AppCenterListReq)、测试包下载(AppCenterClientPackageFileReq)。
        if app_id == "user-management" then
            return failed(error_code.invalid_param, "测试会话无权访问用户管理")
        end
        if app_id == "app-center" then
            if type(body) ~= "string" or #body < 4 then
                return failed(error_code.invalid_param, "无效的应用中心请求")
            end
            local type_hash = string.unpack(">I4", body)
            if not ALLOWED_TEST_APP_CENTER_HASHES[type_hash] then
                return failed(error_code.invalid_param, "测试会话无权执行应用中心管理操作")
            end
        elseif app_id ~= test_scope.app_id then
            return failed(error_code.invalid_param, "测试会话仅允许访问目标测试应用")
        end
    elseif app_id == "user-management" then
        return self:_handle_user_management(connection, message_id, body)
    end
    local auth_store = self.gateway.auth_store
    if auth_store:has_dirty_permissions(user.identity.username) then
        local reconciled = auth_store:reconcile_permissions(user.identity.username)
        if self.gateway.closing or self.gateway.connections[connection.id] ~= connection then
            return
        end
        if not reconciled then
            return failed(error_code.call_fail, "用户权限尚未同步，请稍后重试")
        end
    end
    local use_test_slot = test_scope ~= nil and app_id == test_scope.app_id
    local route_table = use_test_slot and self.test_apps or self.apps
    local app = route_table[app_id]
    if not app then return failed(error_code.invalid_param, "未知应用") end
    if not app.address or not app.enabled then
        return failed(error_code.server_busy, "应用服务已下线")
    end
    local current_admin = Permissions.is_app_admin(user.permissions, app_id)
    local can_test = test_scope ~= nil and Permissions.can_access_test_slot(user.permissions, test_scope.app_id)
    if test_scope and not can_test then
        return failed(error_code.invalid_param, "当前用户已失去该应用管理权限，测试会话已失效")
    end
    local request_identity = {
        username = user.identity.username,
        user_id = user.identity.user_id,
        administrator = use_test_slot and (test_scope.as_admin == true and can_test)
            or (not test_scope and current_admin),
    }
    if app_id == "app-center" then
        if test_scope then
            request_identity.test_scope = test_scope
        elseif user.permissions then
            request_identity.system_role = user.permissions.system_role
            request_identity.app_admin_ids = user.permissions.app_admin_ids
        end
    end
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
    local current_table = use_test_slot and self.test_apps or self.apps
    local current = current_table[app_id]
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

---为通用应用 HTTP 通道解析目标应用的集群代理、槽位与用户身份（禁止访问平台内部控制面应用）。
---@param app_id string
---@param resolved { session: gateway.OnlineSession, identity: { username: string, user_id: string }, permissions: table?, test_scope: { app_id: string, as_admin: boolean }? }
---@return table? target
---@return integer? status
---@return string? message
function AppRouter:resolve_http_target(app_id, resolved)
    if not Frame.valid_app(app_id) or app_id == "app-center" or app_id == "user-management" then
        return nil, 404, "该应用未开放 HTTP 文件通道"
    end
    local test_scope = resolved.test_scope
    if test_scope and app_id ~= test_scope.app_id then
        return nil, 403, "测试会话仅允许访问目标测试应用"
    end
    local use_test_slot = test_scope ~= nil and app_id == test_scope.app_id
    local route_table = use_test_slot and self.test_apps or self.apps
    local app = route_table[app_id]
    if not app then
        return nil, 404, "未知应用"
    end
    if not app.address or not app.enabled then
        return nil, 503, "应用服务已下线"
    end
    local permissions = resolved.permissions
    local current_admin = Permissions.is_app_admin(permissions, app_id)
    local can_test = test_scope ~= nil and Permissions.can_access_test_slot(permissions, test_scope.app_id)
    if test_scope and not can_test then
        return nil, 403, "当前用户已失去该应用管理权限，测试会话已失效"
    end
    return {
        app_id = app_id,
        slot = use_test_slot and "test" or "prod",
        address = app.address,
        key = app.key,
        generation = app.generation,
        identity = {
            username = resolved.identity.username,
            user_id = resolved.identity.user_id,
            administrator = use_test_slot and (test_scope.as_admin == true and can_test)
                or (not test_scope and current_admin),
        },
    }
end

---@param app_id string
---@param generation string
---@param key string
---@param items table
---@param slot string?
---@return boolean
function AppRouter:publish_batch(app_id, generation, key, items, slot)
    local is_test = slot == "test"
    local app = is_test and self.test_apps[app_id] or self.apps[app_id]
    if not app or app_id == "app-center" or app.generation ~= generation
        or type(app.key) ~= "string" or app.key == ""
        or type(key) ~= "string" or not crypto.equals(app.key, key)
        or type(items) ~= "table" then
        return false
    end
    for _, item in ipairs(items) do
        if type(item) == "table" and type(item.username) == "string" and type(item.body) == "string" then
            local user = self.gateway.users[item.username]
            if user then
                local targets = {}
                for _, connection in pairs(user.connections) do
                    local scope = connection.test_scope
                    local slot_match = is_test and (scope ~= nil and scope.app_id == app_id) or
                        (not is_test and scope == nil)
                    if slot_match and connection.targets[app_id] == generation then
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
