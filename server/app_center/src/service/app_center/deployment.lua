local skynet = require("skynet")
local json = require("cjson")
local config = require("etc.cfg")
local Frame = require("network.frame")
local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")
local AppEnvironment = require("app_environment")
local Deployment = {}

local ACTION_TIMEOUT_TICKS = {
    retain = 4500,
    inspect = 4500,
    start = 12000,
    stop = 12000,
    remove = 12000,
    ["package-cleanup"] = 1500,
}

local function validate_app(app)
    assert(Frame.valid_app(app.app_id), "应用 ID 无效")
    assert(type(app.image) == "string" and #app.image <= 255 and app.image:match("^[%w][%w./_:@%-]*$"),
        "镜像名称无效")
end

-- 全部容器与客户端包操作均走非阻塞子进程；请求与结果各用 0600 临时文件，子进程读后即删请求文件。
local function run_container(payload, timeout)
    local fs = require("agent_filesystem")
    local request <close> = setmetatable({ path = assert(fs.temporary_file(json.encode(payload))) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local result <close> = setmetatable({ path = assert(fs.temporary_file("")) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local center = config.app_center
    local env = {
        "APP_PROJECT=" .. center.project,
        "APP_CENTER_PORT=" .. tostring(config.cluster.port),
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "COMPOSE_ANSI=never",
        "COMPOSE_MENU=false",
    }
    local child = require("agent_process").spawn("../server_template/bin/process_launcher", ".",
        { "./deploy/container.lua", request.path, result.path }, env, false)
    local readers = 0
    if child.fds then
        local socket = require("skynet.socket")
        local out_fd, err_fd = child:fds()
        local function drain(fd)
            if not fd or fd < 0 then return end
            local ok_bind, id = pcall(socket.bind, fd)
            if not ok_bind then return end
            readers = readers + 1
            skynet.fork(function()
                pcall(function()
                    while socket.read(id) do end
                end)
                pcall(socket.close, id)
                readers = readers - 1
            end)
        end
        drain(out_fd)
        drain(err_fd)
    end
    local deadline, status = skynet.now() + timeout, child:poll()
    while status == nil and skynet.now() < deadline do
        skynet.sleep(1)
        status = child:poll()
    end
    if status == nil and child.terminate then child:terminate() end
    child:close()
    local drain_deadline = skynet.now() + 20
    while readers > 0 and skynet.now() < drain_deadline do skynet.sleep(1) end
    assert(status == 0, status == nil and ("容器操作超时 " .. payload.action)
        or ("容器进程异常退出 " .. payload.action .. " code=" .. tostring(status)))
    local raw = assert(fs.read_file(result.path, 65536))
    assert(#raw > 0, "容器操作无结果 " .. payload.action)
    local response = json.decode(raw)
    if type(response.warning) == "string" and response.warning ~= "" then
        log.failure("app_center", "container " .. tostring(payload.app_id) .. "/" .. payload.action, response.warning)
    end
    assert(response.value ~= nil, response.error or ("容器操作失败 " .. payload.action))
    return response.value
end

function Deployment.cleanup_packages(id)
    local ok, err = pcall(run_container, {
        action = "package-cleanup",
        app_id = id or "",
        root = config.app_center.client_package_root,
    }, ACTION_TIMEOUT_TICKS["package-cleanup"])
    if not ok then log.failure("app_center", "cleanup client package " .. (id or "all"), err) end
end

function Deployment.package(app)
    validate_app(app)
    local ok, result = pcall(run_container, {
        action = "package",
        app_id = app.app_id,
        image = app.image,
        root = config.app_center.client_package_root,
    }, config.app_center.client_package_timeout_ticks)
    if not ok then
        Deployment.cleanup_packages(app.app_id)
        error(result, 0)
    end
    return result
end

function Deployment.manage(app, action, extra)
    validate_app(app)
    local center = config.app_center
    local payload = {
        action = action,
        app_id = app.app_id,
        image = app.image,
        manifest = AppEnvironment.manifest_path(center.manifest_root, app.app_id),
        app_env = AppEnvironment.for_app(center.app_environment, app.app_id),
    }
    if extra then
        for key, value in pairs(extra) do payload[key] = value end
    end
    return run_container(payload, ACTION_TIMEOUT_TICKS[action] or 12000)
end

function Deployment.collect(center, app)
    local generation = app.generation
    local code, first, events = rpc.call(app.address, "events", app.key, generation, app.cursor)
    if app.generation ~= generation then return false end
    assert(code == error_code.succ and type(events) == "table", "应用节点已断开")
    for index, event in ipairs(events) do
        local cursor = first + index - 1
        if cursor > app.cursor then
            if center.boot and skynet.now() - center.gateway_seen < 500 then
                local delivered, accepted = rpc.call(center.gateway, "publish", center.key, center.boot, app.app_id,
                    generation, event.username, event.body, event.connection, cursor)
                if delivered ~= error_code.succ or not accepted or app.generation ~= generation then return false end
            elseif app.transition ~= "disabling" then
                return false
            end
            app.cursor = cursor
        end
    end
    return #events > 0
end

function Deployment.start(center, app)
    local doc = center.documents[app.app_id]
    local database = doc and not doc.removed and doc.database
    assert(database, "应用专属数据库未就绪")
    local started = Deployment.manage(app, "start", {
        database = {
            host = config.database.host,
            port = config.database.port,
            name = database.name,
            username = database.username,
            password = database.password,
            authdb = config.app_center.user_authdb,
        },
    })
    app.key = assert(started.key, "启动应用容器未返回注册凭据")
    local deadline = skynet.now() + 1500
    while not app.address do
        assert(not center.freezing and skynet.now() < deadline, "等待应用注册超时")
        skynet.sleep(10)
    end
    app.enabled = true
end

function Deployment.stop(center, app)
    local wait_exit = false
    if app.address then
        local code, last = rpc.call_no_timeout(app.address, "drain", app.key, app.generation)
        if code ~= error_code.succ then
            assert(not Deployment.manage(app, "inspect").running, "运行中的应用未完成清理")
        else
            while app.cursor < last do
                if app.collecting then
                    skynet.sleep(1)
                else
                    app.collecting = true
                    local ok, busy = pcall(Deployment.collect, center, app)
                    app.collecting = false
                    assert(ok, busy)
                    if not busy then skynet.sleep(10) end
                end
            end
            local result, accepted = rpc.call(app.address, "finish", app.key, app.generation)
            assert(result == error_code.succ and accepted, "应用节点未接受关闭")
            app.address = nil
            wait_exit = true
        end
    end
    Deployment.manage(app, "stop", { wait_exit = wait_exit })
    app.key, app.address, app.endpoint, app.generation = nil, nil, nil, nil
    app.count, app.enabled = 0, false
end

function Deployment.watch(center, app)
    skynet.fork(function()
        while not center.closed and center.apps[app.app_id] == app do
            if app.address and not app.collecting then
                local generation = app.generation
                app.collecting = true
                local ok, busy = pcall(Deployment.collect, center, app)
                app.collecting = false
                if not ok and not app.changing and app.generation == generation then
                    log.failure("app_center", "events app=" .. app.app_id, busy)
                    app.address, app.endpoint, app.count, app.enabled = nil, nil, 0, false
                    app.transition = "unavailable"
                    center:_sync()
                end
                skynet.sleep(ok and busy and 1 or 10)
            else
                skynet.sleep(10)
            end
        end
    end)
end

return Deployment
