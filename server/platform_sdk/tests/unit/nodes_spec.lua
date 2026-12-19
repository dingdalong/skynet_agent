local Scope = require("testkit.modules")

describe("platform.nodes 集群节点命名隔离", function()
    local scope, Nodes, reloaded, proxies

    before_each(function()
        reloaded, proxies = {}, {}
        scope = Scope.new({
            ["platform.nodes"] = false,
            skynet = {
                uniqueservice = function() return 10 end,
                call = function() return 11 end,
            },
            ["skynet.crypt"] = {},
            ["network.nodes"] = {},
            ["skynet.cluster"] = {
                reload = function(cfg)
                    reloaded[#reloaded + 1] = cfg
                end,
                proxy = function(node, service)
                    proxies[#proxies + 1] = { node = node, service = service }
                    return #proxies
                end,
            },
            ["etc.cfg"] = {
                cluster = { auth = "allowlist" },
            },
        })
        Nodes = require("platform.nodes")
    end)

    after_each(function()
        scope:restore()
    end)

    it("正式槽 test-foo 与测试槽 foo 的内部集群节点名绝不冲突", function()
        Nodes.application("test-foo", "127.0.0.1:18090", false, "prod")
        Nodes.application("foo", "127.0.0.1:18091", false, "test")
        assert.are.equal("app_prod_test-foo", proxies[1].node)
        assert.are.equal("app_test_foo", proxies[2].node)
        assert.are_not.equal(proxies[1].node, proxies[2].node)
        assert.are.equal("127.0.0.1:18090", reloaded[1]["app_prod_test-foo"])
        assert.are.equal("127.0.0.1:18091", reloaded[2]["app_test_foo"])
    end)
end)
