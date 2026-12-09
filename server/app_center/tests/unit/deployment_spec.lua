local lfs = require("lfs")
local json = require("cjson")
local error_code = require("error_code")
local Scope = require("testkit.modules")

describe("应用容器操作", function()
    local root, files, spawned, warnings, scope, Deployment
    local now_ticks, closed_sockets, closed_fds, next_fd, bind_fail_fd, spawn_override, sleep_hook

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))

        files, spawned, warnings = {}, {}, {}
        now_ticks, closed_sockets, closed_fds, next_fd = 100, {}, {}, 20
        bind_fail_fd, spawn_override, sleep_hook = nil, nil, nil
        local seq = 0
        scope = Scope.new({
            skynet = {
                now = function() return now_ticks end,
                sleep = function(ticks)
                    now_ticks = now_ticks + (ticks or 1)
                    if sleep_hook then sleep_hook(ticks) end
                end,
                fork = function(fn) fn() end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "deadbeef01234567" end,
            },
            ["skynet.socket"] = {
                bind = function(fd)
                    if fd == bind_fail_fd then return nil, "bind failed" end
                    return fd + 1000
                end,
                read = function() return nil end,
                close = function(id) closed_sockets[#closed_sockets + 1] = id end,
            },
            ["posix.unistd"] = {
                close = function(fd) closed_fds[#closed_fds + 1] = fd end,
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
            agent_process = {
                spawn = function(launcher, cwd, argv, env)
                    local req_file, res_file = argv[2], argv[3]
                    local req_handle <close> = assert(io.open(req_file, "rb"))
                    local raw = assert(req_handle:read("a"))
                    local req = json.decode(raw)
                    os.remove(req_file)
                    spawned[#spawned + 1] = {
                        launcher = launcher,
                        cwd = cwd,
                        argv = argv,
                        env = env,
                        req = req,
                    }
                    if spawn_override then
                        return spawn_override(req, res_file)
                    end
                    local response
                    if req.action == "start" then
                        response = { value = { key = req.registration_key or "reg-key-1", host = "127.0.0.1" } }
                    elseif req.action == "stop" and req.wait_exit then
                        response = { value = { exit_code = 0 }, warning = "应用非正常退出 code=1" }
                    else
                        response = { value = { running = false } }
                    end
                    local out <close> = assert(io.open(res_file, "wb"))
                    assert(out:write(json.encode(response)))
                    assert(out:flush())
                    local out_fd, err_fd = next_fd, next_fd + 1
                    next_fd = next_fd + 2
                    return {
                        fds = function() return out_fd, err_fd end,
                        poll = function() return 0 end,
                        close = function() end,
                    }
                end,
            },
            ["etc.cfg"] = {
                cluster = { port = 18081 },
                database = { host = "127.0.0.1", port = 27017 },
                app_center = {
                    project = "skynet-test",
                    user_authdb = "app_credentials",
                    client_package_root = root .. "/packages",
                    client_package_timeout_ticks = 20,
                    sandbox_manager_addr = "127.0.0.1:18091",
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

    it("统一通过非阻塞子进程和临时请求文件传递容器操作，不再传递外挂清单路径", function()
        assert.same({ running = false }, Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect"))
        assert.same({ running = false }, Deployment.manage({ app_id = "plain", image = "sha256:abc" }, "stop"))

        assert.are.equal("../server_template/bin/process_launcher", spawned[1].launcher)
        assert.are.equal("./deploy/k8s_deployer.lua", spawned[1].argv[1])
        local env_map = {}
        for _, entry in ipairs(spawned[1].env) do
            local k, v = entry:match("^([^=]+)=(.*)$")
            env_map[k] = v
        end
        assert.are.equal("skynet-test", env_map.APP_PROJECT)
        assert.are.equal("18081", env_map.APP_CENTER_PORT)
        assert.are.equal("127.0.0.1:18081", env_map.APP_CENTER_ADDR)
        assert.are.equal("skynet-test-core", env_map.CORE_NAMESPACE)
        assert.are.equal("skynet-test-apps", env_map.APPS_NAMESPACE)
        assert.is_nil(env_map.COMPOSE_ANSI)
        assert.same({
            action = "inspect",
            app_id = "demo",
            image = "sha256:abc",
        }, spawned[1].req)
        assert.same({
            action = "stop",
            app_id = "plain",
            image = "sha256:abc",
        }, spawned[2].req)
        for _, path in ipairs(files) do assert.is_nil(lfs.attributes(path)) end
        assert.same({ 1020, 1021, 1022, 1023 }, closed_sockets)
        assert.same({ 20, 21, 22, 23 }, closed_fds)
    end)

    it("socket.bind 失败时立即关闭底层 OS fd，不泄漏句柄", function()
        bind_fail_fd = 20
        assert.same({ running = false }, Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect"))
        assert.same({ 1021 }, closed_sockets)
        assert.same({ 20, 21 }, closed_fds)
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

    it("包提取超时先异步回收子进程再按 extract_id 定向清理", function()
        local terminated, reaped_before_close, closed = false, false, false
        spawn_override = function(req, res_file)
            local out_fd, err_fd = next_fd, next_fd + 1
            next_fd = next_fd + 2
            if req.action == "package" then
                local polls_after_term = 0
                return {
                    fds = function() return out_fd, err_fd end,
                    poll = function()
                        if not terminated then return nil end
                        polls_after_term = polls_after_term + 1
                        if polls_after_term >= 2 then
                            reaped_before_close = true
                            return 143
                        end
                        return nil
                    end,
                    terminate = function() terminated = true end,
                    close = function() closed = true end,
                }
            end
            local out <close> = assert(io.open(res_file, "wb"))
            assert(out:write(json.encode({ value = {} })))
            assert(out:flush())
            return {
                fds = function() return out_fd, err_fd end,
                poll = function() return 0 end,
                close = function() end,
            }
        end

        assert.has_error(function()
            Deployment.package({ app_id = "demo", image = "demo:v1" })
        end, "容器操作超时 package")
        assert.is_true(terminated)
        assert.is_true(reaped_before_close)
        assert.is_true(closed)
        assert.are.equal(2, #spawned)
        assert.are.equal("package", spawned[1].req.action)
        assert.are.equal("deadbeef01234567", spawned[1].req.extract_id)
        assert.are.equal("package-cleanup", spawned[2].req.action)
        assert.are.equal("demo", spawned[2].req.app_id)
        assert.are.equal("deadbeef01234567", spawned[2].req.extract_id)
        assert.same({ 20, 21, 22, 23 }, closed_fds)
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
end)
