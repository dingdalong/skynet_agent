local Scope = require("testkit.modules")
local error_code = require("error_code")
local cjson = require("cjson")
local protobuf = require("helper.protobuf")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

protobuf.load("../../common/proto", "agent/schema.proto")

describe("Token 用量统计（单次无重发写入、7 类用途、管理员视角与锁外查询）", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    it("Usage.record 遇数据库超时仅发起 1 次 RPC（绝不重发）且不抛错阻断主流程", function()
        local calls = {}
        scope = Scope.new({
            ["agent.usage"] = false,
            rpc = {
                call_timeout = function(ticks, addr, cmd, entry)
                    calls[#calls + 1] = { ticks = ticks, addr = addr, cmd = cmd, entry = entry }
                    return error_code.timeout
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Usage = require("agent.usage")
        local ok = Usage.record(
            { user_id = "u1", username = "alice" },
            "main",
            "p1/gpt",
            { input_tokens = 1200, cached_tokens = 800, output_tokens = 300, requests = 1 },
            1700000000
        )
        luassert.is_false(ok)
        luassert.are.equal(1, #calls)
        luassert.are.equal(".database", calls[1].addr)
        luassert.are.equal("inc_usage", calls[1].cmd)
        luassert.are.equal("alice", calls[1].entry.username)
        luassert.are.equal("main", calls[1].entry.purpose)
    end)

    it("Database:inc_usage 与 query_usage 覆盖全部 7 类用途（含 ai_review/subagent/monitor）并维护最新 username 排行", function()
        scope = Scope.new({
            database = false,
            log = { info = function() end, failure = function() end },
            ["database.base"] = {
                ctor = function() end,
                commands = {},
                get_collection = function(db, name) return db[name] end,
                collect = function(cursor)
                    local out = {}
                    while cursor:hasNext() do out[#out + 1] = cursor:next() end
                    return out
                end,
            },
            bson = { encode_order = function(...) return { ... } end },
        })
        local Database = require("database")
        local db_obj = Database:new()
        local docs = {}
        function db_obj:write(command, collection, _field, entry)
            luassert.are.equal("update", command)
            luassert.are.equal("usage_daily", collection)
            local id = entry.q._id
            local doc = docs[id]
            if not doc then
                doc = table.deep_copy(entry.u["$setOnInsert"])
                doc._id = id
                doc.input_tokens = 0
                doc.cached_tokens = 0
                doc.output_tokens = 0
                doc.requests = 0
                docs[id] = doc
            end
            for k, v in pairs(entry.u["$inc"]) do doc[k] = (doc[k] or 0) + v end
            for k, v in pairs(entry.u["$set"]) do doc[k] = v end
            return 1, 1
        end

        db_obj.db = {
            usage_daily = {
                find = function(_, filter)
                    local matched = {}
                    for _, doc in pairs(docs) do
                        local ok = true
                        if filter.user_id and doc.user_id ~= filter.user_id then ok = false end
                        if filter.date and filter.date["$gte"] and doc.date < filter.date["$gte"] then ok = false end
                        if ok then matched[#matched + 1] = table.deep_copy(doc) end
                    end
                    local idx = 0
                    return {
                        hasNext = function() return idx < #matched end,
                        next = function()
                            idx = idx + 1
                            return matched[idx]
                        end,
                        close = function() end,
                    }
                end,
            },
        }

        local purposes = { "main", "permission", "compaction", "title", "ai_review", "subagent", "monitor", "workflow" }
        for i, p in ipairs(purposes) do
            db_obj:inc_usage(nil, {
                date = "2026-12-25",
                user_id = "u1",
                username = "alice",
                model = "p1/gpt",
                purpose = p,
                input_tokens = 100 * i,
                cached_tokens = 50 * i,
                output_tokens = 20 * i,
                requests = 1,
                updated_at = 1000 + i,
            })
        end
        db_obj:inc_usage(nil, {
            date = "2026-12-25",
            user_id = "u2",
            username = "bob",
            model = "p1/mini",
            purpose = "ai_review",
            input_tokens = 5000,
            cached_tokens = 1000,
            output_tokens = 500,
            requests = 2,
            updated_at = 2000,
        })

        -- 普通用户仅查本人，不返回 by_user
        local me = db_obj:query_usage(nil, { user_id = "u1", since_date = "2026-12-19", include_users = false })
        luassert.are.equal(3600, me.total.input_tokens)
        luassert.are.equal(1800, me.total.cached_tokens)
        luassert.are.equal(720, me.total.output_tokens)
        luassert.are.equal(8, me.total.requests)
        luassert.are.equal(8, #me.by_purpose)
        luassert.are.same({}, me.by_user)

        -- 全站视角含全部用户排行及用户名（bob 用量最高排第 1）
        local all = db_obj:query_usage(nil, { since_date = "2026-12-19", include_users = true })
        luassert.are.equal(8600, all.total.input_tokens)
        luassert.are.equal(2, #all.by_user)
        luassert.are.equal("u2", all.by_user[1].user_id)
        luassert.are.equal("bob", all.by_user[1].username)
        luassert.are.equal("u1", all.by_user[2].user_id)
        luassert.are.equal("alice", all.by_user[2].username)
    end)

    it("非管理员请求 scope=all 被严格拒绝，且 AgentUsageSummaryReq 在用户串行锁外执行不阻塞停止任务", function()
        local storage_key = string.rep("d", 32)
        local tasks, next_id, random_id = {}, 0, 0
        local last_query_opts = nil
        local provider = {
            revision = "rev-u",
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
        local FakeAgent = require("class")()
        function FakeAgent:ctor(cfg)
            self.llm = { config = cfg }
            self.messages = {}
        end

        function FakeAgent:set_llm(cfg) self.llm = { config = cfg } end

        function FakeAgent:estimate_context_tokens() return 10 end

        function FakeAgent:close() end

        function FakeAgent:chat(_, _, run)
            coroutine.yield("running")
            if run.cancelled then return nil, require("agent.run").error("llm_cancelled", "用户已取消生成") end
            return "ok"
        end

        local function make_queue()
            local busy = false
            return function(fn, ...)
                luassert.is_false(busy, "串行锁重入")
                busy = true
                local ok, r1, r2 = pcall(fn, ...)
                busy = false
                if not ok then error(r1, 0) end
                return r1, r2
            end
        end

        scope = Scope.new({
            agent = false,
            ["agent.app"] = false,
            ["agent.handler"] = false,
            ["agent.session"] = false,
            ["agent.persistence"] = false,
            ["agent.projects"] = false,
            ["agent.usage"] = false,
            ["agent.tools"] = false,
            ["agent.agent"] = FakeAgent,
            ["agent.workspace"] = {
                valid_name = function() return true end,
                existing = function() return "/tmp/ws" end,
                create = function() return "/tmp/ws" end,
                binding = function(_, u, item) return { directory = u, project_id = item.id } end,
            },
            ["agent.tools.runtime"] = { release = function() end, release_all = function() end },
            ["skynet.crypt"] = {
                randomkey = function()
                    random_id = random_id + 1
                    return string.format("%08x", random_id)
                end,
                hexencode = function(v) return v end,
            },
            ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
            ["skynet.queue"] = make_queue,
            ["agent.prompts"] = {
                load_templates = function() return { base = "b", permission_judge = "p" } end,
            },
            ["etc.cfg"] = {
                agent = {
                    storage_limit_mib = 5120,
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = "/tmp/ws" },
                    permission = {},
                    max_message_length = 20000,
                    session_title_length = 24,
                },
            },
            skynet = {
                localname = function(n) return ({ [".app_endpoint"] = 10 })[n] end,
                now = function() return 100 end,
                timeout = function() end,
                genid = function()
                    next_id = next_id + 1
                    return next_id
                end,
                fork = function(cb) tasks[#tasks + 1] = coroutine.create(cb) end,
                error = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, _, cmd, a1, a2)
                    if cmd == "find_one" and a1 == "app_settings" then return error_code.succ, provider end
                    if cmd == "find" and a1 == "settings" then
                        return error_code.succ, {
                            {
                                _id = a2.user_id .. "/projects",
                                user_id = a2.user_id,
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
                    if cmd == "find" then return error_code.succ, {} end
                    if cmd == "query_usage" then
                        last_query_opts = a1
                        if a1.user_id ~= nil then
                            coroutine.yield("db_slow_usage")
                        end
                        return error_code.succ, {
                            total = { input_tokens = 300, cached_tokens = 100, output_tokens = 50, requests = 2 },
                            by_model = {
                                {
                                    key = "p1/m1",
                                    label = "p1/m1",
                                    usage = { input_tokens = 300, cached_tokens = 100, output_tokens = 50, requests = 2 },
                                },
                            },
                            by_purpose = {
                                {
                                    key = "ai_review",
                                    label = "ai_review",
                                    usage = { input_tokens = 300, cached_tokens = 100, output_tokens = 50, requests = 2 },
                                },
                                {
                                    key = "subagent",
                                    label = "subagent",
                                    usage = { input_tokens = 120, cached_tokens = 40, output_tokens = 30, requests = 1 },
                                },
                                {
                                    key = "monitor",
                                    label = "monitor",
                                    usage = { input_tokens = 80, cached_tokens = 20, output_tokens = 15, requests = 1 },
                                },
                            },
                            by_user = a1.include_users and {
                                {
                                    user_id = "u-alice",
                                    username = "alice",
                                    usage = { input_tokens = 300, cached_tokens = 100, output_tokens = 50, requests = 2 },
                                },
                            } or {},
                        }
                    end
                    return error_code.succ, 1
                end,
                send = function() return error_code.succ end,
            },
        })
        require("agent.tools").discover = function() return { specs = {}, by_name = {} } end
        local svc = require("agent"):new()
        svc:init()
        local user = { username = "alice", user_id = "u-alice", administrator = false }

        -- 1. 非管理员请求 scope="all" 必须被 fail-closed 拒绝
        local denied = svc:handle_request({ source = 10 }, user, "AgentUsageSummaryReq", {
            scope = "all",
            range = "7d",
        })
        luassert.are.equal(error_code.fail, denied.ret)
        luassert.matches("管理员", denied.error.message)

        -- 2. 启动运行中任务后，发起慢统计查询，期间同一用户取消任务立刻生效不阻塞
        svc:handle_request({ source = 10 }, user, "AgentSnapshotReq", {})
        local chat = svc:handle_request({ source = 10 }, user, "AgentChatReq", {
            cloud_project = "项目",
            text = "执行任务",
        })
        local sid = chat.chat_session.session.id
        local run_id = chat.chat_session.session.run_id
        luassert.is_true(coroutine.resume(tasks[1]))

        local usage_res
        local usage_co = coroutine.create(function()
            usage_res = svc:handle_request({ source = 10 }, user, "AgentUsageSummaryReq", {
                scope = "me",
                range = "7d",
            })
        end)
        local ok_u, tag = coroutine.resume(usage_co)
        luassert.is_true(ok_u)
        luassert.are.equal("db_slow_usage", tag)

        local cancel_res = svc:handle_request({ source = 10 }, user, "AgentMessageCancelReq", {
            session_id = sid,
            run_id = run_id,
        })
        luassert.are.equal(error_code.succ, cancel_res.ret)
        luassert.is_true(svc.users.alice.sessions[sid].run.cancelled)

        luassert.is_true(coroutine.resume(usage_co))
        luassert.are.equal(error_code.succ, usage_res.ret)
        luassert.are.equal("u-alice", last_query_opts.user_id)
        luassert.is_false(last_query_opts.include_users)
        luassert.are.equal("AI 审查", usage_res.by_purpose[1].label)
        luassert.are.equal("子智能体", usage_res.by_purpose[2].label)
        luassert.are.equal("任务监控", usage_res.by_purpose[3].label)
        assert(protobuf.encode("skynet.agent.v1.AgentUsageSummaryRes", usage_res))

        -- 3. 管理员查询 scope="all" 时不得传入 user_id 过滤，且返回全站用户排行
        local admin = { username = "root", user_id = "u-root", administrator = true }
        local all_res = svc:handle_request({ source = 10 }, admin, "AgentUsageSummaryReq", {
            scope = "all",
            range = "7d",
        })
        luassert.are.equal(error_code.succ, all_res.ret)
        luassert.is_nil(last_query_opts.user_id)
        luassert.is_true(last_query_opts.include_users)
        luassert.are.equal(1, #all_res.by_user)
        luassert.are.equal("alice", all_res.by_user[1].username)
        assert(protobuf.encode("skynet.agent.v1.AgentUsageSummaryRes", all_res))
    end)

    it("Base:stream 对 7 类用途（含 subagent/monitor）均上报 usage_daily 并向主任务 run.usage 累加（title 不计入 run.usage）", function()
        local recorded = {}
        local FakeAdapter = {
            new_client = function(cfg) return { config = cfg } end,
            stream = function(_client, _input, _on_text, _req)
                return "ok", nil, {
                    output = { { role = "assistant", content = "ok" } },
                    calls = {},
                    model = "gpt-5",
                    usage = {
                        input_tokens = 1000,
                        input_tokens_details = { cached_tokens = 600 },
                        output_tokens = 200,
                    },
                }
            end,
        }
        scope = Scope.new({
            ["agent.llm.base"] = false,
            ["agent.usage"] = false,
            ["agent.llm.limiter"] = {
                acquire = function()
                    return setmetatable({}, {
                        __index = { release = function() end },
                        __close = function() end,
                    }), nil
                end,
            },
            ["agent.llm.registry"] = {
                DEFAULT_API_MODE = "openai_responses",
                get_adapter = function() return FakeAdapter end,
            },
            rpc = {
                call_timeout = function(_, _, cmd, entry)
                    if cmd == "inc_usage" then recorded[#recorded + 1] = entry end
                    return error_code.succ, 1
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Base = require("agent.llm.base")
        local Run = require("agent.run")
        local cfg = {
            id = "p1/gpt-5",
            api_mode = "openai_responses",
            api_key = "k",
            base_url = "http://localhost",
            model = "gpt-5",
        }
        local run = Run:new()
        run.id = "r1"
        run.identity = { user_id = "u1", username = "alice" }

        for _, purpose in ipairs({ "main", "permission", "compaction", "ai_review", "title", "subagent", "monitor" }) do
            local base_purpose = purpose == "compaction" and "main" or purpose
            local cb = {
                on_text = function() end,
                no_retry = true,
                purpose = purpose == "compaction" and "compaction" or nil,
            }
            local out = Base:new(cfg, base_purpose):stream(
                { { role = "user", content = "hi" } },
                cb,
                run
            )
            luassert.are.equal("ok", out)
        end
        luassert.are.equal(7, #recorded)
        luassert.are.equal("compaction", recorded[3].purpose)
        luassert.are.equal("ai_review", recorded[4].purpose)
        luassert.are.equal("title", recorded[5].purpose)
        luassert.are.equal("subagent", recorded[6].purpose)
        luassert.are.equal("monitor", recorded[7].purpose)
        -- title 不计入单轮对话 run.usage，其余 6 类计入
        luassert.are.equal(6, run.usage.requests)
        luassert.are.equal(6000, run.usage.input_tokens)
        luassert.are.equal(3600, run.usage.cached_tokens)
        luassert.are.equal(1200, run.usage.output_tokens)
    end)
end)
