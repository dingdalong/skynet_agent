#!../server_template/bin/lua
package.cpath = "./luaclib/?.so;../server_template/luaclib/?.so;" .. package.cpath
package.path = "./?.lua;./src/lualib/?.lua;./src/lualib/?/init.lua;./src/service/?.lua;./src/service/?/init.lua;"
    .. "../server_template/src/lualib/?.lua;../server_template/src/lualib/?/init.lua;"
    .. "../server_template/src/lualib/base/?.lua;" .. package.path

local json = require("cjson")
local time = require("posix.time")
local Frame = require("network.frame")
local kubectl = require("k8s.kubectl")
local compiler = require("k8s_compiler")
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

local function registration_key()
    local random <close> = assert(io.open("/dev/urandom", "rb"))
    local bytes = assert(random:read(32))
    assert(#bytes == 32)
    return (bytes:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
end

local function sleep_ms(ms)
    local sec = math.floor(ms / 1000)
    local nsec = (ms % 1000) * 1000000
    time.nanosleep({ tv_sec = sec, tv_nsec = nsec })
end

local function apply_one(ns, obj)
    local ok, _, stderr = kubectl.apply(ns, json.encode(obj), {
        field_manager = "skynet-app-center",
    })
    assert(ok, string.format("下发 %s/%s 失败: %s", tostring(obj.kind), tostring(obj.metadata.name), tostring(stderr)))
end

local function wait_pods_gone(ns, app_id, timeout_ms)
    local selector = "skynet.io/role=app,skynet.io/app=" .. app_id
    local elapsed = 0
    while elapsed < timeout_ms do
        local list = kubectl.get_json(ns, "pods", nil, { selector = selector, timeout_ms = 10000 })
        if list and type(list.items) == "table" and #list.items == 0 then
            return true
        end
        sleep_ms(300)
        elapsed = elapsed + 300
    end
    return false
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

    local core_ns = os.getenv("CORE_NAMESPACE") or (project:gsub("_", "-") .. "-core")
    local apps_ns = os.getenv("APPS_NAMESPACE") or (project:gsub("_", "-") .. "-apps")

    if action == "package" then
        return require("deploy.client_package_extract").package(project, app, image, assert(req.root), req.extract_id)
    end
    if action == "package-cleanup" then
        require("deploy.client_package_extract").cleanup(project, app ~= "" and app or nil, req.root, req.extract_id)
        return {}
    end

    if action == "retain" then
        assert(type(image) == "string" and image:find("@sha256:", 1, true), "待批准主镜像必须锁定 @sha256 摘要")
        if type(req.sandbox_images) == "table" then
            for _, item in ipairs(req.sandbox_images) do
                if type(item) == "table" and type(item.image_id) == "string" and item.image_id ~= "" then
                    assert(item.image_id:find("@sha256:", 1, true), "待批准沙盒镜像必须锁定 @sha256 摘要")
                end
            end
        end
        return { exit_code = 0 }
    end

    local app_name = compiler.app_name(app)
    local secret_name = compiler.secret_name(app)
    local pvc_name = compiler.pvc_name(app)
    local sb_policy_name = compiler.sandbox_policy_name(app)

    if action == "inspect" then
        local dep = kubectl.get_json(apps_ns, "deployment", app_name, { timeout_ms = 10000 })
        if not dep then
            return { running = false }
        end
        local desired = dep.spec and dep.spec.replicas or 0
        local ready = dep.status and dep.status.readyReplicas or 0
        return { running = desired > 0 and ready > 0 }
    end

    if action == "start" then
        local database = assert(type(req.database) == "table" and req.database, "缺少应用数据库配置")
        local deploy = type(req.deploy) == "table" and req.deploy or {}
        local center_addr = os.getenv("APP_CENTER_ADDR")
            or ("127.0.0.1:" .. assert(os.getenv("APP_CENTER_PORT"), "缺少 APP_CENTER_ADDR"))

        -- 沿用现存 Secret 中的 APP_REGISTRATION_KEY 与 runtime-revision；内容变更时递增版本号并同步至 Deployment。
        local existing_secret, sec_err = kubectl.get_json(apps_ns, "secret", secret_name, { timeout_ms = 15000 })
        if not existing_secret and sec_err ~= "not_found" then
            error("读取现存应用 Secret 失败: " .. tostring(sec_err))
        end
        local current_env, current_rev = compiler.decode_secret(existing_secret)
        local reg_key = (type(current_env.APP_REGISTRATION_KEY) == "string" and #current_env.APP_REGISTRATION_KEY == 64)
            and current_env.APP_REGISTRATION_KEY or registration_key()

        local desired_env = {
            APP_ID = app,
            APP_REGISTRATION_KEY = reg_key,
            APP_CENTER_ADDR = center_addr,
            CLUSTER_BIND_HOST = "0.0.0.0",
            APP_CLUSTER_PORT = tostring(compiler.APP_CLUSTER_PORT),
        }
        if type(req.sandbox) == "table" then
            desired_env.SANDBOX_MANAGER_ADDR = assert(req.sandbox.addr, "缺少沙盒管理器地址")
            desired_env.APP_SANDBOX_TOKEN = assert(req.sandbox.token, "缺少沙盒鉴权令牌")
        end
        for key, value in pairs(app_env) do
            desired_env[key] = value
        end
        desired_env.APP_DATABASE_CONFIG = json.encode(database)

        local next_rev = current_rev
        local secret_needs_write = existing_secret == nil or current_rev < 1
            or compiler.secret_changed(current_env, desired_env, database)
        if secret_needs_write then
            next_rev = math.max(1, current_rev + 1)
            if existing_secret == nil then
                next_rev = 1
            end
        else
            -- 保持现有数据库配置序列化一致，避免无意义变更。
            desired_env.APP_DATABASE_CONFIG = current_env.APP_DATABASE_CONFIG
        end

        local compile_opts = {
            project = project,
            app_id = app,
            image = image,
            core_namespace = core_ns,
            apps_namespace = apps_ns,
            deploy = deploy,
            env = desired_env,
            runtime_revision = next_rev,
            storage_class = os.getenv("APP_STORAGE_CLASS"),
            volume_access_mode = os.getenv("APP_VOLUME_ACCESS_MODE") or "ReadWriteOnce",
            volume_size = os.getenv("APP_VOLUME_SIZE") or "10Gi",
            replicas = 1,
        }

        local pvc = compiler.pvc(compile_opts)
        if pvc then
            -- PVC 规格创建后大多不可变，已存在则跳过重复写入。
            local existing_pvc, pvc_err = kubectl.get_json(apps_ns, "pvc", pvc_name, { timeout_ms = 15000 })
            if not existing_pvc then
                assert(pvc_err == "not_found", "查询应用 PVC 失败: " .. tostring(pvc_err))
                apply_one(apps_ns, pvc)
            end
        end

        if secret_needs_write then
            apply_one(apps_ns, compiler.runtime_secret(compile_opts))
        end
        apply_one(apps_ns, compiler.headless_service(compile_opts))
        apply_one(apps_ns, compiler.app_network_policy(compile_opts))

        local sb_policy = compiler.sandbox_network_policy(compile_opts)
        if sb_policy then
            apply_one(apps_ns, sb_policy)
        else
            kubectl.delete(apps_ns, "networkpolicy", sb_policy_name)
        end

        apply_one(apps_ns, compiler.deployment(compile_opts))

        return {
            key = reg_key,
            host = compiler.headless_host(app, apps_ns),
        }
    end

    if action == "stop" then
        local warning
        local dep = kubectl.get_json(apps_ns, "deployment", app_name, { timeout_ms = 10000 })
        if dep then
            local ok, stderr = kubectl.scale(apps_ns, "deployment/" .. app_name, 0, { timeout_ms = 20000 })
            assert(ok, "停用缩容应用 Deployment 失败: " .. tostring(stderr))
            if not wait_pods_gone(apps_ns, app, 25000) then
                warning = "等待应用 Pod 退出超时"
            end
        end
        return { exit_code = 0 }, warning
    end

    if action == "remove" then
        local ok_d, err_d = kubectl.delete(apps_ns, "deployment", app_name, { timeout_ms = 30000 })
        assert(ok_d, "删除应用 Deployment 失败: " .. tostring(err_d))
        kubectl.delete(apps_ns, "service", app_name, { timeout_ms = 15000 })
        kubectl.delete(apps_ns, "secret", secret_name, { timeout_ms = 15000 })
        kubectl.delete(apps_ns, "networkpolicy", app_name, { timeout_ms = 15000 })
        kubectl.delete(apps_ns, "networkpolicy", sb_policy_name, { timeout_ms = 15000 })
        -- 先删尽所有挂载该 PVC 的沙盒 Pod，再删除应用私有 PVC。
        kubectl.delete(apps_ns, "pod", nil, {
            selector = "skynet.io/role=sandbox,skynet.io/app=" .. app,
            grace_period = 2,
            timeout_ms = 30000,
        })
        wait_pods_gone(apps_ns, app, 20000)
        local ok_pvc, err_pvc = kubectl.delete(apps_ns, "pvc", pvc_name, { timeout_ms = 30000 })
        assert(ok_pvc, "删除应用 PVC 失败: " .. tostring(err_pvc))
        return { exit_code = 0 }
    end

    error("未知容器操作: " .. tostring(action))
end

local ok, value, warning = pcall(operate)
local output <close> = assert(io.open(result_file, "wb"))
local payload = ok and { value = value, warning = warning } or { error = tostring(value):sub(1, 1024) }
assert(output:write(json.encode(payload)))
