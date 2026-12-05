local Scope = require("testkit.modules")
local loader = require("config.loader")
local schema = require("etc.cfg.schema")

describe("gateway 配置校验", function()
    local scope, common

    before_each(function()
        scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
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
        local cfg = loader.build(common, { runtime = { debug_console_port = 18002 } }, schema)
        assert.are.equal("/tmp", cfg.runtime.control_dir)
        assert.are.equal(18002, cfg.runtime.debug_console_port)
        assert.are.equal("database", cfg.database.service)
        assert.are.equal(18082, cfg.cluster.port)
        assert.are.equal(18787, cfg.agent_gateway.socket.port)
        assert.are.equal(cfg.worker_thread, cfg.agent_gateway.instance.client)
        assert.are.equal(cfg.worker_thread, cfg.agent_gateway.instance.logind)
        assert.are.equal(cfg.worker_thread, cfg.agent_gateway.instance.websocket)
    end)

    it("拒绝无效的网关 socket 和实例池配置", function()
        assert.has_error(function()
            loader.build(common, { agent_gateway = { socket = { path = "agent" } } }, schema)
        end, "服务器配置 agent_gateway.socket.path 必须以 / 开头")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { instance = { client = 0 } } }, schema)
        end, "服务器配置 agent_gateway.instance.client 必须是 1 到 32 的整数")
    end)
end)
