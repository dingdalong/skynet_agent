local Scope = require("tests.support.modules")
local error_code = require("error_code")
local cjson = require("cjson")
local Pool = require("helper.service_pool")
local function pack(name, args) return cjson.encode({ name, args }) end
local function unpack_body(body) return table.unpack(cjson.decode(body)) end
local enum = require("enum")

describe("用户与客户端服务", function()
    local scope, service, tasks, events, model, next_id, random_id, templates, template_loads, workspaces
    local apps, instances, agent_addresses, timers, provider, provider_unavailable
    before_each(function()
        tasks, events, next_id, random_id, workspaces = {}, {}, 0, 0, {}
        instances, agent_addresses, timers = {}, { 1 }, {}
        templates, template_loads = { base = "测试基础提示", permission_judge = "测试权限提示" }, 0
        model = { text = "回答" }
        provider_unavailable = false
        provider = {
            revision = "initial",
            schema_version = 1,
            api_key = "test",
            base_url = "http://localhost",
            default_model_id = "test",
            permission_model_id = "",
            models = { { id = "test", name = "测试" }, { id = "pro", name = "Pro" } }
        }
        local Agent = require("class")()
        function Agent:ctor(_, prompt_templates, options)
            self.messages = {}
            self.llm_config = nil
            self.permission_config = nil
            self.templates = prompt_templates
            self.options = options
            self.closed = false
            if model.create_fail then error("构造失败") end
        end

        function Agent:set_llm(main, permission)
            self.llm_config, self.permission_config = main, permission
        end

        function Agent:close() self.closed = true end

        function Agent:chat(text, on_delta, request)
            if model.yield then coroutine.yield("generating") end
            if request.cancelled then return nil, "cancelled" end
            on_delta("回")
            if model.fail then return nil, "upstream failed" end
            on_delta("答")
            self.messages[#self.messages + 1] = text
            return model.text
        end

        scope = Scope.new({
            ["skynet.cluster"] = {},
            ["network.nodes"] = {},
            ["network.protocol"] = {
                new = function()
                    return {
                        init = function() end,
                        decode_body = function(_, body) return unpack_body(body) end,
                        encode_body = function(_, name, args) return pack(name, args) end,
                    }
                end
            },
            ["app_center.deployment"] = {},
            ["app_center.app_catalog"] = {},
            client = false,
            ["client.user"] = false,
            ["agent.session"] = false,
            agent = false,
            ["agent.app"] = false,
            ["agent.chat"] = false,
            ["agent.handler"] = false,
            ["agent.workspace"] = {
                valid_name = function(name) return name == "项目" end,
                list = function() return { "项目" } end,
                existing = function(_, username, id)
                    assert(id == "项目")
                    workspaces[#workspaces + 1] = { username = username, id = id }
                    return "/test"
                end
            },
            ["skynet.crypt"] = {
                randomkey = function()
                    random_id = random_id + 1; return tostring(random_id)
                end,
                hexencode = function(value) return value end,
            },
            ["agent.agent"] = Agent,
            ["agent.tools"] = { discover = function() return { specs = {}, by_name = {} } end },
            ["agent.persistence"] = false,
            ["agent.desktop_connections"] = false,
            ["agent.tools.runtime.client"] = false,
            ["skynet.queue"] = function() return function(f, ...) return f(...) end end,
            ["agent.prompts"] = {
                load_templates = function()
                    template_loads = template_loads + 1
                    return templates
                end
            },
            ["etc.cfg"] = {
                agent_gateway = { instance = { client = 1, logind = 1, websocket = 3 } },
                agent = {
                    llm = { request_timeout_ticks = 100 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = "/test" },
                    permission = {},
                    max_message_length = 100,
                    session_title_length = 24
                }
            },
            skynet = {
                localname = function(name)
                    return ({ [".app_endpoint"] = 10, [".app_routes"] = 80, [".logind_1"] = 20,
                        [".websocket_1"] = 100, [".websocket_2"] = 200,
                        [".websocket_3"] = 300, [".client_1"] = 10, [".client_2"] = 11, [".shared"] = 77 })[name]
                end,
                now = function() return 100 end,
                timeout = function(_, callback) timers[#timers + 1] = callback end,
                genid = function()
                    next_id = next_id + 1; return next_id
                end,
                fork = function(callback) tasks[#tasks + 1] = coroutine.create(callback) end,
                error = function() end,
                sleep = function() coroutine.yield("sleep") end
            },
            ["skynet.debug"] = {},
            ["skynet.codecache"] = { clear = function() end },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, _, cmd, collection)
                    if cmd == "find_one" and collection == "app_settings" then
                        if provider_unavailable then return error_code.timeout end
                        return error_code.succ, provider
                    end
                    return error_code.succ, (cmd == "find" or cmd == "aggregate") and {} or 1
                end,
                call = function(address, command, _, identity, id, body, draining)
                    if command == "session" then return error_code.succ, true, false end
                    if command == "subscribe" then
                        return error_code.succ, {
                            revision = 1,
                            apps = { {
                                app_id = "agent",
                                address = 1,
                                generation = "generation",
                                enabled = true
                            } }
                        }
                    end
                    local name, args = unpack_body(body)
                    local worker = address == 1 and Pool:new(agent_addresses):select(identity.username) or address
                    local result = instances[worker]:handle_request({ source = 10 }, identity, id, name, args, draining)
                    return error_code.succ, pack(name:gsub("Req$", "Res"), result)
                end,
                send = function(address, command, ...)
                    if command == "publish" then
                        local username, name, args, id = ...
                        next_id = next_id + 1
                        service:publish({ source = 80 }, "agent", "generation", username, pack(name, args), id, next_id)
                        return error_code.succ
                    end
                    if command == "disconnect" then
                        local _, identity, id = ...
                        local worker = Pool:new(agent_addresses):select(identity.username)
                        instances[worker]:disconnect({ source = 10 }, identity, id)
                        return error_code.succ
                    end
                    if command == "send_response" then
                        local id, seq, _, kind, body = ...
                        local name, args
                        if kind == 4 then
                            name, args = "RoutingError", { ret = body:byte(), error = { message = body:sub(2) } }
                        else
                            name, args = unpack_body(body)
                        end
                        events[#events + 1] = {
                            address = address,
                            command = command,
                            args = table.pack(id, seq, name, args)
                        }
                        return error_code.succ
                    end
                    events[#events + 1] = { address = address, command = command, args = table.pack(...) }
                    return error_code.succ
                end
            },
        })
        instances[1] = require("agent"):new()
        instances[1]:init()
        apps = instances[1].users
        service = require("client"):new()
        service:init()
    end)
    after_each(function()
        scope:restore()
    end)

    local function request(id, name, args, connection, source)
        local app = name == "CommonReq" and "common" or "agent"
        service:handle_request({ source = source or 100 }, connection or "a", id, app, pack(name, args))
        return events[#events].args[4]
    end

    local function stored_identity(name)
        return { username = name, user_id = "id-" .. name }
    end

    local function open(id, websocket, username)
        if not service:open({ source = 20 }, id, websocket, stored_identity(username)) then return nil end
        local snapshot = request(1, "AgentSnapshotReq", {}, id, websocket).snapshot
        table.remove(events)
        return snapshot
    end

    local function send(session_id, text, connection, extra)
        local args = extra or {}
        args.session_id, args.text = session_id, text
        if not session_id or session_id == "" then args.cloud_project = args.cloud_project or "项目" end
        return request(2, "AgentChatReq", args, connection)
    end

    local function first(text, extra)
        return send(nil, text or "问题", nil, extra).chat_session.session
    end

    it("读库失败不缓存空用户，数据库恢复后同一连接可重试", function()
        local database = require("rpc")
        local original = database.call_timeout
        local attempts = 0
        database.call_timeout = function(_, _, command)
            assert.equal("find", command)
            attempts = attempts + 1
            return error_code.timeout
        end
        local function snapshot()
            return instances[1]:handle_request({ source = 10 }, stored_identity("alice"), "a", "AgentSnapshotReq", {})
        end
        local failed = snapshot()
        assert.is_true(failed.error.retryable)
        assert.is_nil(failed.snapshot)
        assert.is_nil(apps.alice)
        assert.equal(2, attempts)
        database.call_timeout = original
        assert.equal(error_code.succ, snapshot().ret)
    end)

    it("登录只绑定身份；同名连接与重连按用户名选择同一常驻实例", function()
        instances[2] = require("agent"):new()
        instances[2]:init()
        agent_addresses[2] = 2
        service = require("client"):new()
        service:init()
        assert.is_nil(service:open({ source = 10 }, "bad", 100, stored_identity("alice")))
        assert.is_nil(service:open({ source = 20 }, "bad", 10, stored_identity("alice")))
        local identity = service:open({ source = 20 }, "a", 100, stored_identity("alice"))
        assert.same({ user_id = identity.user_id, username = "alice" }, identity)
        assert.same({}, instances[1].users)
        assert.same({}, instances[2].users)
        open("b", 200, "alice")
        request(2, "AgentSnapshotReq", {})
        open("c", 300, "bob")
        assert.is_truthy(instances[1].users.bob)
        assert.is_nil(instances[1].users.alice)
        local alice = instances[2].users.alice
        assert.is_truthy(alice.connections.a)
        assert.is_truthy(alice.connections.b)
        service:disconnect({ source = 100 }, "a")
        assert.same(identity.user_id, open("d", 100, "alice").user_id)
        assert.are.equal(alice, instances[2].users.alice)
        assert.is_nil(instances[2].users.bob)
    end)

    it("并发请求共享用户上下文，断开连接后丢弃迟到响应", function()
        local rpc = require("rpc")
        local call = rpc.call
        rpc.call = function(address, command, ...)
            if command ~= "request" then return call(address, command, ...) end
            local code, result = call(address, command, ...)
            coroutine.yield("reply")
            return code, result
        end
        local function start(id)
            service:open({ source = 20 }, id, 100, stored_identity("alice"))
            return coroutine.create(function()
                service:handle_request({ source = 100 }, id, 2, "agent", pack("AgentSnapshotReq", {}))
            end)
        end
        local first_connection, second_connection = start("a"), start("b")
        assert.same({ true, "reply" }, { coroutine.resume(first_connection) })
        assert.same({ true, "reply" }, { coroutine.resume(second_connection) })
        service:disconnect({ source = 100 }, "a")
        assert.is_true(coroutine.resume(first_connection))
        assert.is_true(coroutine.resume(second_connection))
        assert.are.equal(1, #events)
        assert.are.equal("b", events[1].args[1])
        assert.is_nil(apps.alice.connections.a)
    end)

    it("应用请求失败可重试，失败期间保留登录身份", function()
        local rpc = require("rpc")
        local call = rpc.call
        service:open({ source = 20 }, "a", 100, stored_identity("alice"))
        rpc.call = function() return error_code.call_fail end
        assert.are.equal(error_code.call_fail, request(2, "AgentSnapshotReq", {}).ret)
        rpc.call = call
        assert.are.equal(error_code.succ, request(3, "AgentSnapshotReq", {}).ret)
        assert.are.equal(service.users.alice.identity.user_id, apps.alice.identity.user_id)
    end)

    it("公共服务跨用户共用地址，每个请求和推送仍绑定身份", function()
        service = require("client"):new()
        service:init()
        service:sync_routes({ source = 80 }, {
            revision = 2,
            apps = {
                { app_id = "common", enabled = true, address = 77, generation = "common" },
            }
        })
        local requests = {}
        instances[77] = {
            handle_request = function(_, _, identity)
                requests[#requests + 1] = identity.username
                return { ret = error_code.succ }
            end
        }
        for _, name in ipairs({ "alice", "bob" }) do
            service:open({ source = 20 }, name, 100, stored_identity(name))
            request(2, "CommonReq", {}, name)
        end
        assert.same({ "alice", "bob" }, requests)
        assert.same({}, apps)
        events = {}
        assert.has_error(function() service:publish({ source = 88 }, "common") end, "应用通知来源无效")
        service:publish({ source = 80 }, "common", "common", "alice", pack("CommonNtf", {}), "bob", 1)
        service:publish({ source = 80 }, "common", "common", "alice", pack("CommonNtf", {}), nil, 2)
        assert.are.equal(1, #events)
        assert.are.equal("alice", events[1].args[1])
    end)

    it("首次快照列出项目，首条有效消息才创建会话并绑定项目", function()
        local snapshot = open("a", 100, "alice")
        assert.same({}, snapshot.chat_sessions)
        assert.are.equal("test", snapshot.default_model_id)
        assert.are.equal("", snapshot.permission_model_id)
        assert.are.equal(2, #snapshot.models)
        assert.same(snapshot, require("agent.handler").REQUEST.AgentSnapshotReq(apps.alice).snapshot)
        assert.are.equal(0, #workspaces)
        assert.are.equal(0, #tasks)
        assert.are.equal(0, #events)
        local created = first("第一条消息", { model_id = "pro" })
        local session = apps.alice.chat.sessions[created.id]
        assert.are.equal(require("agent.app"), getmetatable(apps.alice))
        assert.are.equal(require("agent.chat"), getmetatable(apps.alice.chat))
        assert.are.equal(require("agent.session"), getmetatable(session))
        assert.are.equal("项目", session:snapshot().cloud_project)
        assert.are.equal(1, #tasks)
        assert.are.equal("pro", session.model_id)
        assert.are.equal(session, session.agent.options.owner)
        assert.are.equal(session, session.run.owner)
        assert.are.equal(2, #created.messages)
        assert.are.equal("第一条消息", created.title)
        assert.are.equal(1, created.revision)
        assert.are.equal("AgentChatRes", events[#events].args[3])
        assert.are.equal(created.id, events[1].args[4].chat_session.session.id)
        assert.are.equal(2, #events[1].args[4].chat_session.session.messages)
    end)

    it("同一服务的会话共享工具注册表，已绑定的项目不能更换", function()
        open("a", 100, "alice")
        local session = apps.alice.chat.sessions[first("启动任务").id]
        open("b", 200, "bob")
        assert.are.equal(session.agent.options.tool_registry, apps.bob.tool_registry)
        assert.is_table(apps.bob.tool_registry)
        local refused = send(session.id, "切换", nil, { cloud_project = "另一个" })
        assert.are.equal(error_code.invalid_param, refused.ret)
    end)

    it("服务变更整表替换，拒绝过期快照和未授权更新", function()
        open("a", 100, "alice")
        local snapshot = {
            revision = 3,
            apps = { {
                app_id = "agent",
                address = 1,
                generation = "generation",
                enabled = false,
                notification = pack("AppCenterChangedNtf", {})
            } }
        }
        assert.has_error(function() service:sync_routes({ source = 100 }, snapshot) end, "应用目录来源无效")
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        snapshot.revision = 2
        snapshot.apps[1] = table.copy(snapshot.apps[1])
        snapshot.apps[1].enabled = true
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        assert.are.equal(error_code.server_busy, request(2, "AgentSnapshotReq", {}).ret)
        snapshot.revision = 4
        snapshot.apps[1].generation = "next-generation"
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        assert.are.equal(error_code.succ, request(3, "AgentSnapshotReq", {}).ret)
        local count = #events
        local body = pack("AgentMessageDeltaNtf", {})
        service:publish({ source = 80 }, "agent", "generation", "alice", body, "a", 100)
        assert.are.equal(count, #events)
        service:publish({ source = 80 }, "agent", "next-generation", "alice", body, "a", 1)
        assert.are.equal(count + 1, #events)
    end)

    it("网关重连取得完整路由，同代次相同版本无需重传", function()
        local center = require("app_center"):new()
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        assert.are.equal("epoch", center:directory({}, "key", "boot").epoch)
        assert.is_nil(center:directory({}, "key", "boot", "epoch", 0))
        assert.is_table(center:directory({}, "key", "next"))
        assert.are.equal("next", center.boot)
    end)

    it("服务初始化加载一次模板，各会话共享启动快照与项目规则上限", function()
        assert.are.equal(1, template_loads)
        open("a", 100, "alice")
        open("b", 200, "bob")
        first("一")
        first("二")
        assert.are.equal(1, template_loads)
        for _, session in pairs(apps.alice.chat.sessions) do
            assert.are.equal(templates, session.agent.templates)
            assert.are.equal(32768, session.agent.options.project_instructions_max_bytes)
        end
    end)

    it("拒绝未知、停用和启动凭据不匹配的实例注册", function()
        local center = require("app_center"):new()
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.apps.echo = { app_id = "echo", key = "owned" }
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.documents.echo = { approved = {}, desired = false }
        assert.is_false(center:register({}, "echo", "owned", 21234, "g"))
    end)

    it("申请入口拒绝无效或平台保留的应用 ID", function()
        local center = require("app_center"):new()
        center.key = "deployment-key"
        for _, id in ipairs({ "login", "app-center", "Invalid" }) do
            local response = center:submit({}, center.key, { app_id = id })
            assert.are.equal(error_code.fail, response.ret)
            assert.are.equal("应用 ID 无效", response.error.message)
        end
        assert.same({}, center.documents)
    end)

    it("首发拒绝无效文本、模型与重试组合，不生成会话工作区或任务", function()
        open("a", 100, "alice")
        for _, args in ipairs({ {}, { text = "缺少项目" }, { text = "无效项目", cloud_project = "不存在" }, { text = "" }, { text = string.rep("x", 101) }, { text = "\255" },
            { text = "问题", model_id = "unknown" }, { text = "问题", retry_run_id = "old" } }) do
            local response = request(2, "AgentChatReq", args)
            assert.are.equal(error_code.invalid_param, response.ret)
        end
        assert.same({}, apps.alice:snapshot().chat_sessions)
        assert.are.equal(0, #workspaces)
        assert.are.equal(0, #tasks)
        assert.is_nil(next(apps.alice.pending_runs))
        assert.are.equal(error_code.fail, send("unknown", "有效文本").ret)
    end)

    it("模型配置与 Agent 构造失败不登记会话，修复后首发可成功", function()
        open("a", 100, "alice")
        local saved = provider
        provider = nil
        assert.are.equal("Agent 管理员尚未配置模型服务", send(nil, "问题").error.message)
        assert.are.equal(0, #workspaces)
        provider = saved
        model.create_fail = true
        assert.are.equal(error_code.call_fail, send(nil, "问题").ret)
        assert.same({}, apps.alice:snapshot().chat_sessions)
        assert.are.equal(0, #tasks)
        assert.is_nil(next(apps.alice.pending_runs))
        model.create_fail = false
        assert.are.equal(error_code.succ, send("", "问题").ret)
        assert.are.equal(1, #apps.alice:snapshot().chat_sessions)
    end)

    it("首发模型、权限策略和运行中模型切换返回一致包装", function()
        open("a", 100, "alice")
        model.yield = true
        local created = first("任务", { model_id = "pro" })
        local user = apps.alice
        local session = user.chat.sessions[created.id]
        assert.are.equal("pro", session.agent.options.permission_llm.model)
        assert.is_true(coroutine.resume(tasks[1]))
        local run = session.run
        local switched = request(3, "AgentSessionModelSetReq", { session_id = session.id, model_id = "test" })
        assert.are.equal(error_code.succ, switched.ret)
        assert.are.equal("test", switched.chat_session.model_id)
        assert.are.equal("test", switched.chat_session.permission_model_id)
        assert.are.equal(run, session.run)
        assert.are.equal("test", session.agent.llm_config.model)
        provider.permission_model_id = "pro"
        request(4, "AgentSessionModelSetReq", { session_id = session.id, model_id = "test" })
        assert.are.equal("pro", session.agent.permission_config.model)
        assert.are.equal("pro", user:snapshot().permission_model_id)
        local denied = request(5, "AgentSessionModelSetReq", { session_id = session.id, model_id = "unknown" })
        assert.are.equal(error_code.invalid_param, denied.ret)
        assert.are.equal("test", session.model_id)
        assert.are.equal(error_code.fail, request(6, "AgentSessionModelSetReq", {
            session_id = "unknown", model_id = "pro" }).ret)
        assert.is_true(coroutine.resume(tasks[1]))
    end)

    it("模型服务配置读取失败时返回可重试错误，历史分页沿用已读取的配置", function()
        open("a", 100, "alice")
        local created = first("首轮")
        assert.is_true(coroutine.resume(tasks[1]))
        provider_unavailable = true
        for _, name in ipairs({ "AgentSnapshotReq", "AgentChatReq" }) do
            local args = name == "AgentChatReq" and { session_id = created.id, text = "继续" } or {}
            local response = request(5, name, args)
            assert.are.equal(error_code.call_fail, response.ret)
            assert.are.equal("模型服务配置读取失败，请重试", response.error.message)
            assert.is_true(response.error.retryable)
        end
        local protobuf = require("helper.protobuf")
        protobuf.load("../common/proto", "agent/schema.proto")
        local schema = Scope.new({ ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode } })
        local history = request(6, "AgentSessionHistoryReq", { session_id = created.id })
        schema:restore()
        assert.are.equal(error_code.succ, history.ret)
        assert.is_nil(history.chat_session.recovery_notice)
        provider_unavailable = false
        assert.are.equal(error_code.succ, send(created.id, "继续").ret)
    end)

    it("下轮发送时按新的配置版本重建主模型和独立权限模型", function()
        open("a", 100, "alice")
        local created = first("首轮")
        local session = apps.alice.chat.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        provider.revision, provider.api_key, provider.permission_model_id = "second", "rotated", "pro"
        assert.are.equal(error_code.succ, send(created.id, "继续").ret)
        assert.are.equal("test", session.agent.llm_config.model)
        assert.are.equal("pro", session.agent.permission_config.model)
        assert.are.equal("rotated", session.agent.llm_config.api_key)
        assert.are.equal("rotated", session.agent.permission_config.api_key)
        assert.are.equal("second", session.provider_revision)
    end)

    it("按协议原名分发业务请求并关联响应", function()
        local snapshot = open("a", 100, "alice")
        assert.same(snapshot, request(41, "AgentSnapshotReq", {}).snapshot)
        local response = send(nil, "新会话的问题")
        local created = response.chat_session.session
        assert.are.equal("新会话的问题", created.messages[1].content)
        assert.are.equal(enum.message_status.streaming, created.messages[2].status)
        request(44, "AgentMessageCancelReq", { session_id = created.id, run_id = created.run_id })
        local event = events[#events]
        assert.are.equal(100, event.address)
        assert.are.equal("send_response", event.command)
        assert.are.equal("a", event.args[1])
        assert.are.equal(44, event.args[2])
        assert.are.equal("AgentMessageCancelRes", event.args[3])
        assert.is_true(apps.alice.chat.sessions[created.id].run.cancelled)
        assert.is_true(coroutine.resume(tasks[1]))
    end)

    it("未知应用返回关联的路由错误，重复登录关闭连接", function()
        open("a", 100, "alice")
        service:handle_request({ source = 100 }, "a", 2, "unknown", "opaque")
        assert.are.equal("RoutingError", events[#events].args[3])
        service:handle_request({ source = 100 }, "a", 3, "login", "")
        assert.are.equal("close_connection", events[#events].command)
    end)

    it("同名共享用户，异名隔离，断线只移除订阅", function()
        local a = open("a", 100, "alice")
        local b = open("b", 200, "alice")
        local c = open("c", 100, "bob")
        assert.are.equal(a.user_id, b.user_id)
        assert.are_not.equal(a.user_id, c.user_id)
        first("共享")
        local running = apps.alice:snapshot()
        service:disconnect({ source = 20 }, "a")
        service:disconnect({ source = 20 }, "b")
        assert.same(running, open("d", 300, "alice"))
        assert.same({}, c.chat_sessions)
    end)

    it("服务重启后仍绑定数据库返回的同一用户 ID", function()
        local previous = open("a", 100, "alice")
        next_id = 0
        local restarted_service = require("client"):new()
        restarted_service:init(params)
        local restarted = restarted_service:open({ source = 20 }, "a", 100, stored_identity("alice"))
        assert.are.equal(previous.user_id, restarted.user_id)
    end)

    it("离线任务继续完成，快照与模型上下文均恢复", function()
        open("a", 100, "alice")
        local created = first()
        assert.are.equal(enum.message_status.streaming, created.messages[2].status)
        service:disconnect({ source = 20 }, "a")
        assert.is_true(coroutine.resume(tasks[1]))
        local restored = open("b", 200, "alice")
        assert.same({}, restored.chat_sessions[1].session.messages)
        local session = apps.alice.chat.sessions[created.id]
        assert.same({ "问题" }, session.agent.messages)
        assert.are.equal(enum.message_status.completed, session.messages[2].status)
        assert.are.equal("回答", session.messages[2].content)
    end)

    it("只向同用户广播，拒绝伪造来源与跨用户操作", function()
        open("a", 100, "alice")
        open("b", 200, "alice")
        open("c", 300, "bob")
        local created = first()
        assert.are.equal(3, #events)
        assert.are.equal(0, events[1].args[2])
        assert.are.equal("AgentSessionUpdatedNtf", events[1].args[3])
        local response = request(2, "AgentChatReq", { session_id = created.id, text = "越权" }, "c", 300)
        assert.are.equal(error_code.fail, response.ret)
        local count = #events
        service:handle_request({ source = 999 }, "a", 3, "AgentChatReq", { text = "伪造" })
        service:handle_request({ source = 100 }, "missing", 4, "AgentChatReq", { text = "无效连接" })
        assert.are.equal(count, #events)
        assert.are.equal(1, #apps.alice:snapshot().chat_sessions)
        assert.same({}, apps.bob:snapshot().chat_sessions)
    end)

    it("应用只接受本节点入口绑定的身份和断线事件", function()
        local agent = instances[1]
        local identity = { username = "alice", user_id = "alice-id" }
        local function snapshot(source, user)
            return agent:handle_request({ source = source }, user, "a", "AgentSnapshotReq", {})
        end
        assert.has_error(function() snapshot(11, identity) end)
        assert.is_nil(apps.alice)
        assert.are.equal(error_code.succ, snapshot(10, identity).ret)
        assert.has_error(function() snapshot(10, { username = "alice", user_id = "other" }) end)
        assert.has_error(function() agent:disconnect({ source = 11 }, identity, "a") end)
        assert.is_truthy(apps.alice.connections.a)
        local bob = { username = "bob", user_id = "bob-id" }
        assert.are.equal(error_code.succ, snapshot(10, bob).ret)
        agent:disconnect({ source = 10 }, bob, "a")
        assert.is_nil(apps.bob.connections.a)
        assert.is_truthy(apps.alice.connections.a)
    end)

    it("同一实例按用户隔离同名桌面、执行回执和设备通知", function()
        open("a", 100, "alice")
        open("b", 200, "bob")
        local device = { device_id = "desktop", name = "Alice", authorization_id = "auth" }
        assert.are.equal(error_code.succ, request(2, "AgentDesktopRegisterReq", device).ret)
        assert.are.equal(2, #events)
        assert.are.equal("a", events[1].args[1])
        assert.same({}, apps.bob:snapshot().desktops)
        device.name = "Bob"
        assert.are.equal(error_code.succ, request(2, "AgentDesktopRegisterReq", device, "b", 200).ret)
        local pending = { connection = apps.alice.connections.a }
        apps.alice.pending_client_requests.call = pending
        request(3, "AgentExecutionResultReq", { request_id = "call", result = "{}" }, "b", 200)
        assert.is_nil(pending.result)
        service:disconnect({ source = 200 }, "b")
        assert.are.equal("Alice", apps.alice:snapshot().desktops[1].name)
        assert.is_true(apps.alice:snapshot().desktops[1].online)
        assert.is_false(apps.bob:snapshot().desktops[1].online)
    end)

    it("同会话串行，不同会话并行，任一端可取消且退出前不释放占用", function()
        open("a", 100, "alice")
        open("b", 200, "alice")
        local first_id = first("一").id
        assert.are.equal(error_code.server_busy, send(first_id, "重复").ret)
        local second_id = first("二").id
        assert.are.equal(2, #tasks)
        local user = apps.alice
        local run = user.chat.sessions[first_id].run
        request(4, "AgentMessageCancelReq", { session_id = first_id, run_id = run.id }, "b", 200)
        assert.is_true(run.cancelled)
        assert.are.equal(run, user.chat.sessions[first_id].run)
        assert.is_true(coroutine.resume(tasks[1]))
        assert.is_nil(user.chat.sessions[first_id].run)
        assert.are.equal(enum.message_status.cancelled, user.chat.sessions[first_id].messages[2].status)
        assert.same({}, user.chat.sessions[first_id].agent.messages)
        assert.is_true(coroutine.resume(tasks[2]))
        assert.are.equal(enum.message_status.completed, user.chat.sessions[second_id].messages[2].status)
        send(first_id, "三")
        assert.are.equal(3, #tasks)
    end)

    it("日志只输出本轮阶段和可公开的原因", function()
        local run = require("agent.run"):new()
        run.session_id, run.id = "session-id", "run-id"
        local logged
        require("log").info = function(service_name, method, format, ...)
            assert.are.equal("agent.session", service_name)
            assert.are.equal("run", method)
            logged = string.format(format, ...)
        end
        for _, item in ipairs({
            { "LLM HTTP 429: rate_limit_exceeded: Bearer secret", "LLM HTTP 429 rate_limit_exceeded" },
            { "LLM HTTP 401: api-private-key\n伪造的下一行", "LLM HTTP 401" },
            { "LLM 响应未完成: max_output_tokens", "LLM 响应未完成 max_output_tokens" },
            { "LLM 请求超时", "LLM 请求超时" },
            { "数据库写入未确认", "数据库写入未确认" },
            { "未知供应商返回的对话或补丁正文", "未分类错误，原始详情已隐藏" },
            { nil, "缺少错误详情" },
        }) do
            run:log_failure("request_model", item[1])
            assert.are.equal("session=session-id run=run-id stage=request_model reason=" .. item[2], logged)
        end
    end)

    it("失败历史与错误状态保留，重试原位替换且不污染上下文", function()
        open("a", 100, "alice")
        model.fail = true
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        local failed_id, message_id = session.messages[2].run_id, session.messages[2].id
        assert.are.equal(enum.message_status.failed, session.messages[2].status)
        assert.same({}, session.agent.messages)
        model.fail = false
        send(session.id, "", "a", { retry_run_id = failed_id })
        assert.are.equal(2, #session.messages)
        assert.are.equal(message_id, session.messages[2].id)
        assert.are_not.equal(failed_id, session.messages[2].run_id)
        assert.is_true(coroutine.resume(tasks[2]))
        assert.same({ "问题" }, session.agent.messages)
        assert.are.equal(error_code.invalid_param, send(session.id, "", "a", { retry_run_id = failed_id }).ret)
    end)

    it("连续生成只推送合并增量，快照、工具与取消均保持版本顺序", function()
        open("a", 100, "alice")
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
        local run, count = session.run, #events
        for _ = 1, 100 do session:_on_delta(run, "字", 1) end
        assert.are.equal(count, #events)
        timers[1]()
        local text = string.rep("字", 100)
        assert.are.equal(text, events[#events].args[4].delta)
        assert.are.equal(count + 1, #events)
        session:_on_delta(run, "尾", 1)
        local page = session:snapshot().session
        assert.are.equal(text .. "尾", page.messages[2].content)
        assert.are.equal(page.revision, events[#events].args[4].revision)
        local block = { id = "b", run_id = run.id, position = 2, status = "streaming" }
        run:on_reasoning(block, "先")
        run:on_reasoning(block, "想")
        session:_on_tool_update(run.message_id, { id = "t", run_id = run.id, status = "running" })
        assert.are.equal("先想", events[#events - 1].args[4].block.text)
        assert.are.equal(page.revision + 2, events[#events].args[4].revision)
        session:_on_delta(run, "末", 3)
        session:cancel_run({ run_id = run.id })
        assert.are.equal("末", events[#events - 1].args[4].delta)
        assert.is_true(events[#events].args[4].chat_session.session.cancelling)
        count = #events
        for _, fire in ipairs(timers) do fire() end
        assert.are.equal(count, #events)
    end)

    it("原轮次完成后的工具更新仍定位原消息并复制通知快照", function()
        open("a", 100, "alice")
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
        local run = session.run
        local record = { id = "tool", name = "exec_command", status = "running", output = "初始", run_id = run.id }
        run.assistant.tool_calls = { record }
        assert.is_true(coroutine.resume(tasks[1]))
        send(session.id, "下一轮")
        local current = session.run
        local revision = session.revision
        session:_on_tool_update(run.message_id, record)
        local update = events[#events].args[4]
        assert.are.equal("AgentToolUpdatedNtf", events[#events].args[3])
        assert.are.equal(run.message_id, update.message_id)
        assert.are.equal(revision + 1, update.revision)
        assert.are.equal(current, session.run)
        record.output = "终态"
        assert.are.equal("初始", update.tool.output)
        run:on_reasoning({ id = "thinking", text = "全部", status = "completed" }, "新增")
        assert.are.equal("AgentReasoningDeltaNtf", events[#events].args[3])
        assert.are.equal("新增", events[#events].args[4].block.text)
    end)

    it("旧权限思考事件保留历史序号，恢复助手思考、工具判定和回答", function()
        open("a", 100, "alice")
        local created = first()
        local app = apps.alice
        local session = app.chat.sessions[created.id]
        local run = session.run.id
        local call = { type = "function_call", call_id = "tool", name = "exec_command", arguments = "{}" }
        local verify = { type = "function_call", call_id = "verify", name = "apply_patch", arguments = "{}" }
        local diff = "@@ -5,2 +5,3 @@\n heading\n+inserted\n context\n"
        local rows = {}
        local function append(kind, payload)
            local seq = #rows + 1
            payload.run = run
            rows[seq] = {
                _id = app.identity.user_id .. "/" .. session.id .. "/" .. seq,
                user_id = app.identity.user_id,
                session_id = session.id,
                seq = seq,
                schema_version = 1,
                kind = kind,
                payload = cjson.encode(payload)
            }
        end

        append("ask", {
            text = "问题",
            user_message = "question",
            message = "answer",
            model_id = "test",
            cloud_project = "项目"
        })
        append("block", { id = "main", reasoning = true, text = "主助手分析" })
        append("response", { items = { { role = "user", content = "问题" }, call }, calls = { call }, text = "" })
        append("block", { id = "permission", tool = "tool", reasoning = true, text = "权限分析" })
        append("result", {
            id = "tool",
            result = { ok = false, error = "未授权" },
            tool = {
                id = "tool",
                name = call.name,
                arguments = call.arguments,
                status = "denied",
                run_id = run,
                permission_reason = "未授权",
                permission_allowed = false,
                reasoning = { { id = "permission", text = "权限分析" } }
            }
        })
        append("block", { id = "verify-thought", reasoning = true, position = 3, text = "核对结果" })
        append("response", { items = { verify }, calls = { verify }, tool_position = 4, text = "" })
        append("result", {
            id = verify.call_id,
            result = { ok = true, changed_files = { "notes.md" } },
            tool = {
                id = verify.call_id,
                name = verify.name,
                arguments = verify.arguments,
                status = "completed",
                run_id = run,
                patch_diffs = { { path = "notes.md", operation = "update", unified_diff = diff } }
            }
        })
        append("block", { id = "second-reply", position = 6, text = "复" })
        append("block", { id = "first-reply", position = 5, text = "答" })
        append("response", {
            items = { { role = "assistant", content = "答复" } }, calls = {}, text = "答复"
        })
        append("finish", { status = enum.message_status.completed, content = "答复" })
        require("rpc").call_timeout = function(_, _, command)
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = rows }
        end
        require("helper.protobuf").load("../common/proto", "agent/schema.proto")
        local schema = Scope.new({ ["helper.protobuf"] = { attach = function() end } })
        require("agent.persistence").reload(app, session)
        schema:restore()
        local restored = app.chat.sessions[session.id]
        local answer = restored.messages[2]
        assert.are.equal(#rows, restored.sequence)
        assert.is_false(restored.read_only)
        assert.are.equal("问题", restored.messages[1].content)
        assert.are.equal("答复", answer.content)
        assert.are.equal("主助手分析", answer.reasoning[1].text)
        assert.are.equal("denied", answer.tool_calls[1].status)
        assert.are.equal("未授权", answer.tool_calls[1].permission_reason)
        assert.is_false(answer.tool_calls[1].permission_allowed)
        assert.are.equal("未授权", answer.tool_calls[1].error)
        assert.are.same({ 1, 3 }, { answer.reasoning[1].position, answer.reasoning[2].position })
        assert.are.same({ 2, 4 }, { answer.tool_calls[1].position, answer.tool_calls[2].position })
        assert.are.equal(diff, answer.tool_calls[2].patch_diffs[1].unified_diff)
        for _, item in ipairs(restored.saved_context) do
            if item.call_id == verify.call_id and item.output then
                assert.is_nil(cjson.decode(item.output).patch_diffs)
            end
        end
        assert.are.same({ { position = 5, text = "答" }, { position = 6, text = "复" } }, answer.replies)
        assert.matches("未授权", restored.saved_context[3].output)
    end)

    it("取消已结束任务幂等，空ID无效，不存在会话失败", function()
        open("a", 100, "alice")
        local created = first()
        assert.is_true(coroutine.resume(tasks[1]))
        assert.are.equal(error_code.succ, request(3, "AgentMessageCancelReq", {
            session_id = created.id, run_id = created.run_id }).ret)
        assert.are.equal(error_code.invalid_param, request(4, "AgentMessageCancelReq", {
            session_id = created.id, run_id = "" }).ret)
        assert.are.equal(error_code.fail, request(5, "AgentMessageCancelReq", {
            session_id = "unknown", run_id = created.run_id }).ret)
    end)

    it("关闭时取消并等待所有请求，再关闭会话资源", function()
        assert.is_nil(open("bad", 100, ""))
        open("a", 100, "alice")
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
        open("b", 100, "bob")
        local other_id = send(nil, "第二个用户", "b").chat_session.session.id
        local other = apps.bob.chat.sessions[other_id]
        local closing = coroutine.create(function() return instances[1]:close() end)
        assert.same({ true, "sleep" }, { coroutine.resume(closing) })
        assert.is_true(session.run.cancelled)
        assert.is_true(other.run.cancelled)
        assert.is_false(session.agent.closed)
        assert.is_true(coroutine.resume(tasks[1]))
        assert.same({ true, "sleep" }, { coroutine.resume(closing) })
        assert.is_true(coroutine.resume(tasks[2]))
        assert.same({ true, true }, { coroutine.resume(closing) })
        assert.is_true(session.agent.closed)
        assert.is_true(other.agent.closed)
        assert.is_nil(next(apps.alice.pending_runs))
    end)

    it("同一实例某个用户清理失败仍收尾其他用户的会话", function()
        open("a", 100, "alice")
        open("b", 100, "bob")
        local alice = apps.alice.chat.sessions[first().id]
        local bob = apps.bob.chat.sessions[send(nil, "任务", "b").chat_session.session.id]
        alice.run.llm_request = { cancel = function() error("取消失败") end }
        alice.agent.close = function() error("清理失败") end
        local closing = coroutine.create(function() return instances[1]:close() end)
        assert.same({ true, "sleep" }, { coroutine.resume(closing) })
        assert.is_true(alice.run.cancelled)
        assert.is_true(bob.run.cancelled)
        for _, task in ipairs(tasks) do assert.is_true(coroutine.resume(task)) end
        assert.same({ true, false }, { coroutine.resume(closing) })
        assert.is_true(bob.agent.closed)
    end)
end)
