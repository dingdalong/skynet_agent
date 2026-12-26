#!../skynet_base/bin/lua
local export_path = dofile("../skynet_base/etc/export_path.lua")
local cfg = export_path.load("etc/config")
package.cpath = cfg.lua_cpath .. ";" .. package.cpath
package.path = cfg.lua_path .. ";" .. package.path

local json = require("cjson")
local time = require("posix.time")
local Frame = require("network.frame")
local kubectl = require("k8s.kubectl")
local names = require("k8s.names")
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

local function wait_pods_gone(ns, selector, timeout_ms)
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
        ((action == "package-cleanup" or action == "sync-pull-secret") and app == "")), "项目或应用 ID 无效")

    local core_ns = os.getenv("CORE_NAMESPACE") or (project:gsub("_", "-") .. "-core")
    local apps_ns = os.getenv("APPS_NAMESPACE") or (project:gsub("_", "-") .. "-apps")

    if action == "sync-pull-secret" then
        local secret_obj = compiler.pull_secret({
            project = project,
            apps_namespace = apps_ns,
            name = req.secret_name,
            server = assert(req.server, "缺少拉镜仓库地址"),
            username = assert(req.username, "缺少拉镜账号"),
            password = assert(req.password, "缺少拉镜凭据"),
        })
        apply_one(apps_ns, secret_obj)
        return { exit_code = 0 }
    end

    if action == "package" then
        return require("deploy.client_package_extract").package(project, app, image, assert(req.root), req.extract_id, {
            allow_sandboxes = req.allow_sandboxes == true,
            insecure = req.insecure,
            registry_auth = req.registry_auth,
        })
    end
    if action == "package-cleanup" then
        require("deploy.client_package_extract").cleanup(project, app ~= "" and app or nil, req.root, req.extract_id)
        return {}
    end
    if action == "inspect-source" then
        return require("deploy.review_source_extract").inspect(image)
    end

    if action == "retain" then
        assert(type(image) == "string" and image:find("@sha256:", 1, true), "待批准主镜像必须锁定 @sha256 摘要")
        if req.sandbox_images ~= nil then
            assert(type(req.sandbox_images) == "table", "待批准沙盒镜像列表格式无效")
            for _, item in ipairs(req.sandbox_images) do
                assert(type(item) == "table" and type(item.image_id) == "string"
                    and item.image_id ~= "" and item.image_id:find("@sha256:", 1, true),
                    "待批准沙盒镜像必须锁定 @sha256 摘要")
            end
        end
        return { exit_code = 0 }
    end

    local slot = names.normalize_slot(req.slot)
    local role = names.slot_role(slot)
    local app_hash = names.app_hash(app)
    local app_name = names.slot_app_name(app, slot)
    local pvc_name = names.pvc_name(app, slot)

    if action == "inspect" then
        local dep, err = kubectl.get_json(apps_ns, "deployment", app_name, { timeout_ms = 10000 })
        if not dep then
            assert(err == "not_found", "查询应用 Deployment 失败: " .. tostring(err))
            return { running = false }
        end
        local desired = dep.spec and dep.spec.replicas or 0
        local ready = dep.status and dep.status.readyReplicas or 0
        return { running = desired > 0 and ready > 0 }
    end

    if action == "logs" then
        assert(slot == "test", "仅允许读取测试槽 Pod 日志")
        local tail_lines = 100
        if req.tail_lines ~= nil then
            tail_lines = type(req.tail_lines) == "number" and math.tointeger(req.tail_lines) or nil
            assert(tail_lines and tail_lines >= 1 and tail_lines <= 500, "日志行数须为 1–500 的整数")
        end
        local list, err = kubectl.get_json(apps_ns, "pods", nil, {
            selector = "skynet.io/app-hash=" .. app_hash .. ",skynet.io/role=app-test",
            timeout_ms = 10000,
        })
        assert(list ~= nil or err == "not_found", "查询测试槽 Pod 列表失败: " .. tostring(err))
        local expected_prefix = names.test_app_name(app) .. "-"
        local chosen
        for _, item in ipairs(list and type(list.items) == "table" and list.items or {}) do
            local meta = type(item.metadata) == "table" and item.metadata or nil
            local labels = meta and type(meta.labels) == "table" and meta.labels or nil
            local pod_name = meta and meta.name or ""
            if type(pod_name) == "string" and pod_name:sub(1, #expected_prefix) == expected_prefix
                and labels and labels["skynet.io/role"] == "app-test" and labels["skynet.io/app"] == app then
                if not chosen then
                    chosen = item
                else
                    local cur_ts = (item.metadata and item.metadata.creationTimestamp) or ""
                    local prev_ts = (chosen.metadata and chosen.metadata.creationTimestamp) or ""
                    if cur_ts > prev_ts then
                        chosen = item
                    end
                end
            end
        end
        if not chosen then
            return { found = false, pod = "", logs = "" }
        end
        local pod_name = chosen.metadata.name
        local ok_logs, stdout, stderr = kubectl.logs(apps_ns, pod_name, {
            container = "app",
            tail = tail_lines,
            limit_bytes = 65536,
            timestamps = true,
            timeout_ms = 15000,
        })
        assert(ok_logs, "读取测试槽日志失败: " .. tostring(stderr))
        return { found = true, pod = pod_name, logs = stdout or "" }
    end

    if action == "start" then
        local database = assert(type(req.database) == "table" and req.database, "缺少应用数据库配置")
        local reg_key = assert(type(req.registration_key) == "string" and #req.registration_key == 64
            and req.registration_key, "缺少应用注册凭据")
        local deploy = assert(type(req.deploy) == "table" and req.deploy, "缺少应用部署清单")
        if slot == "test" then
            compiler.assert_test_quota(deploy, req.test_quota)
        end
        local center_addr = os.getenv("APP_CENTER_ADDR")
            or ("127.0.0.1:" .. assert(os.getenv("APP_CENTER_PORT"), "缺少 APP_CENTER_ADDR"))

        local desired_env = compiler.runtime_env({
            app_id = app,
            slot = slot,
            deploy = deploy,
            database = database,
            registration_key = reg_key,
            center_addr = center_addr,
            sandbox = slot == "prod" and req.sandbox or nil,
            app_builder_addr = slot == "prod" and req.app_builder_addr or nil,
            app_env = app_env,
        })

        local env_hash = compiler.env_hash(desired_env)
        local env_secret_name = names.env_secret_name(app, env_hash, slot)

        local compile_opts = {
            project = project,
            app_id = app,
            slot = slot,
            is_platform_app = req.is_platform_app == true,
            image = image,
            core_namespace = core_ns,
            apps_namespace = apps_ns,
            deploy = deploy,
            env = desired_env,
            env_hash = env_hash,
            env_secret_name = env_secret_name,
            app_builder_addr = slot == "prod" and req.app_builder_addr or nil,
            internal_targets = slot == "prod" and req.internal_targets or nil,
            deploy_mode = req.deploy_mode or "local",
            mongo_port = req.mongo_port,
            mongo_egress_cidrs = req.mongo_egress_cidrs,
            gitea_port = req.gitea_port,
            gitea_egress_cidrs = req.gitea_egress_cidrs,
            image_pull_secret = req.image_pull_secret,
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

        -- Secret 按内容哈希命名且声明 immutable: true，内容不变直接复用，变更则新建并由 Deployment 切换引用。
        local existing_secret, sec_err = kubectl.get_json(apps_ns, "secret", env_secret_name, { timeout_ms = 15000 })
        if not existing_secret then
            assert(sec_err == "not_found", "查询应用 Secret 失败: " .. tostring(sec_err))
            local ok_sec, _, err_sec = kubectl.create(apps_ns, json.encode(compiler.runtime_secret(compile_opts)), {
                timeout_ms = 15000,
            })
            assert(ok_sec, string.format("创建 Secret/%s 失败: %s", env_secret_name, tostring(err_sec)))
        end
        apply_one(apps_ns, compiler.app_service(compile_opts))
        apply_one(apps_ns, compiler.app_network_policy(compile_opts))

        if slot == "prod" then
            local sb_policies = compiler.sandbox_network_policies(compile_opts)
            local tpl_names = {}
            for _, policy in ipairs(sb_policies) do
                apply_one(apps_ns, policy)
                tpl_names[#tpl_names + 1] = policy.metadata.labels["skynet.io/sandbox-template"]
            end
            local stale_selector = "skynet.io/app-hash=" .. app_hash .. ",skynet.io/role=sandbox"
            if #tpl_names > 0 then
                stale_selector = stale_selector ..
                    ",skynet.io/sandbox-template notin (" .. table.concat(tpl_names, ",") .. ")"
            end
            local ok_sb_clean, err_sb_clean = kubectl.delete(apps_ns, "networkpolicy", nil, {
                selector = stale_selector,
                timeout_ms = 15000,
            })
            assert(ok_sb_clean, "清理过期沙盒网络策略失败: " .. tostring(err_sb_clean))
        end

        apply_one(apps_ns, compiler.deployment(compile_opts))

        local ok_sec_clean, err_sec_clean = kubectl.delete(apps_ns, "secret", nil, {
            selector = "skynet.io/app-hash=" .. app_hash .. ",skynet.io/role=" .. role .. ",skynet.io/env-hash!=" ..
                env_hash,
            timeout_ms = 15000,
        })
        assert(ok_sec_clean, "清理过期应用 Secret 失败: " .. tostring(err_sec_clean))

        return {
            host = names.app_host(app, apps_ns, slot),
        }
    end

    if action == "stop" then
        local warning
        local dep, err = kubectl.get_json(apps_ns, "deployment", app_name, { timeout_ms = 10000 })
        if not dep then
            assert(err == "not_found", "查询应用 Deployment 失败: " .. tostring(err))
        else
            local ok, stderr = kubectl.scale(apps_ns, "deployment/" .. app_name, 0, { timeout_ms = 20000 })
            assert(ok, "停用缩容应用 Deployment 失败: " .. tostring(stderr))
            if not wait_pods_gone(apps_ns, "skynet.io/role=" .. role .. ",skynet.io/app=" .. app, 25000) then
                warning = "等待应用 Pod 退出超时"
            end
        end
        return { exit_code = 0 }, warning
    end

    if action == "remove" then
        -- 严格按槽位标签删除资源：测试槽只删 role=app-test，绝不影响正式槽；正式槽删 role in (app,sandbox)。
        local del_selector = slot == "test"
            and ("skynet.io/app-hash=" .. app_hash .. ",skynet.io/role=app-test")
            or ("skynet.io/app-hash=" .. app_hash .. ",skynet.io/role in (app,sandbox)")
        local ok_del, err_del = kubectl.delete(apps_ns, "deployment,service,secret,networkpolicy,pvc", nil, {
            selector = del_selector,
            wait = true,
            timeout = "90s",
            timeout_ms = 95000,
        })
        assert(ok_del, "删除应用 K8s 资源失败: " .. tostring(err_del))
        return { exit_code = 0 }
    end

    error("未知容器操作: " .. tostring(action))
end

local ok, value, warning = pcall(operate)
local output <close> = assert(io.open(result_file, "wb"))
local payload = ok and { value = value, warning = warning } or { error = tostring(value):sub(1, 1024) }
assert(output:write(json.encode(payload)))
