local cjson = require("cjson")
local Scope = require("testkit.modules")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

local function sse_event(value)
    return "data: " .. cjson.encode(value) .. "\n\n"
end

local function completed_sse(text)
    return sse_event({ type = "response.output_text.delta", delta = text })
        .. sse_event({
            type = "response.completed",
            response = {
                id = "resp_ok",
                status = "completed",
                output = {
                    {
                        type = "message",
                        role = "assistant",
                        content = { { type = "output_text", text = text } },
                    },
                },
            },
        })
end

local function make_stream(status, chunks, headers, read_error)
    local index = 1
    local closed = false
    local stream = {
        status = status,
        header = headers or {},
        close = function() closed = true end,
    }
    return setmetatable(stream, {
        __call = function()
            if closed then return nil end
            if read_error then error(read_error) end
            local chunk = chunks[index]
            index = index + 1
            return chunk
        end,
    })
end

describe("agent.llm.retry 三类分级退避重试", function()
    local scope, Base, Retry, Run, now_ticks, logged_retries, waited_delays, transport_handler

    local function setup_env()
        if scope then scope:restore() end
        now_ticks = 0
        logged_retries = {}
        waited_delays = {}
        transport_handler = nil
        scope = Scope.new({
            ["agent.llm.retry"] = false,
            ["agent.llm.base"] = false,
            ["agent.llm.registry"] = false,
            ["agent.llm.adapters.openai_responses"] = false,
            ["agent.llm.openai.client"] = false,
            ["agent.llm.openai.transport"] = {
                request_stream = function(...)
                    return assert(transport_handler)(...)
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    llm = {
                        request_timeout_ticks = 12000,
                        default_context_window = 128000,
                        retry_base_delay_ms = 1000,
                        retry_max_delay_ms = 60000,
                        retry_after_max_ms = 900000,
                        paid_failure_threshold_ms = 30000,
                        paid_max_retries = 1,
                        retry_max_elapsed_ms = 0,
                    },
                },
            },
            skynet = {
                now = function() return now_ticks end,
                timeout = function() end,
                sleep = function(ticks)
                    waited_delays[#waited_delays + 1] = ticks * 10
                    now_ticks = now_ticks + ticks
                end,
            },
            log = {
                info = function(tag, action, fmt, ...)
                    if tag == "agent.llm" and action == "retry" then
                        logged_retries[#logged_retries + 1] = string.format(fmt, ...)
                    end
                end,
                failure = function() end,
            },
        })
        Retry = require("agent.llm.retry")
        Base = require("agent.llm.base")
        Run = require("agent.run")
    end

    before_each(setup_env)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    it("正确分类三类错误并执行默认 fail-closed、Retry-After 夹紧与步进日志采样", function()
        -- 第 1 类：永不重试
        local cert_err = Run.error("llm_tls_cert_error", "[TLS_CERT_ERROR] 证书校验失败")
        luassert.are.equal("none", (Retry.classify(cert_err)))

        local quota_err = Run.error("llm_http_429", "quota", "insufficient_quota")
        luassert.are.equal("none", (Retry.classify(quota_err)))

        local unknown_billing = Run.error("llm_http_429", "credit low")
        unknown_billing._retry_meta = { http_status = 429, kind = "billing" }
        luassert.are.equal("none", (Retry.classify(unknown_billing)))

        local unknown_err = Run.error("llm_weird_unknown_error", "something")
        luassert.are.equal("none", (Retry.classify(unknown_err)))

        -- 第 2 类：可能已花钱
        local slow_504 = Run.error("llm_http_504", "gateway timeout")
        slow_504._retry_meta = { http_status = 504, request_sent = true, elapsed_after_send_ms = 35000 }
        luassert.are.equal("paid", (Retry.classify(slow_504)))

        local partial_trunc = Run.error("llm_stream_truncated", "eof")
        partial_trunc._retry_meta = { request_sent = true, elapsed_after_send_ms = 1200, emitted_any = true }
        luassert.are.equal("paid", (Retry.classify(partial_trunc)))

        -- 第 3 类：基本不花钱
        luassert.are.equal("free", (Retry.classify(Run.error("llm_dns_error", "dns"))))
        luassert.are.equal("free", (Retry.classify(Run.error("llm_connect_failed", "conn"))))

        local rolling = Run.error("llm_http_429", "usage limit", "usage_limit_reached")
        rolling._retry_meta = { http_status = 429, kind = "rate_limit", request_sent = true, elapsed_after_send_ms = 40000 }
        luassert.are.equal("free", (Retry.classify(rolling)))

        local fast_503 = Run.error("llm_http_503", "unavailable")
        fast_503._retry_meta = { http_status = 503, request_sent = true, elapsed_after_send_ms = 2000 }
        luassert.are.equal("free", (Retry.classify(fast_503)))

        -- Retry-After 解析与 900s 夹紧
        luassert.are.equal(2000, Retry.parse_retry_after_ms({ ["Retry-After"] = "2" }))
        local huge_ra = Run.error("llm_http_429", "limit")
        huge_ra._retry_meta = { retry_after_ms = 99999000 }
        luassert.are.equal(900000, Retry.compute_delay_ms(1, huge_ra))

        -- 阶梯退避封顶 60s（固定 r = 0.5 -> factor = 1.0）
        local no_ra = Run.error("llm_connect_failed", "conn")
        luassert.are.equal(1000, Retry.compute_delay_ms(1, no_ra, nil, function() return 0.5 end))
        luassert.are.equal(2000, Retry.compute_delay_ms(2, no_ra, nil, function() return 0.5 end))
        luassert.are.equal(60000, Retry.compute_delay_ms(8, no_ra, nil, function() return 0.5 end))

        -- 步进采样防刷屏
        local sampled = {}
        for i = 1, 25 do
            if Retry.should_log(i) then sampled[#sampled + 1] = i end
        end
        luassert.are.same({ 1, 2, 3, 5, 10, 20 }, sampled)
    end)

    it("第 3 类（DNS/建连/滚动限额/快速 503）连续失败 10 次后恢复成功，阶梯退避封顶且日志按采样记录", function()
        local calls = 0
        transport_handler = function(_, _, _, _, _, _, _, meta)
            calls = calls + 1
            if calls == 1 then
                error(Run.error("llm_dns_error", "DNS 解析失败"), 0)
            elseif calls == 2 then
                error(Run.error("llm_connect_failed", "TCP 建连超时"), 0)
            elseif calls == 3 then
                meta.request_sent = true
                meta.sent_at = now_ticks
                return make_stream(429, {
                    cjson.encode({ error = { code = "usage_limit_reached", message = "5h window full" } }),
                }, { ["retry-after"] = "3" })
            elseif calls <= 10 then
                meta.request_sent = true
                meta.sent_at = now_ticks
                now_ticks = now_ticks + 100 -- 1 秒内快速返回 503
                return make_stream(503, { '{"error":{"message":"overloaded"}}' })
            end
            meta.request_sent = true
            meta.sent_at = now_ticks
            return make_stream(200, { completed_sse("恢复成功") })
        end

        local notices = {}
        local model = Base:new({ api_key = "secret", base_url = "https://api.example.com", model = "m1" }, "main")
        local text, err = model:stream({ { role = "user", content = "hi" } }, {
            on_text = function() end,
            on_retry_notice = function(msg) notices[#notices + 1] = msg end,
            rand_fn = function() return 0.5 end,
        }, Run:new())

        luassert.is_nil(err)
        luassert.are.equal("恢复成功", text)
        luassert.are.equal(11, calls)
        -- 10 次重试：第 3 次使用 Retry-After=3000ms，第 7 次及以后封顶 60000ms
        luassert.are.same({ 1000, 2000, 3000, 8000, 16000, 32000, 60000, 60000, 60000, 60000 }, waited_delays)
        -- 10 次重试仅采样记录 5 条日志（1, 2, 3, 5, 10）
        luassert.are.equal(5, #logged_retries)
        luassert.are.equal("", notices[#notices])
    end)

    it("第 1 类（TLS 证书错误、自定义欠费错误码、401）0 次重试立刻失败", function()
        local cases = {
            function() error(Run.error("llm_tls_cert_error", "[TLS_CERT_ERROR] bad cert"), 0) end,
            function(_, _, _, _, _, _, _, meta)
                meta.request_sent, meta.sent_at = true, now_ticks
                return make_stream(429, {
                    cjson.encode({ error = { code = "custom_credit_balance_low", message = "credit balance is too low" } }),
                })
            end,
            function(_, _, _, _, _, _, _, meta)
                meta.request_sent, meta.sent_at = true, now_ticks
                return make_stream(429, {
                    cjson.encode({ error = { code = "insufficient_quota", message = "quota exceeded" } }),
                })
            end,
            function(_, _, _, _, _, _, _, meta)
                meta.request_sent, meta.sent_at = true, now_ticks
                return make_stream(401, { '{"error":{"code":"invalid_api_key","message":"bad key"}}' })
            end,
        }
        for _, handler in ipairs(cases) do
            local calls = 0
            waited_delays = {}
            transport_handler = function(...)
                calls = calls + 1
                return handler(...)
            end
            local model = Base:new({ api_key = "secret", base_url = "https://api.example.com", model = "m1" }, "main")
            local text, err = model:stream({ { role = "user", content = "hi" } }, { on_text = function() end }, Run:new())
            luassert.is_nil(text)
            luassert.is_not_nil(err)
            luassert.are.equal(1, calls)
            luassert.are.equal(0, #waited_delays)
        end
    end)

    it("第 2 类（发包超 30 秒返 504 或超时）最多重试 1 次后停止，防反复烧钱", function()
        local calls = 0
        transport_handler = function(_, _, _, _, _, _, _, meta)
            calls = calls + 1
            meta.request_sent = true
            meta.sent_at = now_ticks
            now_ticks = now_ticks + 3500 -- 发包后 35 秒才返 504
            return make_stream(504, { '{"error":{"message":"gateway timeout"}}' })
        end
        local model = Base:new({ api_key = "secret", base_url = "https://api.example.com", model = "m1" }, "main")
        local text, err = model:stream({ { role = "user", content = "hi" } }, {
            on_text = function() end,
            rand_fn = function() return 0.5 end,
        }, Run:new())
        luassert.is_nil(text)
        luassert.are.equal("llm_http_504", err.code)
        luassert.are.equal(2, calls)
        luassert.are.equal(1, #waited_delays)
    end)

    it("第 2 类（已出字半路断线）撤回本步未落库半截内容后重试 1 次，无重复拼接", function()
        local calls = 0
        transport_handler = function(_, _, _, _, _, _, _, meta)
            calls = calls + 1
            meta.request_sent, meta.sent_at = true, now_ticks
            if calls == 1 then
                return make_stream(200, {
                    sse_event({ type = "response.reasoning_text.delta", delta = "半截思考" }),
                    sse_event({ type = "response.output_text.delta", delta = "半截正文" }),
                })
            end
            return make_stream(200, { completed_sse("完整新回答") })
        end
        local ui_text, ui_reasoning = "", ""
        local rollbacks = 0
        local model = Base:new({ api_key = "secret", base_url = "https://api.example.com", model = "m1" }, "main")
        local text, err = model:stream({ { role = "user", content = "hi" } }, {
            on_text = function(d) ui_text = ui_text .. d end,
            on_reasoning = function(d) ui_reasoning = ui_reasoning .. d end,
            on_rollback_partial = function()
                rollbacks = rollbacks + 1
                ui_text, ui_reasoning = "", ""
            end,
            rand_fn = function() return 0.5 end,
        }, Run:new())

        luassert.is_nil(err)
        luassert.are.equal("完整新回答", text)
        luassert.are.equal(1, rollbacks)
        luassert.are.equal("完整新回答", ui_text)
        luassert.are.equal("", ui_reasoning)
        luassert.are.equal(2, calls)
    end)

    it("退避等待期间被取消立即唤醒退出并清空状态提示", function()
        local run_scope
        local sleeping_co, cancelled_notices = nil, {}
        run_scope = Scope.new({
            skynet = {
                now = function() return now_ticks end,
                timeout = function() end,
                wait = function(co)
                    sleeping_co = co
                    coroutine.yield("waiting_retry")
                end,
                wakeup = function(co)
                    if co == sleeping_co then
                        sleeping_co = nil
                        coroutine.resume(co)
                    end
                end,
            },
        })
        local calls = 0
        transport_handler = function()
            calls = calls + 1
            error(Run.error("llm_connect_failed", "offline"), 0)
        end
        local run = Run:new()
        local model = Base:new({ api_key = "secret", base_url = "https://api.example.com", model = "m1" }, "main")
        local result_pack
        local worker = coroutine.create(function()
            result_pack = table.pack(model:stream({ { role = "user", content = "hi" } }, {
                on_text = function() end,
                on_retry_notice = function(msg) cancelled_notices[#cancelled_notices + 1] = msg end,
                rand_fn = function() return 0.5 end,
            }, run))
        end)
        luassert.are.same({ true, "waiting_retry" }, { coroutine.resume(worker) })
        luassert.are.equal(1, calls)
        luassert.is_not_equal("", cancelled_notices[1])
        run:cancel()
        luassert.is_nil(result_pack[1])
        luassert.are.equal("llm_cancelled", result_pack[2].code)
        luassert.are.equal("", cancelled_notices[#cancelled_notices])
        luassert.are.equal(1, calls)
        run_scope:restore()
    end)

    it("等待期间切换至不支持思考的模型，或管理员更新供应商配置后，重试重读最新配置并重算思考深度", function()
        local captured_bodies, captured_targets = {}, {}
        local calls = 0
        local latest_provider = {
            revision = "rev-1",
            default_model_id = "p1/thinker",
            permission_model_id = "",
            providers = {
                {
                    id = "p1",
                    name = "供应商1",
                    api_mode = "openai_responses",
                    base_url = "https://old.example.com/v1",
                    api_key = "old-key",
                    reasoning_efforts = { "low", "medium", "high" },
                    models = {
                        { id = "thinker", name = "Thinker", image_input = false, context_window = 128000 },
                    },
                },
                {
                    id = "p2",
                    name = "供应商2",
                    api_mode = "openai_responses",
                    base_url = "https://fast.example.com/v1",
                    api_key = "fast-key",
                    reasoning_efforts = {}, -- 不支持思考深度
                    models = {
                        { id = "plain", name = "Plain", image_input = false, context_window = 128000 },
                    },
                },
            },
        }

        local session_scope = Scope.new({
            ["agent.agent"] = false,
            ["agent.session"] = false,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            ["agent.persistence"] = {
                model_provider = function() return latest_provider end,
                append = function() return true end,
            },
            ["agent.projects"] = {
                cloud = function() return "/tmp/p", { id = "proj-1", cloud_project = "demo", storage_key = "k1" } end,
            },
            ["agent.workspace"] = {
                binding = function() return { directory = "u1", project_id = "proj-1", project_name = "demo" } end,
            },
        })
        local Agent = require("agent.agent")
        local AgentSession = require("agent.session")
        local Prompts = require("agent.prompts")
        local templates = Prompts.load_templates()

        local app = {
            identity = { user_id = "u1", username = "alice" },
            model_provider = latest_provider,
            model_provider_loaded = true,
            prompt_templates = templates,
            tool_registry = { specs = {}, by_name = {} },
            pending_runs = {},
            publish = function() end,
        }
        local session = AgentSession:new(app, "p1/thinker", "s1", "demo", "high")
        session.agent = Agent:new({
            api_mode = "openai_responses",
            api_key = "old-key",
            base_url = "https://old.example.com/v1",
            model = "thinker",
            reasoning_effort = "high",
            context_window = 128000,
        }, templates)
        session.provider_revision = "rev-1"

        local run = Run:new()
        run.id = "run-switch"
        run.owner = session
        session.run = run

        transport_handler = function(parsed, _, _, headers, body, _, _, meta)
            calls = calls + 1
            captured_targets[calls] = parsed.scheme .. "://" .. parsed.authority .. " " .. headers.Authorization
            captured_bodies[calls] = cjson.decode(body)
            if calls == 1 then
                -- 场景 A：管理员更新了供应商配置（provider_revision 变为 rev-2）
                latest_provider = table.deep_copy(latest_provider)
                latest_provider.revision = "rev-2"
                latest_provider.providers[2].base_url = "https://new-fast.example.com/v1"
                latest_provider.providers[2].api_key = "new-fast-key"
                app.model_provider = latest_provider
                -- 场景 B：用户在等待期间切换至不支持思考的 p2/plain；
                -- 注意 session.lua:537 因 provider_revision 不一致不会直接更新 session.agent！
                local set_res = session:set_model("p2/plain", "")
                luassert.are.equal(1, set_res.ret)
                error(Run.error("llm_connect_failed", "old endpoint down"), 0)
            end
            meta.request_sent, meta.sent_at = true, now_ticks
            return make_stream(200, { completed_sse("切换后成功") })
        end

        local reply, err = session.agent:chat("帮我继续", function() end, run)
        luassert.is_nil(err)
        luassert.are.equal("切换后成功", reply)
        luassert.are.equal(2, calls)
        -- 第 1 次：旧模型 + high 思考深度
        luassert.are.equal("https://old.example.com Bearer old-key", captured_targets[1])
        luassert.are.equal("thinker", captured_bodies[1].model)
        luassert.are.same({ effort = "high" }, captured_bodies[1].reasoning)
        -- 第 2 次：读到管理员更新后的新地址/新密钥 + 切换到新模型且剔除了旧 reasoning 参数！
        luassert.are.equal("https://new-fast.example.com Bearer new-fast-key", captured_targets[2])
        luassert.are.equal("plain", captured_bodies[2].model)
        luassert.is_nil(captured_bodies[2].reasoning)

        -- 场景 C：若当前模型在最新配置中已被管理员删除，重试直接终止
        calls = 0
        latest_provider = table.deep_copy(latest_provider)
        latest_provider.revision = "rev-3"
        latest_provider.providers = { latest_provider.providers[1] } -- 删除 p2
        transport_handler = function()
            calls = calls + 1
            error(Run.error("llm_connect_failed", "down"), 0)
        end
        local run2 = Run:new()
        run2.id = "run-removed"
        run2.owner = session
        session.run = run2
        local reply2, err2 = session.agent:chat("再试一次", function() end, run2)
        luassert.is_nil(reply2)
        luassert.are.equal("llm_invalid_config", err2.code)
        luassert.are.equal(1, calls)

        session_scope:restore()
    end)

    it("ai_review 共用三类退避重试并在限流恢复后成功产出报告", function()
        local calls = 0
        transport_handler = function(_, _, _, _, _, _, _, meta)
            calls = calls + 1
            meta.request_sent, meta.sent_at = true, now_ticks
            if calls == 1 then
                return make_stream(429, { '{"error":{"code":"rate_limit_exceeded","message":"busy"}}' },
                    { ["retry-after"] = "1" })
            end
            return make_stream(200, {
                completed_sse(cjson.encode({
                    verdict = "pass",
                    summary = "通过审查",
                    findings = setmetatable({}, cjson.array_mt),
                })),
            })
        end
        local review_scope = Scope.new({
            ["agent.ai_review"] = false,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
        })
        local AiReview = require("agent.ai_review")
        local Prompts = require("agent.prompts")
        local report, cancel_err = AiReview.run({
            app_id = "demo",
            image_id = "registry.local/demo@sha256:" .. string.rep("a", 64),
            reviewed_name = "演示",
            app_meta = { app_id = "demo", name = "演示" },
            files = { { path = "deploy.json", line_count = 1, content = 'L1: {}' } },
            skipped_file_count = 0,
        }, {
            run = Run:new(),
            templates = Prompts.load_templates(),
            provider = {
                revision = "rev-r",
                default_model_id = "p1/m1",
                permission_model_id = "",
                providers = {
                    {
                        id = "p1",
                        name = "P1",
                        api_mode = "openai_responses",
                        base_url = "https://api.example.com/v1",
                        api_key = "k1",
                        reasoning_efforts = {},
                        models = { { id = "m1", name = "M1", image_input = false, context_window = 128000 } },
                    },
                },
            },
        })
        luassert.is_nil(cancel_err)
        luassert.are.equal("completed", report.status)
        luassert.are.equal("pass", report.verdict)
        luassert.are.equal(2, calls)
        review_scope:restore()
    end)
end)
