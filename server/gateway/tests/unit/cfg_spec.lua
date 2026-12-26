local Scope = require("testkit.modules")
local loader = require("platform.config")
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
        assert.are.equal("127.0.0.1", cfg.cluster.bind_host)
        assert.are.equal(18082, cfg.cluster.port)
        assert.are.equal(18787, cfg.agent_gateway.socket.port)
        assert.are.equal(1000, cfg.agent_gateway.handshake_timeout_ticks)
        assert.are.equal(2500, cfg.agent_gateway.ping_interval_ticks)
        assert.are.equal(6000, cfg.agent_gateway.pong_timeout_ticks)
        assert.is_true(cfg.cluster.exposed[".gateway"].commands.update)
        assert.is_true(cfg.cluster.exposed[".gateway"].commands.publish_batch)
    end)

    it("支持通过 CLUSTER_BIND_HOST 与完整集群地址环境变量覆盖默认回环配置", function()
        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "CLUSTER_BIND_HOST" then return "0.0.0.0" end
            if name == "APP_CENTER_ADDR" then return "app-center.demo-core.svc:18081" end
            if name == "GATEWAY_CLUSTER_ADDR" then return "gateway.demo-core.svc:18082" end
            if name == "POD_IP" then return "10.42.0.15" end
            if name == "GATEWAY_HOST" then return "10.42.0.15" end
            return nil
        end
        local cfg = loader.build(common, {}, schema, schema.env(loader))
        assert.are.equal("0.0.0.0", cfg.cluster.bind_host)
        assert.are.equal("app-center.demo-core.svc:18081", cfg.cluster.peers.center)
        assert.are.equal("gateway.demo-core.svc:18082", cfg.cluster.peers.gateway)
        assert.are.equal("10.42.0.15", cfg.agent_gateway.pod_ip)
        assert.are.equal("10.42.0.15", cfg.agent_gateway.socket.host)
    end)

    it("拒绝无效的网关 socket、监听地址、通配 pod_ip 和握手超时配置", function()
        assert.has_error(function()
            loader.build(common, { agent_gateway = { socket = { path = "agent" } } }, schema)
        end, "服务器配置 agent_gateway.socket.path 必须以 / 开头")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { handshake_timeout_ticks = 0 } }, schema)
        end, "服务器配置 agent_gateway.handshake_timeout_ticks 必须是 大于等于 1 的整数")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { socket = { host = "0.0.0.0" } } }, schema)
        end, "明文 Gateway 只允许监听回环地址或注入的 POD_IP")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { pod_ip = "0.0.0.0", socket = { host = "0.0.0.0" } } }, schema)
        end, "服务器配置 agent_gateway.pod_ip 不能是通配地址")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { pod_ip = "::", socket = { host = "::" } } }, schema)
        end, "服务器配置 agent_gateway.pod_ip 不能是通配地址")
    end)

    it("校验 WebSocket 心跳间隔与超时配置（允许 0 关闭，开启时超时须大于间隔）", function()
        local disabled = loader.build(common, { agent_gateway = { ping_interval_ticks = 0 } }, schema)
        assert.are.equal(0, disabled.agent_gateway.ping_interval_ticks)
        assert.are.equal(6000, disabled.agent_gateway.pong_timeout_ticks)

        assert.has_error(function()
            loader.build(common, { agent_gateway = { ping_interval_ticks = -1 } }, schema)
        end, "服务器配置 agent_gateway.ping_interval_ticks 必须是 大于等于 0 的整数")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { ping_interval_ticks = 1.5 } }, schema)
        end, "服务器配置 agent_gateway.ping_interval_ticks 必须是 大于等于 0 的整数")
        assert.has_error(function()
            loader.build(common, { agent_gateway = { pong_timeout_ticks = 0 } }, schema)
        end, "服务器配置 agent_gateway.pong_timeout_ticks 必须是 大于等于 1 的整数")
        assert.has_error(function()
            loader.build(common, {
                agent_gateway = { ping_interval_ticks = 2500, pong_timeout_ticks = 2500 },
            }, schema)
        end, "服务器配置 agent_gateway.pong_timeout_ticks 必须大于 ping_interval_ticks")
        assert.has_error(function()
            loader.build(common, {
                agent_gateway = { ping_interval_ticks = 3000, pong_timeout_ticks = 2000 },
            }, schema)
        end, "服务器配置 agent_gateway.pong_timeout_ticks 必须大于 ping_interval_ticks")
    end)
end)
