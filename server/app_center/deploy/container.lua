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
local action, app, image = arg[1], arg[2], arg[3]
-- 客户端包操作再接收包目录和结果文件。容器操作再接收 App Center 按配置给出的本应用部署清单路径
-- （未挂载清单时为空）和附加环境变量 JSON。
local root, result_file, manifest, app_env
if action == "package" or action == "package-cleanup" then
    root, result_file = arg[4], arg[5]
else
    manifest = arg[4] ~= "" and arg[4] or nil
    assert(arg[5], "缺少应用附加环境变量")
    app_env = json.decode(arg[5])
end
local project = assert(os.getenv("APP_PROJECT"))
assert(project:match("^[a-z0-9][a-z0-9_-]*$") and (Frame.valid_app(app) or
    (action == "package-cleanup" and app == "")), "项目或应用 ID 无效")
local name = project .. "-app-" .. app
local labels = { ["io.skynet.project"] = project, ["io.skynet.app"] = app }

local function inspect()
    local record = engine.inspect(name, true)
    assert(not record or engine.matches(record.Config.Labels, labels), "容器名已被其他应用占用")
    return record
end

local function environment(record)
    local env = {}
    for _, entry in ipairs(record.Config.Env) do
        local key, value = entry:match("^([^=]+)=(.*)$")
        env[key] = value
    end
    return env
end

local function registration_key()
    local random <close> = assert(io.open("/dev/urandom", "rb"))
    local bytes = assert(random:read(32))
    assert(#bytes == 32)
    return (bytes:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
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

-- Compose 读取部署方挂载的受信任清单。应用凭据通过标准输入覆盖，只交给主服务。
local function start_compose(id, env)
    local values = compose_environment(id)
    local rendered = assert(compose.run(name, manifest, { "config", "--format", "json" }, nil, values),
        "解析应用部署清单失败")
    for _, volume in ipairs(AppEnvironment.external_volumes(rendered)) do
        engine.request("POST", "/volumes/create", { Name = volume })
    end
    local input = json.encode(AppEnvironment.main_service_overlay(app, name, labels, id, env))
    assert(
        compose.run(name, manifest, { "up", "-d", "--no-build", "--pull", "never", "--wait", app }, input, values),
        "启动应用组失败"
    )
end

local function start(record)
    local database = json.decode(io.read("a"))
    local env = {
        APP_ID = app,
        NODE_CONTROL_FILES = "1",
        APP_CENTER_PORT = assert(os.getenv("APP_CENTER_PORT")),
        SKYNET_CFG_CHANNEL = assert(os.getenv("SKYNET_CFG_CHANNEL")),
    }
    for key, value in pairs(app_env) do
        env[key] = value
    end
    local host = { NetworkMode = "host", Init = true, CapDrop = { "ALL" }, SecurityOpt = { "no-new-privileges:true" } }
    local id = engine.image_id(image)
    if record then
        local current = environment(record)
        local same = record.Image == id and
            (not manifest or record.Config.Labels["com.docker.compose.project"] == name)
        for key, value in pairs(env) do same = same and current[key] == value end
        -- JSON 对象的键顺序独立于数据库配置是否变更。
        local ok, previous = pcall(json.decode, current.APP_DATABASE_CONFIG or "")
        same = same and ok and type(previous) == "table"
        if same then
            for key, value in pairs(database) do same = same and previous[key] == value end
            for key in pairs(previous) do same = same and database[key] ~= nil end
        end
        if same then
            env.APP_DATABASE_CONFIG = current.APP_DATABASE_CONFIG
            env.APP_REGISTRATION_KEY = current.APP_REGISTRATION_KEY
        else
            if record.State.Running then return 3 end
            engine.remove(record.Id, false, false)
            record = nil
        end
    end
    env.APP_REGISTRATION_KEY = env.APP_REGISTRATION_KEY or registration_key()
    env.APP_DATABASE_CONFIG = env.APP_DATABASE_CONFIG or json.encode(database)
    if manifest then
        start_compose(id, env)
        return 0
    end
    if not record then
        local entries = {}
        for key, value in pairs(env) do entries[#entries + 1] = key .. "=" .. value end
        engine.request("POST", "/containers/create?name=" .. name,
            { Image = id, Labels = labels, Env = entries, HostConfig = host })
        record = assert(inspect())
    end
    if not record.State.Running then engine.start(record.Id) end
    return 0
end

local function operate()
    if action == "package" then
        return require("deploy.client_package_extract").package(project, app, image, assert(root))
    end
    if action == "package-cleanup" then
        require("deploy.client_package_extract").cleanup(project, app ~= "" and app or nil)
        return {}
    end
    if action == "retain" then
        -- containerd 镜像存储会删除失去全部标签的镜像。已批准的版本由应用专用标签保留，重建同名镜像不影响它。
        engine.tag(image, name, "approved")
        return { exit_code = 0 }
    end
    local record = inspect()
    if action == "start" then os.exit(start(record)) end
    if action == "inspect" then
        if record and record.State.Running then
            return {
                running = true,
                key = assert(environment(record)
                    .APP_REGISTRATION_KEY),
            }
        end
        return { running = false }
    end
    assert(action == "wait" or action == "stop" or action == "remove", "未知容器操作")
    if record then
        local path = "/containers/" .. record.Id
        if action == "stop" and record.State.Running then engine.request("POST", path .. "/stop") end
        if action == "wait" then
            local status = engine.request("POST", path .. "/wait").StatusCode
            assert(status == 0, "应用退出码 " .. tostring(status))
        end
        assert(not engine.inspect(record.Id).State.Running, "应用仍在运行")
        if action == "remove" then engine.remove(record.Id, false, false) end
    end
    if manifest then
        local values = compose_environment(image)
        local command = action == "remove" and { "down", "--volumes" } or { "stop" }
        assert(compose.run(name, manifest, command, nil, values), "停止应用组失败")
    end
    return { exit_code = 0 }
end

if result_file then
    local ok, value = pcall(operate)
    local output <close> = assert(io.open(result_file, "wb"))
    assert(output:write(json.encode(ok and { value = value } or { error = tostring(value):sub(1, 1024) })))
else
    print(json.encode(operate()))
end
