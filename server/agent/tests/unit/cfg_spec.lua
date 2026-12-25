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
        assert.are.equal(1800000, cfg.agent.tools.background_timeout_ms)
        assert.are.equal(5, cfg.agent.tasks.max_active_tasks)
        assert.are.equal(3, cfg.agent.tasks.max_background_commands)
        assert.are.equal(20, cfg.agent.tasks.subagent_max_steps)
        assert.are.equal(128000, cfg.agent.llm.default_context_window)
        assert.are.equal(10, cfg.agent.llm.max_concurrent_requests)
        assert.are.equal(1000, cfg.agent.llm.retry_base_delay_ms)
        assert.are.equal(60000, cfg.agent.llm.retry_max_delay_ms)
        assert.are.equal(900000, cfg.agent.llm.retry_after_max_ms)
        assert.are.equal(30000, cfg.agent.llm.paid_failure_threshold_ms)
        assert.are.equal(1, cfg.agent.llm.paid_max_retries)
        assert.are.equal(0, cfg.agent.llm.retry_max_elapsed_ms)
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
            loader.build(common, { agent = { tools = { timeout_ms = 60000, background_timeout_ms = 30000 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { permission = { timeout_ticks = 0 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { tasks = { max_active_tasks = 2, max_background_commands = 3 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { default_context_window = 0 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { default_context_window = 4000001 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { max_concurrent_requests = 0 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { max_concurrent_requests = 101 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { max_concurrent_requests = 2.5 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { retry_base_delay_ms = 5000, retry_max_delay_ms = 2000 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { paid_max_retries = 3 } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { llm = { paid_failure_threshold_ms = 500 } } }, schema)
        end)
        local custom = loader.build(common, {
            application = { id = "custom-agent" },
            agent = {
                tools = { sandbox_addr = "127.0.0.1:28091", sandbox_token = "tok-123" },
                llm = { default_context_window = 200000, max_concurrent_requests = 24 },
            },
        }, schema)
        assert.are.equal("127.0.0.1:28091", custom.agent.tools.sandbox_addr)
        assert.are.equal("tok-123", custom.agent.tools.sandbox_token)
        assert.are.equal("custom-agent", custom.agent.tools.app_id)
        assert.are.equal(200000, custom.agent.llm.default_context_window)
        assert.are.equal(24, custom.agent.llm.max_concurrent_requests)
    end)
end)
