local Schema = {}

function Schema.env(loader)
    local env = {
        database = loader.mongo_database_env(),
    }
    local center_port = loader.env("APP_CENTER_PORT")
    local gateway_cluster_port = loader.env("GATEWAY_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if center_port or gateway_cluster_port or key_file then
        env.cluster = {
            port = gateway_cluster_port and (tonumber(gateway_cluster_port) or gateway_cluster_port) or nil,
            key_file = key_file,
        }
        if center_port or gateway_cluster_port then
            env.cluster.peers = {
                center = center_port and ("127.0.0.1:" .. center_port) or nil,
                gateway = gateway_cluster_port and ("127.0.0.1:" .. gateway_cluster_port) or nil,
            }
        end
    end
    local max_bytes = loader.env_number("GATEWAY_MAX_MESSAGE_BYTES")
    local port = loader.env_number("GATEWAY_PORT")
    local host = loader.env("GATEWAY_HOST")
    if max_bytes ~= nil or port ~= nil or host then
        env.agent_gateway = {
            socket = {
                max_message_bytes = max_bytes,
                port = port,
                host = host,
            },
        }
    end
    return env
end

function Schema.normalize(config)
    local loader = require("config.loader")
    local gateway = loader.table_field(config.agent_gateway, "agent_gateway")
    gateway.instance = loader.table_field(gateway.instance or {}, "agent_gateway.instance")
    local instance = gateway.instance
    instance.client = instance.client or config.worker_thread
    instance.logind = instance.logind or config.worker_thread
    instance.websocket = instance.websocket or config.worker_thread
end

function Schema.validate(config, loader)
    local gateway = loader.table_field(config.agent_gateway, "agent_gateway")
    local socket = loader.table_field(gateway.socket, "agent_gateway.socket")
    loader.string_field(socket.host, "agent_gateway.socket.host")
    loader.integer_field(socket.port, "agent_gateway.socket.port", 1, 65535)
    loader.integer_field(socket.max_message_bytes, "agent_gateway.socket.max_message_bytes", 65536, 0xffffffff)
    local socket_path = loader.string_field(socket.path, "agent_gateway.socket.path")
    if socket_path:sub(1, 1) ~= "/" then
        error("服务器配置 agent_gateway.socket.path 必须以 / 开头")
    end
    loader.integer_field(gateway.login_timeout_ticks, "agent_gateway.login_timeout_ticks", 1)

    local instance = loader.table_field(gateway.instance, "agent_gateway.instance")
    loader.integer_field(instance.client, "agent_gateway.instance.client", 1, 32)
    loader.integer_field(instance.logind, "agent_gateway.instance.logind", 1, 32)
    loader.integer_field(instance.websocket, "agent_gateway.instance.websocket", 1, 32)
end

return Schema
