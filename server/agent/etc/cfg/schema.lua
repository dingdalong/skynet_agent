local Schema = {}

function Schema.env(loader)
    local env = {
        application = loader.application_env(),
        cluster = loader.app_cluster_env(),
    }
    local storage_limit = loader.env_number("AGENT_STORAGE_LIMIT_MIB")
    local broker_socket = loader.env("AGENT_BROKER_SOCKET")
    local tcp_ports = loader.env("AGENT_TOOL_TCP_PORTS")
    local workspace_root = loader.env("AGENT_WORKSPACE_ROOT")
    if storage_limit ~= nil or broker_socket or tcp_ports or workspace_root then
        env.agent = {
            storage_limit_mib = storage_limit,
        }
        if broker_socket or tcp_ports or workspace_root then
            env.agent.tools = {
                broker_socket = broker_socket,
                tcp_ports = tcp_ports,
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
    loader.integer_field(agent.max_message_length, "agent.max_message_length", 1)
    loader.integer_field(agent.session_title_length, "agent.session_title_length", 1)
    local tools = loader.table_field(agent.tools, "agent.tools")
    loader.string_field(tools.broker_socket, "agent.tools.broker_socket")
    loader.string_field(tools.workspace_root, "agent.tools.workspace_root")
    loader.integer_field(tools.timeout_ms, "agent.tools.timeout_ms", 1, 3600000)
    loader.integer_field(tools.max_processes, "agent.tools.max_processes", 1, 64)
    loader.integer_field(tools.max_output_bytes, "agent.tools.max_output_bytes", 4096, 4194304)
    local permission = loader.table_field(agent.permission, "agent.permission")
    loader.boolean_field(permission.rules_enabled, "agent.permission.rules_enabled")
    loader.integer_field(permission.timeout_ticks, "agent.permission.timeout_ticks", 1, 12000)
    if permission.deny_patterns then
        loader.table_field(permission.deny_patterns, "agent.permission.deny_patterns")
        for _, pattern in ipairs(permission.deny_patterns) do
            loader.string_field(pattern, "agent.permission.deny_patterns[]")
            assert(pcall(string.match, "", pattern), "权限规则必须是有效的 Lua pattern")
        end
    end
    local llm = loader.table_field(agent.llm, "agent.llm")
    loader.integer_field(llm.request_timeout_ticks, "agent.llm.request_timeout_ticks", 1)
end

return Schema
