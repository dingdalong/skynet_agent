local Scope = require("testkit.modules")
local loader = require("platform.config")
local schema = require("etc.cfg.schema")

describe("agent 配置校验", function()
    local scope, common

    before_each(function()
        scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                    if key == "start" then return "test" end
                end,
            },
            ["etc.cfg"] = false,
            ["etc.cfg.common"] = false,
        })
        common = require("etc.cfg.common")
    end)

    after_each(function()
        scope:restore()
    end)

    it("默认配置加载并通过 schema 校验，包含沙盒与云端存储默认参数", function()
        local cfg = loader.build(common, { runtime = { debug_console_port = 18005 } }, schema)
        assert.are.equal("127.0.0.1:18091", cfg.agent.tools.sandbox_addr)
        assert.are.equal("workspace", cfg.agent.tools.sandbox_template)
        assert.are.equal("agent", cfg.agent.tools.app_id)
        assert.are.equal(10240, cfg.agent.storage_limit_mib)
        assert.are.equal(128000, cfg.agent.llm.default_context_window)
    end)

    it("拒绝无效存储上限、无效沙盒地址、空令牌和无效权限超时", function()
        assert.has_error(function()
            loader.build(common, { agent = { storage_limit_mib = 0 } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { tools = { sandbox_addr = "" } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { tools = { sandbox_addr = "not-an-endpoint" } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { tools = { sandbox_token = "" } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { permission = { timeout_ticks = 0 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { default_context_window = 0 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { default_context_window = 4000001 } } }, schema)
        end)
        local custom = loader.build(common, {
            application = { id = "custom-agent" },
            agent = {
                tools = { sandbox_addr = "127.0.0.1:28091", sandbox_token = "tok-123" },
                llm = { default_context_window = 200000 },
            },
        }, schema)
        assert.are.equal("127.0.0.1:28091", custom.agent.tools.sandbox_addr)
        assert.are.equal("tok-123", custom.agent.tools.sandbox_token)
        assert.are.equal("custom-agent", custom.agent.tools.app_id)
        assert.are.equal(200000, custom.agent.llm.default_context_window)
    end)
end)
