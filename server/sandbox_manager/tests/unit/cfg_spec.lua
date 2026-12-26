local Scope = require("testkit.modules")
local loader = require("platform.config")
local schema = require("etc.cfg.schema")

describe("sandbox_manager 配置校验", function()
    local scope, common

    before_each(function()
        scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                    if key == "base_root" then return "../skynet_base/" end
                    if key == "skynet_root" then return "../skynet_base/3rd/skynet/" end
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

    it("默认配置加载并通过校验，且默认派生 apps_namespace", function()
        local cfg = loader.build(common, {}, schema)
        assert.are.equal("127.0.0.1", cfg.sandbox_manager.listen_host)
        assert.are.equal(18091, cfg.sandbox_manager.port)
        assert.are.equal("127.0.0.1", cfg.cluster.bind_host)
        assert.are.equal(18092, cfg.cluster.port)
        assert.are.equal("127.0.0.1:18081", cfg.cluster.peers.center)
        assert.are.equal("skynet-agent", cfg.sandbox_manager.project)
        assert.are.equal("skynet-agent-apps", cfg.sandbox_manager.apps_namespace)
    end)

    it("支持通过 CLUSTER_BIND_HOST、APP_CENTER_ADDR、APPS_NAMESPACE 与 POD_IP 覆盖配置", function()
        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "CLUSTER_BIND_HOST" then return "0.0.0.0" end
            if name == "APP_CENTER_ADDR" then return "app-center.demo-core.svc:18081" end
            if name == "APPS_NAMESPACE" then return "demo-apps" end
            if name == "POD_IP" then return "10.42.0.21" end
            if name == "SANDBOX_MANAGER_LISTEN_HOST" then return "10.42.0.21" end
            return nil
        end
        local cfg = loader.build(common, {}, schema, schema.env(loader))
        assert.are.equal("0.0.0.0", cfg.cluster.bind_host)
        assert.are.equal("app-center.demo-core.svc:18081", cfg.cluster.peers.center)
        assert.are.equal("demo-apps", cfg.sandbox_manager.apps_namespace)
        assert.are.equal("10.42.0.21", cfg.sandbox_manager.listen_host)
    end)

    it("仅修改 APP_PROJECT 不设 APPS_NAMESPACE 时自动派生 apps_namespace", function()
        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "APP_PROJECT" then return "my_demo" end
            return nil
        end
        local cfg = loader.build(common, {}, schema, schema.env(loader))
        assert.are.equal("my_demo", cfg.sandbox_manager.project)
        assert.are.equal("my-demo-apps", cfg.sandbox_manager.apps_namespace)
    end)

    it("拒绝非法监听地址、非法端口、非法项目名和非法命名空间", function()
        assert.error_matches(function()
            loader.build(common, { sandbox_manager = { listen_host = "192.168.1.9" } }, schema)
        end, "监听地址无效")
        assert.has_error(function()
            loader.build(common, { sandbox_manager = { port = 0 } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { sandbox_manager = { project = "../bad" } }, schema)
        end)
        assert.error_matches(function()
            loader.build(common, { sandbox_manager = { apps_namespace = "Bad_NS" } }, schema)
        end, "apps_namespace")
    end)
end)
