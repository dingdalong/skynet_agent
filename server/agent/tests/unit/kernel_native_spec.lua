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
        assert.is_true(cap_agy.supports_fork)
        assert.is_true(cap_agy.supports_structured_output)

        local cap_codex = KernelRegistry.capabilities("codex")
        assert.is_true(cap_codex.supports_steer)
        assert.is_true(cap_codex.supports_fork)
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
end)
