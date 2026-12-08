local node = require("node")

node.init(function(instance)
    local config = require("etc.cfg")
    require("network.nodes").open(config.cluster.port)
    instance:launch("sandbox_manager", 1, nil, ".sandbox_manager")
end)
