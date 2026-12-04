local loader = require("config.loader")
local app_environment = require("app_environment")
local defaults = loader.defaults()

local center_port = os.getenv("APP_CENTER_PORT") or "18081"
local gateway_cluster_port = os.getenv("GATEWAY_CLUSTER_PORT") or "18082"

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    port = tonumber(center_port),
    peers = {
        center = "127.0.0.1:" .. center_port,
        gateway = "127.0.0.1:" .. gateway_cluster_port,
    },
    -- 未设置时，在两个节点共同的上级目录 server/ 下共用同一份密钥。
    key_file = os.getenv("CLUSTER_KEY_FILE") or "../gateway.key",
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
    client_package_root = os.getenv("CLIENT_PACKAGE_ROOT") or "/tmp/skynet-client-packages",
    client_package_timeout_ticks = 4500,
    project = os.getenv("APP_PROJECT") or "skynet-agent",
    manifest_root = os.getenv("APP_MANIFEST_ROOT") or "/manifests",
    app_environment = app_environment.parse(os.getenv("APP_ENVIRONMENT")),
}

return defaults
