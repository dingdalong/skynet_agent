local Provider = require("agent.model_provider")
local Registry = require("agent.llm.registry")
local Scope = require("testkit.modules")
local error_code = require("error_code")

local function form()
    return {
        providers = {
            {
                id = "deepseek",
                name = "DeepSeek",
                api_mode = "openai_responses",
                base_url = "HTTPS://MODEL.EXAMPLE:443/v1/",
                api_key = "fixture-key",
                reasoning_efforts = { "low", "medium", "high" },
                models = {
                    { id = "fast", name = "快速" },
                    { id = "review", name = "复核" },
                },
            },
        },
        default_model_id = "deepseek/fast",
        permission_model_id = "deepseek/review",
    }
end

describe("Agent 多供应商模型服务", function()
    local scope
    after_each(function()
        if scope then
            scope:restore(); scope = nil
        end
    end)

    it("按供应商规范化地址与密钥，跨供应商允许同名模型且管理视图不回显明文密钥", function()
        local args = form()
        args.providers[2] = {
            id = "proxy-a",
            name = "中转服务",
            api_mode = "openai_responses",
            base_url = "https://proxy.example/v1/",
            api_key = "proxy-key",
            reasoning_efforts = {},
            models = {
                { id = "fast", name = "中转快速", image_input = true, context_window = 200000 },
                { id = "openai/gpt-5", name = "GPT-5", image_input = true, context_window = 400000 },
            },
        }
        local first = assert(Provider.validate(args))
        assert.equal("https://model.example/v1", first.providers[1].base_url)
        assert.equal("https://proxy.example/v1", first.providers[2].base_url)

        -- 留空 API Key 且地址未变更时沿用各自已保存密钥；变更地址则拒绝。
        args.providers[1].base_url, args.providers[1].api_key = "https://model.example/v1", ""
        args.providers[2].base_url, args.providers[2].api_key = "https://proxy.example/v1", ""
        local kept = assert(Provider.validate(args, first))
        assert.equal("fixture-key", kept.providers[1].api_key)
        assert.equal("proxy-key", kept.providers[2].api_key)
        assert.is_nil(Provider.validate(args))

        args.providers[1].base_url = "https://model.example/v1/other"
        assert.is_nil(Provider.validate(args, first))

        first.providers[1].models[1].internal = "private metadata"
        assert.same({
            {
                id = "deepseek/fast",
                name = "快速",
                image_input = false,
                web_search = false,
                context_window = 0,
                reasoning_efforts = { "low", "medium", "high" },
                provider_id = "deepseek",
                provider_name = "DeepSeek",
                model_id = "fast",
            },
            {
                id = "deepseek/review",
                name = "复核",
                image_input = false,
                web_search = false,
                context_window = 0,
                reasoning_efforts = { "low", "medium", "high" },
                provider_id = "deepseek",
                provider_name = "DeepSeek",
                model_id = "review",
            },
            {
                id = "proxy-a/fast",
                name = "中转快速",
                image_input = true,
                web_search = false,
                context_window = 200000,
                reasoning_efforts = {},
                provider_id = "proxy-a",
                provider_name = "中转服务",
                model_id = "fast",
            },
            {
                id = "proxy-a/openai/gpt-5",
                name = "GPT-5",
                image_input = true,
                web_search = false,
                context_window = 400000,
                reasoning_efforts = {},
                provider_id = "proxy-a",
                provider_name = "中转服务",
                model_id = "openai/gpt-5",
            },
        }, Provider.public(first))
        assert.same({}, Provider.public(nil))

        local view = Provider.admin_view(first)
        assert.equal(2, #view.providers)
        assert.is_nil(view.providers[1].api_key)
        assert.is_true(view.providers[1].api_key_configured)
        assert.same(Registry.supported_modes(), view.supported_api_modes)
        assert.equal(1, #view.supported_api_modes)
        assert.equal("openai_responses", view.supported_api_modes[1].id)

        local empty_view = Provider.admin_view(nil)
        assert.same({}, empty_view.providers)
        assert.same(Registry.supported_modes(), empty_view.supported_api_modes)

        assert.has_error(function() Provider.resolve(first, "missing") end)
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 128000 } } }
        })
        local resolved_first = Provider.resolve(first, "deepseek/fast")
        assert.equal("openai_responses", resolved_first.api_mode)
        assert.equal("fast", resolved_first.model)
        assert.equal("https://model.example/v1", resolved_first.base_url)
        assert.equal("fixture-key", resolved_first.api_key)
        assert.is_false(resolved_first.image_input)
        assert.equal(128000, resolved_first.context_window)
        assert.equal("medium", resolved_first.reasoning_effort)

        -- 含斜杠的远端模型 ID 正确切分回原始模型 ID。
        local resolved_slash = Provider.resolve(first, "proxy-a/openai/gpt-5", "high")
        assert.equal("openai/gpt-5", resolved_slash.model)
        assert.equal("https://proxy.example/v1", resolved_slash.base_url)
        assert.equal("proxy-key", resolved_slash.api_key)
        assert.is_true(resolved_slash.image_input)
        assert.equal(400000, resolved_slash.context_window)
        assert.equal("", resolved_slash.reasoning_effort)
    end)

    it("思考深度按供应商配置与归一化，并按固定阶梯自动对齐", function()
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 128000 } } }
        })
        local args = {
            providers = {
                {
                    id = "full",
                    name = "全档供应商",
                    api_mode = "openai_responses",
                    base_url = "https://full.example/v1",
                    api_key = "k1",
                    reasoning_efforts = { "max", "low", "high", "low", "medium", "xhigh" },
                    models = { { id = "m1", name = "M1" } },
                },
                {
                    id = "pair",
                    name = "两档供应商",
                    api_mode = "openai_responses",
                    base_url = "https://pair.example/v1",
                    api_key = "k2",
                    reasoning_efforts = { "high", "low" },
                    models = { { id = "m2", name = "M2" } },
                },
                {
                    id = "plain",
                    name = "无思考供应商",
                    api_mode = "openai_responses",
                    base_url = "https://plain.example/v1",
                    api_key = "k3",
                    reasoning_efforts = {},
                    models = { { id = "m3", name = "M3" } },
                },
            },
            default_model_id = "full/m1",
            permission_model_id = "",
        }
        local validated = assert(Provider.validate(args))
        assert.same({ "low", "medium", "high", "xhigh", "max" }, validated.providers[1].reasoning_efforts)
        assert.same({ "low", "high" }, validated.providers[2].reasoning_efforts)
        assert.same({}, validated.providers[3].reasoning_efforts)

        assert.equal("medium", Provider.resolve_reasoning_effort(validated, "full/m1", ""))
        assert.equal("max", Provider.resolve_reasoning_effort(validated, "full/m1", "max"))
        assert.equal("low", Provider.resolve_reasoning_effort(validated, "pair/m2", "medium"))
        assert.equal("high", Provider.resolve_reasoning_effort(validated, "pair/m2", "max"))
        assert.equal("", Provider.resolve_reasoning_effort(validated, "plain/m3", "high"))
        assert.equal("", Provider.resolve(validated, "full/m1", false).reasoning_effort)

        for _, bad in ipairs({ "high", 123, true, { "unknown" }, { "none" }, { 1 }, { a = "low" } }) do
            local invalid = form()
            invalid.providers[1].reasoning_efforts = bad
            assert.is_nil(Provider.validate(invalid))
        end
    end)

    it("拒绝未实现的 API 模式、非法地址、重复 ID 与越界配置", function()
        for _, mode in ipairs({ "", "unknown", "openai_chat", "anthropic", "gemini" }) do
            local args = form()
            args.providers[1].api_mode = mode
            local doc, err = Provider.validate(args)
            assert.is_nil(doc)
            assert.is_string(err)
        end

        for _, address in ipairs({
            "ftp://example", "https://a@b", "https://model/x?key=1", "https://model/#x",
            "http://", "http://host:65536", "http://bad host", "https://a\\b", string.rep("a", 2049),
        }) do
            local args = form()
            args.providers[1].base_url = address
            assert.is_nil(Provider.validate(args))
        end

        local cases = {
            function(a) a.providers = {} end,
            function(a) a.providers[1].id = "bad/slash" end,
            function(a) a.providers[1].name = "   " end,
            function(a) a.providers[1].models = {} end,
            function(a)
                a.providers[1].models = {
                    { id = "dup", name = "a" },
                    { id = "dup", name = "b" },
                }
            end,
            function(a) a.providers[1].models[1].image_input = "true" end,
            function(a) a.providers[1].models[1].context_window = 4000001 end,
            function(a) a.providers[1].api_key = "a\nb" end,
            function(a) a.default_model_id = "deepseek/unknown" end,
            function(a) a.permission_model_id = "deepseek/unknown" end,
        }
        for _, mutate in ipairs(cases) do
            local args = form()
            mutate(args)
            assert.is_nil(Provider.validate(args))
        end

        -- 重复供应商 ID 拒绝。
        local dup_provider = form()
        dup_provider.providers[2] = table.deep_copy(dup_provider.providers[1])
        assert.is_nil(Provider.validate(dup_provider))
    end)

    it("支持通过适配器拉取远端模型列表，校验地址变更留空密钥并对错误脱敏", function()
        local existing = assert(Provider.validate(form()))
        local captured_config
        local stub_result, stub_err
        scope = Scope.new({
            ["agent.llm.adapters.openai_responses"] = {
                list_models = function(cfg)
                    captured_config = cfg
                    return stub_result, stub_err
                end,
            },
        })

        -- 1. 已保存供应商地址未变时可留空 API Key 拉取。
        stub_result = {
            { id = "deepseek-chat", name = "DeepSeek Chat", context_window = 128000, image_input = false },
            { id = "deepseek-v4",   name = "DeepSeek V4",   context_window = 256000, image_input = true },
        }
        local models, err, invalid_param = Provider.fetch_models({
            provider_id = "deepseek",
            api_mode = "openai_responses",
            base_url = "https://model.example/v1/",
            api_key = "",
        }, existing)
        assert.is_nil(err)
        assert.is_false(invalid_param)
        assert.same(stub_result, models)
        assert.equal("https://model.example/v1", captured_config.base_url)
        assert.equal("fixture-key", captured_config.api_key)

        -- 2. 地址变更但留空 API Key 必须拒绝，绝不把旧密钥发往新地址。
        captured_config = nil
        local bad_models, bad_err, bad_invalid = Provider.fetch_models({
            provider_id = "deepseek",
            api_mode = "openai_responses",
            base_url = "https://evil.example/v1",
            api_key = "",
        }, existing)
        assert.is_nil(bad_models)
        assert.is_true(bad_invalid)
        assert.matches("API Key", bad_err)
        assert.is_nil(captured_config)

        -- 3. 未实现的 API 模式直接拒绝。
        local unsup, unsup_err, unsup_invalid = Provider.fetch_models({
            api_mode = "anthropic",
            base_url = "https://api.anthropic.com",
            api_key = "sk-ant-test",
        }, existing)
        assert.is_nil(unsup)
        assert.is_true(unsup_invalid)
        assert.matches("暂不支持", unsup_err)

        -- 4. 上游错误意外包含密钥时自动脱敏。
        stub_result, stub_err = nil, { message = "auth failed for key sk-super-secret-xyz" }
        local err_models, err_msg, err_invalid = Provider.fetch_models({
            api_mode = "openai_responses",
            base_url = "https://new.example/v1",
            api_key = "sk-super-secret-xyz",
        }, existing)
        assert.is_nil(err_models)
        assert.is_false(err_invalid)
        assert.is_nil(err_msg:find("sk-super-secret-xyz", 1, true))
    end)

    it("根据写入后的实际版本区分重复写、冲突与未确认（schema_version = 2）", function()
        local behavior, persisted, attempts
        scope = Scope.new({
            ["agent.session"] = {},
            ["log"] = {},
            ["agent.persistence"] = false,
            ["rpc"] = {
                call_timeout = function(_, _, cmd, _, ...)
                    if cmd == "find_one" then return error_code.succ, persisted end
                    attempts = attempts + 1
                    local doc = cmd == "insert" and (...) or select(2, ...)
                    if behavior == "committed" and attempts == 1 then persisted = doc end
                    if behavior == "committed" and attempts == 2 then return error_code.succ, 0 end
                    return error_code.timeout
                end,
            },
            ["skynet.crypt"] = { randomkey = function() return "new" end, hexencode = function(s) return s end },
        })
        local store = require("agent.persistence")
        behavior, attempts = "committed", 0
        assert.is_true(store.save_model_provider("", {}))
        assert.equal(2, persisted.schema_version)
        persisted = { revision = "other", schema_version = 2 }
        behavior, attempts = "conflict", 0
        assert.is_false(store.save_model_provider("", {}))
        assert.is_false(store.save_model_provider("old", {}))
        assert.has_error(function() store.save_model_provider("other", {}) end)
    end)

    it("校验子智能体专用模型与全局最大并发请求数（1–100），保存成功后同步叫号机上限", function()
        local args = form()
        args.subagent_model_id = "deepseek/review"
        args.max_concurrent_requests = 16
        local validated = assert(Provider.validate(args))
        assert.equal("deepseek/review", validated.subagent_model_id)
        assert.equal(16, validated.max_concurrent_requests)
        assert.equal(16, Provider.effective_max_concurrent_requests(validated))

        local view = Provider.admin_view(validated)
        assert.equal("deepseek/review", view.subagent_model_id)
        assert.equal(16, view.max_concurrent_requests)

        -- 留空 subagent_model_id 与 0/nil 并发上限均按默认值处理
        local default_args = form()
        default_args.subagent_model_id = ""
        default_args.max_concurrent_requests = 0
        local with_default = assert(Provider.validate(default_args))
        assert.equal("", with_default.subagent_model_id)
        assert.equal(10, with_default.max_concurrent_requests)
        assert.equal(10, Provider.admin_view(nil).max_concurrent_requests)
        assert.equal("", Provider.admin_view(nil).subagent_model_id)

        -- 越界与无效模型键直接拒绝
        local bad_subagent = form()
        bad_subagent.subagent_model_id = "deepseek/missing"
        assert.is_nil(Provider.validate(bad_subagent))
        for _, bad_limit in ipairs({ -1, 101, 2.5, "10" }) do
            local bad = form()
            bad.max_concurrent_requests = bad_limit
            assert.is_nil(Provider.validate(bad))
        end

        -- 管理员保存成功后向 .llm_limiter 同步并发上限；冲突或校验失败不调用
        local synced_limits = {}
        local save_ok = true
        scope = Scope.new({
            ["agent.handler"] = false,
            ["agent.persistence"] = {
                save_model_provider = function(_, doc)
                    if not save_ok then return false end
                    doc.revision = "rev-2"
                    return true
                end,
            },
            ["agent.llm.limiter"] = {
                set_limit = function(limit)
                    synced_limits[#synced_limits + 1] = limit
                    return true
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Handler = require("agent.handler")
        local fake_app = {
            identity = { user_id = "admin-1" },
            model_provider = { revision = "rev-1", providers = validated.providers },
        }

        local req = form()
        req.revision = "rev-1"
        req.subagent_model_id = "deepseek/review"
        req.max_concurrent_requests = 4
        local res = Handler.REQUEST.AgentModelProviderSetReq(fake_app, req, true)
        assert.equal(error_code.succ, res.ret)
        assert.same({ 4 }, synced_limits)
        assert.equal("deepseek/review", fake_app.model_provider.subagent_model_id)
        assert.equal(4, fake_app.model_provider.max_concurrent_requests)

        -- 版本冲突时不更新叫号机
        save_ok = false
        req.revision = "rev-2"
        req.max_concurrent_requests = 8
        local conflict_res = Handler.REQUEST.AgentModelProviderSetReq(fake_app, req, true)
        assert.equal(error_code.fail, conflict_res.ret)
        assert.same({ 4 }, synced_limits)
    end)

    it("校验任务监控模型与任务监控思考深度（空串关闭思考、固定模型强校验档位、跟随会话允许任意合法档位、兼容旧文档）", function()
        -- 1. 固定合法监控模型 + 支持的思考深度
        local args = form()
        args.providers[1].reasoning_efforts = { "low", "high" }
        args.monitor_model_id = "deepseek/review"
        args.monitor_reasoning_effort = "low"
        local validated = assert(Provider.validate(args))
        assert.equal("deepseek/review", validated.monitor_model_id)
        assert.equal("low", validated.monitor_reasoning_effort)
        local view = Provider.admin_view(validated)
        assert.equal("deepseek/review", view.monitor_model_id)
        assert.equal("low", view.monitor_reasoning_effort)

        -- 2. 固定监控模型 + 空思考深度（关闭思考）合法；不支持该档位必须拒绝
        args.monitor_reasoning_effort = ""
        assert.is_truthy(Provider.validate(args))
        args.monitor_reasoning_effort = "medium" -- deepseek 仅勾了 low/high
        local bad_doc, bad_err = Provider.validate(args)
        assert.is_nil(bad_doc)
        assert.matches("不支持该思考深度", bad_err)

        -- 3. 无效监控模型键或非法思考深度字符串必须拒绝
        local bad_model = form()
        bad_model.monitor_model_id = "deepseek/not-found"
        assert.is_nil(Provider.validate(bad_model))
        local bad_effort = form()
        bad_effort.monitor_reasoning_effort = "ultra"
        assert.is_nil(Provider.validate(bad_effort))

        -- 4. 跟随会话模型（monitor_model_id == ""）允许保存任意合法思考深度档位（运行期按目标模型自动对齐）
        local follow_args = form()
        follow_args.providers[1].reasoning_efforts = {} -- 即使某供应商不支持思考，跟随会话也可配置期望档位
        follow_args.monitor_model_id = ""
        follow_args.monitor_reasoning_effort = "low"
        local follow_doc = assert(Provider.validate(follow_args))
        assert.equal("", follow_doc.monitor_model_id)
        assert.equal("low", follow_doc.monitor_reasoning_effort)

        -- 5. 旧文档缺少监控字段或 nil 配置时，admin_view 兼容返回空串（跟随会话 + 关闭思考）
        assert.equal("", Provider.admin_view(nil).monitor_model_id)
        assert.equal("", Provider.admin_view(nil).monitor_reasoning_effort)
        local legacy = table.deep_copy(validated)
        legacy.monitor_model_id = nil
        legacy.monitor_reasoning_effort = nil
        assert.equal("", Provider.admin_view(legacy).monitor_model_id)
        assert.equal("", Provider.admin_view(legacy).monitor_reasoning_effort)
    end)
end)
