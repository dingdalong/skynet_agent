local skynet = require("skynet")
local crypt = require("skynet.crypt")
local json = require("cjson")
local unistd = require("posix.unistd")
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
local DRAIN_TIMEOUT_TICKS = 6000

local function validate_app(app)
    assert(Frame.valid_app(app.app_id), "应用 ID 无效")
    assert(type(app.image) == "string" and #app.image <= 255 and app.image:match("^[%w][%w./_:@%-]*$"),
        "镜像名称无效")
end

-- 全部容器与客户端包操作均走非阻塞子进程；请求与结果各用 0600 临时文件，子进程读后即删请求文件。
-- 编排结果包含完整 deploy.json（上限 64 KiB）、客户端包元信息与镜像摘要，读取上限设为 256 KiB。
local MAX_RESULT_BYTES = 256 * 1024

local function run_container(payload, timeout)
    local fs = require("agent_filesystem")
    local request <close> = setmetatable({ path = assert(fs.temporary_file(json.encode(payload))) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local result <close> = setmetatable({ path = assert(fs.temporary_file("")) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local center = config.app_center
    local center_addr = (config.cluster.peers and config.cluster.peers.center)
        or ("127.0.0.1:" .. tostring(config.cluster.port))
    local env = {
        "APP_PROJECT=" .. center.project,
        "APP_CENTER_PORT=" .. tostring(config.cluster.port),
        "APP_CENTER_ADDR=" .. center_addr,
        "CORE_NAMESPACE=" .. (center.core_namespace or (center.project:gsub("_", "-") .. "-core")),
        "APPS_NAMESPACE=" .. (center.apps_namespace or (center.project:gsub("_", "-") .. "-apps")),
        "PATH=/usr/local/bin:/usr/bin:/bin",
    }
    if center.crane_insecure then
        env[#env + 1] = "CRANE_INSECURE=1"
    end
    if center.crane_platform then
        env[#env + 1] = "CRANE_PLATFORM=" .. center.crane_platform
    end
    if center.app_storage_class then
        env[#env + 1] = "APP_STORAGE_CLASS=" .. center.app_storage_class
    end
    if center.app_volume_access_mode then
        env[#env + 1] = "APP_VOLUME_ACCESS_MODE=" .. center.app_volume_access_mode
    end
    if center.app_volume_size then
        env[#env + 1] = "APP_VOLUME_SIZE=" .. center.app_volume_size
    end
    for _, passthrough in ipairs({
        "HOME",
        "KUBECONFIG",
        "KUBERNETES_SERVICE_HOST",
        "KUBERNETES_SERVICE_PORT",
        "KUBERNETES_SERVICE_PORT_HTTPS",
        "DOCKER_CONFIG",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
    }) do
        local val = os.getenv(passthrough)
        if val and val ~= "" then
            env[#env + 1] = passthrough .. "=" .. val
        end
    end
    local deployer = center.deployer or "./deploy/k8s_deployer.lua"
    local child = require("agent_process").spawn("../server_template/bin/process_launcher", ".",
        { deployer, request.path, result.path }, env)
    local child_guard <close> = setmetatable({ child = child }, {
        __close = function(holder)
            if holder.child then
                if holder.child.terminate then pcall(holder.child.terminate, holder.child) end
                pcall(holder.child.close, holder.child)
                holder.child = nil
            end
        end,
    })
    local readers = 0
    if child.fds then
        local socket = require("skynet.socket")
        local out_fd, err_fd = child:fds()
        local function drain(fd)
            if not fd or fd < 0 then return end
            local ok_bind, id = pcall(socket.bind, fd)
            if not ok_bind or not id then
                pcall(unistd.close, fd)
                return
            end
            readers = readers + 1
            skynet.fork(function()
                pcall(function()
                    while socket.read(id) do end
                end)
                pcall(socket.close, id)
                pcall(unistd.close, fd)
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
    local timed_out = status == nil
    if timed_out and child.terminate then
        child:terminate()
        -- 异步等待 launcher 走完 200ms 宽限期并退出，避免 child:close() 阻塞工作线程。
        local reap_deadline = skynet.now() + 50
        while status == nil and skynet.now() < reap_deadline do
            skynet.sleep(1)
            status = child:poll()
        end
    end
    child_guard.child = nil
    child:close()
    local drain_deadline = skynet.now() + 20
    while readers > 0 and skynet.now() < drain_deadline do skynet.sleep(1) end
    assert(not timed_out and status == 0, timed_out and ("容器操作超时 " .. payload.action)
        or ("容器进程异常退出 " .. payload.action .. " code=" .. tostring(status)))
    local raw = assert(fs.read_file(result.path, MAX_RESULT_BYTES))
    assert(#raw > 0, "容器操作无结果 " .. payload.action)
    local response = json.decode(raw)
    if type(response.warning) == "string" and response.warning ~= "" then
        log.failure("app_center", "container " .. tostring(payload.app_id) .. "/" .. payload.action, response.warning)
    end
    assert(response.value ~= nil, response.error or ("容器操作失败 " .. payload.action))
    return response.value
end

function Deployment.cleanup_packages(id, extract_id)
    local ok, err = pcall(run_container, {
        action = "package-cleanup",
        app_id = id or "",
        extract_id = extract_id,
        root = config.app_center.client_package_root,
    }, ACTION_TIMEOUT_TICKS["package-cleanup"])
    if not ok then log.failure("app_center", "cleanup client package " .. (id or "all"), err) end
end

function Deployment.package(app)
    validate_app(app)
    local extract_id = crypt.hexencode(crypt.randomkey())
    local ok, result = pcall(run_container, {
        action = "package",
        app_id = app.app_id,
        image = app.image,
        extract_id = extract_id,
        root = config.app_center.client_package_root,
    }, config.app_center.client_package_timeout_ticks)
    if not ok then
        Deployment.cleanup_packages(app.app_id, extract_id)
        error(result, 0)
    end
    return result
end

function Deployment.manage(app, action, extra)
    validate_app(app)
    local payload = {
        action = action,
        app_id = app.app_id,
        image = app.image,
    }
    if extra then
        for key, value in pairs(extra) do payload[key] = value end
    end
    return run_container(payload, ACTION_TIMEOUT_TICKS[action] or 12000)
end

function Deployment.start(center, app)
    local doc = center.documents[app.app_id]
    local database = doc and not doc.removed and doc.database
    assert(database, "应用专属数据库未就绪")
    local registration_key = doc and not doc.removed and doc.registration_key
    assert(type(registration_key) == "string" and #registration_key == 64, "应用注册凭据未就绪")
    local approved = doc and not doc.removed and doc.approved
    local deploy = approved and approved.deploy or nil
    local sandbox
    if type(deploy) == "table" and type(deploy.sandboxes) == "table" then
        sandbox = {
            addr = assert(config.app_center.sandbox_manager_addr, "缺少沙盒管理器地址"),
            token = assert(doc.sandbox_token, "应用缺少沙盒鉴权令牌"),
        }
    end
    local started = Deployment.manage(app, "start", {
        deploy = deploy,
        sandbox = sandbox,
        registration_key = registration_key,
        app_env = AppEnvironment.resolve_env(deploy, doc and doc.settings),
        database = {
            host = config.database.host,
            port = config.database.port,
            name = database.name,
            username = database.username,
            password = database.password,
            authdb = config.app_center.user_authdb,
        },
    })
    local key = assert(started.key, "启动应用容器未返回注册凭据")
    local host = assert(type(started.host) == "string" and started.host ~= "" and started.host,
        "启动应用容器未返回应用主机地址")
    if app.key ~= key or app.host ~= host then
        app.address, app.endpoint, app.generation, app.last_seen = nil, nil, nil, nil
        app.count = 0
    end
    app.key = key
    app.host = host
    local deadline = skynet.now() + 6000
    while not app.address do
        assert(not center.freezing and skynet.now() < deadline, "等待应用注册超时")
        skynet.sleep(10)
    end
    app.enabled = true
end

function Deployment.stop(_, app)
    local wait_exit = false
    if app.address then
        local code, drained = rpc.call_timeout(DRAIN_TIMEOUT_TICKS, app.address, "drain", app.key, app.generation)
        if code == error_code.timeout then
            log.failure("app_center.deployment", "drain_timeout app=" .. tostring(app.app_id),
                "timeout_ticks=" .. tostring(DRAIN_TIMEOUT_TICKS))
        elseif code ~= error_code.succ or not drained then
            assert(not Deployment.manage(app, "inspect").running, "运行中的应用未完成清理")
        else
            local result, accepted = rpc.call(app.address, "finish", app.key, app.generation)
            assert(result == error_code.succ and accepted, "应用节点未接受关闭")
            app.address = nil
            wait_exit = true
        end
    end
    Deployment.manage(app, "stop", { wait_exit = wait_exit })
    app.key, app.host, app.address, app.endpoint, app.generation, app.last_seen = nil, nil, nil, nil, nil, nil
    app.count, app.enabled = 0, false
end

return Deployment
