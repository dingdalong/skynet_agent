local loader = require("config.loader")
local defaults = loader.defaults()

local center_port = os.getenv("APP_CENTER_PORT") or "18081"
local gateway_cluster_port = os.getenv("GATEWAY_CLUSTER_PORT") or "18082"

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    port = tonumber(gateway_cluster_port),
    peers = {
        center = "127.0.0.1:" .. center_port,
        gateway = "127.0.0.1:" .. gateway_cluster_port,
    },
    -- 未设置时，在两个节点共同的上级目录 server/ 下共用同一份密钥。
    key_file = os.getenv("CLUSTER_KEY_FILE") or "../gateway.key",
    exposed = {
        [".app_routes"] = {
            commands = { update = true, publish = true },
        },
    },
}
defaults.agent_gateway = {
    socket = {
        max_message_bytes = tonumber(os.getenv("GATEWAY_MAX_MESSAGE_BYTES") or "4194304"),
        port = tonumber(os.getenv("GATEWAY_PORT") or "18787"),
        host = os.getenv("GATEWAY_HOST") or "127.0.0.1",
        path = "/agent",
    },
    login_timeout_ticks = 1000,
}

return defaults
