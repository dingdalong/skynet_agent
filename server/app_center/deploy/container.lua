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
    local app_env = type(req.app_env) == "table" and req.app_env or {}
    local project = assert(os.getenv("APP_PROJECT"))
    assert(project:match("^[a-z0-9][a-z0-9_-]*$") and (Frame.valid_app(app) or
        (action == "package-cleanup" and app == "")), "项目或应用 ID 无效")
    if action == "package" then
        return require("deploy.client_package_extract").package(project, app, image, assert(req.root), req.extract_id)
    end
    if action == "package-cleanup" then
        require("deploy.client_package_extract").cleanup(project, app ~= "" and app or nil, req.root, req.extract_id)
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
        return values
    end

    -- 统一走 docker compose 启停；全部业务应用均使用平台生成的单容器受限 Compose，凭据与参数仅放进 stdin 覆盖层。
    local function start_compose(image_id, container_labels, env, options)
        local values = compose_environment(image_id)
        local overlay = AppEnvironment.default_compose(app, name, container_labels, image_id, env, options)
        local input = json.encode(overlay)
        assert(
            compose.run(name, nil, { "up", "-d", "--no-build", "--pull", "never", "--wait", app }, input, values),
            "启动应用组失败"
        )
    end

    if action == "retain" then
        -- containerd 镜像存储会删除失去全部标签的镜像。已批准的主镜像与全部沙盒镜像均由专用标签锁定。
        engine.tag(image, name, "approved")
        if type(req.sandbox_images) == "table" then
            for _, item in ipairs(req.sandbox_images) do
                if type(item) == "table" and type(item.image_id) == "string" and item.image_id ~= "" then
                    local repo = string.format("%s-sb-%s-%s", name, tostring(item.template), tostring(item.container))
                    engine.tag(item.image_id, repo, "approved")
                end
            end
        end
        return { exit_code = 0 }
    end

    local record = inspect()
    if action == "inspect" then
        return { running = record ~= nil and record.State.Running == true }
    end

    if action == "start" then
        local database = assert(type(req.database) == "table" and req.database, "缺少应用数据库配置")
        local deploy = type(req.deploy) == "table" and req.deploy or nil
        local mount_path = deploy and type(deploy.volume_mount_path) == "string"
            and deploy.volume_mount_path ~= "" and deploy.volume_mount_path or nil
        local memory_mib = deploy and math.tointeger(deploy.memory_mib) or nil
        local volume_opt
        if mount_path then
            local vol_name = project .. "_vol_" .. app
            engine.ensure_volume(vol_name, labels)
            volume_opt = { name = vol_name, mount_path = mount_path }
        end
        local env = {
            APP_ID = app,
            APP_CENTER_PORT = assert(os.getenv("APP_CENTER_PORT")),
        }
        if type(req.sandbox) == "table" then
            env.SANDBOX_MANAGER_ADDR = assert(req.sandbox.addr, "缺少沙盒管理器地址")
            env.APP_SANDBOX_TOKEN = assert(req.sandbox.token, "缺少沙盒鉴权令牌")
        end
        for key, value in pairs(app_env) do
            env[key] = value
        end
        local env_keys = {}
        for key in pairs(env) do env_keys[#env_keys + 1] = key end
        table.sort(env_keys)
        local expected_env_keys = table.concat(env_keys, ",")
        local expected_mount = mount_path or ""
        local expected_memory = tostring(memory_mib or "")
        local container_labels = {
            ["io.skynet.project"] = project,
            ["io.skynet.app"] = app,
            ["io.skynet.env-keys"] = expected_env_keys,
            ["io.skynet.volume-mount"] = expected_mount,
            ["io.skynet.memory-mib"] = expected_memory,
        }
        local id = engine.image_id(image)
        if record then
            local current = environment(record)
            local same = record.Image == id
                and record.Config.Labels["com.docker.compose.project"] == name
                and record.Config.Labels["io.skynet.env-keys"] == expected_env_keys
                and (record.Config.Labels["io.skynet.volume-mount"] or "") == expected_mount
                and (record.Config.Labels["io.skynet.memory-mib"] or "") == expected_memory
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
        start_compose(id, container_labels, env, { volume = volume_opt, memory_mib = memory_mib })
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
        return { exit_code = 0 }, warning
    end

    if action == "remove" then
        local has_compose = record ~= nil
            or #(engine.list({ ["com.docker.compose.project"] = name }) or {}) > 0
        if has_compose then
            local values = compose_environment(image)
            assert(compose.run(name, nil, { "down", "--volumes", "--remove-orphans" }, nil, values),
                "清理应用组失败")
        end
        -- Docker Compose v2 只按 oneoff=False 识别孤儿；过渡期间 broker 创建的沙盒容器无该标签，需按项目标签兜底清干净再删卷。
        for _, orphan in ipairs(engine.list({ ["com.docker.compose.project"] = name }) or {}) do
            if orphan.Id then
                engine.remove(orphan.Id, true, true, true)
            end
        end
        local remaining = inspect()
        if remaining then
            assert(not remaining.State.Running, "应用仍在运行")
            engine.remove(remaining.Id, false, true)
        end
        for _, vol in ipairs(engine.list_volumes(labels)) do
            if vol.Name then
                engine.remove_volume(vol.Name, false, true)
            end
        end
        return { exit_code = 0 }
    end

    error("未知容器操作: " .. tostring(action))
end

local ok, value, warning = pcall(operate)
local output <close> = assert(io.open(result_file, "wb"))
local payload = ok and { value = value, warning = warning } or { error = tostring(value):sub(1, 1024) }
assert(output:write(json.encode(payload)))
