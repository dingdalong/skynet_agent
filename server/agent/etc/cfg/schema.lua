local Schema = {}

function Schema.env(loader)
    local env = {
        application = loader.application_env(),
        cluster = loader.app_cluster_env(),
    }
    local storage_limit = loader.env_number("AGENT_STORAGE_LIMIT_MIB")
    local broker_socket = loader.env("AGENT_BROKER_SOCKET")
    local tcp_ports = loader.env("AGENT_TOOL_TCP_PORTS")
    local blocked_tcp_ports = loader.env("AGENT_BLOCKED_TCP_PORTS")
    local workspace_root = loader.env("AGENT_WORKSPACE_ROOT")
    if storage_limit ~= nil or broker_socket or tcp_ports or blocked_tcp_ports or workspace_root then
        env.agent = {
            storage_limit_mib = storage_limit,
        }
        if broker_socket or tcp_ports or blocked_tcp_ports or workspace_root then
            env.agent.tools = {
                broker_socket = broker_socket,
                tcp_ports = tcp_ports,
                blocked_tcp_ports = blocked_tcp_ports,
                workspace_root = workspace_root,
            }
        end
    end
    return env
end

function Schema.normalize(config)
    require("config.loader").normalize_application(config)
end

function Schema.validate(config, loader)
    loader.validate_application(config)
    local agent = loader.table_field(config.agent, "agent")
    loader.integer_field(agent.storage_limit_mib, "agent.storage_limit_mib", 1, 0xffffffff)
    loader.integer_field(agent.project_instructions_max_bytes, "agent.project_instructions_max_bytes", 0)
    loader.integer_field(agent.max_message_length, "agent.max_message_length", 1, 0xffffffff)
    loader.integer_field(agent.session_title_length, "agent.session_title_length", 1)
    local tools = loader.table_field(agent.tools, "agent.tools")
    loader.string_field(tools.broker_socket, "agent.tools.broker_socket")
    loader.string_field(tools.workspace_root, "agent.tools.workspace_root")
    local blocked_raw = loader.string_field(tools.blocked_tcp_ports, "agent.tools.blocked_tcp_ports")
    local blocked = {}
    do
        local pos = 1
        while true do
            local comma = blocked_raw:find(",", pos, true)
            local token = comma and blocked_raw:sub(pos, comma - 1) or blocked_raw:sub(pos)
            local port = token:match("^%d+$") and math.tointeger(token) or nil
            assert(port and port >= 1 and port <= 65535,
                "服务器配置 agent.tools.blocked_tcp_ports 包含无效端口")
            blocked[port] = true
            if not comma then break end
            pos = comma + 1
        end
    end
    if tools.tcp_ports ~= nil then
        local raw = loader.string_field(tools.tcp_ports, "agent.tools.tcp_ports")
        local pos = 1
        while true do
            local comma = raw:find(",", pos, true)
            local token = comma and raw:sub(pos, comma - 1) or raw:sub(pos)
            local port = token:match("^%d+$") and math.tointeger(token) or nil
            assert(port and port >= 1 and port <= 65535 and not blocked[port],
                "服务器配置 agent.tools.tcp_ports 包含无效或保留端口")
            if not comma then break end
            pos = comma + 1
        end
    end
    loader.integer_field(tools.timeout_ms, "agent.tools.timeout_ms", 1, 3600000)
    loader.integer_field(tools.max_processes, "agent.tools.max_processes", 1, 64)
    loader.integer_field(tools.max_output_bytes, "agent.tools.max_output_bytes", 4096, 4194304)
    local permission = loader.table_field(agent.permission, "agent.permission")
    loader.integer_field(permission.timeout_ticks, "agent.permission.timeout_ticks", 1, 12000)
    local llm = loader.table_field(agent.llm, "agent.llm")
    loader.integer_field(llm.request_timeout_ticks, "agent.llm.request_timeout_ticks", 1)
end

return Schema
