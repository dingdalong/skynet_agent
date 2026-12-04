local Scope = require("testkit.modules")

describe("main", function()
    local scope, startup, instance, calls, events, config
    before_each(function()
        startup, calls, events = nil, {}, {}
        config = {
            cluster = { port = 18082 },
            database = { service = "database" },
            protocol = { agent_gateway_schema_dir = "schema" },
            agent_gateway = { instance = { client = 2, logind = 1, websocket = 3 } },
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

    it("网关加载平台账号协议并按依赖启动服务", function()
        startup(instance)
        assert.same({ { "launch", "database" }, { "schema", "schema", "gateway.proto" },
            { "launch", "user_manager" }, { "launch", "app_routes" },
            { "launch", "client" }, { "launch", "logind" },
            { "launch", "websocket" }, { "launch", "gateway" } }, events)
        assert.same({
            { name = "database",     count = 1, registered_name = ".database" },
            { name = "user_manager", count = 1, registered_name = ".user_manager" },
            { name = "app_routes",   count = 1, registered_name = ".app_routes" },
            { name = "client",       count = 2 },
            { name = "logind",       count = 1, params = { client_services = { 14, 15 } } },
            { name = "websocket",    count = 3 },
            {
                name = "gateway",
                count = 1,
                params = { loginds = { 16 }, websockets = { 17, 18, 19 } },
                registered_name = ".gateway"
            },
        }, calls)
    end)
    it("服务数量由 main 的业务配置决定，包括空服务池", function()
        config.agent_gateway.instance = { client = 0, logind = 2, websocket = 0 }
        startup(instance)
        assert.same({
            { name = "database",     count = 1, registered_name = ".database" },
            { name = "user_manager", count = 1, registered_name = ".user_manager" },
            { name = "app_routes",   count = 1, registered_name = ".app_routes" },
            { name = "client",       count = 0 },
            { name = "logind",       count = 2, params = { client_services = {} } },
            { name = "websocket",    count = 0 },
            {
                name = "gateway",
                count = 1,
                params = { loginds = { 14, 15 }, websockets = {} },
                registered_name = ".gateway"
            },
        }, calls)
    end)
    it("业务 schema 加载异常交由节点启动流程处理", function()
        package.loaded["helper.protobuf"].load = function() error("schema failed", 0) end
        assert.has_error(function() startup(instance) end, "schema failed")
    end)
end)
