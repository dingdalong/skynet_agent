local node = require("node")

node.init(function(instance)
    local config = require("etc.cfg")
    require("network.nodes").open(config.cluster.port)
    instance:launch("app_builder", 1, nil, ".app_builder")
end)
