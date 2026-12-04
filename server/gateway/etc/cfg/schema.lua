local Schema = {}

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
