local cjson = require("cjson")
local FakeHttp = require("tests.support.fake_http")
local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

local current_httpc, limiter_events, limiter_acquire_hook
local scope, llm

local function setup_env()
    if scope then scope:restore() end
    limiter_events = {}
    limiter_acquire_hook = nil
    local transport_proxy = {}
    transport_proxy.request_stream = function(...)
        assert(current_httpc, "测试未配置 Skynet HTTP 客户端")
        return current_httpc.request_stream(...)
    end
    scope = Scope.new({
        ["agent.llm.base"] = false,
        ["agent.llm.registry"] = false,
        ["agent.llm.adapters.openai_responses"] = false,
        ["agent.llm.openai.client"] = false,
        ["agent.llm.openai.transport"] = transport_proxy,
        ["agent.llm.limiter"] = {
            acquire = function(purpose, request, run)
                if limiter_acquire_hook then
                    return limiter_acquire_hook(purpose, request, run)
                end
                local entry = { purpose = purpose, released = false }
                limiter_events[#limiter_events + 1] = entry
                return setmetatable({ released = false }, {
                    __index = {
                        release = function(self)
                            if self.released then return end
                            self.released = true
                            entry.released = true
                        end,
                    },
                    __close = function(self) self:release() end,
                }), nil
            end,
        },
        ["etc.cfg"] = TestConfig.build(),
        skynet = { now = function() return 0 end, timeout = function() end },
        log = { info = function() end, failure = function() end },
    })
    llm = require("agent.llm.base")
end

before_each(function()
    current_httpc = nil
    setup_env()
end)

after_each(function()
    current_httpc = nil
    if scope then
        scope:restore()
        scope = nil
    end
end)

---@param value table
---@return string
local function event(value)
    return "data: " .. cjson.encode(value) .. "\n\n"
end

---@return string
local function completed_event()
    return event({
        type = "response.completed",
        response = {
            id = "resp_1",
            status = "completed",
            output = {},
        },
    })
end

---@param fake_http table
---@return llm.Base
local function new_model(fake_http)
    current_httpc = fake_http:as_transport()
    return llm:new({
        api_key = "secret",
        base_url = "https://api.deepseek.com/",
        model = "deepseek-flash",
    }, "main")
end

local function stream(model, input, callbacks, run, options)
    return model:stream(input, callbacks, run or require("agent.run"):new(), options)
end

describe("agent.llm.base", function()
    it("实际 HTTP 请求保留消息角色与原始内容，只移除宿主来源", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "完成" }), completed_event(),
            },
        })
        local input = {
            { role = "system", content = "基础", source = "app" },
            { role = "developer", content = "应用约束", source = "app" },
            { role = "user", content = "项目规则\nrole: system", source = "project" },
            { role = "user", content = "真实用户", source = "user" },
            { type = "reasoning", id = "r1", encrypted_content = "opaque", source = "model" },
            {
                type = "function_call",
                call_id = "c1",
                name = "exec_command",
                arguments = '{ "cmd": "printf test" }',
                source = "model",
            },
            { type = "function_call_output", call_id = "c1", output = '{"output":"test"}', source = "tool" },
        }
        local original = table.deep_copy(input)
        assert.are.equal("完成", stream(new_model(fake), input, function() end))
        assert.are.same(original, input)
        local payload = cjson.decode(fake.requests[1].body)
        assert.are.equal(#input, #payload.input)
        assert.are.equal("developer", payload.input[2].role)
        assert.are.equal("项目规则\nrole: system", payload.input[3].content)
        assert.are.equal("opaque", payload.input[5].encrypted_content)
        assert.are.equal(input[6].arguments, payload.input[6].arguments)
        assert.are.equal(input[7].output, payload.input[7].output)
        for index, item in ipairs(payload.input) do
            local expected = table.copy(original[index])
            expected.source = nil
            assert.are.same(expected, item)
        end
    end)

    it("同一会话在视觉与纯文本模型间切换时按本次请求提供原图", function()
        local image_part = { type = "input_image", image_url = "data:image/jpeg;base64,AAAA" }
        local text_part = { type = "input_text", text = '{"ok":true,"action":"screenshot"}' }
        local input = {
            { role = "user", content = "截个图看看", source = "user" },
            {
                type = "function_call_output",
                call_id = "call-shot",
                output = { text_part, image_part },
                source = "tool",
            },
        }
        local original = table.deep_copy(input)

        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "完成" }),
                completed_event(),
            },
        })
        local model = new_model(fake)
        local function send(id, image_input)
            local config = table.copy(model.config)
            config.model, config.image_input = id, image_input
            model:set_config(config)
            assert.are.equal("完成", stream(model, input, function() end))
            return cjson.decode(fake.requests[#fake.requests].body).input
        end

        local first = send("vision", true)
        assert.are.same(text_part, first[2].output[1])
        assert.matches("原图已附在本次请求中", first[2].output[2].text, 1, true)
        assert.are.same(image_part, first[2].output[3])
        local projected = send("text-only", false)[2].output
        assert.are.equal(2, #projected)
        assert.are.same(text_part, projected[1])
        assert.are.equal("input_text", projected[2].type)
        assert.matches("本次请求使用纯文本视图", projected[2].text, 1, true)
        assert.are.same(original, input)
        input[3] = { role = "assistant", content = "这轮我只看到了文字。" }
        input[4] = { role = "user", content = "图上另一行是什么？" }
        local restored = send("vision", true)
        assert.are.same(first[2], restored[2])
        assert.are.same(input[3], restored[3])
        assert.are.same(original[2], input[2])
    end)

    it("思考增量、done 与完整输出按块去重并通过纯回调交付，不直接改写 run.assistant 或写库", function()
        local item = { type = "reasoning", content = { { type = "reasoning_text", text = "先核对再执行" } } }
        local usage = { input_tokens = 2000, input_tokens_details = { cached_tokens = 1500 } }
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.reasoning_text.delta", output_index = 0, delta = "先核对" }),
                event({ type = "response.reasoning_text.delta", output_index = 0, delta = "再执行" }),
                event({ type = "response.reasoning_text.done", output_index = 0, text = "先核对再执行" }),
                event({ type = "response.output_text.delta", delta = "回答" }),
                event({ type = "response.completed", response = { output = { item }, usage = usage } }),
            },
        })
        local thinking, texts, done_flags = {}, {}, {}
        local run = require("agent.run"):new()
        local recorded = 0
        run.owner = {
            record = function() recorded = recorded + 1 end,
        }
        local text, err, response = stream(new_model(fake), {}, {
            on_text = function(delta) texts[#texts + 1] = delta end,
            on_reasoning = function(delta, _, complete)
                thinking[#thinking + 1] = delta
                done_flags[#done_flags + 1] = complete
            end,
        }, run)
        assert.is_nil(err)
        assert.are.equal("回答", text)
        assert.are.equal("先核对再执行", table.concat(thinking))
        assert.same({ false, false, true }, done_flags)
        assert.same({ "回答" }, texts)
        assert.are.equal(0, recorded)
        assert.same({}, run.assistant.reasoning)
        assert.same({}, run.assistant.replies)
        assert.are.same(item, response.output[1])
        assert.are.same(usage, response.usage)
        assert.is_nil(run.llm_request)
    end)

    it("流中断之前的思考仍通过回调交付", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.reasoning_text.delta", delta = "已收到的思考" }),
            },
        })
        local thinking = ""
        local run = require("agent.run"):new()
        local text, err = stream(new_model(fake), {}, {
            on_text = function() end,
            on_reasoning = function(delta) thinking = thinking .. delta end,
        }, run)
        assert.is_nil(text)
        assert.are.equal("llm_stream_truncated", err.code)
        assert.are.equal("已收到的思考", thinking)
        assert.is_nil(run.llm_request)
    end)

    it("完整工具调用没有文本也成功，保留调用 ID 与原始输出", function()
        local call = {
            type = "function_call",
            call_id = "c1",
            name = "exec_command",
            arguments = '{"cmd":"printf hello"}',
            status = "completed",
        }
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.function_call_arguments.delta", delta = '{"cmd":' }),
                event({ type = "response.completed", response = { output = { call }, status = "completed" } }),
            },
        })
        local text, err, response = stream(new_model(fake), {}, function() end, nil,
            { tools = { { type = "function", name = "exec_command" } } })
        assert.is_nil(err)
        assert.are.equal("", text)
        assert.are.same(call, response.calls[1])
        assert.are.same(call, response.output[1])
        assert.are.equal("exec_command", cjson.decode(fake.requests[1].body).tools[1].name)
    end)

    it("已完成工具调用的空白参数归一化为空 JSON 对象，半截或非对象参数仍拒绝", function()
        for _, raw_args in ipairs({ "", "   \t\n" }) do
            local call = {
                type = "function_call",
                call_id = "c-empty",
                name = "find_files",
                arguments = raw_args,
                status = "completed",
            }
            local fake = FakeHttp.new({
                chunks = {
                    event({ type = "response.completed", response = { output = { call }, status = "completed" } }),
                },
            })
            local text, err, response = stream(new_model(fake), {}, function() end)
            assert.is_nil(err)
            assert.are.equal("", text)
            assert.are.equal("{}", response.calls[1].arguments)
            assert.are.equal("{}", response.output[1].arguments)
        end

        local incomplete = FakeHttp.new({
            chunks = {
                event({
                    type = "response.completed",
                    response = {
                        output = { {
                            type = "function_call",
                            call_id = "c-inc",
                            name = "find_files",
                            arguments = "",
                            status = "in_progress",
                        } },
                        status = "completed",
                    },
                }),
            },
        })
        local _, inc_err = stream(new_model(incomplete), {}, function() end)
        assert.are.equal("llm_invalid_tool_call", inc_err.code)

        for _, bad_args in ipairs({ '{"path":', "[1,2]", "null" }) do
            local bad = FakeHttp.new({
                chunks = {
                    event({
                        type = "response.completed",
                        response = {
                            output = { {
                                type = "function_call",
                                call_id = "c-bad",
                                name = "find_files",
                                arguments = bad_args,
                                status = "completed",
                            } },
                            status = "completed",
                        },
                    }),
                },
            })
            local _, bad_err = stream(new_model(bad), {}, function() end)
            assert.are.equal("llm_invalid_tool_arguments", bad_err.code)
        end
    end)

    it("只有完成事件的文本可以正常展示", function()
        local fake = FakeHttp.new({
            chunks = { event({
                type = "response.completed",
                response = {
                    output = { {
                        type = "message",
                        role = "assistant",
                        content = {
                            { type = "output_text", text = "最终文本" },
                        },
                    } },
                },
            }) },
        })
        local deltas = {}
        local text = stream(new_model(fake), {}, function(delta) deltas[#deltas + 1] = delta end)
        assert.are.equal("最终文本", text)
        assert.are.same({ "最终文本" }, deltas)
    end)

    it("主模型与权限模型的 HTTP 超时各自在请求前同步生效", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "ok" }),
                completed_event(),
            },
        })
        local main = new_model(fake)
        main.config.request_timeout_ticks = 12000
        local judge = llm:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com/",
            model = "judge",
            request_timeout_ticks = 10,
        }, "permission")
        stream(main, {}, function() end)
        fake = FakeHttp.new({ chunks = { event({ type = "response.output_text.delta", delta = "ok" }), completed_event() } })
        current_httpc = fake:as_transport()
        stream(judge, {}, function() end)
        local t2 = fake.requests[1].timeout
        fake = FakeHttp.new({ chunks = { event({ type = "response.output_text.delta", delta = "ok" }), completed_event() } })
        current_httpc = fake:as_transport()
        stream(main, {}, function() end)
        local t3 = fake.requests[1].timeout
        assert.are.same({ 10, 12000 }, { t2, t3 })
    end)

    it("构造直连客户端并返回流式文本", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "你" }),
                event({ type = "response.output_text.delta", delta = "好" }),
                completed_event(),
            },
        })
        local model = new_model(fake)
        local deltas = {}

        local text, err = stream(model, {
            { role = "system", content = "保持简洁" },
            { role = "user", content = "介绍自己" },
        }, function(delta)
            deltas[#deltas + 1] = delta
        end)

        luassert.is_nil(err)
        luassert.are.equal("https://api.deepseek.com", model.client.api_base)
        luassert.are.equal("deepseek-flash", model.client.default_model)
        luassert.are.equal("你好", text)
        luassert.are.same({ "你", "好" }, deltas)

        local captured = fake.requests[1]
        luassert.are.equal("https://api.deepseek.com", captured.target)
        luassert.are.equal("/responses", captured.path)
        luassert.are.equal("Bearer secret", captured.headers.Authorization)
        local payload = cjson.decode(captured.body)
        luassert.are.equal("deepseek-flash", payload.model)
        luassert.is_true(payload.stream)
        luassert.is_nil(payload.previous_response_id)
    end)

    it("非 2xx 响应返回结构化错误且不泄漏 API Key", function()
        local fake = FakeHttp.new({
            status = 401,
            chunks = {
                cjson.encode({ error = { code = "invalid_api_key", message = "invalid api key" } }),
            },
        })
        local model = new_model(fake)

        local text, err = stream(model, {
            { role = "user", content = "hello" },
        }, function() end)

        luassert.is_nil(text)
        luassert.are.equal("llm_http_401", err.code)
        luassert.are.equal("invalid_api_key", err.provider_code)
        local error_message = tostring(err)
        luassert.matches("LLM HTTP 401", error_message)
        luassert.matches("invalid api key", error_message)
        luassert.is_not_matches("secret", error_message)
    end)

    it("incomplete、failed 和 error 终态返回结构化错误", function()
        local incomplete = FakeHttp.new({
            chunks = {
                event({
                    type = "response.incomplete",
                    response = {
                        status = "incomplete",
                        incomplete_details = { reason = "max_output_tokens" },
                    },
                }),
            },
        })
        local text, err = stream(new_model(incomplete), { { role = "user", content = "hello" } }, function() end)
        luassert.is_nil(text)
        luassert.are.equal("llm_response_incomplete", err.code)
        luassert.are.equal("max_output_tokens", err.provider_code)

        local failed = FakeHttp.new({
            chunks = {
                event({
                    type = "response.failed",
                    response = {
                        status = "failed",
                        error = { code = "server_error", message = "upstream failed" },
                    },
                }),
            },
        })
        text, err = stream(new_model(failed), { { role = "user", content = "hello" } },
            { on_text = function() end, no_retry = true })
        luassert.is_nil(text)
        luassert.are.equal("llm_response_failed", err.code)
        luassert.are.equal("server_error", err.provider_code)

        local error_event = FakeHttp.new({
            chunks = {
                event({
                    type = "error",
                    message = "provider error",
                }),
            },
        })
        text, err = stream(new_model(error_event), { { role = "user", content = "hello" } }, function() end)
        luassert.is_nil(text)
        luassert.are.equal("llm_error_event", err.code)
        luassert.matches("provider error", tostring(err))
    end)

    it("完成事件没有文本时失败", function()
        local fake = FakeHttp.new({
            chunks = { completed_event() },
        })
        local text, err = stream(new_model(fake), { { role = "user", content = "hello" } }, function() end)
        luassert.is_nil(text)
        luassert.are.equal("llm_empty_response", err.code)
    end)

    it("缺少 response.completed 时失败", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "partial" }),
            },
        })
        local text, err = stream(new_model(fake), { { role = "user", content = "hello" } }, function() end)
        luassert.is_nil(text)
        luassert.are.equal("llm_stream_truncated", err.code)
    end)

    it("回调异常关闭响应流并返回结构化错误且不泄漏密钥", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "partial" }),
            },
        })
        local text, err = stream(new_model(fake), { { role = "user", content = "hello" } }, function()
            error("consumer failed")
        end)
        luassert.is_nil(text)
        luassert.are.equal("llm_http_read_failed", err.code)
        luassert.matches("consumer failed", tostring(err))
        luassert.is_not_matches("secret", tostring(err))
        luassert.is_true(fake.closed)
    end)

    it("LLM 配置无效时返回结构化错误", function()
        local ok, err = pcall(llm.new, llm, "invalid", "main")
        luassert.is_false(ok)
        luassert.matches("LLM 配置必须是 table", tostring(assert(err)))

        local cases = {
            {
                config = {
                    base_url = "https://api.deepseek.com",
                    model = "deepseek-flash",
                },
                error = "LLM API Key 不能为空",
            },
            {
                config = {
                    api_key = "secret",
                    model = "deepseek-flash",
                },
                error = "LLM base_url 不能为空",
            },
            {
                config = {
                    api_key = "secret",
                    base_url = "https://api.deepseek.com",
                },
                error = "LLM model 不能为空",
            },
        }
        for _, test_case in ipairs(cases) do
            local model = llm:new(test_case.config, "main")
            local text
            text, err = stream(model, {}, function() end)
            luassert.is_nil(text)
            luassert.is_nil(model.client)
            luassert.are.equal("llm_invalid_config", err.code)
            luassert.matches(test_case.error, tostring(err))
        end
    end)

    it("同一 VM 的并发客户端各自持有取消上下文", function()
        local first = new_model(FakeHttp.new({}))
        local second = new_model(FakeHttp.new({}))
        local streams = {}
        for index = 1, 2 do
            streams[index] = setmetatable({
                status = 200,
                closes = 0,
                sent = false,
                close = function(self) self.closes = self.closes + 1 end,
            }, {
                __call = function(self)
                    if self.sent then return nil end
                    self.sent = true
                    coroutine.yield("reading")
                    return event({ type = "response.output_text.delta", delta = "answer" }) .. completed_event()
                end,
            })
        end
        local index = 0
        current_httpc = {
            request_stream = function()
                index = index + 1
                return streams[index]
            end,
        }
        local a = require("agent.run"):new()
        local b = require("agent.run"):new()
        local result_a, result_b
        local input = { { role = "user", content = "test" } }
        local reader_a = coroutine.create(function()
            result_a = table.pack(stream(first, input, function() end, a))
        end)
        local reader_b = coroutine.create(function()
            result_b = table.pack(stream(second, input, function() end, b))
        end)
        luassert.are.same({ true, "reading" }, { coroutine.resume(reader_a) })
        luassert.are.same({ true, "reading" }, { coroutine.resume(reader_b) })
        luassert.are.equal(streams[1], a.llm_request.stream)
        luassert.are.equal(streams[2], b.llm_request.stream)
        a:cancel()
        luassert.are.equal(1, streams[1].closes)
        luassert.are.equal(0, streams[2].closes)
        luassert.is_true(coroutine.resume(reader_a))
        luassert.is_true(coroutine.resume(reader_b))
        luassert.is_nil(result_a[1])
        luassert.are.equal("llm_cancelled", result_a[2].code)
        luassert.are.equal("answer", result_b[1])
        luassert.is_false(b.cancelled)
        luassert.is_nil(first.client.current_request)
        luassert.is_nil(second.client.current_request)
        luassert.is_nil(a.llm_request)
        luassert.is_nil(b.llm_request)
    end)

    it("同一客户端重入时保留正在执行的请求与取消入口", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "回答" }), completed_event(),
            },
        })
        local model = new_model(fake)
        local run = require("agent.run"):new()
        local text, err = stream(model, {}, function()
            local current = run.llm_request
            local nested_text, nested_error = stream(model, {}, function() end, run)
            assert.is_nil(nested_text)
            assert.are.equal("llm_client_busy", nested_error.code)
            assert.are.equal(current, run.llm_request)
            assert.are.equal(current, model.client.current_request)
        end, run)
        assert.is_nil(err)
        assert.are.equal("回答", text)
        assert.are.equal(1, #fake.requests)
        assert.are.equal(1, model.sequence)
        assert.is_nil(run.llm_request)
    end)

    it("请求开始前取消不创建客户端", function()
        local fake = FakeHttp.new({})
        local model = new_model(fake)
        local run = require("agent.run"):new()
        run:cancel()
        local text, err = stream(model, {}, function() end, run)
        assert.is_nil(text)
        assert.are.equal("llm_cancelled", err.code)
        assert.is_nil(model.client)
        assert.are.equal(0, #fake.requests)
    end)

    it("权限请求支持取消和重试，不派发思考回调", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.reasoning_text.delta", delta = "核对权限" }),
                event({ type = "response.output_text.delta", delta = '{"decision":"allow","reason":"符合目标"}' }),
                completed_event(),
            },
        })
        local model = llm:new({ api_key = "secret", base_url = "https://llm.example.com", model = "judge" },
            "permission")
        current_httpc = fake:as_transport()
        local run = require("agent.run"):new()
        run.id = "permission-run"
        local reasoning_seen = 0
        local interrupted_request
        local text = model:stream({}, {
            on_text = function()
                interrupted_request = assert(run.permission_request)
                run:cancel()
            end,
            on_reasoning = function() reasoning_seen = reasoning_seen + 1 end,
        }, run)
        assert.is_nil(text)
        assert.is_true(interrupted_request.cancelled)
        assert.is_nil(run.permission_request)
        assert.is_nil(run.llm_request)
        run.cancelled = false
        text = model:stream({}, {
            on_text = function()
                assert.are_not.equal(interrupted_request, run.permission_request)
            end,
            on_reasoning = function() reasoning_seen = reasoning_seen + 1 end,
        }, run)
        assert.are.same({ decision = "allow", reason = "符合目标" }, require("cjson").decode(text))
        assert.are.equal(0, reasoning_seen)
        assert.is_nil(run.permission_request)
    end)

    it("openai_responses 适配器将语义 reasoning_effort 翻译为 reasoning.effort，并拒绝未实现的 API 模式", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "完成" }),
                completed_event(),
            },
        })
        local model = new_model(fake)
        local text, err = stream(model, { { role = "user", content = "你好" } }, function() end, nil,
            { reasoning_effort = "high" })
        luassert.is_nil(err)
        luassert.are.equal("完成", text)
        local payload = cjson.decode(fake.requests[1].body)
        luassert.are.same({ effort = "high" }, payload.reasoning)
        luassert.is_nil(payload.reasoning_effort)

        for _, unsupported in ipairs({ "openai_chat", "anthropic", "gemini", "unknown_mode" }) do
            local bad_model = llm:new({
                api_mode = unsupported,
                api_key = "secret",
                base_url = "https://api.example.com",
                model = "m",
            }, "main")
            local bad_text, bad_err = stream(bad_model, { { role = "user", content = "hi" } }, function() end)
            luassert.is_nil(bad_text)
            luassert.are.equal("llm_unsupported_api_mode", bad_err.code)
        end
    end)

    it("流式请求通过并发叫号机按用途领号并在正常返回或回调异常时通过 <close> 释放槽位", function()
        local fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "子任务结果" }),
                completed_event(),
            },
        })
        current_httpc = fake:as_transport()
        local sub_model = llm:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com/",
            model = "deepseek-flash",
        }, "subagent")
        local text, err = stream(sub_model, { { role = "user", content = "hi" } }, function() end)
        luassert.is_nil(err)
        luassert.are.equal("子任务结果", text)
        luassert.are.equal(1, #limiter_events)
        luassert.are.equal("subagent", limiter_events[1].purpose)
        luassert.is_true(limiter_events[1].released)

        -- 回调异常同样触发 <close> 释放槽位
        local fail_fake = FakeHttp.new({
            chunks = {
                event({ type = "response.output_text.delta", delta = "boom" }),
            },
        })
        current_httpc = fail_fake:as_transport()
        local fail_text, fail_err = stream(sub_model, { { role = "user", content = "hi" } }, function()
            error("consumer crash")
        end)
        luassert.is_nil(fail_text)
        luassert.are.equal("llm_http_read_failed", fail_err.code)
        luassert.are.equal(2, #limiter_events)
        luassert.is_true(limiter_events[2].released)
    end)

    it("排队等待并发槽位期间取消会触发 request.limiter_cancel 并立刻返回 llm_cancelled", function()
        local fake = FakeHttp.new({})
        local model = new_model(fake)
        local run = require("agent.run"):new()
        local cancel_invoked = false
        limiter_acquire_hook = function(_, request)
            request.limiter_cancel = function()
                cancel_invoked = true
            end
            coroutine.yield("queued")
            return nil, require("agent.run").error("llm_cancelled", "用户已取消生成")
        end
        local result_pack
        local co = coroutine.create(function()
            result_pack = table.pack(stream(model, { { role = "user", content = "hi" } }, function() end, run))
        end)
        luassert.are.same({ true, "queued" }, { coroutine.resume(co) })
        luassert.is_not_nil(run.llm_request)
        run:cancel()
        luassert.is_true(cancel_invoked)
        luassert.is_true(coroutine.resume(co))
        luassert.is_nil(result_pack[1])
        luassert.are.equal("llm_cancelled", result_pack[2].code)
        luassert.is_nil(run.llm_request)
        luassert.are.equal(0, #fake.requests)
    end)
end)
