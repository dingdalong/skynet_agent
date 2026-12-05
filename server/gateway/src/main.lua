local node = require("node")
local protobuf = require("helper.protobuf")

node.init(function(instance)
    local config = require("etc.cfg")
    instance:launch((config.database and config.database.service) or "database", 1, nil, ".database")
    protobuf.load(config.protocol.agent_gateway_schema_dir, "gateway.proto")
    instance:launch("user_manager", 1, nil, ".user_manager")
    local count = config.agent_gateway.instance
    require("network.nodes").open(config.cluster.port)
    instance:launch("router", 1, nil, ".router")
    local websockets = instance:launch("websocket", count.websocket)
    instance:launch("gateway", 1, { websockets = websockets }, ".gateway")
end)
