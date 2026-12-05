local lfs = require("lfs")
local json = require("cjson")
local error_code = require("error_code")
local Scope = require("testkit.modules")

describe("应用容器操作", function()
    local root, files, spawned, warnings, scope, Deployment

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        assert(lfs.mkdir(root .. "/demo"))
        local handle <close> = assert(io.open(root .. "/demo/compose.yaml", "wb"))
        assert(handle:write("services: {}\n"))
        assert(handle:flush())

        files, spawned, warnings = {}, {}, {}
        local seq = 0
        scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                fork = function(fn) fn() end,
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
                spawn = function(launcher, cwd, argv, env, tty)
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
                        tty = tty,
                        req = req,
                    }
                    local response
                    if req.action == "start" then
                        response = { value = { key = "reg-key-1" } }
                    elseif req.action == "stop" and req.wait_exit then
                        response = { value = { exit_code = 0 }, warning = "应用非正常退出 code=1" }
                    else
                        response = { value = { running = false } }
                    end
                    local out <close> = assert(io.open(res_file, "wb"))
                    assert(out:write(json.encode(response)))
                    assert(out:flush())
                    return {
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
                    manifest_root = root,
                    app_environment = { demo = { NOTE = "it's $HOME" }, other = { OTHER = "1" } },
                },
            },
            ["app_center.deployment"] = false,
        })
        Deployment = require("app_center.deployment")
    end)

    after_each(function()
        scope:restore()
        for _, path in ipairs(files) do os.remove(path) end
        os.remove(root .. "/demo/compose.yaml")
        lfs.rmdir(root .. "/demo")
        lfs.rmdir(root)
    end)

    it("统一通过非阻塞子进程和临时请求文件传递部署清单路径与附加环境变量", function()
        assert.same({ running = false }, Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect"))
        assert.same({ running = false }, Deployment.manage({ app_id = "plain", image = "sha256:abc" }, "stop"))

        assert.are.equal("../server_template/bin/process_launcher", spawned[1].launcher)
        assert.are.equal("./deploy/container.lua", spawned[1].argv[1])
        assert.is_false(spawned[1].tty)
        assert.same({
            "APP_PROJECT=skynet-test",
            "APP_CENTER_PORT=18081",
            "PATH=/usr/local/bin:/usr/bin:/bin",
            "COMPOSE_ANSI=never",
            "COMPOSE_MENU=false",
        }, spawned[1].env)
        assert.same({
            action = "inspect",
            app_id = "demo",
            image = "sha256:abc",
            manifest = root .. "/demo/compose.yaml",
            app_env = { NOTE = "it's $HOME" },
        }, spawned[1].req)
        assert.same({
            action = "stop",
            app_id = "plain",
            image = "sha256:abc",
            app_env = {},
        }, spawned[2].req)
        for _, path in ipairs(files) do assert.is_nil(lfs.attributes(path)) end
    end)

    it("启动直接从 start 返回值拿到注册凭据，不再额外 inspect", function()
        local center = {
            freezing = false,
            documents = {
                demo = { database = { name = "app_db", username = "app_db", password = "secret" } },
            },
        }
        local app = { app_id = "demo", image = "sha256:abc", address = 99 }
        Deployment.start(center, app)
        assert.are.equal(1, #spawned)
        assert.are.equal("start", spawned[1].req.action)
        assert.are.equal("secret", spawned[1].req.database.password)
        assert.are.equal("reg-key-1", app.key)
        assert.is_true(app.enabled)
    end)

    it("停用应用时传递 wait_exit，非 0 退出告警只记日志不抛错", function()
        local rpc = require("rpc")
        rpc.call_no_timeout = function(_, cmd)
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
        assert.are.equal("stop", spawned[1].req.action)
        assert.is_true(spawned[1].req.wait_exit)
        assert.is_nil(app.address)
        assert.is_nil(app.key)
        assert.is_nil(app.last_seen)
        assert.is_false(app.enabled)
        assert.are.equal(1, #warnings)
        assert.matches("非正常退出", warnings[1].detail)
    end)
end)
