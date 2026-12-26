local Schema = {}

function Schema.env(loader)
    local env = {
        database = loader.mongo_config_env(),
    }
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local gateway_cluster_port = loader.env_number("GATEWAY_CLUSTER_PORT")
    local gateway_cluster_addr = loader.cluster_peer("GATEWAY_CLUSTER_ADDR", "GATEWAY_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or center_addr or gateway_cluster_port ~= nil or gateway_cluster_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = gateway_cluster_port,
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
    local pod_ip = nil
    if gateway.pod_ip ~= nil then
        pod_ip = loader.string_field(gateway.pod_ip, "agent_gateway.pod_ip")
        assert(not pod_ip:find("%s"), "服务器配置 agent_gateway.pod_ip 不能包含空白字符")
        assert(pod_ip ~= "0.0.0.0" and pod_ip ~= "::", "服务器配置 agent_gateway.pod_ip 不能是通配地址")
    end
    local socket = loader.table_field(gateway.socket, "agent_gateway.socket")
    local host = loader.string_field(socket.host, "agent_gateway.socket.host")
    local allowed_host = host == "127.0.0.1"
        or host == "::1"
        or (pod_ip ~= nil and host == pod_ip)
    assert(allowed_host, "明文 Gateway 只允许监听回环地址或注入的 POD_IP")
    loader.integer_field(socket.port, "agent_gateway.socket.port", 1, 65535)
    local socket_path = loader.string_field(socket.path, "agent_gateway.socket.path")
    if socket_path:sub(1, 1) ~= "/" then
        error("服务器配置 agent_gateway.socket.path 必须以 / 开头")
    end
    loader.integer_field(gateway.handshake_timeout_ticks, "agent_gateway.handshake_timeout_ticks", 1)
    local ping_interval = loader.integer_field(gateway.ping_interval_ticks, "agent_gateway.ping_interval_ticks", 0)
    local pong_timeout = loader.integer_field(gateway.pong_timeout_ticks, "agent_gateway.pong_timeout_ticks", 1)
    if ping_interval > 0 then
        assert(
            pong_timeout > ping_interval,
            "服务器配置 agent_gateway.pong_timeout_ticks 必须大于 ping_interval_ticks"
        )
    end
end

return Schema
