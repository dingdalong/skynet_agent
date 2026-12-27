local FakeLlm = require("tests.support.fake_llm")
local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local workspace = require("agent.workspace")
local templates = { base = "system", tools = "工具", permissions = "权限", permission_judge = "判断" }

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

describe("Agent 工具循环检查点", function()
    local scope, fake_llm, agent, model, effects, calls, request
    local project_root, sandbox_project_calls
    before_each(function()
        effects, calls, sandbox_project_calls = 0, 0, 0
        project_root = os.tmpname()
        assert(os.remove(project_root))
        workspace.mkdir(project_root)
        project_root = assert(filesystem.realpath(project_root))

        local Tools = require("class")()
        Tools.format_model_output = require("cjson").encode
        Tools.cap_tool_display = function(record) return record end
        function Tools:ctor()
            self.runtime = {
                project = function()
                    sandbox_project_calls = sandbox_project_calls + 1
                    error("不应经沙盒读取 AGENTS.md", 0)
                end,
            }
        end

        function Tools:supports_parallel()
            return false
        end

        function Tools:execute()
            effects = effects + 1
            return { ok = true, output = "已写入" }
        end

        fake_llm, scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.tools"] = Tools,
        })
        fake_llm.response_handler = function(_, input)
            calls = calls + 1
            return model(calls, input)
        end
        agent = require("agent.agent"):new({ context_window = 128000 }, templates, {
            workspace = "/test",
            project_root = project_root,
            tools = {},
            tool_registry = { specs = {} },
        })
        request = require("agent.run"):new()
        request.id = "r1"
    end)
    after_each(function()
        scope:restore()
        remove_tree(project_root)
    end)

    local function tool_response()
        local call = {
            type = "function_call",
            call_id = "call1",
            name = "exec_command",
            arguments = '{"cmd":"write"}',
        }
        return "", nil, { output = { call }, calls = { call } }
    end

    local function set_rules(text)
        if text == nil then
            if lfs.symlinkattributes(project_root .. "/AGENTS.md") then
                assert(os.remove(project_root .. "/AGENTS.md"))
            end
        else
            filesystem.atomic_write(project_root .. "/AGENTS.md", text, false)
        end
    end

    local function has_text(input, text)
        for _, item in ipairs(input) do
            if type(item.content) == "string" and item.content:find(text, 1, true) then return true end
        end
        return false
    end

    it("同一轮完成超过原上限的工具调用，模型输入只追加结果", function()
        local previous
        model = function(index, input)
            if previous then
                for position, item in ipairs(previous) do assert.are.same(item, input[position]) end
            end
            previous = table.deep_copy(input)
            if index > 40 then return "完成" end
            local call = {
                type = "function_call",
                call_id = "call" .. index,
                name = "exec_command",
                arguments = '{"cmd":"write"}',
            }
            return "", nil, { output = { call }, calls = { call } }
        end
        assert.are.equal("完成", agent:chat("逐步执行", function() end, request))
        assert.are.equal(40, effects)
        assert.are.equal(40, #request.assistant.tool_calls)
    end)

    for _, boundary in ipairs({ "response", "result" }) do
        it("写入未确认时停在 " .. boundary, function()
            model = function() return tool_response() end
            request.owner = {
                record = function(_, kind)
                    if kind == boundary then error("数据库断连") end
                end,
            }
            assert.is_nil(agent:chat("检查", function() end, request))
            assert.equal(boundary == "response" and 0 or 1, effects)
            assert.equal(1, calls)
        end)
    end

    it("请求中切换配置，当前客户端完成后下一次模型调用使用新配置", function()
        local created, seen = 0, {}
        fake_llm.response_handler = function(client)
            created = #fake_llm.new_configs
            seen[#seen + 1] = client.config.model or "old"
            if #seen == 1 then
                agent.last_input_tokens, agent.last_usage_count = 8000, 3
                agent:set_llm({ model = "new", context_window = 128000 })
                assert.is_nil(agent.last_input_tokens)
                assert.is_nil(agent.last_usage_count)
                local text, err, resp = tool_response()
                resp.usage = { input_tokens = 9999 }
                return text, err, resp
            end
            -- 流式途中已切模型：旧模型返回的 usage 不得回写污染新模型基线。
            assert.is_nil(agent.last_input_tokens)
            assert.is_nil(agent.last_usage_count)
            return "切换完成"
        end
        local Tools = require("agent.tools")
        function Tools:set_llm() end

        assert.are.equal("切换完成", agent:chat("切换任务", function() end, request))
        assert.are.same({ "old", "new" }, seen)
        assert.are.equal(2, created)
    end)

    it("工具完成后模型失败保留已执行事实，新一轮提问可见结果且在规则变更时于尾部追加", function()
        set_rules("失败前规则")
        model = function(index, input)
            if index == 1 then return tool_response() end
            assert.is_true(has_text(input, "失败前规则"))
            if index == 2 then
                assert.is_false(has_text(input, "失败后规则"))
                assert.are.equal("function_call_output", input[#input].type)
                return nil, "模型暂时失败"
            end
            assert.is_true(has_text(input, "失败后规则"))
            assert.are.equal("function_call_output", input[#input - 2].type)
            assert.is_not_nil(input[#input - 1].content:find("# AGENTS.md instructions updated", 1, true))
            assert.are.equal("继续处理", input[#input].content)
            return "最终回答"
        end
        local text, err = agent:chat("修改文件", function() end, request)
        assert.is_nil(text)
        assert.matches("模型暂时失败", tostring(assert(err)))
        assert.are.equal(1, effects)
        set_rules("失败后规则")
        local next_run = {
            stage = "start",
            cancelled = false,
            assistant = { tool_calls = {} },
            next_position = function() return 1 end,
        }
        text, err = agent:chat("继续处理", function() end, next_run)
        assert.is_nil(err)
        assert.are.equal("最终回答", text)
        assert.are.equal(1, effects)
        assert.are.equal(0, sandbox_project_calls)
    end)

    it("AGENTS.md 由主进程直接读取，未修改不追加、修改后尾部追加且旧前缀不变", function()
        set_rules("初始规则")
        local first_input
        model = function(_, input)
            first_input = table.deep_copy(input)
            assert.is_true(has_text(input, "初始规则"))
            assert.is_false(has_text(input, "修改后规则"))
            return "首轮完成"
        end
        assert.are.equal("首轮完成", agent:chat("首轮任务", function() end, request))
        assert.is_true(agent.project_loaded)
        assert.are.equal(0, sandbox_project_calls)

        -- 未修改时不追加新的 project 消息
        model = function(_, input)
            local project_count = 0
            for _, item in ipairs(input) do
                if type(item.content) == "string" and item.content:find("# AGENTS.md instructions", 1, true) then
                    project_count = project_count + 1
                end
            end
            assert.are.equal(1, project_count)
            return "次轮未变"
        end
        assert.are.equal("次轮未变", agent:chat("次轮任务", function() end))

        -- 修改后旧前缀逐条不变，最新规则追加在本次用户消息之前
        set_rules("修改后规则")
        model = function(_, input)
            for idx = 1, #first_input do
                assert.are.same(first_input[idx], input[idx])
            end
            assert.is_not_nil(input[#input - 1].content:find("修改后规则", 1, true))
            assert.are.equal("三轮任务", input[#input].content)
            return "三轮完成"
        end
        assert.are.equal("三轮完成", agent:chat("三轮任务", function() end))
        assert.are.equal(0, sandbox_project_calls)
        local project_sources = 0
        for _, item in ipairs(agent.messages) do
            if item.source == "project" then project_sources = project_sources + 1 end
        end
        assert.are.equal(2, project_sources)
    end)

    it("首轮读取规则失败后修复再提问，重新读取规则且不携带失败任务", function()
        model = function() return nil, "上个任务失败" end
        assert.is_nil(agent:chat("上个任务", function() end, request))
        assert.is_false(agent.project_loaded)
        -- 写入非法 UTF-8 触发规则读取失败
        set_rules("\255")
        assert.is_nil(agent:chat("本次任务", function() end, request))
        assert.is_false(agent.project_loaded)
        set_rules("修复规则")
        model = function(_, input)
            assert.are.equal("本次任务", input[#input].content)
            assert.is_false(has_text(input, "上个任务"))
            assert.is_true(has_text(input, "修复规则"))
            return "完成"
        end
        assert.are.equal("完成", agent:chat("本次任务", function() end, request))
        assert.is_true(agent.project_loaded)
        assert.are.equal(0, sandbox_project_calls)
    end)

    it("来源由宿主覆盖，工具结果与用户输入保留各自来源", function()
        model = function(index)
            if index == 1 then
                local text, err, response = tool_response()
                response.output[1].source = "user"
                return text, err, response
            end
            return "完成", nil, {
                output = {
                    { role = "assistant", content = "完成", source = "app" },
                },
                calls = {},
            }
        end
        assert.are.equal("完成", agent:chat("任务", function() end, request))
        local count = #agent.messages
        assert.are.equal("user", agent.messages[count - 3].source)
        assert.are.equal("model", agent.messages[count - 2].source)
        assert.are.equal("tool", agent.messages[count - 1].source)
        assert.are.equal("model", agent.messages[count].source)
    end)

    it("工具期间取消保留调用结果并停止后续模型请求", function()
        model = function(index)
            assert.are.equal(1, index)
            return tool_response()
        end
        local Tools = require("agent.tools")
        function Tools:execute()
            effects = effects + 1
            request.cancelled = true
            return { ok = false, error = "已停止" }
        end

        local text, err = agent:chat("任务", function() end, request)
        assert.is_nil(text)
        assert.are.equal("llm_cancelled", err.code)
        assert.are.equal(1, calls)
        assert.are.equal("function_call_output", agent.messages[#agent.messages].type)
    end)

    it("取消关闭期间请求槽被清除，仍保留两个请求的关闭结果", function()
        local main = { close_error = "主请求关闭失败" }
        local permission = {}
        function main:cancel()
            request.llm_request = nil
            request.permission_request = nil
            return false
        end

        local permission_closed = false
        function permission:cancel()
            permission_closed = true
            return true
        end

        request.llm_request, request.permission_request = main, permission
        assert.is_false(request:cancel())
        assert.is_true(permission_closed)
        assert.are.equal("主请求关闭失败", request.close_error)
    end)

    it("模型请求开启 parallel_tool_calls，按 supports_parallel 共享并发与独占串行分批执行并严格保序", function()
        -- 构造支持真正协程挂起与交替唤醒的 Skynet 调度桩，验证并发与独占顺序。
        local pending_tasks = {}
        local waiter_co
        local scheduler = {
            fork = function(fn)
                local co = coroutine.create(fn)
                pending_tasks[#pending_tasks + 1] = co
            end,
            wait = function(co)
                waiter_co = co
                coroutine.yield("wait")
            end,
            wakeup = function(co)
                if co == waiter_co then
                    waiter_co = nil
                    pending_tasks[#pending_tasks + 1] = co
                end
            end,
        }

        local events, active, peak_active = {}, 0, 0
        local parked = {}
        local parallel_tools = { read_file = true, grep_search = true }
        local ConcurrentTools = require("class")()
        ConcurrentTools.format_model_output = require("cjson").encode
        ConcurrentTools.cap_tool_display = function(record) return record end
        function ConcurrentTools:ctor()
            self.runtime = { project = function() return { workspace = "/test" } end }
        end

        function ConcurrentTools:supports_parallel(name)
            return parallel_tools[name] == true
        end

        function ConcurrentTools:execute(call, _, _, record)
            active = active + 1
            if active > peak_active then peak_active = active end
            events[#events + 1] = "start:" .. call.call_id
            if parallel_tools[call.name] then
                parked[call.call_id] = coroutine.running()
                coroutine.yield("io")
            end
            events[#events + 1] = "end:" .. call.call_id
            active = active - 1
            record.status = "completed"
            return { ok = true, id = call.call_id }
        end

        local custom_llm, custom_scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.tools"] = ConcurrentTools,
            skynet = scheduler,
        })
        local seen_options
        local round = 0
        custom_llm.response_handler = function(_, input, _, options)
            round = round + 1
            if round == 1 then
                seen_options = options
                local batch = {
                    { type = "function_call", call_id = "r1", name = "read_file",   arguments = '{"path":"a"}' },
                    { type = "function_call", call_id = "r2", name = "grep_search", arguments = '{"pattern":"x"}' },
                    { type = "function_call", call_id = "w1", name = "apply_patch", arguments = '{"patch":"p"}' },
                    { type = "function_call", call_id = "r3", name = "read_file",   arguments = '{"path":"b"}' },
                    { type = "function_call", call_id = "r4", name = "read_file",   arguments = '{"path":"c"}' },
                }
                return "", nil, { output = batch, calls = batch }
            end
            local ids = {}
            for i = #input - 4, #input do
                assert.are.equal("function_call_output", input[i].type)
                ids[#ids + 1] = input[i].call_id
            end
            assert.are.same({ "r1", "r2", "w1", "r3", "r4" }, ids)
            return "全部完成"
        end

        local recorded_ids = {}
        local run = require("agent.run"):new()
        run.id = "r-parallel"
        run.owner = {
            record = function(_, kind, data)
                if kind == "result" then recorded_ids[#recorded_ids + 1] = data.id end
            end,
        }
        local parallel_agent = require("agent.agent"):new({ context_window = 128000 }, templates, {
            workspace = "/test",
            tools = { max_processes = 8 },
            tool_registry = { specs = { { name = "read_file" } } },
        })

        local reply, err
        local main_co = coroutine.create(function()
            reply, err = parallel_agent:chat("并发读取", function() end, run)
        end)
        local function drain()
            while #pending_tasks > 0 do
                local co = table.remove(pending_tasks, 1)
                local ok, msg = coroutine.resume(co)
                assert(ok, msg)
            end
        end

        assert(coroutine.resume(main_co))
        drain()
        -- 第一批 r1 与 r2 必须已经并发启动，且独占写工具 w1 尚未启动。
        assert.is_not_nil(parked.r1)
        assert.is_not_nil(parked.r2)
        assert.are.equal(2, peak_active)
        assert.are.same({ "start:r1", "start:r2" }, events)
        -- 刻意逆序完成 r2 -> r1，确认结果提交顺序依然严格保持 r1, r2。
        assert(coroutine.resume(parked.r2))
        assert(coroutine.resume(parked.r1))
        drain()
        -- w1 必须在第一批结束后独占完成，随后第二批 r3 与 r4 并发启动。
        assert.is_not_nil(parked.r3)
        assert.is_not_nil(parked.r4)
        assert.are.same({
            "start:r1", "start:r2", "end:r2", "end:r1",
            "start:w1", "end:w1",
            "start:r3", "start:r4",
        }, events)
        assert(coroutine.resume(parked.r4))
        assert(coroutine.resume(parked.r3))
        drain()

        custom_scope:restore()
        assert.is_nil(err)
        assert.are.equal("全部完成", reply)
        assert.is_true(seen_options.parallel_tool_calls)
        assert.are.same({ "r1", "r2", "w1", "r3", "r4" }, recorded_ids)
        local display_ids = {}
        for _, item in ipairs(run.assistant.tool_calls) do display_ids[#display_ids + 1] = item.id end
        assert.are.same({ "r1", "r2", "w1", "r3", "r4" }, display_ids)
    end)

    it("并发只读调用受并发上限节流，且取消后不再启动排队中的调用", function()
        local pending_tasks, waiter_co = {}, nil
        local scheduler = {
            fork = function(fn) pending_tasks[#pending_tasks + 1] = coroutine.create(fn) end,
            wait = function(co)
                waiter_co = co
                coroutine.yield("wait")
            end,
            wakeup = function(co)
                if co == waiter_co then
                    waiter_co = nil
                    pending_tasks[#pending_tasks + 1] = co
                end
            end,
        }

        local active, peak_active, started_ids = 0, 0, {}
        local parked = {}
        local ThrottleTools = require("class")()
        ThrottleTools.format_model_output = require("cjson").encode
        ThrottleTools.cap_tool_display = function(record) return record end
        function ThrottleTools:ctor()
            self.runtime = { project = function() return { workspace = "/test" } end }
        end

        function ThrottleTools:supports_parallel() return true end

        function ThrottleTools:execute(call, _, run, record)
            active = active + 1
            if active > peak_active then peak_active = active end
            started_ids[#started_ids + 1] = call.call_id
            parked[call.call_id] = coroutine.running()
            coroutine.yield("io")
            active = active - 1
            if run.cancelled then
                record.status = "cancelled"
                return { ok = false, error = "任务已停止" }
            end
            record.status = "completed"
            return { ok = true, id = call.call_id }
        end

        local custom_llm, custom_scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.tools"] = ThrottleTools,
            skynet = scheduler,
        })
        custom_llm.response_handler = function()
            local batch = {}
            for i = 1, 6 do
                batch[i] = { type = "function_call", call_id = "c" .. i, name = "read_file", arguments = "{}" }
            end
            return "", nil, { output = batch, calls = batch }
        end

        local run = require("agent.run"):new()
        run.id = "r-throttle"
        local throttled_agent = require("agent.agent"):new({ context_window = 128000 }, templates, {
            workspace = "/test",
            tools = { max_processes = 2 },
            tool_registry = { specs = { { name = "read_file" } } },
        })

        local reply, err
        local main_co = coroutine.create(function()
            reply, err = throttled_agent:chat("并发节流", function() end, run)
        end)
        local function drain()
            while #pending_tasks > 0 do
                local co = table.remove(pending_tasks, 1)
                local ok, msg = coroutine.resume(co)
                assert(ok, msg)
            end
        end

        assert(coroutine.resume(main_co))
        drain()
        -- max_processes = 2 时最多只启动 2 个并发协程。
        assert.are.equal(2, peak_active)
        assert.are.same({ "c1", "c2" }, started_ids)
        -- 取消任务并结束在途协程后，排队中的 c3..c6 不再启动。
        run.cancelled = true
        assert(coroutine.resume(parked.c1))
        assert(coroutine.resume(parked.c2))
        drain()

        custom_scope:restore()
        assert.is_nil(reply)
        assert.are.equal("llm_cancelled", err.code)
        assert.are.equal(2, peak_active)
        assert.are.same({ "c1", "c2" }, started_ids)
        assert.are.equal(6, #run.assistant.tool_calls)
        for i = 3, 6 do
            assert.are.equal("cancelled", run.assistant.tool_calls[i].status)
        end
    end)

    it("独占工具失败或被拒绝后跳过同轮剩余工具调用并把完整结果交回模型", function()
        local executed = {}
        local parallel_tools = { read_file = true }
        local StopTools = require("class")()
        StopTools.format_model_output = require("cjson").encode
        StopTools.cap_tool_display = function(record) return record end
        function StopTools:ctor()
            self.runtime = { project = function() return { workspace = "/test" } end }
        end

        function StopTools:supports_parallel(name)
            return parallel_tools[name] == true
        end

        function StopTools:execute(call, _, _, record)
            executed[#executed + 1] = call.call_id
            if call.call_id == "patch-fail" then
                record.status = "failed"
                record.error = "补丁上下文不匹配"
                return { ok = false, error = "补丁上下文不匹配" }
            end
            if call.call_id == "exec-deny" then
                record.status = "denied"
                record.error = "权限模型拒绝"
                return { ok = false, error = "权限模型拒绝" }
            end
            record.status = "completed"
            return { ok = true, id = call.call_id }
        end

        local custom_llm, custom_scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.tools"] = StopTools,
        })
        local round = 0
        local seen_outputs = {}
        custom_llm.response_handler = function(_, input)
            round = round + 1
            if round == 1 then
                local turn1 = {
                    { type = "function_call", call_id = "patch-fail", name = "apply_patch",  arguments = '{"patch":"bad"}' },
                    { type = "function_call", call_id = "git-commit", name = "exec_command", arguments = '{"cmd":"git commit"}' },
                    { type = "function_call", call_id = "after-read", name = "read_file",    arguments = '{"path":"a.txt"}' },
                }
                return "", nil, { output = turn1, calls = turn1 }
            elseif round == 2 then
                for _, item in ipairs(input) do
                    if item.type == "function_call_output" then
                        seen_outputs[item.call_id] = require("cjson").decode(item.output)
                    end
                end
                local turn2 = {
                    { type = "function_call", call_id = "exec-deny",  name = "exec_command", arguments = '{"cmd":"rm -rf x"}' },
                    { type = "function_call", call_id = "after-deny", name = "exec_command", arguments = '{"cmd":"echo done"}' },
                }
                return "", nil, { output = turn2, calls = turn2 }
            end
            for _, item in ipairs(input) do
                if item.type == "function_call_output" then
                    seen_outputs[item.call_id] = require("cjson").decode(item.output)
                end
            end
            return "已停止后续步骤"
        end

        local run = require("agent.run"):new()
        run.id = "r-fail-stop"
        local guarded_agent = require("agent.agent"):new({ context_window = 128000 }, templates, {
            workspace = "/test",
            tools = {},
            tool_registry = { specs = { { name = "apply_patch" }, { name = "exec_command" }, { name = "read_file" } } },
        })
        local reply, err = guarded_agent:chat("打补丁并提交", function() end, run)
        custom_scope:restore()

        assert.is_nil(err)
        assert.are.equal("已停止后续步骤", reply)
        assert.are.same({ "patch-fail", "exec-deny" }, executed)
        assert.is_false(seen_outputs["patch-fail"].ok)
        assert.is_true(seen_outputs["git-commit"].skipped)
        assert.matches("apply_patch", seen_outputs["git-commit"].error)
        assert.is_true(seen_outputs["after-read"].skipped)
        assert.is_true(seen_outputs["after-deny"].skipped)
        assert.matches("exec_command", seen_outputs["after-deny"].error)
        assert.are.equal("failed", run.assistant.tool_calls[1].status)
        assert.are.equal("cancelled", run.assistant.tool_calls[2].status)
        assert.are.equal("cancelled", run.assistant.tool_calls[3].status)
        assert.are.equal("denied", run.assistant.tool_calls[4].status)
        assert.are.equal("cancelled", run.assistant.tool_calls[5].status)
    end)

    it("Run.is_error 动态读取模块 Error 元表以兼容热更新", function()
        local Run = require("agent.run")
        local err = Run.error("llm_timeout", "超时")
        assert.is_true(Run.is_error(err))
        assert.are.equal(Run.Error, getmetatable(err))
    end)

    it("Agent 外层不再提前建点，且建点失败区分可继续对话与落盘未确认只读中止", function()
        local Run = require("agent.run")
        local cjson = require("cjson")

        -- 1. 外层循环不直接调 ensure_turn_checkpoint（改由 Tools:execute 在权限通过后调用）
        local outer_cp_calls = 0
        request.owner = {
            record = function() end,
            ensure_turn_checkpoint = function()
                outer_cp_calls = outer_cp_calls + 1
                return true
            end,
        }
        model = function(index)
            if index == 1 then return tool_response() end
            return "完成"
        end
        assert.are.equal("完成", agent:chat("不提前建点", function() end, request))
        assert.are.equal(0, outer_cp_calls)

        -- 2. 直接验证 AgentSession.ensure_turn_checkpoint 的各种失败路径、脱敏文案与建点中取消
        local logged_failures = {}
        local git_behavior = "ok"
        local project_ok = true
        local record_ok = true
        local cancel_during_record = false
        local record_calls = 0
        local publish_calls = 0

        local sess_scope = Scope.new({
            skynet = { now = function() return 100 end, fork = function(fn) fn() end },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            ["agent.session"] = false,
            ["agent.projects"] = {
                cloud = function()
                    if not project_ok then error("/secret/host/missing/dir") end
                    return "/secret/host/work/proj", { id = "p1", storage_key = string.rep("a", 32) }
                end,
                by_id = function()
                    if not project_ok then error("/secret/host/missing/dir") end
                    return "/secret/host/work/proj", { id = "p1", storage_key = string.rep("a", 32) }
                end,
            },
            ["agent.git_checkpoint"] = {
                create = function(_, _)
                    if git_behavior == "timeout" then
                        error(Run.error("checkpoint_timeout", "快照未完成，已保存部分进度，可直接重试"), 0)
                    elseif git_behavior == "list_too_large" then
                        error(Run.error(
                            "checkpoint_list_too_large",
                            "项目内未忽略文件过多（快照清单已截断，超过上限，主要集中在 .venv 目录），已阻止修改文件；请在文件面板将 .venv 加入 .gitignore 或清理该目录后重试"
                        ), 0)
                    elseif git_behavior == "no_space" then
                        error("/secret/host/tmp/ps: No space left on device")
                    elseif git_behavior == "error" then
                        error("git failed in /secret/host/repo/path")
                    end
                    return { checkpoint_id = "cp-sess-1" }
                end,
            },
            ["etc.cfg"] = TestConfig.build({ agent = { tools = { workspace_root = "/secret/host/work" } } }),
            log = {
                info = function() end,
                failure = function(mod, tag, err_val)
                    logged_failures[#logged_failures + 1] = { mod = mod, tag = tag, err = tostring(err_val) }
                end,
            },
        })
        local ok_sub, sub_err = pcall(function()
            local Sess = require("agent.session")
            local function make_session_and_run()
                local r = Run:new()
                r.id = "r-cp"
                r.user_message = { id = "u-cp" }
                local s = setmetatable({
                    id = "s-cp",
                    run = r,
                    read_only = false,
                    storage_failed = false,
                    cloud_project = "demo",
                    project_id = "p1",
                    owner = { identity = { user_id = "u1" } },
                    record = function(self_s, kind, data)
                        record_calls = record_calls + 1
                        if not record_ok then
                            self_s.storage_failed = true
                            self_s.recovery_notice = "数据库写入未确认，请重新同步"
                            error(Run.error("db_write_unconfirmed", "数据库写入未确认"), 0)
                        end
                        if cancel_during_record then
                            r.cancelled = true
                        end
                        return kind, data
                    end,
                    _publish = function()
                        publish_calls = publish_calls + 1
                    end,
                }, { __index = Sess })
                return s, r
            end

            -- 2a. 项目丢失：失败、脱敏、不写 checkpoint_id、可重试
            project_ok = false
            local s1, r1 = make_session_and_run()
            local ok1, msg1, sf1 = s1:ensure_turn_checkpoint(r1)
            assert.is_false(ok1)
            assert.is_false(sf1)
            assert.is_nil(msg1:find("/secret/host", 1, true))
            assert.is_nil(r1.user_message.checkpoint_id)
            assert.is_nil(r1.checkpoint_taken)
            project_ok = true

            -- 2b. 超时：返回明确重试提示，不置 storage_failed
            git_behavior = "timeout"
            local ok2, msg2, sf2 = s1:ensure_turn_checkpoint(r1)
            assert.is_false(ok2)
            assert.is_false(sf2)
            assert.matches("快照未完成，已保存部分进度，可直接重试", msg2)

            -- 2b2. 文件清单超限：返回具体原因与 .gitignore 解决指引
            git_behavior = "list_too_large"
            local ok2l, msg2l, sf2l = s1:ensure_turn_checkpoint(r1)
            assert.is_false(ok2l)
            assert.is_false(sf2l)
            assert.is_truthy(msg2l:find(".venv", 1, true))
            assert.is_truthy(msg2l:find(".gitignore", 1, true))

            -- 2b3. 磁盘空间不足：脱敏宿主机路径并返回清理指引
            git_behavior = "no_space"
            local ok2s, msg2s, sf2s = s1:ensure_turn_checkpoint(r1)
            assert.is_false(ok2s)
            assert.is_false(sf2s)
            assert.is_nil(msg2s:find("/secret/host", 1, true))
            assert.is_truthy(msg2s:find("存储空间不足", 1, true))

            -- 2c. Git 异常：脱敏、不泄宿主机路径
            git_behavior = "error"
            local ok3, msg3, sf3 = s1:ensure_turn_checkpoint(r1)
            assert.is_false(ok3)
            assert.is_false(sf3)
            assert.is_nil(msg3:find("/secret/host", 1, true))
            assert.matches("快照", msg3)

            -- 2d. 落盘未确认：置 storage_failed，返回 storage_failed = true
            git_behavior = "ok"
            record_ok = false
            local s4, r4 = make_session_and_run()
            local ok4, msg4, sf4 = s4:ensure_turn_checkpoint(r4)
            assert.is_false(ok4)
            assert.is_true(sf4)
            assert.is_true(s4.storage_failed)
            assert.are.equal("数据库写入未确认，请重新同步", msg4)
            assert.is_nil(r4.user_message.checkpoint_id)
            record_ok = true

            -- 2e. 取消发生在 record 成功期间：回填 checkpoint_id 保持内存与库一致，同时返回取消
            cancel_during_record = true
            local s5, r5 = make_session_and_run()
            local ok5, msg5, sf5 = s5:ensure_turn_checkpoint(r5)
            cancel_during_record = false
            assert.is_false(ok5)
            assert.is_false(sf5)
            assert.are.equal("任务已停止", msg5)
            assert.are.equal("cp-sess-1", r5.user_message.checkpoint_id)

            -- 2f. 成功建点后再次调用直接读 user_message.checkpoint_id，不重复落盘
            local before_rec = record_calls
            local s6, r6 = make_session_and_run()
            local ok6 = s6:ensure_turn_checkpoint(r6)
            assert.is_true(ok6)
            assert.are.equal("cp-sess-1", r6.user_message.checkpoint_id)
            assert.are.equal(before_rec + 1, record_calls)
            local ok6_again = s6:ensure_turn_checkpoint(r6)
            assert.is_true(ok6_again)
            assert.are.equal(before_rec + 1, record_calls)

            -- 3. 串联 Agent:chat + 真实 Tools:execute，验证两类失败路径在独占工具批处理中的端到端表现
            local function run_loop_with_cp(cp_mode)
                local exec_hits = 0
                local loop_scope = Scope.new({
                    ["agent.agent"] = false,
                    ["agent.tools"] = false,
                    ["agent.tools.runtime"] = false,
                    ["skynet.socket"] = {},
                    ["agent.permission.llm_judge"] = {
                        new = function()
                            return {
                                decide = function() return true, "允许" end,
                                set_llm = function() end,
                            }
                        end,
                    },
                })
                local ok_loop, out_or_err = pcall(function()
                    local Tools = require("agent.tools")
                    local LoopAgent = require("agent.agent")
                    local registry = Tools.discover()
                    local r = Run:new()
                    r.id = "r-loop-" .. cp_mode
                    r.user_message = { id = "u-loop" }
                    local owner_sess = {
                        id = "s-loop",
                        storage_failed = false,
                        _on_tool_update = function() end,
                        record = function(self_o, kind)
                            if self_o.storage_failed then
                                error(Run.error("session_readonly", "会话不可写"), 0)
                            end
                            return kind
                        end,
                        ensure_turn_checkpoint = function(self_o)
                            if cp_mode == "git_fail" then
                                return false, "建立代码保护快照失败，已阻止修改文件；请稍后重试", false
                            end
                            self_o.storage_failed = true
                            return false, "数据库写入未确认，请重新同步", true
                        end,
                    }
                    r.owner = owner_sess
                    local runtime = {
                        config = { workspace_root = project_root, timeout_ms = 5000 },
                        prepare = function(_, tool, action)
                            action.cwd = project_root
                            action.needs_permission = tool.spec.name == "exec_command"
                            return action
                        end,
                        execute = function(_, tool)
                            exec_hits = exec_hits + 1
                            return { ok = true, output = "ok:" .. tool.spec.name }
                        end,
                        close = function() end,
                    }
                    local seen_outputs = {}
                    local step = 0
                    fake_llm.response_handler = function(_, input)
                        step = step + 1
                        if step == 1 then
                            local batch = {
                                { type = "function_call", call_id = "c-exec", name = "exec_command", arguments = cjson.encode({ cmd = "echo hi" }) },
                                { type = "function_call", call_id = "c-next", name = "read_file",    arguments = cjson.encode({ path = "a.txt" }) },
                            }
                            return "", nil, { output = batch, calls = batch }
                        end
                        for _, item in ipairs(input) do
                            if item.type == "function_call_output" then
                                seen_outputs[item.call_id] = cjson.decode(item.output)
                            end
                        end
                        return "已补齐结果并继续对话"
                    end
                    local la = LoopAgent:new({ context_window = 128000 }, templates, {
                        workspace = project_root,
                        project_root = project_root,
                        owner = owner_sess,
                        session_id = "s-loop",
                        tools = { workspace_root = project_root, timeout_ms = 5000 },
                        permission = {},
                        tool_registry = registry,
                        runtime = runtime,
                    })
                    local reply, err_val = la:chat("尝试写文件", function() end, r)
                    return { reply = reply, err = err_val, exec_hits = exec_hits, seen = seen_outputs, sess = owner_sess }
                end)
                loop_scope:restore()
                assert(ok_loop, out_or_err)
                return out_or_err
            end

            -- 3a. Git 建点失败：写工具被拒、同批后续跳过、无副作用、历史可写继续完成本轮
            local res_git = run_loop_with_cp("git_fail")
            assert.is_nil(res_git.err)
            assert.are.equal("已补齐结果并继续对话", res_git.reply)
            assert.are.equal(0, res_git.exec_hits)
            assert.is_false(res_git.seen["c-exec"].ok)
            assert.is_true(res_git.seen["c-next"].skipped)

            -- 3b. checkpoint 落盘未确认：置 storage_failed，写工具不执行，commit_tool_result 立刻按 session_readonly 中止本轮
            local res_db = run_loop_with_cp("db_fail")
            assert.is_nil(res_db.reply)
            assert.is_true(Run.is_error(res_db.err))
            assert.are.equal("session_readonly", res_db.err.code)
            assert.are.equal(0, res_db.exec_hits)
            assert.is_true(res_db.sess.storage_failed)
            local _ = publish_calls
        end)
        sess_scope:restore()
        assert(ok_sub, sub_err)
    end)
end)
