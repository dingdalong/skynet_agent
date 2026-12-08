local Schema = {}

function Schema.env(loader)
    local env = {}
    local cluster_port = loader.env("SANDBOX_MANAGER_CLUSTER_PORT")
    local center_port = loader.env("APP_CENTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if cluster_port or center_port or key_file then
        env.cluster = {
            port = cluster_port and (tonumber(cluster_port) or cluster_port) or nil,
            key_file = key_file,
        }
        if center_port then
            env.cluster.peers = {
                center = "127.0.0.1:" .. center_port,
            }
        end
    end
    local listen_host = loader.env("SANDBOX_MANAGER_LISTEN_HOST")
    local port = loader.env_number("SANDBOX_MANAGER_PORT")
    local project = loader.env("APP_PROJECT")
    local reap_interval = loader.env_number("SANDBOX_MANAGER_REAP_INTERVAL_TICKS")
    if listen_host or port ~= nil or project or reap_interval ~= nil then
        env.sandbox_manager = {
            listen_host = listen_host,
            port = port,
            project = project,
            reap_interval_ticks = reap_interval,
        }
    end
    return env
end

function Schema.validate(config, loader)
    local sm = loader.table_field(config.sandbox_manager, "sandbox_manager")
    local host = loader.string_field(sm.listen_host, "sandbox_manager.listen_host")
    assert(host == "127.0.0.1" or host == "::1", "阶段 2 Sandbox Manager 只允许监听回环地址")
    loader.integer_field(sm.port, "sandbox_manager.port", 1, 65535)
    assert(
        loader.string_field(sm.project, "sandbox_manager.project"):match("^[a-z0-9][a-z0-9_-]*$"),
        "服务器配置 sandbox_manager.project 无效"
    )
    loader.integer_field(sm.reap_interval_ticks, "sandbox_manager.reap_interval_ticks", 10, 60000)
    loader.integer_field(sm.handshake_timeout_ticks, "sandbox_manager.handshake_timeout_ticks", 10, 60000)
    loader.integer_field(sm.ctl_timeout_ticks, "sandbox_manager.ctl_timeout_ticks", 100, 60000)
end

return Schema
