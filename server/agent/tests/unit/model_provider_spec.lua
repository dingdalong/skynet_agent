local Provider = require("agent.model_provider")
local Scope = require("testkit.modules")
local error_code = require("error_code")

local function form()
    return {
        base_url = "HTTPS://MODEL.EXAMPLE:443/v1/",
        api_key = "fixture-key",
        models = { { id = "fast", name = "快速" }, { id = "review", name = "复核" } },
        default_model_id = "fast",
        permission_model_id = "review"
    }
end

describe("Agent 模型服务", function()
    local scope
    after_each(function()
        if scope then
            scope:restore(); scope = nil
        end
    end)

    it("绑定规范化的地址与密钥，管理视图只显示配置状态", function()
        local args = form()
        local first = assert(Provider.validate(args))
        assert.equal("https://model.example/v1", first.base_url)
        args.base_url, args.api_key = "https://model.example/v1", ""
        assert.equal(first.api_key, assert(Provider.validate(args, first)).api_key)
        assert.is_nil(Provider.validate(args))
        args.base_url = args.base_url .. "/other"
        assert.is_nil(Provider.validate(args, first))
        first.models[1].internal = "private metadata"
        assert.same({
            { id = "fast", name = "快速", image_input = false, context_window = 0, reasoning_efforts = {} },
            { id = "review", name = "复核", image_input = false, context_window = 0, reasoning_efforts = {} },
        }, Provider.public(first))
        assert.same({}, Provider.public(nil))
        local view = Provider.admin_view(first)
        assert.same(Provider.public(first), view.models)
        assert.is_nil(view.api_key)
        assert.is_true(view.api_key_configured)
        assert.is_false(Provider.admin_view(nil).api_key_configured)
        assert.has_error(function() Provider.resolve(first, "missing") end)
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 128000 } } }
        })
        local resolved = Provider.resolve(first, "fast")
        assert.is_false(resolved.image_input)
        assert.equal(128000, resolved.context_window)
    end)

    it("支持校验与透传模型的 image_input 开关，缺省为 false 且拒绝非布尔值", function()
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 128000 } } }
        })
        local args = form()
        args.models = {
            { id = "fast", name = "快速" },
            { id = "review", name = "复核", image_input = true },
        }
        local validated = assert(Provider.validate(args))
        assert.same({
            { id = "fast", name = "快速", image_input = false, context_window = 0, reasoning_efforts = {} },
            { id = "review", name = "复核", image_input = true, context_window = 0, reasoning_efforts = {} },
        }, validated.models)
        assert.same(validated.models, Provider.public(validated))
        assert.same(validated.models, Provider.admin_view(validated).models)
        assert.is_false(Provider.resolve(validated, "fast").image_input)
        assert.is_true(Provider.resolve(validated, "review").image_input)

        for _, bad in ipairs({ "true", 1, 0, {} }) do
            local invalid = form()
            invalid.models[1].image_input = bad
            assert.is_nil(Provider.validate(invalid))
        end
    end)

    it("支持校验与透传模型的 context_window，兼容存量无该字段记录并回退默认窗口", function()
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 200000 } } }
        })
        local args = form()
        args.permission_model_id = ""
        args.models = {
            { id = "fast", name = "快速" },
            { id = "zero", name = "默认", context_window = 0 },
            { id = "large", name = "大窗口", context_window = 400000 },
        }
        local validated = assert(Provider.validate(args))
        assert.same({
            { id = "fast", name = "快速", image_input = false, context_window = 0, reasoning_efforts = {} },
            { id = "zero", name = "默认", image_input = false, context_window = 0, reasoning_efforts = {} },
            { id = "large", name = "大窗口", image_input = false, context_window = 400000, reasoning_efforts = {} },
        }, validated.models)
        assert.same(validated.models, Provider.public(validated))
        assert.equal(200000, Provider.resolve(validated, "fast").context_window)
        assert.equal(200000, Provider.resolve(validated, "zero").context_window)
        assert.equal(400000, Provider.resolve(validated, "large").context_window)

        -- 兼容存量 MongoDB 中无 context_window 与 reasoning_efforts 字段的记录（默认 5 档思考深度）。
        local legacy = {
            base_url = "https://model.example/v1",
            api_key = "fixture-key",
            models = { { id = "fast", name = "快速", image_input = false } },
            default_model_id = "fast",
            permission_model_id = "",
            revision = "rev-legacy",
        }
        assert.same({
            {
                id = "fast",
                name = "快速",
                image_input = false,
                context_window = 0,
                reasoning_efforts = { "low", "medium", "high", "xhigh", "max" },
            },
        }, Provider.public(legacy))
        assert.equal(200000, Provider.resolve(legacy, "fast").context_window)
        assert.equal("medium", Provider.resolve(legacy, "fast").reasoning_effort)
        assert.equal("", Provider.resolve(legacy, "fast", false).reasoning_effort)

        for _, bad in ipairs({ -1, 1.5, 4000001, "128000", true, {} }) do
            local invalid = form()
            invalid.models[1].context_window = bad
            assert.is_nil(Provider.validate(invalid))
        end
    end)

    it("支持按模型配置与校验 5 档思考深度，并按固定阶梯自动对齐", function()
        scope = Scope.new({
            ["etc.cfg"] = { agent = { llm = { request_timeout_ticks = 12000, default_context_window = 128000 } } }
        })
        local args = form()
        args.permission_model_id = ""
        args.models = {
            { id = "full", name = "全档", reasoning_efforts = { "max", "low", "high", "low", "medium", "xhigh" } },
            { id = "pair", name = "两档", reasoning_efforts = { "high", "low" } },
            { id = "high_only", name = "高档", reasoning_efforts = { "xhigh", "high" } },
            { id = "plain", name = "普通", reasoning_efforts = {} },
        }
        args.default_model_id = "full"
        local validated = assert(Provider.validate(args))
        assert.same({ "low", "medium", "high", "xhigh", "max" }, validated.models[1].reasoning_efforts)
        assert.same({ "low", "high" }, validated.models[2].reasoning_efforts)
        assert.same({ "high", "xhigh" }, validated.models[3].reasoning_efforts)
        assert.same({}, validated.models[4].reasoning_efforts)

        -- 精确匹配、默认取 medium、等距取较低档、不支持返回空串。
        assert.equal("medium", Provider.resolve_reasoning_effort(validated, "full", ""))
        assert.equal("max", Provider.resolve_reasoning_effort(validated, "full", "max"))
        assert.equal("low", Provider.resolve_reasoning_effort(validated, "pair", "medium"))
        assert.equal("high", Provider.resolve_reasoning_effort(validated, "pair", "max"))
        assert.equal("high", Provider.resolve_reasoning_effort(validated, "high_only", ""))
        assert.equal("xhigh", Provider.resolve_reasoning_effort(validated, "high_only", "max"))
        assert.equal("", Provider.resolve_reasoning_effort(validated, "plain", "high"))
        assert.equal("max", Provider.resolve(validated, "full", "max").reasoning_effort)
        assert.equal("", Provider.resolve(validated, "plain", "high").reasoning_effort)
        assert.equal("", Provider.resolve(validated, "full", false).reasoning_effort)

        for _, bad in ipairs({ "high", 123, true, { "unknown" }, { "none" }, { 1 }, { a = "low" } }) do
            local invalid = form()
            invalid.models[1].reasoning_efforts = bad
            assert.is_nil(Provider.validate(invalid))
        end
    end)

    it("拒绝不可用的地址、模型清单和越界的模型选择", function()
        for _, address in ipairs({ "ftp://example", "https://a@b", "https://model/x?key=1", "https://model/#x",
            "http://", "http://host:65536", "http://bad host", "https://a\\b", string.rep("a", 2049) }) do
            local args = form()
            args.base_url = address
            assert.is_nil(Provider.validate(args))
        end
        for _, change in ipairs({
            { models = {} }, { models = { { id = "fast", name = "a" }, { id = "fast", name = "b" } } },
            { models = { { id = string.rep("i", 257), name = "fast" } } },
            { models = { { id = "fast", name = string.rep("名", 43) } } },
            { default_model_id = "unknown" }, { permission_model_id = "unknown" }, { api_key = "a\nb" },
        }) do
            local args = form()
            for field, value in pairs(change) do args[field] = value end
            assert.is_nil(Provider.validate(args))
        end
        local args = form()
        for i = 3, 33 do args.models[i] = { id = tostring(i), name = tostring(i) } end
        assert.is_nil(Provider.validate(args))
    end)

    it("根据写入后的实际版本区分重复写、冲突与未确认", function()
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
                end
            },
            ["skynet.crypt"] = { randomkey = function() return "new" end, hexencode = function(s) return s end },
        })
        local store = require("agent.persistence")
        behavior, attempts = "committed", 0
        assert.is_true(store.save_model_provider("", {}))
        persisted = { revision = "other", schema_version = 1 }
        behavior, attempts = "conflict", 0
        assert.is_false(store.save_model_provider("", {}))
        assert.is_false(store.save_model_provider("old", {}))
        assert.has_error(function() store.save_model_provider("other", {}) end)
    end)
end)
