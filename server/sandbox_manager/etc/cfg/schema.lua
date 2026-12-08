local Schema = {}

function Schema.env(loader)
    local env = {}
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local cluster_port = loader.env("SANDBOX_MANAGER_CLUSTER_PORT")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or cluster_port or center_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port and (tonumber(cluster_port) or cluster_port) or nil,
            key_file = key_file,
        }
        if center_addr then
            env.cluster.peers = {
                center = center_addr,
            }
        end
    end
    local listen_host = loader.env("SANDBOX_MANAGER_LISTEN_HOST")
    local port = loader.env_number("SANDBOX_MANAGER_PORT")
    local project = loader.env("APP_PROJECT")
    local apps_namespace = loader.env("APPS_NAMESPACE")
    local pod_ip = loader.env("POD_IP")
    local reap_interval = loader.env_number("SANDBOX_MANAGER_REAP_INTERVAL_TICKS")
    if listen_host or port ~= nil or project or apps_namespace or pod_ip or reap_interval ~= nil then
        env.sandbox_manager = {
            listen_host = listen_host,
            port = port,
            project = project,
            apps_namespace = apps_namespace,
            pod_ip = pod_ip,
            reap_interval_ticks = reap_interval,
        }
    end
    return env
end

function Schema.normalize(config)
    local sm = config.sandbox_manager
    if type(sm) == "table" and (sm.apps_namespace == nil or sm.apps_namespace == "") and type(sm.project) == "string" then
        sm.apps_namespace = sm.project:gsub("_", "-") .. "-apps"
    end
end

function Schema.validate(config, loader)
    local sm = loader.table_field(config.sandbox_manager, "sandbox_manager")
    local host = loader.string_field(sm.listen_host, "sandbox_manager.listen_host")
    if sm.pod_ip ~= nil then
        local pod_ip = loader.string_field(sm.pod_ip, "sandbox_manager.pod_ip")
        assert(not pod_ip:find("%s"), "服务器配置 sandbox_manager.pod_ip 不能包含空白字符")
    end
    local allowed_host = host == "127.0.0.1"
        or host == "::1"
        or host == "0.0.0.0"
        or (type(sm.pod_ip) == "string" and sm.pod_ip ~= "" and host == sm.pod_ip)
    assert(allowed_host, "Sandbox Manager 监听地址无效")
    loader.integer_field(sm.port, "sandbox_manager.port", 1, 65535)
    assert(
        loader.string_field(sm.project, "sandbox_manager.project"):match("^[a-z0-9][a-z0-9_-]*$"),
        "服务器配置 sandbox_manager.project 无效"
    )
    local ns = loader.string_field(sm.apps_namespace, "sandbox_manager.apps_namespace")
    assert(#ns <= 63 and ns:match("^[a-z0-9][a-z0-9-]*[a-z0-9]$"), "服务器配置 sandbox_manager.apps_namespace 无效")
    loader.integer_field(sm.reap_interval_ticks, "sandbox_manager.reap_interval_ticks", 10, 60000)
    loader.integer_field(sm.handshake_timeout_ticks, "sandbox_manager.handshake_timeout_ticks", 10, 60000)
    loader.integer_field(sm.ctl_timeout_ticks, "sandbox_manager.ctl_timeout_ticks", 100, 60000)
end

return Schema
