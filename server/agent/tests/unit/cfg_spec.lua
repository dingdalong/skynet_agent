local Scope = require("testkit.modules")
local loader = require("config.loader")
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

    it("默认配置加载并通过 schema 校验", function()
        local cfg = loader.build(common, { runtime = { debug_console_port = 18005 } }, schema)
        assert.are.equal("/run/skynet-project/broker.sock", cfg.agent.tools.broker_socket)
        assert.are.equal(10240, cfg.agent.storage_limit_mib)
    end)

    it("拒绝无效存储上限、空执行器 socket 和无效权限超时", function()
        assert.has_error(function()
            loader.build(common, { agent = { storage_limit_mib = 0 } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { tools = { broker_socket = "" } } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { permission = { timeout_ticks = 0 } } }, schema)
        end)
        for _, bad_ports in ipairs({ "", "80,", "abc", "0", "70000", "53,18083" }) do
            assert.has_error(function()
                loader.build(common, { agent = { tools = { tcp_ports = bad_ports } } }, schema)
            end)
        end
        local ok_cfg = loader.build(common, { agent = { tools = { tcp_ports = "53,80,443,8080" } } }, schema)
        assert.are.equal("53,80,443,8080", ok_cfg.agent.tools.tcp_ports)
        assert.are.equal("18000,18081,18082,18083", ok_cfg.agent.tools.blocked_tcp_ports)

        assert.has_error(function()
            loader.build(common, {
                agent = { tools = { blocked_tcp_ports = "18000,28081,28082,28083", tcp_ports = "53,80,28083" } },
            }, schema)
        end)
        local custom_cfg = loader.build(common, {
            agent = { tools = { blocked_tcp_ports = "18000,28081,28082,28083", tcp_ports = "53,80,18083" } },
        }, schema)
        assert.are.equal("18000,28081,28082,28083", custom_cfg.agent.tools.blocked_tcp_ports)
        assert.are.equal("53,80,18083", custom_cfg.agent.tools.tcp_ports)
    end)
end)
