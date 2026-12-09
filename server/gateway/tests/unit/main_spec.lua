local Scope = require("testkit.modules")

describe("main", function()
    local scope, startup, instance, calls, events, config
    before_each(function()
        startup, calls, events = nil, {}, {}
        config = {
            cluster = { auth = "allowlist", port = 18082 },
            database = { service = "database" },
            protocol = { agent_gateway_schema_dir = "schema" },
        }
        scope = Scope.new({
            ["network.nodes"] = { open = function(port) assert.are.equal(18082, port) end },
            node = { init = function(callback) startup = callback end },
            ["helper.protobuf"] = { load = function(path, entry) events[#events + 1] = { "schema", path, entry } end },
            ["etc.cfg"] = config,
        })
        local next_address = 10
        instance = {
            launch = function(_, name, count, params, registered_name)
                events[#events + 1] = { "launch", name }
                calls[#calls + 1] = { name = name, count = count, params = params, registered_name = registered_name }
                local addresses = {}
                for index = 1, count do
                    next_address = next_address + 1
                    addresses[index] = next_address
                end
                return addresses
            end
        }
        dofile("src/main.lua")
    end)
    after_each(function() scope:restore() end)

    it("网关加载平台账号协议并按依赖启动精简后的 3 个单实例服务", function()
        startup(instance)
        assert.same({
            { "launch", "database" },
            { "schema", "schema",  "gateway.proto" },
            { "launch", "scrypt" },
            { "launch", "gateway" },
        }, events)
        assert.same({
            { name = "database", count = 1, registered_name = ".database" },
            { name = "scrypt",   count = 1, registered_name = ".scrypt" },
            { name = "gateway",  count = 1, registered_name = ".gateway" },
        }, calls)
    end)

    it("业务 schema 加载异常交由节点启动流程处理", function()
        package.loaded["helper.protobuf"].load = function() error("schema failed", 0) end
        assert.has_error(function() startup(instance) end, "schema failed")
    end)
end)
