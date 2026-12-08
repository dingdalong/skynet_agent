local Schema = {}

function Schema.env(loader)
    local env = {
        database = loader.mongo_database_env(),
    }
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local gateway_cluster_port = loader.env("GATEWAY_CLUSTER_PORT")
    local gateway_cluster_addr = loader.cluster_peer("GATEWAY_CLUSTER_ADDR", "GATEWAY_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or center_addr or gateway_cluster_port or gateway_cluster_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = gateway_cluster_port and (tonumber(gateway_cluster_port) or gateway_cluster_port) or nil,
            key_file = key_file,
        }
        if center_addr or gateway_cluster_addr then
            env.cluster.peers = {
                center = center_addr,
                gateway = gateway_cluster_addr,
            }
        end
    end
    local port = loader.env_number("GATEWAY_PORT")
    local host = loader.env("GATEWAY_HOST")
    local pod_ip = loader.env("POD_IP")
    if port ~= nil or host or pod_ip then
        env.agent_gateway = {
            pod_ip = pod_ip,
            socket = (port ~= nil or host) and {
                port = port,
                host = host,
            } or nil,
        }
    end
    return env
end

function Schema.validate(config, loader)
    local gateway = loader.table_field(config.agent_gateway, "agent_gateway")
    if gateway.pod_ip ~= nil then
        local pod_ip = loader.string_field(gateway.pod_ip, "agent_gateway.pod_ip")
        assert(not pod_ip:find("%s"), "服务器配置 agent_gateway.pod_ip 不能包含空白字符")
    end
    local socket = loader.table_field(gateway.socket, "agent_gateway.socket")
    loader.string_field(socket.host, "agent_gateway.socket.host")
    loader.integer_field(socket.port, "agent_gateway.socket.port", 1, 65535)
    local socket_path = loader.string_field(socket.path, "agent_gateway.socket.path")
    if socket_path:sub(1, 1) ~= "/" then
        error("服务器配置 agent_gateway.socket.path 必须以 / 开头")
    end
    loader.integer_field(gateway.handshake_timeout_ticks, "agent_gateway.handshake_timeout_ticks", 1)
end

return Schema
