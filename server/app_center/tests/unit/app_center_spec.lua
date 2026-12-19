local Scope = require("testkit.modules")
local error_code = require("error_code")
local pb = require("pb")
local protoc = require("protoc")
local protobuf = require("helper.protobuf")
local Frame = require("network.frame")
local lfs = require("lfs")
local Packages = require("app_center.client_package_store")
local config = {
    cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082" } },
    app_center = { client_package_root = "/unused" },
}

describe("应用中心公开目录", function()
    local scope, center
    before_each(function()
        scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = {},
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["platform.nodes"] = {},
            ["app_center.deployment"] = {},
            ["etc.cfg"] = config,
            log = { info = function() end, failure = function() end },
            rpc = {},
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
        })
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        center = require("app_center"):new()
        center.codec:init("app-center")
        center.apps["app-center"] = { enabled = true, version = "1.3.0" }
    end)
    after_each(function() scope:restore() end)

    it("离线获批应用仍可发现，待审应用只出现在管理员列表", function()
        center.documents.echo = { approved = { name = "Echo" } }
        center.documents.pending = { pending = { name = "待审" } }
        local page = center:handle_request({}, "AppCenterListReq", {})
        assert.are.equal(2, #page.catalog)
        assert.are.equal("echo", page.catalog[2].app_id)
        assert.is_false(page.catalog[2].online)
        assert.same({}, page.services)
        page = center:handle_request({ administrator = true }, "AppCenterListReq", {})
        assert.are.equal(3, #page.services)
        assert.are.equal("pending", page.services[3].app_id)
    end)

    it("客户端包按批准摘要分块读取，清单解析一次后复用", function()
        local root = os.tmpname()
        os.remove(root)
        local digest = string.rep("c", 64)
        local folder = root .. "/echo/" .. digest
        Packages.ensure_directory(folder)
        config.app_center.client_package_root = root
        finally(function()
            config.app_center.client_package_root = "/unused"
            Packages.remove_tree(root)
        end)
        local manifest <close> = assert(io.open(folder .. "/manifest.json", "wb"))
        assert(manifest:write('{"files":{"runtime.js":"x"}}'))
        assert(manifest:flush())
        local runtime <close> = assert(io.open(folder .. "/runtime.js", "wb"))
        assert(runtime:write("abcdef"))
        assert(runtime:flush())
        center.documents.echo = { approved = { name = "Echo", client = { digest = digest } } }
        local function read(path, offset, requested)
            return center:handle_request({}, "AppCenterClientPackageFileReq",
                { app_id = "echo", digest = requested or digest, path = path, offset = offset, max_bytes = 1024 })
        end
        local first = read("runtime.js", 2)
        assert.are.equal(1, first.ret)
        assert.are.equal("cdef", first.data)
        assert.are.equal(6, first.size)
        -- 删除清单后仍能读取，说明后续分块复用了缓存的文件表。
        assert(os.remove(folder .. "/manifest.json"))
        assert.are.equal("abcdef", read("runtime.js", 0).data)
        assert.are_not.equal(1, read("other.js", 0).ret)
        assert.are_not.equal(1, read("runtime.js", 7).ret)
        assert.are_not.equal(1, read("runtime.js", 0, string.rep("d", 64)).ret)
    end)

    it("按实际 64 KiB 帧预算分页，不丢失上架记录", function()
        local client = { description = string.rep("应用", 120), permissions = {}, network_origins = {} }
        for index = 1, 50 do client.permissions[index] = "apps.call:example:" .. string.rep("a", 140) end
        for index = 1, 12 do
            local id = string.format("test-%02d", index)
            local version = { name = id, client = client }
            center.documents[id] = { pending = version, approved = version, last = version }
        end
        local ids, after, pages = {}, "", 0
        repeat
            local page = center:handle_request({ administrator = true }, "AppCenterListReq", { after_app_id = after })
            assert.are.equal(1, page.ret)
            pages = pages + 1
            local frame = Frame.pack(Frame.response, 1, "app-center", center.codec:encode_body("AppCenterListRes", page))
            assert.is_true(#frame <= 65536)
            for _, item in ipairs(page.catalog) do
                assert.is_nil(ids[item.app_id])
                ids[item.app_id] = true
            end
            after = page.next_app_id or ""
        until after == ""
        assert.is_true(pages > 1)
        for index = 1, 12 do assert.is_true(ids[string.format("test-%02d", index)]) end
    end)

    it("网关重连取得完整路由，同代次相同版本无需重传", function()
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        assert.are.equal("epoch", center:directory({}, "key").epoch)
        assert.is_nil(center:directory({}, "key", "epoch", 0))
        assert.is_table(center:directory({}, "key", "other", 0))
        assert.is_table(center:directory({}, "key", "epoch", 99))
    end)

    it("request 使用统一签名并单次同步推送目录变更，无自旋等待", function()
        local pushed = {}
        package.loaded.rpc.call = function(addr, command, key, snapshot)
            pushed[#pushed + 1] = { addr = addr, command = command, key = key, revision = snapshot.revision }
            return error_code.call_fail
        end
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        center:_sync()
        assert.are.equal(1, #pushed)
        assert.are.equal("update", pushed[1].command)
        assert.are.equal("key", pushed[1].key)

        local body = center.codec:encode_body("AppCenterListReq", {})
        local raw = center:request({}, "key", "epoch", { username = "alice", user_id = "u1" }, body)
        local name, decoded = center.codec:decode_body(raw, "Res")
        assert.are.equal("AppCenterListRes", name)
        assert.are.equal(error_code.succ, decoded.ret)
    end)

    it("拒绝未知、停用和启动凭据不匹配的实例注册；合法注册按编排主机名拼接地址并刷新心跳", function()
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.apps.echo = {
            app_id = "echo",
            key = "owned",
            host = "127.0.0.1",
            address = 55,
            endpoint = "127.0.0.1:21234",
            generation = "g",
        }
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.documents.echo = { approved = {}, desired = false }
        assert.is_false(center:register({}, "echo", "owned", 21234, "g"))
        center.documents.echo = { approved = {}, desired = true }
        local ok, gateway_endpoint = center:register({}, "echo", "owned", 21234, "g")
        assert.is_true(ok)
        assert.are.equal("127.0.0.1:18082", gateway_endpoint)
        assert.are.equal(100, center.apps.echo.last_seen)

        -- 跨机模式下应用只上报端口，由 App Center 强制拼接编排返回的 Headless Service 域名。
        local called_endpoint
        center.apps.echo = { app_id = "echo", key = "owned", host = "app-deadbeef1234.demo-apps.svc" }
        package.loaded["platform.nodes"].application = function(_, endpoint)
            called_endpoint = endpoint
            return 91
        end
        package.loaded.rpc.call = function(_, command)
            if command == "hello" then return error_code.succ, "echo", "g2", 2, "1.0.0" end
            return error_code.succ
        end
        local k8s_ok = center:register({}, "echo", "owned", 18090, "g2")
        assert.is_true(k8s_ok)
        assert.are.equal("app-deadbeef1234.demo-apps.svc:18090", called_endpoint)
        assert.are.equal("app-deadbeef1234.demo-apps.svc:18090", center.apps.echo.endpoint)
    end)

    it("心跳超时后 _reconcile 仅撤除路由并标为 unavailable，不循环拉起；ReplicaSet 重建后 register 自动恢复路由", function()
        local now = 100
        package.loaded.skynet.now = function() return now end
        local started = 0
        package.loaded["app_center.deployment"].start = function()
            started = started + 1
        end
        center.documents.echo = {
            _id = "echo",
            approved = { name = "Echo", image_id = "sha256:1" },
            desired = true,
            registration_key = string.rep("f", 64),
        }
        center.apps.echo = {
            app_id = "echo",
            image = "sha256:1",
            key = "owned-key",
            host = "app-deadbeef1234.demo-apps.svc",
            address = 55,
            endpoint = "app-deadbeef1234.demo-apps.svc:18090",
            generation = "g1",
            count = 1,
            enabled = true,
            checked = true,
            last_seen = 100,
        }
        now = 600
        center:_reconcile("echo")
        assert.are.equal(0, started)
        assert.is_false(center.apps.echo.enabled)
        assert.are.equal("unavailable", center.apps.echo.transition)
        assert.is_nil(center.apps.echo.address)

        -- ReplicaSet 重建 Pod 后携带原 key 重新 register，自动恢复上线状态。
        package.loaded["platform.nodes"].application = function() return 77 end
        package.loaded.rpc.call = function(_, command)
            if command == "hello" then return error_code.succ, "echo", "g2", 2, "1.0.0" end
            return error_code.succ
        end
        assert.is_true(center:register({}, "echo", "owned-key", 18090, "g2"))
        assert.is_true(center.apps.echo.enabled)
        assert.is_nil(center.apps.echo.transition)
        assert.are.equal(77, center.apps.echo.address)
    end)

    it("申请入口拒绝无效或平台保留的应用 ID", function()
        center.key = "deployment-key"
        for _, id in ipairs({ "app-center", "user-management", "Invalid" }) do
            local response = center:submit({}, center.key, { app_id = id, name = "Demo" })
            assert.are.equal(error_code.fail, response.ret)
            assert.are.equal("应用 ID 无效", response.error.message)
        end
        assert.same({}, center.documents)
    end)

    it("关服期间冻结运维写操作并保持目录可读", function()
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        assert.is_true(center.closing_commands.directory)
        assert.is_true(center.closing_commands.register)
        assert.is_true(center:close())
        assert.is_true(center.freezing)
        assert.is_true(center.closed)
        assert.are.equal("epoch", center:directory({}, "key").epoch)
        local denied = center:submit({}, center.key, { app_id = "echo", name = "Echo" })
        assert.are.equal(error_code.fail, denied.ret)
        assert.are.equal("节点正在关闭", denied.error.message)
    end)

    it("register 拒绝非字符串 version 或无效实例数，防止异常应用污染目录编码", function()
        center.documents.echo = {
            _id = "echo",
            approved = { name = "Echo", image_id = "sha256:1" },
            desired = true,
            registration_key = string.rep("f", 64),
        }
        center.apps.echo = { app_id = "echo", key = "app-key", host = "127.0.0.1", enabled = true }
        package.loaded["platform.nodes"].application = function() return 99 end
        package.loaded.rpc.call = function(_, command)
            if command == "hello" then return error_code.succ, "echo", "g1", 1, 123 end
            return error_code.succ
        end
        assert.is_false(center:register({}, "echo", "app-key", 21234, "g1"))
        assert.is_nil(center.apps.echo.address)
    end)

    it("包提取在应用锁外执行，不阻塞目录查询与关服并回收暂存目录", function()
        local root = os.tmpname()
        os.remove(root)
        local stage = Packages.temp_root(root) .. "/.stage-concurrent"
        Packages.ensure_directory(stage)
        config.app_center.client_package_root = root
        finally(function()
            config.app_center.client_package_root = "/unused"
            Packages.remove_tree(root)
        end)
        center.key = "deployment-key"
        local deployment = require("app_center.deployment")
        deployment.package = function()
            coroutine.yield("packaging")
            return { image_id = "sha256:abc", client = { name = "Echo", digest = string.rep("e", 64) }, stage = stage }
        end
        local worker = coroutine.create(function()
            return center:submit({}, center.key, { app_id = "echo", name = "Echo", image = "echo:test" })
        end)
        local ok, yielded = coroutine.resume(worker)
        assert.is_true(ok)
        assert.are.equal("packaging", yielded)

        local page = center:handle_request({}, "AppCenterListReq", {})
        assert.are.equal(error_code.succ, page.ret)
        assert.is_true(center:close())

        local done, response = coroutine.resume(worker)
        assert.is_true(done)
        assert.are.equal(error_code.fail, response.ret)
        assert.are.equal("节点正在关闭", response.error.message)
        assert.is_nil(lfs.attributes(stage))
    end)

    it("关服等待在途 _reconcile 收敛并停止期间新建的应用容器", function()
        local stopped, waiting = {}, {}
        local locks = {}
        local busy, wait_queue = false, {}
        center.locks.echo = function(fn, ...)
            if busy then
                local co = coroutine.running()
                wait_queue[#wait_queue + 1] = co
                coroutine.yield("queued")
            end
            busy = true
            local result = table.pack(pcall(fn, ...))
            busy = false
            local next_co = table.remove(wait_queue, 1)
            if next_co then locks[#locks + 1] = next_co end
            if not result[1] then error(result[2], 0) end
            return table.unpack(result, 2, result.n)
        end
        package.loaded.skynet.wait = function(co)
            waiting[co] = true
            coroutine.yield("waiting")
        end
        package.loaded.skynet.wakeup = function(co)
            if waiting[co] then
                waiting[co] = nil
                assert(coroutine.resume(co))
            end
        end
        local forked = {}
        package.loaded.skynet.fork = function(fn)
            local co = coroutine.create(fn)
            forked[#forked + 1] = co
            local ok, tag = coroutine.resume(co)
            assert.is_true(ok, tostring(tag))
        end
        package.loaded["app_center.deployment"].start = function(_, app)
            app.enabled = true
            coroutine.yield("starting")
        end
        package.loaded["app_center.deployment"].stop = function(_, app)
            stopped[#stopped + 1] = app.app_id
            app.enabled = false
        end
        center.documents.echo = {
            _id = "echo",
            approved = { name = "Echo", image_id = "sha256:1" },
            desired = true,
            registration_key = string.rep("f", 64),
        }

        center:_reconcile_all()
        assert.is_true(center.reconciling.echo)
        assert.is_truthy(center.apps.echo)

        local close_ok
        local closer = coroutine.create(function() close_ok = center:close() end)
        local ok, tag = coroutine.resume(closer)
        assert.is_true(ok)
        assert.are.equal("waiting", tag)
        assert.is_false(center.closed)

        -- 恢复在途 _reconcile，释放锁后关服协程依次停止应用并唤醒 close()。
        assert.is_true(coroutine.resume(forked[1]))
        while #locks > 0 do
            local next_co = table.remove(locks, 1)
            assert.is_true(coroutine.resume(next_co))
        end
        assert.is_true(close_ok)
        assert.is_true(center.closed)
        assert.same({ "echo" }, stopped)
    end)

    it("关服开始时通过 begin_close 置位 freezing，立即打断等待应用注册的在途 request", function()
        local now = 100
        local waiting_drain, slept_co = nil, nil
        local managed_actions = {}
        local inner_scope = Scope.new({
            skynet = {
                now = function() return now end,
                sleep = function(ticks)
                    now = now + (ticks or 0)
                    slept_co = coroutine.running()
                    coroutine.yield("sleeping")
                end,
                wait = function(co)
                    waiting_drain = co
                    coroutine.yield("waiting_drain")
                end,
                wakeup = function(co)
                    if waiting_drain == co then
                        waiting_drain = nil
                    end
                end,
                fork = function(fn) fn() end,
                setenv = function() end,
                getenv = function() return nil end,
                self = function() return 9 end,
                dispatch = function() end,
                retpack = function(...) return ... end,
                error = function() end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return string.rep("a", 32) end,
            },
            ["skynet.cluster"] = {
                register = function() end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            ["platform.nodes"] = {
                key = function() return "key" end,
            },
            ["helper.process_runner"] = {},
            ["helper.node_version"] = { read = function() return "1.3.0" end },
            ["etc.cfg"] = {
                cluster = { auth = "allowlist", port = 18081, peers = { gateway = "127.0.0.1:18082" } },
                database = { host = "127.0.0.1", port = 27017 },
                app_center = { project = "skynet-test", user_authdb = "app_credentials", client_package_root = "/unused" },
            },
            log = {
                info = function() end,
                failure = function() end,
                set_level = function() end,
                get_level = function()
                    return
                    "info"
                end
            },
            rpc = {
                call = function() return error_code.succ end,
                call_timeout = function(_, _, command)
                    if command == "replace_one" then return error_code.succ, 1 end
                    return error_code.succ, nil
                end,
            },
            ["base.service"] = false,
            service = false,
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = false,
        })
        finally(function() inner_scope:restore() end)

        local Service = require("service")
        local Center = require("app_center")
        local Deployment = require("app_center.deployment")
        Deployment.manage = function(_, action)
            managed_actions[#managed_actions + 1] = action
            if action == "start" then
                return { host = "app-echo.skynet-test-apps.svc" }
            end
            return { exit_code = 0 }
        end

        local instance = Center:new()
        instance.key, instance.epoch = "key", "epoch"
        instance.codec:init("app-center")
        instance.apps["app-center"] = { app_id = "app-center", enabled = true, version = "1.3.0" }
        instance.documents.echo = {
            _id = "echo",
            approved = { name = "Echo", image_id = "sha256:echo" },
            database = { name = "app_echo", username = "app_echo", password = "pw" },
            desired = false,
            registration_key = string.rep("f", 64),
        }

        local svc = Service:new(instance)
        svc.owner = 1
        svc.state = "ready"

        local req_body = instance.codec:encode_body("AppCenterSetReq", { app_id = "echo", enabled = true })
        local req_code, req_raw
        local req_co = coroutine.create(function()
            req_code, req_raw = svc:invoke({ source = 2 }, "request", "key", "epoch",
                { administrator = true, username = "admin" }, req_body)
        end)
        local ok_req, req_tag = coroutine.resume(req_co)
        assert.is_true(ok_req, tostring(req_tag))
        assert.are.equal("sleeping", req_tag)
        assert.are.equal(1, svc.active_commands)
        assert.is_false(instance.freezing)

        -- 发起关服：Service 先调 begin_close() 冻结 center，再挂起等待在途 request 结束。
        local close_code, close_ok
        local close_co = coroutine.create(function()
            close_code, close_ok = svc:invoke({ source = 1 }, "close")
        end)
        local ok_close, close_tag = coroutine.resume(close_co)
        assert.is_true(ok_close, tostring(close_tag))
        assert.are.equal("waiting_drain", close_tag)
        assert.is_true(instance.freezing)
        assert.is_false(instance.closed)

        -- 恢复被阻塞在等待应用注册的 request：因 freezing 已置位立即退出，无需等到 60 秒超时。
        assert.is_truthy(slept_co)
        local ok_resume, resume_err = coroutine.resume(req_co)
        assert.is_true(ok_resume, tostring(resume_err))
        assert.are.equal(error_code.succ, req_code)
        local res_name, res_payload = instance.codec:decode_body(req_raw, "Res")
        assert.are.equal("AppCenterSetRes", res_name)
        assert.are.equal(error_code.fail, res_payload.ret)
        assert.are.equal(0, svc.active_commands)
        assert.is_true(now < 200)

        -- 在途命令归零后恢复关服协程，close() 停掉应用并成功完成。
        local ok_finish, finish_err = coroutine.resume(close_co)
        assert.is_true(ok_finish, tostring(finish_err))
        assert.are.equal(error_code.succ, close_code)
        assert.is_true(close_ok)
        assert.is_true(instance.closed)
        assert.same({ "start", "stop" }, managed_actions)
    end)
end)

describe("应用中心审批与写入边界", function()
    it("写入成功但回执超时时，重新读取记录前不删除包", function()
        local root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        local digest = string.rep("a", 64)
        local stage = Packages.temp_root(root) .. "/.stage-submit"
        Packages.ensure_directory(stage)
        local folder = root .. "/echo/" .. digest
        local persisted
        local scope = Scope.new({
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {},
            ["skynet.queue"] = {},
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return string.rep("a", 32) end,
            },
            ["etc.cfg"] = { app_center = { client_package_root = root } },
            log = { failure = function() end },
            rpc = {
                call_timeout = function(_, _, command, _, payload)
                    if command == "insert" then
                        persisted = payload
                        return require("error_code").timeout
                    end
                    assert(command == "find_one")
                    return require("error_code").succ, persisted
                end
            },
        })
        local cleanup <close> = setmetatable({}, {
            __close = function()
                scope:restore()
                Packages.remove_tree(root)
            end
        })
        local catalog = require("app_center.app_catalog")
        local center = { documents = {}, uncertain = {} }
        local packaged = { image_id = "image", client = { name = "Echo", digest = digest }, stage = stage }
        assert.has_error(function()
            catalog.submit(center, "echo", { app_id = "echo", image = "echo:test", name = "Echo" }, packaged)
        end)
        assert.is_nil(packaged.stage)
        assert.is_true(center.uncertain.echo)
        catalog.prune_packages(center, "echo")
        assert.are.equal("directory", lfs.attributes(folder, "mode"))
        catalog.refresh(center, "echo")
        assert.is_nil(center.uncertain.echo)
        assert.are.equal(digest, center.documents.echo.pending.client.digest)
        assert.are.equal("directory", lfs.attributes(folder, "mode"))
    end)

    it("镜像缺失时先 retain 拦截且不建库，随后仍可拒绝或重新提交", function()
        local calls, persisted = {}, nil
        local request_id = string.rep("b", 32)
        local scope = Scope.new({
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function(_, action)
                    calls[#calls + 1] = action
                    if action == "retain" then error("Docker POST /images/tag HTTP 404") end
                end,
            },
            ["skynet.queue"] = {},
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return string.rep("c", 32) end,
            },
            ["etc.cfg"] = { app_center = { client_package_root = "/unused" } },
            log = { failure = function() end },
            rpc = {
                call_no_timeout = function(_, command, arg)
                    calls[#calls + 1] = command .. ":" .. tostring(arg)
                    return error_code.succ, true
                end,
                call_timeout = function(_, _, command, _, _, doc)
                    if command == "replace_one" then persisted = doc end
                    return error_code.succ, 1
                end,
            },
        })
        finally(function() scope:restore() end)
        local catalog = require("app_center.app_catalog")
        local center = {
            documents = {
                echo = {
                    _id = "echo",
                    pending = { request_id = request_id, name = "Echo", image = "echo:v1", image_id = "sha256:gone" },
                },
            },
            uncertain = {},
        }
        assert.has_error(function()
            catalog.review(center, "echo", { request_id = request_id, approve = true }, "admin")
        end)
        assert.same({ "retain" }, calls)
        assert.is_truthy(center.documents.echo.pending)
        assert.is_nil(center.documents.echo.database)

        catalog.review(center, "echo", { request_id = request_id, approve = false }, "admin")
        assert.same({ "retain", "revoke:app_" .. request_id }, calls)
        assert.is_nil(center.documents.echo.pending)
        assert.is_false(persisted.last.accepted)

        local next_id = catalog.submit(center, "echo", { name = "Echo", image = "echo:v2" }, { image_id = "sha256:ok" })
        assert.are.equal(string.rep("c", 32), next_id)
    end)

    it("建库后写库失败重试时按 request_id 幂等建库并一次写入", function()
        local request_id = string.rep("d", 32)
        local provisioned, fail_write = {}, true
        local persisted
        local scope = Scope.new({
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
            },
            ["skynet.queue"] = {},
            ["skynet.crypt"] = {},
            ["etc.cfg"] = { app_center = { client_package_root = "/unused" } },
            log = { failure = function() end },
            rpc = {
                call_no_timeout = function(_, command, arg)
                    assert.are.equal("provision", command)
                    provisioned[#provisioned + 1] = arg
                    return error_code.succ, {
                        name = "app_" .. arg,
                        username = "app_" .. arg,
                        password = "pw-" .. #provisioned,
                    }
                end,
                call_timeout = function(_, _, command, _, _, doc)
                    if command == "replace_one" then
                        if fail_write then
                            fail_write = false
                            return error_code.fail, 0
                        end
                        persisted = doc
                        return error_code.succ, 1
                    end
                    assert.are.equal("find_one", command)
                    return error_code.succ, {
                        _id = "echo",
                        pending = { request_id = request_id, name = "Echo", image = "echo:v1", image_id = "sha256:1" },
                    }
                end,
            },
        })
        finally(function() scope:restore() end)
        local catalog = require("app_center.app_catalog")
        local center = {
            documents = {
                echo = {
                    _id = "echo",
                    pending = { request_id = request_id, name = "Echo", image = "echo:v1", image_id = "sha256:1" },
                },
            },
            uncertain = {},
        }
        local ok, err = pcall(catalog.review, center, "echo", { request_id = request_id, approve = true }, "admin")
        assert.is_false(ok)
        assert.is_true(err.retryable)
        assert.is_true(center.uncertain.echo)

        catalog.refresh(center, "echo")
        catalog.review(center, "echo", { request_id = request_id, approve = true }, "admin")
        assert.same({ request_id, request_id }, provisioned)
        assert.is_nil(persisted.pending)
        assert.are.equal("app_" .. request_id, persisted.database.name)
        assert.are.equal("pw-2", persisted.database.password)
        assert.are.equal(request_id, persisted.approved.request_id)
        assert.is_true(persisted.desired)
    end)

    it("审批缺必填参数时在 retain 前拒绝；填齐后批准，修改参数触发重启且下架删库清参数", function()
        local request_id = string.rep("e", 32)
        local calls, persisted = {}, nil
        local deploy = {
            schema_version = 1,
            memory_mib = 512,
            egress = true,
            volume_mount_path = "/work",
            settings = {
                { key = "API_KEY", title = "上游密钥", secret = true, required = true },
                { key = "MODE", title = "模式", default_value = "safe", secret = false, required = false },
            },
        }
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function(_, action)
                    calls[#calls + 1] = "manage:" .. action
                    return { exit_code = 0 }
                end,
                start = function(_, app)
                    calls[#calls + 1] = "start"
                    app.enabled, app.address = true, 42
                end,
                stop = function(_, app)
                    calls[#calls + 1] = "stop"
                    app.enabled, app.address = false, nil
                end,
            },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = {},
            ["platform.nodes"] = {},
            ["etc.cfg"] = config,
            log = { info = function() end, failure = function() end },
            rpc = {
                call_no_timeout = function(_, command, arg)
                    calls[#calls + 1] = command .. ":" .. tostring(arg)
                    if command == "provision" then
                        return error_code.succ, { name = "app_" .. arg, username = "app_" .. arg, password = "pw" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, _, command, _, _, doc)
                    if command == "replace_one" then persisted = doc end
                    return error_code.succ, 1
                end,
            },
        })
        finally(function() scope:restore() end)
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local center = require("app_center"):new()
        center.codec:init("app-center")
        center.apps["app-center"] = { enabled = true, version = "1.3.0" }
        center.documents.demo = {
            _id = "demo",
            pending = {
                request_id = request_id,
                name = "Demo",
                image = "demo:v1",
                image_id = "sha256:1",
                deploy = deploy,
            },
        }

        -- 缺必填项在 retain 前被拦截
        local denied = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewReq", {
            app_id = "demo",
            request_id = request_id,
            approve = true,
        })
        assert.are.equal(error_code.fail, denied.ret)
        assert.matches("缺少必填参数: API_KEY", denied.error.message)
        assert.same({}, calls)

        -- 填齐必填项后批准成功，目录掩码不返回明文 secret
        local approved = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewReq", {
            app_id = "demo",
            request_id = request_id,
            approve = true,
            settings = { { key = "API_KEY", value = "super-secret" } },
        })
        assert.are.equal(error_code.succ, approved.ret)
        assert.same({ "manage:retain", "provision:" .. request_id }, calls)
        assert.are.equal("super-secret", persisted.settings.API_KEY)
        assert.is_string(persisted.registration_key)
        assert.are.equal(64, #persisted.registration_key)

        local listed = center:handle_request({ administrator = true }, "AppCenterListReq", {})
        assert.same({
            { key = "API_KEY", value = "", configured = true },
            { key = "MODE",    value = "", configured = false },
        }, listed.services[2].settings)

        -- 运行中修改参数自动停启生效
        center:_reconcile("demo")
        calls = {}
        local updated = center:handle_request({ administrator = true }, "AppCenterSettingsSetReq", {
            app_id = "demo",
            settings = { { key = "MODE", value = "fast" } },
        })
        assert.are.equal(error_code.succ, updated.ret)
        assert.same({ "stop", "start" }, calls)

        -- 下架彻底删容器、撤销账号、删库并清空参数与 approved
        calls = {}
        local removed = center:handle_request({ administrator = true }, "AppCenterRemoveReq", { app_id = "demo" })
        assert.are.equal(error_code.succ, removed.ret)
        assert.same({
            "stop",
            "manage:remove",
            "revoke:app_" .. request_id,
            "drop_database:app_" .. request_id,
        }, calls)
        assert.is_nil(persisted.database)
        assert.is_nil(persisted.approved)
        assert.is_nil(persisted.settings)
        assert.is_nil(persisted.secret_keys)
        assert.is_nil(persisted.sandbox_token)
        assert.is_nil(persisted.registration_key)
    end)

    it("沙盒策略按 epoch+revision 同步，停用时推送撤回快照", function()
        local calls = {}
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                start = function(_, app) app.enabled, app.address = true, 42 end,
                stop = function(_, app) app.enabled, app.address = false, nil end,
            },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = {
                proxy = function(node, name)
                    if node == "sandbox_manager" and name == "@sandbox_manager" then return 88 end
                    return 81
                end,
            },
            ["platform.nodes"] = {},
            ["etc.cfg"] = {
                cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082", sandbox_manager = "127.0.0.1:18092" } },
                app_center = { project = "skynet-test", client_package_root = "/unused" },
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call = function(addr, command, key, payload)
                    calls[#calls + 1] = { addr = addr, command = command, key = key, payload = payload }
                    return error_code.succ, true
                end,
            },
        })
        finally(function() scope:restore() end)
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local center = require("app_center"):new()
        center.codec:init("app-center")
        center.key, center.epoch = "k", "ep-1"
        center.documents.agent = {
            _id = "agent",
            desired = true,
            sandbox_token = "tok-64",
            registration_key = string.rep("a", 64),
            approved = {
                name = "Agent",
                image_id = "sha256:agent",
                deploy = {
                    volume_mount_path = "/work",
                    sandboxes = { max_concurrent = 20, templates = { workspace = {} } },
                },
            },
        }

        local snap = center:sandbox_policies({}, "k")
        assert.are.equal("ep-1", snap.epoch)
        assert.are.equal(0, snap.revision)
        assert.are.equal("tok-64", snap.apps.agent.token)
        local expected_pvc = require("k8s_compiler").pvc_name("agent")
        assert.are.equal(expected_pvc, snap.apps.agent.volume_name)
        assert.is_nil(center:sandbox_policies({}, "k", "ep-1", 0))

        center.apps.agent = { app_id = "agent", enabled = false }
        center:_set(center.apps.agent, true)

        -- 停用时向 Sandbox Manager 推送撤回后的沙盒策略快照（沙盒 Pod 由 K8s ownerReferences GC 回收）。
        calls = {}
        center.documents.agent.desired = false
        center:_set(center.apps.agent, false)
        local saw_policy_push = false
        for _, item in ipairs(calls) do
            if item.addr == 88 and item.command == "update_policies" then
                saw_policy_push = true
                assert.is_nil(item.payload.apps.agent)
            end
        end
        assert.is_true(saw_policy_push)
    end)
end)
