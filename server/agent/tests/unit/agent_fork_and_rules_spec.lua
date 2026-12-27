local Scope = require("testkit.modules")
local FakeLlm = require("tests.support.fake_llm")
local error_code = require("error_code")
local enum = require("enum")
local cjson = require("cjson")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local workspace = require("agent.workspace")
local protobuf = require("helper.protobuf")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

protobuf.load("../../common/proto", "agent/schema.proto")

local function remove_tree(path)
    if lfs.symlinkattributes(path, "mode") == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then remove_tree(path .. "/" .. name) end
        end
        assert(lfs.rmdir(path))
    elseif lfs.symlinkattributes(path) then
        assert(os.remove(path))
    end
end

describe("任务 2.3：AGENTS.md 主进程直读追加、克隆式会话分叉与排队插话管理", function()
    describe("AGENTS.md 主进程直读、尾部追加与压缩去重", function()
        local root, scope, fake_llm

        before_each(function()
            root = os.tmpname()
            assert(os.remove(root))
            workspace.mkdir(root)
            root = assert(filesystem.realpath(root))
        end)

        after_each(function()
            if scope then
                scope:restore()
                scope = nil
            end
            remove_tree(root)
        end)

        it("纯聊天零沙盒调用，连续修改两次后压缩仅留最新版在冻结前缀；删除后压缩彻底清除", function()
            local sandbox_starts = 0
            local FakeRuntime = require("class")()
            function FakeRuntime:ctor() end

            function FakeRuntime:start()
                sandbox_starts = sandbox_starts + 1
                error("纯聊天不应启动沙盒", 0)
            end

            function FakeRuntime:project()
                sandbox_starts = sandbox_starts + 1
                error("不应通过沙盒读项目规则", 0)
            end

            function FakeRuntime:close() end

            fake_llm, scope = FakeLlm.new({
                ["agent.agent"] = false,
                ["agent.compaction"] = false,
                ["agent.prompts.project"] = false,
                ["agent.tools.runtime"] = FakeRuntime,
            })

            local templates = {
                base = "系统基础提示词",
                tools = "工具提示词",
                permissions = "权限提示词",
                permission_judge = "判断提示词",
                compaction = "请总结对话的目标、进度、下一步",
            }
            local Agent = require("agent.agent")
            local Compaction = require("agent.compaction")
            local Project = require("agent.prompts.project")

            -- 写 v1 规则
            filesystem.atomic_write(root .. "/AGENTS.md", "规则第一版：使用严格模式\n", false)
            local agent = Agent:new({ context_window = 128000 }, templates, {
                workspace = "/workspace",
                project_root = root,
                tools = { workspace_root = root, max_processes = 4, max_output_bytes = 65536, timeout_ms = 5000 },
                tool_registry = { specs = {}, by_name = {} },
                permission = { timeout_ticks = 100 },
                session_id = "s-rules",
            })

            local seen_inputs = {}
            fake_llm.response_handler = function(_, input)
                seen_inputs[#seen_inputs + 1] = table.deep_copy(input)
                if type(input[#input].content) == "string"
                    and input[#input].content:find("请总结对话的目标", 1, true) then
                    return "目标：核对规则；进度：已更新规则；下一步：继续执行。"
                end
                return "收到回复"
            end

            -- 第 1 轮：主进程读取 v1
            luassert.are.equal("收到回复", agent:chat("第一轮问题", function() end))
            luassert.are.equal(0, sandbox_starts)
            local p1_idx
            for idx, item in ipairs(seen_inputs[1]) do
                if type(item.content) == "string"
                    and item.content:find("# AGENTS.md instructions", 1, true) then
                    p1_idx = idx
                end
            end
            luassert.is_number(p1_idx)
            luassert.is_not_nil(seen_inputs[1][p1_idx].content:find("规则第一版", 1, true))
            luassert.is_not_nil(seen_inputs[1][p1_idx].content:find("/workspace/AGENTS.md", 1, true))
            luassert.is_nil(seen_inputs[1][p1_idx].content:find(root, 1, true))

            -- 第 2 轮：规则未变 → 零追加
            luassert.are.equal("收到回复", agent:chat("第二轮问题", function() end))
            local project_msgs_r2 = 0
            for _, item in ipairs(seen_inputs[2]) do
                if type(item.content) == "string"
                    and item.content:find("# AGENTS.md instructions", 1, true) then
                    project_msgs_r2 = project_msgs_r2 + 1
                end
            end
            luassert.are.equal(1, project_msgs_r2)

            -- 第 3 轮：改为 v2 → 旧前缀不变，v2 追加在尾部
            local snapshot_before_v2 = table.deep_copy(seen_inputs[2])
            filesystem.atomic_write(root .. "/AGENTS.md", "规则第二版：优先补充单测\n", false)
            luassert.are.equal("收到回复", agent:chat("第三轮问题", function() end))
            for i = 1, #snapshot_before_v2 do
                luassert.are.same(snapshot_before_v2[i], seen_inputs[3][i])
            end
            luassert.is_not_nil(seen_inputs[3][#seen_inputs[3] - 1].content:find("规则第二版", 1, true))
            luassert.are.equal("project", agent.messages[#agent.messages - 2].source)

            -- 第 4 轮：改为 v3 → 再次尾部追加
            filesystem.atomic_write(root .. "/AGENTS.md", "规则第三版：只输出中文\n", false)
            luassert.are.equal("收到回复", agent:chat("第四轮问题", function() end))

            -- 触发压缩：冻结前缀仅保留唯一最新版 v3，旧版 v1/v2 被去重清理
            local run = require("agent.run"):new()
            run.id = "r-compact"
            local outcome = Compaction.run(agent, agent.messages, {
                run = run,
                at_turn_start = true,
                mode = "proactive",
                tools_specs = {},
                current_run_id = run.id,
            })
            luassert.are.equal("completed", outcome.status)
            local project_items = {}
            for idx, item in ipairs(outcome.messages) do
                if item.source == "project" then
                    project_items[#project_items + 1] = { idx = idx, content = item.content }
                end
            end
            luassert.are.equal(1, #project_items)
            luassert.is_not_nil(project_items[1].content:find("规则第三版", 1, true))
            luassert.is_nil(project_items[1].content:find("规则第一版", 1, true))
            luassert.is_nil(project_items[1].content:find("规则第二版", 1, true))

            -- 应用压缩后删除 AGENTS.md → 下一轮追加 removed 声明，再压缩后彻底丢弃
            agent.messages = outcome.messages
            luassert.is_true(os.remove(root .. "/AGENTS.md"))
            luassert.are.equal("收到回复", agent:chat("第五轮问题", function() end))
            local has_removed = false
            for _, item in ipairs(agent.messages) do
                if Project.is_removed_message(item) then has_removed = true end
            end
            luassert.is_true(has_removed)

            local outcome2 = Compaction.run(agent, agent.messages, {
                run = run,
                at_turn_start = true,
                mode = "proactive",
                tools_specs = {},
                current_run_id = run.id,
            })
            luassert.are.equal("completed", outcome2.status)
            for _, item in ipairs(outcome2.messages) do
                luassert.are_not.equal("project", item.source)
            end
            luassert.are.equal(0, sandbox_starts)
        end)
    end)

    describe("克隆式会话分叉与排队插话撤回/编辑", function()
        local scope

        after_each(function()
            if scope then
                scope:restore()
                scope = nil
            end
        end)

        local function setup_service(opts)
            opts = opts or {}
            local storage_key = string.rep("c", 32)
            local tasks, events, next_id, random_id = {}, {}, 0, 0
            local db_sessions, db_history = {}, {}
            local fail_clone_after = opts.fail_clone_after
            local clone_calls = 0
            local current_time = opts.start_time or 1700000000
            local chat_handler = opts.chat_handler
            local tool_gate = false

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
                        models = { { id = "m1", name = "模型1", context_window = 128000 } },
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
                if chat_handler then
                    return chat_handler(self, text, on_delta, run)
                end
                if tool_gate then coroutine.yield("paused") end
                if run.cancelled then return nil, require("agent.run").error("llm_cancelled", "用户已取消生成") end
                local reply = "回复：" .. text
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
                self.config, self.purpose = cfg, purpose
            end

            function FakeLlmBase:stream() return "测试会话标题" end

            local orig_os_time = os.time
            scope = Scope.new({
                agent = false,
                ["agent.app"] = false,
                ["agent.handler"] = false,
                ["agent.session"] = false,
                ["agent.persistence"] = false,
                ["agent.projects"] = false,
                ["agent.run"] = false,
                ["agent.tools"] = false,
                ["agent.agent"] = FakeAgent,
                ["agent.llm.base"] = FakeLlmBase,
                ["agent.workspace"] = {
                    valid_name = function(name) return type(name) == "string" and name ~= "" end,
                    existing = function() return "/tmp/test-fork-ws" end,
                    create = function() return "/tmp/test-fork-ws" end,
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
                ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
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
                        tools = { workspace_root = "/tmp/test-fork-ws" },
                        permission = {},
                        max_message_length = 20000,
                        session_title_length = 24,
                    },
                },
                skynet = {
                    localname = function(name) return ({ [".app_endpoint"] = 10 })[name] end,
                    now = function() return current_time * 100 end,
                    timeout = function() end,
                    genid = function()
                        next_id = next_id + 1
                        return next_id
                    end,
                    fork = function(cb) tasks[#tasks + 1] = coroutine.create(cb) end,
                    sleep = function() end,
                    yield = function() end,
                    error = function() end,
                },
                log = { info = function() end, failure = function() end },
                rpc = {
                    call_timeout = function(_, _, cmd, a1, a2, a3, a4, a5)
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
                                            ["cloud/分叉项目"] = {
                                                id = "project/" .. storage_key,
                                                cloud_project = "分叉项目",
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
                            if opts.on_history_find then opts.on_history_find(a2, a3) end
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
                            local out = {}
                            for _, doc in ipairs(db_history) do
                                if doc.user_id == a2.user_id and doc.session_id == a2.session_id then
                                    out[#out + 1] = table.deep_copy(doc)
                                end
                            end
                            return error_code.succ, { rows = out }
                        end
                        if cmd == "append_once" and a1 == "history" then
                            if opts.fail_append_once and opts.fail_append_once(a2) then
                                return error_code.call_fail, nil
                            end
                            for _, existing in ipairs(db_history) do
                                if existing._id == a2._id then
                                    -- 模拟唯一主键：同内容幂等成功，冲突拒绝
                                    if existing.payload == a2.payload and existing.rewind_to == a2.rewind_to then
                                        return error_code.succ, 1
                                    end
                                    return error_code.call_fail, nil
                                end
                            end
                            db_history[#db_history + 1] = table.deep_copy(a2)
                            return error_code.succ, 1
                        end
                        if cmd == "clone_history" then
                            clone_calls = clone_calls + 1
                            if fail_clone_after and clone_calls >= fail_clone_after then
                                return error_code.call_fail, nil
                            end
                            local user_id, src_id, dst_id, from_seq, to_seq = a1, a2, a3, a4, a5
                            local matched = {}
                            for _, doc in ipairs(db_history) do
                                if doc.user_id == user_id and doc.session_id == src_id
                                    and doc.seq >= from_seq and doc.seq <= to_seq then
                                    matched[#matched + 1] = doc
                                end
                            end
                            table.sort(matched, function(x, y) return x.seq < y.seq end)
                            for _, doc in ipairs(matched) do
                                local copy = table.deep_copy(doc)
                                copy._id = user_id .. "/" .. dst_id .. "/" .. copy.seq
                                copy.session_id = dst_id
                                db_history[#db_history + 1] = copy
                            end
                            return error_code.succ, #matched
                        end
                        if cmd == "delete_session" and a1 == "history" then
                            local user_id, sid = a2, a3
                            for i = #db_history, 1, -1 do
                                if db_history[i].user_id == user_id and db_history[i].session_id == sid then
                                    table.remove(db_history, i)
                                end
                            end
                            db_sessions[user_id .. "/" .. sid] = nil
                            return error_code.succ, 1
                        end
                        if cmd == "store_fields" and a1 == "sessions" then
                            if opts.fail_store_meta and opts.fail_store_meta(a2, a3) then
                                return error_code.call_fail, nil
                            end
                            local existing = db_sessions[a2._id]
                            if not existing then
                                if type(a4) == "table" and a4.upsert == false then
                                    return error_code.succ, 0
                                end
                                existing = table.deep_copy(a2)
                                db_sessions[a2._id] = existing
                            end
                            for k, v in pairs(a3) do existing[k] = table.deep_copy(v) end
                            return error_code.succ, 1
                        end
                        return error_code.succ, 1
                    end,
                    send = function(_, command, username, name, args)
                        if command == "publish" then
                            events[#events + 1] = { username = username, name = name, args = table.deep_copy(args) }
                            assert(protobuf.encode("skynet.agent.v1." .. name, args))
                        end
                        return error_code.succ
                    end,
                },
            })
            os.time = function() return current_time end
            local orig_restore = scope.restore
            scope.restore = function(s)
                os.time = orig_os_time
                orig_restore(s)
            end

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
                set_time = function(t) current_time = t end,
                set_tool_gate = function(v) tool_gate = v end,
                req = function(name, args)
                    local res = service:handle_request(
                        { source = 10 },
                        { username = "alice", user_id = "u-alice" },
                        name,
                        args or {}
                    )
                    local res_name = name:gsub("Req$", "Res")
                    assert(protobuf.encode("skynet.agent.v1." .. res_name, res))
                    return res
                end,
            }
        end

        it("压缩后的长会话可从压缩点之前的第 2 轮分叉，还原完整早期上下文与历史 plan，重启不丢标题与时间", function()
            local turn = 0
            local env = setup_service({
                start_time = 1700000100,
                chat_handler = function(_, text, on_delta, run)
                    turn = turn + 1
                    local reply = "第" .. turn .. "轮答复：" .. text
                    on_delta(reply, "1:0:0:text")
                    if turn == 2 then
                        run.owner:set_plan(run, {
                            { title = "步骤一", status = "done" },
                            { title = "步骤二", status = "in_progress" },
                        })
                    elseif turn == 3 then
                        -- 第 3 轮写入一次压缩事件，把内存旧上下文替换为摘要
                        local block = run.owner:begin_compaction(run, 90000)
                        run.owner:finish_compaction(run, block, "completed", 12000, {
                            { role = "user", source = "compaction", content = "<conversation_summary>已压缩第1-2轮</conversation_summary>" },
                        })
                    end
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    return reply
                end,
            })

            env.req("AgentSnapshotReq")
            -- 第 1 轮
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "第一轮早期需求" })
            local parent_id = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[1]))
            -- 把父会话置顶并手动锁名，确认分叉后子会话不继承 pinned / title_locked
            env.req("AgentSessionUpdateReq", { session_id = parent_id, title = "主需求讨论" })
            env.req("AgentSessionUpdateReq", { session_id = parent_id, pinned = true })

            -- 第 2 轮（带 plan）
            env.set_time(1700000200)
            env.req("AgentChatReq", { session_id = parent_id, text = "第二轮方案细化" })
            local t2_idx = #env.tasks
            luassert.is_true(coroutine.resume(env.tasks[t2_idx]))
            local parent_session = env.service.users.alice.sessions[parent_id]
            local turn2_assistant_id = parent_session.messages[4].id
            local turn2_user_id = parent_session.messages[3].id
            local turn1_user_id = parent_session.messages[1].id

            -- 第 3 轮（发生压缩）
            env.set_time(1700000300)
            env.req("AgentChatReq", { session_id = parent_id, text = "第三轮触发压缩" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            -- 时间前进到 1700001000，从压缩点之前的第 2 轮助手消息分叉（mode = "after"）
            env.set_time(1700001000)
            local fork_res = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn2_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.succ, fork_res.ret)
            local child_snap = fork_res.chat_session.session
            local child_id = child_snap.id
            luassert.are_not.equal(parent_id, child_id)
            luassert.are.equal("主需求讨论（分支）", child_snap.title)
            luassert.is_false(child_snap.pinned)
            luassert.is_false(child_snap.title_locked)
            luassert.are.equal(1700001000 * 1000, child_snap.updated_at)
            luassert.are.same({
                session_id = parent_id,
                title = "主需求讨论",
                message_id = turn2_assistant_id,
            }, child_snap.forked_from)
            luassert.are.same({
                { title = "步骤一", status = "done" },
                { title = "步骤二", status = "in_progress" },
            }, child_snap.plan)

            -- 核对子会话内存还原的早期完整上下文（不含第 3 轮压缩摘要，完整保留第 1-2 轮）
            local child_obj = env.service.users.alice.sessions[child_id]
            luassert.are.equal(4, #child_obj.messages)
            luassert.are.equal("第一轮早期需求", child_obj.messages[1].content)
            luassert.are.equal("第二轮方案细化", child_obj.messages[3].content)
            local found_turn1_ctx, found_compaction_ctx = false, false
            for _, item in ipairs(child_obj.saved_context) do
                if item.content == "第一轮早期需求" then found_turn1_ctx = true end
                if item.source == "compaction" then found_compaction_ctx = true end
            end
            luassert.is_true(found_turn1_ctx)
            luassert.is_false(found_compaction_ctx)

            -- 测试 mode="before" 第 2 轮：只保留第 1 轮（2 条消息）
            local before_res = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn2_user_id,
                mode = "before",
            })
            luassert.are.equal(error_code.succ, before_res.ret)
            local before_obj = env.service.users.alice.sessions[before_res.chat_session.session.id]
            luassert.are.equal(2, #before_obj.messages)
            luassert.are.equal("第一轮早期需求", before_obj.messages[1].content)

            -- 首轮 mode="before" 拒绝
            local first_before = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn1_user_id,
                mode = "before",
            })
            luassert.are.equal(error_code.invalid_param, first_before.ret)

            -- 模拟服务重启 + 删除父会话 → 首次打开子会话触发 Store.reload 重放
            local del_res = env.req("AgentSessionDeleteReq", { session_id = parent_id })
            luassert.are.equal(error_code.succ, del_res.ret)
            env.service.users.alice = nil
            local snap_after_restart = env.req("AgentSnapshotReq")
            luassert.are.equal(error_code.succ, snap_after_restart.ret)
            local hist_res = env.req("AgentSessionHistoryReq", { session_id = child_id, before = 0 })
            luassert.are.equal(error_code.succ, hist_res.ret)
            local reloaded = hist_res.chat_session.session
            -- 关键验收：重放旧历史后，“（分支）”标题、forked_from、pinned=false、title_locked=false、以及较新 updated_at 原样保持
            luassert.are.equal("主需求讨论（分支）", reloaded.title)
            luassert.is_false(reloaded.pinned)
            luassert.is_false(reloaded.title_locked)
            luassert.are.equal(1700001000 * 1000, reloaded.updated_at)
            luassert.are.same({
                session_id = parent_id,
                title = "主需求讨论",
                message_id = turn2_assistant_id,
            }, reloaded.forked_from)
            luassert.are.equal(4, #reloaded.messages)
            luassert.are.same({
                { title = "步骤一", status = "done" },
                { title = "步骤二", status = "in_progress" },
            }, reloaded.plan)
        end)

        it("流式中禁止分叉；复制中途失败不暴露半成品 sessions 且清理残留 history", function()
            local env = setup_service({ fail_clone_after = 1 })
            env.req("AgentSnapshotReq")
            env.set_tool_gate(true)
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "运行中任务" })
            local sid = r1.chat_session.session.id
            local msg_id = r1.chat_session.session.messages[2].id
            -- 协程挂起在运行中
            luassert.is_true(coroutine.resume(env.tasks[1]))

            local running_fork = env.req("AgentSessionForkReq", {
                session_id = sid,
                anchor_message_id = msg_id,
                mode = "after",
            })
            luassert.are.equal(error_code.server_busy, running_fork.ret)

            -- 让首轮结束，再测 clone_history 失败时的回滚清理
            env.set_tool_gate(false)
            luassert.is_true(coroutine.resume(env.tasks[1]))
            local history_before = #env.db_history
            local failed_fork = env.req("AgentSessionForkReq", {
                session_id = sid,
                anchor_message_id = msg_id,
                mode = "after",
            })
            luassert.are.equal(error_code.call_fail, failed_fork.ret)
            -- sessions 中仅存在父会话，没有任何半成品分支
            local session_count = 0
            for _ in pairs(env.db_sessions) do session_count = session_count + 1 end
            luassert.are.equal(1, session_count)
            luassert.are.equal(history_before, #env.db_history)
        end)

        it("工具缺结果的半截历史边界禁止分叉", function()
            local env = setup_service({
                chat_handler = function(_, text, _on_delta, run)
                    -- 写入含未决工具调用的 response，但故意不写 result 直接结束（模拟异常中断半截态）
                    run.owner:record("response", {
                        run = run.id,
                        text = "",
                        calls = { { call_id = "call-missing", name = "read_file", arguments = '{"path":"a.lua"}' } },
                        items = {
                            { role = "user", content = text, source = "user" },
                            {
                                type = "function_call",
                                call_id = "call-missing",
                                name = "read_file",
                                arguments = '{"path":"a.lua"}',
                                source = "model",
                            },
                        },
                    })
                    return nil, require("agent.run").error("llm_cancelled", "中断")
                end,
            })
            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "带未决工具的任务" })
            local sid = r1.chat_session.session.id
            local msg_id = r1.chat_session.session.messages[2].id
            luassert.is_true(coroutine.resume(env.tasks[1]))

            local fork_res = env.req("AgentSessionForkReq", {
                session_id = sid,
                anchor_message_id = msg_id,
                mode = "after",
            })
            luassert.are.equal(error_code.invalid_param, fork_res.ret)
            luassert.is_not_nil(fork_res.error.message:find("工具结果未确认", 1, true))
        end)

        it("排队插话在未消费时支持编辑与撤回，消费后返回明确拒绝提示", function()
            local env
            env = setup_service({
                chat_handler = function(_, text, on_delta, run)
                    coroutine.yield("before_drain")
                    local drained = run:drain_steers()
                    coroutine.yield({ drained = drained })
                    local reply = "处理完成：" .. text
                    on_delta(reply, "1:0:0:text")
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    return reply
                end,
            })

            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "长任务" })
            local sid = r1.chat_session.session.id
            local run_id = r1.chat_session.session.run_id
            luassert.is_true(coroutine.resume(env.tasks[1]))

            -- 发送两条排队插话
            local s1 = env.req("AgentChatReq", { session_id = sid, text = "插话一" })
            local s2 = env.req("AgentChatReq", { session_id = sid, text = "插话二" })
            luassert.are.equal(error_code.succ, s1.ret)
            luassert.are.equal(error_code.succ, s2.ret)
            local steers = s2.chat_session.session.pending_steers
            luassert.are.equal(2, #steers)

            -- 编辑第一条插话
            local edited = env.req("AgentSteerEditReq", {
                session_id = sid,
                run_id = run_id,
                steer_id = steers[1].id,
                text = "插话一（已修改）",
            })
            luassert.are.equal(error_code.succ, edited.ret)
            luassert.are.equal("插话一（已修改）", edited.chat_session.session.pending_steers[1].text)

            -- 撤回第二条插话
            local cancelled = env.req("AgentSteerCancelReq", {
                session_id = sid,
                run_id = run_id,
                steer_id = steers[2].id,
            })
            luassert.are.equal(error_code.succ, cancelled.ret)
            luassert.are.equal(1, #cancelled.chat_session.session.pending_steers)
            luassert.are.equal(steers[1].id, cancelled.chat_session.session.pending_steers[1].id)

            -- 推进协程触发 drain_steers() 消费剩余的第一条插话
            local ok_step, yielded = coroutine.resume(env.tasks[1])
            luassert.is_true(ok_step)
            luassert.are.equal(1, #yielded.drained)
            luassert.are.equal("插话一（已修改）", yielded.drained[1].text)

            -- 消费后再编辑或撤回同一条插话，明确拒绝提示
            local late_edit = env.req("AgentSteerEditReq", {
                session_id = sid,
                run_id = run_id,
                steer_id = steers[1].id,
                text = "太晚了",
            })
            luassert.are.equal(error_code.fail, late_edit.ret)
            luassert.is_not_nil(late_edit.error.message:find("已注入任务", 1, true))

            local late_cancel = env.req("AgentSteerCancelReq", {
                session_id = sid,
                run_id = run_id,
                steer_id = steers[1].id,
            })
            luassert.are.equal(error_code.fail, late_cancel.ret)
            luassert.is_not_nil(late_cancel.error.message:find("已注入任务", 1, true))
        end)

        it("编辑重发与重新生成原地丢弃后续轮次并重发（支持压缩前回退、首轮清空与校验失败零破坏）", function()
            local turn = 0
            local env = setup_service({
                start_time = 1700000100,
                chat_handler = function(_, text, on_delta, run)
                    turn = turn + 1
                    local reply = "答复#" .. turn .. "：" .. text
                    on_delta(reply, "1:0:0:text")
                    if turn == 3 then
                        local block = run.owner:begin_compaction(run, 90000)
                        run.owner:finish_compaction(run, block, "completed", 12000, {
                            { role = "user", source = "compaction", content = "<conversation_summary>已压缩第1-2轮</conversation_summary>" },
                        })
                    end
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    return reply
                end,
            })

            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "第一轮提问" })
            local sid = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            env.req("AgentChatReq", { session_id = sid, text = "第二轮旧提问" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            env.req("AgentChatReq", { session_id = sid, text = "第三轮触发压缩" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            local s = env.service.users.alice.sessions[sid]
            luassert.are.equal(6, #s.messages)
            local u1_id = s.messages[1].id
            local u2_id = s.messages[3].id
            local rev_before = s.revision

            -- 校验失败（编辑为空且无附件）时绝不删除任何历史
            local history_before_invalid = #env.db_history
            local bad_edit = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u2_id,
                mode = "edit",
                text = "",
            })
            luassert.are.equal(error_code.invalid_param, bad_edit.ret)
            luassert.are.equal(history_before_invalid, #env.db_history)
            luassert.are.equal(6, #s.messages)

            -- 原地编辑第 2 轮并重发：只追加顶层 rewind_to 的 ask，保留物理旧记录，内存会话切至有效前缀+新第 2 轮
            local seq_before_edit = s.sequence
            local edit_res = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u2_id,
                mode = "edit",
                text = "第二轮修改后提问",
            })
            luassert.are.equal(error_code.succ, edit_res.ret)
            luassert.are.equal(sid, edit_res.chat_session.session.id)
            luassert.is_true(edit_res.chat_session.session.revision > rev_before)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            s = env.service.users.alice.sessions[sid]
            luassert.is_true(s.sequence > seq_before_edit)
            -- 核对新 ask 顶层带 rewind_to 且 payload 内不重复存 rewind_to
            local found_rewind_doc = false
            for _, doc in ipairs(env.db_history) do
                if doc.session_id == sid and doc.seq == seq_before_edit + 1 then
                    found_rewind_doc = true
                    luassert.are.equal("ask", doc.kind)
                    luassert.are.equal(3, doc.rewind_to)
                    luassert.is_nil(cjson.decode(doc.payload).rewind_to)
                end
            end
            luassert.is_true(found_rewind_doc)
            luassert.are.equal(4, #s.messages)
            luassert.are.equal("第一轮提问", s.messages[1].content)
            luassert.are.equal("第二轮修改后提问", s.messages[3].content)
            luassert.are.equal("答复#4：第二轮修改后提问", s.messages[4].content)
            -- 确认没有残留第 3 轮的压缩上下文
            for _, item in ipairs(s.saved_context) do
                luassert.are_not.equal("compaction", item.source)
            end

            -- 原地重新生成第 2 轮助手回复：服务端沿用原提问「第二轮修改后提问」
            local a2_new_id = s.messages[4].id
            local regen_res = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = a2_new_id,
                mode = "regenerate",
                text = "",
            })
            luassert.are.equal(error_code.succ, regen_res.ret)
            luassert.are.equal(sid, regen_res.chat_session.session.id)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            s = env.service.users.alice.sessions[sid]
            luassert.are.equal(4, #s.messages)
            luassert.are.equal("第二轮修改后提问", s.messages[3].content)
            luassert.are.equal("答复#5：第二轮修改后提问", s.messages[4].content)

            -- 连续两次重发同一轮后再从该轮之前分叉：绝不能用物理 ask.seq - 1 重新引入已作废历史
            local u2_latest_id = s.messages[3].id
            local fork_before_double = env.req("AgentSessionForkReq", {
                session_id = sid,
                anchor_message_id = u2_latest_id,
                mode = "before",
            })
            luassert.are.equal(error_code.succ, fork_before_double.ret)
            local fb_id = fork_before_double.chat_session.session.id
            local fb_session = env.service.users.alice.sessions[fb_id]
            luassert.are.equal(2, #fb_session.messages)
            luassert.are.equal("第一轮提问", fb_session.messages[1].content)

            -- 重发后再从有效第 2 轮后分叉（透传顶层 rewind_to），且子会话独立再重发互不影响
            local fork_after_rw = env.req("AgentSessionForkReq", {
                session_id = sid,
                anchor_message_id = s.messages[4].id,
                mode = "after",
            })
            luassert.are.equal(error_code.succ, fork_after_rw.ret)
            local fa_id = fork_after_rw.chat_session.session.id
            local fa_session = env.service.users.alice.sessions[fa_id]
            luassert.are.equal(4, #fa_session.messages)
            luassert.are.equal("答复#5：第二轮修改后提问", fa_session.messages[4].content)

            -- 重启后重放验证历史中只剩新第 1、2 轮（原第 2/3 轮彻底消失）
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local hist = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
            luassert.are.equal(4, #hist.chat_session.session.messages)
            luassert.are.equal("答复#5：第二轮修改后提问", hist.chat_session.session.messages[4].content)

            -- 首轮编辑重发：keep_seq = 0 追加带 rewind_to=0 的新 ask，重置标题与自动标题标记，物理 sequence 递增不撞主键
            local first_edit = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u1_id,
                mode = "edit",
                text = "全新第一轮提问",
            })
            luassert.are.equal(error_code.succ, first_edit.ret)
            luassert.are.equal(sid, first_edit.chat_session.session.id)
            luassert.are.equal("全新第一轮提问", first_edit.chat_session.session.title)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            local s_after = env.service.users.alice.sessions[sid]
            luassert.are.equal(2, #s_after.messages)
            luassert.are.equal("全新第一轮提问", s_after.messages[1].content)
            luassert.are.equal("答复#6：全新第一轮提问", s_after.messages[2].content)
            -- 首轮重发后经 Store.reload 仍保留新标题，不被旧内存覆盖
            require("agent.persistence").reload(env.service.users.alice, s_after)
            local s_reloaded = env.service.users.alice.sessions[sid]
            luassert.are.equal("全新第一轮提问", s_reloaded.title)
            luassert.are.equal(2, #s_reloaded.messages)
            -- 首轮重发后续聊再重发第 2 轮，确认物理 sequence 严格递增不撞主键
            local cont_r2 = env.req("AgentChatReq", { session_id = sid, text = "首轮重发后续聊" })
            luassert.are.equal(error_code.succ, cont_r2.ret)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            local s_r2 = env.service.users.alice.sessions[sid]
            luassert.are.equal(4, #s_r2.messages)
            local rw_r2 = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = s_r2.messages[3].id,
                mode = "edit",
                text = "续聊第二轮再改",
            })
            luassert.are.equal(error_code.succ, rw_r2.ret)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            luassert.are.equal("续聊第二轮再改", env.service.users.alice.sessions[sid].messages[3].content)
        end)

        it("父会话早期轮次为已下线旧模型且已切至新模型时，分叉与重启重放均继承当前可用模型且不报不可用", function()
            local env = setup_service({ start_time = 1700000100 })
            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "早期旧模型轮次" })
            local parent_id = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            local parent = env.service.users.alice.sessions[parent_id]
            local turn1_assistant_id = parent.messages[2].id

            -- 模拟历史第 1 轮 ask 记录的是旧版本已下线模型名 "legacy-flash"，而父会话后续已切换为可用模型 "p1/m1"
            for _, doc in ipairs(env.db_history) do
                if doc.session_id == parent_id and doc.kind == "ask" then
                    local d = cjson.decode(doc.payload)
                    d.model_id = "legacy-flash"
                    doc.payload = cjson.encode(d)
                end
            end

            local fork1 = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn1_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.succ, fork1.ret)
            luassert.are.equal("p1/m1", fork1.chat_session.model_id)
            luassert.is_nil(fork1.chat_session.recovery_notice)
            local child1_id = fork1.chat_session.session.id

            -- 重启并打开分支 1，仍保持 p1/m1 且不提示“原模型不可用”
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local hist1 = env.req("AgentSessionHistoryReq", { session_id = child1_id, before = 0 })
            luassert.are.equal(error_code.succ, hist1.ret)
            luassert.are.equal("p1/m1", hist1.chat_session.model_id)
            luassert.is_nil(hist1.chat_session.recovery_notice)

            -- 对分支 1 再次分叉，依然继承 p1/m1 且不提示“原模型不可用”
            local fork2 = env.req("AgentSessionForkReq", {
                session_id = child1_id,
                anchor_message_id = turn1_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.succ, fork2.ret)
            luassert.are.equal("p1/m1", fork2.chat_session.model_id)
            luassert.is_nil(fork2.chat_session.recovery_notice)
        end)

        it("跨轮追问新卡片、同批通知与插话重启回放及在途任务中断 settle", function()
            local turn = 0
            local env = setup_service({
                start_time = 1700000200,
                chat_handler = function(_, text, on_delta, run)
                    turn = turn + 1
                    local reply = "第" .. turn .. "轮：" .. text
                    on_delta(reply, "1:0:0:text")
                    if turn == 1 then
                        local t1_run = {
                            id = "sub-1-aaaa0001",
                            kind = "subagent",
                            title = "模块A分析",
                            status = "running",
                            turn_count = 1,
                            output_path = ".skynet-tasks/" .. run.session_id .. "/sub-1-aaaa0001-t1.md",
                            summary = "",
                            resumable = false,
                            created_at = 1700000201000,
                            finished_at = 0,
                            position = 1,
                            run_id = run.id,
                        }
                        run.owner:on_task_update(run, t1_run)
                        local t1_done = table.deep_copy(t1_run)
                        t1_done.status = "completed"
                        t1_done.summary = "模块A完成"
                        t1_done.resumable = true
                        t1_done.finished_at = 1700000202000
                        run.owner:on_task_update(run, t1_done)
                        run.owner:commit_task_notification(run, {
                            event_id = "ev-1",
                            task_id = "sub-1-aaaa0001",
                            kind = "subagent",
                            status = "completed",
                            turn = 1,
                            title = "模块A分析",
                            output_path = t1_done.output_path,
                            content = "<task_notification task_id=\"sub-1-aaaa0001\">模块A完成</task_notification>",
                            time = 1700000202000,
                        })
                        run.owner:commit_steer(run, {
                            id = "steer-1",
                            text = "顺便看看边界条件",
                            created_at = 1700000202100,
                            position = 2,
                        })
                        run.owner:record("response", {
                            run = run.id,
                            text = reply,
                            calls = {},
                            items = {
                                { role = "user",      content = text,  source = "user" },
                                { role = "assistant", content = reply, source = "model" },
                            },
                        })
                        return reply
                    end
                    -- 第 2 轮：追问 sub-1（新卡片 turn_count=2），并新派 sub-2 模拟运行中崩溃未 finish
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    run.owner:on_task_update(run, {
                        id = "sub-1-aaaa0001",
                        kind = "subagent",
                        title = "模块A追问",
                        status = "completed",
                        turn_count = 2,
                        output_path = ".skynet-tasks/" .. run.session_id .. "/sub-1-aaaa0001-t2.md",
                        summary = "追问完成",
                        resumable = true,
                        created_at = 1700000210000,
                        finished_at = 1700000212000,
                        position = 1,
                        run_id = run.id,
                    })
                    run.owner:commit_task_notification(run, {
                        event_id = "ev-2",
                        task_id = "sub-1-aaaa0001",
                        kind = "subagent",
                        status = "completed",
                        turn = 2,
                        title = "模块A追问",
                        output_path = ".skynet-tasks/" .. run.session_id .. "/sub-1-aaaa0001-t2.md",
                        content = "<task_notification task_id=\"sub-1-aaaa0001\">追问完成</task_notification>",
                        time = 1700000212000,
                    })
                    run.owner:on_task_update(run, {
                        id = "sub-2-bbbb0002",
                        kind = "subagent",
                        title = "未完成调研",
                        status = "running",
                        turn_count = 1,
                        output_path = ".skynet-tasks/" .. run.session_id .. "/sub-2-bbbb0002-t1.md",
                        summary = "",
                        resumable = false,
                        created_at = 1700000213000,
                        finished_at = 0,
                        position = 2,
                        run_id = run.id,
                    })
                    coroutine.yield("crash_before_finish")
                    return reply
                end,
            })

            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "分析模块A" })
            local sid = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            -- 重启回放第 1 轮，确认通知与插话 source 正确且会话可写
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local h1 = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
            luassert.is_false(h1.chat_session.read_only)
            local s1 = env.service.users.alice.sessions[sid]
            local saw_notif, saw_steer = false, false
            for _, item in ipairs(s1.saved_context) do
                if item.source == "task_event" and item.content:find("模块A完成", 1, true) then saw_notif = true end
                if item.source == "user" and item.content == "顺便看看边界条件" then saw_steer = true end
            end
            luassert.is_true(saw_notif)
            luassert.is_true(saw_steer)

            -- 第 2 轮追问 sub-1 并留一个在途 sub-2 模拟重启崩溃
            env.req("AgentChatReq", { session_id = sid, text = "继续追问模块A" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            -- 模拟服务崩溃重启
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local h2 = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
            luassert.is_false(h2.chat_session.read_only)
            local msgs = h2.chat_session.session.messages
            luassert.are.equal(4, #msgs)
            -- 第 1 轮与第 2 轮各有独立卡片，沿用同一 task_id，turn_count 分别为 1 和 2
            luassert.are.equal("sub-1-aaaa0001", msgs[2].tasks[1].id)
            luassert.are.equal(1, msgs[2].tasks[1].turn_count)
            luassert.are.equal("sub-1-aaaa0001", msgs[4].tasks[1].id)
            luassert.are.equal(2, msgs[4].tasks[1].turn_count)
            -- 在途 sub-2 在重启后被标为 interrupted，且 saved_context 补入客观 environment 中断提醒
            luassert.are.equal("sub-2-bbbb0002", msgs[4].tasks[2].id)
            luassert.are.equal("interrupted", msgs[4].tasks[2].status)
            local s2 = env.service.users.alice.sessions[sid]
            local last_ctx = s2.saved_context[#s2.saved_context]
            luassert.are.equal("developer", last_ctx.role)
            luassert.are.equal("environment", last_ctx.source)
            luassert.is_truthy(last_ctx.content:find("sub-2-bbbb0002", 1, true))
            luassert.is_nil(last_ctx.content:find("模块A完成", 1, true))
        end)

        it("分叉仅复制分叉前任务文件与快照（删父后子仍可读可追问），回退后追问不串入旧第2轮记忆", function()
            local ws_root = os.tmpname()
            assert(os.remove(ws_root))
            workspace.mkdir(ws_root)
            ws_root = assert(filesystem.realpath(ws_root))
            local storage_key = string.rep("c", 32)
            local proj_root = ws_root .. "/u-alice/projects-by-id/" .. storage_key
            workspace.mkdir(proj_root)

            local TaskFiles = require("agent.task_files")
            local turn = 0
            local env = setup_service({
                start_time = 1700000300,
                chat_handler = function(_, text, on_delta, run)
                    turn = turn + 1
                    local sid = run.session_id
                    local reply = "第" .. turn .. "轮：" .. text
                    on_delta(reply, "1:0:0:text")
                    if turn == 1 then
                        local rel = TaskFiles.write_report(proj_root, sid, "sub-1-dead0001", 1, "第1轮报告正文", ws_root)
                        TaskFiles.save_context(ws_root, "u-alice", sid, "sub-1-dead0001", 1, {
                            { role = "user", content = "首轮调研", source = "user" },
                            { role = "assistant", content = "第1轮报告正文", source = "model" },
                        })
                        run.owner:on_task_update(run, {
                            id = "sub-1-dead0001",
                            kind = "subagent",
                            title = "任务1",
                            status = "completed",
                            turn_count = 1,
                            output_path = rel,
                            summary = "第1轮完成",
                            resumable = true,
                            created_at = 1700000301000,
                            finished_at = 1700000302000,
                            position = 1,
                            run_id = run.id,
                        })
                        run.owner:commit_task_notification(run, {
                            event_id = "ev-f1",
                            task_id = "sub-1-dead0001",
                            kind = "subagent",
                            status = "completed",
                            turn = 1,
                            title = "任务1",
                            output_path = rel,
                            content = "<task_notification>t1-done</task_notification>",
                            time = 1700000302000,
                        })
                    elseif turn == 2 then
                        local rel2 = TaskFiles.write_report(proj_root, sid, "sub-1-dead0001", 2, "旧第2轮报告秘密", ws_root)
                        TaskFiles.save_context(ws_root, "u-alice", sid, "sub-1-dead0001", 2, {
                            { role = "user", content = "追问", source = "user" },
                            { role = "assistant", content = "旧第2轮秘密记忆", source = "model" },
                        })
                        run.owner:on_task_update(run, {
                            id = "sub-1-dead0001",
                            kind = "subagent",
                            title = "任务1追问",
                            status = "completed",
                            turn_count = 2,
                            output_path = rel2,
                            summary = "第2轮完成",
                            resumable = true,
                            created_at = 1700000311000,
                            finished_at = 1700000312000,
                            position = 1,
                            run_id = run.id,
                        })
                        local rel_t2 = TaskFiles.write_report(proj_root, sid, "sub-2-dead0002", 1, "第2轮新任务报告", ws_root)
                        TaskFiles.save_context(ws_root, "u-alice", sid, "sub-2-dead0002", 1, {
                            { role = "user", content = "新任务", source = "user" },
                            { role = "assistant", content = "第2轮新任务报告", source = "model" },
                        })
                        run.owner:on_task_update(run, {
                            id = "sub-2-dead0002",
                            kind = "subagent",
                            title = "任务2",
                            status = "completed",
                            turn_count = 1,
                            output_path = rel_t2,
                            summary = "任务2完成",
                            resumable = true,
                            created_at = 1700000313000,
                            finished_at = 1700000314000,
                            position = 2,
                            run_id = run.id,
                        })
                    end
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    return reply
                end,
            })

            -- 指向真实临时工作区目录
            local ws_mod = require("agent.workspace")
            ws_mod.existing = function() return proj_root end
            ws_mod.create = function() return proj_root end
            require("etc.cfg").agent.tools.workspace_root = ws_root

            local ok_test, test_err = pcall(function()
                env.req("AgentSnapshotReq")
                local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "第一轮" })
                local parent_id = r1.chat_session.session.id
                luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
                local parent = env.service.users.alice.sessions[parent_id]
                local turn1_assistant_id = parent.messages[2].id

                env.req("AgentChatReq", { session_id = parent_id, text = "第二轮" })
                luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
                local turn2_user_id = parent.messages[3].id

                -- 1. 从第 1 轮后分叉 -> 只含 t1(-t1)，不含 t1(-t2) 或 t2
                local fork_res = env.req("AgentSessionForkReq", {
                    session_id = parent_id,
                    anchor_message_id = turn1_assistant_id,
                    mode = "after",
                })
                luassert.are.equal(error_code.succ, fork_res.ret)
                local child_id = fork_res.chat_session.session.id
                local child = env.service.users.alice.sessions[child_id]
                luassert.are.equal(1, #child.messages[2].tasks)
                luassert.are.equal(".skynet-tasks/" .. child_id .. "/sub-1-dead0001-t1.md",
                    child.messages[2].tasks[1].output_path)

                -- 尾部追加路径迁入 developer/environment 提醒，且不改写历史前缀
                local last_note = child.saved_context[#child.saved_context]
                luassert.are.equal("developer", last_note.role)
                luassert.are.equal("environment", last_note.source)
                luassert.is_truthy(last_note.content:find(".skynet-tasks/" .. child_id .. "/", 1, true))

                -- 2. 回退父会话到第 2 轮前并重发：find_task_state 仅见第 1 轮（turn_count=1），绝不串入旧第 2 轮记忆
                local rw_res = env.req("AgentSessionRewindReq", {
                    session_id = parent_id,
                    anchor_message_id = turn2_user_id,
                    mode = "edit",
                    text = "重新走第二轮",
                })
                luassert.are.equal(error_code.succ, rw_res.ret)
                luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
                parent = env.service.users.alice.sessions[parent_id]
                local t1_after_rewind = parent:find_task_state("sub-1-dead0001")
                luassert.is_not_nil(t1_after_rewind)
                luassert.are.equal(1, t1_after_rewind.turn_count)

                -- 3. 清理父会话任务文件与数据库后，子会话仍独立拥有 t1(-t1.md / -t1.json)，且不含 t1(-t2) 或 t2
                luassert.is_true((TaskFiles.cleanup_session(proj_root, ws_root, "u-alice", parent_id)))
                luassert.is_nil((TaskFiles.read_report(proj_root, parent_id, "sub-1-dead0001", 1)))

                local child_rep = TaskFiles.read_report(proj_root, child_id, "sub-1-dead0001", 1)
                luassert.are.equal("第1轮报告正文", child_rep)
                local child_ctx = TaskFiles.load_context(ws_root, "u-alice", child_id, "sub-1-dead0001", 1)
                luassert.is_table(child_ctx)
                luassert.are.equal("第1轮报告正文", child_ctx[2].content)
                -- 第 2 轮的 -t2 与 sub-2 绝不出现在子会话中
                luassert.is_nil((TaskFiles.read_report(proj_root, child_id, "sub-1-dead0001", 2)))
                luassert.is_nil((TaskFiles.load_context(ws_root, "u-alice", child_id, "sub-1-dead0001", 2)))
                luassert.is_nil((TaskFiles.read_report(proj_root, child_id, "sub-2-dead0002", 1)))

                -- 重启后回放子会话：卡片路径依然映射到子会话目录，且迁入提醒保留
                env.service.users.alice = nil
                env.req("AgentSnapshotReq")
                local child_hist = env.req("AgentSessionHistoryReq", { session_id = child_id, before = 0 })
                luassert.are.equal(".skynet-tasks/" .. child_id .. "/sub-1-dead0001-t1.md",
                    child_hist.chat_session.session.messages[2].tasks[1].output_path)
            end)
            remove_tree(ws_root)
            assert(ok_test, test_err)
        end)

        it("只读损坏会话可从损坏点前的完整轮次分叉出健康可写新会话，损坏点后锚点与 storage_failed 会话被拒绝", function()
            local env = setup_service()
            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "第一轮完整提问" })
            local parent_id = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            env.req("AgentChatReq", { session_id = parent_id, text = "第二轮提问" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            local parent_before = env.service.users.alice.sessions[parent_id]
            local turn1_assistant_id = parent_before.messages[2].id
            local turn2_assistant_id = parent_before.messages[4].id

            -- 故意把第 2 轮最后一条历史记录（finish）篡改为损坏 JSON，模拟写库损坏导致重启后锁只读
            local last_row_idx
            for i = #env.db_history, 1, -1 do
                if env.db_history[i].session_id == parent_id then
                    last_row_idx = i
                    break
                end
            end
            luassert.is_number(last_row_idx)
            env.db_history[last_row_idx].payload = "{corrupted_json"

            -- 重启重新加载 -> 父会话自动锁定 read_only=true
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local hist = env.req("AgentSessionHistoryReq", { session_id = parent_id, before = 0 })
            luassert.is_true(hist.chat_session.read_only)

            -- 1. 尝试对损坏轮次（第 2 轮）分叉 -> 必须拒绝
            local bad_fork = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn2_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.invalid_param, bad_fork.ret)

            -- 2. 对损坏点前的完整第 1 轮分叉 -> 成功产出健康可写新会话（read_only=false），并保留完整首轮记忆
            local ok_fork = env.req("AgentSessionForkReq", {
                session_id = parent_id,
                anchor_message_id = turn1_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.succ, ok_fork.ret)
            luassert.is_false(ok_fork.chat_session.read_only)
            local child_id = ok_fork.chat_session.session.id
            local child_hist = env.req("AgentSessionHistoryReq", { session_id = child_id, before = 0 })
            luassert.are.equal(2, #child_hist.chat_session.session.messages)
            luassert.are.equal("第一轮完整提问", child_hist.chat_session.session.messages[1].content)

            -- 分叉出的新会话可正常继续对话
            local cont = env.req("AgentChatReq", { session_id = child_id, text = "基于完整前缀续聊" })
            luassert.are.equal(error_code.succ, cont.ret)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            -- 3. App:fork_session 对未确认写入的 storage_failed 会话严格拒绝分叉
            local user_app = env.service.users.alice
            local parent_after = user_app.sessions[parent_id]
            parent_after.storage_failed = true
            local sf_fork = user_app:fork_session({
                session_id = parent_id,
                anchor_message_id = turn1_assistant_id,
                mode = "after",
            })
            luassert.are.equal(error_code.fail, sf_fork.ret)

            -- 4. 四轮历史（1..3 原始、4..6 正常 rewind_to=0、7..9 损坏 rewind_to=7、10..12 后续 rewind_to=0）：
            -- 回放与分叉必须统一截止在首个损坏点（seq 7）前，均展示并可分叉 4..6，绝不跳到 10..12
            local sid4 = "sess-4turn-corrupt-rewind"
            env.db_sessions["u-alice/" .. sid4] = {
                _id = "u-alice/" .. sid4,
                user_id = "u-alice",
                session_id = sid4,
                schema_version = 1,
                title = "四轮损坏重发一致性",
                cloud_project = "分叉项目",
                model_id = "p1/m1",
                updated_at = 1700000020000,
            }
            local function add_turn(base_seq, tag, rewind_to)
                local ask_row = {
                    _id = "u-alice/" .. sid4 .. "/" .. tostring(base_seq),
                    user_id = "u-alice",
                    session_id = sid4,
                    seq = base_seq,
                    schema_version = 1,
                    kind = "ask",
                    created_at = 1700000020000 + base_seq,
                    payload = cjson.encode({
                        run = "r-" .. tag,
                        message = "a-" .. tag,
                        user_message = "u-" .. tag,
                        text = "提问-" .. tag,
                        model_id = "p1/m1",
                        cloud_project = "分叉项目",
                        time = 1700000020000 + base_seq,
                    }),
                }
                if rewind_to ~= nil then ask_row.rewind_to = rewind_to end
                env.db_history[#env.db_history + 1] = ask_row
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. sid4 .. "/" .. tostring(base_seq + 1),
                    user_id = "u-alice",
                    session_id = sid4,
                    seq = base_seq + 1,
                    schema_version = 1,
                    kind = "response",
                    created_at = 1700000020000 + base_seq + 1,
                    payload = cjson.encode({
                        run = "r-" .. tag,
                        text = "回答-" .. tag,
                        calls = {},
                        items = {
                            { role = "user", content = "提问-" .. tag, source = "user" },
                            { role = "assistant", content = "回答-" .. tag, source = "model" },
                        },
                    }),
                }
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. sid4 .. "/" .. tostring(base_seq + 2),
                    user_id = "u-alice",
                    session_id = sid4,
                    seq = base_seq + 2,
                    schema_version = 1,
                    kind = "finish",
                    created_at = 1700000020000 + base_seq + 2,
                    payload = cjson.encode({
                        run = "r-" .. tag,
                        status = enum.message_status.completed,
                        content = "回答-" .. tag,
                    }),
                }
            end
            add_turn(1, "t1", nil)
            add_turn(4, "t2", 0)
            add_turn(7, "t3-bad", 7) -- 损坏：rewind_to >= seq
            add_turn(10, "t4-after-bad", 0)

            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local h4 = env.req("AgentSessionHistoryReq", { session_id = sid4, before = 0 })
            luassert.are.equal(error_code.succ, h4.ret)
            luassert.is_true(h4.chat_session.read_only)
            local msgs4 = h4.chat_session.session.messages
            luassert.are.equal(2, #msgs4)
            luassert.are.equal("提问-t2", msgs4[1].content)
            luassert.are.equal("回答-t2", msgs4[2].content)

            -- 尝试分叉损坏点之后的 t4 必须拒绝，分叉界面展示的 t2 必须成功且仅含 t2
            local bad_t4_fork = env.req("AgentSessionForkReq", {
                session_id = sid4,
                anchor_message_id = "a-t4-after-bad",
                mode = "after",
            })
            luassert.are.equal(error_code.invalid_param, bad_t4_fork.ret)

            local ok_t2_fork = env.req("AgentSessionForkReq", {
                session_id = sid4,
                anchor_message_id = "a-t2",
                mode = "after",
            })
            luassert.are.equal(error_code.succ, ok_t2_fork.ret)
            luassert.is_false(ok_t2_fork.chat_session.read_only)
            local t2_child_hist = env.req("AgentSessionHistoryReq", {
                session_id = ok_t2_fork.chat_session.session.id,
                before = 0,
            })
            luassert.are.equal(2, #t2_child_hist.chat_session.session.messages)
            luassert.are.equal("提问-t2", t2_child_hist.chat_session.session.messages[1].content)
            luassert.are.equal("回答-t2", t2_child_hist.chat_session.session.messages[2].content)
        end)

        it("追加式重发覆盖准备失败零破坏、\\0 拒绝、旧模型换新、写库/元数据失败恢复、跳过作废解码与跨页早停", function()
            local RewindFilter = require("rewind_filter")
            -- 1. rewind_filter 核心区间、前驱与非法 rewind_to 拦截
            local r_double = assert(RewindFilter.compute_ranges({
                { seq = 7,  rewind_to = 3 },
                { seq = 10, rewind_to = 3 },
            }, 12))
            luassert.are.same({ { from = 1, to = 3 }, { from = 10, to = 12 } }, r_double)
            luassert.are.equal(3, RewindFilter.prev_effective_seq(r_double, 10))
            luassert.is_false(RewindFilter.is_effective(r_double, 7))
            luassert.is_true(RewindFilter.is_effective(r_double, 10))
            local r_bad, r_err = RewindFilter.compute_ranges({
                { seq = 7,  rewind_to = 3 },
                { seq = 10, rewind_to = 5 },
            }, 12)
            luassert.is_nil(r_bad)
            luassert.is_truthy(r_err)
            local r_dup, dup_err = RewindFilter.compute_ranges({
                { seq = 5, rewind_to = 2 },
                { seq = 5, rewind_to = 1 },
            }, 10)
            luassert.is_nil(r_dup)
            luassert.are.equal("duplicate rewind seq", dup_err)

            -- 2. 准备失败（项目目录突然不可用）、含 \0 文本、前轮已下线旧模型且当前会话已切新模型
            local fail_append = false
            local fail_meta = false
            local find_calls = 0
            local llm_calls = 0
            local env = setup_service({
                start_time = 1700000500,
                fail_append_once = function(doc) return fail_append and doc.kind == "ask" end,
                fail_store_meta = function() return fail_meta end,
                on_history_find = function(filter)
                    if not (type(filter.rewind_to) == "table" and filter.rewind_to["$exists"]) then
                        find_calls = find_calls + 1
                    end
                end,
                chat_handler = function(_, text, on_delta, run)
                    llm_calls = llm_calls + 1
                    local reply = "R" .. llm_calls .. ":" .. text
                    on_delta(reply, "1:0:0:text")
                    run.owner:record("response", {
                        run = run.id,
                        text = reply,
                        calls = {},
                        items = {
                            { role = "user",      content = text,  source = "user" },
                            { role = "assistant", content = reply, source = "model" },
                        },
                    })
                    return reply
                end,
            })
            env.req("AgentSnapshotReq")
            local r1 = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "首轮问题" })
            local sid = r1.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            env.req("AgentChatReq", { session_id = sid, text = "二轮问题" })
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            local s0 = env.service.users.alice.sessions[sid]
            local u1_id = s0.messages[1].id
            local u2_id = s0.messages[3].id
            local llm_before = llm_calls
            local hist_before = #env.db_history

            -- 2a. 含 \0 文本被直接拒绝
            local nul_res = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u2_id,
                mode = "edit",
                text = "\0bad",
            })
            luassert.are.equal(error_code.invalid_param, nul_res.ret)
            luassert.are.equal(hist_before, #env.db_history)
            luassert.are.equal(llm_before, llm_calls)

            -- 2b. 纯文本重发时项目目录突然不可用：原历史完整可读，0 次模型调用，项目恢复后可继续聊天
            local ws_mod = require("agent.workspace")
            local orig_existing = ws_mod.existing
            ws_mod.existing = function() error("项目目录暂不可用", 0) end
            local no_proj = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u2_id,
                mode = "edit",
                text = "目录不可用重发",
            })
            ws_mod.existing = orig_existing
            luassert.are.equal(error_code.fail, no_proj.ret)
            luassert.are.equal(hist_before, #env.db_history)
            luassert.are.equal(llm_before, llm_calls)
            luassert.are.equal(4, #env.service.users.alice.sessions[sid].messages)
            -- 恢复目录后继续聊仍正常
            local resume_chat = env.req("AgentChatReq", { session_id = sid, text = "恢复后第三轮" })
            luassert.are.equal(error_code.succ, resume_chat.ret)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))

            -- 2c. 第 1 轮历史记录着已下线旧模型 "legacy-dead"，当前会话模型是可用 "p1/m1"，重发第 2 轮应成功
            for _, doc in ipairs(env.db_history) do
                if doc.session_id == sid and doc.seq == 1 then
                    local d = cjson.decode(doc.payload)
                    d.model_id = "legacy-dead"
                    doc.payload = cjson.encode(d)
                end
            end
            local ok_old_model = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u2_id,
                mode = "edit",
                text = "旧轮下线模型后重发二轮",
            })
            luassert.are.equal(error_code.succ, ok_old_model.ret)
            luassert.is_true(coroutine.resume(env.tasks[#env.tasks]))
            luassert.are.equal("旧轮下线模型后重发二轮", env.service.users.alice.sessions[sid].messages[3].content)

            -- 2d. append_once 写入失败：原历史不变，0 次模型调用，重新加载后恢复可写
            local llm_before_fail = llm_calls
            local hist_before_fail = #env.db_history
            local cur_u2_id = env.service.users.alice.sessions[sid].messages[3].id
            fail_append = true
            local append_err = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = cur_u2_id,
                mode = "edit",
                text = "写失败重发",
            })
            fail_append = false
            luassert.are.equal(error_code.call_fail, append_err.ret)
            luassert.are.equal(hist_before_fail, #env.db_history)
            luassert.are.equal(llm_before_fail, llm_calls)
            luassert.is_true(env.service.users.alice.sessions[sid].storage_failed)
            -- 触发重载恢复可写，历史完整保留
            local reloaded_hist = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
            luassert.are.equal(error_code.succ, reloaded_hist.ret)
            luassert.is_false(reloaded_hist.chat_session.read_only)
            luassert.are.equal("旧轮下线模型后重发二轮", reloaded_hist.chat_session.session.messages[3].content)

            -- 2e. 写入 ask 成功但 sessions 元数据写失败：Store.reload 后历史正确，标题停留旧值，同时自愈库中过期的 updated_at/model_id
            local old_title = env.db_sessions["u-alice/" .. sid].title
            env.db_sessions["u-alice/" .. sid].updated_at = 1
            env.db_sessions["u-alice/" .. sid].model_id = "stale-model"
            fail_meta = true
            local meta_err = env.req("AgentSessionRewindReq", {
                session_id = sid,
                anchor_message_id = u1_id,
                mode = "edit",
                text = "元数据失败后的新首轮",
            })
            fail_meta = false
            luassert.are.equal(error_code.call_fail, meta_err.ret)
            require("agent.persistence").reload(env.service.users.alice, env.service.users.alice.sessions[sid])
            local after_meta_reload = env.service.users.alice.sessions[sid]
            luassert.is_false(after_meta_reload.read_only)
            luassert.are.equal(2, #after_meta_reload.messages)
            luassert.are.equal("元数据失败后的新首轮", after_meta_reload.messages[1].content)
            luassert.are.equal(enum.message_status.failed, after_meta_reload.messages[2].status)
            luassert.are.equal(old_title, after_meta_reload.title)
            luassert.are.equal(old_title, env.db_sessions["u-alice/" .. sid].title)
            luassert.are.equal(after_meta_reload.updated_at, env.db_sessions["u-alice/" .. sid].updated_at)
            luassert.are.equal(after_meta_reload.model_id, env.db_sessions["u-alice/" .. sid].model_id)
            local rename_res = env.req("AgentSessionUpdateReq", { session_id = sid, title = "手动修正标题" })
            luassert.are.equal(error_code.succ, rename_res.ret)
            luassert.are.equal("手动修正标题", rename_res.chat_session.session.title)

            -- 2f. 单纯缺号时保留后续完好轮次（3 轮对话删掉第 2 轮提问前的 seq=3 记录，第 2/3 轮问答仍完整保留），且部分回滚记录重启后正确回放到 saved_context
            local gap_sid = "sess-gap-keep-turn"
            env.db_sessions["u-alice/" .. gap_sid] = {
                _id = "u-alice/" .. gap_sid,
                user_id = "u-alice",
                session_id = gap_sid,
                schema_version = 1,
                title = "缺号测试",
                cloud_project = "分叉项目",
                model_id = "p1/m1",
                updated_at = 5000,
            }
            local function add_gap_row(seq, kind, payload)
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. gap_sid .. "/" .. tostring(seq),
                    user_id = "u-alice",
                    session_id = gap_sid,
                    seq = seq,
                    schema_version = 1,
                    kind = kind,
                    created_at = 1000 + seq,
                    payload = cjson.encode(payload),
                }
            end
            add_gap_row(1, "ask", {
                run = "r1",
                user_message = "u1",
                message = "a1",
                text = "第一轮提问",
                cloud_project = "分叉项目",
                model_id = "p1/m1",
                time = 1001,
            })
            add_gap_row(2, "response", {
                run = "r1",
                text = "第一轮回答",
                calls = {},
                items = {
                    { role = "user", content = "第一轮提问", source = "user" },
                    { role = "assistant", content = "第一轮回答", source = "model" },
                },
            })
            -- 故意缺失 seq = 3（第 1 轮 finish、第 2 轮提问前的那条记录），第 2/3 轮均完好
            add_gap_row(4, "ask", {
                run = "r2",
                user_message = "u2",
                message = "a2",
                text = "第二轮提问",
                cloud_project = "分叉项目",
                model_id = "p1/m1",
                time = 1004,
            })
            add_gap_row(5, "response", {
                run = "r2",
                text = "第二轮回答",
                calls = {},
                items = {
                    { role = "user", content = "第二轮提问", source = "user" },
                    { role = "assistant", content = "第二轮回答", source = "model" },
                },
            })
            add_gap_row(6, "finish", {
                run = "r2",
                status = enum.message_status.completed,
                content = "第二轮回答",
            })
            add_gap_row(7, "rollback", {
                checkpoint_id = "cp-gap-1",
                backup_checkpoint_id = "bak-gap-partial-1",
                restored_count = 0,
                deleted_count = 0,
                partial = true,
                time = 1007,
            })
            add_gap_row(8, "ask", {
                run = "r3",
                user_message = "u3",
                message = "a3",
                text = "第三轮提问",
                cloud_project = "分叉项目",
                model_id = "p1/m1",
                time = 1008,
            })
            add_gap_row(9, "response", {
                run = "r3",
                text = "第三轮回答",
                calls = {},
                items = {
                    { role = "user", content = "第三轮提问", source = "user" },
                    { role = "assistant", content = "第三轮回答", source = "model" },
                },
            })
            add_gap_row(10, "finish", {
                run = "r3",
                status = enum.message_status.completed,
                content = "第三轮回答",
            })
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local gap_hist = env.req("AgentSessionHistoryReq", { session_id = gap_sid, before = 0 })
            luassert.are.equal(error_code.succ, gap_hist.ret)
            luassert.is_true(gap_hist.chat_session.read_only)
            local contents = {}
            local gap_count = 0
            for _, m in ipairs(gap_hist.chat_session.session.messages) do
                contents[#contents + 1] = m.content
                if m.content == "部分历史未能恢复" then gap_count = gap_count + 1 end
            end
            luassert.are.equal(1, gap_count)
            luassert.are.same({
                "第一轮提问",
                "第一轮回答",
                "部分历史未能恢复",
                "第二轮提问",
                "第二轮回答",
                "第三轮提问",
                "第三轮回答",
            }, contents)
            local gap_sess = env.service.users.alice.sessions[gap_sid]
            local found_partial_note = false
            for _, item in ipairs(gap_sess.saved_context) do
                if type(item.content) == "string"
                    and item.content:find("可能已部分变更", 1, true)
                    and item.content:find("bak-gap-partial-1", 1, true) then
                    found_partial_note = true
                end
            end
            luassert.is_true(found_partial_note)

            -- 3. restore_session 对已作废记录不执行 JSON 解码（即使作废区 payload 改为非 JSON，只要物理序号/_id/版本合法就不解码不报错）
            for _, doc in ipairs(env.db_history) do
                if doc.session_id == sid and doc.seq <= 6 then
                    doc.payload = "{not_json_voided_payload"
                end
            end
            env.service.users.alice = nil
            env.req("AgentSnapshotReq")
            local after_void_skip = env.req("AgentSessionHistoryReq", { session_id = sid, before = 0 })
            luassert.are.equal(error_code.succ, after_void_skip.ret)
            luassert.is_false(after_void_skip.chat_session.read_only)
            luassert.are.equal(2, #after_void_skip.chat_session.session.messages)
            luassert.are.equal("元数据失败后的新首轮", after_void_skip.chat_session.session.messages[1].content)

            -- 4. 跨 128 条分页边界早停验证（模拟 200 轮=600 条物理记录，定位第 1 轮只扫首页 1 次 find，不扫后缀）
            local big_sid = "sess-big-1000"
            for t = 1, 200 do
                local base_seq = (t - 1) * 3
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. big_sid .. "/" .. (base_seq + 1),
                    user_id = "u-alice",
                    session_id = big_sid,
                    seq = base_seq + 1,
                    schema_version = 1,
                    kind = "ask",
                    created_at = 1700001000000 + t,
                    payload = cjson.encode({
                        run = "r-" .. t,
                        message = "a-" .. t,
                        user_message = "u-" .. t,
                        text = "问" .. t,
                        model_id = "p1/m1",
                        cloud_project = "分叉项目",
                    }),
                }
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. big_sid .. "/" .. (base_seq + 2),
                    user_id = "u-alice",
                    session_id = big_sid,
                    seq = base_seq + 2,
                    schema_version = 1,
                    kind = "response",
                    created_at = 1700001000000 + t,
                    payload = cjson.encode({
                        run = "r-" .. t,
                        text = "答" .. t,
                        calls = {},
                        items = {
                            { role = "user", content = "问" .. t, source = "user" },
                            { role = "assistant", content = "答" .. t, source = "model" },
                        },
                    }),
                }
                env.db_history[#env.db_history + 1] = {
                    _id = "u-alice/" .. big_sid .. "/" .. (base_seq + 3),
                    user_id = "u-alice",
                    session_id = big_sid,
                    seq = base_seq + 3,
                    schema_version = 1,
                    kind = "finish",
                    created_at = 1700001000000 + t,
                    payload = cjson.encode({
                        run = "r-" .. t,
                        status = enum.message_status.completed,
                        content = "答" .. t,
                    }),
                }
            end
            find_calls = 0
            local Store = require("agent.persistence")
            local early_target, early_err = Store.locate_rewind_target("u-alice", big_sid, "u-2", "edit")
            luassert.is_nil(early_err)
            luassert.are.equal(3, early_target.keep_seq)
            luassert.are.equal(1, find_calls)
            -- 跨页扫描第 180 轮同样准确
            local late_cutoff, late_err = Store.locate_fork_cutoff("u-alice", big_sid, "a-180", "after")
            luassert.is_nil(late_err)
            luassert.are.equal(540, late_cutoff)
            -- 未知 kind 与缺必填字段的 ask 均被统一扫描器拒绝
            local bad_sid = "sess-bad-kind"
            env.db_history[#env.db_history + 1] = {
                _id = "u-alice/" .. bad_sid .. "/1",
                user_id = "u-alice",
                session_id = bad_sid,
                seq = 1,
                schema_version = 1,
                kind = "unknown_event",
                payload = "{}",
            }
            local bad_t, bad_e = Store.locate_rewind_target("u-alice", bad_sid, "u-1", "edit")
            luassert.is_nil(bad_t)
            luassert.is_truthy(bad_e)
        end)

        it("closed 态下 _prepare_turn（含编辑重发）、fork_session 与 rollback_workspace 均在副作用前干净拒绝", function()
            local env = setup_service()
            local chat = env.req("AgentChatReq", { cloud_project = "分叉项目", text = "第一轮提问" }, "alice")
            local sid = chat.chat_session.session.id
            luassert.is_true(coroutine.resume(env.tasks[1]))

            local app = env.service.users["alice"]
            local session = app.sessions[sid]
            local user_msg_id = session.messages[1].id

            -- 1. owner.closed 时编辑重发在 _prepare_turn 返回前干净拒绝，不误置原会话 storage_failed
            app.closed = true
            local rw_res = session:rewind_and_resend({
                session_id = sid,
                anchor_message_id = user_msg_id,
                mode = "edit",
                text = "关服期间重发",
            })
            luassert.are.equal(error_code.server_busy, rw_res.ret)
            luassert.is_false(session.storage_failed)

            -- 普通提问同样在 _prepare_turn 拒绝
            local send_res = session:send_message({ text = "关服期间提问" })
            luassert.are.equal(error_code.server_busy, send_res.ret)

            -- 2. fork_session 在 locate_fork_cutoff 让出期间变为 closed 时，不得调用 Store.fork_session 写库
            app.closed = false
            local Store = require("agent.persistence")
            local orig_locate = Store.locate_fork_cutoff
            local orig_fork = Store.fork_session
            local fork_called = false
            Store.locate_fork_cutoff = function(...)
                app.closed = true
                return orig_locate(...)
            end
            Store.fork_session = function(...)
                fork_called = true
                return orig_fork(...)
            end
            local fork_res = app:fork_session({
                session_id = sid,
                anchor_message_id = user_msg_id,
                mode = "after",
            })
            Store.locate_fork_cutoff = orig_locate
            Store.fork_session = orig_fork
            luassert.are.equal(error_code.server_busy, fork_res.ret)
            luassert.is_false(fork_called)

            -- 3. rollback_workspace 在 owner.closed 时于 GitCheckpoint.rollback 动盘前拒绝
            local GitCheckpoint = require("agent.git_checkpoint")
            local orig_rb = GitCheckpoint.rollback
            local rb_called = false
            GitCheckpoint.rollback = function(...)
                rb_called = true
                return orig_rb(...)
            end
            local rb_res = session:rollback_workspace("cp-1000000000001-aaaa1111", string.rep("a", 40), {
                require_expected_tree = true,
            })
            GitCheckpoint.rollback = orig_rb
            luassert.are.equal(error_code.server_busy, rb_res.ret)
            luassert.is_false(rb_called)
        end)
    end)
end)
