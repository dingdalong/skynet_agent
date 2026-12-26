local luassert = require("luassert")
local cjson = require("cjson")
local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")

describe("任务 3.1：web_fetch 串行过审与官方 web_search / url_citation", function()
    local scope

    before_each(function()
        scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                fork = function(fn) fn() end,
                timeout = function() end,
                wait = function() end,
                wakeup = function() end,
            },
            ["skynet.socket"] = {},
            ["helper.dns"] = {
                resolve = function() return "127.0.0.1" end,
            },
            log = {
                info = function() end,
                failure = function() end,
                error = function() end,
                warn = function() end,
            },
            ["etc.cfg"] = TestConfig.build(),
            ["agent.agent"] = false,
            ["agent.model_provider"] = false,
            ["agent.tools"] = false,
            ["agent.tools.runtime"] = false,
            ["agent.tools.buildin.web_fetch"] = false,
            ["agent.permission.llm_judge"] = false,
            ["agent.llm.base"] = false,
            ["agent.llm.limiter"] = {
                acquire = function()
                    return setmetatable({}, {
                        __index = { release = function() end },
                        __close = function() end,
                    }), nil
                end,
            },
            ["agent.llm.openai.client"] = false,
            ["agent.llm.adapters.openai_responses"] = false,
        })
    end)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    it("model_provider 正确校验、透出与解析模型级 web_search 开关", function()
        local Provider = require("agent.model_provider")
        local base_args = {
            providers = {
                {
                    id = "p1",
                    name = "OpenAI",
                    api_mode = "openai_responses",
                    base_url = "https://api.openai.com/v1",
                    api_key = "sk-test",
                    reasoning_efforts = { "medium" },
                    models = {
                        { id = "gpt-5", name = "GPT-5", image_input = true, web_search = true, context_window = 128000 },
                        { id = "local-m", name = "内网模型", image_input = false, context_window = 64000 },
                    },
                },
            },
            default_model_id = "p1/gpt-5",
            permission_model_id = "p1/local-m",
        }
        local validated, err = Provider.validate(base_args)
        luassert.is_nil(err)
        luassert.is_true(validated.providers[1].models[1].web_search)
        luassert.is_false(validated.providers[1].models[2].web_search)

        local pub = Provider.public(validated)
        luassert.is_true(pub[1].web_search)
        luassert.is_false(pub[2].web_search)

        local admin = Provider.admin_view(validated)
        luassert.is_true(admin.providers[1].models[1].web_search)
        luassert.is_false(admin.providers[1].models[2].web_search)

        local resolved_on = Provider.resolve(validated, "p1/gpt-5", "medium")
        luassert.is_true(resolved_on.web_search)
        local resolved_off = Provider.resolve(validated, "p1/local-m", false)
        luassert.is_false(resolved_off.web_search)

        local bad_args = table.deep_copy(base_args)
        bad_args.providers[1].models[1].web_search = "yes"
        local bad_val, bad_err = Provider.validate(bad_args)
        luassert.is_nil(bad_val)
        luassert.is_truthy(bad_err:find("官方联网搜索", 1, true))
    end)

    it("openai_responses 按 web_search 开关注入官方 web_search 工具、推送搜索状态并解析 url_citation", function()
        local Adapter = require("agent.llm.adapters.openai_responses")
        local shared_tools = {
            {
                type = "function",
                name = "read_file",
                description = "read",
                parameters = { type = "object", properties = {} },
            },
        }
        local seen_options = {}
        local fake_client = {
            create_response = function(self, messages, opts, on_event)
                seen_options[#seen_options + 1] = {
                    messages = table.deep_copy(messages),
                    opts = table.deep_copy(opts),
                }
                on_event({ type = "response.web_search_call.searching" })
                on_event({
                    type = "response.output_text.delta",
                    output_index = 1,
                    content_index = 0,
                    delta = "最新结论如下。",
                })
                on_event({
                    type = "response.completed",
                    response = {
                        model = "gpt-5",
                        output = {
                            { type = "web_search_call", id = "ws_1", status = "completed" },
                            {
                                type = "message",
                                role = "assistant",
                                content = {
                                    {
                                        type = "output_text",
                                        text = "最新结论如下。",
                                        annotations = {
                                            {
                                                type = "url_citation",
                                                url = "https://developers.openai.com/api/docs/guides/tools-web-search",
                                                title = "OpenAI Web Search Guide",
                                                start_index = 0,
                                                end_index = 6,
                                            },
                                            {
                                                type = "url_citation",
                                                url = "https://developers.openai.com/api/docs/guides/tools-web-search",
                                                title = "Duplicate",
                                            },
                                            {
                                                type = "url_citation",
                                                url = "javascript:alert(1)",
                                                title = "Evil",
                                            },
                                        },
                                    },
                                },
                            },
                        },
                        usage = { input_tokens = 10, output_tokens = 5 },
                    },
                })
                return 200, nil, { request_sent = true, elapsed_after_send_ms = 20 }
            end,
        }

        -- 关闭 web_search 时不注入 web_search，且自动过滤历史中的 web_search_call
        local req_off = { cancelled = false }
        local text_off, err_off = Adapter.stream(
            fake_client,
            {
                { role = "user",            content = "hi" },
                { type = "web_search_call", id = "ws_old", status = "completed" },
            },
            function() end,
            req_off,
            { tools = shared_tools, web_search = false },
            nil,
            false
        )
        luassert.is_nil(err_off)
        luassert.are.equal("最新结论如下。", text_off)
        luassert.are.equal(1, #seen_options[1].opts.tools)
        luassert.are.equal("function", seen_options[1].opts.tools[1].type)
        luassert.are.equal(1, #seen_options[1].messages)
        luassert.is_nil(seen_options[1].opts.web_search)

        -- 开启 web_search 时注入 { type = "web_search" }（非 web_search_preview），不污染 shared_tools，并提取去重后的安全引用
        local notices = {}
        local req_on = { cancelled = false }
        local text_on, err_on, resp_on = Adapter.stream(
            fake_client,
            { { role = "user", content = "查一下 OpenAI 文档" } },
            function() end,
            req_on,
            { tools = shared_tools, web_search = true },
            nil,
            false,
            function(n) notices[#notices + 1] = n end
        )
        luassert.is_nil(err_on)
        luassert.are.equal("最新结论如下。", text_on)
        luassert.are.equal(1, #shared_tools)
        luassert.are.equal(2, #seen_options[2].opts.tools)
        luassert.are.same({ type = "web_search" }, seen_options[2].opts.tools[2])
        luassert.are.equal("正在联网搜索…", notices[1])
        luassert.are.equal("", notices[#notices])
        luassert.are.same({
            {
                url = "https://developers.openai.com/api/docs/guides/tools-web-search",
                title = "OpenAI Web Search Guide",
            },
        }, resp_on.citations)
    end)

    it("web_fetch 静态注册为串行受审工具；同轮两个 web_fetch 串行通过权限裁判绝不撞 llm_client_busy", function()
        local Tools = require("agent.tools")
        local registry = Tools.discover()
        local wf = registry.by_name["web_fetch"]
        luassert.is_table(wf)
        luassert.is_false(wf.supports_parallel)

        -- 参数校验拒绝本地回环、非法协议、userinfo 与缺冒号 IPv6 端口
        for _, bad_url in ipairs({
            "http://127.0.0.1:8080/",
            "file:///etc/passwd",
            "https://[2606:4700::1]443/",
            "https://example.com:/",
            "https://user:pass@example.com/",
        }) do
            local bad_ok = pcall(function()
                local action = { name = "web_fetch", args = { url = bad_url } }
                wf.prepare(action)
            end)
            luassert.is_false(bad_ok, "web_fetch 应拒绝: " .. bad_url)
        end

        -- browser.navigate 同样拒绝 userinfo 与缺冒号 IPv6 端口
        local br = registry.by_name["browser"]
        for _, bad_url in ipairs({
            "http://user:pass@127.0.0.1:8080/",
            "http://@127.0.0.1:8080/",
            "http://[::1]80/",
            "http://127.0.0.1:/",
        }) do
            local bad_ok = pcall(function()
                local action = { name = "browser", workspace = "/workspace", args = { action = "navigate", url = bad_url } }
                br.prepare(action)
            end)
            luassert.is_false(bad_ok, "browser 应拒绝: " .. bad_url)
        end

        -- 模拟单裁判客户端：若并发进入就会报 llm_client_busy；验证同轮两次 web_fetch 串行全部成功
        local Agent = require("agent.agent")
        local Prompts = require("agent.prompts")
        local Run = require("agent.run")
        local judge_in_flight = 0
        local judge_calls = 0
        local fetched_urls = {}

        local fake_main_turns = 0
        local fake_main_llm = {
            config = { model = "m1", context_window = 128000, web_search = false },
            stream = function()
                fake_main_turns = fake_main_turns + 1
                if fake_main_turns == 1 then
                    return "", nil, {
                        output = {
                            {
                                type = "function_call",
                                call_id = "wf_1",
                                name = "web_fetch",
                                arguments = cjson.encode({ url = "https://example.com/a", reason = "读文档 A" }),
                            },
                            {
                                type = "function_call",
                                call_id = "wf_2",
                                name = "web_fetch",
                                arguments = cjson.encode({ url = "https://example.com/b", reason = "读文档 B" }),
                            },
                        },
                        calls = {
                            {
                                type = "function_call",
                                call_id = "wf_1",
                                name = "web_fetch",
                                arguments = cjson.encode({ url = "https://example.com/a", reason = "读文档 A" }),
                            },
                            {
                                type = "function_call",
                                call_id = "wf_2",
                                name = "web_fetch",
                                arguments = cjson.encode({ url = "https://example.com/b", reason = "读文档 B" }),
                            },
                        },
                    }
                end
                return "已抓取两个页面", nil, {
                    output = { { role = "assistant", content = "已抓取两个页面" } },
                    calls = {},
                }
            end,
        }

        local fake_runtime = {
            prepare = function(self, tool, action, run, record)
                tool.prepare(action, self, run, record)
                return action
            end,
            execute = function(self, tool, action, run, record)
                return tool.execute(action, self, run, record)
            end,
            web_fetch = function(self, task)
                fetched_urls[#fetched_urls + 1] = task.url
                return {
                    ok = true,
                    url = task.url,
                    final_url = task.url,
                    status = 200,
                    content_type = "text/html",
                    title = "Page " .. #fetched_urls,
                    content = "正文 " .. task.url,
                    truncated = false,
                }
            end,
            close = function() end,
        }

        local templates = Prompts.load_templates()
        local agent = Agent:new(
            {
                api_mode = "openai_responses",
                api_key = "k",
                base_url = "https://api.example.com/v1",
                model = "m1",
                context_window = 128000,
            },
            templates,
            {
                workspace = "/workspace",
                tools = { workspace_root = "/tmp", timeout_ms = 30000, max_processes = 4, max_output_bytes = 65536 },
                tool_registry = registry,
                permission_llm = {
                    api_mode = "openai_responses",
                    api_key = "k",
                    base_url = "https://api.example.com/v1",
                    model = "m1",
                    context_window = 128000,
                },
                permission = { timeout_ticks = 3000 },
                runtime = fake_runtime,
                session_id = "s-wf",
            }
        )
        agent.llm = fake_main_llm
        agent.tools = Tools:new(agent.options, agent.permission_llm_config)
        agent.tools.judge.llm = {
            purpose = "permission",
            stream = function()
                assert(judge_in_flight == 0, "llm_client_busy: 权限裁判被并发调用")
                judge_in_flight = judge_in_flight + 1
                judge_calls = judge_calls + 1
                judge_in_flight = judge_in_flight - 1
                return cjson.encode({ allowed = true, reason = "允许读取公开文档" }), nil, { output = {}, calls = {} }
            end,
            set_config = function() end,
        }

        local run = Run:new({ id = "run-wf" })
        local reply, err = agent:chat("请读取 example.com/a 和 example.com/b", function() end, run)
        luassert.is_nil(err)
        luassert.are.equal("已抓取两个页面", reply)
        luassert.are.equal(2, judge_calls)
        luassert.are.same({ "https://example.com/a", "https://example.com/b" }, fetched_urls)
    end)
end)
