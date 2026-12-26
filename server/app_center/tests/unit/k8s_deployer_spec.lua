local json = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")

describe("k8s_deployer fail-closed 镜像锁定与 K8s API 错误上抛", function()
    local root, seq, get_json_fn, scale_calls, saved_arg, saved_getenv, saved_path, saved_cpath, scope

    local function run_deployer(req)
        seq = seq + 1
        local req_path = root .. "/req-" .. seq .. ".json"
        local res_path = root .. "/res-" .. seq .. ".json"
        local f <close> = io.open(req_path, "wb")
        assert.is_truthy(f)
        f:write(json.encode(req))
        f:flush()
        _G.arg = { req_path, res_path }
        dofile("deploy/k8s_deployer.lua")
        local out <close> = io.open(res_path, "rb")
        assert.is_truthy(out)
        local raw = out:read("a")
        assert.is_string(raw)
        local decoded = json.decode(raw)
        os.remove(res_path)
        return decoded
    end

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert.is_truthy(lfs.mkdir(root))
        seq = 0
        scale_calls = {}
        get_json_fn = function() return nil, "not_found" end
        saved_arg = _G.arg
        saved_getenv = os.getenv
        saved_path = package.path
        saved_cpath = package.cpath
        os.getenv = function(key)
            if key == "APP_PROJECT" then return "skynet-agent" end
            if key == "CORE_NAMESPACE" then return "skynet-agent-core" end
            if key == "APPS_NAMESPACE" then return "skynet-agent-apps" end
            return saved_getenv(key)
        end
        scope = Scope.new({
            ["k8s.kubectl"] = {
                get_json = function(...) return get_json_fn(...) end,
                scale = function(...)
                    scale_calls[#scale_calls + 1] = { ... }
                    return true, ""
                end,
            },
        })
    end)

    after_each(function()
        _G.arg = saved_arg
        os.getenv = saved_getenv
        package.path = saved_path
        package.cpath = saved_cpath
        scope:restore()
        lfs.rmdir(root)
    end)

    it("retain 对 sandbox_images 的非法元素、空 image_id 或未锁定摘要全部 fail-closed 拒绝", function()
        local main_img = "registry.local/agent@sha256:" .. string.rep("a", 64)
        local sb_img = "registry.local/ws@sha256:" .. string.rep("b", 64)

        local ok_res = run_deployer({
            action = "retain",
            app_id = "agent",
            image = main_img,
            sandbox_images = { { template = "workspace", container = "runner", image_id = sb_img } },
        })
        assert.same({ exit_code = 0 }, ok_res.value)

        for _, bad_list in ipairs({
            "not-a-table",
            { "bad-entry" },
            { { template = "workspace", container = "runner" } },
            { { template = "workspace", container = "runner", image_id = "" } },
            { { template = "workspace", container = "runner", image_id = "registry.local/ws:latest" } },
        }) do
            local res = run_deployer({
                action = "retain",
                app_id = "agent",
                image = main_img,
                sandbox_images = bad_list,
            })
            assert.is_nil(res.value)
            assert.is_string(res.error)
        end
    end)

    it("inspect / stop / logs 遇非 not_found 的 K8s API 报错必须上抛失败，绝不伪造已停用", function()
        local img = "registry.local/notes@sha256:" .. string.rep("c", 64)

        -- 1. not_found 正常处理
        get_json_fn = function() return nil, "not_found" end
        local ok_inspect = run_deployer({ action = "inspect", app_id = "notes", image = img })
        assert.same({ running = false }, ok_inspect.value)
        local ok_stop = run_deployer({ action = "stop", app_id = "notes", image = img })
        assert.same({ exit_code = 0 }, ok_stop.value)
        local ok_logs = run_deployer({ action = "logs", app_id = "notes", slot = "test", tail_lines = 50 })
        assert.same({ found = false, pod = "", logs = "" }, ok_logs.value)

        -- 2. API 抖动/超时必须失败
        get_json_fn = function() return nil, "apiserver timeout" end
        local err_inspect = run_deployer({ action = "inspect", app_id = "notes", image = img })
        assert.is_nil(err_inspect.value)
        assert.matches("apiserver timeout", err_inspect.error)

        local err_stop = run_deployer({ action = "stop", app_id = "notes", image = img })
        assert.is_nil(err_stop.value)
        assert.matches("apiserver timeout", err_stop.error)

        local err_logs = run_deployer({ action = "logs", app_id = "notes", slot = "test", tail_lines = 50 })
        assert.is_nil(err_logs.value)
        assert.matches("apiserver timeout", err_logs.error)
    end)
end)
