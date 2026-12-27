local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local error_code = require("error_code")

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do out[k] = deep_copy(val) end
    return out
end

local function get_dot(doc, path)
    local cur = doc
    for seg in path:gmatch("[^.]+") do
        if type(cur) ~= "table" then return nil end
        cur = cur[seg]
    end
    return cur
end

local function set_dot(doc, path, val)
    local parts = {}
    for seg in path:gmatch("[^.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        local k = parts[i]
        if type(cur[k]) ~= "table" then cur[k] = {} end
        cur = cur[k]
    end
    cur[parts[#parts]] = deep_copy(val)
end

local function unset_dot(doc, path)
    local parts = {}
    for seg in path:gmatch("[^.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        local k = parts[i]
        if type(cur[k]) ~= "table" then return end
        cur = cur[k]
    end
    cur[parts[#parts]] = nil
end

local function matches_filter(doc, filter)
    for k, cond in pairs(filter or {}) do
        local val = get_dot(doc, k)
        if type(cond) == "table" and cond["$exists"] ~= nil then
            if (val ~= nil) ~= cond["$exists"] then return false end
        else
            if val ~= cond then return false end
        end
    end
    return true
end

local function remove_dir_recursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_dir_recursive(path .. "/" .. name)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
end

local function create_harness(tmp_root)
    local ready_queue = {}
    local timers = {}
    local logs = { info = {}, failure = {} }
    local usage_records = {}
    local limiter_events = {}
    local limiter_active = 0
    local limiter_block_next = false
    local limiter_waiter = nil
    local open_stream_calls = {}
    local release_confirm_calls = {}
    local open_stream_handler = nil
    local release_confirm_handler = nil
    local next_rand = 0
    local collections = { settings = {}, sessions = {}, history = {} }

    local function enqueue(co)
        ready_queue[#ready_queue + 1] = co
    end

    local function pump()
        local guard = 0
        while #ready_queue > 0 do
            guard = guard + 1
            assert(guard < 5000, "协程死循环")
            local co = table.remove(ready_queue, 1)
            if coroutine.status(co) == "suspended" then
                local ok, err = coroutine.resume(co)
                assert(ok, tostring(err))
            end
        end
    end

    local function fire_timers()
        local list = timers
        timers = {}
        for _, fn in ipairs(list) do fn() end
        pump()
    end

    local skynet_mock = {
        now = function() return 100 end,
        fork = function(fn, ...)
            local args = { ... }
            local co = coroutine.create(function() fn(table.unpack(args)) end)
            enqueue(co)
            return co
        end,
        wait = function() coroutine.yield() end,
        wakeup = function(co)
            if co and coroutine.status(co) == "suspended" then enqueue(co) end
        end,
        sleep = function()
            enqueue(coroutine.running())
            coroutine.yield()
        end,
        timeout = function(_ticks, fn)
            timers[#timers + 1] = fn
        end,
    }

    local function db_handle(command, collection, ...)
        local col = collections[collection]
        if command == "find" then
            local filter = select(1, ...)
            local rows = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then rows[#rows + 1] = deep_copy(doc) end
            end
            return error_code.succ, rows
        elseif command == "find_one" then
            local filter = select(1, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then return error_code.succ, deep_copy(doc) end
            end
            return error_code.succ, nil
        elseif command == "store_fields" then
            local key, fields = select(1, ...), select(2, ...)
            local found = nil
            for _, doc in pairs(col) do
                if matches_filter(doc, key) then
                    found = doc; break
                end
            end
            if not found then
                found = deep_copy(key)
                col[found._id or tostring(#col + 1)] = found
            end
            for fk, fv in pairs(fields or {}) do set_dot(found, fk, fv) end
            return error_code.succ, 1
        elseif command == "update_fields" then
            local filter, fields = select(1, ...), select(2, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for fk, fv in pairs(fields or {}) do set_dot(doc, fk, fv) end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        elseif command == "clear_field_if" then
            local filter, unset_fields = select(1, ...), select(2, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for uk, uv in pairs(unset_fields or {}) do
                        unset_dot(doc, type(uk) == "number" and uv or uk)
                    end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        elseif command == "inc_usage" then
            usage_records[#usage_records + 1] = deep_copy(collection)
            return error_code.succ, 1
        end
        error("unsupported db cmd: " .. tostring(command))
    end

    local runtime_mock = {
        project_lease_key = function(binding)
            return tostring(binding.directory) .. ":" .. tostring(binding.project_id)
        end,
        open_stream = function(cfg, opts)
            open_stream_calls[#open_stream_calls + 1] = { cfg = cfg, opts = opts }
            if open_stream_handler then
                return open_stream_handler(cfg, opts)
            end
            return nil, {
                error_kind = "runtime_unavailable",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "no mock handler",
            }
        end,
        release_and_confirm = function(params, cfg)
            release_confirm_calls[#release_confirm_calls + 1] = { params = params, cfg = cfg }
            if release_confirm_handler then
                return release_confirm_handler(params, cfg)
            end
            return "confirmed_destroyed", nil
        end,
    }

    local limiter_mock = {
        acquire = function(purpose, req, run)
            limiter_events[#limiter_events + 1] = { event = "acquire", purpose = purpose }
            if limiter_block_next then
                limiter_block_next = false
                local co = coroutine.running()
                local cancelled = false
                limiter_waiter = co
                if req then
                    req.limiter_cancel = function()
                        cancelled = true
                        if limiter_waiter == co then
                            limiter_waiter = nil
                            skynet_mock.wakeup(co)
                        end
                    end
                end
                skynet_mock.wait(co)
                if req then req.limiter_cancel = nil end
                if cancelled or (run and run.cancelled) then
                    limiter_events[#limiter_events + 1] = { event = "cancelled", purpose = purpose }
                    return nil, require("agent.run").error("llm_cancelled", "用户已取消生成")
                end
            end
            limiter_active = limiter_active + 1
            local released = false
            return setmetatable({
                release = function()
                    if released then return end
                    released = true
                    limiter_active = limiter_active - 1
                    limiter_events[#limiter_events + 1] = { event = "release", purpose = purpose }
                end,
            }, { __close = function(self) self:release() end }), nil
        end,
    }

    local scope = Scope.new({
        skynet = skynet_mock,
        ["skynet.crypt"] = {
            randomkey = function()
                next_rand = next_rand + 1
                return string.format("rk%06d", next_rand)
            end,
            hexencode = function(s)
                return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
            end,
        },
        ["helper.crypto"] = {
            random_hex = function(n)
                next_rand = next_rand + 1
                return string.format("%0" .. tostring(n * 2) .. "x", next_rand):sub(1, n * 2)
            end,
        },
        rpc = {
            call_timeout = function(_ticks, target, command, collection, ...)
                assert(target == ".database")
                return db_handle(command, collection, ...)
            end,
        },
        log = {
            info = function(tag, action, fmt, ...)
                logs.info[#logs.info + 1] = string.format("%s:%s:" .. tostring(fmt or ""), tag, action, ...)
            end,
            failure = function(tag, action, err)
                logs.failure[#logs.failure + 1] = tostring(tag) .. ":" .. tostring(action) .. ":" .. tostring(err)
            end,
        },
        ["etc.cfg"] = {
            agent = {
                tools = {
                    sandbox_addr = "127.0.0.1:18091",
                    workspace_root = tmp_root,
                    app_id = "agent",
                    timeout_ms = 60000,
                },
                cli = {
                    turn_timeout_ms = 600000,
                    auth_timeout_ms = 900000,
                    agy_max_concurrent = 4,
                    codex_oauth_max_concurrent = 1,
                    codex_apikey_max_concurrent = 2,
                },
            },
        },
        ["agent.tools.runtime"] = runtime_mock,
        ["agent.llm.limiter"] = limiter_mock,
        ["agent.cli_auth"] = false,
        ["agent.persistence"] = false,
        ["agent.usage"] = false,
        ["agent.run"] = false,
        ["agent.kernel.event_mapper"] = false,
        ["agent.kernel.external_base"] = false,
        ["agent.kernel.codex"] = false,
        ["agent.kernel.agy"] = false,
        ["agent.kernel.registry"] = false,
    })

    local CliAuth = require("agent.cli_auth")
    local Store = require("agent.persistence")
    local Run = require("agent.run")
    local CodexKernel = require("agent.kernel.codex")
    local AgyKernel = require("agent.kernel.agy")
    local Registry = require("agent.kernel.registry")

    local function make_app(user_id, auth_overrides)
        local published = {}
        local app = {
            identity = { user_id = user_id, username = user_id .. "_name" },
            sessions = {},
            session_order = {},
            project_catalog = { records = {} },
            custom_skills = {},
            cli_auth_status = CliAuth.default_status(),
            cli_auth_state = CliAuth.new_runtime_state(),
            closed = false,
            published = published,
            publish = function(_self, name, payload)
                published[#published + 1] = { name = name, payload = deep_copy(payload) }
            end,
        }
        Store.restore(app)
        if type(auth_overrides) == "table" then
            for k, v in pairs(auth_overrides) do
                Store.save_cli_auth_kernel(app, k, v)
                for fk, fv in pairs(v) do app.cli_auth_status[k][fk] = fv end
            end
        end
        return app
    end

    local function make_binding(user_id)
        local storage_key = string.rep("a", 32)
        return {
            directory = "75736572/projects-by-id/" .. storage_key,
            project_id = "proj-1",
            storage_key = storage_key,
            user_id = user_id,
            project_name = "demo-proj",
        }
    end

    ---构建假沙盒流句柄（按 JSON-RPC 请求行驱动响应并模拟真实退出/强杀/失联）。
    local function make_stream_handle(opts, behavior)
        behavior = behavior or {}
        local waiters = {}
        local stdin_lines = {}
        local stdin_buf = ""
        local handle = {
            instance_meta = behavior.instance_meta or {
                lease_hash = "lh-1",
                pod_name = "sb-agent-ext-1",
                pod_uid = "uid-ext-1",
            },
            dispatched_to_remote = true,
            done = false,
            cli_exit_code = behavior.cli_exit_code or 0,
            exit_code = 0,
            exec_terminated_ok = behavior.exec_terminated_ok ~= false,
            timed_out = false,
            sandbox_error = nil,
            stdin_lines = stdin_lines,
            stdin_closed = false,
            terminated = false,
        }
        local function process_stdin_data(data)
            stdin_buf = stdin_buf .. data
            while true do
                local nl = stdin_buf:find("\n", 1, true)
                if not nl then break end
                local line = stdin_buf:sub(1, nl - 1)
                stdin_buf = stdin_buf:sub(nl + 1)
                if line:match("%S") then
                    stdin_lines[#stdin_lines + 1] = line
                    if behavior.on_stdin_line then
                        skynet_mock.fork(function()
                            behavior.on_stdin_line(handle, line, opts.on_stdout, opts.on_stderr)
                        end)
                    end
                end
            end
        end
        function handle:finish(cli_code, confirmed)
            if self.done then return end
            self.cli_exit_code = cli_code ~= nil and cli_code or 0
            self.exec_terminated_ok = (confirmed ~= false)
            self.exit_code = (confirmed ~= false) and 0 or 125
            self.done = true
            local list = waiters
            waiters = {}
            for _, co in ipairs(list) do skynet_mock.wakeup(co) end
        end

        function handle:write_stdin(data)
            if self.done or self.stdin_closed then return false end
            process_stdin_data(data)
            return true
        end

        function handle:close_stdin()
            if self.stdin_closed then return end
            self.stdin_closed = true
            if behavior.on_close_stdin then
                skynet_mock.fork(function() behavior.on_close_stdin(handle) end)
            elseif behavior.auto_exit_on_close ~= false then
                skynet_mock.fork(function()
                    handle:finish(behavior.cli_exit_code or 0, behavior.exec_terminated_ok ~= false)
                end)
            end
        end

        function handle:terminate()
            self.terminated = true
            handle:finish(125, false)
        end

        function handle:wait()
            while not self.done do
                waiters[#waiters + 1] = coroutine.running()
                skynet_mock.wait()
            end
            return true
        end

        function handle:is_confirmed_exited()
            return self.done and self.exec_terminated_ok and self.exit_code == 0 and not self.timed_out
        end

        -- 先执行两步屏障回调 on_instance_meta；仅显式返回 true 允许派发，否则绝不返回 handle（模拟未发载荷）
        if opts.on_instance_meta then
            local ok_m, res_m, err_m = pcall(opts.on_instance_meta, handle.instance_meta)
            if not ok_m or res_m ~= true then
                return nil, {
                    error_kind = "meta_persist_failed",
                    dispatched_to_remote = false,
                    termination_state = "not_started",
                    message = tostring(err_m or "persist failed"),
                }
            end
        end
        if type(opts.task.initial_stdin) == "string" and #opts.task.initial_stdin > 0 then
            process_stdin_data(opts.task.initial_stdin)
        end
        if behavior.on_open then
            skynet_mock.fork(function() behavior.on_open(handle, opts.on_stdout, opts.on_stderr) end)
        end
        return handle, nil
    end

    return {
        scope = scope,
        logs = logs,
        usage_records = usage_records,
        limiter_events = limiter_events,
        get_limiter_active = function() return limiter_active end,
        set_limiter_block_next = function(v) limiter_block_next = v end,
        open_stream_calls = open_stream_calls,
        release_confirm_calls = release_confirm_calls,
        set_open_stream = function(fn) open_stream_handler = fn end,
        set_release_confirm = function(fn) release_confirm_handler = fn end,
        collections = collections,
        CliAuth = CliAuth,
        Store = Store,
        Run = Run,
        CodexKernel = CodexKernel,
        AgyKernel = AgyKernel,
        Registry = Registry,
        make_app = make_app,
        make_binding = make_binding,
        make_stream_handle = make_stream_handle,
        pump = pump,
        fire_timers = fire_timers,
        skynet = skynet_mock,
    }
end

describe("任务 1.4：外部内核（ExternalBase / CodexKernel / AgyKernel）完整契约与假沙盒测试", function()
    local tmp_root
    local h

    before_each(function()
        tmp_root = "/tmp/skynet-ext-kernel-spec-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
        h = create_harness(tmp_root)
    end)

    after_each(function()
        h.scope:restore()
        remove_dir_recursive(tmp_root)
    end)

    it("CodexKernel 编排结构化审稿：参数正确、仅取 phase=final_answer 忽略 commentary、走 workflow 队列并记录用量", function()
        local app = h.make_app("u-codex-1", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.Registry.create("codex", {
            app = app,
            binding = h.make_binding("u-codex-1"),
            model_id = "gpt-5.4",
            reasoning_effort = "high",
        })

        local captured_opts = nil
        local seen_thread_start = nil
        local seen_turn_start = nil
        h.set_open_stream(function(_cfg, opts)
            captured_opts = opts
            assert.is_true(opts.suppress_raw_stderr_log)
            assert.is_true(opts.two_step_barrier)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { account = { type = "chatgpt" } },
                        }) .. "\n")
                    elseif msg.method == "thread/start" then
                        seen_thread_start = msg.params
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { thread = { id = "thr-eph-1" } },
                        }) .. "\n")
                    elseif msg.method == "turn/start" then
                        seen_turn_start = msg.params
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { turn = { id = "turn-1" } },
                        }) .. "\n")
                        -- 先输出 commentary，再调工具，最后才输出 phase=final_answer JSON
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "item/agentMessage/delta",
                            params = { itemId = "m1", delta = "先检查一下代码..." },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "item/completed",
                            params = {
                                item = { type = "agentMessage", id = "m1", phase = "commentary", text = "先检查一下代码..." },
                            },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "item/started",
                            params = {
                                item = { type = "commandExecution", id = "cmd-1", command = "ls -la", cwd = "/workspace" },
                            },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "item/completed",
                            params = {
                                item = {
                                    type = "commandExecution",
                                    id = "cmd-1",
                                    status = "completed",
                                    exitCode = 0,
                                    aggregatedOutput = "README.md\n",
                                },
                            },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "thread/tokenUsage/updated",
                            params = {
                                tokenUsage = {
                                    last = { inputTokens = 500, cachedInputTokens = 200, outputTokens = 80, reasoningOutputTokens = 30 },
                                },
                            },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "turn/completed",
                            params = {
                                turn = {
                                    id = "turn-1",
                                    status = "completed",
                                    items = {
                                        { type = "agentMessage", id = "m1", phase = "commentary", text = "非 JSON 旁白" },
                                        {
                                            type = "agentMessage",
                                            id = "m2",
                                            phase = "final_answer",
                                            text = '{"approved":true,"summary":"ok"}',
                                        },
                                    },
                                },
                            },
                        }) .. "\n")
                    end
                end,
            })
        end)

        local structured_cb_val = nil
        local tool_events = {}
        local run = h.Run:new()
        local outcome
        h.skynet.fork(function()
            outcome = kernel:run_turn({
                text = "请审稿",
                mode = "read_only",
                is_orchestrated = true,
                output_schema = { type = "object", properties = { approved = { type = "boolean" } } },
            }, run, {
                on_tool_start = function(id) tool_events[#tool_events + 1] = "start:" .. id end,
                on_tool_complete = function(id) tool_events[#tool_events + 1] = "done:" .. id end,
                on_structured_result = function(val) structured_cb_val = val end,
            })
        end)
        h.pump()

        assert.is_true(outcome.ok)
        assert.are.equal("confirmed_exited", outcome.termination_state)
        assert.are.equal(0, #h.release_confirm_calls)
        assert.is_true(outcome.structured_result.approved)
        assert.are.equal("ok", structured_cb_val.summary)
        assert.are.same({ "start:cmd-1", "done:cmd-1" }, tool_events)

        -- 验证只读模板、独立 /proj-state 挂载与防污染参数
        assert.are.equal("codex-ro", captured_opts.template)
        assert.is_truthy(captured_opts.mount_subpaths["proj-state"]:find("project-cli-state", 1, true))
        assert.are.equal("/usr/local/bin/codex", captured_opts.task.argv[1])
        assert.is_true(seen_thread_start.ephemeral)
        assert.are.equal("never", seen_thread_start.approvalPolicy)
        assert.are.equal("externalSandbox", seen_turn_start.sandboxPolicy.type)
        assert.are.equal("enabled", seen_turn_start.sandboxPolicy.networkAccess)

        -- 验证编排走 workflow 队列并记入 usage_daily(purpose="workflow")，且锁已清零
        assert.are.equal("workflow", h.limiter_events[1].purpose)
        assert.are.equal(0, h.get_limiter_active())
        assert.are.equal(1, #h.usage_records)
        assert.are.equal("workflow", h.usage_records[1].purpose)
        assert.is_nil(h.Store.get_cli_auth_doc(app).codex.active_exec)
    end)

    it("CodexKernel 遇 WebSocket 401(willRetry=true) 首次立即 turn/interrupt 截断、落库标过期且零凭据日志泄露", function()
        local secret = "FAKE_SECRET_TOKEN"
        local app = h.make_app("u-codex-401", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.CodexKernel:new({
            app = app,
            binding = h.make_binding("u-codex-401"),
            model_id = "gpt-5.4",
        })

        local saw_interrupt = false
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out, emit_err)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { account = { type = "chatgpt" } },
                        }) .. "\n")
                    elseif msg.method == "thread/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { thread = { id = "thr-401" } },
                        }) .. "\n")
                    elseif msg.method == "turn/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { turn = { id = "turn-401" } },
                        }) .. "\n")
                        emit_err("raw stderr secret=" .. secret .. "\n")
                        -- 模拟阶段 0 真实 WebSocket 401 对象形态错误（带 willRetry=true 与含密钥片段的 additionalDetails）
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "error",
                            params = {
                                willRetry = true,
                                error = {
                                    message = "unauthorized",
                                    additionalDetails = "Authorization: Bearer " .. secret,
                                    codexErrorInfo = {
                                        responseStreamDisconnected = { httpStatusCode = 401 },
                                    },
                                },
                            },
                        }) .. "\n")
                    elseif msg.method == "turn/interrupt" then
                        saw_interrupt = true
                    end
                end,
            })
        end)

        local run = h.Run:new()
        local outcome
        h.skynet.fork(function()
            outcome = kernel:run_turn({ text = "hi", mode = "workspace_write" }, run, {})
        end)
        h.pump()

        assert.is_false(outcome.ok)
        assert.are.equal("cli_auth_expired", outcome.error_kind)
        assert.is_true(saw_interrupt)
        assert.are.equal(1, #h.open_stream_calls) -- 绝不额外起 cli-auth Pod
        assert.is_false(app.cli_auth_status.codex.authorized)
        assert.are.equal("expired", app.cli_auth_status.codex.status)
        -- 敏感信息零出现在日志与错误消息中
        local dumped = cjson.encode(h.logs) .. "\n" .. cjson.encode(outcome)
        assert.is_nil(dumped:find(secret, 1, true))
    end)

    it("CodexKernel 续聊自愈、原生 turn/steer 与 turn/interrupt 优雅取消（0 次 K8s 查询）", function()
        local app = h.make_app("u-codex-steer", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.CodexKernel:new({
            app = app,
            binding = h.make_binding("u-codex-steer"),
            model_id = "gpt-5.4",
            external_session_id = "stale-thread-id",
        })

        local saw_steer = nil
        local saw_interrupt = false
        local notices = {}
        local active_emit = nil

        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    active_emit = emit_out
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { account = { type = "chatgpt" } },
                        }) .. "\n")
                    elseif msg.method == "thread/resume" then
                        -- 模拟旧 thread 丢失 -> 应自动新建 thread/start
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            error = { code = -32001, message = "thread not found" },
                        }) .. "\n")
                    elseif msg.method == "thread/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { thread = { id = "fresh-thread-2" } },
                        }) .. "\n")
                    elseif msg.method == "turn/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = { turn = { id = "turn-live-2" } },
                        }) .. "\n")
                    elseif msg.method == "turn/steer" then
                        saw_steer = msg.params
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = {},
                        }) .. "\n")
                    elseif msg.method == "turn/interrupt" then
                        saw_interrupt = true
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "turn/completed",
                            params = { turn = { id = "turn-live-2", status = "interrupted" } },
                        }) .. "\n")
                    end
                end,
            })
        end)

        local run = h.Run:new()
        local outcome
        h.skynet.fork(function()
            outcome = kernel:run_turn({ text = "开始干活", mode = "workspace_write" }, run, {
                on_status_notice = function(t) notices[#notices + 1] = t end,
            })
        end)
        h.pump()

        assert.are.equal("fresh-thread-2", kernel.external_session_id)
        assert.are.equal(1, #notices)
        assert.is_truthy(active_emit)

        -- 原生中途插话（须等 turn/steer RPC 明确成功响应）
        local ok_steer, steer_err, steer_state
        h.skynet.fork(function()
            ok_steer, steer_err, steer_state = kernel:steer(run, "顺便加上单测")
        end)
        h.pump()
        assert.is_true(ok_steer)
        assert.is_nil(steer_err)
        assert.are.equal("accepted", steer_state)
        assert.is_truthy(saw_steer)
        assert.are.equal("fresh-thread-2", saw_steer.threadId)
        assert.are.equal("turn-live-2", saw_steer.expectedTurnId)

        -- 协议级优雅取消（走 turn/interrupt，不提前断 socket，0 次 K8s 查询）
        run:cancel()
        h.pump()
        assert.is_true(saw_interrupt)
        assert.is_false(outcome.ok)
        assert.are.equal("cancelled", outcome.error_kind)
        assert.are.equal("confirmed_exited", outcome.termination_state)
        assert.are.equal(0, #h.release_confirm_calls)
        assert.is_nil(h.Store.get_cli_auth_doc(app).codex.active_exec)
    end)

    it("可写轮次遇 cli_transient/429 绝不底层重试；require_destroy_on_exit 正常退出仍须确认销毁；异常 unconfirmed 锁 Codex 但释放全局槽", function()
        local app = h.make_app("u-codex-write", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.CodexKernel:new({
            app = app,
            binding = h.make_binding("u-codex-write"),
            model_id = "gpt-5.4",
        })

        -- 1. 可写轮次遇 429 限流 -> 仅 1 次沙盒执行，绝不底层重试
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(_handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { account = { type = "chatgpt" } } }) ..
                            "\n")
                    elseif msg.method == "thread/start" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { thread = { id = "t-429" } } }) ..
                            "\n")
                    elseif msg.method == "turn/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "error",
                            params = { willRetry = false, error = { codexErrorInfo = "rateLimitExceeded" } },
                        }) .. "\n")
                    end
                end,
            })
        end)
        local o1
        h.skynet.fork(function()
            o1 = kernel:run_turn({ text = "改代码", mode = "workspace_write" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_false(o1.ok)
        assert.are.equal("cli_rate_limited", o1.error_kind)
        assert.is_true(o1.dispatched_to_remote)
        assert.are.equal("confirmed_exited", o1.termination_state)
        assert.are.equal(1, #h.open_stream_calls)
        assert.are.equal(0, #h.release_confirm_calls)

        -- 2. 工作台 implement（require_destroy_on_exit = true）即使正常退出也强制调用 release_and_confirm
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                instance_meta = { lease_hash = "lh-impl", pod_name = "sb-impl-1", pod_uid = "uid-impl-1" },
                on_stdin_line = function(_handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { account = { type = "chatgpt" } } }) ..
                            "\n")
                    elseif msg.method == "thread/start" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { thread = { id = "t-impl" } } }) ..
                            "\n")
                    elseif msg.method == "turn/start" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "turn/completed",
                            params = {
                                turn = {
                                    id = "turn-impl",
                                    status = "completed",
                                    items = { { type = "agentMessage", phase = "final_answer", text = "done" } },
                                },
                            },
                        }) .. "\n")
                    end
                end,
            })
        end)
        h.set_release_confirm(function(params)
            assert.are.equal("workflow:proj-1:task-9", params.lease_key)
            assert.are.equal("sb-impl-1", params.pod_name)
            return "confirmed_destroyed", nil
        end)
        local o2
        h.skynet.fork(function()
            o2 = kernel:run_turn({
                text = "实施任务",
                mode = "workspace_write",
                is_orchestrated = true,
                exclusive_lease_key = "workflow:proj-1:task-9",
                require_destroy_on_exit = true,
            }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(o2.ok)
        assert.are.equal("confirmed_destroyed", o2.termination_state)
        assert.are.equal(1, #h.release_confirm_calls)

        -- 3. 非零退出缺结束帧 + release_and_confirm 返回 unconfirmed -> 保持锁死 Codex 跨重启，但立刻释放全局 .llm_limiter
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                exec_terminated_ok = false,
                cli_exit_code = 125,
                instance_meta = { lease_hash = "lh-bad", pod_name = "sb-bad-1", pod_uid = "uid-bad-1" },
                on_open = function(handle)
                    handle:finish(125, false)
                end,
            })
        end)
        h.set_release_confirm(function() return "unconfirmed", "k8s timeout" end)
        local o3
        h.skynet.fork(function()
            o3 = kernel:run_turn({ text = "再试", mode = "workspace_write" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_false(o3.ok)
        assert.are.equal("remote_stop_unconfirmed", o3.error_kind)
        assert.are.equal("unconfirmed", o3.termination_state)
        assert.are.equal(0, h.get_limiter_active()) -- 全局槽已归还
        local db_doc = h.Store.get_cli_auth_doc(app)
        assert.are.equal("unconfirmed", db_doc.codex.active_exec.state)
        assert.are.equal("sb-bad-1", db_doc.codex.active_exec.pod_name)

        -- 重启后新请求立即被拦截
        local app_restarted = h.make_app("u-codex-write")
        local kernel_restarted = h.CodexKernel:new({
            app = app_restarted,
            binding = h.make_binding("u-codex-write"),
            model_id = "gpt-5.4",
        })
        local o4
        h.skynet.fork(function()
            o4 = kernel_restarted:run_turn({ text = "重启后", mode = "read_only" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_false(o4.ok)
        assert.are.equal("codex_locked_unconfirmed", o4.error_kind)
        assert.are.equal("not_started", o4.termination_state)
    end)

    it("两步屏障：写坐标失败绝不发载荷且清零 starting；.llm_limiter 排队取消归还 Codex 用户槽", function()
        local app = h.make_app("u-codex-barrier", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.CodexKernel:new({
            app = app,
            binding = h.make_binding("u-codex-barrier"),
            model_id = "gpt-5.4",
        })

        -- 1. 上层 on_instance_meta 拒绝 -> 不发载荷、返回 not_started、清零 starting
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {})
        end)
        local o1
        h.skynet.fork(function()
            o1 = kernel:run_turn({ text = "hi", mode = "workspace_write" }, h.Run:new(), {
                on_instance_meta = function() return false, "task db write failed" end,
            })
        end)
        h.pump()
        assert.is_false(o1.ok)
        assert.is_false(o1.dispatched_to_remote)
        assert.are.equal("not_started", o1.termination_state)
        assert.is_nil(h.Store.get_cli_auth_doc(app).codex.active_exec)

        -- 2. 在 .llm_limiter 排队等待期间取消 -> 返回 not_started 并释放用户级 Codex 槽
        h.set_limiter_block_next(true)
        local run2 = h.Run:new()
        local o2
        h.skynet.fork(function()
            o2 = kernel:run_turn({ text = "排队", mode = "read_only" }, run2, {})
        end)
        h.pump()
        assert.is_nil(o2)
        assert.is_truthy(app.cli_auth_state.codex_owner)
        run2:cancel()
        h.pump()
        assert.is_false(o2.ok)
        assert.are.equal("cancelled", o2.error_kind)
        assert.are.equal("not_started", o2.termination_state)
        assert.is_nil(app.cli_auth_state.codex_owner)
    end)

    it("AgyKernel 混合模式：常规 ACP 并发工具+session/cancel；结构化 stream-json 拦截 denied_actions 假成功与未授权快速失败", function()
        local app = h.make_app("u-agy-1", {
            agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local kernel = h.Registry.create("agy", {
            app = app,
            binding = h.make_binding("u-agy-1"),
            model_id = "gemini-3.1-pro",
        })
        assert.is_false(kernel:capabilities().supports_steer)
        local ok_steer = kernel:steer(h.Run:new(), "插话")
        assert.is_false(ok_steer)

        -- 1. 常规模式走 agy acp：验证并发 tool_call 与 usage
        local seen_argv = nil
        h.set_open_stream(function(_cfg, opts)
            seen_argv = opts.task.argv
            return h.make_stream_handle(opts, {
                on_stdin_line = function(_handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { protocolVersion = 1 } }) .. "\n")
                    elseif msg.method == "session/new" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { sessionId = "acp-s-1" } }) ..
                            "\n")
                    elseif msg.method == "session/set_config_option" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = {} }) .. "\n")
                    elseif msg.method == "session/prompt" then
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "session/update",
                            params = { update = { sessionUpdate = "tool_call", toolCallId = "tc-A", title = "read_a", status = "in_progress" } },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "session/update",
                            params = { update = { sessionUpdate = "tool_call", toolCallId = "tc-B", title = "read_b", status = "in_progress" } },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "session/update",
                            params = { update = { sessionUpdate = "tool_call_update", toolCallId = "tc-B", status = "completed", rawOutput = "B ok" } },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "session/update",
                            params = { update = { sessionUpdate = "tool_call_update", toolCallId = "tc-A", status = "completed", rawOutput = "A ok" } },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            method = "session/update",
                            params = { update = { sessionUpdate = "agent_message_chunk", content = { text = "全部读完" } } },
                        }) .. "\n")
                        emit_out(cjson.encode({
                            jsonrpc = "2.0",
                            id = msg.id,
                            result = {
                                stopReason = "end_turn",
                                usage = { inputTokens = 1000, cachedReadTokens = 300, cachedWriteTokens = 100, outputTokens = 200, thoughtTokens = 50 },
                            },
                        }) .. "\n")
                    end
                end,
            })
        end)

        local events = {}
        local o_acp
        h.skynet.fork(function()
            o_acp = kernel:run_turn({ text = "读两个文件", mode = "read_only" }, h.Run:new(), {
                on_tool_start = function(id) events[#events + 1] = "S:" .. id end,
                on_tool_complete = function(id) events[#events + 1] = "C:" .. id end,
            })
        end)
        h.pump()
        assert.is_true(o_acp.ok)
        assert.are.equal("全部读完", o_acp.text)
        assert.are.equal("acp", seen_argv[2])
        assert.are.same({ "S:tc-A", "S:tc-B", "C:tc-B", "C:tc-A" }, events)
        assert.are.equal(400, o_acp.usage.cached_tokens)

        -- 2. 结构化输出模式走 agy -p --output-format stream-json --json-schema：拦截 denied_actions 假成功
        h.set_open_stream(function(_cfg, opts)
            seen_argv = opts.task.argv
            return h.make_stream_handle(opts, {
                on_open = function(handle, emit_out)
                    emit_out(cjson.encode({
                        type = "result",
                        status = "SUCCESS",
                        response = "",
                        denied_actions = { { action = "write_file" } },
                    }) .. "\n")
                    handle:finish(0, true)
                end,
            })
        end)
        local o_denied
        h.skynet.fork(function()
            o_denied = kernel:run_turn({
                text = "审稿",
                mode = "read_only",
                output_schema = { type = "object" },
            }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_false(o_denied.ok)
        assert.are.equal("cli_failed", o_denied.error_kind)
        assert.are.equal("-p", seen_argv[2])

        -- 3. 结构化输出合法返回 structured_output
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_open = function(handle, emit_out)
                    emit_out(cjson.encode({
                        type = "result",
                        status = "SUCCESS",
                        structured_output = { approved = true, issues = {} },
                        usage = { input_tokens = 200, output_tokens = 40, thinking_tokens = 15 },
                    }) .. "\n")
                    handle:finish(0, true)
                end,
            })
        end)
        local o_ok
        h.skynet.fork(function()
            o_ok = kernel:run_turn({
                text = "审稿",
                mode = "read_only",
                is_orchestrated = true,
                output_schema = { type = "object" },
            }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(o_ok.ok)
        assert.is_true(o_ok.structured_result.approved)

        -- 4. 未授权时快速失败（0 沙盒调用，规避 60 秒阻塞）
        h.CliAuth.mark_expired(app, "agy")
        local before_calls = #h.open_stream_calls
        local o_unauth
        h.skynet.fork(function()
            o_unauth = kernel:run_turn({
                text = "审稿",
                mode = "read_only",
                output_schema = { type = "object" },
            }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_false(o_unauth.ok)
        assert.are.equal("cli_auth_expired", o_unauth.error_kind)
        assert.are.equal("not_started", o_unauth.termination_state)
        assert.are.equal(before_calls, #h.open_stream_calls)
    end)

    it("全部外部内核与授权沙盒调用的 template / channel / mount_subpaths 与 deploy.json 白名单 100% 对齐", function()
        local f = io.open("deploy/deploy.json", "rb")
        assert.is_truthy(f)
        local raw = f:read("*a")
        f:close()
        assert.is_string(raw)
        local deploy_doc = cjson.decode(raw)
        local templates = deploy_doc.sandboxes.templates

        local app = h.make_app("u-contract", {
            agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local binding = h.make_binding("u-contract")

        -- 检查 agy-rw / agy-ro / codex-rw / codex-ro
        for _, pair in ipairs({
            { kernel = h.AgyKernel:new({ app = app, binding = binding, model_id = "gemini-2.5-pro" }), mode = "workspace_write", tpl = "agy-rw" },
            { kernel = h.AgyKernel:new({ app = app, binding = binding, model_id = "gemini-2.5-pro" }), mode = "read_only",       tpl = "agy-ro" },
            { kernel = h.CodexKernel:new({ app = app, binding = binding, model_id = "gpt-5.4" }),      mode = "workspace_write", tpl = "codex-rw" },
            { kernel = h.CodexKernel:new({ app = app, binding = binding, model_id = "gpt-5.4" }),      mode = "read_only",       tpl = "codex-ro" },
        }) do
            local captured = nil
            h.set_open_stream(function(_cfg, opts)
                captured = opts
                return nil, { error_kind = "sandbox_capacity_full", capacity_full = true, message = "full" }
            end)
            h.skynet.fork(function()
                pair.kernel:run_turn({ text = "ping", mode = pair.mode }, h.Run:new(), {})
            end)
            h.pump()
            assert.is_table(captured)
            assert.are.equal(pair.tpl, captured.template)
            local tpl_def = assert(templates[captured.template], "未知模板: " .. tostring(captured.template))
            assert.is_table(tpl_def.channels[captured.channel],
                "模板 " .. captured.template .. " 未声明通道 " .. tostring(captured.channel))
            local expected_mounts = {}
            for _, vol in ipairs(tpl_def.containers[1].mountAppVolumes or {}) do
                expected_mounts[vol.name] = true
            end
            for name in pairs(expected_mounts) do
                assert.is_string(captured.mount_subpaths[name], "缺少必填挂载: " .. name)
            end
            for name in pairs(captured.mount_subpaths) do
                assert.is_true(expected_mounts[name] == true, "存在未声明挂载: " .. name)
            end
        end
    end)

    it("P0-3 派发前取消竞态：Agy/Codex 在初始化阶段被取消时绝不继续发 session/new、session/prompt、thread/start 或 turn/start", function()
        -- 1. Agy 在 ACP initialize 尚未响应前取消 -> 收到 initialize 响应后立即退出，绝不发 session/new 或 session/prompt
        local app_agy = h.make_app("u-cancel-race-agy", {
            agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local k_agy = h.AgyKernel:new({
            app = app_agy,
            binding = h.make_binding("u-cancel-race-agy"),
            model_id = "gemini-2.5-pro",
        })
        local agy_methods = {}
        local pending_init_emit = nil
        local init_req_id = nil
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(_handle, line, emit_out)
                    local msg = cjson.decode(line)
                    agy_methods[#agy_methods + 1] = msg.method
                    if msg.method == "initialize" then
                        init_req_id = msg.id
                        pending_init_emit = emit_out
                    end
                end,
            })
        end)
        local run_agy = h.Run:new()
        local out_agy
        h.skynet.fork(function()
            out_agy = k_agy:run_turn({ text = "别发出去", mode = "workspace_write" }, run_agy, {})
        end)
        h.pump()
        assert.is_truthy(pending_init_emit)
        -- 在 initialize 完成前取消
        run_agy:cancel()
        pending_init_emit(cjson.encode({ jsonrpc = "2.0", id = init_req_id, result = { protocolVersion = 1 } }) .. "\n")
        h.pump()
        assert.is_false(out_agy.ok)
        assert.are.equal("cancelled", out_agy.error_kind)
        assert.are.same({ "initialize" }, agy_methods)

        -- 2. Codex 在 account/read 尚未响应前取消 -> 绝不发 thread/start 或 turn/start
        local app_codex = h.make_app("u-cancel-race-codex", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local k_codex = h.CodexKernel:new({
            app = app_codex,
            binding = h.make_binding("u-cancel-race-codex"),
            model_id = "gpt-5.4",
        })
        local codex_methods = {}
        local pending_acct_emit = nil
        local acct_req_id = nil
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(_handle, line, emit_out)
                    local msg = cjson.decode(line)
                    codex_methods[#codex_methods + 1] = msg.method
                    if msg.method == "initialize" then
                        emit_out(cjson.encode({ jsonrpc = "2.0", id = msg.id, result = { userAgent = "codex/0.180.0" } }) ..
                            "\n")
                    elseif msg.method == "account/read" then
                        acct_req_id = msg.id
                        pending_acct_emit = emit_out
                    end
                end,
            })
        end)
        local run_codex = h.Run:new()
        local out_codex
        h.skynet.fork(function()
            out_codex = k_codex:run_turn({ text = "别发出去", mode = "workspace_write" }, run_codex, {})
        end)
        h.pump()
        assert.is_truthy(pending_acct_emit)
        run_codex:cancel()
        pending_acct_emit(cjson.encode({
            jsonrpc = "2.0",
            id = acct_req_id,
            result = { account = { type = "chatgpt" } },
        }) .. "\n")
        h.pump()
        assert.is_false(out_codex.ok)
        assert.are.equal("cancelled", out_codex.error_kind)
        for _, m in ipairs(codex_methods) do
            assert.is_not.equal("thread/start", m)
            assert.is_not.equal("turn/start", m)
        end
    end)

    it(
        "P0-2 & 协议契约：Codex 识别原始 JSON error:null 为成功并先等 initialize 响应再发 initialized；Agy 续聊忽略回放历史、严格校验 stopReason 与 mcpServers:[]",
        function()
            -- 1. Codex: 验证严格握手顺序（initialize 响应后才发 initialized 与 account/read）+ 原始 JSON 含 "error":null 成功响应
            local app_c = h.make_app("u-codex-null", {
                codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
            })
            local k_c = h.CodexKernel:new({
                app = app_c,
                binding = h.make_binding("u-codex-null"),
                model_id = "gpt-5.4",
            })
            local codex_seq = {}
            local init_replied = false
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        local msg = cjson.decode(line)
                        codex_seq[#codex_seq + 1] = msg.method
                        if msg.method == "initialize" then
                            init_replied = true
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":null,"result":{"userAgent":"codex/0.180.0"}}\n')
                        elseif msg.method == "initialized" then
                            assert.is_true(init_replied)
                        elseif msg.method == "account/read" then
                            assert.is_true(init_replied)
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":null,"result":{"account":{"type":"chatgpt"}}}\n')
                        elseif msg.method == "thread/start" then
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":null,"result":{"thread":{"id":"thr-null"}}}\n')
                        elseif msg.method == "turn/start" then
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":null,"result":{"turn":{"id":"turn-null"}}}\n')
                            emit_out(
                                '{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"turn-null","status":"completed","error":null,"items":[{"type":"agentMessage","phase":"final_answer","text":"OK-WITH-NULL-ERROR"}]}}}\n')
                        end
                    end,
                })
            end)
            local oc
            h.skynet.fork(function()
                oc = k_c:run_turn({ text = "hi", mode = "read_only" }, h.Run:new(), {})
            end)
            h.pump()
            assert.is_true(oc.ok)
            assert.are.equal("OK-WITH-NULL-ERROR", oc.text)
            assert.are.same({ "initialize", "initialized", "account/read", "thread/start", "turn/start" }, codex_seq)

            -- 2. Agy: session/load 含 "mcpServers":[] 且忽略加载阶段回放的 OLD 文本/旧工具/旧思考，只保留本轮 NEW
            local app_a = h.make_app("u-agy-proto", {
                agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
            })
            local k_a = h.AgyKernel:new({
                app = app_a,
                binding = h.make_binding("u-agy-proto"),
                model_id = "gemini-2.5-pro",
                external_session_id = "existing-acp-sess",
            })
            local raw_load_line = nil
            local raw_new_line = nil
            local seen_tools = {}
            local seen_reasoning = {}
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        local msg = cjson.decode(line)
                        if msg.method == "initialize" then
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":null,"result":{"protocolVersion":1}}\n')
                        elseif msg.method == "session/load" then
                            raw_load_line = line
                            -- 回放历史回复 OLD、旧思考、旧工具卡片（均应在 session/load 返回前被彻底忽略！）
                            emit_out(
                                '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"OLD"}}}}\n')
                            emit_out(
                                '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"OLD_THOUGHT"}}}}\n')
                            emit_out(
                                '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"old-tc","title":"old_tool","status":"completed"}}}\n')
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"result":{"sessionId":"existing-acp-sess"}}\n')
                        elseif msg.method == "session/set_config_option" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{}}\n')
                        elseif msg.method == "session/prompt" then
                            emit_out(
                                '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"NEW_THOUGHT"}}}}\n')
                            emit_out(
                                '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"NEW"}}}}\n')
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"stopReason":"end_turn"}}\n')
                        end
                    end,
                })
            end)
            local oa_resume
            h.skynet.fork(function()
                oa_resume = k_a:run_turn({ text = "继续", mode = "read_only" }, h.Run:new(), {
                    on_tool_start = function(id) seen_tools[#seen_tools + 1] = id end,
                    on_reasoning = function(_k, d)
                        if d ~= "" then seen_reasoning[#seen_reasoning + 1] = d end
                    end,
                })
            end)
            h.pump()
            assert.is_true(oa_resume.ok)
            assert.are.equal("NEW", oa_resume.text)
            assert.are.same({}, seen_tools)
            assert.are.same({ "NEW_THOUGHT" }, seen_reasoning)
            assert.is_truthy(raw_load_line:find('"mcpServers":[]', 1, true))

            -- 3. Agy: session/new 含 "mcpServers":[] 且 refusal / max_tokens / 缺失 stopReason 均严判失败
            for _, bad_case in ipairs({
                { label = "refusal", result_json = '{"stopReason":"refusal"}' },
                { label = "max_tok", result_json = '{"stopReason":"max_tokens"}' },
                { label = "missing", result_json = '{}' },
            }) do
                local k_bad = h.AgyKernel:new({
                    app = app_a,
                    binding = h.make_binding("u-agy-proto"),
                    model_id = "gemini-2.5-pro",
                })
                h.set_open_stream(function(_cfg, opts)
                    return h.make_stream_handle(opts, {
                        on_stdin_line = function(_handle, line, emit_out)
                            local msg = cjson.decode(line)
                            if msg.method == "initialize" then
                                emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"protocolVersion":1}}\n')
                            elseif msg.method == "session/new" then
                                raw_new_line = line
                                emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"sessionId":"new-s-1"}}\n')
                            elseif msg.method == "session/set_config_option" then
                                emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{}}\n')
                            elseif msg.method == "session/prompt" then
                                emit_out('{"jsonrpc":"2.0","id":' ..
                                    msg.id .. ',"result":' .. bad_case.result_json .. '}\n')
                            end
                        end,
                    })
                end)
                local ob
                h.skynet.fork(function()
                    ob = k_bad:run_turn({ text = "test " .. bad_case.label, mode = "read_only" }, h.Run:new(), {})
                end)
                h.pump()
                assert.is_false(ob.ok, "expected failure for " .. bad_case.label)
                assert.are.equal("cli_failed", ob.error_kind)
                assert.is_truthy(raw_new_line:find('"mcpServers":[]', 1, true))
            end
        end)

    it("二轮复审回归：Codex 保存外部会话 ID 期间取消不发 turn/start；Agy 等待模型配置确认；Codex 插话区分 accepted/rejected/unconfirmed；回调返回 nil 拦下派发",
        function()
            -- 1. P0-1：Codex 在 cb.on_external_session 让出期间被取消 -> 绝不发 turn/start
            local app_p0 = h.make_app("u-r2-p0", {
                codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
            })
            local k_p0 = h.CodexKernel:new({
                app = app_p0,
                binding = h.make_binding("u-r2-p0"),
                model_id = "gpt-5.4",
            })
            local sent_methods_p0 = {}
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        local msg = cjson.decode(line)
                        sent_methods_p0[#sent_methods_p0 + 1] = msg.method
                        if msg.method == "initialize" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"userAgent":"codex/0.180.0"}}\n')
                        elseif msg.method == "account/read" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"account":{"type":"chatgpt"}}}\n')
                        elseif msg.method == "thread/start" then
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"result":{"thread":{"id":"thr-cancel-cb"}}}\n')
                        end
                    end,
                })
            end)
            local run_p0 = h.Run:new()
            local out_p0
            local resume_save_cb = nil
            h.skynet.fork(function()
                out_p0 = k_p0:run_turn({ text = "别发 turn/start", mode = "workspace_write" }, run_p0, {
                    on_external_session = function()
                        local co = coroutine.running()
                        resume_save_cb = function() h.skynet.wakeup(co) end
                        h.skynet.wait(co)
                    end,
                })
            end)
            h.pump()
            assert.is_truthy(resume_save_cb)
            -- 模拟在保存外部会话 ID 期间用户点击取消
            run_p0:cancel()
            resume_save_cb()
            h.pump()
            assert.is_false(out_p0.ok)
            assert.are.equal("cancelled", out_p0.error_kind)
            assert.are.same({ "initialize", "initialized", "account/read", "thread/start" }, sent_methods_p0)

            -- 2. P1-3：Agy 模型切换失败或等待切换响应期间被取消 -> 均绝不发 session/prompt
            local app_m = h.make_app("u-r2-agy-model", {
                agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
            })
            local k_m1 = h.AgyKernel:new({
                app = app_m,
                binding = h.make_binding("u-r2-agy-model"),
                model_id = "bad-model-id",
            })
            local agy_methods_err = {}
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        local msg = cjson.decode(line)
                        agy_methods_err[#agy_methods_err + 1] = msg.method
                        if msg.method == "initialize" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"protocolVersion":1}}\n')
                        elseif msg.method == "session/new" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"sessionId":"agy-m1"}}\n')
                        elseif msg.method == "session/set_config_option" then
                            emit_out('{"jsonrpc":"2.0","id":' ..
                                msg.id .. ',"error":{"code":-32602,"message":"unknown model"}}\n')
                        end
                    end,
                })
            end)
            local om1
            h.skynet.fork(function()
                om1 = k_m1:run_turn({ text = "你好", mode = "read_only" }, h.Run:new(), {})
            end)
            h.pump()
            assert.is_false(om1.ok)
            assert.are.equal("cli_failed", om1.error_kind)
            assert.are.same({ "initialize", "session/new", "session/set_config_option" }, agy_methods_err)

            -- 2b. Agy 等待 set_config_option 响应期间取消 -> 收到响应后立刻退出，不发 session/prompt
            local k_m2 = h.AgyKernel:new({
                app = app_m,
                binding = h.make_binding("u-r2-agy-model"),
                model_id = "gemini-2.5-pro",
            })
            local agy_methods_cancel = {}
            local pending_model_emit, pending_model_id = nil, nil
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        local msg = cjson.decode(line)
                        agy_methods_cancel[#agy_methods_cancel + 1] = msg.method
                        if msg.method == "initialize" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"protocolVersion":1}}\n')
                        elseif msg.method == "session/new" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"sessionId":"agy-m2"}}\n')
                        elseif msg.method == "session/set_config_option" then
                            pending_model_emit = emit_out
                            pending_model_id = msg.id
                        end
                    end,
                })
            end)
            local run_m2 = h.Run:new()
            local om2
            h.skynet.fork(function()
                om2 = k_m2:run_turn({ text = "别发 prompt", mode = "read_only" }, run_m2, {})
            end)
            h.pump()
            assert.is_truthy(pending_model_emit)
            run_m2:cancel()
            pending_model_emit('{"jsonrpc":"2.0","id":' .. pending_model_id .. ',"result":{}}\n')
            h.pump()
            assert.is_false(om2.ok)
            assert.are.equal("cancelled", om2.error_kind)
            assert.are.same({ "initialize", "session/new", "session/set_config_option" }, agy_methods_cancel)

            -- 3. P1-4：Codex turn/steer 明确拒绝返 rejected；响应丢失且轮次结束返 unconfirmed
            local k_st = h.CodexKernel:new({
                app = app_p0,
                binding = h.make_binding("u-r2-p0"),
                model_id = "gpt-5.4",
            })
            local steer_call_count = 0
            local live_emit = nil
            h.set_open_stream(function(_cfg, opts)
                return h.make_stream_handle(opts, {
                    on_stdin_line = function(_handle, line, emit_out)
                        live_emit = emit_out
                        local msg = cjson.decode(line)
                        if msg.method == "initialize" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"userAgent":"codex/0.180.0"}}\n')
                        elseif msg.method == "account/read" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"account":{"type":"chatgpt"}}}\n')
                        elseif msg.method == "thread/start" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"thread":{"id":"thr-st"}}}\n')
                        elseif msg.method == "turn/start" then
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"turn":{"id":"turn-st"}}}\n')
                        elseif msg.method == "turn/steer" then
                            steer_call_count = steer_call_count + 1
                            if steer_call_count == 1 then
                                emit_out('{"jsonrpc":"2.0","id":' ..
                                    msg.id .. ',"error":{"code":-32000,"message":"turn no longer active"}}\n')
                            end
                        end
                    end,
                })
            end)
            local run_st = h.Run:new()
            local out_st
            h.skynet.fork(function()
                out_st = k_st:run_turn({ text = "干活", mode = "workspace_write" }, run_st, {})
            end)
            h.pump()

            local ok_r1, err_r1, state_r1
            h.skynet.fork(function()
                ok_r1, err_r1, state_r1 = k_st:steer(run_st, "插话被拒")
            end)
            h.pump()
            assert.is_false(ok_r1)
            assert.are.equal("rejected", state_r1)
            assert.matches("turn no longer active", err_r1)

            local ok_r2, _err_r2, state_r2
            h.skynet.fork(function()
                ok_r2, _err_r2, state_r2 = k_st:steer(run_st, "响应丢失插话")
            end)
            h.pump()
            assert.is_nil(state_r2) -- 正在等待 RPC 响应
            live_emit(
                '{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"turn-st","status":"completed","error":null,"items":[{"type":"agentMessage","phase":"final_answer","text":"done"}]}}}\n')
            h.pump()
            assert.is_true(out_st.ok)
            assert.is_false(ok_r2)
            assert.are.equal("unconfirmed", state_r2)

            -- 4. 契约收紧：外部内核上层 on_instance_meta 返回 nil, err -> 严格拦下派发并返 not_started
            local o_nil
            h.skynet.fork(function()
                o_nil = k_st:run_turn({ text = "nil meta", mode = "workspace_write" }, h.Run:new(), {
                    on_instance_meta = function() return nil, "db timeout" end,
                })
            end)
            h.pump()
            assert.is_false(o_nil.ok)
            assert.is_false(o_nil.dispatched_to_remote)
            assert.are.equal("not_started", o_nil.termination_state)
            assert.are.equal("meta_persist_failed", o_nil.error_kind)
        end)

    it("Agy ACP 依次应用 model 与 thought_level（无 thought_level 时跳过），Codex 正确下发 serviceTier 与 serviceTierForTurn", function()
        -- 1. Agy ACP：Gemini Neon + xhigh 先 set model、再 set thought_level、再发 prompt；Orchestrator 跳过 thought_level
        local app_a = h.make_app("u-agy-thought-level", {
            agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local sent_agy = {}
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    local msg = cjson.decode(line)
                    sent_agy[#sent_agy + 1] = msg
                    if msg.method == "initialize" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"protocolVersion":1}}\n')
                    elseif msg.method == "session/new" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"sessionId":"s-agy-tl"}}\n')
                    elseif msg.method == "session/set_config_option" and msg.params.configId == "model" then
                        if msg.params.value == "gemini-4-neon" then
                            emit_out(cjson.encode({
                                jsonrpc = "2.0",
                                id = msg.id,
                                result = {
                                    configOptions = {
                                        {
                                            id = "thought_level",
                                            options = {
                                                { value = "low" }, { value = "medium" },
                                                { value = "high" }, { value = "xhigh" },
                                            },
                                        },
                                    },
                                },
                            }) .. "\n")
                        else
                            -- Orchestrator 无 thought_level
                            emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"configOptions":[]}}\n')
                        end
                    elseif msg.method == "session/set_config_option" and msg.params.configId == "thought_level" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"configOptions":[]}}\n')
                    elseif msg.method == "session/prompt" then
                        emit_out(
                            '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"ok"}}}}\n')
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"stopReason":"end_turn"}}\n')
                        handle:finish(0, true)
                    end
                end,
            })
        end)

        local k_neon = h.AgyKernel:new({
            app = app_a,
            binding = h.make_binding("u-agy-thought-level"),
            model_id = "gemini-4-neon",
            reasoning_effort = "xhigh",
        })
        -- 校验真实 CLI 参数契约：agy acp 不传 --settings（仅 headless -p 支持）；codex --log-dir 在 app-server 之后
        local agy_acp_spec = k_neon:build_launch_spec({ text = "hi" }, "read_only")
        for _, arg in ipairs(agy_acp_spec.argv) do
            assert.are_not.equal("--settings", arg)
        end
        local agy_headless_spec = k_neon:build_launch_spec({ text = "hi", output_schema = { type = "object" } },
            "read_only")
        local saw_settings = false
        for _, arg in ipairs(agy_headless_spec.argv) do
            if arg == "--settings" then saw_settings = true end
        end
        assert.is_true(saw_settings)

        local out_neon
        h.skynet.fork(function()
            out_neon = k_neon:run_turn({ text = "hi", mode = "read_only" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(out_neon.ok)
        local methods_neon = {}
        for _, m in ipairs(sent_agy) do
            if m.method == "session/set_config_option" then
                methods_neon[#methods_neon + 1] = m.params.configId .. "=" .. m.params.value
            elseif m.method == "session/prompt" then
                methods_neon[#methods_neon + 1] = "prompt"
            end
        end
        assert.are.same({ "model=gemini-4-neon", "thought_level=xhigh", "prompt" }, methods_neon)

        -- Orchestrator 模型：不发送 thought_level，直接进入 prompt
        sent_agy = {}
        local k_orch = h.AgyKernel:new({
            app = app_a,
            binding = h.make_binding("u-agy-thought-level"),
            model_id = "gemini-pro-orchestrator-neon",
            reasoning_effort = "high",
        })
        local out_orch
        h.skynet.fork(function()
            out_orch = k_orch:run_turn({ text = "hi", mode = "read_only" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(out_orch.ok)
        local methods_orch = {}
        for _, m in ipairs(sent_agy) do
            if m.method == "session/set_config_option" then
                methods_orch[#methods_orch + 1] = m.params.configId .. "=" .. m.params.value
            elseif m.method == "session/prompt" then
                methods_orch[#methods_orch + 1] = "prompt"
            end
        end
        assert.are.same({ "model=gemini-pro-orchestrator-neon", "prompt" }, methods_orch)

        -- 2. Codex：fast_mode=true 下发 serviceTier="priority" 与 serviceTierForTurn="priority" + effort="ultra"；关闭后下发 "default"
        local app_c = h.make_app("u-codex-fast-mode", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local thread_params, turn_params = nil, nil
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"userAgent":"codex/0.180.0"}}\n')
                    elseif msg.method == "account/read" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"account":{"type":"chatgpt"}}}\n')
                    elseif msg.method == "thread/start" then
                        thread_params = msg.params
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"thread":{"id":"thr-fm"}}}\n')
                    elseif msg.method == "thread/resume" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"thread":{"id":"thr-fm"}}}\n')
                    elseif msg.method == "turn/start" then
                        turn_params = msg.params
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"turn":{"id":"turn-fm"}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"turn-fm","status":"completed","error":null,"items":[{"type":"agentMessage","phase":"final_answer","text":"fast ok"}]}}}\n')
                        handle:finish(0, true)
                    end
                end,
            })
        end)
        local k_fast = h.CodexKernel:new({
            app = app_c,
            binding = h.make_binding("u-codex-fast-mode"),
            model_id = "gpt-6.3-astra",
            reasoning_effort = "ultra",
            fast_mode = true,
        })
        local codex_spec = k_fast:build_launch_spec({ text = "快跑" }, "read_only")
        local app_server_idx, log_dir_idx = nil, nil
        for idx, arg in ipairs(codex_spec.argv) do
            if arg == "app-server" then app_server_idx = idx end
            if arg == "--log-dir" then log_dir_idx = idx end
        end
        assert.is_not_nil(app_server_idx)
        assert.is_not_nil(log_dir_idx)
        assert.is_true(log_dir_idx > app_server_idx)

        local o_fast
        h.skynet.fork(function()
            o_fast = k_fast:run_turn({ text = "快跑", mode = "read_only" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(o_fast.ok)
        assert.are.equal("priority", thread_params.serviceTier)
        assert.are.equal("priority", turn_params.serviceTierForTurn)
        assert.are.equal("ultra", turn_params.effort)

        -- 同会话关闭快速模式后，下轮显式传 serviceTierForTurn="default" 还原标准速度
        k_fast:set_model("gpt-6.3-astra", "persistent", false)
        local o_std
        h.skynet.fork(function()
            o_std = k_fast:run_turn({ text = "标准跑", mode = "read_only" }, h.Run:new(), {})
        end)
        h.pump()
        assert.is_true(o_std.ok)
        assert.are.equal("default", turn_params.serviceTierForTurn)
        assert.are.equal("persistent", turn_params.effort)
        assert.are.equal("auto", turn_params.summary)
    end)

    it("Codex 思考摘要分段与空思考零误建块、commandExecution 映射为 cmd，Agy 思考与正文按工具穿插分段", function()
        -- 1. Codex：summaryPartAdded 分段、completed 折叠、空 reasoning 不建空块、commandExecution 使用 cmd 字段
        local app_c = h.make_app("u-codex-reasoning-cards", {
            codex = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local codex_reasonings = {}
        local codex_tools = {}
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"userAgent":"codex/0.180.0"}}\n')
                    elseif msg.method == "account/read" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"account":{"type":"chatgpt"}}}\n')
                    elseif msg.method == "thread/start" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"thread":{"id":"thr-rs"}}}\n')
                    elseif msg.method == "turn/start" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"turn":{"id":"turn-rs"}}}\n')
                        -- 多段思考摘要
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/reasoning/summaryPartAdded","params":{"itemId":"rs-1","summaryIndex":0}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/reasoning/summaryTextDelta","params":{"itemId":"rs-1","summaryIndex":0,"delta":"第一段摘要"}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/reasoning/summaryPartAdded","params":{"itemId":"rs-1","summaryIndex":1}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/reasoning/summaryTextDelta","params":{"itemId":"rs-1","summaryIndex":1,"delta":"第二段摘要"}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/completed","params":{"item":{"id":"rs-1","type":"reasoning","summary":["第一段摘要","第二段摘要"]}}}\n')
                        -- 空思考项（无摘要的 GPT 响应不应生成空思考块）
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/completed","params":{"item":{"id":"rs-empty","type":"reasoning","summary":[],"content":[]}}}\n')
                        -- commandExecution 工具（验证映射为 cmd）
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/started","params":{"item":{"id":"cmd-1","type":"commandExecution","command":"echo hi","cwd":"/workspace"}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"item/completed","params":{"item":{"id":"cmd-1","type":"commandExecution","command":"echo hi","cwd":"/workspace","status":"completed","exitCode":0,"aggregatedOutput":"hi\\n"}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"turn-rs","status":"completed","error":null,"items":[{"type":"agentMessage","phase":"final_answer","text":"ok"}]}}}\n')
                        handle:finish(0, true)
                    end
                end,
            })
        end)
        local kc = h.CodexKernel:new({
            app = app_c,
            binding = h.make_binding("u-codex-reasoning-cards"),
            model_id = "gpt-6.3-astra",
            reasoning_effort = "medium",
        })
        local oc
        h.skynet.fork(function()
            oc = kc:run_turn({ text = "测思考与命令", mode = "read_only" }, h.Run:new(), {
                on_reasoning = function(id, delta, status)
                    codex_reasonings[#codex_reasonings + 1] = { id = id, delta = delta, status = status }
                end,
                on_tool_start = function(id, rec)
                    codex_tools[id] = rec
                end,
            })
        end)
        h.pump()
        assert.is_true(oc.ok)
        local combined = ""
        local saw_rs1_completed = false
        for _, ev in ipairs(codex_reasonings) do
            assert.are_not.equal("rs-empty", ev.id, "空 reasoning 项不应创建空思考块")
            combined = combined .. ev.delta
            if ev.id == "rs-1" and ev.status == "completed" then saw_rs1_completed = true end
        end
        assert.are.equal("第一段摘要\n\n第二段摘要", combined)
        assert.is_true(saw_rs1_completed)
        local cmd_args = cjson.decode(codex_tools["cmd-1"].arguments)
        assert.are.equal("echo hi", cmd_args.cmd)

        -- 2. Agy ACP：thought -> tool -> thought -> reply 穿插时生成独立顺序 key，切出思考时及时收口
        local app_a = h.make_app("u-agy-seg", {
            agy = { authorized = true, auth_mode = "oauth", status = "authorized" },
        })
        local agy_events = {}
        h.set_open_stream(function(_cfg, opts)
            return h.make_stream_handle(opts, {
                on_stdin_line = function(handle, line, emit_out)
                    local msg = cjson.decode(line)
                    if msg.method == "initialize" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"protocolVersion":1}}\n')
                    elseif msg.method == "session/new" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"sessionId":"s-agy-seg"}}\n')
                    elseif msg.method == "session/set_config_option" then
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"configOptions":[]}}\n')
                    elseif msg.method == "session/prompt" then
                        emit_out(
                            '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"思考1"}}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"read a.txt","status":"completed"}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"思考2"}}}}\n')
                        emit_out(
                            '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"最终回复"}}}}\n')
                        emit_out('{"jsonrpc":"2.0","id":' .. msg.id .. ',"result":{"stopReason":"end_turn"}}\n')
                        handle:finish(0, true)
                    end
                end,
            })
        end)
        local ka = h.AgyKernel:new({
            app = app_a,
            binding = h.make_binding("u-agy-seg"),
            model_id = "gemini-4-neon",
        })
        local oa
        h.skynet.fork(function()
            oa = ka:run_turn({ text = "分段", mode = "read_only" }, h.Run:new(), {
                on_reasoning = function(id, delta, status)
                    agy_events[#agy_events + 1] = "R:" .. id .. ":" .. status .. ":" .. delta
                end,
                on_tool_start = function(id)
                    agy_events[#agy_events + 1] = "T:" .. id
                end,
                on_text = function(id, delta)
                    agy_events[#agy_events + 1] = "M:" .. id .. ":" .. delta
                end,
            })
        end)
        h.pump()
        assert.is_true(oa.ok)
        assert.are.same({
            "R:agy-thought-1:streaming:思考1",
            "R:agy-thought-1:completed:",
            "T:t1",
            "R:agy-thought-2:streaming:思考2",
            "R:agy-thought-2:completed:",
            "M:agy-reply-3:最终回复",
        }, agy_events)
    end)
end)
