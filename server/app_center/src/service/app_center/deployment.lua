local skynet = require("skynet")
local crypto = require("helper.crypto")
local json = require("cjson")
local process_runner = require("helper.process_runner")
local config = require("etc.cfg")
local Frame = require("network.frame")
local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")
local AppEnvironment = require("app_environment")
local K8sCompiler = require("k8s_compiler")
local Deployment = {}

local ACTION_TIMEOUT_TICKS = {
    retain = 4500,
    inspect = 4500,
    start = 12000,
    stop = 12000,
    remove = 12000,
    logs = 3000,
    ["package-cleanup"] = 1500,
}

local function is_platform_app(id)
    local list = config.app_center and config.app_center.platform_apps
    if type(list) ~= "table" then return false end
    for _, item in ipairs(list) do
        if type(item) == "table" and item.app_id == id then
            return true
        end
    end
    return false
end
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
        APP_PROJECT = center.project,
        APP_CENTER_PORT = tostring(config.cluster.port),
        APP_CENTER_ADDR = center_addr,
        CORE_NAMESPACE = center.core_namespace or (center.project:gsub("_", "-") .. "-core"),
        APPS_NAMESPACE = center.apps_namespace or (center.project:gsub("_", "-") .. "-apps"),
        PATH = "/usr/local/bin:/usr/bin:/bin",
    }
    if center.crane_insecure then
        env.CRANE_INSECURE = "1"
    end
    if center.crane_platform then
        env.CRANE_PLATFORM = center.crane_platform
    end
    if center.app_storage_class then
        env.APP_STORAGE_CLASS = center.app_storage_class
    end
    if center.app_volume_access_mode then
        env.APP_VOLUME_ACCESS_MODE = center.app_volume_access_mode
    end
    if center.app_volume_size then
        env.APP_VOLUME_SIZE = center.app_volume_size
    end
    local deployer = center.deployer or "./deploy/k8s_deployer.lua"
    local ok, _, _, status, timed_out = process_runner.exec_binary(deployer, { request.path, result.path }, {
        skynet = skynet,
        cwd = ".",
        env = env,
        timeout_ms = timeout * 10,
        max_bytes = 64 * 1024,
    })
    assert(ok, timed_out and ("容器操作超时 " .. payload.action)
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

function Deployment.sync_pull_secret(opts)
    assert(type(opts) == "table", "缺少拉镜 Secret 参数")
    return run_container({
        action = "sync-pull-secret",
        app_id = "",
        secret_name = opts.name or "skynet-apps-gitea-pull",
        server = assert(opts.server, "缺少拉镜仓库地址"),
        username = assert(opts.username, "缺少拉镜账号"),
        password = assert(opts.password, "缺少拉镜凭据"),
    }, ACTION_TIMEOUT_TICKS.retain)
end

function Deployment.package(app, opts)
    validate_app(app)
    local extract_id = crypto.random_hex(8)
    local payload = {
        action = "package",
        app_id = app.app_id,
        image = app.image,
        extract_id = extract_id,
        root = config.app_center.client_package_root,
    }
    if type(opts) == "table" then
        if opts.allow_sandboxes == true then
            payload.allow_sandboxes = true
        end
        if opts.insecure ~= nil then
            payload.insecure = opts.insecure == true
        end
        if type(opts.registry_auth) == "table" then
            payload.registry_auth = opts.registry_auth
        end
    end
    local ok, result = pcall(run_container, payload, config.app_center.client_package_timeout_ticks)
    if not ok then
        Deployment.cleanup_packages(app.app_id, extract_id)
        error(result, 0)
    end
    return result
end

function Deployment.manage(app, action, extra)
    validate_app(app)
    assert(app.slot == nil or app.slot == "prod" or app.slot == "test", "应用槽位无效")
    local payload = {
        action = action,
        app_id = app.app_id,
        image = app.image,
        slot = app.slot == "test" and "test" or "prod",
    }
    if extra then
        for key, value in pairs(extra) do payload[key] = value end
    end
    return run_container(payload, ACTION_TIMEOUT_TICKS[action] or 12000)
end

function Deployment.logs(app_id, tail_lines)
    assert(Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id), "应用 ID 无效")
    local lines = 100
    if tail_lines ~= nil then
        lines = type(tail_lines) == "number" and math.tointeger(tail_lines) or nil
        assert(lines and lines >= 1 and lines <= 500, "日志行数须为 1–500 的整数")
    end
    return run_container({
        action = "logs",
        app_id = app_id,
        slot = "test",
        tail_lines = lines,
    }, ACTION_TIMEOUT_TICKS.logs)
end

function Deployment.inspect_source(app_id, image_id)
    validate_app({ app_id = app_id, image = image_id })
    assert(image_id:find("@sha256:", 1, true), "抽码镜像必须锁定 @sha256 摘要")
    return run_container({
        action = "inspect-source",
        app_id = app_id,
        image = image_id,
    }, config.app_center.client_package_timeout_ticks)
end

function Deployment.start(center, app)
    local doc = center.documents[app.app_id]
    local is_test = app.slot == "test"
    local database, registration_key, deploy, sandbox, app_builder_addr, internal_targets, saved_settings, test_quota
    if is_test then
        database = doc and doc.test_database
        assert(database, "测试槽专属数据库未就绪")
        registration_key = doc and doc.test_registration_key
        assert(type(registration_key) == "string" and #registration_key == 64, "测试槽注册凭据未就绪")
        local test_slot = doc and doc.test_slot
        deploy = test_slot and test_slot.deploy or nil
        -- 测试槽严禁读取正式槽已保存参数（含机密参数），仅使用独立测试参数 test_settings 与非机密默认值。
        saved_settings = doc and doc.test_settings or nil
        test_quota = K8sCompiler.normalize_test_quota(doc and doc.test_quota)
    else
        database = doc and not doc.removed and doc.database
        assert(database, "应用专属数据库未就绪")
        registration_key = doc and not doc.removed and doc.registration_key
        assert(type(registration_key) == "string" and #registration_key == 64, "应用注册凭据未就绪")
        local approved = doc and not doc.removed and doc.approved
        deploy = approved and approved.deploy or nil
        saved_settings = doc and doc.settings
        if type(deploy) == "table" and type(deploy.sandboxes) == "table" then
            sandbox = {
                addr = assert(config.app_center.sandbox_manager_addr, "缺少沙盒管理器地址"),
                token = assert(doc.sandbox_token, "应用缺少沙盒鉴权令牌"),
            }
            if config.app_center.platform_web_target then
                internal_targets = {
                    platform_web = config.app_center.platform_web_target,
                }
            end
        end
        if is_platform_app(app.app_id) and config.app_center.app_builder_addr then
            app_builder_addr = config.app_center.app_builder_addr
        end
    end
    local gitea_cfg = center._gitea_config and center:_gitea_config() or config.app_center.gitea
    local gitea_port = nil
    if type(gitea_cfg) == "table" and type(gitea_cfg.url) == "string" then
        local parsed_port = gitea_cfg.url:match("^https?://[^/]+:(%d+)")
        if parsed_port then
            gitea_port = tonumber(parsed_port)
        elseif gitea_cfg.url:sub(1, 8) == "https://" then
            gitea_port = 443
        else
            gitea_port = 80
        end
    end
    local started = Deployment.manage(app, "start", {
        is_platform_app = is_platform_app(app.app_id),
        deploy = deploy,
        test_quota = test_quota,
        sandbox = sandbox,
        app_builder_addr = app_builder_addr,
        internal_targets = internal_targets,
        deploy_mode = config.app_center.deploy_mode or "local",
        mongo_port = config.database.port,
        mongo_egress_cidrs = config.app_center.mongo_egress_cidrs,
        gitea_port = gitea_port,
        gitea_egress_cidrs = config.app_center.gitea_egress_cidrs,
        image_pull_secret = (not is_platform_app(app.app_id) and center.gitea_pull_secret_synced == true)
            and "skynet-apps-gitea-pull" or nil,
        registration_key = registration_key,
        app_env = AppEnvironment.resolve_env(deploy, saved_settings, { omit_secret_defaults = is_test }),
        database = {
            host = config.database.host,
            port = config.database.port,
            name = database.name,
            username = database.username,
            password = database.password,
            authdb = config.app_center.user_authdb,
        },
    })
    local host = assert(type(started.host) == "string" and started.host ~= "" and started.host,
        "启动应用容器未返回应用主机地址")
    if app.key ~= registration_key or app.host ~= host then
        app.address, app.endpoint, app.generation, app.last_seen = nil, nil, nil, nil
        app.count = 0
    end
    app.key = registration_key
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
