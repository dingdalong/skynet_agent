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

    it("Nodes.application 拒绝非法 slot 与非法应用 ID", function()
        assert.error_matches(function()
            Nodes.application("foo", "127.0.0.1:18090", false, "TEST")
        end, "应用槽位无效")
        assert.error_matches(function()
            Nodes.application("foo", "127.0.0.1:18090", false, false)
        end, "应用槽位无效")
        assert.error_matches(function()
            Nodes.application("Bad_App", "127.0.0.1:18090", false, "prod")
        end, "应用 ID 无效")
    end)

    it("Nodes.key 只读加载 64 位十六进制密钥（去末尾换行），拒绝缺失或非法密钥", function()
        local tmp = os.tmpname()
        finally(function() os.remove(tmp) end)
        local cfg = require("etc.cfg")
        cfg.cluster.key_file = tmp

        local valid_hex = string.rep("a1", 32)
        do
            local f <close> = assert(io.open(tmp, "wb"))
            assert(f:write(valid_hex .. "\r\n"))
        end
        assert.are.equal(valid_hex, Nodes.key())

        -- 含非十六进制字符（如 63 字节加非法字符）必须拒绝
        do
            local f <close> = assert(io.open(tmp, "wb"))
            assert(f:write(string.rep("z", 64) .. "\n"))
        end
        assert.error_matches(function() Nodes.key() end, "集群凭据无效")

        -- 长度不足 64 位必须拒绝
        do
            local f <close> = assert(io.open(tmp, "wb"))
            assert(f:write(string.rep("a", 63) .. "\n"))
        end
        assert.error_matches(function() Nodes.key() end, "集群凭据无效")

        -- 缺失文件必须拒绝且不自动创建
        os.remove(tmp)
        assert.error_matches(function() Nodes.key() end, "缺少集群凭据")
        assert.is_nil(io.open(tmp, "r"))
    end)
end)
