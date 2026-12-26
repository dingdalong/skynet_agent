local loader = require("platform.config")
local defaults = loader.defaults()

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18082,
    peers = {
        center = "127.0.0.1:18081",
        gateway = "127.0.0.1:18082",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".gateway"] = {
            commands = {
                update = true,
                publish_batch = true,
                grant_app_admin = true,
                revoke_all_app_admins = true,
                check_app_admin = true,
                issue_test_ticket = true,
            },
        },
    },
}
defaults.agent_gateway = {
    socket = {
        port = 18787,
        host = "127.0.0.1",
        path = "/agent",
    },
    handshake_timeout_ticks = 1000,
    ping_interval_ticks = 2500,
    pong_timeout_ticks = 6000,
}

return defaults
