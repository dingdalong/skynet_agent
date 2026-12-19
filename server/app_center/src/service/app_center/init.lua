local class = require("class")
local skynet = require("skynet")
local rpc = require("rpc")
local error_code = require("error_code")
local config = require("etc.cfg")
local cluster = require("skynet.cluster")
local crypt = require("skynet.crypt")
local nodes = require("platform.nodes")
local log = require("log")
local Protocol = require("network.protocol")
local Frame = require("network.frame")
local Deployment = require("app_center.deployment")
local AppCatalog = require("app_center.app_catalog")
local AppEnvironment = require("app_environment")
local Packages = require("app_center.client_package_store")
local K8sCompiler = require("k8s_compiler")

local HEARTBEAT_TIMEOUT_TICKS = 500
local CATALOG_PAGE_MAX_BYTES = 64 * 1024
---@class app_center.Service
---@field apps table<string, table>
---@field key string?
---@field epoch string?
---@field gateway integer?
---@field sandbox_manager integer?
---@field documents table<string, table>
---@field locks table
---@field reconciling table
---@field platform_syncing table<string, boolean>
---@field uncertain table
---@field retired table
---@field revision integer
---@field closed boolean
---@field freezing boolean
---@field codec network.Protocol
---@field package_files table<string, { digest: string, files: table<string, string> }> 已批准客户端包的文件清单缓存
local Center = class()

Center.commands = {
    directory = true,
    sandbox_policies = true,
    register = true,
    submit = true,
    request = true,
}
Center.closing_commands = {
    directory = true,
    sandbox_policies = true,
    register = true,
}

function Center:ctor()
    self.apps = {}
    self.key, self.epoch, self.gateway, self.sandbox_manager = nil, nil, nil, nil
    self.documents, self.locks, self.reconciling, self.uncertain, self.retired = {}, {}, {}, {}, {}
    self.platform_syncing = {}
    self.revision = 0
    self.closed = false
    self.freezing = false
    self.codec = Protocol:new()
    self.package_files = {}
end

function Center:_reconcile(id)
    if self.freezing then return end
    AppCatalog.refresh(self, id)
    if self.freezing then return end
    local doc = self.documents[id]
    if not doc or not doc.approved then return end
    if doc.removed and not doc.database and self.retired[id] then return end
    local app = self.apps[id]
    if not app then
        app = {
            app_id = id,
            image = doc.approved.image_id,
            request_id = doc.approved.request_id,
            settings_revision = doc.settings_revision or 0,
            count = 0,
            enabled = false,
        }
        self.apps[id] = app
    end
    if skynet.now() < (app.retry_at or 0) then return end
    if doc.removed then
        local stopped = self:_change(app, false)
        if stopped.ret ~= error_code.succ then return stopped end
        if self.freezing then return end
        Deployment.manage(app, "remove")
        if self.freezing then return end
        AppCatalog.purge_database(self, id)
        self.retired[id], self.apps[id] = true, nil
        self:_sync()
        return
    end
    self.retired[id] = nil
    if app.address and app.enabled and skynet.now() - (app.last_seen or 0) >= HEARTBEAT_TIMEOUT_TICKS then
        log.failure("app_center", "heartbeat timeout app=" .. id, "last_seen=" .. tostring(app.last_seen))
        app.address, app.endpoint, app.count, app.enabled = nil, nil, 0, false
        app.transition = "unavailable"
        self:_sync()
    end
    if self.freezing then return end
    local target_revision = doc.settings_revision or 0
    if app.image ~= doc.approved.image_id
        or app.request_id ~= doc.approved.request_id
        or (app.settings_revision or 0) ~= target_revision then
        if app.enabled or app.address or not app.checked or app.transition then
            local stopped = self:_change(app, false)
            if stopped.ret ~= error_code.succ then return stopped end
            if self.freezing then return end
        end
        app.image = doc.approved.image_id
        app.request_id = doc.approved.request_id
        app.settings_revision = target_revision
    end
    if app.enabled ~= doc.desired or not app.checked or (app.transition and app.transition ~= "unavailable") then
        if self.freezing then return end
        -- 容器原地重启由 Kubelet 负责、Pod 重建由 ReplicaSet 负责；心跳超时仅撤除路由等待重新注册，不再循环拉起。
        if doc.desired and app.checked and app.transition == "unavailable" then
            return
        end
        return self:_change(app, doc.desired)
    end
end

function Center:_reconcile_all()
    if self.freezing or self.closed then return end
    local ids = table.copy(self.uncertain)
    for id in pairs(self.documents) do ids[id] = true end
    for id in pairs(ids) do
        local doc = self.documents[id]
        local awaiting_platform_sync = self.platform_syncing[id] and not (doc and doc.removed)
        if not self.reconciling[id] and not awaiting_platform_sync then
            self.reconciling[id] = true
            skynet.fork(function()
                local ok, err = pcall(AppCatalog.lock(self, id), self._reconcile, self, id)
                self.reconciling[id] = nil
                if not ok then log.failure("app_center", "reconcile " .. id, err) end
            end)
        end
    end
end

function Center:_reconcile_platform_app(spec)
    local id = spec.app_id
    local backoff = 100
    while not self.freezing and not self.closed do
        local ok, changed_or_err = pcall(function()
            local packaged = Deployment.package({ app_id = id, image = spec.image }, { allow_sandboxes = true })
            local stage_guard <close> = setmetatable({}, {
                __close = function()
                    if packaged.stage then
                        local removed, err = pcall(Packages.remove_tree, packaged.stage)
                        if not removed then log.failure("app_center", "cleanup stage " .. id, err) end
                    end
                end,
            })
            return AppCatalog.lock(self, id)(function()
                assert(not self.freezing and not self.closed, "节点正在关闭")
                AppCatalog.refresh(self, id)
                local ok_reconcile, result = pcall(AppCatalog.reconcile_platform_app, self, spec, packaged)
                AppCatalog.prune_packages(self, id)
                if not ok_reconcile then error(result, 0) end
                return result
            end)
        end)
        if ok then
            self.platform_syncing[id] = nil
            log.info("app_center", "platform_app", "app=%s image=%s updated=%s",
                id, spec.image, tostring(changed_or_err == true))
            self:_reconcile_all()
            return
        end
        log.failure("app_center", "platform_app " .. id, changed_or_err)
        if self.freezing or self.closed then
            self.platform_syncing[id] = nil
            return
        end
        skynet.sleep(backoff)
        backoff = math.min(3000, backoff * 2)
    end
    self.platform_syncing[id] = nil
end

function Center:init()
    self.key, self.epoch = nodes.key(), crypt.hexencode(crypt.randomkey())
    cluster.register("center")
    self.codec:init("app-center")
    AppCatalog.open(self)
    log.info("app_center", "init", "client_package_root=%s", config.app_center.client_package_root)
    self.apps["app-center"] = {
        app_id = "app-center",
        generation = self.epoch,
        enabled = true,
        version = require("helper.node_version").read()
    }
    local platform_apps = config.app_center.platform_apps or {}
    for _, spec in ipairs(platform_apps) do
        self.platform_syncing[spec.app_id] = true
    end
    self:_sync()
    for _, spec in ipairs(platform_apps) do
        skynet.fork(function()
            self:_reconcile_platform_app(spec)
        end)
    end
    skynet.fork(function()
        while not self.freezing and not self.closed do
            local ok, err = pcall(self._reconcile_all, self)
            if not ok then log.failure("app_center", "reconcile", err) end
            skynet.sleep(100)
        end
    end)
end

function Center:_snapshot()
    local apps = {}
    for _, app in pairs(self.apps) do
        apps[#apps + 1] = {
            app_id = app.app_id,
            endpoint = app.endpoint,
            generation = app.generation,
            key = app.key,
            enabled = app.enabled,
            transition = app.transition,
            notification = self.codec:encode_body(
                "AppCenterChangedNtf", { app_id = app.app_id, enabled = app.enabled }),
            offline_notification = self.codec:encode_body("AppCenterChangedNtf", { app_id = app.app_id })
        }
    end
    return { apps = apps, revision = self.revision, epoch = self.epoch }
end

function Center:_desired(app)
    local doc = self.documents[app.app_id]
    return doc and doc.approved and not doc.removed and doc.desired
end

function Center:directory(_, key, epoch, revision)
    assert(key == self.key)
    if not self.gateway then self.gateway = cluster.proxy("gateway", "@gateway") end
    if epoch ~= self.epoch or revision ~= self.revision then return self:_snapshot() end
end

function Center:_sandbox_policies_snapshot()
    local policies = {}
    for id, doc in pairs(self.documents) do
        local approved = doc and not doc.removed and doc.desired and doc.approved or nil
        local deploy = approved and approved.deploy or nil
        if type(deploy) == "table" and type(deploy.sandboxes) == "table"
            and type(doc.sandbox_token) == "string" and doc.sandbox_token ~= "" then
            policies[id] = {
                app_id = id,
                token = doc.sandbox_token,
                volume_name = deploy.volume_mount_path and K8sCompiler.pvc_name(id) or nil,
                sandboxes = deploy.sandboxes,
            }
        end
    end
    return { apps = policies, revision = self.revision, epoch = self.epoch }
end

function Center:sandbox_policies(_, key, epoch, revision)
    assert(key == self.key)
    if not self.sandbox_manager then
        local ok, proxy = pcall(cluster.proxy, "sandbox_manager", "@sandbox_manager")
        if ok then self.sandbox_manager = proxy end
    end
    if epoch ~= self.epoch or revision ~= self.revision then
        return self:_sandbox_policies_snapshot()
    end
end

function Center:_sync()
    self.revision = self.revision + 1
    if self.gateway then
        local code = rpc.call(self.gateway, "update", self.key, self:_snapshot())
        if code ~= error_code.succ and nodes.reconnect then
            nodes.reconnect("gateway")
        end
    end
    if self.sandbox_manager then
        local ok, code = pcall(rpc.call, self.sandbox_manager, "update_policies", self.key,
            self:_sandbox_policies_snapshot())
        if not ok then
            log.failure("app_center", "push sandbox policies", code)
        elseif code ~= error_code.succ and nodes.reconnect then
            nodes.reconnect("sandbox_manager")
        end
    end
end

function Center:register(_, id, key, port, generation)
    local app = self.apps[id]
    if not app or not app.key or app.key ~= key or not app.host or not self:_desired(app)
        or self.freezing or app.transition == "disabling" then
        return false
    end
    assert(math.type(port) == "integer" and port > 0 and port <= 65535 and type(generation) == "string")
    local host = app.host:find(":", 1, true) and ("[" .. app.host .. "]") or app.host
    local endpoint = host .. ":" .. port
    local gateway_endpoint = config.cluster and config.cluster.peers and config.cluster.peers.gateway or nil
    if app.address and app.generation == generation and app.endpoint == endpoint then
        app.last_seen = skynet.now()
        return true, gateway_endpoint
    end
    local address = nodes.application(id, endpoint, true)
    local code, actual, instance, count, version = rpc.call(address, "hello", key)
    if code ~= error_code.succ or actual ~= id or instance ~= generation
        or type(count) ~= "number" or count < 1
        or (version ~= nil and type(version) ~= "string")
        or app.key ~= key or self.freezing or not self:_desired(app) or app.transition == "disabling" then
        return false
    end
    app.version = version
    app.address, app.endpoint, app.generation, app.count = address, endpoint, generation, count
    app.last_seen = skynet.now()
    if app.transition == "unavailable" and app.checked then
        app.transition = nil
        app.enabled = true
        self:_sync()
    elseif app.enabled then
        self:_sync()
    end
    return true, gateway_endpoint
end

function Center:_set(app, enabled)
    if enabled and app.enabled and not app.transition then return end
    app.transition = enabled and "enabling" or "disabling"
    app.enabled = false
    self:_sync()
    if enabled then
        Deployment.start(self, app)
    else
        Deployment.stop(self, app)
    end
    app.transition, app.checked = nil, true
    self:_sync()
end

local function failure(message, retryable)
    log.info("app_center", "request", "%s", message)
    return { ret = error_code.fail, error = { message = message, retryable = retryable } }
end

function Center:_manage(id, operation, ...)
    if not Frame.valid_app(id) or Frame.is_reserved_app(id) then return failure("应用 ID 无效") end
    local ok, result = pcall(AppCatalog.lock(self, id), function(...)
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, id)
        return operation(self, id, ...)
    end, ...)
    if not ok then
        local detail = type(result) == "table" and type(result.message) == "string" and result.message or result
        log.failure("app_center", "manage " .. id, detail)
        local message, retryable
        if type(result) == "table" and type(result.message) == "string" then
            message, retryable = result.message, result.retryable == true
        else
            message = (tostring(result):match("([^\n]+)") or "应用管理失败"):gsub("^.-:%d+: ", "")
        end
        local doc = self.documents[id]
        local revoking = doc and doc.removed == true and (doc.database ~= nil or doc.approved ~= nil)
        return failure(message, retryable or self.uncertain[id] == true or revoking == true)
    end
    return type(result) == "table" and result or { ret = error_code.succ, request_id = result }
end

function Center:submit(_, key, args)
    assert(key == self.key, "无效的部署凭据")
    local id = args and args.app_id
    if not Frame.valid_app(id) or Frame.is_reserved_app(id) then return failure("应用 ID 无效") end
    if self.freezing or self.closed then return failure("节点正在关闭") end
    if type(args.name) ~= "string" or #args.name == 0 or #args.name > 128 or not utf8.len(args.name) then
        return failure("应用名称无效")
    end
    -- 包提取在应用锁外执行并暂存到 <root>/.tmp/，不阻塞该应用的关服或目录操作。
    local ok, packaged = pcall(Deployment.package, args, { allow_sandboxes = AppCatalog.is_platform_app(id) })
    if not ok then
        log.failure("app_center", "package " .. id, packaged)
        local message = (tostring(packaged):match("([^\n]+)") or "客户端包提取失败"):gsub("^.-:%d+: ", "")
        return failure(message)
    end
    local stage_guard <close> = setmetatable({}, {
        __close = function()
            if packaged.stage then
                local removed, err = pcall(Packages.remove_tree, packaged.stage)
                if not removed then log.failure("app_center", "cleanup stage " .. id, err) end
            end
        end,
    })
    return self:_manage(id, function(center, app_id)
        local submitted, result = pcall(AppCatalog.submit, center, app_id, args, packaged)
        -- 明确拒绝与幂等提交也可能留下未引用包。
        AppCatalog.prune_packages(center, app_id)
        if not submitted then error(result, 0) end
        return result
    end)
end

function Center:_catalog_page(administrator, after)
    if after ~= "" and not Frame.valid_app(after) then return failure("无效的目录游标") end
    local ids = { "app-center" }
    for id in pairs(self.documents) do ids[#ids + 1] = id end
    table.sort(ids)
    local page = { ret = error_code.succ, catalog = {}, services = {}, administrator = administrator }
    local count = 0
    for _, id in ipairs(ids) do
        if id > after then
            local doc, app = self.documents[id], self.apps[id]
            local approved = doc and not doc.removed and doc.approved or nil
            local catalog, service
            local online = app and app.enabled or false
            if id == "app-center" then
                catalog = { app_id = id, name = "应用中心", online = true, version = app.version }
                if administrator then
                    service = { app_id = id, name = catalog.name, instances = 1, enabled = true }
                end
            elseif doc then
                if approved then
                    catalog = {
                        app_id = id,
                        name = approved.name,
                        online = online,
                        version = online and app.version or nil,
                        client = approved.client
                    }
                end
                if administrator and (not doc.removed or doc.pending or app) then
                    local version = approved or doc.pending or doc.approved or doc.last
                    service = {
                        app_id = id,
                        name = version.name,
                        approved = approved,
                        pending = doc.pending,
                        last = doc.last,
                        instances = app and app.count or 0,
                        enabled = online,
                        can_set_enabled = AppCatalog.can_set_enabled(doc),
                        desired = doc.desired,
                        transition = app and app.transition,
                        settings = AppEnvironment.mask_settings(
                            approved and approved.deploy,
                            doc.pending and doc.pending.deploy,
                            doc.settings,
                            doc.secret_keys
                        ),
                    }
                end
            end
            if catalog or service then
                if catalog then page.catalog[#page.catalog + 1] = catalog end
                if service then page.services[#page.services + 1] = service end
                local previous = page.next_app_id
                page.next_app_id = id
                -- 限制整页的实际编码长度，控制在单帧上限以内。
                if count == 64 or #self.codec:encode_body("AppCenterListRes", page) + 6 + #"app-center" > CATALOG_PAGE_MAX_BYTES then
                    if count == 0 then return failure("应用目录单条记录超过消息上限") end
                    if catalog then table.remove(page.catalog) end
                    if service then table.remove(page.services) end
                    page.next_app_id = previous
                    return page
                end
                count = count + 1
            end
        end
    end
    page.next_app_id = nil
    return page
end

-- 包目录按摘要寻址且落盘后不变，每个应用只缓存当前批准版本的清单。
function Center:_read_client_package(args)
    local root = config.app_center.client_package_root
    local cached = self.package_files[args.app_id]
    if not cached or cached.digest ~= args.digest then
        cached = { digest = args.digest, files = Packages.files(root, args.app_id, args.digest) }
        self.package_files[args.app_id] = cached
    end
    return Packages.read(root, args.app_id, args.digest, args.path, args.offset or 0, args.max_bytes,
        cached.files)
end

function Center:handle_request(identity, name, args)
    local administrator = identity.administrator == true
    if name == "AppCenterListReq" then return self:_catalog_page(administrator, args.after_app_id or "") end
    if name == "AppCenterClientPackageFileReq" then
        local doc = self.documents[args.app_id]
        local approved = doc and not doc.removed and doc.approved
        if not (approved and approved.client and approved.client.digest == args.digest) then
            return failure("客户端包已更新或不可用，请刷新后重新获取")
        end
        if type(args.max_bytes) ~= "number" or args.max_bytes < 1024 then
            return failure("客户端包分块上限无效")
        end
        local ok, data, size = pcall(self._read_client_package, self, args)
        if not ok then
            log.failure("app_center", "read client package " .. tostring(args.app_id), data)
            return failure("客户端包文件或读取范围无效")
        end
        return { ret = error_code.succ, data = data, size = size }
    end
    if not administrator then return failure("需要应用中心管理员权限") end
    if name == "AppCenterReviewReq" then
        return self:_manage(args.app_id, AppCatalog.review, args, identity.username)
    elseif name == "AppCenterRemoveReq" then
        return self:_manage(args.app_id, function(center, id)
            AppCatalog.remove(center, id)
            if center.apps[id] then center.apps[id].retry_at = nil end
            return center:_reconcile(id)
        end)
    elseif name == "AppCenterSetReq" then
        return self:_manage(args.app_id, function(center, id)
            local app = center.apps[id]
            assert(not (args.enabled and app and app.transition == "disable_failed"), "请先完成服务下线")
            AppCatalog.set(center, id, args.enabled == true)
            if app then app.retry_at = nil end
            return center:_reconcile(id)
        end)
    elseif name == "AppCenterSettingsSetReq" then
        return self:_manage(args.app_id, function(center, id)
            local app = center.apps[id]
            assert(not (app and app.transition == "disable_failed"), "请先完成服务下线")
            local changed = AppCatalog.set_settings(center, id, args.settings)
            if not changed then return { ret = error_code.succ } end
            if app then app.retry_at = nil end
            return center:_reconcile(id)
        end)
    end
    return failure("未知管理请求")
end

function Center:_change(app, enabled)
    local ok, err = pcall(self._set, self, app, enabled)
    local response
    if not ok then
        if app.transition then
            app.transition = enabled and "enable_failed" or "disable_failed"
            self:_sync()
        end
        log.failure("app_center", "set app=" .. app.app_id, err)
        response = failure("应用启停未完成，请刷新并重试", true)
        app.retry_delay = math.min(3000, (app.retry_delay or 50) * 2)
        app.retry_at = skynet.now() + app.retry_delay
    else
        app.retry_at, app.retry_delay = nil, nil
        response = { ret = error_code.succ }
    end
    return response
end

function Center:request(_, key, generation, identity, body)
    assert(key == self.key and generation == self.epoch, "无效的目录请求")
    local name, args = self.codec:decode_body(body, "Req")
    local response = self:handle_request(identity, name, args)
    return self.codec:encode_body(name:gsub("Req$", "Res"), response)
end

function Center:begin_close()
    self.freezing = true
end

function Center:close()
    self.freezing = true
    local targets = {}
    for id in pairs(self.apps) do
        if id ~= "app-center" then targets[id] = true end
    end
    for id in pairs(self.reconciling) do
        if id ~= "app-center" then targets[id] = true end
    end
    local succeeded, remaining, waiter = true, 0, nil
    for id in pairs(targets) do
        remaining = remaining + 1
        skynet.fork(function()
            local ok, result = pcall(AppCatalog.lock(self, id), function()
                local app = self.apps[id]
                if not app then return { ret = error_code.succ } end
                return self:_change(app, false)
            end)
            if not ok or type(result) ~= "table" or result.ret ~= error_code.succ then
                succeeded = false
                if not ok then log.failure("app_center", "close app=" .. id, result) end
            end
            remaining = remaining - 1
            if remaining == 0 and waiter then skynet.wakeup(waiter) end
        end)
    end
    if remaining > 0 then
        waiter = coroutine.running()
        skynet.wait(waiter)
    end
    self.closed = true
    return succeeded
end

return Center
