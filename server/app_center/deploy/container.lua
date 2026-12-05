#!../server_template/bin/lua
package.cpath = "./luaclib/?.so;../server_template/luaclib/?.so;" .. package.cpath
package.path = "./?.lua;./src/lualib/?.lua;./src/lualib/?/init.lua;./src/service/?.lua;./src/service/?/init.lua;"
    .. "../server_template/src/lualib/?.lua;../server_template/src/lualib/?/init.lua;"
    .. "../server_template/src/lualib/base/?.lua;" .. package.path
local engine = require("docker.engine")
local compose = require("docker.compose")
local json = require("cjson")
local Frame = require("network.frame")
local AppEnvironment = require("app_environment")
-- Compose 使用 YAML 读取 JSON 覆盖，保留 URL 中的斜杠。
json.encode_escape_forward_slash(false)

local req_file = assert(arg[1], "缺少请求文件")
local result_file = assert(arg[2], "缺少结果文件")

local function read_request(path)
    local cleanup <close> = setmetatable({}, {
        __close = function() os.remove(path) end,
    })
    local file <close> = assert(io.open(path, "rb"))
    local raw = assert(file:read("a"))
    return json.decode(raw)
end

local function environment(record)
    local env = {}
    for _, entry in ipairs(record.Config.Env or {}) do
        local key, value = entry:match("^([^=]+)=(.*)$")
        if key then env[key] = value end
    end
    return env
end

local function registration_key()
    local random <close> = assert(io.open("/dev/urandom", "rb"))
    local bytes = assert(random:read(32))
    assert(#bytes == 32)
    return (bytes:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
end

local function operate()
    local req = read_request(req_file)
    assert(type(req) == "table", "无效容器请求")
    local action = assert(req.action, "缺少容器操作")
    local app = req.app_id or ""
    local image = req.image or ""
    local manifest = type(req.manifest) == "string" and req.manifest ~= "" and req.manifest or nil
    local app_env = type(req.app_env) == "table" and req.app_env or {}
    local project = assert(os.getenv("APP_PROJECT"))
    assert(project:match("^[a-z0-9][a-z0-9_-]*$") and (Frame.valid_app(app) or
        (action == "package-cleanup" and app == "")), "项目或应用 ID 无效")
    if action == "package" then
        return require("deploy.client_package_extract").package(project, app, image, assert(req.root))
    end
    if action == "package-cleanup" then
        require("deploy.client_package_extract").cleanup(project, app ~= "" and app or nil)
        return {}
    end

    local name = project .. "-app-" .. app
    local labels = { ["io.skynet.project"] = project, ["io.skynet.app"] = app }

    local function inspect()
        local record = engine.inspect(name, true)
        assert(not record or engine.matches(record.Config.Labels, labels), "容器名已被其他应用占用")
        return record
    end

    local function compose_environment(image_id)
        local values = { APP_PROJECT = project }
        if image_id and image_id ~= "" then
            values.APP_IMAGE = image_id
        end
        for key, value in pairs(app_env) do
            values[key] = value
        end
        return values
    end

    -- 统一走 docker compose 启停；数据库与注册凭据仅放进 -f - 的主服务覆盖层，不进入进程环境变量。
    local function start_compose(image_id, container_labels, env)
        local values = compose_environment(image_id)
        local overlay = manifest
            and AppEnvironment.main_service_overlay(app, name, container_labels, image_id, env)
            or AppEnvironment.default_compose(app, name, container_labels, image_id, env)
        local input = json.encode(overlay)
        assert(
            compose.run(name, manifest, { "up", "-d", "--no-build", "--pull", "never", "--wait", app }, input, values),
            "启动应用组失败"
        )
    end

    if action == "retain" then
        -- containerd 镜像存储会删除失去全部标签的镜像。已批准的版本由应用专用标签保留，重建同名镜像不影响它。
        engine.tag(image, name, "approved")
        return { exit_code = 0 }
    end

    local record = inspect()
    if action == "inspect" then
        if record and record.State.Running then
            return {
                running = true,
                key = assert(environment(record).APP_REGISTRATION_KEY),
            }
        end
        return { running = false }
    end

    if action == "start" then
        local database = assert(type(req.database) == "table" and req.database, "缺少应用数据库配置")
        local env = {
            APP_ID = app,
            APP_CENTER_PORT = assert(os.getenv("APP_CENTER_PORT")),
        }
        for key, value in pairs(app_env) do
            env[key] = value
        end
        local env_keys = {}
        for key in pairs(env) do env_keys[#env_keys + 1] = key end
        table.sort(env_keys)
        local expected_env_keys = table.concat(env_keys, ",")
        local container_labels = {
            ["io.skynet.project"] = project,
            ["io.skynet.app"] = app,
            ["io.skynet.env-keys"] = expected_env_keys,
        }
        local id = engine.image_id(image)
        if record then
            local current = environment(record)
            local same = record.Image == id
                and record.Config.Labels["com.docker.compose.project"] == name
                and record.Config.Labels["io.skynet.env-keys"] == expected_env_keys
            for key, value in pairs(env) do same = same and current[key] == value end
            -- JSON 对象的键顺序独立于数据库配置是否变更。
            local ok_db, previous = pcall(json.decode, current.APP_DATABASE_CONFIG or "")
            same = same and ok_db and type(previous) == "table"
            if same then
                for key, value in pairs(database) do same = same and previous[key] == value end
                for key in pairs(previous) do same = same and database[key] ~= nil end
            end
            if same then
                env.APP_DATABASE_CONFIG = current.APP_DATABASE_CONFIG
                env.APP_REGISTRATION_KEY = current.APP_REGISTRATION_KEY
            else
                if record.State.Running then
                    engine.request("POST", "/containers/" .. record.Id .. "/stop")
                end
                engine.remove(record.Id, false, false)
                record = nil
            end
        end
        env.APP_REGISTRATION_KEY = env.APP_REGISTRATION_KEY or registration_key()
        env.APP_DATABASE_CONFIG = env.APP_DATABASE_CONFIG or json.encode(database)
        start_compose(id, container_labels, env)
        return { key = env.APP_REGISTRATION_KEY }
    end

    if action == "stop" then
        local warning
        if record then
            local path = "/containers/" .. record.Id
            if req.wait_exit then
                local status = engine.wait(record.Id, 15)
                if status == nil then
                    warning = "等待应用退出超时，改用强制停止"
                    engine.request("POST", path .. "/stop")
                elseif status ~= 0 then
                    warning = "应用非正常退出 code=" .. tostring(status)
                end
            elseif record.State.Running then
                engine.request("POST", path .. "/stop")
            end
            assert(not engine.inspect(record.Id).State.Running, "应用仍在运行")
        end
        local values = compose_environment(image)
        assert(compose.run(name, manifest, { "stop" }, nil, values), "停止应用组失败")
        return { exit_code = 0 }, warning
    end

    if action == "remove" then
        local values = compose_environment(image)
        assert(compose.run(name, manifest, { "down", "--volumes" }, nil, values), "清理应用组失败")
        local remaining = inspect()
        if remaining then
            assert(not remaining.State.Running, "应用仍在运行")
            engine.remove(remaining.Id, false, true)
        end
        return { exit_code = 0 }
    end

    error("未知容器操作: " .. tostring(action))
end

local ok, value, warning = pcall(operate)
local output <close> = assert(io.open(result_file, "wb"))
local payload = ok and { value = value, warning = warning } or { error = tostring(value):sub(1, 1024) }
assert(output:write(json.encode(payload)))
