local Scope = require("testkit.modules")
local error_code = require("error_code")
local cjson = require("cjson")
local enum = require("enum")

describe("Agent 应用服务、会话与持久化", function()
    local scope, instance, tasks, events, model, next_id, random_id, templates, template_loads, workspaces
    local apps, timers, provider, provider_unavailable

    before_each(function()
        tasks, events, next_id, random_id, workspaces, timers = {}, {}, 0, 0, {}, {}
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
            models = { { id = "test", name = "测试" }, { id = "pro", name = "Pro" } },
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
                end,
            },
            ["skynet.crypt"] = {
                randomkey = function()
                    random_id = random_id + 1
                    return tostring(random_id)
                end,
                hexencode = function(value) return value end,
            },
            ["agent.agent"] = Agent,
            ["agent.tools"] = { discover = function() return { specs = {}, by_name = {} } end },
            ["agent.persistence"] = false,
            ["skynet.queue"] = function() return function(f, ...) return f(...) end end,
            ["agent.prompts"] = {
                load_templates = function()
                    template_loads = template_loads + 1
                    return templates
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    storage_limit_mib = 5120,
                    llm = { request_timeout_ticks = 100 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = "/test" },
                    permission = {},
                    max_message_length = 100,
                    session_title_length = 24,
                },
            },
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
                call_timeout = function(_, _, cmd, collection)
                    if cmd == "find_one" and collection == "app_settings" then
                        if provider_unavailable then return error_code.timeout end
                        return error_code.succ, provider
                    end
                    return error_code.succ, (cmd == "find" or cmd == "aggregate") and {} or 1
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
        instance = require("agent"):new()
        instance:init()
        apps = instance.users
    end)

    after_each(function()
        scope:restore()
    end)

    local function identity_of(name)
        return { username = name, user_id = "id-" .. name }
    end

    local function request(name, args, username, connection)
        return instance:handle_request({ source = 10 }, identity_of(username or "alice"), connection or "a", name,
            args or {})
    end

    local function open(connection, username)
        return request("AgentSnapshotReq", {}, username, connection).snapshot
    end

    local function send(session_id, text, username, connection, extra)
        local args = extra or {}
        args.session_id, args.text = session_id, text
        if not session_id or session_id == "" then args.cloud_project = args.cloud_project or "项目" end
        return request("AgentChatReq", args, username, connection)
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
        assert.are.equal(1, #events)
        assert.are.equal("AgentSessionUpdatedNtf", events[1].name)
        assert.are.equal(created.id, events[1].args.chat_session.session.id)
    end)

    it("同一服务的会话共享工具注册表，已绑定的项目不能更换", function()
        open("a", "alice")
        local session = apps.alice.chat.sessions[first("启动任务").id]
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
        for _, session in pairs(apps.alice.chat.sessions) do
            assert.are.equal(templates, session.agent.templates)
            assert.are.equal(32768, session.agent.options.project_instructions_max_bytes)
        end
    end)

    it("首发拒绝无效文本、模型与重试组合，不生成会话工作区或任务", function()
        open("a", "alice")
        for _, args in ipairs({
            {}, { text = "缺少项目" }, { text = "无效项目", cloud_project = "不存在" },
            { text = "" }, { text = string.rep("x", 101) }, { text = "\255" },
            { text = "问题", model_id = "unknown" }, { text = "问题", retry_run_id = "old" },
        }) do
            local response = request("AgentChatReq", args)
            assert.are.equal(error_code.invalid_param, response.ret)
        end
        assert.same({}, apps.alice:snapshot().chat_sessions)
        assert.are.equal(0, #workspaces)
        assert.are.equal(0, #tasks)
        assert.is_nil(next(apps.alice.pending_runs))
        assert.are.equal(error_code.fail, send("unknown", "有效文本").ret)
    end)

    it("模型配置与 Agent 构造失败不登记会话，修复后首发可成功", function()
        open("a", "alice")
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
        open("a", "alice")
        model.yield = true
        local created = first("任务", { model_id = "pro" })
        local user = apps.alice
        local session = user.chat.sessions[created.id]
        assert.are.equal("pro", session.agent.options.permission_llm.model)
        assert.is_true(coroutine.resume(tasks[1]))
        local run = session.run
        local switched = request("AgentSessionModelSetReq", { session_id = session.id, model_id = "test" })
        assert.are.equal(error_code.succ, switched.ret)
        assert.are.equal("test", switched.chat_session.model_id)
        assert.are.equal("test", switched.chat_session.permission_model_id)
        assert.are.equal(run, session.run)
        assert.are.equal("test", session.agent.llm_config.model)
        provider.permission_model_id = "pro"
        request("AgentSessionModelSetReq", { session_id = session.id, model_id = "test" })
        assert.are.equal("pro", session.agent.permission_config.model)
        assert.are.equal("pro", user:snapshot().permission_model_id)
        local denied = request("AgentSessionModelSetReq", { session_id = session.id, model_id = "unknown" })
        assert.are.equal(error_code.invalid_param, denied.ret)
        assert.are.equal("test", session.model_id)
        assert.are.equal(error_code.fail, request("AgentSessionModelSetReq", {
            session_id = "unknown", model_id = "pro",
        }).ret)
        assert.is_true(coroutine.resume(tasks[1]))
    end)

    it("首次直接查历史会加载模型配置，读库失败后可重试", function()
        local app = require("agent.app"):new(identity_of("alice"), 10, templates, {})
        local saved = require("agent.session"):new(app.chat, "test", "saved")
        app.chat.sessions[saved.id] = saved
        local schema = Scope.new({ ["helper.protobuf"] = { attach = function() end } })
        local function history()
            return app:handle_request("a", "AgentSessionHistoryReq", { session_id = saved.id })
        end
        provider_unavailable = true
        local failed = history()
        assert.are.equal(error_code.call_fail, failed.ret)
        assert.is_true(failed.error.retryable)
        provider_unavailable = false
        local loaded = history()
        assert.are.equal(error_code.succ, loaded.ret)
        assert.are.equal("test", loaded.chat_session.model_id)
        assert.is_nil(loaded.chat_session.recovery_notice)
        schema:restore()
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
        local protobuf = require("helper.protobuf")
        protobuf.load("../../common/proto", "agent/schema.proto")
        local schema = Scope.new({ ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode } })
        local history = request("AgentSessionHistoryReq", { session_id = created.id })
        schema:restore()
        assert.are.equal(error_code.succ, history.ret)
        assert.is_nil(history.chat_session.recovery_notice)
        provider_unavailable = false
        assert.are.equal(error_code.succ, send(created.id, "继续").ret)
    end)

    it("下轮发送时按新的配置版本重建主模型和独立权限模型", function()
        open("a", "alice")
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

    it("离线任务继续完成，快照与模型上下文均恢复", function()
        open("a", "alice")
        local created = first()
        assert.are.equal(enum.message_status.streaming, created.messages[2].status)
        instance:disconnect({ source = 10 }, identity_of("alice"), "a")
        assert.is_true(coroutine.resume(tasks[1]))
        local restored = open("b", "alice")
        assert.same({}, restored.chat_sessions[1].session.messages)
        local session = apps.alice.chat.sessions[created.id]
        assert.same({ "问题" }, session.agent.messages)
        assert.are.equal(enum.message_status.completed, session.messages[2].status)
        assert.are.equal("回答", session.messages[2].content)
    end)

    it("应用只接受本节点入口绑定的身份和断线事件，并隔离不同用户", function()
        local identity = identity_of("alice")
        local function snapshot(source, user)
            return instance:handle_request({ source = source }, user, "a", "AgentSnapshotReq", {})
        end
        assert.has_error(function() snapshot(11, identity) end)
        assert.is_nil(apps.alice)
        assert.are.equal(error_code.succ, snapshot(10, identity).ret)
        assert.has_error(function() snapshot(10, { username = "alice", user_id = "other" }) end)
        assert.has_error(function() instance:disconnect({ source = 11 }, identity, "a") end)
        assert.is_truthy(apps.alice.connections.a)
        local bob = identity_of("bob")
        assert.are.equal(error_code.succ, snapshot(10, bob).ret)
        local created = send(nil, "共享", "alice", "a").chat_session.session
        assert.are.equal(error_code.fail, send(created.id, "越权", "bob", "a").ret)
        instance:disconnect({ source = 10 }, bob, "a")
        assert.is_nil(apps.bob.connections.a)
        assert.is_truthy(apps.alice.connections.a)
    end)

    it("同会话串行，不同会话并行，任一端可取消且退出前不释放占用", function()
        open("a", "alice")
        open("b", "alice")
        local first_id = first("一").id
        assert.are.equal(error_code.server_busy, send(first_id, "重复").ret)
        local second_id = first("二").id
        assert.are.equal(2, #tasks)
        local user = apps.alice
        local run = user.chat.sessions[first_id].run
        request("AgentMessageCancelReq", { session_id = first_id, run_id = run.id }, "alice", "b")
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
        open("a", "alice")
        model.fail = true
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
        assert.is_true(coroutine.resume(tasks[1]))
        local failed_id, message_id = session.messages[2].run_id, session.messages[2].id
        assert.are.equal(enum.message_status.failed, session.messages[2].status)
        assert.same({}, session.agent.messages)
        model.fail = false
        send(session.id, "", "alice", "a", { retry_run_id = failed_id })
        assert.are.equal(2, #session.messages)
        assert.are.equal(message_id, session.messages[2].id)
        assert.are_not.equal(failed_id, session.messages[2].run_id)
        assert.is_true(coroutine.resume(tasks[2]))
        assert.same({ "问题" }, session.agent.messages)
        assert.are.equal(error_code.invalid_param, send(session.id, "", "alice", "a", { retry_run_id = failed_id }).ret)
    end)

    it("连续生成只推送合并增量，快照、工具与取消均保持版本顺序", function()
        open("a", "alice")
        local created = first()
        local session = apps.alice.chat.sessions[created.id]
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
        run:on_reasoning(block, "先")
        run:on_reasoning(block, "想")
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
        local session = apps.alice.chat.sessions[created.id]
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
        run:on_reasoning({ id = "thinking", text = "全部", status = "completed" }, "新增")
        assert.are.equal("AgentReasoningDeltaNtf", events[#events].name)
        assert.are.equal("新增", events[#events].args.block.text)
    end)

    it("旧权限思考事件保留历史序号，恢复助手思考、工具判定和回答", function()
        open("a", "alice")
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
                payload = cjson.encode(payload),
            }
        end

        append("ask", {
            text = "问题",
            user_message = "question",
            message = "answer",
            model_id = "test",
            cloud_project = "项目",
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
                reasoning = { { id = "permission", text = "权限分析" } },
            },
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
                patch_diffs = { { path = "notes.md", operation = "update", unified_diff = diff } },
            },
        })
        append("block", { id = "second-reply", position = 6, text = "复" })
        append("block", { id = "first-reply", position = 5, text = "答" })
        append("response", {
            items = { { role = "assistant", content = "答复" } },
            calls = {},
            text = "答复",
        })
        append("finish", { status = enum.message_status.completed, content = "答复" })
        require("rpc").call_timeout = function(_, _, command)
            assert.are.equal("find_page", command)
            return error_code.succ, { rows = rows }
        end
        require("helper.protobuf").load("../../common/proto", "agent/schema.proto")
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
        local session = apps.alice.chat.sessions[created.id]
        open("b", "bob")
        local other_id = send(nil, "第二个用户", "bob", "b").chat_session.session.id
        local other = apps.bob.chat.sessions[other_id]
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
        local alice = apps.alice.chat.sessions[first().id]
        local bob = apps.bob.chat.sessions[send(nil, "任务", "bob", "b").chat_session.session.id]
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
end)
