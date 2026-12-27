local Scope = require("testkit.modules")
local error_code = require("error_code")
local cjson = require("cjson")
local enum = require("enum")
local protobuf = require("helper.protobuf")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

protobuf.load("../../common/proto", "agent/schema.proto")

describe("任务 1.2 会话管理、自动标题、锁外检索与流式导出", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    ---搭建带内存 Mongo 模拟的 AgentService 测试环境。
    ---@param opts table?
    local function setup_env(opts)
        opts = opts or {}
        if scope then scope:restore() end
        local storage_key = string.rep("b", 32)
        local tasks, events, next_id, random_id = {}, {}, 0, 0
        local db_sessions, db_history = {}, {}
        local find_page_calls = 0
        local llm_title_calls = {}
        local now_sec = opts.now_sec or 1700000000

        local provider = {
            revision = "rev-1",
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
                    reasoning_efforts = { "low", "medium", "high" },
                    models = { { id = "m1", name = "模型1" } },
                },
            },
        }

        local FakeAgent = require("class")()
        function FakeAgent:ctor(llm_config, prompt_templates, options)
            self.messages = {}
            self.llm = { config = llm_config }
            self.templates = prompt_templates
            self.options = options
            self.project_loaded = false
        end

        function FakeAgent:set_llm(main) self.llm = { config = main } end

        function FakeAgent:estimate_context_tokens() return 100 end

        function FakeAgent:close() end

        function FakeAgent:chat(text, on_delta, run)
            if opts.chat_yield then coroutine.yield("chat_running") end
            if run.cancelled then return nil, require("agent.run").error("llm_cancelled", "用户已取消生成") end
            local reply = opts.reply or ("收到：" .. text)
            on_delta(reply, "1:0:0:text")
            if run.owner then
                run.owner:record("response", {
                    run = run.id,
                    text = reply,
                    calls = {},
                    items = {
                        { role = "user",      content = text,  source = "user" },
                        { role = "assistant", content = reply, source = "model" },
                    },
                })
            end
            return reply
        end

        local FakeLlmBase = require("class")()
        function FakeLlmBase:ctor(cfg, purpose)
            self.config = cfg
            self.purpose = purpose
        end

        function FakeLlmBase:stream(messages, callbacks, _run, options)
            llm_title_calls[#llm_title_calls + 1] = {
                purpose = self.purpose,
                config = self.config,
                messages = messages,
                callbacks = callbacks,
                options = options,
            }
            if opts.title_yield then coroutine.yield("title_llm") end
            if opts.title_error then return nil, opts.title_error end
            return opts.title_reply or "排查登录接口超时"
        end

        local locks = {}
        local function make_queue()
            local busy = false
            return function(fn, ...)
                luassert.is_false(busy, "串行队列重入")
                busy = true
                local ok, r1, r2, r3 = pcall(fn, ...)
                busy = false
                if not ok then error(r1, 0) end
                return r1, r2, r3
            end
        end

        local search_hook = opts.search_hook

        scope = Scope.new({
            agent = false,
            ["agent.app"] = false,
            ["agent.handler"] = false,
            ["agent.session"] = false,
            ["agent.persistence"] = false,
            ["agent.files_http"] = false,
            ["agent.projects"] = false,
            ["agent.tools"] = false,
            ["agent.agent"] = FakeAgent,
            ["agent.llm.base"] = FakeLlmBase,
            ["agent.workspace"] = {
                valid_name = function(name) return type(name) == "string" and name ~= "" end,
                existing = function() return "/tmp/test-ws" end,
                create = function() return "/tmp/test-ws" end,
                binding = function(_, u, item)
                    return { directory = u .. "/projects-by-id/" .. item.storage_key, project_id = item.id }
                end,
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
            ["skynet.queue"] = function()
                local q = make_queue()
                locks[#locks + 1] = q
                return q
            end,
            ["agent.prompts"] = {
                load_templates = function()
                    return {
                        base = "base",
                        tools = "tools",
                        permissions = "perm",
                        permission_judge = "judge",
                        compaction = "compact",
                        ai_review = "review",
                        title_summary = "总结标题",
                    }
                end,
                title_summary_messages = function(_, u, a)
                    return {
                        { role = "system", content = "总结标题" },
                        { role = "user", content = u .. "\n" .. a },
                    }
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    storage_limit_mib = 5120,
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = "/tmp/test-ws" },
                    permission = {},
                    max_message_length = 20000,
                    session_title_length = 24,
                },
            },
            skynet = {
                localname = function(name) return ({ [".app_endpoint"] = 10 })[name] end,
                now = function() return now_sec * 100 end,
                timeout = function() end,
                genid = function()
                    next_id = next_id + 1
                    return next_id
                end,
                fork = function(cb) tasks[#tasks + 1] = coroutine.create(cb) end,
                sleep = function() coroutine.yield("sleep") end,
                yield = function() end,
                error = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_timeout = function(_, _, cmd, a1, a2, a3, a4)
                    if cmd == "find_one" and a1 == "app_settings" then
                        return error_code.succ, provider
                    end
                    if cmd == "find" and a1 == "settings" then
                        return error_code.succ, {
                            {
                                _id = a2.user_id .. "/projects",
                                user_id = a2.user_id,
                                schema_version = 1,
                                catalog = cjson.encode({
                                    records = {
                                        ["cloud/演示项目"] = {
                                            id = "project/" .. storage_key,
                                            cloud_project = "演示项目",
                                            storage_key = storage_key,
                                        },
                                    },
                                }),
                            },
                        }
                    end
                    if cmd == "find_one" and a1 == "sessions" then
                        local doc = db_sessions[a2._id]
                        return error_code.succ, doc and table.deep_copy(doc) or nil
                    end
                    if cmd == "find" and a1 == "sessions" then
                        local out = {}
                        for _, doc in pairs(db_sessions) do
                            if doc.user_id == a2.user_id then out[#out + 1] = table.deep_copy(doc) end
                        end
                        return error_code.succ, out
                    end
                    if cmd == "find" and a1 == "history" then
                        local out = {}
                        local gt_seq = type(a2.seq) == "table" and a2.seq["$gt"] or nil
                        local lte_seq = type(a2.seq) == "table" and a2.seq["$lte"] or nil
                        local need_rewind = type(a2.rewind_to) == "table" and a2.rewind_to["$exists"] == true
                        for _, doc in ipairs(db_history) do
                            if doc.user_id == a2.user_id and doc.session_id == a2.session_id
                                and (not gt_seq or doc.seq > gt_seq)
                                and (not lte_seq or doc.seq <= lte_seq)
                                and (not need_rewind or doc.rewind_to ~= nil) then
                                out[#out + 1] = table.deep_copy(doc)
                            end
                        end
                        local desc = type(a3) == "table" and type(a3.sort) == "table" and a3.sort.seq == -1
                        table.sort(out, function(x, y)
                            if desc then return x.seq > y.seq end
                            return x.seq < y.seq
                        end)
                        local limit = type(a3) == "table" and a3.limit or 10000
                        while #out > limit do table.remove(out) end
                        return error_code.succ, out
                    end
                    if cmd == "find_page" and a1 == "history" then
                        find_page_calls = find_page_calls + 1
                        local out = {}
                        for _, doc in ipairs(db_history) do
                            if doc.user_id == a2.user_id and doc.session_id == a2.session_id then
                                out[#out + 1] = table.deep_copy(doc)
                            end
                        end
                        return error_code.succ, { rows = out }
                    end
                    if cmd == "append_once" and a1 == "history" then
                        db_history[#db_history + 1] = table.deep_copy(a2)
                        return error_code.succ, 1
                    end
                    if cmd == "store_fields" and a1 == "sessions" then
                        local existing = db_sessions[a2._id]
                        if not existing then
                            if type(a4) == "table" and a4.upsert == false then
                                return error_code.succ, 0
                            end
                            existing = table.deep_copy(a2)
                            db_sessions[a2._id] = existing
                        end
                        for k, v in pairs(a3) do existing[k] = v end
                        return error_code.succ, 1
                    end
                    if cmd == "search_history" then
                        if search_hook then return search_hook(a1, a2, a3) end
                        return error_code.succ, {}
                    end
                    return error_code.succ, 1
                end,
                send = function(_, command, username, name, args)
                    if command == "publish" then
                        events[#events + 1] = { username = username, name = name, args = args }
                    end
                    return error_code.succ
                end,
            },
        })
        require("agent.tools").discover = function() return { specs = {}, by_name = {} } end
        local Service = require("agent")
        local service = Service:new()
        service:init()
        return {
            service = service,
            tasks = tasks,
            events = events,
            db_sessions = db_sessions,
            db_history = db_history,
            llm_title_calls = llm_title_calls,
            get_find_page_calls = function() return find_page_calls end,
            reset_find_page_calls = function() find_page_calls = 0 end,
            req = function(name, args, username)
                local u = username or "alice"
                return service:handle_request({ source = 10 }, { username = u, user_id = "u-" .. u }, name, args or {})
            end,
        }
    end

    it("清洗自动标题：去除引号/前缀/多行并限制 2-24 字符", function()
        local env = setup_env()
        local _ = env
        local Session = require("agent.session")
        luassert.are.equal("排查登录超时问题", Session.sanitize_generated_title('标题：「排查登录超时问题」\n第二行'))
        luassert.are.equal("Fix OAuth callback", Session.sanitize_generated_title('Title: "**Fix OAuth callback**"'))
        luassert.is_nil(Session.sanitize_generated_title("好"))
        luassert.is_nil(Session.sanitize_generated_title("   "))
        local long_title = Session.sanitize_generated_title(string.rep("测", 40))
        luassert.are.equal(24, utf8.len(long_title))
    end)

    it("第二轮发送短消息不覆写标题，且首轮完成异步自动总结标题", function()
        local env = setup_env({ title_reply = "重构会话持久化逻辑" })
        env.req("AgentSnapshotReq")
        local first_res = env.req("AgentChatReq", {
            cloud_project = "演示项目",
            text = "帮我梳理会话持久化模块并准备重构",
        })
        luassert.are.equal(error_code.succ, first_res.ret)
        local sid = first_res.chat_session.session.id
        luassert.are.equal("帮我梳理会话持久化模块并准备重构", first_res.chat_session.session.title)

        -- 完成首轮对话：会 fork 自动总结标题协程
        luassert.are.equal(1, #env.tasks)
        luassert.is_true(coroutine.resume(env.tasks[1]))
        luassert.are.equal(2, #env.tasks)
        luassert.is_true(coroutine.resume(env.tasks[2]))

        -- 核对 LLM 自动标题参数（no_retry、无 tools、无思考深度、10s 超时）
        luassert.are.equal(1, #env.llm_title_calls)
        luassert.are.equal("title", env.llm_title_calls[1].purpose)
        luassert.is_true(env.llm_title_calls[1].callbacks.no_retry)
        luassert.is_nil(env.llm_title_calls[1].options)
        luassert.are.equal("", env.llm_title_calls[1].config.reasoning_effort)
        luassert.are.equal(1000, env.llm_title_calls[1].config.request_timeout_ticks)

        local session = env.service.users.alice.sessions[sid]
        luassert.are.equal("重构会话持久化逻辑", session.title)
        luassert.is_true(session.title_auto_generated)
        luassert.is_false(session.title_locked)

        -- 第二轮发“好的”，标题保持不变
        local second_res = env.req("AgentChatReq", { session_id = sid, text = "好的" })
        luassert.are.equal(error_code.succ, second_res.ret)
        luassert.are.equal("重构会话持久化逻辑", second_res.chat_session.session.title)
        luassert.is_true(coroutine.resume(env.tasks[3]))
        luassert.are.equal(1, #env.llm_title_calls) -- 不会二次触发自动总结

        -- 验证 history 写入了 created_at 和 search_text
        local ask_doc = env.db_history[1]
        luassert.is_number(ask_doc.created_at)
        luassert.are.equal("帮我梳理会话持久化模块并准备重构", ask_doc.search_text)
    end)

    it("用户手动改名后自动标题不得覆写，且重连重载历史绝不覆写标题/置顶/锁定", function()
        local env = setup_env({ title_yield = true, title_reply = "模型想覆盖的标题" })
        env.req("AgentSnapshotReq")
        local created = env.req("AgentChatReq", { cloud_project = "演示项目", text = "最初的问题" })
        local sid = created.chat_session.session.id
        luassert.is_true(coroutine.resume(env.tasks[1]))
        -- 启动自动总结标题协程，在请求模型期间挂起
        luassert.are.equal(2, #env.tasks)
        local ok_start, tag = coroutine.resume(env.tasks[2])
        luassert.is_true(ok_start)
        luassert.are.equal("title_llm", tag)

        -- 等待期间用户手动重命名并置顶
        local renamed = env.req("AgentSessionUpdateReq", { session_id = sid, title = "我锁定的手工标题" })
        luassert.are.equal(error_code.succ, renamed.ret)
        luassert.are.equal("我锁定的手工标题", renamed.chat_session.session.title)
        luassert.is_true(renamed.chat_session.session.title_locked)

        local pinned = env.req("AgentSessionUpdateReq", { session_id = sid, pinned = true })
        luassert.are.equal(error_code.succ, pinned.ret)
        luassert.is_true(pinned.chat_session.session.pinned)

        -- 自动标题协程恢复返回，因已锁定绝不覆盖
        luassert.is_true(coroutine.resume(env.tasks[2]))
        luassert.are.equal("我锁定的手工标题", env.service.users.alice.sessions[sid].title)

        -- 模拟重连重新加载用户（Store.restore -> unloaded -> 重命名/置顶不触发 find_page -> 打开会话 Store.reload）
        env.service.users.alice = nil
        local snap = env.req("AgentSnapshotReq")
        luassert.are.equal(error_code.succ, snap.ret)
        luassert.are.equal("我锁定的手工标题", snap.snapshot.chat_sessions[1].session.title)
        luassert.is_true(snap.snapshot.chat_sessions[1].session.pinned)
        luassert.is_true(snap.snapshot.chat_sessions[1].session.title_locked)

        -- 对未加载会话置顶/取消置顶不触发 find_page 历史重放
        env.reset_find_page_calls()
        local repin = env.req("AgentSessionUpdateReq", { session_id = sid, pinned = true })
        luassert.are.equal(error_code.succ, repin.ret)
        luassert.are.equal(0, env.get_find_page_calls())

        -- 真正打开会话触发 Store.reload 重放旧 history，sessions 权威字段保持原样
        local hist = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
        luassert.are.equal(error_code.succ, hist.ret)
        luassert.are.equal(1, env.get_find_page_calls())
        luassert.are.equal("我锁定的手工标题", hist.chat_session.session.title)
        luassert.is_true(hist.chat_session.session.pinned)
        luassert.is_true(hist.chat_session.session.title_locked)
        -- 数据库中 sessions 集合也未被回补成“最初的问题”
        local stored_meta = env.db_sessions["u-alice/" .. sid]
        luassert.are.equal("我锁定的手工标题", stored_meta.title)
        luassert.is_true(stored_meta.pinned)
        luassert.is_true(stored_meta.title_locked)
    end)

    it("AgentSessionSearchReq 在用户串行锁外执行，数据库慢查不阻塞同一用户的停止任务请求", function()
        local search_co
        local env = setup_env({
            chat_yield = true,
            search_hook = function(uid, q)
                luassert.are.equal("u-alice", uid)
                luassert.are.equal("超时", q)
                coroutine.yield("db_slow_search")
                return error_code.succ, {
                    {
                        session_id = "s-new",
                        title = "较新会话",
                        cloud_project = "演示项目",
                        snippet = "…超时处理…",
                        matched_at = 2000,
                    },
                    {
                        session_id = "s-old",
                        title = "较旧会话",
                        cloud_project = "演示项目",
                        snippet = "…旧超时…",
                        matched_at = 1000,
                    },
                }
            end,
        })
        env.req("AgentSnapshotReq")
        local chat = env.req("AgentChatReq", { cloud_project = "演示项目", text = "长任务" })
        local sid = chat.chat_session.session.id
        local run_id = chat.chat_session.session.run_id
        -- 启动任务让其运行中挂起
        luassert.is_true(coroutine.resume(env.tasks[1]))

        -- 发起慢搜索协程并停在数据库查询中
        local search_res
        search_co = coroutine.create(function()
            search_res = env.req("AgentSessionSearchReq", { query = "超时", limit = 10 })
        end)
        local ok_s, tag = coroutine.resume(search_co)
        luassert.is_true(ok_s)
        luassert.are.equal("db_slow_search", tag)

        -- 慢搜索仍未返回时，同一用户的 AgentMessageCancelReq 立刻成功执行（不排队）
        local cancel_res = env.req("AgentMessageCancelReq", { session_id = sid, run_id = run_id })
        luassert.are.equal(error_code.succ, cancel_res.ret)
        luassert.is_true(env.service.users.alice.sessions[sid].run.cancelled)

        -- 搜索返回按时间倒序的命中结果
        luassert.is_true(coroutine.resume(search_co))
        luassert.are.equal(error_code.succ, search_res.ret)
        luassert.are.equal(2, #search_res.hits)
        luassert.are.equal("s-new", search_res.hits[1].session_id)
        luassert.are.equal("s-old", search_res.hits[2].session_id)
    end)

    it("GET /sessions/export 按 seq 顺序流式导出 Markdown，跨用户越权返回 404", function()
        local env = setup_env()
        env.req("AgentSnapshotReq", {}, "alice")
        local chat = env.req("AgentChatReq", { cloud_project = "演示项目", text = "第一句提问" }, "alice")
        local sid = chat.chat_session.session.id
        luassert.is_true(coroutine.resume(env.tasks[1]))

        -- 跨用户 bob 尝试导出 alice 的会话 -> 404
        local FilesHttp = require("agent.files_http")
        local denied = FilesHttp.open(env.service, { source = 10 }, { username = "bob", user_id = "u-bob" }, "st-1", {
            method = "GET",
            path = "/sessions/export",
            query = "session_id=" .. sid,
        })
        luassert.is_true(denied.done)
        luassert.are.equal(404, denied.status)

        -- alice 本人流式导出 Markdown
        local opened = FilesHttp.open(env.service, { source = 10 }, { username = "alice", user_id = "u-alice" }, "st-2",
            {
                method = "GET",
                path = "/sessions/export",
                query = "session_id=" .. sid,
            })
        luassert.are.equal("download", opened.mode)
        luassert.are.equal(200, opened.status)
        luassert.matches("text/markdown", opened.headers["content-type"])

        local chunks = {}
        while true do
            local piece = FilesHttp.read(env.service, "st-2")
            luassert.is_nil(piece.error)
            chunks[#chunks + 1] = piece.chunk or ""
            if piece.eof then break end
        end
        local md = table.concat(chunks)
        luassert.is_not_nil(md:find("# 第一句提问", 1, true))
        luassert.is_not_nil(md:find("第一句提问", 1, true))
        luassert.is_not_nil(md:find("收到：第一句提问", 1, true))

        -- 写入一条带 rewind_to=0 的新首轮与一轮并发追加：导出跳过作废记录，且锁定 max_seq 不受导出中途并发重发影响
        env.db_history[#env.db_history + 1] = {
            _id = "u-alice/" .. sid .. "/4",
            user_id = "u-alice",
            session_id = sid,
            seq = 4,
            schema_version = 1,
            kind = "ask",
            rewind_to = 0,
            created_at = 1700000010000,
            payload = cjson.encode({
                run = "r-new",
                message = "a-new",
                user_message = "u-new",
                text = "重发后的有效提问",
                model_id = "p1/m1",
                cloud_project = "演示项目",
                time = 1700000010000,
            }),
        }
        local open2 = env.service:handle_http_open(
            { source = 10 },
            { username = "alice", user_id = "u-alice" },
            "stream-export-rw",
            { method = "GET", path = "/sessions/export", query = "session_id=" .. sid, content_length = 0 }
        )
        luassert.are.equal(200, open2.status)
        local chunks2 = {}
        while true do
            local r = env.service:handle_http_read({ source = 10 }, "stream-export-rw")
            luassert.is_nil(r.error)
            if r.chunk then chunks2[#chunks2 + 1] = r.chunk end
            if r.eof then break end
        end
        local md2 = table.concat(chunks2)
        luassert.is_not_nil(md2:find("重发后的有效提问", 1, true))
        luassert.is_nil(md2:find("收到：第一句提问", 1, true))

        -- 外部内核工具事件（external_tool_start / external_tool_result）也必须完整出现在导出 Markdown 中
        env.db_history[#env.db_history + 1] = {
            _id = "u-alice/" .. sid .. "/5",
            user_id = "u-alice",
            session_id = sid,
            seq = 5,
            schema_version = 1,
            kind = "external_tool_start",
            created_at = 1700000011000,
            payload = cjson.encode({
                run = "r-new",
                id = "ext-t1",
                tool = { id = "ext-t1", name = "exec_command", arguments = '{"cmd":"echo ok"}' },
                time = 1700000011000,
            }),
        }
        env.db_history[#env.db_history + 1] = {
            _id = "u-alice/" .. sid .. "/6",
            user_id = "u-alice",
            session_id = sid,
            seq = 6,
            schema_version = 1,
            kind = "external_tool_result",
            created_at = 1700000012000,
            payload = cjson.encode({
                run = "r-new",
                id = "ext-t1",
                tool = { id = "ext-t1", name = "exec_command", status = "completed" },
                result = { ok = true, status = "completed", output = "ext-tool-output-ok" },
                time = 1700000012000,
            }),
        }
        local open3 = env.service:handle_http_open(
            { source = 10 },
            { username = "alice", user_id = "u-alice" },
            "stream-export-ext",
            { method = "GET", path = "/sessions/export", query = "session_id=" .. sid, content_length = 0 }
        )
        luassert.are.equal(200, open3.status)
        local chunks3 = {}
        while true do
            local r = env.service:handle_http_read({ source = 10 }, "stream-export-ext")
            luassert.is_nil(r.error)
            if r.chunk then chunks3[#chunks3 + 1] = r.chunk end
            if r.eof then break end
        end
        local md3 = table.concat(chunks3)
        luassert.is_not_nil(md3:find("调用工具：`exec_command`", 1, true))
        luassert.is_not_nil(md3:find("工具结果（`exec_command`）：completed", 1, true))
        luassert.is_not_nil(md3:find("ext-tool-output-ok", 1, true))
    end)

    it("Database:search_history 走部分索引一次查重发、只按 created_at 排序、作废不占 500 预算且不吞同会话有效命中", function()
        local db_scope = Scope.new({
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
            bson = {
                encode_order = function(...) return { ... } end,
            },
        })
        local ok, err = pcall(function()
            local Database = require("database")
            local db_obj = Database:new()
            local captured_filter, captured_sort, captured_limit, captured_session_filter
            local rewind_query_count = 0
            -- 构造 500 条已作废的最新命中 + 第 501 条仍有效的更早命中（同会话 s2），以及 s1 的有效命中
            local rewind_rows = {
                { session_id = "s2", seq = 600, rewind_to = 1 },
            }
            local history_rows = {}
            for i = 501, 2, -1 do
                history_rows[#history_rows + 1] = {
                    session_id = "s2",
                    seq = i,
                    created_at = 10000 + i,
                    search_text = "已作废的 foo.bar[1] 内容 #" .. i,
                }
            end
            history_rows[#history_rows + 1] = {
                session_id = "s2",
                seq = 1,
                created_at = 3000,
                search_text = "前面很多中文内容关于 foo.bar[1] 的有效修复说明在这里",
            }
            history_rows[#history_rows + 1] = {
                session_id = "s1",
                seq = 1,
                created_at = 1000,
                search_text = "另一个会话 foo.bar[1] 记录",
            }
            local session_rows = {
                { _id = "u-alice/s2", session_id = "s2", title = "会话二", cloud_project = "项目B" },
                { _id = "u-alice/s1", session_id = "s1", title = "会话一", cloud_project = "项目A" },
            }
            local function make_cursor(rows, capture_sort_limit)
                local idx = 0
                local cur = {
                    sort = function(self, s)
                        if capture_sort_limit then captured_sort = s end
                        return self
                    end,
                    limit = function(self, n)
                        if capture_sort_limit then captured_limit = n end
                        return self
                    end,
                    hasNext = function() return idx < #rows end,
                    next = function()
                        idx = idx + 1
                        return rows[idx]
                    end,
                    close = function() end,
                }
                return cur
            end
            db_obj.db = {
                history = {
                    find = function(_, filter)
                        if type(filter.rewind_to) == "table" and filter.rewind_to["$exists"] == true then
                            rewind_query_count = rewind_query_count + 1
                            return make_cursor(rewind_rows, false)
                        end
                        captured_filter = filter
                        return make_cursor(history_rows, true)
                    end,
                },
                sessions = {
                    find = function(_, filter)
                        captured_session_filter = filter
                        return make_cursor(session_rows, false)
                    end,
                },
            }
            local hits = db_obj:search_history(nil, "u-alice", "foo.bar[1]", 10)
            luassert.are.equal(1, rewind_query_count)
            luassert.are.equal("u-alice", captured_filter.user_id)
            luassert.are.equal("foo\\.bar\\[1\\]", captured_filter.search_text["$regex"])
            -- 只按 created_at 倒序，不带 seq 避免全量归并排序溢盘；安全阀 5000
            luassert.are.same({ "created_at", -1 }, captured_sort)
            luassert.are.equal(5000, captured_limit)
            -- sessions 回查走 _id.$in 主键索引
            luassert.are.same({ "u-alice/s2", "u-alice/s1" }, captured_session_filter._id["$in"])
            -- 500 条作废记录不占预算也不置 seen，成功搜出第 501 条有效记录和 s1
            luassert.are.equal(2, #hits)
            luassert.are.equal("s2", hits[1].session_id)
            luassert.are.equal("会话二", hits[1].title)
            luassert.are.equal(3000, hits[1].matched_at)
            luassert.is_not_nil(hits[1].snippet:find("有效修复说明", 1, true))
            luassert.is_nil(hits[1].snippet:find("已作废", 1, true))
            luassert.is_not_nil(utf8.len(hits[1].snippet))
            luassert.are.equal("s1", hits[2].session_id)
            luassert.are.equal("会话一", hits[2].title)
        end)
        db_scope:restore()
        luassert.is_true(ok, tostring(err))
    end)

    it("Database:init 复用 ensure_indexes，search_history 跳过损坏 rewind_to 会话并留痕，session_export 遇损坏直接报错留痕", function()
        local failures = {}
        local ensured = {}
        local db_scope = Scope.new({
            database = false,
            log = {
                info = function() end,
                failure = function(tag, action, err)
                    failures[#failures + 1] = { tag = tag, action = action, err = err }
                end,
            },
            ["database.base"] = {
                ctor = function() end,
                init = function() end,
                commands = {},
                ensure_collection = function() end,
                ensure_indexes = function(_, col, specs)
                    ensured[col] = specs
                end,
                get_collection = function(db, name) return db[name] end,
                collect = function(cursor)
                    local out = {}
                    while cursor:hasNext() do out[#out + 1] = cursor:next() end
                    return out
                end,
            },
            bson = {
                encode_order = function(...) return { ... } end,
            },
        })
        local ok, err = pcall(function()
            local Database = require("database")
            local db_obj = Database:new()
            db_obj.db = {}
            db_obj:init()
            luassert.is_table(ensured.sessions)
            luassert.is_table(ensured.history)
            luassert.is_table(ensured.settings)
            luassert.is_table(ensured.usage_daily)
            luassert.is_table(ensured.history[4].partialFilterExpression)

            -- 构造损坏的 rewind_to（rewind_to >= seq）与正常会话 s_ok
            local function make_cursor(rows)
                local idx = 0
                return {
                    sort = function(self) return self end,
                    limit = function(self) return self end,
                    hasNext = function() return idx < #rows end,
                    next = function()
                        idx = idx + 1
                        return rows[idx]
                    end,
                    close = function() end,
                }
            end
            db_obj.db = {
                history = {
                    find = function(_, filter)
                        if type(filter.rewind_to) == "table" and filter.rewind_to["$exists"] == true then
                            return make_cursor({
                                { session_id = "s-corrupt", seq = 3, rewind_to = 3 },
                            })
                        end
                        return make_cursor({
                            { session_id = "s-corrupt", seq = 1, created_at = 2000, search_text = "目标关键词 在损坏会话" },
                            { session_id = "s-ok", seq = 1, created_at = 1000, search_text = "目标关键词 在健康会话" },
                        })
                    end,
                },
                sessions = {
                    find = function()
                        return make_cursor({
                            { _id = "u-alice/s-ok", session_id = "s-ok", title = "健康会话", cloud_project = "" },
                        })
                    end,
                },
            }
            local hits = db_obj:search_history(nil, "u-alice", "目标关键词", 10)
            luassert.are.equal(1, #hits)
            luassert.are.equal("s-ok", hits[1].session_id)
            luassert.are.equal(1, #failures)
            luassert.is_truthy(failures[1].action:find("s-corrupt", 1, true))
        end)
        db_scope:restore()
        luassert.is_true(ok, tostring(err))

        -- session_export 遇到损坏 rewind_to 时直接报错留痕（fail-closed），绝不导出已作废历史
        local export_failures = {}
        local env = setup_env()
        local log_mod = require("log")
        local orig_failure = log_mod.failure
        log_mod.failure = function(tag, action, reason)
            export_failures[#export_failures + 1] = { tag = tag, action = action, reason = reason }
        end
        local chat = env.req("AgentChatReq", { cloud_project = "演示项目", text = "原始导出提问" }, "alice")
        local sid = chat.chat_session.session.id
        luassert.is_true(coroutine.resume(env.tasks[1]))
        env.db_history[#env.db_history + 1] = {
            _id = "u-alice/" .. sid .. "/4",
            user_id = "u-alice",
            session_id = sid,
            seq = 4,
            schema_version = 1,
            kind = "ask",
            rewind_to = 0,
            created_at = 1700000010000,
            payload = cjson.encode({
                run = "r-new",
                message = "a-new",
                user_message = "u-new",
                text = "有效重发提问",
                model_id = "p1/m1",
                cloud_project = "演示项目",
                time = 1700000010000,
            }),
        }
        env.db_history[#env.db_history + 1] = {
            _id = "u-alice/" .. sid .. "/5",
            user_id = "u-alice",
            session_id = sid,
            seq = 5,
            schema_version = 1,
            kind = "ask",
            rewind_to = 2, -- 损坏：指向已作废序号 2
            created_at = 1700000011000,
            payload = cjson.encode({
                run = "r-bad",
                message = "a-bad",
                user_message = "u-bad",
                text = "损坏重发记录",
                model_id = "p1/m1",
                cloud_project = "演示项目",
                time = 1700000011000,
            }),
        }
        local opened = env.service:handle_http_open(
            { source = 10 },
            { username = "alice", user_id = "u-alice" },
            "stream-export-corrupt",
            { method = "GET", path = "/sessions/export", query = "session_id=" .. sid, content_length = 0 }
        )
        luassert.are.equal(200, opened.status)
        local r = env.service:handle_http_read({ source = 10 }, "stream-export-corrupt")
        log_mod.failure = orig_failure
        luassert.is_truthy(r.error and r.error:find("损坏", 1, true))
        luassert.is_nil(r.chunk)
        luassert.are.equal(1, #export_failures)
        luassert.is_truthy(export_failures[1].action:find(sid, 1, true))

        -- 同份损坏历史经 Store.reload 回放：只保留首个损坏点之前的可信有效前缀（不复活原始提问），并标只读
        env.service.users.alice = nil
        env.req("AgentSnapshotReq", nil, "alice")
        local reloaded = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 }, "alice")
        luassert.are.equal(error_code.succ, reloaded.ret)
        luassert.is_true(reloaded.chat_session.read_only)
        local texts = {}
        for _, m in ipairs(reloaded.chat_session.session.messages) do
            texts[#texts + 1] = m.content
        end
        luassert.are.equal("有效重发提问", texts[1])
        for _, text in ipairs(texts) do
            luassert.is_nil(text:find("原始导出提问", 1, true))
            luassert.is_nil(text:find("损坏重发记录", 1, true))
        end
    end)

    it("Store.append 清洗 search_text 中的 NUL 与非法 UTF-8；build_rewind_session 回到 0 时重置 title_auto_generated", function()
        local env = setup_env()
        local Store = require("agent.persistence")
        local chat = env.req("AgentChatReq", { cloud_project = "演示项目", text = "初始化会话" }, "alice")
        local sid = chat.chat_session.session.id
        luassert.is_true(coroutine.resume(env.tasks[1]))
        local app = env.service.users["alice"]
        local session = app.sessions[sid]

        -- 含前导 NUL、内嵌 NUL 与非法 UTF-8 字节的文本必须被安全清洗后再写入 search_text
        local before_count = #env.db_history
        Store.append(session, "response", {
            run = "r-san",
            text = "\0\255前缀\0有效正文\254",
            calls = {},
            items = {},
        })
        local inserted = env.db_history[before_count + 1]
        luassert.is_string(inserted.search_text)
        luassert.is_nil(inserted.search_text:find("%z"))
        luassert.is_not_nil(utf8.len(inserted.search_text))
        luassert.is_not_nil(inserted.search_text:find("有效正文", 1, true))

        -- 仅含 NUL 和空白时不写 search_text
        Store.append(session, "response", {
            run = "r-empty",
            text = "\0\0   \t\n",
            calls = {},
            items = {},
        })
        luassert.is_nil(env.db_history[before_count + 2].search_text)

        -- keep_seq == 0 且未锁定标题时，title_auto_generated 必须重置为 false（修复 and false or 死分支）
        session.title_locked = false
        session.title_auto_generated = true
        local temp_unlocked = Store.build_rewind_session(app, session, 0, {})
        luassert.is_false(temp_unlocked.title_auto_generated)

        -- 标题已锁定时保留原有 title_auto_generated
        session.title_locked = true
        session.title_auto_generated = true
        local temp_locked = Store.build_rewind_session(app, session, 0, {})
        luassert.is_true(temp_locked.title_auto_generated)
    end)
end)
