local lfs = require("lfs")
local json = require("cjson")
local error_code = require("error_code")
local Scope = require("testkit.modules")

describe("应用容器操作", function()
    local root, files, spawned, warnings, scope, Deployment
    local now_ticks, exec_override, sleep_hook, fake_skynet

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))

        files, spawned, warnings = {}, {}, {}
        now_ticks, exec_override, sleep_hook = 100, nil, nil
        local seq = 0
        fake_skynet = {
            now = function() return now_ticks end,
            sleep = function(ticks)
                now_ticks = now_ticks + (ticks or 1)
                if sleep_hook then sleep_hook(ticks) end
            end,
        }
        scope = Scope.new({
            skynet = fake_skynet,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "deadbeef01234567" end,
            },
            rpc = {},
            log = {
                failure = function(_, tag, detail)
                    warnings[#warnings + 1] = { tag = tag, detail = detail }
                end,
            },
            agent_filesystem = {
                temporary_file = function(content)
                    seq = seq + 1
                    local path = root .. "/tmp-" .. seq
                    local file <close> = assert(io.open(path, "wb"))
                    assert(file:write(content))
                    assert(file:flush())
                    files[#files + 1] = path
                    return path
                end,
                read_file = function(path)
                    local file <close> = assert(io.open(path, "rb"))
                    return file:read("a")
                end,
            },
            ["helper.process_runner"] = {
                exec_binary = function(binary, args, opts)
                    local req_file, res_file = args[1], args[2]
                    local req_handle <close> = assert(io.open(req_file, "rb"))
                    local raw = assert(req_handle:read("a"))
                    local req = json.decode(raw)
                    os.remove(req_file)
                    spawned[#spawned + 1] = {
                        binary = binary,
                        args = args,
                        opts = opts,
                        req = req,
                    }
                    if exec_override then
                        return exec_override(req, res_file, opts)
                    end
                    local response
                    if req.action == "start" then
                        response = { value = { host = "127.0.0.1" } }
                    elseif req.action == "stop" and req.wait_exit then
                        response = { value = { exit_code = 0 }, warning = "应用非正常退出 code=1" }
                    else
                        response = { value = { running = false } }
                    end
                    local out <close> = assert(io.open(res_file, "wb"))
                    assert(out:write(json.encode(response)))
                    assert(out:flush())
                    return true, "", "", 0, false
                end,
            },
            ["etc.cfg"] = {
                cluster = { auth = "allowlist", port = 18081 },
                database = { host = "127.0.0.1", port = 27017 },
                app_center = {
                    project = "skynet-test",
                    user_authdb = "app_credentials",
                    client_package_root = root .. "/packages",
                    client_package_timeout_ticks = 20,
                    sandbox_manager_addr = "127.0.0.1:18091",
                    platform_apps = {
                        { app_id = "agent" },
                    },
                },
            },
            ["app_center.deployment"] = false,
        })
        Deployment = require("app_center.deployment")
    end)

    after_each(function()
        scope:restore()
        for _, path in ipairs(files) do os.remove(path) end
        lfs.rmdir(root)
    end)

    it("统一通过 process_runner 和临时请求文件传递容器操作并透传 Skynet 上下文", function()
        assert.same({ running = false }, Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect"))
        assert.same({ running = false }, Deployment.manage({ app_id = "plain", image = "sha256:abc" }, "stop"))

        assert.are.equal("./deploy/k8s_deployer.lua", spawned[1].binary)
        assert.are.equal(fake_skynet, spawned[1].opts.skynet)
        assert.are.equal(".", spawned[1].opts.cwd)
        assert.are.equal(45000, spawned[1].opts.timeout_ms)
        assert.are.equal(64 * 1024, spawned[1].opts.max_bytes)
        assert.are.equal("skynet-test", spawned[1].opts.env.APP_PROJECT)
        assert.are.equal("18081", spawned[1].opts.env.APP_CENTER_PORT)
        assert.are.equal("127.0.0.1:18081", spawned[1].opts.env.APP_CENTER_ADDR)
        assert.are.equal("skynet-test-core", spawned[1].opts.env.CORE_NAMESPACE)
        assert.are.equal("skynet-test-apps", spawned[1].opts.env.APPS_NAMESPACE)
        assert.are.equal("/usr/local/bin:/usr/bin:/bin", spawned[1].opts.env.PATH)
        assert.same({
            action = "inspect",
            app_id = "demo",
            image = "sha256:abc",
            slot = "prod",
        }, spawned[1].req)
        assert.same({
            action = "stop",
            app_id = "plain",
            image = "sha256:abc",
            slot = "prod",
        }, spawned[2].req)
        for _, path in ipairs(files) do assert.is_nil(lfs.attributes(path)) end
    end)

    it("启动更换注册凭据时清空旧地址并等待新容器注册，同凭据直接复用并透传 deploy 与 settings", function()
        local deploy = {
            schema_version = 1,
            memory_mib = 512,
            egress = true,
            volume_mount_path = "/work",
            settings = {
                { key = "NOTE", title = "备注", default_value = "default-note", secret = false, required = false },
                { key = "TOKEN", title = "令牌", secret = true, required = true },
            },
            sandboxes = {
                max_concurrent = 4,
                templates = {},
            },
        }
        local reg_key = string.rep("1", 64)
        local center = {
            freezing = false,
            documents = {
                demo = {
                    approved = { deploy = deploy },
                    settings = { TOKEN = "s$1" },
                    registration_key = reg_key,
                    sandbox_token = "sb-token-hex",
                    database = { name = "app_db", username = "app_db", password = "secret" },
                },
            },
        }
        local reused = { app_id = "demo", image = "sha256:abc", key = reg_key, host = "127.0.0.1", address = 99 }
        Deployment.start(center, reused)
        assert.are.equal(1, #spawned)
        assert.are.equal("start", spawned[1].req.action)
        assert.is_false(spawned[1].req.is_platform_app)
        assert.are.equal(reg_key, spawned[1].req.registration_key)
        assert.are.equal("secret", spawned[1].req.database.password)
        assert.same({ NOTE = "default-note", TOKEN = "s$1" }, spawned[1].req.app_env)
        assert.same({ addr = "127.0.0.1:18091", token = "sb-token-hex" }, spawned[1].req.sandbox)
        assert.are.equal("/work", spawned[1].req.deploy.volume_mount_path)
        assert.are.equal(reg_key, reused.key)
        assert.are.equal("127.0.0.1", reused.host)
        assert.are.equal(99, reused.address)
        assert.is_true(reused.enabled)

        local rotated = {
            app_id = "demo",
            image = "sha256:abc",
            key = "old-key",
            address = 88,
            endpoint = "127.0.0.1:22222",
            generation = "old-gen",
            count = 2,
        }
        local waited = 0
        sleep_hook = function()
            waited = waited + 1
            if waited == 1 then
                assert.is_nil(rotated.address)
                assert.is_nil(rotated.endpoint)
                assert.are.equal(0, rotated.count)
                rotated.address = 123
            end
        end
        Deployment.start(center, rotated)
        assert.are.equal(1, waited)
        assert.are.equal(reg_key, rotated.key)
        assert.are.equal(123, rotated.address)
        assert.is_true(rotated.enabled)
    end)

    it("测试槽仅读取独立 test_settings，严禁继承正式版参数或机密默认值，且统一归一化 test_quota", function()
        local deploy = {
            schema_version = 1,
            schema = "demo/schema.proto",
            memory_mib = 512,
            egress = false,
            settings = {
                { key = "NOTE", title = "备注", default_value = "default-note", secret = false, required = false },
                { key = "SECRET_DEFAULT", title = "密默认", default_value = "should-not-leak", secret = true, required = false },
                { key = "TOKEN", title = "支付密钥", secret = true, required = true },
            },
        }
        local reg_key = string.rep("3", 64)
        local center = {
            freezing = false,
            documents = {
                demo = {
                    approved = { deploy = deploy },
                    settings = { NOTE = "prod-override", TOKEN = "prod-secret-token" },
                    test_slot = { deploy = deploy },
                    test_quota = nil,
                    test_registration_key = reg_key,
                    test_database = { name = "app_test_db", username = "app_test_db", password = "test-db-pw" },
                },
            },
        }
        local test_app = {
            app_id = "demo",
            slot = "test",
            image = "registry.local/demo@sha256:" .. string.rep("a", 64),
            key = reg_key,
            host = "127.0.0.1",
            address = 200,
        }
        Deployment.start(center, test_app)
        assert.are.equal(1, #spawned)
        assert.are.equal("test", spawned[1].req.slot)
        assert.is_false(spawned[1].req.is_platform_app)
        assert.same({ NOTE = "default-note" }, spawned[1].req.app_env)
        assert.is_nil(spawned[1].req.app_env.TOKEN)
        assert.is_nil(spawned[1].req.app_env.SECRET_DEFAULT)
        assert.same({ max_memory_mib = 512, allow_egress = false, allow_volume = false }, spawned[1].req.test_quota)

        -- 显式配置 test_settings 后，测试槽获得独立测试参数与测试机密，仍绝不泄露正式槽与机密默认值
        center.documents.demo.test_settings = { NOTE = "test-override", TOKEN = "test-secret-token" }
        Deployment.start(center, test_app)
        assert.are.equal(2, #spawned)
        assert.same({ NOTE = "test-override", TOKEN = "test-secret-token" }, spawned[2].req.app_env)
        assert.is_nil(spawned[2].req.app_env.SECRET_DEFAULT)

        -- 平台内置应用启动时显式透传 is_platform_app = true
        center.documents.agent = {
            approved = { deploy = deploy },
            registration_key = reg_key,
            database = { name = "app_agent", username = "app_agent", password = "pw" },
        }
        Deployment.start(center, {
            app_id = "agent",
            image = "registry.local/agent@sha256:" .. string.rep("b", 64),
            key = reg_key,
            host = "127.0.0.1",
            address = 201,
        })
        assert.is_true(spawned[3].req.is_platform_app)
    end)

    it("等待应用注册期间 freezing 置位后立即失败退出，不再等到 60 秒超时", function()
        local reg_key = string.rep("2", 64)
        local center = {
            freezing = false,
            documents = {
                demo = {
                    registration_key = reg_key,
                    database = { name = "app_db", username = "app_db", password = "secret" },
                },
            },
        }
        local app = { app_id = "demo", image = "sha256:abc" }
        local waited = 0
        sleep_hook = function()
            waited = waited + 1
            center.freezing = true
        end
        assert.has_error(function()
            Deployment.start(center, app)
        end, "等待应用注册超时")
        assert.are.equal(1, waited)
        assert.is_true(now_ticks < 200)
        assert.is_falsy(app.enabled)
    end)

    it("包提取超时按 extract_id 定向清理，非超时错误透出退出码", function()
        exec_override = function(req, res_file)
            if req.action == "package" then
                return false, "", "command timeout (200ms): ", 124, true
            end
            local out <close> = assert(io.open(res_file, "wb"))
            assert(out:write(json.encode({ value = {} })))
            assert(out:flush())
            return true, "", "", 0, false
        end

        assert.has_error(function()
            Deployment.package({ app_id = "demo", image = "demo:v1" }, { allow_sandboxes = true })
        end, "容器操作超时 package")
        assert.are.equal(2, #spawned)
        assert.are.equal("package", spawned[1].req.action)
        assert.is_true(spawned[1].req.allow_sandboxes)
        assert.are.equal(200, spawned[1].opts.timeout_ms)
        local eid = spawned[1].req.extract_id
        assert.is_string(eid)
        assert.are.equal(16, #eid)
        assert.is_truthy(eid:match("^%x+$"))
        assert.are.equal("package-cleanup", spawned[2].req.action)
        assert.are.equal("demo", spawned[2].req.app_id)
        assert.are.equal(eid, spawned[2].req.extract_id)

        exec_override = function()
            return false, "", "boom", 124, false
        end
        assert.has_error(function()
            Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect")
        end, "容器进程异常退出 inspect code=124")
    end)

    it("停用应用时传递 wait_exit，非 0 退出告警只记日志不抛错", function()
        local rpc = require("rpc")
        local seen_timeout
        rpc.call_timeout = function(ticks, _, cmd)
            seen_timeout = ticks
            assert.are.equal("drain", cmd)
            return error_code.succ, true
        end
        rpc.call = function(_, cmd)
            assert.are.equal("finish", cmd)
            return error_code.succ, true
        end
        local app = {
            app_id = "demo",
            image = "sha256:abc",
            address = 99,
            key = "reg-key-1",
            generation = "g1",
            last_seen = 100,
            enabled = true,
            count = 1,
        }
        Deployment.stop({}, app)
        assert.are.equal(6000, seen_timeout)
        assert.are.equal("stop", spawned[1].req.action)
        assert.is_true(spawned[1].req.wait_exit)
        assert.is_nil(app.address)
        assert.is_nil(app.key)
        assert.is_nil(app.last_seen)
        assert.is_false(app.enabled)
        assert.are.equal(1, #warnings)
        assert.matches("非正常退出", warnings[1].detail)
    end)

    it("应用排空超时时记告警并直接强制停止容器，避免卡死停用与关服", function()
        local rpc = require("rpc")
        local finish_called = false
        rpc.call_timeout = function(_, _, cmd)
            assert.are.equal("drain", cmd)
            return error_code.timeout
        end
        rpc.call = function(_, cmd)
            if cmd == "finish" then finish_called = true end
            return error_code.succ, true
        end
        local app = {
            app_id = "hung",
            image = "sha256:abc",
            address = 99,
            key = "reg-key-1",
            generation = "g1",
            last_seen = 100,
            enabled = true,
            count = 1,
        }
        Deployment.stop({}, app)
        assert.is_false(finish_called)
        assert.are.equal("stop", spawned[1].req.action)
        assert.is_false(spawned[1].req.wait_exit)
        assert.is_nil(app.address)
        assert.is_false(app.enabled)
        assert.is_true(#warnings >= 1)
        assert.matches("drain_timeout", warnings[1].tag)
    end)

    it("Deployment.manage 拒绝非法 slot，Deployment.logs 拒绝非整数或越界 tail_lines", function()
        assert.error_matches(function()
            Deployment.manage({ app_id = "demo", image = "sha256:abc", slot = "staging" }, "inspect")
        end, "槽位无效")
        assert.error_matches(function()
            Deployment.logs("demo", "50")
        end, "日志行数")
        assert.error_matches(function()
            Deployment.logs("demo", 1.5)
        end, "日志行数")
        assert.error_matches(function()
            Deployment.logs("demo", 0)
        end, "日志行数")
        assert.error_matches(function()
            Deployment.logs("demo", 501)
        end, "日志行数")
    end)

    it("Gitea 托管业务镜像始终附带 skynet-apps-gitea-pull，不因重启期内存标志剥离 imagePullSecrets", function()
        local reg_key = string.rep("2", 64)
        local center = {
            freezing = false,
            gitea_pull_secret_synced = false,
            _gitea_config = function()
                return {
                    url = "http://gitea.skynet-test-core.svc:3000",
                    registry_host = "gitea.skynet-test-core.svc:3000",
                    org = "skynet-apps",
                    insecure = true,
                }
            end,
            documents = {
                echo = {
                    approved = { deploy = { schema_version = 1, memory_mib = 256, egress = false } },
                    registration_key = reg_key,
                    database = { name = "app_echo", username = "u", password = "p" },
                },
            },
        }
        local app = {
            app_id = "echo",
            image = "gitea.skynet-test-core.svc:3000/skynet-apps/echo@sha256:" .. string.rep("a", 64),
        }
        next_response = { host = "app-echo.skynet-test-apps.svc" }
        fake_skynet.sleep = function()
            app.address = 88
            app.generation = "g-echo"
        end
        Deployment.start(center, app)
        assert.are.equal("skynet-apps-gitea-pull", spawned[1].req.image_pull_secret)
    end)
end)
