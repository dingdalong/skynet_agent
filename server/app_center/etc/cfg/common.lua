local loader = require("platform.config")
local defaults = loader.defaults()

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18081,
    peers = {
        center = "127.0.0.1:18081",
        gateway = "127.0.0.1:18082",
        sandbox_manager = "127.0.0.1:18092",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".app_center"] = {
            commands = {
                directory = true,
                sandbox_policies = true,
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
    core_namespace = nil,
    apps_namespace = nil,
    sandbox_manager_addr = "127.0.0.1:18091",
    deployer = "./deploy/k8s_deployer.lua",
    crane_insecure = false,
    crane_platform = nil,
    app_storage_class = nil,
    app_volume_access_mode = "ReadWriteOnce",
    app_volume_size = "10Gi",
    platform_apps = {},
}

return defaults
