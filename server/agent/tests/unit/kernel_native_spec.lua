local Scope = require("testkit.modules")
local KernelRegistry = require("agent.kernel.registry")

describe("Task 1.2 统一 Kernel 契约、NativeKernel 与 Run 四态优雅取消", function()
    it("KernelRegistry 校验白名单、能力声明与默认归一化", function()
        assert.are.equal("native", KernelRegistry.normalize(nil))
        assert.are.equal("native", KernelRegistry.normalize(""))
        assert.are.equal("agy", KernelRegistry.normalize("agy"))
        assert.are.equal("codex", KernelRegistry.normalize("codex"))
        assert.error_matches(function() KernelRegistry.normalize("unknown") end, "不支持")

        local cap_native = KernelRegistry.capabilities("native")
        assert.is_true(cap_native.supports_steer)
        assert.is_true(cap_native.supports_ask_user)
        assert.is_true(cap_native.supports_structured_output)

        local cap_agy = KernelRegistry.capabilities("agy")
        assert.is_false(cap_agy.supports_steer)
        assert.is_false(cap_agy.supports_fork)
        assert.is_true(cap_agy.supports_structured_output)

        local cap_codex = KernelRegistry.capabilities("codex")
        assert.is_true(cap_codex.supports_steer)
        assert.is_false(cap_codex.supports_fork)
        assert.is_true(cap_codex.supports_structured_output)
    end)

    it("Run:cancel 优先触发 kernel_canceller 不提前断 socket，并支持四态 mark_terminated 与 await_terminated 屏障", function()
        local woken = {}
        local scope = Scope.new({
            skynet = {
                wait = function() coroutine.yield() end,
                wakeup = function(co) woken[#woken + 1] = co end,
                timeout = function() end,
            },
            ["agent.run"] = false,
        })
        local ok_test, err_test = pcall(function()
            local Run = require("agent.run")
            local run = Run:new()
            local socket_terminated = false
            local canceller_called = false
            run.executions["p1"] = {
                terminate = function() socket_terminated = true end,
            }
            run:set_kernel_canceller(function(target)
                assert.are.equal(run, target)
                canceller_called = true
            end)

            run:cancel()
            assert.is_true(run.cancelled)
            assert.is_true(canceller_called)
            assert.is_false(socket_terminated)

            -- await_terminated 挂起并在 mark_terminated 后立即唤醒返回精确状态
            local awaited_state = nil
            local co = coroutine.create(function()
                awaited_state = run:await_terminated(5000)
            end)
            assert(coroutine.resume(co))
            assert.is_nil(awaited_state)
            run:mark_terminated("confirmed_destroyed")
            assert.are.equal(1, #woken)
            assert(coroutine.resume(woken[1]))
            assert.are.equal("confirmed_destroyed", awaited_state)
            assert.are.equal("confirmed_destroyed", run:await_terminated(0))

            -- 非法状态必须拒绝
            assert.error_matches(function()
                run:mark_terminated("bogus")
            end, "无效的终止状态")
        end)
        scope:restore()
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("openai_responses 注入 text.format json_schema 结构化约束", function()
        local captured_options = nil
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["skynet.socket"] = {},
            log = { info = function() end, failure = function() end },
            ["agent.llm.adapters.openai_responses"] = false,
            ["agent.llm.openai.client"] = false,
        })
        local ok_test, err_test = pcall(function()
            local Adapter = require("agent.llm.adapters.openai_responses")
            local schema = {
                type = "object",
                properties = { verdict = { type = "string" } },
                required = { "verdict" },
                additionalProperties = false,
            }
            local fake_client = {
                create_response = function(_, _msgs, options, on_event)
                    captured_options = options
                    on_event({
                        type = "response.output_text.delta",
                        output_index = 0,
                        content_index = 0,
                        delta = '{"verdict":"approved"}',
                    })
                    on_event({
                        type = "response.completed",
                        response = {
                            output = {
                                {
                                    type = "message",
                                    role = "assistant",
                                    content = { { type = "output_text", text = '{"verdict":"approved"}' } },
                                },
                            },
                        },
                    })
                    return 200, ""
                end,
            }
            local reply, err = Adapter.stream(
                fake_client,
                { { role = "user", content = "review" } },
                function() end,
                { cancelled = false },
                { output_schema = schema }
            )
            assert.is_nil(err)
            assert.are.equal('{"verdict":"approved"}', reply)
            assert.is_nil(captured_options.output_schema)
            assert.same({
                format = {
                    type = "json_schema",
                    name = "structured_output",
                    strict = true,
                    schema = schema,
                },
            }, captured_options.text)
        end)
        scope:restore()
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("NativeKernel 支持 workflow 队列透传、只读与白名单工具限制、output_schema 解析及独占沙盒退出确认销毁", function()
        local release_calls = {}
        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function(fn) fn() end,
                wait = function() end,
                wakeup = function() end,
                timeout = function() end,
            },
            log = { info = function() end, failure = function() end },
            ["agent.tools.runtime"] = {
                release_and_confirm = function(params)
                    release_calls[#release_calls + 1] = params
                    return "confirmed_destroyed", nil
                end,
            },
            ["skynet.socket"] = {},
            ["agent.tools"] = false,
            ["agent.kernel.native"] = false,
        })
        local ok_test, err_test = pcall(function()
            local Tools = require("agent.tools")
            local NativeKernel = require("agent.kernel.native")
            local Run = require("agent.run")
            local registry = Tools.discover()

            local captured_turn_opts = nil
            local fake_agent = {
                llm = { purpose = "main", config = { model = "m1", context_window = 128000 } },
                options = {
                    tool_registry = registry,
                    tools = { sandbox_template = "workspace" },
                },
                chat = function(_, _text, on_text, _run, _on_r, _att, turn_opts)
                    captured_turn_opts = turn_opts
                    if turn_opts and turn_opts.on_instance_meta then
                        turn_opts.on_instance_meta({
                            lease_hash = "lh-wf",
                            pod_name = "sb-agent-wf-1",
                            pod_uid = "uid-wf-1",
                        })
                    end
                    on_text('{"verdict":"approved"}', "0:0:text")
                    return '{"verdict":"approved"}', nil
                end,
                set_llm = function() end,
                close = function() end,
            }

            local kernel = NativeKernel:new({ agent = fake_agent, tool_registry = registry })
            local run = Run:new()
            local structured_cb = nil
            local outcome = kernel:run_turn({
                text = "review plan",
                mode = "read_only",
                disable_ask_user = true,
                strict_tool_whitelist = { "read_file", "ask_user", "apply_patch" },
                is_orchestrated = true,
                exclusive_lease_key = "workflow:p1:t1",
                require_destroy_on_exit = true,
                output_schema = { type = "object" },
            }, run, {
                on_structured_result = function(d) structured_cb = d end,
            })

            assert.is_true(outcome.ok)
            assert.are.equal("workflow", captured_turn_opts.llm_purpose)
            -- read_only + disable_ask_user + strict_tool_whitelist -> 仅保留 read_file（剔除 ask_user 与 apply_patch）
            assert.are.equal(1, #captured_turn_opts.tool_registry.specs)
            assert.are.equal("read_file", captured_turn_opts.tool_registry.specs[1].name)
            assert.same({ verdict = "approved" }, outcome.structured_result)
            assert.same({ verdict = "approved" }, structured_cb)
            -- 独占可写沙盒正常退出亦完成 release_and_confirm
            assert.are.equal(1, #release_calls)
            assert.are.equal("workflow:p1:t1", release_calls[1].lease_key)
            assert.are.equal("sb-agent-wf-1", release_calls[1].pod_name)
            assert.are.equal("uid-wf-1", release_calls[1].pod_uid)
            assert.are.equal("confirmed_destroyed", outcome.termination_state)
            assert.are.equal("confirmed_destroyed", run.termination_state)

            -- 在线聊天（非编排）保持 llm_purpose = "main" 且不触发额外销毁
            local run2 = Run:new()
            local outcome2 = kernel:run_turn({ text = "hello" }, run2, {})
            assert.is_true(outcome2.ok)
            assert.are.equal("main", captured_turn_opts.llm_purpose)
            assert.are.equal(1, #release_calls)
            assert.are.equal("confirmed_exited", outcome2.termination_state)
        end)
        scope:restore()
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("P0-1 真实 Runtime:start() + Agent 联动：持久化失败零发载荷返 not_started；缺失退出证据绝不默认 confirmed_exited", function()
        local cjson = require("cjson")
        local KIND_EXIT, KIND_STDIN, KIND_META = 3, 4, 5
        local function pack_frame(kind, body)
            body = body or ""
            return string.pack(">BI4", kind, #body) .. body
        end

        local ready_queue = {}
        local sockets = {}
        local next_sid = 500
        local on_write = nil
        local release_confirm_handler = nil
        local release_confirm_calls = {}

        local function enqueue(co) ready_queue[#ready_queue + 1] = co end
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

        local socket_mock = {
            open = function()
                next_sid = next_sid + 1
                sockets[next_sid] = { sid = next_sid, buffer = "", writes = {}, closed = false }
                return next_sid
            end,
            write = function(sid, data)
                local s = sockets[sid]
                if not s or s.closed then return false end
                s.writes[#s.writes + 1] = data
                if on_write then on_write(s, data) end
                return true
            end,
            read = function(sid, n)
                local s = sockets[sid]
                if not s then return nil end
                while #s.buffer < n do
                    if s.closed then return nil end
                    s.reader_co = coroutine.running()
                    coroutine.yield()
                end
                local out = s.buffer:sub(1, n)
                s.buffer = s.buffer:sub(n + 1)
                return out
            end,
            shutdown = function(sid)
                local s = sockets[sid]
                if not s then return end
                s.closed = true
                if s.reader_co then
                    local co = s.reader_co
                    s.reader_co = nil
                    enqueue(co)
                end
            end,
            close = function(sid)
                local s = sockets[sid]
                if not s then return end
                s.closed = true
                if s.reader_co then
                    local co = s.reader_co
                    s.reader_co = nil
                    enqueue(co)
                end
            end,
        }
        local function push(sid, bytes)
            local s = sockets[sid]
            s.buffer = s.buffer .. bytes
            if s.reader_co then
                local co = s.reader_co
                s.reader_co = nil
                enqueue(co)
            end
        end

        local skynet_mock = {
            now = function() return 100 end,
            getenv = function() return nil end,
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
            timeout = function() end,
        }

        local failure_logs = {}
        local scope = Scope.new({
            skynet = skynet_mock,
            ["skynet.socket"] = socket_mock,
            ["helper.dns"] = { resolve = function() return "127.0.0.1" end },
            ["etc.cfg"] = {
                agent = {
                    tools = { timeout_ms = 5000, max_processes = 4 },
                    tasks = {
                        max_active_tasks = 4,
                        max_background_commands = 4,
                    },
                },
            },
            log = {
                info = function() end,
                failure = function(tag, action, err)
                    failure_logs[#failure_logs + 1] = tostring(tag) .. ":" .. tostring(action) .. ":" .. tostring(err)
                end,
            },
            ["agent.tools.runtime"] = false,
            ["agent.tools"] = false,
            ["agent.agent"] = false,
            ["agent.scheduler"] = false,
            ["agent.monitor"] = false,
            ["agent.kernel.native"] = false,
            ["agent.run"] = false,
        })

        local ok_test, err_test = pcall(function()
            local Agent = require("agent.agent")
            local Tools = require("agent.tools")
            local Runtime = require("agent.tools.runtime")
            local NativeKernel = require("agent.kernel.native")
            local Run = require("agent.run")

            local orig_release_confirm = Runtime.release_and_confirm
            Runtime.release_and_confirm = function(params, cfg)
                release_confirm_calls[#release_confirm_calls + 1] = params
                if release_confirm_handler then return release_confirm_handler(params, cfg) end
                return orig_release_confirm(params, cfg)
            end

            -- 构造极简自定义工具（直接触发真实 Runtime:start()）
            local fake_tool = {
                spec = {
                    type = "function",
                    name = "run_probe",
                    description = "probe",
                    parameters = {
                        type = "object",
                        properties = {},
                        required = {},
                        additionalProperties = false,
                    },
                },
                supports_parallel = false,
                prepare = function(action)
                    action.needs_permission = false
                    action.cwd = "/workspace"
                end,
                execute = function(_action, runtime, run, record)
                    local proc = runtime:start({ kind = "shell", cmd = "echo probe" }, 5000, run, record)
                    runtime:wait_process(proc)
                    return { ok = (proc.exit_code == 0), exit_code = proc.exit_code }
                end,
            }
            local registry = { specs = { fake_tool.spec }, by_name = { run_probe = fake_tool } }

            local llm_cfg = {
                model = "m1",
                context_window = 128000,
                api_mode = "responses",
                base_url = "http://mock",
                api_key = "test",
            }
            local step_idx = 0
            local fake_llm = {
                purpose = "main",
                config = llm_cfg,
                stream = function()
                    step_idx = step_idx + 1
                    if step_idx == 1 then
                        return "", nil, {
                            output = {},
                            calls = { { call_id = "c1", name = "run_probe", arguments = "{}" } },
                        }
                    end
                    return "done", nil, {
                        output = { { role = "assistant", content = "done" } },
                        calls = {},
                    }
                end,
            }
            local prompts = require("agent.prompts")
            local templates = prompts.load_templates()

            local function make_agent_and_kernel()
                step_idx = 0
                local ag = Agent:new(llm_cfg, templates, {
                    workspace = "/workspace",
                    session_id = "s-p0-1",
                    tool_registry = registry,
                    project = { directory = "u1/projects-by-id/p1", project_id = "p1", project_name = "demo" },
                    tools = {
                        sandbox_addr = "127.0.0.1:18091",
                        sandbox_token = "tok",
                        sandbox_template = "workspace",
                        app_id = "agent",
                        max_processes = 4,
                        timeout_ms = 5000,
                    },
                    permission = { timeout_ticks = 100 },
                })
                ag.llm = fake_llm
                return ag, NativeKernel:new({ agent = ag, tool_registry = registry })
            end

            local function make_run()
                local r = Run:new()
                r.assistant = { tool_calls = {} }
                return r
            end

            -- 场景 1：cb.on_instance_meta 拒绝 -> 真实 Runtime:start() 绝不发 KIND_STDIN，立即返 not_started
            local writes_case1 = nil
            on_write = function(s)
                writes_case1 = s.writes
                if #s.writes == 1 then
                    push(s.sid, pack_frame(KIND_META, cjson.encode({
                        lease_hash = "lh-p01",
                        pod_name = "sb-p01-a",
                        pod_uid = "uid-p01-a",
                    })))
                end
            end
            local _, k1 = make_agent_and_kernel()
            local o1
            skynet_mock.fork(function()
                o1 = k1:run_turn({
                    text = "implement",
                    mode = "workspace_write",
                    is_orchestrated = true,
                    exclusive_lease_key = "workflow:p1:t1",
                    require_destroy_on_exit = true,
                }, make_run(), {
                    on_instance_meta = function() return false, "persist rejected" end,
                })
            end)
            pump()
            assert.is_false(o1.ok)
            assert.are.equal("meta_persist_failed", o1.error_kind, tostring(o1.error))
            assert.is_false(o1.dispatched_to_remote)
            assert.are.equal("not_started", o1.termination_state)
            assert.are.equal("meta_persist_failed", o1.error_kind)
            assert.are.equal(1, #writes_case1)
            assert.are.equal(0, #release_confirm_calls)

            -- 场景 1b：cb.on_instance_meta 返回 nil, err（未显式返回 true）-> 同样严拦，零发 KIND_STDIN
            local writes_case1b = nil
            on_write = function(s)
                writes_case1b = s.writes
                if #s.writes == 1 then
                    push(s.sid, pack_frame(KIND_META, cjson.encode({
                        lease_hash = "lh-p01",
                        pod_name = "sb-p01-nil",
                        pod_uid = "uid-p01-nil",
                    })))
                end
            end
            local _, k1b = make_agent_and_kernel()
            local o1b
            skynet_mock.fork(function()
                o1b = k1b:run_turn({
                    text = "implement",
                    mode = "workspace_write",
                    is_orchestrated = true,
                    exclusive_lease_key = "workflow:p1:t1",
                    require_destroy_on_exit = true,
                }, make_run(), {
                    on_instance_meta = function() return nil, "db timeout" end,
                })
            end)
            pump()
            assert.is_false(o1b.ok)
            assert.is_false(o1b.dispatched_to_remote)
            assert.are.equal("not_started", o1b.termination_state)
            assert.are.equal("meta_persist_failed", o1b.error_kind)
            assert.are.equal(1, #writes_case1b)
            assert.are.equal(0, #release_confirm_calls)

            -- 场景 2：持久化成功后按两步发 KIND_STDIN，但 release_and_confirm 返回 unconfirmed -> 绝不默认 confirmed_exited
            local writes_case2 = nil
            on_write = function(s, data)
                writes_case2 = s.writes
                if #s.writes == 1 then
                    push(s.sid, pack_frame(KIND_META, cjson.encode({
                        lease_hash = "lh-p01",
                        pod_name = "sb-p01-b",
                        pod_uid = "uid-p01-b",
                    })))
                elseif #s.writes == 2 then
                    assert.are.equal(KIND_STDIN, string.unpack(">B", data, 1))
                    push(s.sid, pack_frame(KIND_EXIT, string.char(0)))
                end
            end
            release_confirm_handler = function() return "unconfirmed", "pod still terminating" end
            local _, k2 = make_agent_and_kernel()
            local o2
            skynet_mock.fork(function()
                o2 = k2:run_turn({
                    text = "implement",
                    mode = "workspace_write",
                    is_orchestrated = true,
                    exclusive_lease_key = "workflow:p1:t1",
                    require_destroy_on_exit = true,
                }, make_run(), {
                    on_instance_meta = function() return true end,
                })
            end)
            pump()
            assert.is_false(o2.ok)
            assert.are.equal("unconfirmed", o2.termination_state)
            assert.are.equal("remote_stop_unconfirmed", o2.error_kind)
            assert.are.equal(2, #writes_case2)
            assert.are.equal(1, #release_confirm_calls)

            -- 场景 3：普通任务（非 require_destroy_on_exit）沙盒连接 EOF 无 KIND_EXIT -> 缺少退出证据，绝不默认 confirmed_exited
            on_write = function(s)
                if #s.writes == 1 then
                    -- 普通 1-RTT 模式下直接模拟连接异常断连（无 KIND_EXIT）
                    socket_mock.close(s.sid)
                end
            end
            local _, k3 = make_agent_and_kernel()
            local o3
            skynet_mock.fork(function()
                o3 = k3:run_turn({ text = "chat probe" }, make_run(), {})
            end)
            pump()
            assert.is_false(o3.ok)
            assert.are.equal("unconfirmed", o3.termination_state)
            assert.are.equal("remote_stop_unconfirmed", o3.error_kind)

            -- 场景 4：require_destroy_on_exit=true 却缺少 exclusive_lease_key -> 直接 fail-closed 返 not_started
            local _, k4 = make_agent_and_kernel()
            local o4 = k4:run_turn({ text = "bad req", require_destroy_on_exit = true }, make_run(), {})
            assert.is_false(o4.ok)
            assert.is_false(o4.dispatched_to_remote)
            assert.are.equal("not_started", o4.termination_state)
        end)
        scope:restore()
        assert.is_true(ok_test, tostring(err_test))
    end)
end)
