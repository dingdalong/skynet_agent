local loader = require("config.loader")
local defaults = loader.defaults()

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    port = 18082,
    peers = {
        center = "127.0.0.1:18081",
        gateway = "127.0.0.1:18082",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".app_routes"] = {
            commands = { update = true, publish = true },
        },
    },
}
defaults.agent_gateway = {
    socket = {
        max_message_bytes = 4194304,
        port = 18787,
        host = "127.0.0.1",
        path = "/agent",
    },
    login_timeout_ticks = 1000,
}

return defaults
