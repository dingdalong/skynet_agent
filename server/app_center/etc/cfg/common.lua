local loader = require("config.loader")
local defaults = loader.defaults()

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    port = 18081,
    peers = {
        center = "127.0.0.1:18081",
        gateway = "127.0.0.1:18082",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".app_center"] = {
            commands = {
                directory = true,
                register = true,
                submit = true,
                request = true,
            },
        },
    },
}
defaults.app_center = {
    user_authdb = "app_credentials",
    client_package_root = "/client-packages",
    client_package_timeout_ticks = 4500,
    project = "skynet-agent",
    manifest_root = "/manifests",
    app_environment = {},
}

return defaults
