local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")
local FakeLlm = require("tests.support.fake_llm")
local error_code = require("error_code")
local cjson = require("cjson")
local protobuf = require("helper.protobuf")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

protobuf.load("../../common/proto", "agent/schema.proto")

describe("任务 1.4 可见的任务计划清单（update_plan）", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    local function setup_harness()
        local storage_key = string.rep("c", 32)
        local next_id, random_id = 0, 0
        local db_sessions, db_history, events = {}, {}, {}
        local read_file_calls = 0

        local provider = {
            revision = "rev-plan",
            schema_version = 2,
            default_model_id = "p1/m1",
            permission_model_id = "",
            providers = {
                {
                    id = "p1",
                    name = "供应商",
                    api_mode = "openai_responses",
                    base_url = "http://localhost",
                    api_key = "k",
                    reasoning_efforts = {},
                    models = { { id = "m1", name = "模型1" } },
                },
            },
        }

        local Runtime = require("class")()
        function Runtime:ctor() end

        function Runtime:project() return { workspace = "/workspace" } end

        function Runtime:prepare(tool, action, run, record)
            if tool.spec.name == "update_plan" then
                tool.prepare(action, self, run, record)
                return action
            end
            action.cwd = action.workspace
            action.needs_permission = false
            return action
        end

        function Runtime:execute(tool, action, run, record)
            if tool.spec.name == "update_plan" then
                return tool.execute(action, self, run, record)
            end
            read_file_calls = read_file_calls + 1
            record.status = "completed"
            record.output = "file-content"
            return { ok = true, output = "file-content" }
        end

        function Runtime:close() end

        function Runtime.release() end

        function Runtime.release_all() end

        local fake_llm, s = FakeLlm.new({
            agent = false,
            ["agent.agent"] = false,
            ["agent.session"] = false,
            ["agent.app"] = false,
            ["agent.handler"] = false,
            ["agent.persistence"] = false,
            ["agent.projects"] = false,
            ["agent.model_provider"] = false,
            ["agent.compaction"] = false,
            ["agent.permission.llm_judge"] = false,
            ["agent.run"] = false,
            ["agent.tools"] = false,
            ["agent.tools.buildin.update_plan"] = false,
            ["agent.tools.runtime"] = Runtime,
            ["agent.workspace"] = {
                valid_name = function(name) return name == "项目" end,
                existing = function() return "/tmp" end,
                create = function() return "/tmp" end,
                binding = function(_, u, item)
                    return { directory = u .. "/projects-by-id/" .. item.storage_key, project_id = item.id }
                end,
            },
            ["skynet.crypt"] = {
                randomkey = function()
                    random_id = random_id + 1
                    return string.format("%08x", random_id)
                end,
                hexencode = function(v) return v end,
            },
            ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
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
                    local ok, err = coroutine.resume(co)
                    if not ok then error(err, 0) end
                end,
                error = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, _, cmd, collection, a1, a2)
                    if cmd == "find_one" and collection == "app_settings" then
                        return error_code.succ, provider
                    end
                    if cmd == "find" and collection == "settings" then
                        return error_code.succ, {
                            {
                                _id = a1.user_id .. "/projects",
                                user_id = a1.user_id,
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
                    if cmd == "find" and collection == "sessions" then
                        local out = {}
                        for _, doc in pairs(db_sessions) do
                            if doc.user_id == a1.user_id then out[#out + 1] = table.deep_copy(doc) end
                        end
                        return error_code.succ, out
                    end
                    if cmd == "find_page" and collection == "history" then
                        local out = {}
                        for _, doc in ipairs(db_history) do
                            if doc.user_id == a1.user_id and doc.session_id == a1.session_id then
                                out[#out + 1] = table.deep_copy(doc)
                            end
                        end
                        return error_code.succ, { rows = out }
                    end
                    if cmd == "append_once" and collection == "history" then
                        db_history[#db_history + 1] = table.deep_copy(a1)
                        return error_code.succ, 1
                    end
                    if cmd == "store_fields" and collection == "sessions" then
                        local existing = db_sessions[a1._id] or table.deep_copy(a1)
                        for k, v in pairs(a2) do existing[k] = v end
                        db_sessions[a1._id] = existing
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
        scope = s

        local instance = require("agent"):new()
        instance:init()
        local identity = { username = "alice", user_id = "uid-alice" }
        return {
            instance = instance,
            fake_llm = fake_llm,
            events = events,
            db_history = db_history,
            get_read_file_calls = function() return read_file_calls end,
            req = function(name, body)
                local res = instance:handle_request({ source = 10 }, identity, name, body or {})
                assert(protobuf.encode("skynet.agent.v1." .. name:gsub("Req$", "Res"), res))
                return res
            end,
        }
    end

    it("update_plan 参数非法报错时不跳过同轮后续工具执行", function()
        local h = setup_harness()
        local turn_step = 0
        h.fake_llm.response_handler = function(_, input)
            if type(input[2]) == "table" and type(input[2].content) == "string"
                and input[2].content:find("<conversation_excerpt>", 1, true) then
                return "计划测试", nil, { output = { { role = "assistant", content = "计划测试" } }, calls = {} }
            end
            turn_step = turn_step + 1
            if turn_step == 1 then
                local bad_plan = {
                    type = "function_call",
                    call_id = "call-plan-bad",
                    name = "update_plan",
                    arguments = cjson.encode({
                        steps = { { title = "第一步", status = "invalid_status" } },
                    }),
                }
                local next_read = {
                    type = "function_call",
                    call_id = "call-read-1",
                    name = "read_file",
                    arguments = cjson.encode({ path = "README.md" }),
                }
                return "", nil, { output = { bad_plan, next_read }, calls = { bad_plan, next_read } }
            end
            return "已完成排查", nil, { output = { { role = "assistant", content = "已完成排查" } }, calls = {} }
        end

        h.req("AgentSnapshotReq")
        local res = h.req("AgentChatReq", { cloud_project = "项目", text = "帮我做个多步排查" })
        luassert.are.equal(error_code.succ, res.ret)
        -- 关键验证：尽管第一个 update_plan 参数非法失败，紧随其后的 read_file 仍照常执行未被跳过！
        luassert.are.equal(1, h.get_read_file_calls())
        local sess = h.instance.users.alice.sessions[res.chat_session.session.id]
        luassert.are.equal("failed", sess.messages[2].tool_calls[1].status)
        luassert.are.equal("completed", sess.messages[2].tool_calls[2].status)
    end)

    it("update_plan 落盘重启可还原，且已完成计划在新一轮提问时自动清空、未完成计划得以保留", function()
        local h = setup_harness()
        local round = 0
        h.fake_llm.response_handler = function(_, input)
            if type(input[2]) == "table" and type(input[2].content) == "string"
                and input[2].content:find("<conversation_excerpt>", 1, true) then
                return "多步任务计划", nil, { output = { { role = "assistant", content = "多步任务计划" } }, calls = {} }
            end
            round = round + 1
            if round == 1 then
                local call = {
                    type = "function_call",
                    call_id = "call-plan-1",
                    name = "update_plan",
                    arguments = cjson.encode({
                        steps = {
                            { title = "梳理代码", status = "done" },
                            { title = "编写改动", status = "in_progress" },
                            { title = "跑测试", status = "pending" },
                        },
                    }),
                }
                return "", nil, { output = { call }, calls = { call } }
            elseif round == 2 then
                return "第一阶段进度已同步", nil, {
                    output = { { role = "assistant", content = "第一阶段进度已同步" } },
                    calls = {},
                }
            elseif round == 3 then
                local call = {
                    type = "function_call",
                    call_id = "call-plan-2",
                    name = "update_plan",
                    arguments = cjson.encode({
                        steps = {
                            { title = "梳理代码", status = "done" },
                            { title = "编写改动", status = "done" },
                            { title = "跑测试", status = "skipped" },
                        },
                    }),
                }
                return "", nil, { output = { call }, calls = { call } }
            elseif round == 4 then
                return "全部收尾", nil, { output = { { role = "assistant", content = "全部收尾" } }, calls = {} }
            end
            return "新话题回复", nil, { output = { { role = "assistant", content = "新话题回复" } }, calls = {} }
        end

        h.req("AgentSnapshotReq")
        local r1 = h.req("AgentChatReq", { cloud_project = "项目", text = "第一轮任务" })
        local sid = r1.chat_session.session.id
        local sess = h.instance.users.alice.sessions[sid]
        luassert.are.equal(3, #sess.plan)
        luassert.are.equal("in_progress", sess.plan[2].status)

        -- 模拟重连重启重放 history，未完成计划精确恢复
        h.instance.users.alice = nil
        h.req("AgentSnapshotReq")
        local hist = h.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
        luassert.are.equal(3, #hist.chat_session.session.plan)
        luassert.are.equal("编写改动", hist.chat_session.session.plan[2].title)
        luassert.are.equal("in_progress", hist.chat_session.session.plan[2].status)

        -- 第二轮提问时上一轮计划仍未完成 -> 保留计划，随后模型全部标 done/skipped
        local r2 = h.req("AgentChatReq", { session_id = sid, text = "继续完成" })
        luassert.are.equal(error_code.succ, r2.ret)
        luassert.are.equal("done", h.instance.users.alice.sessions[sid].plan[2].status)
        luassert.are.equal("skipped", h.instance.users.alice.sessions[sid].plan[3].status)

        -- 第三轮发起新话题时，上轮已全部结束的计划自动清空（内存与重放一致）
        local r3 = h.req("AgentChatReq", { session_id = sid, text = "开启新话题" })
        luassert.are.equal(error_code.succ, r3.ret)
        luassert.are.same({}, h.instance.users.alice.sessions[sid].plan)

        h.instance.users.alice = nil
        h.req("AgentSnapshotReq")
        local hist3 = h.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
        luassert.is_nil(hist3.chat_session.session.plan)
    end)
end)
