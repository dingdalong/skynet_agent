local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")
local FakeLlm = require("tests.support.fake_llm")
local error_code = require("error_code")
local enum = require("enum")
local cjson = require("cjson")
local protobuf = require("helper.protobuf")

protobuf.load("../../common/proto", "agent/schema.proto")

local function create_service_harness(opts)
    local tasks, waiters, events, db_docs = {}, {}, {}, {}
    local next_id, random_id = 0, 0
    local storage_key = opts.storage_key or string.rep("b", 32)
    local provider = {
        revision = "rev-1",
        schema_version = 2,
        default_model_id = "p1/test",
        permission_model_id = "p1/perm",
        providers = {
            {
                id = "p1",
                name = "默认供应商",
                api_mode = "openai_responses",
                base_url = "http://localhost",
                api_key = "test-key",
                reasoning_efforts = { "low", "medium", "high" },
                models = {
                    { id = "test", name = "测试", context_window = 128000 },
                    { id = "perm", name = "权限", context_window = 128000 },
                },
            },
        },
    }

    local state = {
        tasks = tasks,
        waiters = waiters,
        events = events,
        db_docs = db_docs,
        storage_key = storage_key,
        model_fn = nil,
        tool_gate = false,
        failures = {},
    }

    local Runtime = require("class")()
    function Runtime:ctor() end

    function Runtime:project() return { workspace = "/workspace" } end

    function Runtime:prepare(tool, action, run, record)
        if tool.spec.name == "ask_user" then
            tool.prepare(action, self, run, record)
        else
            action.cwd = action.workspace
            action.needs_permission = false
        end
        return action
    end

    function Runtime:execute(tool, action, run, record)
        if tool.spec.name == "ask_user" then
            return tool.execute(action, self, run, record)
        end
        if state.tool_gate then coroutine.yield("tool_pause") end
        record.status = "completed"
        record.output = "read-ok"
        return { ok = true, output = "read-ok" }
    end

    function Runtime:close() end

    function Runtime.release() end

    function Runtime.release_all() end

    local fake_llm, scope = FakeLlm.new({
        agent = false,
        ["agent.agent"] = false,
        ["agent.session"] = false,
        ["agent.app"] = false,
        ["agent.handler"] = false,
        ["agent.persistence"] = false,
        ["agent.projects"] = false,
        ["agent.project"] = false,
        ["agent.model_provider"] = false,
        ["agent.compaction"] = false,
        ["agent.permission.llm_judge"] = false,
        ["agent.run"] = false,
        ["agent.tools"] = false,
        ["agent.tools.buildin.ask_user"] = false,
        ["agent.tools.runtime"] = Runtime,
        ["agent.workspace"] = {
            valid_name = function(name) return name == "项目" end,
            existing = function() return "/tmp" end,
            create = function(_, _, key) return "/tmp/" .. key end,
            binding = function(_, username, item)
                return {
                    directory = username .. "/projects-by-id/" .. item.storage_key,
                    project_id = item.id,
                    project_name = item.display_name or item.cloud_project,
                }
            end,
        },
        ["skynet.crypt"] = {
            randomkey = function()
                random_id = random_id + 1
                return tostring(random_id)
            end,
            hexencode = function(v) return v end,
        },
        ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
        ["skynet.queue"] = function() return function(f, ...) return f(...) end end,
        ["etc.cfg"] = TestConfig.build({
            agent = {
                storage_limit_mib = 5120,
                llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                tools = { workspace_root = "/workspace" },
                permission = { timeout_ticks = 100 },
                max_message_length = 4096,
            },
        }),
        skynet = {
            localname = function(name) return ({ [".app_endpoint"] = 10 })[name] end,
            now = function() return 100 end,
            timeout = function(ticks, cb)
                if ticks <= 10 then cb() end
            end,
            genid = function()
                next_id = next_id + 1
                return next_id
            end,
            fork = function(cb)
                local co = coroutine.create(cb)
                tasks[#tasks + 1] = co
                if opts.auto_resume then
                    local ok, err = coroutine.resume(co)
                    if not ok then error(err, 0) end
                end
            end,
            wait = function(co)
                waiters[co] = true
                coroutine.yield("wait")
            end,
            wakeup = function(co)
                if waiters[co] then
                    waiters[co] = nil
                    local ok, err = coroutine.resume(co)
                    if not ok then error(err, 0) end
                end
            end,
            error = function() end,
            sleep = function() end,
        },
        log = { info = function() end, failure = function() end },
        rpc = {
            call_timeout = function(_, _, cmd, collection, arg1)
                if cmd == "find_one" and collection == "app_settings" then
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
                if cmd == "find" and collection == "sessions" then return error_code.succ, {} end
                if cmd == "find" and collection == "history" then
                    local matched = {}
                    for _, doc in ipairs(state.db_docs) do
                        if doc.session_id == arg1.session_id then matched[#matched + 1] = doc end
                    end
                    return error_code.succ, matched
                end
                if cmd == "find_page" and collection == "history" then
                    local matched = {}
                    for _, doc in ipairs(state.db_docs) do
                        if doc.session_id == arg1.session_id then matched[#matched + 1] = table.deep_copy(doc) end
                    end
                    return error_code.succ, { rows = matched, after = nil }
                end
                if cmd == "append_once" and collection == "history" then
                    state.db_docs[#state.db_docs + 1] = table.deep_copy(arg1)
                    return error_code.succ, 1
                end
                return error_code.succ, 1
            end,
            send = function(_, command, username, name, body)
                if command == "publish" then
                    events[#events + 1] = { username = username, name = name, body = table.deep_copy(body) }
                    assert(protobuf.encode("skynet.agent.v1." .. name, body))
                end
                return error_code.succ
            end,
        },
    })

    local call_index = 0
    fake_llm.response_handler = function(client, input, on_delta, _, _, request_obj)
        if type(input) == "table" and type(input[2]) == "table" and type(input[2].content) == "string"
            and input[2].content:find("<conversation_excerpt>", 1, true) ~= nil then
            return "自动总结标题", nil, { output = { { role = "assistant", content = "自动总结标题" } }, calls = {} }
        end
        call_index = call_index + 1
        return state.model_fn(call_index, client, input, on_delta, request_obj)
    end

    local instance = require("agent"):new()
    instance:init()
    state.fake_llm = fake_llm
    state.scope = scope
    state.instance = instance
    state.identity = { username = "alice", user_id = "uid-alice" }

    function state.req(name, body)
        local res = instance:handle_request({ source = 10 }, state.identity, name, body or {})
        local res_name = name:gsub("Req$", "Res")
        assert(protobuf.encode("skynet.agent.v1." .. res_name, res))
        return res
    end

    return state
end

describe("Agent 阶段一交互：ask_user 提问与 steer 中途插话", function()
    describe("ask_user 参数与架构校验", function()
        local scope, Tools, Arguments

        before_each(function()
            scope = Scope.new({
                ["agent.tools"] = false,
                ["agent.tools.arguments"] = false,
                ["agent.tools.buildin.ask_user"] = false,
                log = { info = function() end, failure = function() end },
            })
            Tools = require("agent.tools")
            Arguments = require("agent.tools.arguments")
        end)

        after_each(function()
            if scope then scope:restore() end
        end)

        it("校验 1-4 题、2-5 选项、唯一 ID/标签与非法输入拒绝", function()
            local registry = Tools.discover({ "agent.tools.buildin.ask_user" })
            local ask_user = registry.by_name.ask_user
            assert.is_table(ask_user)
            assert.is_false(ask_user.supports_parallel)

            local action = Arguments.prepare(ask_user, {
                questions = {
                    {
                        id = "q1",
                        question = "选择框架",
                        multi_select = false,
                        options = {
                            { label = "A", description = "方案 A" },
                            { label = "B" },
                        },
                    },
                },
            }, "/workspace", {})
            ask_user.prepare(action)
            assert.is_false(action.needs_permission)
            assert.are.equal("/workspace", action.cwd)
            assert.are.equal(1, #action.questions)
            assert.are.equal("方案 A", action.questions[1].options[1].description)
            assert.are.equal("", action.questions[1].options[2].description)

            local invalid_cases = {
                { questions = {} },
                {
                    questions = {
                        { id = "q1", question = "1", options = { { label = "a" }, { label = "b" } } },
                        { id = "q2", question = "2", options = { { label = "a" }, { label = "b" } } },
                        { id = "q3", question = "3", options = { { label = "a" }, { label = "b" } } },
                        { id = "q4", question = "4", options = { { label = "a" }, { label = "b" } } },
                        { id = "q5", question = "5", options = { { label = "a" }, { label = "b" } } },
                    },
                },
                {
                    questions = {
                        { id = "q1", question = "选项太少", options = { { label = "a" } } },
                    },
                },
                {
                    questions = {
                        {
                            id = "q1",
                            question = "选项太多",
                            options = {
                                { label = "1" }, { label = "2" }, { label = "3" },
                                { label = "4" }, { label = "5" }, { label = "6" },
                            },
                        },
                    },
                },
                {
                    questions = {
                        { id = "dup", question = "一", options = { { label = "a" }, { label = "b" } } },
                        { id = "dup", question = "二", options = { { label = "c" }, { label = "d" } } },
                    },
                },
                {
                    questions = {
                        { id = "q1", question = "重复选项", options = { { label = "同" }, { label = "同" } } },
                    },
                },
                {
                    questions = {
                        { id = "bad\nid", question = "控制字符", options = { { label = "a" }, { label = "b" } } },
                    },
                },
                {
                    questions = {
                        { id = "q1", question = "未知字段", extra = 1, options = { { label = "a" }, { label = "b" } } },
                    },
                },
            }
            for _, bad in ipairs(invalid_cases) do
                assert.has_error(function()
                    local prepared = Arguments.prepare(ask_user, bad, "/workspace", {})
                    ask_user.prepare(prepared)
                end)
            end
        end)
    end)

    describe("ask_user 运行时挂起、回答、取消与关闭恢复", function()
        local h

        before_each(function()
            h = create_service_harness({ auto_resume = true })
            assert.are.equal(error_code.succ, h.req("AgentSnapshotReq", {}).ret)
        end)

        after_each(function()
            if h and h.scope then h.scope:restore() end
        end)

        it("ask_user 挂起等待单选/多选/补充回答，拒绝非法回答与并发 steer，作答后自动续跑", function()
            local seen_inputs = {}
            h.model_fn = function(index, _, input, on_delta)
                seen_inputs[index] = table.deep_copy(input)
                if index == 1 then
                    local call = {
                        type = "function_call",
                        call_id = "call-ask-1",
                        name = "ask_user",
                        arguments = cjson.encode({
                            questions = {
                                {
                                    id = "arch",
                                    question = "采用哪种架构？",
                                    multi_select = false,
                                    options = {
                                        { label = "轻量单服务", description = "最少依赖" },
                                        { label = "拆分微服务", description = "高隔离" },
                                    },
                                },
                                {
                                    id = "features",
                                    question = "需要哪些能力？",
                                    multi_select = true,
                                    options = {
                                        { label = "日志" },
                                        { label = "监控" },
                                    },
                                },
                                {
                                    id = "custom",
                                    question = "命名偏好？",
                                    multi_select = false,
                                    options = {
                                        { label = "简短" },
                                        { label = "详细" },
                                    },
                                },
                            },
                        }),
                    }
                    return "", nil, { output = { call }, calls = { call } }
                end
                on_delta("已按你的选择执行完毕", "2:0:0:text")
                return "已按你的选择执行完毕", nil, { output = {} }
            end

            local chat_res = h.req("AgentChatReq", {
                session_id = "",
                text = "帮我规划新模块",
                cloud_project = "项目",
                project_id = "project/" .. h.storage_key,
            })
            assert.are.equal(error_code.succ, chat_res.ret,
                cjson.encode({ err = chat_res.error, failures = h.failures }))
            local sid = chat_res.chat_session.session.id
            local user_app = h.instance.users[h.identity.username]
            local sess = user_app.sessions[sid]
            local run_id = sess.run.id

            -- 处于 waiting_user 状态，pending_question 已通过快照下发。
            assert.is_table(sess.run.pending_question)
            assert.are.equal("call-ask-1", sess.run.pending_question.call_id)
            assert.are.equal("waiting_user", sess.run.assistant.tool_calls[1].status)
            assert.are.equal("call-ask-1", sess:snapshot().session.pending_question.call_id)

            -- 等答期间不允许并发 steer。
            local blocked_steer = h.req("AgentChatReq", { session_id = sid, text = "顺便改一下" })
            assert.are.equal(error_code.server_busy, blocked_steer.ret)
            assert.matches("先回答", blocked_steer.error.message)

            -- 非法回答被拒绝（call_id 不匹配、单选多勾、无效选项、空白答案）。
            assert.are.equal(error_code.invalid_param, h.req("AgentQuestionAnswerReq", {
                session_id = sid,
                run_id = run_id,
                call_id = "wrong-call",
                answers = {},
            }).ret)
            assert.are.equal(error_code.invalid_param, h.req("AgentQuestionAnswerReq", {
                session_id = sid,
                run_id = run_id,
                call_id = "call-ask-1",
                answers = {
                    { question_id = "arch", selected = { "轻量单服务", "拆分微服务" }, other_text = "" },
                    { question_id = "features", selected = { "日志" }, other_text = "" },
                    { question_id = "custom", selected = {}, other_text = "用中文" },
                },
            }).ret)
            assert.are.equal(error_code.invalid_param, h.req("AgentQuestionAnswerReq", {
                session_id = sid,
                run_id = run_id,
                call_id = "call-ask-1",
                answers = {
                    { question_id = "arch", selected = { "不存在的选项" }, other_text = "" },
                    { question_id = "features", selected = { "日志" }, other_text = "" },
                    { question_id = "custom", selected = {}, other_text = "用中文" },
                },
            }).ret)
            assert.are.equal(error_code.invalid_param, h.req("AgentQuestionAnswerReq", {
                session_id = sid,
                run_id = run_id,
                call_id = "call-ask-1",
                answers = {
                    { question_id = "arch", selected = {}, other_text = "   " },
                    { question_id = "features", selected = { "日志" }, other_text = "" },
                    { question_id = "custom", selected = {}, other_text = "用中文" },
                },
            }).ret)

            -- 提交合法回答（单选 + 多选 + 纯自由补充），应清空 pending_question 并自动完成后续模型调用。
            local ans_res = h.req("AgentQuestionAnswerReq", {
                session_id = sid,
                run_id = run_id,
                call_id = "call-ask-1",
                answers = {
                    { question_id = "arch", selected = { "轻量单服务" }, other_text = "先跑通" },
                    { question_id = "features", selected = { "日志", "监控" }, other_text = "" },
                    { question_id = "custom", selected = {}, other_text = "统一小写" },
                },
            })
            assert.are.equal(error_code.succ, ans_res.ret)
            assert.is_nil(ans_res.chat_session.session.pending_question)

            -- 协程唤醒并完成后，会话进入完成态。
            assert.is_nil(sess.run)
            local assistant = sess.messages[2]
            assert.are.equal(enum.message_status.completed, assistant.status)
            assert.are.equal("已按你的选择执行完毕", assistant.content)
            assert.are.equal("completed", assistant.tool_calls[1].status)
            assert.matches("轻量单服务", assistant.tool_calls[1].output)
            assert.matches("日志、监控", assistant.tool_calls[1].output)
            assert.matches("统一小写", assistant.tool_calls[1].output)

            -- 第二轮模型输入收到了结构化问答结果。
            assert.are.equal(2, #seen_inputs)
            local last_item = seen_inputs[2][#seen_inputs[2]]
            assert.are.equal("function_call_output", last_item.type)
            local decoded_out = cjson.decode(last_item.output)
            assert.is_true(decoded_out.ok)
            assert.are.equal(3, #decoded_out.answers)
            assert.are.same({ "轻量单服务" }, decoded_out.answers[1].selected)
            assert.are.equal("先跑通", decoded_out.answers[1].other_text)
        end)

        it("ask_user 等待期间取消或关闭服务立即唤醒协程，无挂死；重启回放恢复为可继续会话", function()
            h.model_fn = function()
                local call = {
                    type = "function_call",
                    call_id = "call-ask-cancel",
                    name = "ask_user",
                    arguments = cjson.encode({
                        questions = {
                            {
                                id = "q1",
                                question = "确认继续？",
                                options = { { label = "是" }, { label = "否" } },
                            },
                        },
                    }),
                }
                return "", nil, { output = { call }, calls = { call } }
            end

            local res1 = h.req("AgentChatReq", {
                session_id = "",
                text = "待取消任务",
                cloud_project = "项目",
                project_id = "project/" .. h.storage_key,
            })
            local sid1 = res1.chat_session.session.id
            local user_app = h.instance.users[h.identity.username]
            local run1 = user_app.sessions[sid1].run
            assert.is_table(run1.pending_question)

            -- 取消后立即释放等待协程并结束任务。
            assert.are.equal(error_code.succ, h.req("AgentMessageCancelReq", {
                session_id = sid1,
                run_id = run1.id,
            }).ret)
            assert.is_nil(user_app.sessions[sid1].run)
            assert.are.equal(enum.message_status.cancelled, user_app.sessions[sid1].messages[2].status)
            assert.are.equal("cancelled", user_app.sessions[sid1].messages[2].tool_calls[1].status)

            -- 另一会话等答期间直接关闭服务（close），同样不会挂死；并验证持久化回放结果。
            local res2 = h.req("AgentChatReq", {
                session_id = "",
                text = "待重启中断任务",
                cloud_project = "项目",
                project_id = "project/" .. h.storage_key,
            })
            local sid2 = res2.chat_session.session.id
            local pre_close_docs = {}
            for _, doc in ipairs(h.db_docs) do
                if doc.session_id == sid2 then
                    pre_close_docs[#pre_close_docs + 1] = table.deep_copy(doc)
                end
            end

            assert.is_true(h.instance:close())
            assert.is_nil(user_app.sessions[sid2].run)

            -- 模拟服务在等答期间直接崩溃重启（只有 ask + response，没有 result 与 finish）：
            h.db_docs = pre_close_docs
            local Persistence = require("agent.persistence")
            Persistence.reload(user_app, user_app.sessions[sid2])
            local replayed = user_app.sessions[sid2]
            assert.is_false(replayed.read_only)
            local msg = replayed.messages[2]
            assert.are.equal(enum.message_status.failed, msg.status)
            assert.matches("排队插话", msg.error.message)
            assert.are.equal("interrupted", msg.tool_calls[1].status)
        end)
    end)

    describe("steer 受控时序：工具中排队、收尾兜底、5 条上限、重启回放、压缩与权限裁判", function()
        local h

        before_each(function()
            h = create_service_harness({ auto_resume = false, storage_key = string.rep("c", 32) })
            assert.are.equal(error_code.succ, h.req("AgentSnapshotReq", {}).ret)
        end)

        after_each(function()
            if h and h.scope then h.scope:restore() end
        end)

        it("工具中排队、收尾前兜底注入、5 条上限、重启回放、压缩与权限裁判全链路正确", function()
            local seen_inputs = {}
            h.tool_gate = true
            h.model_fn = function(index, _, input, on_delta)
                seen_inputs[index] = table.deep_copy(input)
                if index == 1 then
                    local call = {
                        type = "function_call",
                        call_id = "call-1",
                        name = "read_file",
                        arguments = '{"path":"a.txt"}',
                    }
                    return "", nil, { output = { call }, calls = { call } }
                elseif index == 2 then
                    on_delta("阶段一完成", "2:0:0:text")
                    coroutine.yield("before_finish")
                    return "阶段一完成", nil, { output = {} }
                end
                on_delta("按插话收尾", "3:0:0:text")
                return "按插话收尾", nil, { output = {} }
            end

            local created = h.req("AgentChatReq", {
                session_id = "",
                text = "初始目标",
                cloud_project = "项目",
                project_id = "project/" .. h.storage_key,
            })
            local sid = created.chat_session.session.id
            local sess = h.instance.users[h.identity.username].sessions[sid]

            -- 推进协程直到工具暂停。
            local ok, tag = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.are.equal("tool_pause", tag)

            -- 连续排队 5 条插话成功，第 6 条被拒绝。
            for i = 1, 5 do
                local r = h.req("AgentChatReq", { session_id = sid, text = "插话" .. i })
                assert.are.equal(error_code.succ, r.ret)
                assert.are.equal(i, #r.chat_session.session.pending_steers)
            end
            local overflow = h.req("AgentChatReq", { session_id = sid, text = "插话6" })
            assert.are.equal(error_code.server_busy, overflow.ret)
            assert.matches("上限", overflow.error.message)

            -- 恢复工具完成 -> 5 条插话全部落盘并注入模型第 2 次请求；第 2 次模型暂停于收尾前。
            ok, tag = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.are.equal("before_finish", tag)
            assert.are.equal(0, #sess.run.pending_steers)
            assert.are.equal(5, #sess.run.assistant.steers)

            -- 模型第 2 次输入尾部正好按顺序包含 5 条真实 user 消息。
            local in2 = seen_inputs[2]
            for i = 1, 5 do
                local item = in2[#in2 - 5 + i]
                assert.are.equal("user", item.role)
                assert.are.equal("插话" .. i, item.content)
            end

            -- 模型准备无工具结束前，再塞入第 6 条兜底插话 -> 主循环必须继续跑第 3 次模型调用！
            assert.are.equal(error_code.succ, h.req("AgentChatReq", { session_id = sid, text = "收尾纠偏" }).ret)
            ok = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.is_nil(sess.run)
            assert.are.equal(3, #seen_inputs)
            assert.are.equal("收尾纠偏", seen_inputs[3][#seen_inputs[3]].content)
            assert.are.equal(6, #sess.messages[2].steers)
            assert.are.equal(enum.message_status.completed, sess.messages[2].status)

            -- 验证重启回放完整还原 steers 与 saved_context。
            local user_app = h.instance.users[h.identity.username]
            local expected_context = table.deep_copy(sess.agent.messages)
            local Persistence = require("agent.persistence")
            Persistence.reload(user_app, sess)
            local replayed = user_app.sessions[sid]
            assert.is_false(replayed.read_only)
            assert.are.equal(6, #replayed.messages[2].steers)
            assert.are.equal("插话1", replayed.messages[2].steers[1].text)
            assert.are.equal("收尾纠偏", replayed.messages[2].steers[6].text)
            -- saved_context 只存对话回合（不含系统前缀），比较从首条用户提问开始的完整历史。
            local start_idx
            for i, item in ipairs(expected_context) do
                if item.role == "user" and item.source == "user" then
                    start_idx = i
                    break
                end
            end
            assert.is_number(start_idx)
            local expected_saved = {}
            for i = start_idx, #expected_context do
                expected_saved[#expected_saved + 1] = expected_context[i]
            end
            assert.are.equal(#expected_saved, #replayed.saved_context)
            local FilesHttp = require("agent.files_http")
            for i = 1, #expected_saved do
                local exp, got = FilesHttp.strip_for_persistence(expected_saved[i]),
                    table.deep_copy(replayed.saved_context[i])
                if exp.type == "function_call_output" and type(exp.output) == "string" then
                    exp.output = cjson.decode(exp.output)
                    got.output = cjson.decode(got.output)
                end
                assert.are.same(exp, got)
            end

            -- 验证上下文压缩与权限裁判均能按时间顺序看到真实 steer 原话（且不重复拼接旧提问）。
            local Compaction = require("agent.compaction")
            local recent_users = Compaction.collect_recent_users(replayed.saved_context, 128000)
            assert.are.equal("收尾纠偏", recent_users[#recent_users].content)
            assert.are.equal("插话1", recent_users[2].content)

            -- 验证权限裁判模型能按时间顺序看到插话且不会把初始提问重复拼到尾部。
            local judge_seen
            h.fake_llm.response_handler = function(_, input)
                judge_seen = input
                return '{"allowed":true,"reason":"符合用户插话指令"}', nil, { output = {} }
            end
            local Judge = require("agent.permission.llm_judge")
            local judge = Judge:new({ model = "perm" }, { timeout_ticks = 100 }, {
                permission_judge = "请判定权限",
            })
            local allowed, reason = judge:decide(
                { tool = "exec_command", cwd = "/workspace", args = { cmd = "echo hi" } },
                { history = replayed.saved_context, user_input = "收尾纠偏" },
                require("agent.run"):new()
            )
            assert.is_true(allowed)
            assert.matches("符合用户插话指令", reason)
            local judge_prompt = judge_seen[#judge_seen].content
            assert.matches("插话4", judge_prompt)
            assert.matches("插话5", judge_prompt)
            assert.matches("收尾纠偏", judge_prompt)
            -- 裁判只保留最近 3 条真实用户原话，且不会将过时的初始提问重新拼到尾部。
            assert.is_nil(judge_prompt:find("初始目标", 1, true))
            local _, count = judge_prompt:gsub("收尾纠偏", "")
            assert.are.equal(1, count)
        end)

        it("收尾窗口拒绝晚到插话并提示重试，运行失败时明确告知未执行的排队插话数量", function()
            h.tool_gate = true
            h.model_fn = function(index)
                if index == 1 then
                    local call = {
                        type = "function_call",
                        call_id = "call-fail-1",
                        name = "read_file",
                        arguments = '{"path":"a.txt"}',
                    }
                    return "", nil, { output = { call }, calls = { call } }
                end
                return nil, "模拟上游模型异常"
            end

            local created = h.req("AgentChatReq", {
                session_id = "",
                text = "触发失败测试",
                cloud_project = "项目",
                project_id = "project/" .. h.storage_key,
            })
            local sid = created.chat_session.session.id
            local sess = h.instance.users[h.identity.username].sessions[sid]

            local ok, tag = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.are.equal("tool_pause", tag)

            -- 在运行中排入 2 条插话后直接模拟模型进入收尾态 -> 晚到插话收到可重试提示
            assert.are.equal(error_code.succ, h.req("AgentChatReq", { session_id = sid, text = "插话A" }).ret)
            assert.are.equal(error_code.succ, h.req("AgentChatReq", { session_id = sid, text = "插话B" }).ret)
            sess.run.finalizing = true
            local late = h.req("AgentChatReq", { session_id = sid, text = "太晚了" })
            assert.are.equal(error_code.server_busy, late.ret)
            assert.is_true(late.error.retryable)
            assert.matches("收尾", late.error.message)

            -- 模拟在第二轮模型调用直接失败前仍有排队插话 -> 失败消息明确提示未执行条数
            sess.run.finalizing = false
            h.model_fn = function()
                coroutine.yield("model_pause")
                return nil, "上游超时"
            end
            ok, tag = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.are.equal("model_pause", tag)
            assert.are.equal(error_code.succ, h.req("AgentChatReq", { session_id = sid, text = "未执行插话1" }).ret)
            assert.are.equal(error_code.succ, h.req("AgentChatReq", { session_id = sid, text = "未执行插话2" }).ret)
            ok = coroutine.resume(h.tasks[1])
            assert.is_true(ok)
            assert.is_nil(sess.run)
            local assistant = sess.messages[2]
            assert.are.equal(enum.message_status.failed, assistant.status)
            assert.matches("2 条排队插话未执行", assistant.error.message)
        end)
    end)
end)
