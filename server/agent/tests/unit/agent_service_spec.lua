local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")
local error_code = require("error_code")
local cjson = require("cjson")
local enum = require("enum")
local protobuf = require("helper.protobuf")

protobuf.load("../../common/proto", "agent/schema.proto")

describe("Agent 应用服务、会话与持久化", function()
    local scope, instance, tasks, events, model, next_id, random_id, templates, template_loads, workspaces
    local apps, timers, provider, provider_unavailable, db_writes, storage_key

    before_each(function()
        tasks, events, next_id, random_id, workspaces, timers, db_writes = {}, {}, 0, 0, {}, {}, {}
        storage_key = string.rep("a", 32)
        templates, template_loads = { base = "测试基础提示", permission_judge = "测试权限提示" }, 0
        model = { text = "回答" }
        provider_unavailable = false
        provider = {
            revision = "initial",
            schema_version = 2,
            default_model_id = "p1/test",
            permission_model_id = "",
            providers = {
                {
                    id = "p1",
                    name = "默认供应商",
                    api_mode = "openai_responses",
                    base_url = "http://localhost",
                    api_key = "test",
                    reasoning_efforts = { "low", "medium", "high", "xhigh", "max" },
                    models = { { id = "test", name = "测试" }, { id = "pro", name = "Pro" } },
                },
            },
        }
        local Agent = require("class")()
        function Agent:ctor(llm_config, prompt_templates, options)
            self.messages = {}
            self.llm_config = llm_config
            self.llm = { config = llm_config }
            self.permission_config = options and options.permission_llm or nil
            self.templates = prompt_templates
            self.options = options
            self.closed = false
            self.project_loaded = false
            if model.create_fail then error("构造失败") end
        end

        function Agent:set_llm(main, permission)
            self.llm_config, self.permission_config = main, permission
            self.llm = { config = main }
        end

        function Agent:estimate_context_tokens(_, extra)
            local base = model.context_tokens or 1200
            if type(extra) == "string" and #extra > 0 then
                return base + math.ceil(#extra / 3)
            end
            return base
        end

        function Agent:close() self.closed = true end

        function Agent:chat(text, on_delta, request, on_reasoning)
            if model.reasoning and on_reasoning then
                on_reasoning(model.reasoning, "r:0:0text", false)
            end
            if model.yield then coroutine.yield("generating") end
            if request.cancelled then return nil, require("agent.run").error("llm_cancelled", "用户已取消生成") end
            on_delta("回", "1:0:0:text")
            if model.yield_after_partial then coroutine.yield("partial") end
            if request.cancelled then return nil, require("agent.run").error("llm_cancelled", "用户已取消生成") end
            if model.fail then
                return nil,
                    require("agent.run").error("llm_response_failed", "upstream failed", "server_error")
            end
            on_delta("答", "1:0:0:text")
            if model.reasoning and on_reasoning then
                on_reasoning("", "r:0:0text", true)
            end
            self.messages[#self.messages + 1] = text
            return model.text
        end

        scope = Scope.new({
            ["agent.session"] = false,
            agent = false,
            ["agent.app"] = false,
            ["agent.handler"] = false,
            ["agent.projects"] = false,
            ["agent.workspace"] = {
                valid_name = function(name) return name == "项目" end,
                existing = function(_, username, key)
                    assert(key == storage_key)
                    workspaces[#workspaces + 1] = { username = username, key = key }
                    return "/test"
                end,
                create = function(_, _, key) return "/test/" .. key end,
                binding = function(_, username, item)
                    return {
                        directory = username .. "/projects-by-id/" .. item.storage_key,
                        project_id = item.id,
                        project_name = item.display_name or item.cloud_project,
                    }
                end,
            },
            ["agent.tools.runtime"] = {
                release = function() end,
                release_all = function() end,
            },
            ["skynet.crypt"] = {
                randomkey = function()
                    random_id = random_id + 1
                    return tostring(random_id)
                end,
                hexencode = function(value) return value end,
            },
            ["agent.agent"] = Agent,
            ["agent.tools"] = false,
            ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
            ["agent.persistence"] = false,
            ["skynet.queue"] = function() return function(f, ...) return f(...) end end,
            ["agent.prompts"] = {
                load_templates = function()
                    template_loads = template_loads + 1
                    return templates
                end,
            },
            ["etc.cfg"] = TestConfig.build({
                agent = {
                    storage_limit_mib = 5120,
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    tools = { workspace_root = "/test" },
                    max_message_length = 100,
                },
            }),
            skynet = {
                localname = function(name)
                    return ({ [".app_endpoint"] = 10 })[name]
                end,
                now = function() return 100 end,
                timeout = function(_, callback) timers[#timers + 1] = callback end,
                genid = function()
                    next_id = next_id + 1
                    return next_id
                end,
                fork = function(callback) tasks[#tasks + 1] = coroutine.create(callback) end,
                error = function() end,
                sleep = function() coroutine.yield("sleep") end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, _, cmd, collection, arg1, arg2)
                    if cmd == "find_one" and collection == "app_settings" then
                        if provider_unavailable then return error_code.timeout end
                        return error_code.succ, provider
                    end
                    if cmd == "find" and collection == "settings" then
                        return error_code.succ, {
                            {
                                _id = arg1.user_id .. "/projects",
                                user_id = arg1.user_id,
                                schema_version = 1,
                                catalog = cjson.encode({
                                    records = {
                                        ["cloud/项目"] = {
                                            id = "project/" .. storage_key,
                                            cloud_project = "项目",
                                            storage_key = storage_key,
                                        },
                                    },
                                }),
                            },
                        }
                    end
                    if cmd == "find" then
                        return error_code.succ, {}
                    end
                    db_writes[#db_writes + 1] = { cmd = cmd, collection = collection, arg1 = arg1, arg2 = arg2 }
                    return error_code.succ, 1
                end,
                send = function(address, command, ...)
                    if command == "publish" then
                        local username, name, args, id = ...
                        events[#events + 1] = {
                            address = address,
                            username = username,
                            name = name,
                            args = args,
                            connection = id,
                        }
                        return error_code.succ
                    end
                    return error_code.succ
                end,
            },
        })
        require("agent.tools").discover = function() return { specs = {}, by_name = {} } end
        instance = require("agent"):new()
        instance:init()
        apps = instance.users
    end)

    after_each(function()
        if scope then scope:restore() end
    end)

    local function identity_of(name)
        return { username = name, user_id = "id-" .. name }
    end

    local function request(name, args, username)
        return instance:handle_request({ source = 10 }, identity_of(username or "alice"), name, args or {})
    end

    local function open(_, username)
        return request("AgentSnapshotReq", {}, username).snapshot
    end

    local function send(session_id, text, username, _, extra)
        local args = extra or {}
        args.session_id, args.text = session_id, text
        if not session_id or session_id == "" then args.cloud_project = args.cloud_project or "项目" end
        return request("AgentChatReq", args, username)
    end

    local function first(text, extra)
        return send(nil, text or "问题", "alice", "a", extra).chat_session.session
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
        local failed = request("AgentSnapshotReq")
        assert.is_true(failed.error.retryable)
        assert.is_nil(failed.snapshot)
        assert.is_nil(apps.alice)
        assert.equal(2, attempts)
        database.call_timeout = original
        assert.equal(error_code.succ, request("AgentSnapshotReq").ret)
    end)

    it("首次快照列出项目，首条有效消息才创建会话并绑定项目", function()
        local snapshot = open("a", "alice")
        assert.same({}, snapshot.chat_sessions)
        assert.are.equal("p1/test", snapshot.default_model_id)
        assert.are.equal("", snapshot.permission_model_id)
        assert.are.equal(100, snapshot.max_message_length)
        assert.are.equal(2, #snapshot.models)
        assert.same(snapshot, require("agent.handler").REQUEST.AgentSnapshotReq(apps.alice).snapshot)
        assert.are.equal(0, #tasks)
        assert.are.equal(0, #events)
        local created = first("第一条消息", { model_id = "p1/pro" })
        local session = apps.alice.sessions[created.id]
        assert.are.equal(require("agent.app"), getmetatable(apps.alice))
        assert.are.equal(require("agent.session"), getmetatable(session))
        assert.are.equal("项目", session:snapshot().cloud_project)
        assert.are.equal(1, #tasks)
        assert.are.equal("p1/pro", session.model_id)
        assert.are.equal(session, session.agent.options.owner)
        assert.are.equal(session, session.run.owner)
        assert.are.equal(2, #created.messages)
        assert.are.equal("第一条消息", created.title)
        assert.are.equal(1, created.revision)
        assert.are.equal(1, #events)
        assert.are.equal("AgentSessionUpdatedNtf", events[1].name)
        assert.are.equal(created.id, events[1].args.chat_session.session.id)
    end)

    it("同一服务的会话共享工具注册表，已绑定的项目不能更换", function()
        open("a", "alice")
        local session = apps.alice.sessions[first("启动任务").id]
        open("b", "bob")
        assert.are.equal(session.agent.options.tool_registry, apps.bob.tool_registry)
        assert.is_table(apps.bob.tool_registry)
        local refused = send(session.id, "切换", "alice", "a", { cloud_project = "另一个" })
        assert.are.equal(error_code.invalid_param, refused.ret)
    end)

    it("服务初始化加载一次模板，各会话共享启动快照与项目规则上限", function()
        assert.are.equal(1, template_loads)
        open("a", "alice")
        open("b", "bob")
        first("一")
        first("二")
        assert.are.equal(1, template_loads)
        for _, session in pairs(apps.alice.sessions) do
            assert.are.equal(templates, session.agent.templates)
            assert.are.equal(32768, session.agent.options.project_instructions_max_bytes)
        end
    end)

    it("首发拒绝无效文本、模型与重试组合，不生成会话工作区或任务", function()
        open("a", "alice")
        workspaces = {}
        for _, args in ipairs({
            {}, { text = "缺少项目" }, { text = "无效项目", cloud_project = "不存在" },
            { text = "" }, { text = string.rep("x", 101) }, { text = "\255" },
            { text = "问题", model_id = "unknown" },
        }) do
            local response = request("AgentChatReq", args)
            assert.are.equal(error_code.invalid_param, response.ret)
        end
        assert.same({}, apps.alice:snapshot().chat_sessions)
        assert.are.equal(0, #tasks)
        assert.is_nil(next(apps.alice.pending_runs))
        assert.are.equal(error_code.fail, send("unknown", "有效文本").ret)
    end)

    it("模型配置与 Agent 构造失败不登记会话，修复后首发可成功", function()
        open("a", "alice")
        local saved = provider
        provider = nil
        assert.are.equal("Agent 管理员尚未配置模型服务", send(nil, "问题").error.message)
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
        open("a", "alice")
        model.yield = true
        local created = first("任务", { model_id = "p1/pro" })
        local user = apps.alice
        local session = user.sessions[created.id]
        assert.are.equal("pro", session.agent.options.permission_llm.model)
        assert.is_true(coroutine.resume(tasks[1]))
        local run = session.run
        local switched = request("AgentSessionModelSetReq", { session_id = session.id, model_id = "p1/test" })
        assert.are.equal(error_code.succ, switched.ret)
        assert.are.equal("p1/test", switched.chat_session.model_id)
        assert.are.equal("p1/test", switched.chat_session.permission_model_id)
        assert.are.equal(run, session.run)
        assert.are.equal("test", session.agent.llm_config.model)
        provider.permission_model_id = "p1/pro"
        request("AgentSessionModelSetReq", { session_id = session.id, model_id = "p1/test" })
        assert.are.equal("pro", session.agent.permission_config.model)
        assert.are.equal("p1/pro", user:snapshot().permission_model_id)
        local denied = request("AgentSessionModelSetReq", { session_id = session.id, model_id = "unknown" })
        assert.are.equal(error_code.invalid_param, denied.ret)
        assert.are.equal("p1/test", session.model_id)
        assert.are.equal(error_code.fail, request("AgentSessionModelSetReq", {
            session_id = "unknown", model_id = "p1/pro",
        }).ret)
        assert.is_true(coroutine.resume(tasks[1]))
    end)

    it("首次直接查历史会加载模型配置，读库失败后可重试", function()
        local app = require("agent.app"):new(identity_of("alice"), 10, templates, {})
        local saved = require("agent.session"):new(app, "p1/test", "saved")
        app.sessions[saved.id] = saved
        local function history()
            return app:handle_request("AgentSessionHistoryReq", { session_id = saved.id })
        end
        provider_unavailable = true
        local failed = history()
        assert.are.equal(error_code.call_fail, failed.ret)
        assert.is_true(failed.error.retryable)
        provider_unavailable = false
        local loaded = history()
        assert.are.equal(error_code.succ, loaded.ret)
        assert.are.equal("p1/test", loaded.chat_session.model_id)
        assert.is_nil(loaded.chat_session.recovery_notice)
    end)

    it("模型服务配置读取失败时返回可重试错误，历史分页沿用已读取的配置", function()
        open("a", "alice")
        local created = first("首轮")
        assert.is_true(coroutine.resume(tasks[1]))
        provider_unavailable = true
        for _, name in ipairs({ "AgentSnapshotReq", "AgentChatReq" }) do
            local args = name == "AgentChatReq" and { session_id = created.id, text = "继续" } or {}
            local response = request(name, args)
            assert.are.equal(error_code.call_fail, response.ret)
            assert.are.equal("模型服务配置读取失败，请重试", response.error.message)
            assert.is_true(response.error.retryable)
        end
        local history = request("AgentSessionHistoryReq", { session_id = created.id })
        assert.are.equal(error_code.succ, history.ret)
        assert.is_nil(history.chat_session.recovery_notice)
        provider_unavailable = false
        assert.are.equal(error_code.succ, send(created.id, "继续").ret)
    end)

    it("下轮发送时按新的配置版本重建主模型和独立权限模型", function()
        open("a", "alice")
        local created = first("首轮")
        local session = apps.alice.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        provider.revision = "second"
        provider.providers[1].api_key = "rotated"
        provider.permission_model_id = "p1/pro"
        assert.are.equal(error_code.succ, send(created.id, "继续").ret)
        assert.are.equal("test", session.agent.llm_config.model)
        assert.are.equal("pro", session.agent.permission_config.model)
        assert.are.equal("rotated", session.agent.llm_config.api_key)
        assert.are.equal("rotated", session.agent.permission_config.api_key)
        assert.are.equal("second", session.provider_revision)
    end)

    it("离线任务继续完成，快照与模型上下文均恢复", function()
        open("a", "alice")
        local created = first()
        assert.are.equal(enum.message_status.streaming, created.messages[2].status)
        assert.is_true(coroutine.resume(tasks[1]))
        local restored = open("b", "alice")
        assert.same({}, restored.chat_sessions[1].session.messages)
        local session = apps.alice.sessions[created.id]
        assert.same({ "问题" }, session.agent.messages)
        assert.are.equal(enum.message_status.completed, session.messages[2].status)
        assert.are.equal("回答", session.messages[2].content)
    end)

    it("应用只接受本节点入口绑定的身份，并隔离不同用户", function()
        local identity = identity_of("alice")
        local function snapshot(source, user)
            return instance:handle_request({ source = source }, user, "AgentSnapshotReq", {})
        end
        assert.has_error(function() snapshot(11, identity) end)
        assert.is_nil(apps.alice)
        assert.are.equal(error_code.succ, snapshot(10, identity).ret)
        assert.has_error(function() snapshot(10, { username = "alice", user_id = "other" }) end)
        local bob = identity_of("bob")
        assert.are.equal(error_code.succ, snapshot(10, bob).ret)
        local created = send(nil, "共享", "alice", "a").chat_session.session
        assert.are.equal(error_code.fail, send(created.id, "越权", "bob", "a").ret)
        assert.is_nil(instance.commands.disconnect)
        assert.is_nil(apps.alice.connections)
    end)

    it("同会话串行，不同会话并行，任一端可取消且终态保留已收到的思考与正文", function()
        open("a", "alice")
        open("b", "alice")
        model.reasoning = "已思考片段"
        model.yield_after_partial = true
        local first_id = first("一").id
        local steered = send(first_id, "插话")
        assert.are.equal(error_code.succ, steered.ret)
        assert.are.equal(1, #steered.chat_session.session.pending_steers)
        assert.are.equal("插话", steered.chat_session.session.pending_steers[1].text)
        assert.are.equal(1, #tasks)
        local second_id = first("二").id
        assert.are.equal(2, #tasks)
        local user = apps.alice
        local run = user.sessions[first_id].run
        assert.is_true(coroutine.resume(tasks[1]))
        model.reasoning, model.yield_after_partial = nil, nil
        request("AgentMessageCancelReq", { session_id = first_id, run_id = run.id }, "alice", "b")
        assert.is_true(run.cancelled)
        assert.are.equal(0, #run.pending_steers)
        assert.are.equal(run, user.sessions[first_id].run)
        assert.is_true(coroutine.resume(tasks[1]))
        assert.is_nil(user.sessions[first_id].run)
        local cancelled_msg = user.sessions[first_id].messages[2]
        assert.are.equal(enum.message_status.cancelled, cancelled_msg.status)
        assert.are.equal("回", cancelled_msg.content)
        assert.are.equal("已思考片段", cancelled_msg.reasoning[1].text)
        assert.are.equal("cancelled", cancelled_msg.reasoning[1].status)
        -- 验证流式中间未落盘 block，且终态 finish 一次写入保留思考与正文。
        local finish_doc
        for _, w in ipairs(db_writes) do
            if w.cmd == "append_once" and w.collection == "history" then
                assert.are_not.equal("block", w.arg1.kind)
                if w.arg1.session_id == first_id and w.arg1.kind == "finish" then
                    finish_doc = cjson.decode(w.arg1.payload)
                end
            end
        end
        assert.is_table(finish_doc)
        assert.are.equal("回", finish_doc.content)
        assert.are.equal("已思考片段", finish_doc.reasoning[1].text)
        assert.are.equal("cancelled", finish_doc.reasoning[1].status)
        assert.are.equal("回", finish_doc.replies[1].text)
        assert.is_true(coroutine.resume(tasks[2]))
        assert.are.equal(enum.message_status.completed, user.sessions[second_id].messages[2].status)
        send(first_id, "三")
        assert.are.equal(3, #tasks)
    end)

    it("日志只输出结构化错误码和已校验的供应商错误码，隐藏未知正文", function()
        local Run = require("agent.run")
        local run = Run:new()
        run.session_id, run.id = "session-id", "run-id"
        local logged
        require("log").info = function(service_name, method, format, ...)
            assert.are.equal("agent.session", service_name)
            assert.are.equal("run", method)
            logged = string.format(format, ...)
        end
        for _, item in ipairs({
            { Run.error("llm_http_429", "Bearer secret", "rate_limit_exceeded"), "llm_http_429 rate_limit_exceeded" },
            { Run.error("llm_http_401", "api-private-key\n伪造的下一行", "unknown_code"), "llm_http_401" },
            { Run.error("llm_response_incomplete", "detail", "max_output_tokens"), "llm_response_incomplete max_output_tokens" },
            { Run.error("llm_timeout", "LLM 请求超时"), "llm_timeout" },
            { Run.error("db_write_unconfirmed", "数据库写入未确认"), "db_write_unconfirmed" },
            { "未知供应商返回的对话或补丁正文", "unclassified_error" },
            { nil, "missing_error" },
        }) do
            run:log_failure("request_model", item[1])
            assert.are.equal("session=session-id run=run-id stage=request_model reason=" .. item[2], logged)
        end
    end)

    it("失败历史与错误状态保留，重试以原文新起一轮且不污染上下文", function()
        open("a", "alice")
        model.fail = true
        local created = first()
        local session = apps.alice.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        local failed_id, message_id = session.messages[2].run_id, session.messages[2].id
        assert.are.equal(enum.message_status.failed, session.messages[2].status)
        assert.same({}, session.agent.messages)
        model.fail = false
        local retried = send(session.id, "问题", "alice", "a")
        assert.are.equal(error_code.succ, retried.ret)
        assert.are.equal(4, #session.messages)
        assert.are.equal(message_id, session.messages[2].id)
        assert.are.equal(enum.message_status.failed, session.messages[2].status)
        assert.are_not.equal(message_id, session.messages[4].id)
        assert.are_not.equal(failed_id, session.messages[4].run_id)
        assert.is_true(coroutine.resume(tasks[2]))
        assert.are.equal(enum.message_status.completed, session.messages[4].status)
        assert.same({ "问题" }, session.agent.messages)
    end)

    it("连续生成只推送合并增量，快照、工具与取消均保持版本顺序", function()
        open("a", "alice")
        local created = first()
        local session = apps.alice.sessions[created.id]
        local run, count = session.run, #events
        for _ = 1, 100 do session:_on_delta(run, "字", 1) end
        assert.are.equal(count, #events)
        timers[1]()
        local text = string.rep("字", 100)
        assert.are.equal(text, events[#events].args.delta)
        assert.are.equal(count + 1, #events)
        session:_on_delta(run, "尾", 1)
        local page = session:snapshot().session
        assert.are.equal(text .. "尾", page.messages[2].content)
        assert.are.equal(page.revision, events[#events].args.revision)
        local block = { id = "b", run_id = run.id, position = 2, status = "streaming" }
        session:_on_reasoning(run, block, "先")
        session:_on_reasoning(run, block, "想")
        session:_on_tool_update(run.message_id, { id = "t", run_id = run.id, status = "running" })
        assert.are.equal("先想", events[#events - 1].args.block.text)
        assert.are.equal(page.revision + 2, events[#events].args.revision)
        session:_on_delta(run, "末", 3)
        session:cancel_run({ run_id = run.id })
        assert.are.equal("末", events[#events - 1].args.delta)
        assert.is_true(events[#events].args.chat_session.session.cancelling)
        count = #events
        for _, fire in ipairs(timers) do fire() end
        assert.are.equal(count, #events)
    end)

    it("原轮次完成后的工具更新仍定位原消息并复制通知快照", function()
        open("a", "alice")
        local created = first()
        local session = apps.alice.sessions[created.id]
        local run = session.run
        local record = { id = "tool", name = "exec_command", status = "running", output = "初始", run_id = run.id }
        run.assistant.tool_calls = { record }
        assert.is_true(coroutine.resume(tasks[1]))
        send(session.id, "下一轮")
        local current = session.run
        local revision = session.revision
        session:_on_tool_update(run.message_id, record)
        local update = events[#events].args
        assert.are.equal("AgentToolUpdatedNtf", events[#events].name)
        assert.are.equal(run.message_id, update.message_id)
        assert.are.equal(revision + 1, update.revision)
        assert.are.equal(current, session.run)
        record.output = "终态"
        assert.are.equal("初始", update.tool.output)
        session:_on_reasoning(run, { id = "thinking", text = "全部", status = "completed" }, "新增")
        assert.are.equal("AgentReasoningDeltaNtf", events[#events].name)
        assert.are.equal("新增", events[#events].args.block.text)
    end)

    it("从 sessions 集合直接恢复列表，从终态 finish 恢复思考、工具与回答", function()
        open("a", "alice")
        local created = first()
        local app = apps.alice
        local session = app.sessions[created.id]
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
                payload = cjson.encode(payload),
            }
        end

        append("ask", {
            text = "问题",
            user_message = "question",
            message = "answer",
            model_id = "p1/test",
            cloud_project = "项目",
        })
        append("response",
            { items = { { role = "user", content = "问题" }, call }, calls = { call }, tool_position = 2, text = "" })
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
            },
        })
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
                patch_diffs = { { path = "notes.md", operation = "update", unified_diff = diff } },
            },
        })
        append("response", {
            items = { { role = "assistant", content = "答复" } },
            calls = {},
            text = "答复",
        })
        append("finish", {
            status = enum.message_status.completed,
            content = "答复",
            reasoning = {
                { id = "main", run_id = run, model_id = "p1/test", text = "主助手分析", status = "completed", position = 1 },
                { id = "verify-thought", run_id = run, model_id = "p1/test", text = "核对结果", status = "completed", position = 3 },
            },
            replies = {
                { position = 6, text = "复" },
                { position = 5, text = "答" },
            },
        })
        local healed_meta
        require("rpc").call_timeout = function(_, _, command, collection, _, fields)
            if command == "find_one" and collection == "sessions" then
                return error_code.succ, nil
            end
            if command == "store_fields" and collection == "sessions" then
                healed_meta = fields
                return error_code.succ, 1
            end
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = rows }
        end
        require("agent.persistence").reload(app, session)
        local restored = app.sessions[session.id]
        local answer = restored.messages[2]
        assert.are.equal(#rows, restored.sequence)
        assert.is_false(restored.read_only)
        assert.is_true(restored.project_loaded)
        assert.are.equal(1, healed_meta.schema_version)
        assert.are.equal("项目", healed_meta.cloud_project)
        assert.are.equal("p1/test", healed_meta.model_id)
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

        -- 首轮仅写入 ask 即崩溃恢复时，project_loaded 保持 false，避免后续永久漏读 AGENTS.md。
        local ask_only = { rows[1] }
        require("rpc").call_timeout = function(_, _, command, collection)
            if command == "find_one" and collection == "sessions" then return error_code.succ, nil end
            if command == "store_fields" and collection == "sessions" then return error_code.succ, 1 end
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = ask_only }
        end
        require("agent.persistence").reload(app, restored)
        local crash_restored = app.sessions[session.id]
        assert.is_false(crash_restored.project_loaded)
        crash_restored:open_agent()
        assert.is_false(crash_restored.agent.project_loaded)
    end)

    it("模型切换、结束与删除会话维护完整元数据，且删除未加载会话不重放历史", function()
        open("a", "alice")
        local created = first("元数据测试")
        local session = apps.alice.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))

        -- finish 写入的 sessions 元数据必须包含完整核心字段。
        local last_meta
        for _, write in ipairs(db_writes) do
            if write.cmd == "store_fields" and write.collection == "sessions" then
                last_meta = write.arg2
            end
        end
        assert.are.equal(1, last_meta.schema_version)
        assert.are.equal("项目", last_meta.cloud_project)
        assert.are.equal("p1/test", last_meta.model_id)

        -- 未加载会话执行删除时直接删库，不触发 find_page 历史重放。
        session.unloaded = true
        local orig_call = require("rpc").call_timeout
        local find_page_called = false
        require("rpc").call_timeout = function(timeout, addr, cmd, collection, arg1, arg2)
            if cmd == "find_page" then find_page_called = true end
            return orig_call(timeout, addr, cmd, collection, arg1, arg2)
        end
        local deleted = request("AgentSessionDeleteReq", { session_id = created.id })
        require("rpc").call_timeout = orig_call
        assert.are.equal(error_code.succ, deleted.ret)
        assert.is_false(find_page_called)
    end)

    it("模型配置读取让出期间服务进入关闭时拒绝启动新任务", function()
        open("a", "alice")
        local orig_call = require("rpc").call_timeout
        require("rpc").call_timeout = function(timeout, addr, cmd, collection, arg1, arg2)
            if cmd == "find_one" and collection == "app_settings" then
                instance:close()
            end
            return orig_call(timeout, addr, cmd, collection, arg1, arg2)
        end
        local res = send(nil, "关服竞态")
        require("rpc").call_timeout = orig_call
        assert.are.equal(error_code.server_busy, res.ret)
        assert.are.equal(0, #tasks)
    end)

    it("192 KiB 单帧硬预算：多工具超大展示副本裁剪并标记，通知超限时自动降级为最近 1 条", function()
        open("a", "alice")
        local created = first("预算检查")
        local session = apps.alice.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        local huge_output = string.rep("输出内容", 12000)
        local huge_diff = "@@ -1,1 +1,1 @@\n+" .. string.rep("d", 20000) .. "\n"
        local tool_calls = {}
        for i = 1, 10 do
            tool_calls[i] = {
                id = "tool-" .. i,
                name = "apply_patch",
                arguments = '{"patch":"' .. string.rep("a", 20000) .. '"}',
                status = "completed",
                output = huge_output,
                run_id = "r1",
                position = i,
                patch_diffs = { { path = "f" .. i .. ".lua", operation = "update", unified_diff = huge_diff } },
            }
        end
        local huge_msg = {
            id = "m-big",
            role = 2,
            content = string.rep("正文", 10000),
            created_at = 1000,
            status = enum.message_status.completed,
            run_id = "r1",
            tool_calls = tool_calls,
            reasoning = {
                { id = "reason-1", run_id = "r1", model_id = "test", text = string.rep("思", 20000), status = "completed", position = 1 },
            },
            replies = { { position = 11, text = string.rep("正文", 10000) } },
        }
        local original_copy = table.deep_copy(huge_msg)
        local fitted, size = require("agent.session").fit_message(huge_msg)
        assert.is_true(size <= 192 * 1024, "单条消息超 192 KiB: " .. tostring(size))
        -- 原对象与模型上下文绝不被修改。
        assert.are.same(original_copy, huge_msg)
        assert.is_true(fitted.tool_calls[1].patch_diff_omitted or fitted.tool_calls[1].truncated)

        -- 构造最近两条合计超 192 KiB 的消息，验证 snapshot() 自动降级为仅携带最近 1 条。
        session.messages = {
            {
                id = "m-prev",
                role = 2,
                content = string.rep("P", 120 * 1024),
                created_at = 1000,
                status = enum.message_status.completed,
            },
            {
                id = "m-last",
                role = 2,
                content = string.rep("L", 120 * 1024),
                created_at = 2000,
                status = enum.message_status.completed,
            },
        }
        local recent = session:snapshot()
        assert.are.equal(1, #recent.session.messages)
        assert.are.equal("m-last", recent.session.messages[1].id)
        assert.are.equal(1, recent.session.message_start)
        assert.is_true(#protobuf.encode("skynet.agent.v1.ChatSession", recent) <= 192 * 1024 + 2048)

        -- 历史分页按 192 KiB 切页，每页编码后均 ≤ 192 KiB。
        local page1 = session:history(0).chat_session.session
        assert.are.equal(1, #page1.messages)
        assert.are.equal("m-last", page1.messages[1].id)
        assert.are.equal(1, page1.message_start)
        local page2 = session:history(1).chat_session.session
        assert.are.equal(1, #page2.messages)
        assert.are.equal("m-prev", page2.messages[1].id)
        assert.are.equal(0, page2.message_start)
    end)

    it("取消已结束任务幂等，空 ID 无效，不存在会话失败", function()
        open("a", "alice")
        local created = first()
        assert.is_true(coroutine.resume(tasks[1]))
        assert.are.equal(error_code.succ, request("AgentMessageCancelReq", {
            session_id = created.id, run_id = created.run_id,
        }).ret)
        assert.are.equal(error_code.invalid_param, request("AgentMessageCancelReq", {
            session_id = created.id, run_id = "",
        }).ret)
        assert.are.equal(error_code.fail, request("AgentMessageCancelReq", {
            session_id = "unknown", run_id = created.run_id,
        }).ret)
    end)

    it("关闭时取消并等待所有请求，再关闭会话资源", function()
        open("a", "alice")
        local created = first()
        local session = apps.alice.sessions[created.id]
        open("b", "bob")
        local other_id = send(nil, "第二个用户", "bob", "b").chat_session.session.id
        local other = apps.bob.sessions[other_id]
        local closing = coroutine.create(function() return instance:close() end)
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
        open("a", "alice")
        open("b", "bob")
        local alice = apps.alice.sessions[first().id]
        local bob = apps.bob.sessions[send(nil, "任务", "bob", "b").chat_session.session.id]
        alice.run.llm_request = { cancel = function() error("取消失败") end }
        alice.agent.close = function() error("清理失败") end
        local closing = coroutine.create(function() return instance:close() end)
        assert.same({ true, "sleep" }, { coroutine.resume(closing) })
        assert.is_true(alice.run.cancelled)
        assert.is_true(bob.run.cancelled)
        for _, task in ipairs(tasks) do assert.is_true(coroutine.resume(task)) end
        assert.same({ true, false }, { coroutine.resume(closing) })
        assert.is_true(bob.agent.closed)
    end)

    it("大量项目与会话按 192 KiB 真实编码预算分页，单页不超 256 KiB 且游标不重不漏", function()
        local AgentSession = require("agent.session")
        open("a", "alice")
        local user = apps.alice
        local expected_projects, expected_sessions = {}, {}
        for i = 1, 300 do
            local key = string.format("%032x", i)
            local name = string.format("云端项目-%03d-%s", i, string.rep("目", 40))
            local id = "project/" .. key
            user.project_catalog.records["cloud/" .. name] = {
                id = id,
                cloud_project = name,
                display_name = name,
                storage_key = storage_key,
            }
            expected_projects[id] = true
        end
        for i = 1, 1400 do
            local id = string.format("session-%06d-%s", i, string.rep("x", 24))
            local s = AgentSession:new(user, "test", id, "项目")
            s.title = string.format("长期会话标题 %04d %s", i, string.rep("话", 18))
            s.updated_at = 1700000000000 + i
            user.sessions[id] = s
            user.session_order[#user.session_order + 1] = id
            expected_sessions[id] = true
        end

        local seen_projects, seen_sessions = {}, {}
        local cursor, pages = "", 0
        while true do
            pages = pages + 1
            local res = request("AgentSnapshotReq", cursor ~= "" and { cursor = cursor } or {})
            assert.are.equal(error_code.succ, res.ret)
            local encoded = protobuf.encode("skynet.agent.v1.AgentSnapshotRes", res)
            assert.is_true(#encoded <= 200 * 1024, "分页响应字节过大: " .. tostring(#encoded))
            if pages == 1 then
                assert.is_true(#res.snapshot.models > 0)
                assert.are.equal(100, res.snapshot.max_message_length)
            else
                assert.are.equal(0, #(res.snapshot.models or {}))
                assert.are.equal(0, res.snapshot.max_message_length or 0)
            end
            for _, p in ipairs(res.snapshot.projects or {}) do
                assert.is_nil(seen_projects[p.id])
                seen_projects[p.id] = true
            end
            for _, chat in ipairs(res.snapshot.chat_sessions or {}) do
                assert.is_nil(seen_sessions[chat.session.id])
                seen_sessions[chat.session.id] = true
            end
            local next_cursor = res.snapshot.next_cursor or ""
            if next_cursor == "" then break end
            assert.are_not.equal(cursor, next_cursor)
            cursor = next_cursor
            assert.is_true(pages < 20, "分页次数异常")
        end

        assert.is_true(pages >= 2)
        for id in pairs(expected_projects) do assert.is_true(seen_projects[id]) end
        for id in pairs(expected_sessions) do assert.is_true(seen_sessions[id]) end

        local bad = request("AgentSnapshotReq", { cursor = "invalid-cursor" })
        assert.are.equal(error_code.invalid_param, bad.ret)
    end)

    it("压缩中途取消移除未落盘的 running 标记，不残留压缩状态且内存与回放一致", function()
        open("a", "alice")
        model.yield = true
        local orig_chat = require("agent.agent").chat
        require("agent.agent").chat = function(self, _, _, req)
            local block = req.owner:begin_compaction(req, 90000)
            assert.are.equal("running", block.status)
            assert.are.equal(1, #req.assistant.compactions)
            coroutine.yield("compacting")
            if req.cancelled then
                return nil, require("agent.run").error("llm_cancelled", "用户已取消生成")
            end
            return "不会到达"
        end
        local created = first()
        local app = apps.alice
        local session = app.sessions[created.id]
        local run_id = session.run.id
        -- 推进协程进入压缩阶段并停在 yield。
        local task = tasks[#tasks]
        local ok_step, tag = coroutine.resume(task)
        assert.is_true(ok_step)
        assert.are.equal("compacting", tag)

        -- 压缩开始时已通过 AgentSessionUpdatedNtf 推送 running 状态。
        local running_ntf = events[#events].args.chat_session.session.messages[2]
        assert.are.equal(1, #running_ntf.compactions)
        assert.are.equal("running", running_ntf.compactions[1].status)
        assert.are.equal(90000, running_ntf.compactions[1].before_tokens)

        assert.are.equal(error_code.succ,
            request("AgentMessageCancelReq", { session_id = created.id, run_id = run_id }).ret)
        local ok_done = coroutine.resume(task)
        assert.is_true(ok_done)
        require("agent.agent").chat = orig_chat

        local final_msg = session.messages[2]
        assert.are.equal(enum.message_status.cancelled, final_msg.status)
        assert.are.equal(0, #final_msg.compactions)
        for _, write in ipairs(db_writes) do
            if write.cmd == "append_once" and type(write.arg1) == "table" then
                assert.are_not.equal("compaction", write.arg1.kind)
            end
        end
    end)

    it("从轮开始、首步应急与一轮两次压缩记录恢复会话，不变只读且上下文逐字节一致", function()
        open("a", "alice")
        local created = first()
        local app = apps.alice
        local session = app.sessions[created.id]
        local run1 = "run-1"
        local run2 = "run-2"
        local call = { type = "function_call", call_id = "tool-c", name = "read_file", arguments = "{}" }
        local rows = {}
        local function append(kind, run_id, payload)
            local seq = #rows + 1
            payload.run = run_id
            rows[seq] = {
                _id = app.identity.user_id .. "/" .. session.id .. "/" .. seq,
                user_id = app.identity.user_id,
                session_id = session.id,
                seq = seq,
                schema_version = 1,
                kind = kind,
                payload = cjson.encode(payload),
            }
        end

        local project_rule = { role = "user", source = "project", content = "AGENTS 规则" }
        local summary_1 = {
            role = "user",
            source = "compaction",
            content =
            "<conversation_summary>摘要1</conversation_summary>"
        }
        local summary_2 = {
            role = "user",
            source = "compaction",
            content =
            "<conversation_summary>摘要2</conversation_summary>"
        }
        local tool_output_json = cjson.encode({ ok = true, output = "文件内容" })

        -- 第 1 轮完成建立基础上下文。
        append("ask", run1, {
            text = "问题一",
            user_message = "u1",
            message = "a1",
            model_id = "p1/test",
            cloud_project = "项目",
        })
        append("response", run1, {
            items = { project_rule, { role = "user", source = "user", content = "问题一" }, { role = "assistant", source = "model", content = "答复一" } },
            calls = {},
            text = "答复一",
        })
        append("finish", run1, { status = enum.message_status.completed, content = "答复一" })

        -- 第 2 轮：先经历首步/轮开始压缩（不含「问题二」），再调工具，再经历轮中第二次压缩，最后完成。
        append("ask", run2, {
            text = "问题二",
            user_message = "u2",
            message = "a2",
            model_id = "p1/test",
            cloud_project = "项目",
        })
        append("compaction", run2, {
            position = 1,
            status = "completed",
            before_tokens = 120000,
            after_tokens = 25000,
            context = { project_rule, { role = "user", source = "user", content = "问题一" }, summary_1, { role = "assistant", source = "model", content = "答复一" } },
        })
        append("response", run2, {
            items = { { role = "user", source = "user", content = "问题二" }, call },
            calls = { call },
            tool_position = 2,
            text = "",
        })
        append("result", run2, {
            id = call.call_id,
            result = { ok = true, output = "文件内容" },
            tool = { id = call.call_id, name = call.name, arguments = call.arguments, status = "completed", run_id = run2 },
        })
        local mid_context = {
            project_rule,
            { role = "user", source = "user", content = "问题二" },
            summary_2,
            call,
            { type = "function_call_output", call_id = call.call_id, output = tool_output_json, source = "tool" },
        }
        append("compaction", run2, {
            position = 3,
            status = "completed",
            before_tokens = 115000,
            after_tokens = 30000,
            context = mid_context,
        })
        append("compaction", run2, {
            position = 4,
            status = "failed",
            before_tokens = 118000,
            after_tokens = 0,
        })
        local final_reply = { role = "assistant", source = "model", content = "问题二完成" }
        append("response", run2, {
            items = { final_reply },
            calls = {},
            text = "问题二完成",
        })
        append("finish", run2, {
            status = enum.message_status.completed,
            content = "问题二完成",
            replies = { { position = 5, text = "问题二完成" } },
        })

        require("rpc").call_timeout = function(_, _, command, collection)
            if command == "find_one" and collection == "sessions" then return error_code.succ, nil end
            if command == "store_fields" and collection == "sessions" then return error_code.succ, 1 end
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = rows }
        end
        require("agent.persistence").reload(app, session)

        local restored = app.sessions[session.id]
        assert.is_false(restored.read_only)
        assert.is_true(restored.project_loaded)
        local answer2 = restored.messages[4]
        assert.are.equal(enum.message_status.completed, answer2.status)
        assert.are.same({
            { position = 1, status = "completed", before_tokens = 120000, after_tokens = 25000 },
            { position = 3, status = "completed", before_tokens = 115000, after_tokens = 30000 },
            { position = 4, status = "failed",    before_tokens = 118000, after_tokens = 0 },
        }, answer2.compactions)

        local expected_context = table.deep_copy(mid_context)
        expected_context[#expected_context + 1] = final_reply
        assert.are.same(expected_context, restored.saved_context)

        -- 验证 protobuf 编码包含 compactions 且可被快照正常序列化。
        local snap = restored:snapshot()
        local encoded = protobuf.encode("skynet.agent.v1.ChatSession", snap)
        local decoded = protobuf.decode("skynet.agent.v1.ChatSession", encoded)
        assert.are.equal(3, #decoded.session.messages[2].compactions)
        assert.are.equal(120000, decoded.session.messages[2].compactions[1].before_tokens)
        assert.are.equal(25000, decoded.session.messages[2].compactions[1].after_tokens)
        assert.are.equal("failed", decoded.session.messages[2].compactions[3].status)
    end)

    it("仅落盘 completed 压缩记录而后续主请求失败时，重启恢复后 project_loaded 仍为 true；写库失败时移除 running 标记", function()
        open("a", "alice")
        local created = first()
        local app = apps.alice
        local session = app.sessions[created.id]

        -- 1. 压缩写库失败（db_write_unconfirmed）时，finish 清理 running 标记且会话标记 storage_failed。
        local orig_chat = require("agent.agent").chat
        local orig_call = require("rpc").call_timeout
        require("agent.agent").chat = function(self, _, _, req)
            local block = req.owner:begin_compaction(req, 88000)
            req.owner:finish_compaction(req, block, "completed", 22000, {
                { role = "user", source = "compaction", content = "<conversation_summary>s</conversation_summary>" },
            })
            return "不会到达"
        end
        require("rpc").call_timeout = function(timeout, addr, cmd, collection, arg1, arg2)
            if cmd == "append_once" and type(arg1) == "table" and arg1.kind == "compaction" then
                return error_code.timeout
            end
            return orig_call(timeout, addr, cmd, collection, arg1, arg2)
        end
        local s2 = first("触发写库失败")
        local session2 = app.sessions[s2.id]
        local task2 = tasks[#tasks]
        assert.is_true(coroutine.resume(task2))
        require("agent.agent").chat = orig_chat
        require("rpc").call_timeout = orig_call

        assert.is_true(session2.storage_failed)
        assert.are.equal(enum.message_status.failed, session2.messages[2].status)
        assert.are.equal(0, #(session2.messages[2].compactions or {}))

        -- 2. 首轮崩溃后第二轮完成压缩落盘、主请求失败（全会话无 response）：重启回放 project_loaded 仍为 true。
        local rows = {}
        local function append(kind, run_id, payload)
            local seq = #rows + 1
            payload.run = run_id
            rows[seq] = {
                _id = app.identity.user_id .. "/" .. session.id .. "/" .. seq,
                user_id = app.identity.user_id,
                session_id = session.id,
                seq = seq,
                schema_version = 1,
                kind = kind,
                payload = cjson.encode(payload),
            }
        end
        append("ask", "r1", {
            text = "崩溃提问",
            user_message = "u1",
            message = "a1",
            model_id = "p1/test",
            cloud_project = "项目",
        })
        append("ask", "r2", {
            text = "恢复后提问",
            user_message = "u2",
            message = "a2",
            model_id = "p1/test",
            cloud_project = "项目",
        })
        append("compaction", "r2", {
            position = 1,
            status = "completed",
            before_tokens = 50000,
            after_tokens = 12000,
            context = {
                { role = "user", source = "project", content = "AGENTS 规则" },
                { role = "user", source = "user", content = "崩溃提问" },
                { role = "user", source = "compaction", content = "<conversation_summary>摘要</conversation_summary>" },
            },
        })
        append("finish", "r2", { status = enum.message_status.failed, content = "", error = { message = "网络错误" } })
        require("rpc").call_timeout = function(_, _, command, collection)
            if command == "find_one" and collection == "sessions" then return error_code.succ, nil end
            if command == "store_fields" and collection == "sessions" then return error_code.succ, 1 end
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = rows }
        end
        require("agent.persistence").reload(app, session)
        local restored = app.sessions[session.id]
        assert.is_false(restored.read_only)
        assert.is_true(restored.project_loaded)
        assert.are.equal("project", restored.saved_context[1].source)
    end)

    it("支持默认及会话级思考深度设置、跨供应商对齐、上下文占比下发与持久化恢复", function()
        provider.providers = {
            {
                id = "p1",
                name = "全档供应商",
                api_mode = "openai_responses",
                base_url = "http://localhost",
                api_key = "test",
                reasoning_efforts = { "low", "medium", "high", "xhigh", "max" },
                models = {
                    { id = "test", name = "测试", context_window = 100000 },
                },
            },
            {
                id = "p2",
                name = "两档供应商",
                api_mode = "openai_responses",
                base_url = "http://localhost",
                api_key = "test2",
                reasoning_efforts = { "low", "high" },
                models = {
                    { id = "pro", name = "Pro", context_window = 200000 },
                },
            },
            {
                id = "p3",
                name = "普通供应商",
                api_mode = "openai_responses",
                base_url = "http://localhost",
                api_key = "test3",
                reasoning_efforts = {},
                models = {
                    { id = "plain", name = "普通", context_window = 64000 },
                },
            },
        }
        provider.default_model_id = "p1/test"
        open("a", "alice")
        local snap = request("AgentSnapshotReq", {}).snapshot
        assert.are.equal("medium", snap.default_reasoning_effort)
        assert.are.equal(128000, snap.default_context_window)

        -- 更新个人默认思考深度为 max，再切到仅支持 low/high 的 p2/pro 自动对齐到 high。
        local pref_max = request("AgentPreferenceSetReq", { reasoning_effort = "max" })
        assert.are.equal(error_code.succ, pref_max.ret)
        assert.are.equal("p1/test", pref_max.model_id)
        assert.are.equal("max", pref_max.reasoning_effort)

        local pref_bad = request("AgentPreferenceSetReq", { model_id = "p2/pro", reasoning_effort = "invalid" })
        assert.are.equal(error_code.invalid_param, pref_bad.ret)

        local pref_pro = request("AgentPreferenceSetReq", { model_id = "p2/pro" })
        assert.are.equal(error_code.succ, pref_pro.ret)
        assert.are.equal("p2/pro", pref_pro.model_id)
        assert.are.equal("high", pref_pro.reasoning_effort)

        -- 不支持该档位时（仅改思考深度）明确拒绝。
        local pref_unsupported = request("AgentPreferenceSetReq", { model_id = "p2/pro", reasoning_effort = "max" })
        assert.are.equal(error_code.invalid_param, pref_unsupported.ret)

        -- 首发新会话指定模型 p1/test 与思考深度 xhigh，检验上下文占用指标与工具通知透传。
        model.context_tokens = 32000
        model.yield = true
        local created = first("深度思考任务", { model_id = "p1/test", reasoning_effort = "xhigh" })
        local user = apps.alice
        local session = user.sessions[created.id]
        assert.are.equal("xhigh", session.reasoning_effort)
        assert.are.equal("xhigh", session.agent.llm_config.reasoning_effort)
        assert.are.equal("", session.agent.options.permission_llm.reasoning_effort)
        local init_snap = session:snapshot()
        assert.are.equal("xhigh", init_snap.reasoning_effort)
        assert.are.equal(100000, init_snap.context_window)
        assert.are.equal(76000, init_snap.context_compaction_tokens)
        assert.is_true(init_snap.context_tokens >= 32000)

        -- 工具状态推送携带最新 context_tokens。
        session:_on_tool_update(session.run.message_id, {
            id = "call-1",
            name = "read_file",
            arguments = "{}",
            status = "running",
            run_id = session.run.id,
            position = 1,
        })
        local last_evt = events[#events]
        assert.are.equal("AgentToolUpdatedNtf", last_evt.name)
        assert.is_true(last_evt.args.context_tokens >= 32000)

        -- 运行中仅调思考深度为 max，实时生效且不改模型。
        assert.is_true(coroutine.resume(tasks[1]))
        local set_effort = request("AgentSessionModelSetReq", {
            session_id = session.id,
            reasoning_effort = "max",
        })
        assert.are.equal(error_code.succ, set_effort.ret)
        assert.are.equal("p1/test", set_effort.chat_session.model_id)
        assert.are.equal("max", set_effort.chat_session.reasoning_effort)
        assert.are.equal("max", session.agent.llm_config.reasoning_effort)

        -- 切换到不支持思考的 p3/plain 模型：自动清空思考深度且按 64k 窗口重算自动压缩阈值。
        local set_plain = request("AgentSessionModelSetReq", {
            session_id = session.id,
            model_id = "p3/plain",
        })
        assert.are.equal(error_code.succ, set_plain.ret)
        assert.are.equal("p3/plain", set_plain.chat_session.model_id)
        assert.are.equal("", set_plain.chat_session.reasoning_effort)
        assert.are.equal(64000, set_plain.chat_session.context_window)
        assert.are.equal(44800, set_plain.chat_session.context_compaction_tokens)

        -- 在不支持思考的 p3/plain 模型上显式指定思考深度被拒绝。
        local deny_plain = request("AgentSessionModelSetReq", {
            session_id = session.id,
            reasoning_effort = "low",
        })
        assert.are.equal(error_code.invalid_param, deny_plain.ret)

        assert.is_true(coroutine.resume(tasks[1]))
        local final_snap = session:snapshot()
        assert.are.equal(32000, final_snap.context_tokens)

        -- 核对 protobuf 编码解码完整保留新字段。
        local encoded = protobuf.encode("skynet.agent.v1.ChatSession", final_snap)
        local decoded = protobuf.decode("skynet.agent.v1.ChatSession", encoded)
        assert.are.equal(32000, decoded.context_tokens)
        assert.are.equal(44800, decoded.context_compaction_tokens)
        assert.are.equal(64000, decoded.context_window)
    end)

    it("协作任务增量推送、单任务取消校验与 fit_message 192 KiB 预算裁剪", function()
        open("a", "alice")
        model.yield = true
        local created = first("启动并发分析")
        local user = apps.alice
        local session = user.sessions[created.id]
        local Scheduler = require("agent.scheduler")
        session.run.scheduler = Scheduler:new(session.run)

        local cancelled_t1 = false
        local child1 = session.run.scheduler:create_child_run("sub-1-aaaa1111", enum.task_kind.subagent)
        child1.executions.fake = {
            terminate = function() cancelled_t1 = true end,
        }
        session.run.scheduler.tasks["sub-1-aaaa1111"] = {
            id = "sub-1-aaaa1111",
            kind = enum.task_kind.subagent,
            title = "分析模块A",
            status = enum.task_status.running,
            turn_count = 1,
            output_path = ".skynet-tasks/" .. session.id .. "/sub-1-aaaa1111-t1.md",
            summary = "",
            resumable = false,
            created_at = 1700000001000,
            finished_at = 0,
            position = 1,
            child_run = child1,
        }
        session.run.scheduler.task_order = { "sub-1-aaaa1111" }

        -- 触发任务卡片增量推送与 waiting_summary 快照（验证经 Scheduler:_set_waiting_summary 真正触发发布，且 task.run_id 为主 Run ID）
        local events_before_wait = #events
        session.run.scheduler:_set_waiting_summary("等待 1 个任务 · 可随时插话")
        assert.is_true(#events > events_before_wait)
        assert.are.equal("AgentSessionUpdatedNtf", events[#events].name)
        assert.are.equal("等待 1 个任务 · 可随时插话", events[#events].args.chat_session.session.waiting_summary)
        -- 相同文案不重复推送
        local events_same_wait = #events
        session.run.scheduler:_set_waiting_summary("等待 1 个任务 · 可随时插话")
        assert.are.equal(events_same_wait, #events)

        session:on_task_update(session.run,
            session.run.scheduler:snapshot_task(session.run.scheduler.tasks["sub-1-aaaa1111"]))
        local ntf = events[#events]
        assert.are.equal("AgentTaskUpdatedNtf", ntf.name)
        assert.are.equal("sub-1-aaaa1111", ntf.args.task.id)
        assert.are.equal(session.run.id, ntf.args.task.run_id)
        assert.are.equal("等待 1 个任务 · 可随时插话", ntf.args.waiting_summary)

        local snap = session:snapshot()
        local encoded = protobuf.encode("skynet.agent.v1.ChatSession", snap)
        local decoded = protobuf.decode("skynet.agent.v1.ChatSession", encoded)
        assert.are.equal(1, #decoded.session.active_tasks)
        assert.are.equal("sub-1-aaaa1111", decoded.session.active_tasks[1].id)
        assert.are.equal(session.run.id, decoded.session.active_tasks[1].run_id)
        assert.are.equal("等待 1 个任务 · 可随时插话", decoded.session.waiting_summary)

        -- 取消态禁止写回非空 waiting_summary，清空时不重复广播
        session.run.cancelled = true
        session.run.waiting_summary = ""
        local events_before_cancelled_wait = #events
        session:set_waiting_summary(session.run, "不应写回的等待")
        assert.are.equal("", session.run.waiting_summary)
        assert.are.equal(events_before_cancelled_wait, #events)
        session.run.cancelled = false

        -- 非法 task_id、空 run_id 与错配 run_id 均被拒绝
        local bad_id = request("AgentTaskCancelReq", {
            session_id = session.id,
            run_id = session.run.id,
            task_id = "../escape",
        })
        assert.are.equal(error_code.invalid_param, bad_id.ret)
        local empty_run = request("AgentTaskCancelReq", {
            session_id = session.id,
            run_id = "",
            task_id = "sub-1-aaaa1111",
        })
        assert.are.equal(error_code.invalid_param, empty_run.ret)
        local bad_run = request("AgentTaskCancelReq", {
            session_id = session.id,
            run_id = "other-run",
            task_id = "sub-1-aaaa1111",
        })
        assert.are.equal(error_code.fail, bad_run.ret)

        -- 合法单任务取消精准取消子 Run，不取消主 Run
        local ok_cancel = request("AgentTaskCancelReq", {
            session_id = session.id,
            run_id = session.run.id,
            task_id = "sub-1-aaaa1111",
        })
        assert.are.equal(error_code.succ, ok_cancel.ret)
        assert.is_true(cancelled_t1)
        assert.is_true(child1.cancelled)
        assert.is_false(session.run.cancelled)

        -- 结束本轮
        session.run.scheduler.tasks["sub-1-aaaa1111"].status = enum.task_status.cancelled
        assert.is_true(coroutine.resume(tasks[1]))

        -- fit_message 面对海量任务与超长摘要严格压入 192 KiB 预算
        local AgentSession = require("agent.session")
        local huge_tasks = {}
        for i = 1, 220 do
            huge_tasks[i] = {
                id = "sub-" .. i .. "-deadbeef",
                kind = "subagent",
                title = "超长任务标题-" .. i .. "-" .. string.rep("标", 40),
                status = "completed",
                turn_count = 1,
                output_path = ".skynet-tasks/s1/sub-" .. i .. "-deadbeef-t1.md",
                summary = string.rep("摘要内容", 300),
                error = string.rep("错误详情", 120),
                resumable = true,
                created_at = 1700000000000 + i,
                finished_at = 1700000005000 + i,
                position = i,
                run_id = "run-huge",
            }
        end
        local huge_msg = {
            id = "m-huge",
            role = 2,
            status = enum.message_status.completed,
            created_at = 1700000000000,
            content = string.rep("回复正文", 8000),
            tasks = huge_tasks,
        }
        local fitted, fitted_bytes = AgentSession.fit_message(huge_msg, 192 * 1024)
        assert.is_true(fitted_bytes <= 192 * 1024)
        assert.is_true(#protobuf.encode("skynet.agent.v1.ChatMessage", fitted) <= 192 * 1024)
    end)

    it("真实 Scheduler -> Session 发布链与跨端共享契约夹具 agent_task_events.json 严格一致", function()
        local hash = require("helper.hash")
        local orig_time = os.time
        local fixed_sec = 1700000000
        local gen_seq = 0
        local ready_queue = {}
        local waiting_set = {}
        local published = {}

        local function pump()
            local guard = 0
            while #ready_queue > 0 do
                guard = guard + 1
                assert(guard < 200, "contract pump loop exceeded")
                local co = table.remove(ready_queue, 1)
                if coroutine.status(co) == "suspended" then
                    local ok_r, err_r = coroutine.resume(co)
                    assert(ok_r, tostring(err_r))
                end
            end
        end

        local function to_hex(bytes)
            return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
        end

        local function from_hex(hex_str)
            return (hex_str:gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end))
        end

        local contract_scope = Scope.new({
            ["agent.session"] = false,
            ["agent.scheduler"] = false,
            ["agent.run"] = false,
            ["agent.tools"] = false,
            ["agent.agent"] = { new = function() return { close = function() end, estimate_context_tokens = function() return 100 end } end },
            ["agent.persistence"] = { append = function() end },
            ["agent.projects"] = {
                cloud = function()
                    return "/tmp/ws/proj",
                        { id = "p-c", cloud_project = "契约项目", storage_key = string.rep("d", 32) }
                end
            },
            ["agent.workspace"] = { binding = function() return { directory = "u/proj", project_id = "p-c" } end },
            ["agent.skills"] = { load_project = function() return {} end, merge = function() return {} end },
            ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {
                randomkey = function()
                    gen_seq = gen_seq + 1
                    return string.format("%08x", gen_seq)
                end,
                hexencode = function(v) return v end,
            },
            ["etc.cfg"] = {
                agent = {
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    tools = { workspace_root = "/tmp/ws" },
                    permission = {},
                    max_message_length = 20000,
                    session_title_length = 24,
                    tasks = { max_active_tasks = 5, max_background_commands = 3 },
                },
            },
            skynet = {
                now = function() return fixed_sec * 100 end,
                timeout = function() end,
                genid = function()
                    gen_seq = gen_seq + 1
                    return gen_seq
                end,
                fork = function(fn)
                    local co = coroutine.create(fn)
                    ready_queue[#ready_queue + 1] = co
                    return co
                end,
                wait = function(co)
                    co = co or coroutine.running()
                    waiting_set[co] = true
                    coroutine.yield("wait")
                end,
                wakeup = function(co)
                    if waiting_set[co] then
                        waiting_set[co] = nil
                        ready_queue[#ready_queue + 1] = co
                    end
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        os.time = function() return fixed_sec end

        local ok_run, run_err = pcall(function()
            local Session = require("agent.session")
            local Scheduler = require("agent.scheduler")
            local Run = require("agent.run")
            local app_owner = {
                identity = { user_id = "u-contract", username = "alice" },
                model_provider = {
                    revision = "rev-c",
                    default_model_id = "p1/m1",
                    providers = {
                        {
                            id = "p1",
                            name = "P1",
                            api_mode = "openai_responses",
                            base_url = "http://localhost",
                            api_key = "k",
                            models = { { id = "m1", name = "M1", context_window = 128000 } },
                        },
                    },
                },
                sessions = {},
                pending_runs = {},
                publish = function(_, name, body)
                    local full_name = "skynet.agent.v1." .. name
                    local encoded = protobuf.encode(full_name, body)
                    local payload_bytes = string.pack(">I4", hash.fnv1a32(full_name)) .. encoded
                    published[#published + 1] = {
                        name = name,
                        kind = 3,
                        body_hex = to_hex(payload_bytes),
                        decoded = protobuf.decode(full_name, encoded),
                    }
                end,
            }
            local sess = Session:new(app_owner, "p1/m1", "sess-contract-1", "契约项目", "")
            sess.title = "契约验证会话"
            sess.updated_at = fixed_sec * 1000
            sess.revision = 0
            app_owner.sessions[sess.id] = sess

            local run = Run:new()
            run.id = "run-contract-1"
            run.owner = sess
            run.session_id = sess.id
            run.identity = app_owner.identity
            local user_msg = {
                id = "msg-contract-u1",
                role = 1,
                content = "并行分析并验证契约",
                created_at = fixed_sec * 1000,
                status = enum.message_status.completed,
            }
            local assistant_msg = {
                id = "msg-contract-a1",
                role = 2,
                content = "",
                created_at = fixed_sec * 1000,
                status = enum.message_status.streaming,
                run_id = run.id,
                reasoning = {},
                tool_calls = {},
                replies = {},
                compactions = {},
                steers = {},
                tasks = {},
            }
            sess.messages = { user_msg, assistant_msg }
            run.user_message = user_msg
            run.assistant = assistant_msg
            run.message_id = assistant_msg.id
            sess.run = run
            local sched = Scheduler:new(run)
            run.scheduler = sched

            local step_records = {}
            local function capture_latest(step_name)
                local last_pub = assert(published[#published], "missing published event for " .. step_name)
                step_records[#step_records + 1] = {
                    step = step_name,
                    name = last_pub.name,
                    kind = last_pub.kind,
                    body_hex = last_pub.body_hex,
                    decoded = last_pub.decoded,
                }
            end

            -- 1. 初始运行中快照（rev 1）
            sess:_publish()
            capture_latest("session_start")

            -- 2. 真实 Scheduler:launch 启动子智能体（rev 2）
            local sub1_gate, sub1_task_obj
            local t_sub1 = assert(sched:launch({
                id = "sub-1-aaaa1111",
                kind = enum.task_kind.subagent,
                title = "分析调度器",
                turn_count = 1,
                output_path = "",
                resumable = false,
                position = 1,
            }, function(task_obj)
                sub1_task_obj = task_obj
                sub1_gate = coroutine.running()
                waiting_set[sub1_gate] = true
                coroutine.yield("sub1_hold")
                return {
                    status = enum.task_status.completed,
                    output_path = ".skynet-tasks/sess-contract-1/sub-1-aaaa1111-t1.md",
                    summary = "第一轮分析完成",
                    resumable = true,
                }
            end))
            assert.are.equal("sub-1-aaaa1111", t_sub1.id)
            capture_latest("launch_subagent")

            -- 3. 真实 Scheduler:launch 启动后台命令（rev 3）
            local cmd2_gate
            assert(sched:launch({
                id = "cmd-2-bbbb2222",
                kind = enum.task_kind.command,
                title = "运行后台测试",
                turn_count = 1,
                output_path = ".skynet-tasks/sess-contract-1/cmd-2-bbbb2222.log",
                resumable = false,
                position = 2,
            }, function(_, child_run)
                cmd2_gate = coroutine.running()
                child_run.executions["cmd-2"] = {
                    terminate = function()
                        if waiting_set[cmd2_gate] then
                            waiting_set[cmd2_gate] = nil
                            ready_queue[#ready_queue + 1] = cmd2_gate
                        end
                    end,
                }
                waiting_set[cmd2_gate] = true
                coroutine.yield("cmd2_hold")
                return {
                    status = enum.task_status.cancelled,
                    output_path = ".skynet-tasks/sess-contract-1/cmd-2-bbbb2222.log",
                    exit_code = 137,
                }
            end))
            capture_latest("launch_command")
            pump()

            -- 4. 真实 Scheduler:sleep_until_event 进入等待并推送 waiting_summary（rev 4）
            local sleeper = coroutine.create(function()
                sched:sleep_until_event()
            end)
            ready_queue[#ready_queue + 1] = sleeper
            pump()
            capture_latest("enter_wait")

            -- 5. 首次落盘断点，发布 resumable=true 增量通知（rev 5）
            fixed_sec = fixed_sec + 1
            sub1_task_obj.resumable = true
            sched:_publish_task(sub1_task_obj)
            capture_latest("checkpoint_resumable")

            -- 6. 运行中插话排队（rev 6）并唤醒 sleep_until_event 清空 waiting_summary（rev 7）
            fixed_sec = fixed_sec + 1
            local steer_res = sess:send_message({ text = "顺便核对边界" })
            assert.are.equal(error_code.succ, steer_res.ret)
            capture_latest("steer_enqueued")
            pump()
            capture_latest("exit_wait_after_steer")

            -- 7. 精准单停后台命令（不影响子智能体，rev 8）
            fixed_sec = fixed_sec + 1
            local cancel_res = sess:cancel_task({ run_id = run.id, task_id = "cmd-2-bbbb2222" })
            assert.are.equal(error_code.succ, cancel_res.ret)
            pump()
            capture_latest("cancel_command")

            -- 8. 子智能体第 1 轮完成（rev 9）
            fixed_sec = fixed_sec + 1
            waiting_set[sub1_gate] = nil
            ready_queue[#ready_queue + 1] = sub1_gate
            pump()
            capture_latest("subagent_turn1_done")

            -- 9. 同主 Run 内追问子智能体第 2 轮（rev 10）
            fixed_sec = fixed_sec + 1
            local sub1_t2_gate
            assert(sched:launch({
                id = "sub-1-aaaa1111",
                kind = enum.task_kind.subagent,
                title = "分析调度器（追问）",
                turn_count = 2,
                output_path = "",
                resumable = false,
                position = 3,
            }, function()
                sub1_t2_gate = coroutine.running()
                waiting_set[sub1_t2_gate] = true
                coroutine.yield("sub1_t2_hold")
                return {
                    status = enum.task_status.completed,
                    output_path = ".skynet-tasks/sess-contract-1/sub-1-aaaa1111-t2.md",
                    summary = "追问分析完成",
                    resumable = true,
                }
            end))
            capture_latest("subagent_turn2_running")
            pump()

            -- 10. 断线重连快照（rev 10，AgentSessionHistoryRes，kind=2）
            local hist_res = sess:history(0)
            local hist_full = "skynet.agent.v1.AgentSessionHistoryRes"
            local hist_encoded = protobuf.encode(hist_full, hist_res)
            step_records[#step_records + 1] = {
                step = "reconnect_history",
                name = "AgentSessionHistoryRes",
                kind = 2,
                body_hex = to_hex(string.pack(">I4", hash.fnv1a32(hist_full)) .. hist_encoded),
                decoded = protobuf.decode(hist_full, hist_encoded),
            }

            -- 11. 子智能体第 2 轮完成（rev 11）
            fixed_sec = fixed_sec + 1
            waiting_set[sub1_t2_gate] = nil
            ready_queue[#ready_queue + 1] = sub1_t2_gate
            pump()
            capture_latest("subagent_turn2_done")

            -- 12. 主轮次完成收尾（rev 12）
            fixed_sec = fixed_sec + 1
            assistant_msg.status = enum.message_status.completed
            assistant_msg.content = "已汇总两轮子智能体结论"
            run.pending_steers = {}
            run.waiting_summary = ""
            sess.run = nil
            sess.updated_at = fixed_sec * 1000
            sess:_publish()
            capture_latest("turn_finished")

            local fixture_path = "../../common/proto/testdata/agent_task_events.json"
            local f = assert(io.open(fixture_path, "rb"), "缺少共享契约夹具 " .. fixture_path)
            local raw_fixture = f:read("*a")
            f:close()
            assert.is_string(raw_fixture)
            local fixture = cjson.decode(raw_fixture)
            assert.is_table(fixture)
            assert.are.equal(#fixture.steps, #step_records)
            for idx, expected_step in ipairs(fixture.steps) do
                local actual = step_records[idx]
                assert.are.equal(expected_step.step, actual.step)
                assert.are.equal(expected_step.name, actual.name)
                assert.are.equal(expected_step.kind, actual.kind)
                local raw_bytes = from_hex(expected_step.body_hex)
                local expected_hash = string.unpack(">I4", raw_bytes:sub(1, 4))
                local full_name = "skynet.agent.v1." .. expected_step.name
                assert.are.equal(hash.fnv1a32(full_name), expected_hash)
                local expected_decoded = protobuf.decode(full_name, raw_bytes:sub(5))
                -- 按解码后的业务字段核对，不依赖 protobuf 字段编码顺序。
                assert.are.same(expected_decoded, actual.decoded)
            end
        end)

        os.time = orig_time
        contract_scope:restore()
        assert(ok_run, tostring(run_err))
    end)

    it("任务 3.1：排队中取消与 finish 整理异常时仅写一次 finish、保留成功回答并确保 self.run 与 pending_runs 归零", function()
        open("a", "alice")
        -- 1) 排队中取消：AgentChatReq 刚入队尚未执行 _run_request 就收到取消
        local created = first("排队取消测试")
        local sid1 = created.id
        local run_id1 = created.run_id
        local sess1 = apps.alice.sessions[sid1]
        assert.is_not_nil(sess1.run)
        assert.is_not_nil(next(apps.alice.pending_runs))

        local cancel_res = request("AgentMessageCancelReq", { session_id = sid1, run_id = run_id1 })
        assert.are.equal(error_code.succ, cancel_res.ret)

        -- 放行排队的 _run_request 协程
        while #tasks > 0 do
            local co = table.remove(tasks, 1)
            local ok_c, err_c = coroutine.resume(co)
            assert(ok_c, tostring(err_c))
        end

        assert.is_nil(sess1.run)
        assert.is_nil(next(apps.alice.pending_runs))
        local finish_count1 = 0
        for _, w in ipairs(db_writes) do
            if w.collection == "history" and w.arg1 and w.arg1.session_id == sid1 and w.arg1.kind == "finish" then
                finish_count1 = finish_count1 + 1
                local payload = cjson.decode(w.arg1.payload)
                assert.are.equal(enum.message_status.cancelled, payload.status)
            end
        end
        assert.are.equal(1, finish_count1)

        -- 2) finish 整理异常：current_context_tokens 抛错时，成功回答保持 completed、仍只写一次 finish 且释放 run 与 pending_runs
        model.text = "整理异常仍保留的成功回答"
        local s2_res = send(sid1, "正常完成但整理抛错")
        assert.are.equal(error_code.succ, s2_res.ret)
        local run_id2 = s2_res.chat_session.session.run_id
        local orig_ctx = sess1.current_context_tokens
        sess1.current_context_tokens = function()
            error("模拟 finish 整理异常", 0)
        end
        while #tasks > 0 do
            local co = table.remove(tasks, 1)
            local ok_c, err_c = coroutine.resume(co)
            assert(ok_c, tostring(err_c))
        end
        sess1.current_context_tokens = orig_ctx

        assert.is_nil(sess1.run)
        assert.is_nil(next(apps.alice.pending_runs))
        local finish_count2 = 0
        for _, w in ipairs(db_writes) do
            if w.collection == "history" and w.arg1 and w.arg1.session_id == sid1 and w.arg1.kind == "finish" then
                local payload = cjson.decode(w.arg1.payload)
                if payload.run == run_id2 then
                    finish_count2 = finish_count2 + 1
                    assert.are.equal(enum.message_status.completed, payload.status)
                    assert.are.equal("回答", payload.content)
                end
            end
        end
        assert.are.equal(1, finish_count2)
    end)
end)
