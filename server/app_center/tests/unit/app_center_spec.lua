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

    it("离线获批应用仍可发现，目录返回可信 developer，待审应用只出现在管理员列表", function()
        center.documents.echo = {
            creator_username = "alice",
            approved = { name = "Echo" },
        }
        center.documents.pending = { pending = { name = "待审" } }
        local page = center:handle_request({}, "AppCenterListReq", {})
        assert.are.equal(2, #page.catalog)
        assert.are.equal("平台内置", page.catalog[1].developer)
        assert.are.equal("echo", page.catalog[2].app_id)
        assert.are.equal("alice", page.catalog[2].developer)
        assert.is_false(page.catalog[2].online)
        assert.same({}, page.services)
        page = center:handle_request({ administrator = true }, "AppCenterListReq", {})
        assert.are.equal(3, #page.services)
        assert.are.equal("pending", page.services[3].app_id)
    end)

    it("待审与测试槽仅允许中心管理员或应用管理员读取已声明的商店图片素材，拒绝普通用户与非素材文件", function()
        local root = os.tmpname()
        os.remove(root)
        local pending_digest = string.rep("1", 64)
        local test_digest = string.rep("2", 64)
        for _, digest in ipairs({ pending_digest, test_digest }) do
            local folder = root .. "/notes/" .. digest
            Packages.ensure_directory(folder .. "/store/screenshots")
            local m <close> = assert(io.open(folder .. "/manifest.json", "wb"))
            assert(m:write(
                '{"files":{"runtime.js":"a","store/icon.png":"b","store/screenshots/01.png":"c","store/draft.png":"d"}}'
            ))
            local r <close> = assert(io.open(folder .. "/runtime.js", "wb"))
            assert(r:write("secret-runtime"))
            local ic <close> = assert(io.open(folder .. "/store/icon.png", "wb"))
            assert(ic:write("icon-bytes-" .. digest:sub(1, 1)))
            local sc <close> = assert(io.open(folder .. "/store/screenshots/01.png", "wb"))
            assert(sc:write("shot-bytes-" .. digest:sub(1, 1)))
            local dr <close> = assert(io.open(folder .. "/store/draft.png", "wb"))
            assert(dr:write("undeclared-draft"))
        end
        config.app_center.client_package_root = root
        config.app_center.platform_apps = { { app_id = "agent" } }
        finally(function()
            config.app_center.client_package_root = "/unused"
            config.app_center.platform_apps = nil
            Packages.remove_tree(root)
        end)
        center.documents.notes = {
            _id = "notes",
            created = true,
            pending = {
                name = "Notes",
                client = {
                    digest = pending_digest,
                    icon = "store/icon.png",
                    screenshots = { "store/screenshots/01.png" },
                },
            },
            test_slot = {
                name = "Notes",
                client = {
                    digest = test_digest,
                    icon = "store/icon.png",
                    screenshots = { "store/screenshots/01.png" },
                },
            },
        }
        local function fetch(identity, digest, path)
            return center:handle_request(identity, "AppCenterClientPackageFileReq", {
                app_id = "notes",
                digest = digest,
                path = path,
                offset = 0,
                max_bytes = 1024,
            })
        end

        -- 普通用户不能读取待审或测试槽的任何文件
        assert.are_not.equal(1, fetch({ user_id = "u-normal" }, pending_digest, "store/icon.png").ret)
        assert.are_not.equal(1, fetch({ user_id = "u-normal" }, test_digest, "store/screenshots/01.png").ret)

        -- 中心管理员可读取 pending 与 test_slot 已声明图标与展示图，但不能读取 runtime.js 或未声明文件
        local admin = { user_id = "u-admin", administrator = true }
        assert.are.equal("icon-bytes-1", fetch(admin, pending_digest, "store/icon.png").data)
        assert.are.equal("shot-bytes-2", fetch(admin, test_digest, "store/screenshots/01.png").data)
        assert.are_not.equal(1, fetch(admin, pending_digest, "runtime.js").ret)
        assert.are_not.equal(1, fetch(admin, pending_digest, "store/draft.png").ret)

        -- 本应用管理员同样可读取待审与测试槽声明素材，且不可越权读取 runtime.js
        local app_admin = { user_id = "u-dev", app_admin_ids = { "notes" } }
        assert.are.equal("icon-bytes-2", fetch(app_admin, test_digest, "store/icon.png").data)
        assert.are_not.equal(1, fetch(app_admin, test_digest, "runtime.js").ret)
    end)

    it("客户端包按批准摘要分块读取，清单解析一次后复用", function()
        local root = os.tmpname()
        os.remove(root)
        local digest = string.rep("c", 64)
        local folder = root .. "/echo/" .. digest
        Packages.ensure_directory(folder)
        config.app_center.client_package_root = root
        config.app_center.platform_apps = { { app_id = "agent" } }
        finally(function()
            config.app_center.client_package_root = "/unused"
            config.app_center.platform_apps = nil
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

    it("按实际 192 KiB 单帧预算分页，并支持单条超大记录（>192 KiB 且 <4 MiB）独立成页且前后游标不丢不重", function()
        local limits = Frame.limits()
        local client = { description = string.rep("应用", 120), permissions = {}, network_origins = {} }
        for index = 1, 50 do client.permissions[index] = "apps.call:example:" .. string.rep("a", 140) end
        for index = 1, 24 do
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
            assert.is_true(#frame <= limits.fragment_chunk_bytes)
            for _, item in ipairs(page.catalog) do
                assert.is_nil(ids[item.app_id])
                ids[item.app_id] = true
            end
            after = page.next_app_id or ""
        until after == ""
        assert.is_true(pages > 1)
        for index = 1, 24 do assert.is_true(ids[string.format("test-%02d", index)]) end

        -- 构造单条超过 192 KiB 单帧上限（48 个满额参数 + 测试槽 + 待审 + 正式 + 满额 AI 报告与例外说明）
        -- 的应用夹在普通记录前后，验证单条独立成页且不超过 4 MiB 整包上限、前后游标推进无重复无遗漏。
        center.documents = {}
        local big_settings_defs = {}
        local big_settings_vals = {}
        for i = 1, 48 do
            local key = string.format("SETTING_KEY_%02d", i)
            big_settings_defs[i] = {
                key = key,
                title = string.rep("参", 24) .. tostring(i),
                default_value = string.rep("v", 1600),
                secret = false,
                required = false,
            }
            big_settings_vals[key] = string.rep("x", 1600)
        end
        local big_deploy = { memory_mib = 512, egress = false, settings = big_settings_defs }
        local big_review = {
            status = "completed",
            verdict = "warn",
            summary = string.rep("总", 200),
            reviewer_model = "review-model",
            reviewed_at = 1700000000,
            image_id = "registry.local/mid@sha256:" .. string.rep("a", 64),
            findings = {
                {
                    rule_id = "R4",
                    severity = "warn",
                    file = "src/service/mid/init.lua",
                    line = 42,
                    title = string.rep("示", 40),
                    detail = string.rep("详", 200),
                    suggestion = string.rep("建", 100),
                },
            },
        }
        center.documents["aa-before"] = {
            created = true,
            name = "前置普通应用",
            approved = { name = "前置普通应用" },
        }
        center.documents["mm-oversized"] = {
            created = true,
            name = "超大参数应用",
            approved = { name = "超大参数应用", deploy = big_deploy },
            pending = {
                request_id = "req-big",
                name = "超大参数应用",
                image = "registry.local/mid:v2",
                image_id = "registry.local/mid@sha256:" .. string.rep("a", 64),
                deploy = big_deploy,
                ai_review = big_review,
                exception_note = string.rep("说", 500),
                block_count = 2,
            },
            test_slot = {
                name = "超大参数应用",
                image = "registry.local/mid:v2",
                image_id = "registry.local/mid@sha256:" .. string.rep("a", 64),
                deploy = big_deploy,
            },
            settings = big_settings_vals,
            test_settings = big_settings_vals,
        }
        center.documents["zz-after"] = {
            created = true,
            name = "后置普通应用",
            approved = { name = "后置普通应用" },
        }

        local seen_services, oversized_page_bytes = {}, nil
        after = ""
        repeat
            local page = center:handle_request({ administrator = true }, "AppCenterListReq", { after_app_id = after })
            assert.are.equal(1, page.ret)
            local frame = Frame.pack(Frame.response, 1, "app-center", center.codec:encode_body("AppCenterListRes", page))
            assert.is_true(#frame <= limits.max_message_bytes)
            for _, svc in ipairs(page.services) do
                assert.is_nil(seen_services[svc.app_id])
                seen_services[svc.app_id] = svc
                if svc.app_id == "mm-oversized" then
                    oversized_page_bytes = #frame
                    assert.are.equal(1, #page.services)
                end
            end
            after = page.next_app_id or ""
        until after == ""
        assert.is_truthy(oversized_page_bytes and oversized_page_bytes > limits.fragment_chunk_bytes,
            "预期超大单条记录触发 >192 KiB 透明分片路径，实际字节=" .. tostring(oversized_page_bytes))
        assert.is_truthy(seen_services["aa-before"])
        assert.is_truthy(seen_services["mm-oversized"])
        assert.is_truthy(seen_services["zz-after"])
        assert.are.equal(string.rep("说", 500), seen_services["mm-oversized"].pending.exception_note)
        assert.are.equal(2, seen_services["mm-oversized"].pending.block_count)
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
            local response = center:handle_request({
                user_id = "u-1",
                username = "alice",
                administrator = false,
            }, "AppCenterCreateAppReq", { app_id = id, name = "Demo" })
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
        local denied = center:handle_request({
            user_id = "u-1",
            username = "alice",
            administrator = false,
        }, "AppCenterCreateAppReq", { app_id = "echo", name = "Echo" })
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

    it("测试构建包提取在应用锁外执行，不阻塞目录查询与关服并回收暂存目录", function()
        local root = os.tmpname()
        os.remove(root)
        local stage = Packages.temp_root(root) .. "/.stage-concurrent"
        Packages.ensure_directory(stage)
        config.app_center.client_package_root = root
        config.app_center.platform_apps = { { app_id = "agent" } }
        finally(function()
            config.app_center.client_package_root = "/unused"
            config.app_center.platform_apps = nil
            Packages.remove_tree(root)
        end)
        center.key = "deployment-key"
        local agent_key = string.rep("9", 64)
        center.documents.agent = { _id = "agent", created = true, registration_key = agent_key }
        center.documents.echo = {
            _id = "echo",
            created = true,
            lifecycle_id = string.rep("1", 32),
            name = "Echo",
            git_repo = {
                org = "skynet-apps",
                repo = "echo",
                clone_url = "http://gitea.local:3000/skynet-apps/echo.git",
                bot_username = "bot-1-echo",
                bot_token = "gtok",
            },
        }
        center.gitea_override = {
            url = "http://gitea.local:3000",
            org = "skynet-apps",
            registry_host =
            "gitea.local:3000",
            insecure = true
        }
        center.gitea_platform = {
            pull_bot = { username = "bot-pull-1", token = "pull-tok" },
            push_bot = { username = "bot-push-1", token = "push-tok" },
        }
        center.gateway = 999
        center.app_builder = 888
        package.loaded.rpc.call_timeout = function(_, target, cmd)
            if target == 999 and cmd == "check_app_admin" then
                return error_code.succ, { ok = true, user_id = "u-1", username = "alice", is_app_admin = true }
            end
            if target == 888 and cmd == "build_from_git" then
                return error_code.succ, {
                    ok = true,
                    status = "built",
                    app_id = "echo",
                    build_id = "b1",
                    commit_sha = string.rep("a", 40),
                    image = "gitea.local:3000/skynet-apps/echo:build-b1",
                    image_id = "gitea.local:3000/skynet-apps/echo@sha256:" .. string.rep("a", 64),
                    version = "0.1.0",
                    name = "Echo",
                }
            end
            return error_code.succ, 1
        end
        local deployment = require("app_center.deployment")
        local pinned = "gitea.local:3000/skynet-apps/echo@sha256:" .. string.rep("a", 64)
        deployment.package = function()
            coroutine.yield("packaging")
            return { image_id = pinned, client = { name = "Echo", digest = string.rep("e", 64) }, stage = stage }
        end
        local worker = coroutine.create(function()
            return center:platform_build_test_app({}, "agent", agent_key, {
                app_id = "echo",
                commit_sha = string.rep("a", 40),
                user_id = "u-1",
                name = "Echo",
            })
        end)
        local ok, yielded = coroutine.resume(worker)
        assert.is_true(ok)
        assert.are.equal("packaging", yielded)

        local page = center:handle_request({}, "AppCenterListReq", {})
        assert.are.equal(error_code.succ, page.ret)
        assert.is_true(center:close())

        local done, response = coroutine.resume(worker)
        assert.is_true(done)
        assert.is_false(response.ok)
        assert.are.equal("节点正在关闭", response.error)
        assert.is_nil(lfs.attributes(stage))
        assert.is_nil(center.building_apps.echo)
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

    it("begin_close 立即置位 freezing 且可重复调用", function()
        assert.is_false(center.freezing)
        center:begin_close()
        assert.is_true(center.freezing)
        center:begin_close()
        assert.is_true(center.freezing)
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
                call_no_timeout = function(_, command, arg)
                    assert.are.equal("provision", command)
                    return require("error_code").succ, {
                        name = "app_test_" .. arg,
                        username = "app_test_" .. arg,
                        password = "pw",
                    }
                end,
                call_timeout = function(_, _, command, _, payload, replacement)
                    if command == "replace_one" then
                        persisted = replacement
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
        local center = { documents = { echo = { _id = "echo", created = true, name = "Echo" } }, uncertain = {} }
        local pinned = "registry.local/echo@sha256:" .. string.rep("a", 64)
        local packaged = {
            image_id = pinned,
            client = { name = "Echo", digest = digest },
            deploy = { schema = "echo/schema.proto" },
            stage = stage,
        }
        assert.has_error(function()
            catalog.apply_test_build(center, "echo", {
                build_id = string.rep("a", 32),
                image = "echo:test",
                image_id = pinned,
                name = "Echo",
            }, packaged)
        end)
        assert.is_nil(packaged.stage)
        assert.is_true(center.uncertain.echo)
        catalog.prune_packages(center, "echo")
        assert.are.equal("directory", lfs.attributes(folder, "mode"))
        catalog.refresh(center, "echo")
        assert.is_nil(center.uncertain.echo)
        assert.are.equal(digest, center.documents.echo.test_slot.client.digest)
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
                call_timeout = function(_, target, command, _, arg2, doc)
                    if target == 999 and command == "revoke_all_app_admins" then
                        calls[#calls + 1] = "revoke_admins:" .. tostring(arg2)
                        return error_code.succ, true
                    end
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
                    pending = {
                        request_id = request_id,
                        name = "Echo",
                        image = "echo:v1",
                        image_id = "sha256:gone",
                        ai_review = { status = "completed", verdict = "pass", image_id = "sha256:gone" },
                    },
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

        center.documents.echo.created = true
        local echo_v2_img = "registry.local/echo@sha256:" .. string.rep("2", 64)
        center.documents.echo.test_slot = {
            name = "Echo",
            image = "echo:v2",
            image_id = echo_v2_img,
            ai_review = { status = "completed", verdict = "pass", image_id = echo_v2_img },
        }
        local next_id = catalog.submit_release(center, "echo", { name = "Echo" })
        assert.are.equal(32, #next_id)
        assert.is_truthy(next_id:match("^%x+$"))
        assert.are_not.equal(request_id, next_id)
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
                        pending = {
                            request_id = request_id,
                            name = "Echo",
                            image = "echo:v1",
                            image_id = "sha256:1",
                            ai_review = { status = "completed", verdict = "pass", image_id = "sha256:1" },
                        },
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
                    pending = {
                        request_id = request_id,
                        name = "Echo",
                        image = "echo:v1",
                        image_id = "sha256:1",
                        ai_review = { status = "completed", verdict = "pass", image_id = "sha256:1" },
                    },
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
            ["skynet.cluster"] = { register = function() end },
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
                call = function() return error_code.succ end,
                call_no_timeout = function(_, command, arg)
                    calls[#calls + 1] = command .. ":" .. tostring(arg)
                    if command == "provision" then
                        return error_code.succ, { name = "app_" .. arg, username = "app_" .. arg, password = "pw" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, target, command, _, arg2, doc)
                    if target == 999 and command == "revoke_all_app_admins" then
                        calls[#calls + 1] = "revoke_admins:" .. tostring(arg2)
                        return error_code.succ, true
                    end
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
        center.key, center.gateway = "cluster-k", 999
        center.apps["app-center"] = { enabled = true, version = "1.3.0" }
        center.documents.demo = {
            _id = "demo",
            pending = {
                request_id = request_id,
                name = "Demo",
                image = "demo:v1",
                image_id = "sha256:1",
                deploy = deploy,
                ai_review = { status = "completed", verdict = "pass", image_id = "sha256:1" },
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

        -- 下架彻底删容器、撤销账号、删库并清空参数与 approved（须携带匹配 lifecycle_id）
        calls = {}
        local bad_rm = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "demo",
            expected_lifecycle_id = "wrong-lifecycle",
        })
        assert.are.equal(error_code.fail, bad_rm.ret)
        assert.matches("生命周期标识不匹配", bad_rm.error.message)
        assert.same({}, calls)

        local removed = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "demo",
            expected_lifecycle_id = persisted.lifecycle_id,
        })
        assert.are.equal(error_code.succ, removed.ret)
        assert.same({
            "stop",
            "manage:remove",
            "revoke:app_" .. request_id,
            "drop_database:app_" .. request_id,
            "revoke_admins:demo",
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
            ["skynet.cluster"] = { register = function() end },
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
        local expected_pvc = require("k8s.names").pvc_name("agent")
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

    it("platform_apps 启动自动登记批准、升级保留库与参数、同镜像幂等跳过", function()
        local calls, persisted = {}, {}
        local packaged_ver = 1
        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function(fn) fn() end,
                sleep = function() end,
            },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                package = function(app, opts)
                    calls[#calls + 1] = "package:" .. app.app_id .. ":" .. tostring(opts and opts.allow_sandboxes)
                    return {
                        image_id = "registry.local/agent@sha256:" .. string.rep(tostring(packaged_ver), 64),
                        deploy = {
                            schema_version = 1,
                            schema = "agent/schema.proto",
                            memory_mib = 512,
                            egress = true,
                            settings = {
                                { key = "APP_INSTANCES", title = "实例数", default_value = "2", secret = false, required = false },
                            },
                            sandboxes = {
                                max_concurrent = 4,
                                templates = {
                                    workspace = {
                                        containers = {
                                            {
                                                name = "runner",
                                                image = "ws:local",
                                                image_id = "ws@sha256:" .. string.rep(tostring(packaged_ver), 64),
                                            },
                                        },
                                    },
                                },
                            },
                        },
                    }
                end,
                manage = function(_, action)
                    calls[#calls + 1] = "manage:" .. action
                    return { exit_code = 0 }
                end,
                start = function(_, app)
                    calls[#calls + 1] = "start:" .. app.app_id
                    app.enabled, app.address = true, 42
                end,
                stop = function(_, app)
                    calls[#calls + 1] = "stop:" .. app.app_id
                    app.enabled, app.address = false, nil
                end,
            },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = {},
            ["platform.nodes"] = {},
            ["etc.cfg"] = {
                cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082" } },
                app_center = {
                    client_package_root = "/unused",
                    platform_apps = {
                        { app_id = "agent", name = "Agent", image = "registry.local/agent:local" },
                    },
                },
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_no_timeout = function(_, command, arg)
                    calls[#calls + 1] = command .. ":" .. tostring(arg)
                    return error_code.succ, { name = "app_" .. arg, username = "app_" .. arg, password = "pw" }
                end,
                call_timeout = function(_, _, command, _, arg1, arg2)
                    if command == "insert" then
                        persisted[arg1._id] = arg1
                        calls[#calls + 1] = "insert"
                    elseif command == "replace_one" then
                        persisted[arg2._id] = arg2
                        calls[#calls + 1] = "replace_one"
                    end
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
        local spec = { app_id = "agent", name = "Agent", image = "registry.local/agent:local" }
        center.platform_syncing.agent = true
        center:_reconcile_platform_app(spec)

        assert.is_nil(center.platform_syncing.agent)
        local doc = center.documents.agent
        assert.is_truthy(doc and doc.approved)
        assert.are.equal("platform", doc.last.reviewer)
        assert.are.equal("agent/schema.proto", doc.approved.deploy.schema)
        assert.is_true(doc.desired)
        assert.is_truthy(doc.database)
        assert.are.equal(64, #doc.registration_key)
        assert.are.equal(64, #doc.sandbox_token)
        assert.are.equal("package:agent:true", calls[1])

        -- 保留管理员手工修改的参数后，同镜像再次对账幂等跳过，不写库
        doc.settings = { APP_INSTANCES = "4" }
        local db_before, reg_before, tok_before = doc.database.name, doc.registration_key, doc.sandbox_token
        calls = {}
        center.platform_syncing.agent = true
        center:_reconcile_platform_app(spec)
        assert.same({ "package:agent:true" }, calls)

        -- 镜像升级时自动批准新版本，保留原有数据库、注册密钥、沙盒令牌和已保存参数
        packaged_ver = 2
        calls = {}
        center.platform_syncing.agent = true
        center:_reconcile_platform_app(spec)
        local upgraded = center.documents.agent
        assert.are.equal("registry.local/agent@sha256:" .. string.rep("2", 64), upgraded.approved.image_id)
        assert.are.equal(db_before, upgraded.database.name)
        assert.are.equal(reg_before, upgraded.registration_key)
        assert.are.equal(tok_before, upgraded.sandbox_token)
        assert.are.equal("4", upgraded.settings.APP_INSTANCES)
        assert.are.equal("platform", upgraded.last.reviewer)
    end)

    it("立项幂等审批、build_ticket 防伪造与重放、双槽隔离、资源审批与彻底下架清理", function()
        local granted_admins = {}
        local revoked_apps = {}
        local fail_revoke = false
        local managed_calls = {}
        local packaged_deploy = { schema = "notes/schema.proto" }
        local user_admins = { ["u-admin"] = { is_center_admin = true, is_app_admin = true } }
        local persisted = {}
        local pinned = "registry.local/notes@sha256:" .. string.rep("7", 64)
        local test_digest = string.rep("9", 64)
        local prod_digest = string.rep("8", 64)
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["skynet.cluster"] = { register = function() end },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                package = function(_, opts)
                    assert.is_false(opts.allow_sandboxes)
                    return {
                        image_id = pinned,
                        client = {
                            name = "Notes",
                            version = "0.1.0",
                            description = "随手记下想法与清单",
                            category = "productivity",
                            introduction = "一款轻量云端笔记应用，支持多端同步与快速检索。",
                            release_notes = "首个版本，支持笔记创建与搜索。",
                            icon = "store/icon.png",
                            screenshots = { "store/screenshots/01.png" },
                            digest = test_digest,
                        },
                        deploy = table.deep_copy(packaged_deploy),
                    }
                end,
                manage = function(app, action)
                    managed_calls[#managed_calls + 1] = (app.slot or "prod") .. ":" .. action .. ":" .. app.app_id
                    return { exit_code = 0 }
                end,
                start = function(_, app)
                    app.enabled, app.address, app.count = true, 55, 1
                end,
                stop = function(_, app)
                    app.enabled, app.address, app.count = false, nil, 0
                end,
            },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return string.rep("e", 32) end,
            },
            ["skynet.cluster"] = {},
            ["platform.nodes"] = {},
            ["etc.cfg"] = {
                cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082", app_builder = "127.0.0.1:18096" } },
                app_center = {
                    client_package_root = "/unused",
                    project = "skynet-agent",
                    core_namespace = "skynet-agent-core",
                    web_entry_port = 18788,
                    platform_web_target = "web-client.skynet-agent-core.svc.cluster.local:18788",
                    gitea = {
                        url = "http://gitea.local:3000",
                        org = "skynet-apps",
                        registry_host = "gitea.local:3000",
                        insecure = true,
                    },
                    platform_apps = {
                        { app_id = "agent", name = "Agent", image = "registry.local/agent:local" },
                    },
                },
            },
            gitea_client = {
                instance_hash = function() return "11223344" end,
                repo_clone_url = require("gitea_client").repo_clone_url,
                ensure_platform_bots = function()
                    return {
                        org = "skynet-apps",
                        org_id = 1,
                        pull_bot = { user_id = 2, username = "bot-pull-11223344", token = "pull-tok" },
                        push_bot = { user_id = 3, username = "bot-push-11223344", token = "push-tok" },
                    }
                end,
                provision_app_repo = function(_, aid)
                    return {
                        org = "skynet-apps",
                        org_id = 1,
                        repo = aid,
                        repo_id = 10,
                        bot_username = "bot-11223344-" .. aid,
                        bot_user_id = 11,
                        bot_token = "git-tok-" .. aid,
                    }
                end,
                delete_oci_package_version = function() return true end,
                remove_app_resources = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call = function() return error_code.succ end,
                call_no_timeout = function(_, command, arg, slot)
                    if command == "provision" then
                        local prefix = slot == "test" and "app_test_" or "app_"
                        return error_code.succ, { name = prefix .. arg, username = prefix .. arg, password = "pw" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, target, command, arg1, arg2, arg3)
                    if target == ".database" then
                        if command == "insert" then
                            persisted[arg2._id] = arg2
                            return error_code.succ, 1
                        elseif command == "replace_one" then
                            persisted[arg3._id] = arg3
                            return error_code.succ, 1
                        end
                    elseif target == 888 and command == "build_from_git" then
                        local req = arg2
                        if packaged_deploy.memory_mib and packaged_deploy.memory_mib > (req.test_quota and req.test_quota.max_memory_mib or 512) then
                            return error_code.succ, {
                                ok = true,
                                status = "quota_exceeded",
                                app_id = req.app_id,
                                build_id = req.build_id,
                                commit_sha = req.commit_sha,
                                deploy = table.deep_copy(packaged_deploy),
                            }
                        end
                        return error_code.succ, {
                            ok = true,
                            status = "built",
                            app_id = req.app_id,
                            build_id = req.build_id,
                            commit_sha = req.commit_sha,
                            image = "gitea.local:3000/skynet-apps/" .. req.app_id .. ":build-" .. req.build_id,
                            image_id = pinned,
                            version = "0.1.0",
                            name = "Notes",
                            deploy = table.deep_copy(packaged_deploy),
                        }
                    elseif target == 999 then
                        if command == "grant_app_admin" then
                            granted_admins[#granted_admins + 1] = arg2 .. ":" .. arg3
                            user_admins[arg2] = user_admins[arg2] or {}
                            user_admins[arg2].is_app_admin = true
                            return error_code.succ, true
                        elseif command == "revoke_all_app_admins" then
                            if fail_revoke then
                                return error_code.call_fail, "网关暂时不可用"
                            end
                            revoked_apps[#revoked_apps + 1] = arg2
                            if user_admins["u-dev"] then user_admins["u-dev"].is_app_admin = false end
                            return error_code.succ, true
                        elseif command == "check_app_admin" then
                            local info = user_admins[arg2] or {}
                            return error_code.succ, {
                                ok = true,
                                user_id = arg2,
                                username = arg2 == "u-dev" and "dev" or "other",
                                system_role = info.is_center_admin and "super_admin" or "user",
                                is_center_admin = info.is_center_admin == true,
                                is_app_admin = info.is_app_admin == true,
                            }
                        elseif command == "issue_test_ticket" then
                            return error_code.succ, { ok = true, ticket = string.rep("t", 64), expires_in = 900 }
                        end
                    end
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
        center.apps["app-center"] = { app_id = "app-center", enabled = true, version = "1.10.0" }
        center.key, center.epoch, center.gateway, center.app_builder = "cluster-k", "ep-1", 999, 888
        center.gitea_platform = {
            org = "skynet-apps",
            org_id = 1,
            pull_bot = { user_id = 2, username = "bot-pull-11223344", token = "pull-tok" },
            push_bot = { user_id = 3, username = "bot-push-11223344", token = "push-tok" },
        }
        local agent_key = string.rep("a", 64)
        local test_sha = string.rep("c", 40)
        center.documents.agent = {
            _id = "agent",
            created = true,
            approved = {
                name = "Agent",
                image_id = "registry.local/agent@sha256:" .. string.rep("1", 64),
                deploy = {
                    schema = "agent/schema.proto",
                    sandboxes = {
                        max_concurrent = 4,
                        templates = {
                            workspace = { internal_targets = { "platform_web" } },
                        },
                    },
                },
            },
            desired = true,
            registration_key = agent_key,
            sandbox_token = string.rep("s", 64),
        }

        -- 1. 沙盒策略快照正确下发单一真源解析后的 platform_web 地址
        local sb_snap = center:_sandbox_policies_snapshot()
        assert.are.equal(
            "web-client.skynet-agent-core.svc.cluster.local:18788",
            sb_snap.apps.agent.sandboxes.templates.workspace.resolved_internal_targets.platform_web
        )

        -- 2. 非 agent 调用控制面构建 RPC 一律拒绝
        local denied_caller = center:platform_build_test_app({}, "echo", agent_key, {
            app_id = "notes",
            commit_sha = test_sha,
            user_id = "u-dev",
        })
        assert.is_false(denied_caller.ok)
        assert.is_truthy(denied_caller.error:find("仅 Agent"))

        -- 3. 未立项应用即使由超级管理员通过 Agent 发起也不自动批准，而是幂等提交立项申请
        local admin_agent_issue = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "admin-draft",
            name = "Admin Draft",
            user_id = "u-admin",
        })
        assert.is_true(admin_agent_issue.ok)
        assert.are.equal("pending_create", admin_agent_issue.status)
        assert.is_falsy(center.documents["admin-draft"].created)

        local first_issue = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            name = "Notes",
            user_id = "u-dev",
        })
        assert.is_true(first_issue.ok)
        assert.are.equal("pending_create", first_issue.status)
        local second_issue = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            name = "Notes",
            user_id = "u-dev",
        })
        assert.are.equal(first_issue.request_id, second_issue.request_id)

        -- 4. 管理员批准立项 -> 经内部 RPC 授予 u-dev 初始应用管理员并分配 Gitea 仓库
        local rev_res = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterReviewCreateReq", {
            app_id = "notes",
            request_id = first_issue.request_id,
            approve = true,
        })
        assert.are.equal(error_code.succ, rev_res.ret)
        assert.same({ "u-dev:notes" }, granted_admins)
        assert.is_table(center.documents.notes.git_repo)

        -- 5. 非应用管理员 u-other 无法查询仓库凭据或触发测试槽构建
        local denied_repo = center:platform_get_app_repo({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-other",
        })
        assert.is_false(denied_repo.ok)
        local denied_user = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = test_sha,
            user_id = "u-other",
        })
        assert.is_false(denied_user.ok)

        -- 6. u-dev 查询仓库凭据并触发单向封闭构建完成测试槽部署（不触碰正式槽）
        local repo_ok = center:platform_get_app_repo({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-dev",
        })
        assert.is_true(repo_ok.ok)
        assert.are.equal("bot-11223344-notes", repo_ok.git_username)

        center.documents.notes.approved = {
            name = "Notes",
            image = "notes:v0",
            image_id = "registry.local/notes@sha256:" .. string.rep("0", 64),
            client = { digest = prod_digest },
        }
        local built = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = test_sha,
            name = "Notes",
            user_id = "u-dev",
            as_admin = true,
        })
        assert.is_true(built.ok)
        assert.are.equal("running", built.status)
        assert.are.equal(test_sha, built.commit_sha)
        assert.is_truthy(built.test_url:find("^http://skynet%-test%-[0-9a-f]+%-18788%.localhost:18788/#test%-ticket="))
        assert.are.equal(prod_digest, center.documents.notes.approved.client.digest)
        assert.are.equal(test_digest, center.documents.notes.test_slot.client.digest)
        assert.are.equal(test_sha, center.documents.notes.test_slot.commit_sha)
        assert.is_nil(center.building_apps.notes)

        -- 7. test_scope 会话目录仅返回目标测试应用且拒绝管理请求
        local test_list = center:handle_request({
            user_id = "u-dev",
            username = "dev",
            administrator = false,
            test_scope = { app_id = "notes", as_admin = true },
        }, "AppCenterListReq", {})
        assert.are.equal(error_code.succ, test_list.ret)
        assert.are.equal(1, #test_list.catalog)
        assert.are.equal("notes", test_list.catalog[1].app_id)
        assert.is_true(test_list.catalog[1].is_test)
        assert.are.equal(test_digest, test_list.catalog[1].client.digest)
        assert.same({}, test_list.services)
        local denied_mgmt = center:handle_request({
            user_id = "u-dev",
            username = "dev",
            test_scope = { app_id = "notes", as_admin = true },
        }, "AppCenterOpenTestReq", { app_id = "notes" })
        assert.are.equal(error_code.fail, denied_mgmt.ret)

        -- 8. submit_release 必须先有匹配的 AI 审查报告，随后将测试槽同一 @sha256 镜像晋升为正式待审申请
        local blocked_rel = center:platform_submit_release({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-dev",
        })
        assert.is_false(blocked_rel.ok)
        assert.matches("AI 辅助审查", blocked_rel.error)

        local saved_notes_report = require("app_center.app_catalog").save_ai_review(center, "notes", {
            image_id = pinned,
            commit_sha = center.documents.notes.test_slot.commit_sha,
            reviewed_name = "Notes",
            ai_review = { status = "completed", verdict = "pass", summary = "通过" },
        })
        assert.are.equal("pass", saved_notes_report.verdict)

        local rel = center:platform_submit_release({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-dev",
        })
        assert.is_true(rel.ok)
        assert.are.equal(pinned, center.documents.notes.pending.image_id)

        -- 9. Builder 预检超基线资源直返 quota_exceeded（不编译不推镜），App Center 统一写前重检并生成额度单；人工批准后可启动
        packaged_deploy = {
            schema = "notes/schema.proto",
            memory_mib = 1024,
            egress = true,
            volume_mount_path = "/data",
        }
        local precheck_blocked = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = test_sha,
            name = "Notes",
            user_id = "u-dev",
        })
        assert.is_true(precheck_blocked.ok)
        assert.are.equal("pending_test_quota", precheck_blocked.status)
        assert.is_nil(center.building_apps.notes)
        assert.is_truthy(center.documents.notes.pending_test_quota)
        assert.are.equal(1024, center.documents.notes.pending_test_quota.max_memory_mib)
        assert.is_true(center.documents.notes.pending_test_quota.allow_egress)
        assert.is_true(center.documents.notes.pending_test_quota.allow_volume)

        -- 管理员在应用中心批准测试资源额度申请
        local approve_quota = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterReviewTestQuotaReq", {
            app_id = "notes",
            request_id = center.documents.notes.pending_test_quota.request_id,
            approve = true,
        })
        assert.are.equal(error_code.succ, approve_quota.ret)
        assert.is_nil(center.documents.notes.pending_test_quota)
        assert.same({ max_memory_mib = 1024, allow_egress = true, allow_volume = true },
            center.documents.notes.test_quota)

        -- 9b. 测试槽声明必填机密参数时进入 needs_test_settings，支持应用管理员独立配置测试参数且不触碰正式参数
        center.documents.notes.settings = { TEST_API_KEY = "prod-live-secret" }
        center.documents.notes.secret_keys = { TEST_API_KEY = true }
        packaged_deploy = {
            schema = "notes/schema.proto",
            memory_mib = 1024,
            egress = true,
            volume_mount_path = "/data",
            settings = {
                { key = "TEST_API_KEY", title = "测试密钥", secret = true, required = true },
                { key = "MODE", title = "模式", default_value = "dev", secret = false, required = false },
            },
        }
        local missing_built = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = test_sha,
            name = "Notes",
            user_id = "u-dev",
        })
        assert.is_true(missing_built.ok)
        assert.are.equal("needs_test_settings", missing_built.status)
        assert.same({ "TEST_API_KEY" }, missing_built.missing_keys)
        assert.is_false(center.documents.notes.test_desired)

        -- 非管理员配置测试参数被拒；应用管理员配置后自动启动，正式参数不受影响且列表接口对机密脱敏
        local denied_test_cfg = center:handle_request({
            user_id = "u-other",
            username = "other",
            administrator = false,
            app_admin_ids = {},
        }, "AppCenterTestSettingsSetReq", {
            app_id = "notes",
            settings = { { key = "TEST_API_KEY", value = "stolen" } },
        })
        assert.are.equal(error_code.fail, denied_test_cfg.ret)

        local dev_test_cfg = center:handle_request({
            user_id = "u-dev",
            username = "dev",
            administrator = false,
            app_admin_ids = { "notes" },
        }, "AppCenterTestSettingsSetReq", {
            app_id = "notes",
            settings = { { key = "TEST_API_KEY", value = "test-only-secret" } },
        })
        assert.are.equal(error_code.succ, dev_test_cfg.ret)
        assert.are.equal("test-only-secret", center.documents.notes.test_settings.TEST_API_KEY)
        assert.are.equal("prod-live-secret", center.documents.notes.settings.TEST_API_KEY)
        assert.is_true(center.documents.notes.test_desired)
        assert.is_true(center.test_apps.notes.enabled)

        local dev_page = center:handle_request({
            user_id = "u-dev",
            username = "dev",
            administrator = false,
            app_admin_ids = { "notes" },
        }, "AppCenterListReq", {})
        assert.are.equal(error_code.succ, dev_page.ret)
        local notes_svc
        for _, svc in ipairs(dev_page.services) do
            if svc.app_id == "notes" then notes_svc = svc end
        end
        assert.is_truthy(notes_svc)
        assert.same({
            { key = "MODE",         value = "", configured = false },
            { key = "TEST_API_KEY", value = "", configured = true },
        }, notes_svc.test_settings)

        -- 9c. 手动清理测试槽若恰好撞上停机 freezing，必须返回可重试失败且绝不能误报成功
        local prev_manage = package.loaded["app_center.deployment"].manage
        package.loaded["app_center.deployment"].manage = function(app, action)
            managed_calls[#managed_calls + 1] = (app.slot or "prod") .. ":" .. action .. ":" .. app.app_id
            if app.slot == "test" and action == "remove" then
                center.freezing = true
            end
            return { exit_code = 0 }
        end
        local freezing_rm_test = center:handle_request({
            user_id = "u-dev",
            username = "dev",
            administrator = false,
            app_admin_ids = { "notes" },
        }, "AppCenterRemoveTestReq", { app_id = "notes" })
        package.loaded["app_center.deployment"].manage = prev_manage
        center.freezing = false
        assert.are.equal(error_code.fail, freezing_rm_test.ret)
        assert.is_true(freezing_rm_test.error.retryable)
        assert.is_truthy(freezing_rm_test.error.message:find("正在关闭", 1, true))
        assert.is_truthy(center.documents.notes.test_slot)

        -- 10. 彻底下架若收回管理员权限暂败（revoke_admins_pending=true），在清理完成前必须拦截重新立项与审批，不得提前清除 removed
        managed_calls = {}
        fail_revoke = true
        local notes_lifecycle_id = center.documents.notes.lifecycle_id
        assert.is_string(notes_lifecycle_id)
        local partial_rm = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterRemoveReq", { app_id = "notes", expected_lifecycle_id = notes_lifecycle_id })
        assert.are.equal(error_code.fail, partial_rm.ret)
        assert.is_true(partial_rm.error.retryable)
        assert.is_true(center.documents.notes.removed)
        assert.is_true(center.documents.notes.revoke_admins_pending)
        assert.is_nil(center.documents.notes.approved)
        assert.is_nil(center.documents.notes.database)
        assert.is_nil(center.documents.notes.test_slot)

        local AppCatalog = require("app_center.app_catalog")
        assert.is_true(AppCatalog.has_pending_removal({ removed = true, test_slot = {} }))
        assert.is_true(AppCatalog.has_pending_removal({ removed = true, test_database = { name = "t" } }))
        assert.is_true(AppCatalog.has_pending_removal({ removed = true, git_repo = { repo = "notes" } }))
        assert.is_true(AppCatalog.has_pending_removal({ removed = true, revoke_admins_pending = true }))

        local blocked_recreate = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterCreateAppReq", { app_id = "notes", name = "Notes" })
        assert.are.equal(error_code.fail, blocked_recreate.ret)
        assert.is_true(blocked_recreate.error.retryable)
        assert.is_truthy(blocked_recreate.error.message:find("下架清理未完成", 1, true))
        assert.is_true(center.documents.notes.removed)
        assert.is_true(center.documents.notes.revoke_admins_pending)

        -- 即使文档上残留待审立项记录，review_create 也必须拦截直至下架清理完毕
        center.documents.notes.pending_create = {
            request_id = "stale-create",
            name = "Notes",
            applicant_user_id = "u-dev",
            applicant_username = "dev",
        }
        local blocked_review_create = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterReviewCreateReq", {
            app_id = "notes",
            request_id = "stale-create",
            approve = true,
        })
        assert.are.equal(error_code.fail, blocked_review_create.ret)
        assert.is_true(blocked_review_create.error.retryable)
        assert.is_truthy(blocked_review_create.error.message:find("下架清理未完成", 1, true))
        center.documents.notes.pending_create = nil

        -- Gateway 恢复后重试下架收敛，收回管理员权限并清除 revoke_admins_pending，随后允许重新立项
        fail_revoke = false
        local rm_res = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterRemoveReq", { app_id = "notes", expected_lifecycle_id = notes_lifecycle_id })
        assert.are.equal(error_code.succ, rm_res.ret)
        assert.is_true(center.documents.notes.removed)
        assert.is_nil(center.documents.notes.revoke_admins_pending)
        assert.is_nil(center.documents.notes.created)
        assert.is_nil(center.documents.notes.test_slot)
        assert.is_nil(center.documents.notes.test_settings)
        assert.is_nil(center.documents.notes.test_secret_keys)
        assert.is_nil(center.documents.notes.test_quota)
        assert.is_nil(center.test_apps.notes)
        assert.same({ "notes" }, revoked_apps)
        local saw_test_remove = false
        for _, call in ipairs(managed_calls) do
            if call == "test:remove:notes" then saw_test_remove = true end
        end
        assert.is_true(saw_test_remove)

        -- 下架后原开发者不能直接重推测试槽，必须重新立项审批
        local after_rm = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            name = "Notes",
            user_id = "u-dev",
        })
        assert.is_true(after_rm.ok)
        assert.are.equal("pending_create", after_rm.status)

        -- 11. 管理员经前端 AppCenterCreateAppReq 新建应用也必须进入待审（auto_approved = false）；
        --     批准立项后重复提交才幂等返回 auto_approved = true；无效名称/简介不分配锁表条目
        local bad_name_res = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterCreateAppReq", { app_id = "brand-new", name = "bad\nname" })
        assert.are.equal(error_code.fail, bad_name_res.ret)
        assert.is_nil(center.locks["brand-new"])

        local admin_ui_create = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterCreateAppReq", { app_id = "brand-new", name = "Brand New", description = "管理员立项也需审批" })
        assert.are.equal(error_code.succ, admin_ui_create.ret)
        assert.is_false(admin_ui_create.auto_approved)
        assert.is_string(admin_ui_create.request_id)
        assert.is_falsy(center.documents["brand-new"].created)
        assert.is_truthy(center.documents["brand-new"].pending_create)

        local approve_admin_new = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterReviewCreateReq", {
            app_id = "brand-new",
            request_id = admin_ui_create.request_id,
            approve = true,
        })
        assert.are.equal(error_code.succ, approve_admin_new.ret)
        assert.is_true(center.documents["brand-new"].created)

        local dup_created = center:handle_request({
            user_id = "u-admin",
            username = "admin",
            administrator = true,
        }, "AppCenterCreateAppReq", { app_id = "brand-new", name = "Brand New" })
        assert.are.equal(error_code.succ, dup_created.ret)
        assert.is_true(dup_created.auto_approved)

        -- 12. 构建期间撤销管理员权限：正常构建与 quota_exceeded 共用写前检查均被拒绝，不落盘、不生成额度单
        user_admins["u-dev"].is_app_admin = true
        center.documents["revoke-check"] = {
            _id = "revoke-check",
            created = true,
            lifecycle_id = string.rep("2", 32),
            name = "RevokeCheck",
            git_repo = {
                org = "skynet-apps",
                repo = "revoke-check",
                clone_url = "http://gitea.local:3000/skynet-apps/revoke-check.git",
                bot_username = "bot-11223344-revoke-check",
                bot_token = "gtok",
            },
        }
        local orig_rpc = package.loaded.rpc.call_timeout
        package.loaded.rpc.call_timeout = function(timeout, target, command, arg1, arg2, arg3)
            if target == 888 and command == "build_from_git" then
                -- 模拟 Builder 构建期间管理员权限被撤销
                user_admins["u-dev"].is_app_admin = false
            end
            return orig_rpc(timeout, target, command, arg1, arg2, arg3)
        end
        packaged_deploy = { schema = "notes/schema.proto", memory_mib = 256, egress = false }
        local rev_built = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "revoke-check",
            commit_sha = test_sha,
            name = "RevokeCheck",
            user_id = "u-dev",
        })
        assert.is_false(rev_built.ok)
        assert.matches("管理权限", rev_built.error)
        assert.is_nil(center.documents["revoke-check"].test_slot)
        assert.is_nil(center.building_apps["revoke-check"])

        -- quota_exceeded 分支同样在短锁重检权限，被撤权时不生成额度申请单
        user_admins["u-dev"].is_app_admin = true
        packaged_deploy = { schema = "notes/schema.proto", memory_mib = 1024, egress = true }
        local rev_quota = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "revoke-check",
            commit_sha = test_sha,
            name = "RevokeCheck",
            user_id = "u-dev",
        })
        package.loaded.rpc.call_timeout = orig_rpc
        assert.is_false(rev_quota.ok)
        assert.matches("管理权限", rev_quota.error)
        assert.is_nil(center.documents["revoke-check"].pending_test_quota)
    end)

    it("AppCatalog.open 隔离非法文档、_catalog_page 隔离单条损坏记录、_reconcile_all 跳过已彻底下架应用且 register 严校 slot", function()
        local failure_logs = {}
        local forked = {}
        local iso_scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function(fn)
                    forked[#forked + 1] = fn
                end,
            },
            ["skynet.cluster"] = {},
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["platform.nodes"] = {},
            ["app_center.deployment"] = { cleanup_packages = function() end },
            ["etc.cfg"] = config,
            log = {
                info = function() end,
                failure = function(tag, action, detail)
                    failure_logs[#failure_logs + 1] = { tag = tag, action = action, detail = detail }
                end,
            },
            rpc = {
                call_timeout = function(_, _, cmd)
                    if cmd == "find" then
                        return error_code.succ, {
                            { _id = "healthy", created = true, approved = { name = "Healthy" } },
                            { _id = "BAD_ID!", created = true },
                            "not-a-table",
                        }
                    end
                    return error_code.succ, 1
                end,
            },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
        })
        finally(function() iso_scope:restore() end)
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))

        local AppCatalog = require("app_center.app_catalog")
        local c = require("app_center"):new()
        c.codec:init("app-center")
        c.apps["app-center"] = { enabled = true, version = "1.12.2" }

        -- 1. AppCatalog.open 跳过坏文档不阻断启动
        AppCatalog.open(c)
        assert.is_truthy(c.documents.healthy)
        assert.is_nil(c.documents["BAD_ID!"])
        assert.are.equal(2, #failure_logs)

        -- 2. _catalog_page 单条损坏文档在序列化时被 pcall 局部隔离，不连坐健康应用
        failure_logs = {}
        c.documents.broken = {
            _id = "broken",
            created = true,
            approved = { name = 12345 }, -- 非字符串导致 protobuf 编码失败
        }
        local page = c:handle_request({ administrator = true }, "AppCenterListReq", {})
        assert.are.equal(error_code.succ, page.ret)
        local seen = {}
        for _, item in ipairs(page.catalog) do seen[item.app_id] = true end
        assert.is_true(seen["app-center"])
        assert.is_true(seen.healthy)
        assert.is_nil(seen.broken)
        assert.are.equal(1, #failure_logs)

        -- 3. _reconcile_all 跳过已彻底下架且无残留资源的应用
        forked = {}
        c.documents.broken = nil
        c.documents.gone = { _id = "gone", removed = true }
        c:_reconcile_all()
        assert.are.equal(1, #forked) -- 仅对 healthy 派发，不对已彻底下架的 gone 派发

        -- 4. register 拒绝非法 slot（绝不静默回落 prod）
        c.documents.healthy.desired = true
        c.apps.healthy = { app_id = "healthy", key = "secret-k", host = "127.0.0.1" }
        assert.is_false(c:register({}, "healthy", "secret-k", 18090, "g1", "staging"))
    end)

    it("AI 审查跨节点白名单、抽码防落盘、同摘要同名继承、exception_note 透传、非丢损计数与转正剥离", function()
        -- 1. 核对 etc/cfg/common.lua 的 cluster.exposed 与 Center.commands 均放行新增跨节点 RPC
        local common_cfg_chunk = assert(loadfile("etc/cfg/common.lua"))
        local cfg_scope = Scope.new({
            skynet = {},
            ["platform.config"] = {
                defaults = function() return {} end,
                mongo_database = function() return {} end,
            },
        })
        local common_defaults = common_cfg_chunk()
        cfg_scope:restore()
        local exposed_cmds = common_defaults.cluster.exposed[".app_center"].commands
        assert.is_true(exposed_cmds.platform_run_ai_review)
        assert.is_nil(exposed_cmds.platform_prepare_ai_review)
        assert.is_nil(exposed_cmds.platform_save_ai_review)

        local agent_key = string.rep("9", 64)
        local img_a = "registry.local/calc@sha256:" .. string.rep("1", 64)
        local img_b = "registry.local/calc@sha256:" .. string.rep("2", 64)
        local sha_a = string.rep("a", 40)

        local test_cfg = {
            cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082" } },
            app_center = {
                client_package_root = "/unused",
                gitea = { url = "http://gitea.local:3000", org = "skynet-apps", registry_host = "gitea.local:3000", insecure = true },
                platform_apps = { { app_id = "agent" }, { app_id = "other-platform" } },
            },
        }
        local seq = 0
        local test_scope = Scope.new({
            skynet = { now = function() return 100 end, fork = function(fn) fn() end },
            ["skynet.crypt"] = {
                randomkey = function()
                    seq = seq + 1
                    return string.format("k%07d", seq)
                end,
                hexencode = function(s)
                    local out = {}
                    for i = 1, #s do out[i] = string.format("%02x", s:byte(i)) end
                    return table.concat(out)
                end,
            },
            ["skynet.cluster"] = { proxy = function() return 77 end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["platform.nodes"] = {},
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
            },
            ["etc.cfg"] = test_cfg,
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, target, cmd, ...)
                    if target == ".database" then return error_code.succ, 1 end
                    if target == 77 and cmd == "check_app_admin" then
                        local _, uid = ...
                        return error_code.succ, {
                            ok = true,
                            user_id = uid,
                            username = uid == "u-dev" and "dev" or "other",
                            is_app_admin = uid == "u-dev",
                            is_center_admin = false,
                        }
                    end
                    return error_code.succ, true
                end,
                call_no_timeout = function(_, target, cmd, name)
                    if target == ".database" and cmd == "provision" then
                        return error_code.succ, { name = "db_" .. tostring(name), username = "u", password = "p" }
                    end
                    return error_code.succ, true
                end,
            },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
        })
        finally(function() test_scope:restore() end)

        local AppCatalog = require("app_center.app_catalog")
        local CenterMod = require("app_center")
        assert.is_true(CenterMod.commands.platform_run_ai_review)
        assert.is_nil(CenterMod.commands.platform_prepare_ai_review)
        assert.is_nil(CenterMod.commands.platform_save_ai_review)
        local c = CenterMod:new()
        c.codec:init("app-center")
        c.key, c.epoch, c.gateway = "gw-key", "ep", 77
        c.apps["app-center"] = { enabled = true, version = "1.11.0" }
        c.documents.agent = { _id = "agent", registration_key = agent_key }
        c.documents["other-platform"] = { _id = "other-platform", registration_key = agent_key }
        c.documents.calc = {
            _id = "calc",
            created = true,
            name = "计算器",
            description = "服务端计算器",
            git_repo = {
                org = "skynet-apps",
                repo = "calc",
                clone_url = "http://gitea.local:3000/skynet-apps/calc.git",
                bot_username = "bot-1-calc",
                bot_token = "calc-git-tok",
            },
            test_slot = {
                build_id = "b1",
                commit_sha = sha_a,
                name = "计算器",
                image = "registry.local/calc:t1",
                image_id = img_a,
                deploy = { schema = "calc/schema.proto", memory_mib = 256, egress = false },
            },
            test_database = { name = "app_test_calc", username = "u", password = "p" },
            test_registration_key = string.rep("8", 64),
        }

        -- 非 agent 调用方与非应用管理员均被拒
        local bad_caller = c:platform_run_ai_review({}, "other-platform", agent_key,
            { app_id = "calc", user_id = "u-dev" })
        assert.is_false(bad_caller.ok)
        local bad_user = c:platform_run_ai_review({}, "agent", agent_key, { app_id = "calc", user_id = "u-other" })
        assert.is_false(bad_user.ok)

        -- 内部快照返回轻量 Gitea 仓任务单（commit_sha + repo_url + bot token + app_meta）
        local prep = assert(c:_prepare_ai_review_snapshot("calc"))
        assert.is_false(prep.cached)
        assert.are.equal(img_a, prep.image_id)
        assert.are.equal(sha_a, prep.commit_sha)
        assert.are.equal("http://gitea.local:3000/skynet-apps/calc.git", prep.repo_url)
        assert.are.equal("bot-1-calc", prep.git_username)
        assert.are.equal("calc-git-tok", prep.git_token)
        assert.are.equal("计算器", prep.reviewed_name)
        assert.are.equal("服务端计算器", prep.app_meta.description)

        -- 缺少 commit_sha 或报告内部 commit_sha/image_id 冲突时一律拒存，绝不替调用方补写
        assert.error_matches(function()
            AppCatalog.save_ai_review(c, "calc", {
                image_id = img_a,
                reviewed_name = "计算器",
                ai_review = { status = "completed", verdict = "pass", summary = "缺 SHA" },
            })
        end, "提交版本")

        assert.error_matches(function()
            AppCatalog.save_ai_review(c, "calc", {
                image_id = img_a,
                commit_sha = sha_a,
                reviewed_name = "计算器",
                ai_review = {
                    status = "completed",
                    verdict = "pass",
                    summary = "冲突 SHA",
                    commit_sha = string.rep("f", 40),
                },
            })
        end, "commit_sha")

        assert.error_matches(function()
            AppCatalog.save_ai_review(c, "calc", {
                image_id = img_a,
                commit_sha = sha_a,
                reviewed_name = "计算器",
                ai_review = { status = "completed", verdict = "pass", summary = "冲突镜像", image_id = img_b },
            })
        end, "image_id")

        -- reviewed_name 不匹配时拒绝落盘
        assert.error_matches(function()
            AppCatalog.save_ai_review(c, "calc", {
                image_id = img_a,
                commit_sha = sha_a,
                reviewed_name = "伪装名称",
                ai_review = { status = "completed", verdict = "pass", summary = "通过" },
            })
        end, "名称已变更")

        -- 先落盘 failed，允许被后续 completed(block) 覆盖
        local fail_report, fail_saved = AppCatalog.save_ai_review(c, "calc", {
            image_id = img_a,
            commit_sha = sha_a,
            reviewed_name = "计算器",
            ai_review = { status = "failed", error = "模型超时", reviewer_model = "m1" },
        })
        assert.is_true(fail_saved)
        assert.are.equal("failed", fail_report.status)

        local block_report = {
            status = "completed",
            verdict = "block",
            summary = "发现未隔离用户数据",
            reviewer_model = "m1",
            findings = {
                {
                    rule_id = "R1",
                    severity = "block",
                    file = "src/service/calc/init.lua",
                    line = 2,
                    title = "缺少 user_id 过滤",
                    detail = "查询未绑定 identity.user_id",
                    suggestion = "在 filter 中加入 user_id = identity.user_id",
                },
            },
        }
        local saved_block, block_saved = AppCatalog.save_ai_review(c, "calc", {
            image_id = img_a,
            commit_sha = sha_a,
            reviewed_name = "计算器",
            ai_review = block_report,
        })
        assert.is_true(block_saved)
        assert.are.equal("block", saved_block.verdict)
        assert.are.equal(1, c.documents.calc.block_image_count)

        -- 并发冲突：同一三元组已有 completed，再次 save 尝试覆盖为 pass 不会覆盖且直返库中 block 报告；platform_run_ai_review 直接命中缓存
        local cached_run = c:platform_run_ai_review({}, "agent", agent_key, { app_id = "calc", user_id = "u-dev" })
        assert.is_true(cached_run.ok)
        assert.is_true(cached_run.cached)
        assert.are.equal("block", cached_run.ai_review.verdict)

        local conflict_report, conflict_saved = AppCatalog.save_ai_review(c, "calc", {
            image_id = img_a,
            commit_sha = sha_a,
            reviewed_name = "计算器",
            ai_review = { status = "completed", verdict = "pass", summary = "企图洗白" },
        })
        assert.is_false(conflict_saved)
        assert.are.equal("block", conflict_report.verdict)
        assert.are.equal(1, c.documents.calc.block_image_count)

        -- 同三元组重部署继承原报告；同摘要改名重部署正常放行但不继承旧报告
        AppCatalog.apply_test_build(c, "calc",
            { build_id = "b2", commit_sha = sha_a, name = "计算器", image = "registry.local/calc:t2", image_id = img_a },
            { image_id = img_a, deploy = { schema = "calc/schema.proto", memory_mib = 256 } })
        assert.is_table(c.documents.calc.test_slot.ai_review)
        assert.are.equal("block", c.documents.calc.test_slot.ai_review.verdict)

        AppCatalog.apply_test_build(c, "calc",
            { build_id = "b3", commit_sha = sha_a, name = "新名字计算器", image = "registry.local/calc:t3", image_id = img_a },
            { image_id = img_a, deploy = { schema = "calc/schema.proto", memory_mib = 256 } })
        assert.is_nil(c.documents.calc.test_slot.ai_review)

        -- 恢复名称并保存 img_a 报告（使 block_image_count 保持 1：这次存 pass）后提交，验证名称一致与 exception_note 透传及幂等
        AppCatalog.apply_test_build(c, "calc",
            { build_id = "b4", commit_sha = sha_a, name = "计算器", image = "registry.local/calc:t4", image_id = img_a },
            { image_id = img_a, deploy = { schema = "calc/schema.proto", memory_mib = 256 } })
        AppCatalog.save_ai_review(c, "calc", {
            image_id = img_a,
            commit_sha = sha_a,
            reviewed_name = "计算器",
            ai_review = { status = "completed", verdict = "pass", summary = "已修复" },
        })

        -- 纯服务端应用提交不同 name 必须被拒；控制字符或超长 exception_note 必须被拒
        local bad_name_sub = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "calc",
            user_id = "u-dev",
            name = "偷换名字",
        })
        assert.is_false(bad_name_sub.ok)

        local bad_note_sub = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "calc",
            user_id = "u-dev",
            exception_note = "非法换行\n说明",
        })
        assert.is_false(bad_note_sub.ok)

        -- 合法提交透传 exception_note 并经目录协议返回；同 note 幂等，改 note 报错
        local sub1 = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "calc",
            user_id = "u-dev",
            exception_note = "合理例外：只读公开词典",
        })
        assert.is_true(sub1.ok)
        local sub_same = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "calc",
            user_id = "u-dev",
            exception_note = "合理例外：只读公开词典",
        })
        assert.is_true(sub_same.ok)
        assert.are.equal(sub1.request_id, sub_same.request_id)

        local sub_diff = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "calc",
            user_id = "u-dev",
            exception_note = "换了说明",
        })
        assert.is_false(sub_diff.ok)

        local list_page = c:handle_request({ administrator = true }, "AppCenterListReq", {})
        local calc_svc
        for _, svc in ipairs(list_page.services) do
            if svc.app_id == "calc" then calc_svc = svc end
        end
        assert.is_truthy(calc_svc and calc_svc.pending)
        assert.are.equal("合理例外：只读公开词典", calc_svc.pending.exception_note)
        assert.are.equal(1, calc_svc.pending.block_count)
        assert.are.equal("pass", calc_svc.pending.ai_review.verdict)

        -- 非丢损计数：A（block_count=1）待审期间测试槽构建 B 并再获 block（总计 2），批准 A 后应剩 1（保留 B），且 approved 剥离报告和说明
        local sha_b = string.rep("b", 40)
        AppCatalog.apply_test_build(c, "calc",
            { build_id = "b5", commit_sha = sha_b, name = "计算器", image = "registry.local/calc:t5", image_id = img_b },
            { image_id = img_b, deploy = { schema = "calc/schema.proto", memory_mib = 256 } })
        local _, saved_b = AppCatalog.save_ai_review(c, "calc", {
            image_id = img_b,
            commit_sha = sha_b,
            reviewed_name = "计算器",
            ai_review = block_report,
        })
        assert.is_true(saved_b)
        assert.are.equal(2, c.documents.calc.block_image_count)

        AppCatalog.review(c, "calc", { request_id = sub1.request_id, approve = true }, "admin")
        assert.are.equal(1, c.documents.calc.block_image_count)
        assert.is_nil(c.documents.calc.approved.ai_review)
        assert.is_nil(c.documents.calc.approved.exception_note)
        assert.is_nil(c.documents.calc.approved.block_count)

        -- 下架后彻底清零 block_image_count
        AppCatalog.remove(c, "calc", c.documents.calc.lifecycle_id)
        assert.is_nil(c.documents.calc.block_image_count)
    end)

    it("提交必检门禁、批准缺报告/摘要错配拦截与 block/failed 二次强确认审计留痕", function()
        local agent_key = string.rep("7", 64)
        local img_1 = "registry.local/gate@sha256:" .. string.rep("3", 64)
        local img_2 = "registry.local/gate@sha256:" .. string.rep("4", 64)
        local warn_logs = {}
        local seq = 0
        local test_cfg = {
            cluster = { auth = "allowlist", peers = { gateway = "127.0.0.1:18082" } },
            app_center = {
                client_package_root = "/unused",
                platform_apps = { { app_id = "agent" } },
            },
        }
        local fail_db_write = false
        local gate_scope = Scope.new({
            skynet = { now = function() return 100 end, fork = function(fn) fn() end },
            ["skynet.crypt"] = {
                randomkey = function()
                    seq = seq + 1
                    return string.format("g%07d", seq)
                end,
                hexencode = function(s)
                    local out = {}
                    for i = 1, #s do out[i] = string.format("%02x", s:byte(i)) end
                    return table.concat(out)
                end,
            },
            ["skynet.cluster"] = { proxy = function() return 88 end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["platform.nodes"] = {},
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
            },
            ["etc.cfg"] = test_cfg,
            log = {
                info = function() end,
                warn = function(tag, method, fmt, ...)
                    warn_logs[#warn_logs + 1] = {
                        tag = tag,
                        method = method,
                        msg = string.format(fmt, ...),
                    }
                end,
                failure = function() end,
            },
            rpc = {
                call_timeout = function(_, target, cmd, ...)
                    if target == ".database" then
                        if fail_db_write and (cmd == "replace_one" or cmd == "insert") then
                            return error_code.timeout, 0
                        end
                        return error_code.succ, 1
                    end
                    if target == 88 and cmd == "check_app_admin" then
                        local _, uid = ...
                        return error_code.succ, {
                            ok = true,
                            user_id = uid,
                            username = "dev",
                            is_app_admin = true,
                            is_center_admin = false,
                        }
                    end
                    return error_code.succ, true
                end,
                call_no_timeout = function(_, target, cmd, name)
                    if target == ".database" and cmd == "provision" then
                        return error_code.succ, { name = "db_" .. tostring(name), username = "u", password = "p" }
                    end
                    return error_code.succ, true
                end,
            },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
        })
        finally(function() gate_scope:restore() end)

        local AppCatalog = require("app_center.app_catalog")
        local c = require("app_center"):new()
        c.codec:init("app-center")
        c.key, c.epoch, c.gateway = "gw-key", "ep", 88
        c.documents.agent = { _id = "agent", registration_key = agent_key }
        local gate_sha_1 = string.rep("d", 40)
        c.documents.gate = {
            _id = "gate",
            created = true,
            name = "门禁测试",
            test_slot = {
                build_id = "b1",
                commit_sha = gate_sha_1,
                name = "门禁测试",
                image = "registry.local/gate:t1",
                image_id = img_1,
                deploy = { schema = "gate/schema.proto", memory_mib = 256 },
            },
            test_database = { name = "app_test_gate", username = "u", password = "p" },
            test_registration_key = string.rep("6", 64),
        }

        -- 1. 未审查直接 submit_release 被拒
        local unreviewed = c:platform_submit_release({}, "agent", agent_key, { app_id = "gate", user_id = "u-dev" })
        assert.is_false(unreviewed.ok)
        assert.matches("AI 辅助审查", unreviewed.error)

        -- 2. 历史遗留缺报告或镜像不匹配的待审单：禁止批准，但允许驳回
        c.documents.gate.pending = {
            request_id = "legacy-no-review",
            name = "门禁测试",
            image = "registry.local/gate:t1",
            image_id = img_1,
            deploy = { schema = "gate/schema.proto", memory_mib = 256 },
        }
        assert.error_matches(function()
            AppCatalog.review(c, "gate", { request_id = "legacy-no-review", approve = true, force_approve = true },
                "admin")
        end, "缺少与当前镜像匹配的 AI 辅助审查报告")
        AppCatalog.review(c, "gate", { request_id = "legacy-no-review", approve = false }, "admin")
        assert.is_nil(c.documents.gate.pending)

        -- 3. block 报告允许提交（含对齐归档上限的长源码路径）；批准未传 force_approve 被拒，传 force_approve=true 通过并记 override_risk 与 WARN 审计日志
        local long_file_path = "src/service/gate/" .. string.rep("deep/", 52) .. "init.lua"
        assert.is_true(#long_file_path > 256 and #long_file_path <= 1024)
        local _, saved_gate_block = AppCatalog.save_ai_review(c, "gate", {
            image_id = img_1,
            commit_sha = gate_sha_1,
            reviewed_name = "门禁测试",
            ai_review = {
                status = "completed",
                verdict = "block",
                summary = "发现高风险",
                findings = {
                    {
                        rule_id = "R7",
                        severity = "block",
                        file = long_file_path,
                        line = 5,
                        title = "动态加载代码",
                        detail = "调用 load()",
                        suggestion = "移除动态加载",
                    },
                },
            },
        })
        assert.is_true(saved_gate_block)
        local block_sub = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "gate",
            user_id = "u-dev",
            exception_note = "已核实安全例外",
        })
        assert.is_true(block_sub.ok)

        assert.error_matches(function()
            AppCatalog.review(c, "gate", { request_id = block_sub.request_id, approve = true }, "admin")
        end, "二次强确认")
        AppCatalog.review(c, "gate", {
            request_id = block_sub.request_id,
            approve = true,
            force_approve = true,
        }, "admin")
        assert.is_true(c.documents.gate.last.override_risk)
        assert.are.equal(1, #warn_logs)
        assert.are.equal("override_risk", warn_logs[1].method)
        assert.matches("ai_verdict=block", warn_logs[1].msg, 1, true)

        -- 3.1 含客户端包但缺少正式上架展示资料时，submit_release 与 review 批准均须强门禁拦截，且驳回仍允许
        c.documents.gate.test_slot.client = {
            version = "0.1.0",
            description = "短",
            digest = string.rep("f", 64),
        }
        local incomplete_sub = c:platform_submit_release({}, "agent", agent_key, {
            app_id = "gate",
            user_id = "u-dev",
        })
        assert.is_false(incomplete_sub.ok)
        assert.matches("正式上架资料不完整", incomplete_sub.error)
        assert.matches("应用图标", incomplete_sub.error)
        assert.matches("应用展示图", incomplete_sub.error)

        c.documents.gate.pending = {
            request_id = "incomplete-pending",
            name = "门禁测试",
            image = "registry.local/gate:t1",
            image_id = img_1,
            client = { version = "0.1.0", description = "仅有一句话简介", digest = string.rep("f", 64) },
            deploy = { schema = "gate/schema.proto", memory_mib = 256 },
            ai_review = { status = "completed", verdict = "pass", image_id = img_1 },
        }
        assert.error_matches(function()
            AppCatalog.review(c, "gate", { request_id = "incomplete-pending", approve = true }, "admin")
        end, "正式上架资料不完整")
        -- 驳回不完整的待审单允许通过
        AppCatalog.review(c, "gate", { request_id = "incomplete-pending", approve = false }, "admin")
        assert.is_nil(c.documents.gate.pending)
        c.documents.gate.test_slot.client = nil

        -- 4. 换新镜像后未审直接提交被拒；failed 报告允许提交，批准同样要求 force_approve=true
        AppCatalog.apply_test_build(c, "gate",
            {
                build_id = "b2",
                commit_sha = string.rep("c", 40),
                name = "门禁测试",
                image = "registry.local/gate:t2",
                image_id =
                    img_2
            },
            { image_id = img_2, deploy = { schema = "gate/schema.proto", memory_mib = 256 } })
        assert.is_false(c:platform_submit_release({}, "agent", agent_key, { app_id = "gate", user_id = "u-dev" }).ok)

        local _, saved_gate_fail = AppCatalog.save_ai_review(c, "gate", {
            image_id = img_2,
            commit_sha = string.rep("c", 40),
            reviewed_name = "门禁测试",
            ai_review = { status = "failed", error = "模型超时" },
        })
        assert.is_true(saved_gate_fail)
        local fail_sub = c:platform_submit_release({}, "agent", agent_key, { app_id = "gate", user_id = "u-dev" })
        assert.is_true(fail_sub.ok)

        -- 4.1 镜像已提交待审期间冻结审查结果：run 与 save 均拒绝，不污染 block_image_count；驳回后恢复允许重审
        local block_before_freeze = c.documents.gate.block_image_count or 0
        local frozen_run = c:platform_run_ai_review({}, "agent", agent_key, {
            app_id = "gate",
            user_id = "u-dev",
        })
        assert.is_false(frozen_run.ok)
        assert.matches("审查结果随申请冻结", frozen_run.error)
        assert.error_matches(function()
            AppCatalog.save_ai_review(c, "gate", {
                image_id = img_2,
                commit_sha = string.rep("c", 40),
                reviewed_name = "门禁测试",
                ai_review = {
                    status = "completed",
                    verdict = "block",
                    summary = "待审期间重跑发现高风险",
                    findings = {
                        {
                            rule_id = "R1",
                            severity = "block",
                            file = "src/service/gate/init.lua",
                            line = 8,
                            title = "越权访问",
                            detail = "缺少 user_id 过滤",
                            suggestion = "绑定 identity.user_id",
                        },
                    },
                },
            })
        end, "审查结果随申请冻结")
        assert.are.equal(block_before_freeze, c.documents.gate.block_image_count or 0)
        assert.are.equal("failed", c.documents.gate.test_slot.ai_review.status)

        -- 管理员驳回后，同一镜像解除冻结，允许携带 256 字节模型 ID 重新落盘并再次提交
        AppCatalog.review(c, "gate", { request_id = fail_sub.request_id, approve = false }, "admin")
        assert.is_nil(c.documents.gate.pending)
        local long_model_id = "provider/" .. string.rep("x", 247)
        assert.are.equal(256, #long_model_id)
        local _, saved_long_model = AppCatalog.save_ai_review(c, "gate", {
            image_id = img_2,
            commit_sha = string.rep("c", 40),
            reviewed_name = "门禁测试",
            ai_review = { status = "failed", error = "模型超时", reviewer_model = long_model_id },
        })
        assert.is_true(saved_long_model)
        local fail_sub_2 = c:platform_submit_release({}, "agent", agent_key, { app_id = "gate", user_id = "u-dev" })
        assert.is_true(fail_sub_2.ok)

        assert.error_matches(function()
            AppCatalog.review(c, "gate", { request_id = fail_sub_2.request_id, approve = true }, "admin")
        end, "AI 辅助审查未完成")

        -- 写库失败时绝不提前输出强行批准审计日志；写库成功后才记录一条审计日志
        fail_db_write = true
        assert.error_matches(function()
            AppCatalog.review(c, "gate", {
                request_id = fail_sub_2.request_id,
                approve = true,
                force_approve = true,
            }, "admin")
        end, "数据库写入未确认")
        assert.are.equal(1, #warn_logs)
        fail_db_write = false
        c.uncertain.gate = nil

        AppCatalog.review(c, "gate", {
            request_id = fail_sub_2.request_id,
            approve = true,
            force_approve = true,
        }, "admin")
        assert.is_true(c.documents.gate.last.override_risk)
        assert.are.equal(2, #warn_logs)
        assert.matches("ai_status=failed", warn_logs[2].msg, 1, true)
    end)

    it("内置平台应用下架后同镜像重新登记生成全新 lifecycle_id，且仅剩 git_repo 时 _reconcile 恢复后自动收敛", function()
        local git_removed = {}
        local fail_git_remove = true
        local scope = Scope.new({
            skynet = { now = function() return 100 end, error = function() end },
            ["skynet.cluster"] = { register = function() end },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
                start = function(_, app) app.enabled, app.address = true, 42 end,
                stop = function(_, app) app.enabled, app.address = false, nil end,
                cleanup_packages = function() end,
            },
            ["app_center.client_package_store"] = {
                keep_set = function() return {} end,
                prune_app = function() end,
                prune_all = function() end,
                commit_stage = function() end,
                remove_tree = function() end,
            },
            ["etc.cfg"] = {
                app_center = {
                    client_package_root = "/tmp/pkg",
                    project = "skynet-agent",
                    core_namespace = "skynet-agent-core",
                    platform_apps = { { app_id = "agent", name = "Agent", image = "registry.local/agent:1" } },
                    gitea = { url = "http://gitea.local:3000", org = "skynet-apps", registry_host = "gitea.local:3000" },
                },
                database = { host = "127.0.0.1", port = 27017 },
                cluster = { port = 18081 },
            },
            gitea_client = {
                instance_hash = function() return "11223344" end,
                remove_app_resources = function(_, git_repo)
                    if fail_git_remove then error("gitea temporarily unavailable", 0) end
                    git_removed[#git_removed + 1] = git_repo.repo
                end,
            },
            rpc = {
                call = function() return error_code.succ, true end,
                call_no_timeout = function(_, command, name)
                    if command == "provision" then
                        return error_code.succ,
                            { name = "app_" .. tostring(name), username = "app_" .. tostring(name), password = "p" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, target, command)
                    if target == 999 and command == "revoke_all_app_admins" then
                        return error_code.succ, true
                    end
                    return error_code.succ, 1
                end,
            },
        })
        finally(function() scope:restore() end)

        local AppCatalog = require("app_center.app_catalog")
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local center = require("app_center"):new()
        center.codec:init("app-center")
        center.key, center.gateway = "k", 999
        local spec = { app_id = "agent", name = "Agent", image = "registry.local/agent:1" }
        local pkg = {
            image_id = "registry.local/agent@sha256:" .. string.rep("a", 64),
            deploy = { schema_version = 1, schema = "agent/schema.proto", memory_mib = 512, egress = false, settings = {} },
        }

        assert.is_true(AppCatalog.reconcile_platform_app(center, spec, pkg))
        local first_lifecycle = center.documents.agent.lifecycle_id
        assert.is_string(first_lifecycle)
        assert.are.equal(32, #first_lifecycle)

        -- 正常升级保留原 lifecycle_id 不变
        local pkg2 = {
            image_id = "registry.local/agent@sha256:" .. string.rep("b", 64),
            deploy = pkg.deploy,
        }
        assert.is_true(AppCatalog.reconcile_platform_app(center, spec, pkg2))
        assert.are.equal(first_lifecycle, center.documents.agent.lifecycle_id)

        -- 正常下架 Agent 后用完全相同镜像重新登记 → 生成全新 lifecycle_id，旧确认请求被拒
        local rm_agent = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "agent",
            expected_lifecycle_id = first_lifecycle,
        })
        assert.are.equal(error_code.succ, rm_agent.ret)
        assert.is_true(AppCatalog.reconcile_platform_app(center, spec, pkg))
        local second_lifecycle = center.documents.agent.lifecycle_id
        assert.is_string(second_lifecycle)
        assert.are.not_equal(first_lifecycle, second_lifecycle)

        local stale_rm = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "agent",
            expected_lifecycle_id = first_lifecycle,
        })
        assert.are.equal(error_code.fail, stale_rm.ret)
        assert.matches("生命周期标识不匹配", stale_rm.error.message)

        local fresh_rm = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "agent",
            expected_lifecycle_id = second_lifecycle,
        })
        assert.are.equal(error_code.succ, fresh_rm.ret)

        -- 下架时数据库/容器/权限已全清，仅剩 git_repo 且 Gitea 临时故障 → 恢复后 _reconcile 自动完成剩余清理
        center.documents.notes = {
            _id = "notes",
            removed = true,
            git_repo = { org = "skynet-apps", repo = "notes", repo_id = 7, bot_username = "bot-11223344-x", bot_user_id = 8 },
        }
        assert.is_true(AppCatalog.has_pending_removal(center.documents.notes))
        local failed_rec = center:_reconcile("notes")
        assert.are.equal(error_code.fail, failed_rec.ret)
        assert.is_table(center.documents.notes.git_repo)

        fail_git_remove = false
        center:_reconcile("notes")
        assert.is_nil(center.documents.notes.git_repo)
        assert.is_false(AppCatalog.has_pending_removal(center.documents.notes))
        assert.same({ "notes" }, git_removed)
    end)

    it("精准镜像回收全场景、跨操作互斥（building_apps）、quota 刚获批重构建提示与 uncertain 禁删保护", function()
        local deleted_oci = {}
        local fail_db_write = false
        local agent_key = string.rep("8", 64)
        local img1 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("1", 64)
        local img2 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("2", 64)
        local img3 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("3", 64)
        local sha1 = string.rep("a", 40)
        local sha2 = string.rep("b", 40)
        local builder_res = nil
        local pkg_image_id = img1

        local scope = Scope.new({
            skynet = { now = function() return 100 end, error = function() end },
            ["skynet.cluster"] = { register = function() end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
                package = function()
                    return {
                        image_id = pkg_image_id,
                        deploy = { schema = "notes/schema.proto", memory_mib = 256, egress = false },
                    }
                end,
                start = function(_, app) app.enabled, app.address = true, 42 end,
                stop = function(_, app) app.enabled, app.address = false, nil end,
                cleanup_packages = function() end,
            },
            ["app_center.client_package_store"] = {
                keep_set = function() return {} end,
                prune_app = function() end,
                prune_all = function() end,
                commit_stage = function() end,
                remove_tree = function() end,
            },
            ["etc.cfg"] = {
                app_center = {
                    client_package_root = "/tmp/pkg",
                    project = "skynet-agent",
                    core_namespace = "skynet-agent-core",
                    web_entry_port = 18788,
                    platform_apps = { { app_id = "agent", name = "Agent", image = "registry.local/agent:1" } },
                    gitea = { url = "http://gitea.local:3000", org = "skynet-apps", registry_host = "gitea.local:3000", insecure = true },
                },
                database = { host = "127.0.0.1", port = 27017 },
                cluster = { port = 18081 },
            },
            gitea_client = {
                instance_hash = function() return "11223344" end,
                repo_clone_url = require("gitea_client").repo_clone_url,
                delete_oci_package_version = function(_, pkg_name, ver)
                    deleted_oci[#deleted_oci + 1] = pkg_name .. ":" .. ver
                    return true
                end,
            },
            rpc = {
                call = function() return error_code.succ, true end,
                call_no_timeout = function(_, cmd, name)
                    if cmd == "provision" then
                        return error_code.succ, { name = "app_" .. tostring(name), username = "u", password = "p" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, target, cmd)
                    if target == ".database" then
                        if fail_db_write and (cmd == "replace_one" or cmd == "insert") then
                            return error_code.timeout, 0
                        end
                        return error_code.succ, 1
                    end
                    if target == 999 and cmd == "check_app_admin" then
                        return error_code.succ, { ok = true, user_id = "u-dev", username = "dev", is_app_admin = true }
                    end
                    if target == 999 and cmd == "issue_test_ticket" then
                        return error_code.succ, { ok = true, ticket = string.rep("t", 64) }
                    end
                    if target == 888 and cmd == "build_from_git" then
                        return error_code.succ, builder_res
                    end
                    return error_code.succ, true
                end,
            },
        })
        finally(function() scope:restore() end)

        local AppCatalog = require("app_center.app_catalog")
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local center = require("app_center"):new()
        center.codec:init("app-center")
        center.key, center.gateway, center.app_builder = "k", 999, 888
        center.gitea_platform = {
            pull_bot = { username = "bot-pull-1", token = "pull-tok" },
            push_bot = { username = "bot-push-1", token = "push-tok" },
        }
        center.documents.agent = { _id = "agent", created = true, registration_key = agent_key }
        center.documents.notes = {
            _id = "notes",
            created = true,
            lifecycle_id = string.rep("4", 32),
            name = "Notes",
            git_repo = {
                org = "skynet-apps",
                repo = "notes",
                clone_url = "http://gitea.local:3000/skynet-apps/notes.git",
                bot_username = "bot-1-notes",
                bot_token = "gtok",
            },
        }

        -- 1. 构建期间拒绝清槽与下架返回繁忙
        center.building_apps.notes = true
        local busy_rm_test = center:handle_request({ administrator = true }, "AppCenterRemoveTestReq",
            { app_id = "notes" })
        assert.are.equal(error_code.fail, busy_rm_test.ret)
        assert.is_true(busy_rm_test.error.retryable)
        local busy_rm = center:handle_request({ administrator = true }, "AppCenterRemoveReq", {
            app_id = "notes",
            expected_lifecycle_id = string.rep("4", 32),
        })
        assert.are.equal(error_code.fail, busy_rm.ret)
        assert.is_true(busy_rm.error.retryable)
        center.building_apps.notes = nil

        -- 2. Builder 返回 quota_exceeded 但此时最新额度已获批 → 直接提示重构建，不生成冗余审批单
        center.documents.notes.test_quota = { max_memory_mib = 1024, allow_egress = true, allow_volume = false }
        builder_res = {
            ok = true,
            status = "quota_exceeded",
            app_id = "notes",
            build_id = "bq",
            commit_sha = sha1,
            deploy = { schema = "notes/schema.proto", memory_mib = 1024, egress = true },
        }
        local quota_approved_hint = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = sha1,
            user_id = "u-dev",
        })
        assert.is_false(quota_approved_hint.ok)
        assert.is_true(quota_approved_hint.retryable)
        assert.is_nil(center.documents.notes.pending_test_quota)

        -- 3. 写库超时置 center.uncertain 期间严禁删除新镜像
        pkg_image_id = img1
        builder_res = {
            ok = true,
            status = "built",
            app_id = "notes",
            build_id = "b1",
            commit_sha = sha1,
            image = "gitea.local:3000/skynet-apps/notes:build-b1",
            image_id = img1,
            version = "0.1.0",
            name = "Notes",
        }
        fail_db_write = true
        local timeout_res = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = sha1,
            user_id = "u-dev",
        })
        assert.is_false(timeout_res.ok)
        assert.is_true(center.uncertain.notes)
        assert.same({}, deleted_oci)
        fail_db_write = false
        center.uncertain.notes = nil

        -- 4. 正常部署 img1 -> 提交待审 pending=img1 -> 换槽到 img2（img1 仍被 pending 引用，不删！）
        local b1_ok = center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = sha1,
            user_id = "u-dev",
        })
        assert.is_true(b1_ok.ok)
        AppCatalog.save_ai_review(center, "notes", {
            image_id = img1,
            commit_sha = sha1,
            reviewed_name = "Notes",
            ai_review = { status = "completed", verdict = "pass", summary = "ok" },
        })
        local sub1 = center:platform_submit_release({}, "agent", agent_key, { app_id = "notes", user_id = "u-dev" })
        assert.is_true(sub1.ok)

        pkg_image_id = img2
        builder_res = {
            ok = true,
            status = "built",
            app_id = "notes",
            build_id = "b2",
            commit_sha = sha2,
            image = "gitea.local:3000/skynet-apps/notes:build-b2",
            image_id = img2,
            version = "0.2.0",
            name = "Notes",
        }
        assert.is_true(center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = sha2,
            user_id = "u-dev",
        }).ok)
        assert.same({}, deleted_oci) -- img1 仍被 pending 引用，绝不误删

        -- 5. 驳回待审 img1 → img1 失去全部引用，在驳回时机精准清理！
        local rej = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewReq", {
            app_id = "notes",
            request_id = sub1.request_id,
            approve = false,
        })
        assert.are.equal(error_code.succ, rej.ret)
        assert.same({ "notes:build-b1" }, deleted_oci)

        -- 6. 批准 img2 为正式版，随后手清测试槽 → 因正式版与测试槽共享 img2 摘要，清槽绝不误删 img2！
        AppCatalog.save_ai_review(center, "notes", {
            image_id = img2,
            commit_sha = sha2,
            reviewed_name = "Notes",
            ai_review = { status = "completed", verdict = "pass", summary = "ok2" },
        })
        local sub2 = center:platform_submit_release({}, "agent", agent_key, { app_id = "notes", user_id = "u-dev" })
        assert.is_true(sub2.ok)
        assert.are.equal(error_code.succ, center:handle_request({ administrator = true, username = "admin" },
            "AppCenterReviewReq", { app_id = "notes", request_id = sub2.request_id, approve = true }).ret)
        assert.are.equal(sha2, center.documents.notes.approved.commit_sha)
        assert.are.equal("pass", center.documents.notes.approved.ai_review_verdict)
        assert.is_nil(center.documents.notes.approved.ai_review_override_risk)

        assert.are.equal(error_code.succ, center:handle_request({ administrator = true },
            "AppCenterRemoveTestReq", { app_id = "notes" }).ret)
        assert.same({ "notes:build-b1" }, deleted_oci) -- img2 仍被 approved 引用，完好无损！

        -- 7. 部署 img3、审查、提交并批准新正式版 img3 → 旧正式版 img2 失去全部引用，批准时精准回收！
        pkg_image_id = img3
        builder_res = {
            ok = true,
            status = "built",
            app_id = "notes",
            build_id = "b3",
            commit_sha = sha1,
            image = "gitea.local:3000/skynet-apps/notes:build-b3",
            image_id = img3,
            version = "0.3.0",
            name = "Notes",
        }
        assert.is_true(center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "notes",
            commit_sha = sha1,
            user_id = "u-dev",
        }).ok)
        AppCatalog.save_ai_review(center, "notes", {
            image_id = img3,
            commit_sha = sha1,
            reviewed_name = "Notes",
            ai_review = { status = "completed", verdict = "pass", summary = "ok3" },
        })
        local sub3 = center:platform_submit_release({}, "agent", agent_key, { app_id = "notes", user_id = "u-dev" })
        assert.are.equal(error_code.succ, center:handle_request({ administrator = true, username = "admin" },
            "AppCenterReviewReq", { app_id = "notes", request_id = sub3.request_id, approve = true }).ret)
        assert.same({ "notes:build-b1", "notes:build-b2" }, deleted_oci)
    end)

    it("阶段4：安全增量基准门禁、审查途中正式版变更拒存、无广播自助预检、权限隔离与重启不卡死", function()
        local forked = {}
        local sync_calls = 0
        local docs = {}
        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function(fn) forked[#forked + 1] = fn end,
                error = function() end,
            },
            ["skynet.cluster"] = { register = function() end },
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
                start = function() end,
                stop = function() end,
                cleanup_packages = function() end,
            },
            ["app_center.client_package_store"] = {
                keep_set = function() return {} end,
                prune_app = function() end,
                prune_all = function() end,
                commit_stage = function() end,
                remove_tree = function() end,
            },
            ["etc.cfg"] = {
                app_center = {
                    client_package_root = "/tmp/pkg",
                    project = "skynet-agent",
                    core_namespace = "skynet-agent-core",
                    platform_apps = { { app_id = "agent" } },
                    gitea = {
                        url = "http://gitea.local:3000",
                        org = "skynet-apps",
                        registry_host = "gitea.local:3000",
                        insecure = true,
                    },
                },
                database = { host = "127.0.0.1", port = 27017 },
                cluster = { port = 18081 },
            },
            rpc = {
                call = function() return error_code.succ, true end,
                call_no_timeout = function(_, command, name)
                    if command == "provision" then
                        return error_code.succ, { name = "app_" .. tostring(name), username = "u", password = "p" }
                    end
                    return error_code.succ, true
                end,
                call_timeout = function(_, target, command, coll, filter, payload)
                    if target == ".database" then
                        if command == "find_one" and coll == "app_center" then
                            return error_code.succ, docs[filter._id] and table.deep_copy(docs[filter._id]) or nil
                        elseif command == "replace_one" and coll == "app_center" then
                            docs[filter._id] = table.deep_copy(payload)
                            return error_code.succ, 1
                        elseif command == "insert" and coll == "app_center" then
                            docs[payload._id] = table.deep_copy(payload)
                            return error_code.succ, 1
                        end
                    end
                    return error_code.succ, { ok = true, is_app_admin = true, user_id = "u-dev", username = "dev" }
                end,
            },
        })
        finally(function() scope:restore() end)

        local AppCatalog = require("app_center.app_catalog")
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local Center = require("app_center")
        local center = Center:new()
        center.codec:init("app-center")
        center.key, center.gateway = "k", 999
        local agent_key = string.rep("7", 64)
        center.documents.agent = { _id = "agent", registration_key = agent_key, approved = { image_id = "r/agent@sha256:" .. string.rep("0", 64) } }
        center.apps.agent = { app_id = "agent", enabled = true, endpoint = "127.0.0.1:18090", key = agent_key }
        center._sync = function() sync_calls = sync_calls + 1 end

        local sha_v1 = string.rep("1", 40)
        local sha_v2 = string.rep("2", 40)
        local sha_v3 = string.rep("3", 40)
        local img_v2 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("b", 64)
        docs.notes = {
            _id = "notes",
            name = "Notes",
            created = true,
            lifecycle_id = string.rep("f", 32),
            git_repo = {
                org = "skynet-apps",
                repo = "notes",
                clone_url = "http://gitea.local:3000/skynet-apps/notes.git",
                bot_username = "bot-11-notes",
                bot_token = "tok-notes",
            },
            -- 上一正式版为强制批准（override_risk=true）→ 严禁作为增量基准！
            approved = {
                name = "Notes",
                commit_sha = sha_v1,
                image_id = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("a", 64),
                ai_review_verdict = "block",
                ai_review_override_risk = true,
            },
            test_slot = {
                name = "Notes",
                commit_sha = sha_v2,
                image = "gitea.local:3000/skynet-apps/notes:build-2",
                image_id = img_v2,
                version = "1.0.1",
            },
        }
        center.documents.notes = table.deep_copy(docs.notes)

        -- 1. 上一正式版为 override_risk=true → 不传 base_commit_sha
        local prep_forced = assert(center:_prepare_ai_review_snapshot("notes"))
        assert.is_nil(prep_forced.base_commit_sha)

        -- 2. 上一正式版为正常 pass（无 override_risk）→ 传入 base_commit_sha=sha_v1
        docs.notes.approved.ai_review_verdict = "pass"
        docs.notes.approved.ai_review_override_risk = nil
        center.documents.notes = table.deep_copy(docs.notes)
        local prep_inc = assert(center:_prepare_ai_review_snapshot("notes"))
        assert.are.equal(sha_v1, prep_inc.base_commit_sha)

        -- 3. 审查进行中正式版升级到 sha_v3 → 写回原增量报告（base_commit_sha=sha_v1）必须被拒！
        docs.notes.approved.commit_sha = sha_v3
        center.documents.notes = table.deep_copy(docs.notes)
        assert.error_matches(function()
            AppCatalog.save_ai_review(center, "notes", {
                image_id = img_v2,
                commit_sha = sha_v2,
                reviewed_name = "Notes",
                ai_review = {
                    status = "completed",
                    verdict = "pass",
                    summary = "过期增量报告",
                    review_mode = "incremental",
                    base_commit_sha = sha_v1,
                    diff_summary = "增量对比",
                },
            })
        end, "增量基准已失效")

        -- 恢复 approved.commit_sha=sha_v1，验证用户自助预检 AppCenterRunAiReviewReq
        docs.notes.approved.commit_sha = sha_v1
        center.documents.notes = table.deep_copy(docs.notes)

        -- 4. 普通用户无权发起审查，且服务列表严禁泄露测试槽审查状态与报告
        local user_denied = center:handle_request({ user_id = "u-plain", administrator = false, app_admin_ids = {} },
            "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal(error_code.fail, user_denied.ret)
        assert.matches("权限", user_denied.error.message)

        -- 5. 应用管理员触发自助预检 → 立即返回 reviewing、仅存内存态、不触发任何广播(_sync)
        local reviewer_calls = 0
        local fail_reviewer = true
        center._call_ai_reviewer = function(_, task)
            reviewer_calls = reviewer_calls + 1
            assert.are.equal(sha_v1, task.base_commit_sha)
            if fail_reviewer then
                return error_code.succ, { ok = false, retryable = true, error = "Gitea 暂时不可用" }
            end
            return error_code.succ, {
                ok = true,
                report = {
                    status = "completed",
                    verdict = "pass",
                    summary = "增量自检通过",
                    reviewer_model = "test-model",
                    image_id = task.image_id,
                    commit_sha = task.commit_sha,
                    review_mode = "incremental",
                    base_commit_sha = task.base_commit_sha,
                    diff_summary = "增量对比 11111111..22222222：变更 1 个文件",
                },
            }
        end
        local admin_id = { user_id = "u-dev", administrator = false, app_admin_ids = { "notes" } }
        local plain_id = { user_id = "u-plain", administrator = false, app_admin_ids = {} }
        sync_calls = 0

        local run1 = center:handle_request(admin_id, "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal(error_code.succ, run1.ret)
        assert.are.equal("reviewing", run1.status)
        assert.is_table(center.ai_review_running.notes)
        assert.is_nil(docs.notes.ai_review_running) -- 绝不落库，重启不卡死
        assert.are.equal(0, sync_calls)             -- 绝不经 AppCenterChangedNtf 广播

        -- UI 按钮已在审查中时，Agent 工具调用 platform_run_ai_review 共用同一运行态且绝不重复调用 @ai_reviewer
        local skynet_mod = require("skynet")
        local waited_co = nil
        local joined_result = nil
        local orig_wait, orig_wakeup = skynet_mod.wait, skynet_mod.wakeup
        skynet_mod.wait = function(co)
            waited_co = co
            coroutine.yield()
        end
        skynet_mod.wakeup = function(co)
            if co == waited_co then
                assert(coroutine.resume(co))
            end
        end
        local tool_co = coroutine.create(function()
            joined_result = center:platform_run_ai_review({}, "agent", agent_key, {
                app_id = "notes",
                user_id = "u-dev",
            })
        end)
        assert(coroutine.resume(tool_co))
        assert.is_truthy(waited_co)
        assert.are.equal(1, #forked) -- 只启动了一份 @ai_reviewer 任务

        -- 普通用户轮询目录绝不可见 services，应用管理员轮询可见 ai_review_running=true
        local plain_list = center:handle_request(plain_id, "AppCenterListReq", {})
        assert.same({}, plain_list.services)
        local dev_list_running = center:handle_request(admin_id, "AppCenterListReq", {})
        assert.is_true(dev_list_running.services[1].test_slot.ai_review_running)

        -- Gitea 临时失败 → 不落盘报告，清理内存运行态，唤醒等待的工具并返回失败，允许重试
        forked[#forked]()
        skynet_mod.wait, skynet_mod.wakeup = orig_wait, orig_wakeup
        assert.are.equal(1, reviewer_calls)
        assert.is_nil(center.ai_review_running.notes)
        assert.is_nil(docs.notes.test_slot.ai_review)
        assert.is_table(joined_result)
        assert.is_false(joined_result.ok)
        assert.is_true(joined_result.retryable)
        assert.are.equal(0, sync_calls)

        -- 重试成功 → 落盘报告且仍零广播；管理员轮询拿到完整报告，再次触发直接命中 cached
        fail_reviewer = false
        local run2 = center:handle_request(admin_id, "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal("reviewing", run2.status)
        forked[#forked]()
        assert.are.equal(2, reviewer_calls)
        assert.is_nil(center.ai_review_running.notes)
        assert.are.equal(0, sync_calls)

        local dev_list_done = center:handle_request(admin_id, "AppCenterListReq", {})
        local test_rev = dev_list_done.services[1].test_slot.ai_review
        assert.are.equal("pass", test_rev.verdict)
        assert.are.equal("incremental", test_rev.review_mode)
        assert.are.equal(sha_v1, test_rev.base_commit_sha)
        assert.is_false(dev_list_done.services[1].test_slot.ai_review_running)

        local cached_run = center:handle_request(admin_id, "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal("cached", cached_run.status)
        assert.are.equal("pass", cached_run.ai_review.verdict)
        assert.are.equal(2, reviewer_calls)

        local tool_cached = center:platform_run_ai_review({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-dev",
        })
        assert.is_true(tool_cached.ok)
        assert.is_true(tool_cached.cached)
        assert.are.equal("pass", tool_cached.ai_review.verdict)
        assert.are.equal(2, reviewer_calls)

        -- 6. 等待审查期间撤权回归 + 换槽后禁止错误复用旧任务回归
        local sha_v4 = string.rep("4", 40)
        local img_v4 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("d", 64)
        local sha_v5 = string.rep("5", 40)
        local img_v5 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("e", 64)
        docs.notes.test_slot = {
            name = "Notes",
            commit_sha = sha_v4,
            image = "gitea.local:3000/skynet-apps/notes:build-4",
            image_id = img_v4,
            version = "1.0.4",
        }
        center.documents.notes = table.deep_copy(docs.notes)

        local admin_users = { ["u-dev"] = true, ["u-dev-b"] = true }
        center._check_user_permission = function(_, uid)
            return { ok = true, user_id = uid, username = uid, is_app_admin = admin_users[uid] == true }
        end

        local waiters_map = {}
        local res_a, res_b
        orig_wait, orig_wakeup = skynet_mod.wait, skynet_mod.wakeup
        skynet_mod.wait = function(co)
            waiters_map[co] = true
            coroutine.yield()
        end
        skynet_mod.wakeup = function(co)
            if waiters_map[co] then
                waiters_map[co] = nil
                assert(coroutine.resume(co))
            end
        end

        local co_a = coroutine.create(function()
            res_a = center:platform_run_ai_review({}, "agent", agent_key, { app_id = "notes", user_id = "u-dev" })
        end)
        local co_b = coroutine.create(function()
            res_b = center:platform_run_ai_review({}, "agent", agent_key, { app_id = "notes", user_id = "u-dev-b" })
        end)
        assert(coroutine.resume(co_a))
        assert(coroutine.resume(co_b))
        assert.is_table(center.ai_review_running.notes)

        -- 审查 v4 尚未结束时换槽部署 v5：对 v5 发起审查不得加入 v4 等待队列，且列表不把 v5 误标为 reviewing
        docs.notes.test_slot = {
            name = "Notes",
            commit_sha = sha_v5,
            image = "gitea.local:3000/skynet-apps/notes:build-5",
            image_id = img_v5,
            version = "1.0.5",
        }
        center.documents.notes = table.deep_copy(docs.notes)
        local busy_v5_ui = center:handle_request(admin_id, "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal(error_code.fail, busy_v5_ui.ret)
        assert.matches("上一测试版本的 AI 审查尚未结束", busy_v5_ui.error.message)
        local busy_v5_tool = center:platform_run_ai_review({}, "agent", agent_key, {
            app_id = "notes",
            user_id = "u-dev-b",
        })
        assert.is_false(busy_v5_tool.ok)
        assert.is_true(busy_v5_tool.busy)
        assert.matches("上一测试版本的 AI 审查尚未结束", busy_v5_tool.error)
        local v5_list = center:handle_request(admin_id, "AppCenterListReq", {})
        assert.is_false(v5_list.services[1].test_slot.ai_review_running)

        -- 切回 v4 让 v4 审查落库成功，但提前撤销 u-dev（A）权限，保留 u-dev-b（B）权限
        docs.notes.test_slot = {
            name = "Notes",
            commit_sha = sha_v4,
            image = "gitea.local:3000/skynet-apps/notes:build-4",
            image_id = img_v4,
            version = "1.0.4",
        }
        center.documents.notes = table.deep_copy(docs.notes)
        admin_users["u-dev"] = nil

        forked[#forked]()
        skynet_mod.wait, skynet_mod.wakeup = orig_wait, orig_wakeup
        assert.is_table(res_a)
        assert.is_false(res_a.ok)
        assert.matches("无权查看", res_a.error)
        assert.is_table(res_b)
        assert.is_true(res_b.ok)
        assert.are.equal("pass", res_b.ai_review.verdict)
        assert.are.equal("pass", docs.notes.test_slot.ai_review.verdict)

        -- 7. 同 commit_sha + 同 image_id 仅改名后，旧名称在途审查失败写回被拒，新名称详情页绝不展示旧名称的审查失败信息
        local sha_v6 = string.rep("6", 40)
        local img_v6 = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("f", 64)
        docs.notes.test_slot = {
            name = "Notes",
            commit_sha = sha_v6,
            image = "gitea.local:3000/skynet-apps/notes:build-6",
            image_id = img_v6,
            version = "1.0.6",
        }
        center.documents.notes = table.deep_copy(docs.notes)
        admin_users["u-dev"] = true
        local rename_run = center:handle_request(admin_id, "AppCenterRunAiReviewReq", { app_id = "notes" })
        assert.are.equal("reviewing", rename_run.status)

        -- 保持 commit_sha 与 image_id 不变，仅把测试槽名称改为 NotesRenamed
        docs.notes.test_slot.name = "NotesRenamed"
        center.documents.notes = table.deep_copy(docs.notes)
        forked[#forked]()
        assert.is_nil(docs.notes.test_slot.ai_review)
        assert.is_table(center.ai_review_errors.notes)
        assert.are.equal("Notes", center.ai_review_errors.notes.reviewed_name)
        local renamed_list = center:handle_request(admin_id, "AppCenterListReq", {})
        assert.is_false(renamed_list.services[1].test_slot.ai_review_running)
        assert.is_nil(renamed_list.services[1].test_slot.ai_review)

        -- 模拟 App Center 重启：全新实例 ai_review_running 为空，绝无残留“审查中”卡死态
        local restarted = Center:new()
        assert.same({}, restarted.ai_review_running)
    end)

    it("立项先建 Gitea 后授权、失败改驳回彻底清残留，且更换 Gitea URL 后老应用三入口均动态切至新地址", function()
        local docs = {}
        local app_admins = {}
        local git_repos_live = {}
        local events = {}
        local gitea_url = "http://gitea-old.local:3000"
        local fail_git_stage = "bot"
        local fail_final_save = false
        local agent_key = string.rep("5", 64)

        local scope = Scope.new({
            skynet = { now = function() return 100 end, error = function() end },
            ["skynet.cluster"] = { register = function() end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                manage = function() return { exit_code = 0 } end,
                start = function() end,
                stop = function() end,
                cleanup_packages = function() end,
            },
            ["app_center.client_package_store"] = {
                keep_set = function() return {} end,
                prune_app = function() end,
                prune_all = function() end,
                commit_stage = function() end,
                remove_tree = function() end,
            },
            ["etc.cfg"] = {
                app_center = {
                    client_package_root = "/tmp/pkg",
                    project = "skynet-agent",
                    core_namespace = "skynet-agent-core",
                    platform_apps = { { app_id = "agent" } },
                    gitea = {
                        url = gitea_url,
                        org = "skynet-apps",
                        registry_host = "gitea.shared.local:3000",
                        insecure = true,
                    },
                },
                database = { host = "127.0.0.1", port = 27017 },
                cluster = { port = 18081 },
            },
            gitea_client = {
                instance_hash = function() return "aabbccdd" end,
                repo_clone_url = require("gitea_client").repo_clone_url,
                provision_app_repo = function(_, aid, _, existing, opts)
                    events[#events + 1] = "provision_git:" .. aid
                    local partial = {
                        org = "skynet-apps",
                        org_id = 1,
                        repo = aid,
                        repo_id = (existing and existing.repo_id) or 701,
                        bot_username = "bot-aabbccdd-" .. aid,
                    }
                    git_repos_live[aid] = true
                    if opts and opts.on_progress then opts.on_progress(partial) end
                    if fail_git_stage == "bot" then
                        error("模拟 Gitea 建机器人失败", 0)
                    end
                    partial.bot_user_id = 801
                    partial.bot_token = "tok-" .. aid
                    return partial
                end,
                remove_app_resources = function(_, git_repo)
                    events[#events + 1] = "remove_git:" .. git_repo.repo
                    git_repos_live[git_repo.repo] = nil
                end,
            },
            rpc = {
                call = function() return error_code.succ, true end,
                call_no_timeout = function() return error_code.succ, true end,
                call_timeout = function(_, target, cmd, a1, a2, a3)
                    if target == ".database" then
                        if cmd == "find_one" and a1 == "app_center" then
                            return error_code.succ, docs[a2._id] and table.deep_copy(docs[a2._id]) or nil
                        elseif cmd == "insert" and a1 == "app_center" then
                            docs[a2._id] = table.deep_copy(a2)
                            return error_code.succ, 1
                        elseif cmd == "replace_one" and a1 == "app_center" then
                            if fail_final_save and a3.created == true then
                                fail_final_save = false
                                return error_code.timeout, 0
                            end
                            docs[a2._id] = table.deep_copy(a3)
                            return error_code.succ, 1
                        end
                    elseif target == 999 then
                        if cmd == "grant_app_admin" then
                            events[#events + 1] = "grant:" .. a2 .. ":" .. a3
                            app_admins[a3] = app_admins[a3] or {}
                            app_admins[a3][a2] = true
                            return error_code.succ, true
                        elseif cmd == "revoke_all_app_admins" then
                            events[#events + 1] = "revoke:" .. a2
                            app_admins[a2] = nil
                            return error_code.succ, true
                        elseif cmd == "check_app_admin" then
                            local is_adm = app_admins[a3] ~= nil and app_admins[a3][a2] == true
                            return error_code.succ, { ok = true, user_id = a2, username = a2, is_app_admin = is_adm }
                        end
                    end
                    return error_code.succ, true
                end,
            },
        })
        finally(function() scope:restore() end)

        local cfg_mod = require("etc.cfg")
        local AppCatalog = require("app_center.app_catalog")
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        local center = require("app_center"):new()
        center.codec:init("app-center")
        center.key, center.gateway = "k", 999
        center.gitea_platform = {
            pull_bot = { username = "bot-pull-aabbccdd", token = "pull-tok" },
            push_bot = { username = "bot-push-aabbccdd", token = "push-tok" },
        }
        center.documents.agent = { _id = "agent", registration_key = agent_key }

        -- 1. A 申请 demo -> 批准时 Gitea 建仓后建机器人失败：不得提前授予 A 管理员权限
        local req_a = AppCatalog.request_create(center, "demo", { name = "Demo A" },
            { user_id = "user-a", username = "alice" })
        local fail_approve = center:handle_request({ administrator = true, username = "admin" },
            "AppCenterReviewCreateReq", {
                app_id = "demo",
                request_id = req_a.request_id,
                approve = true,
            })
        assert.are.equal(error_code.fail, fail_approve.ret)
        assert.is_nil(app_admins.demo) -- A 从未获得权限！
        assert.is_true(git_repos_live.demo)
        assert.is_table(docs.demo.git_repo)

        -- 2. 管理员改判驳回 A：必须彻底清理半成品 Gitea 资源并收回任何残留权限
        local rej_a = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewCreateReq", {
            app_id = "demo",
            request_id = req_a.request_id,
            approve = false,
        })
        assert.are.equal(error_code.succ, rej_a.ret)
        assert.is_nil(git_repos_live.demo)
        assert.is_nil(docs.demo.git_repo)
        assert.is_nil(app_admins.demo)

        -- 3. 即使 Gitea + 授权都成功但最终写库超时，管理员改判驳回也会清理 Gitea 与已授权限，绝不遗留给下一人
        fail_git_stage = "none"
        fail_final_save = true
        local req_a2 = AppCatalog.request_create(center, "demo", { name = "Demo A2" },
            { user_id = "user-a", username = "alice" })
        local timeout_approve = center:handle_request({ administrator = true, username = "admin" },
            "AppCenterReviewCreateReq", {
                app_id = "demo",
                request_id = req_a2.request_id,
                approve = true,
            })
        assert.are.equal(error_code.fail, timeout_approve.ret)
        assert.is_true(app_admins.demo and app_admins.demo["user-a"])
        local rej_a2 = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewCreateReq", {
            app_id = "demo",
            request_id = req_a2.request_id,
            approve = false,
        })
        assert.are.equal(error_code.succ, rej_a2.ret)
        assert.is_nil(git_repos_live.demo)
        assert.is_nil(docs.demo.git_repo)
        assert.is_nil(app_admins.demo)

        -- 4. B 重新申请 demo 并获批：顺序严格为先 provision_git 后 grant，且只有 B 有权限、A 无权限
        events = {}
        local req_b = AppCatalog.request_create(center, "demo", { name = "Demo B" },
            { user_id = "user-b", username = "bob" })
        local ok_b = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewCreateReq", {
            app_id = "demo",
            request_id = req_b.request_id,
            approve = true,
        })
        assert.are.equal(error_code.succ, ok_b.ret)
        assert.same({ "provision_git:demo", "grant:user-b:demo" }, events)
        assert.is_true(app_admins.demo["user-b"])
        assert.is_nil(app_admins.demo["user-a"])

        -- 5. 更换当前 Gitea URL 后，即便历史文档残留旧 clone_url，Git 同步、构建与 AI 审查三个入口都动态使用新 URL
        docs.demo.git_repo.clone_url = "http://stale-evil-gitea.local:3000/skynet-apps/demo.git"
        docs.demo.test_slot = {
            name = "Demo B",
            commit_sha = string.rep("e", 40),
            image = "gitea.shared.local:3000/skynet-apps/demo:build-1",
            image_id = "gitea.shared.local:3000/skynet-apps/demo@sha256:" .. string.rep("9", 64),
        }
        center.documents.demo = table.deep_copy(docs.demo)
        cfg_mod.app_center.gitea.url = "https://gitea-new.corp.example:3000"

        local repo_res = center:platform_get_app_repo({}, "agent", agent_key, {
            app_id = "demo",
            user_id = "user-b",
            username = "bob",
        })
        assert.is_true(repo_res.ok)
        assert.are.equal("https://gitea-new.corp.example:3000/skynet-apps/demo.git", repo_res.repo_url)

        local rev_snap = center:_prepare_ai_review_snapshot("demo")
        assert.are.equal("https://gitea-new.corp.example:3000/skynet-apps/demo.git", rev_snap.repo_url)

        local captured_builder_req
        center._call_app_builder = function(_, _cmd, req_payload)
            captured_builder_req = req_payload
            return error_code.call_fail, "stop-after-capture"
        end
        center:platform_build_test_app({}, "agent", agent_key, {
            app_id = "demo",
            commit_sha = string.rep("e", 40),
            user_id = "user-b",
        })
        assert.is_table(captured_builder_req)
        assert.are.equal("https://gitea-new.corp.example:3000/skynet-apps/demo.git", captured_builder_req.repo_url)

        -- 6. 旧应用彻底下架（removed=true）后同名重新立项：必须使用干净文档（清除 removed），
        --    即使新立项建仓后建机器人失败，也不得被判“下架清理未完成”或被 _reconcile 误删新仓
        docs.demo = {
            _id = "demo",
            removed = true,
            last = { request_id = "old-rel", accepted = true, name = "Old Demo" },
            last_create = { request_id = "old-create", accepted = true, name = "Old Demo" },
        }
        center.documents.demo = table.deep_copy(docs.demo)
        git_repos_live.demo = nil
        app_admins.demo = nil
        fail_git_stage = "bot"

        local req_c = AppCatalog.request_create(center, "demo", { name = "Demo C" },
            { user_id = "user-c", username = "carol" })
        assert.is_nil(docs.demo.removed)
        assert.is_false(AppCatalog.has_pending_removal(docs.demo))

        local fail_c = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewCreateReq", {
            app_id = "demo",
            request_id = req_c.request_id,
            approve = true,
        })
        assert.are.equal(error_code.fail, fail_c.ret)
        assert.is_true(git_repos_live.demo)
        assert.is_false(AppCatalog.has_pending_removal(docs.demo))

        -- 后台对账绝不得误删新立项刚创建的仓库
        center:_reconcile("demo")
        assert.is_true(git_repos_live.demo)
        assert.is_table(docs.demo.git_repo)

        -- 故障恢复后重试批准直接成功（不再报错“下架清理未完成”）
        fail_git_stage = "none"
        local ok_c = center:handle_request({ administrator = true, username = "admin" }, "AppCenterReviewCreateReq", {
            app_id = "demo",
            request_id = req_c.request_id,
            approve = true,
        })
        assert.are.equal(error_code.succ, ok_c.ret)
        assert.is_true(app_admins.demo["user-c"])
    end)
end)
