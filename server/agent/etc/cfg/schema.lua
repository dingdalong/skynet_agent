local Schema = {}

function Schema.env(loader)
    local env = {
        application = loader.application_env(),
        cluster = loader.app_cluster_env(),
    }
    local storage_limit = loader.env_number("AGENT_STORAGE_LIMIT_MIB")
    local project_containers = loader.env("AGENT_PROJECT_CONTAINERS")
    local sandbox_backend = loader.env("AGENT_SANDBOX_BACKEND")
    local tcp_ports = loader.env("AGENT_TOOL_TCP_PORTS")
    local web_host_port = loader.env_number("WEB_CLIENT_PORT")
    local workspace_root = loader.env("AGENT_WORKSPACE_ROOT")
    if storage_limit ~= nil or project_containers or sandbox_backend or tcp_ports or web_host_port ~= nil or workspace_root then
        env.agent = {
            storage_limit_mib = storage_limit,
        }
        if project_containers or sandbox_backend or tcp_ports or web_host_port ~= nil or workspace_root then
            local containers
            if project_containers ~= nil then
                containers = project_containers == "1"
            end
            env.agent.tools = {
                project_containers = containers,
                sandbox_backend = sandbox_backend,
                tcp_ports = tcp_ports,
                web_host_port = web_host_port,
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
    loader.string_field(tools.workspace_root, "agent.tools.workspace_root")
    if tools.sandbox_backend ~= "bubblewrap" and tools.sandbox_backend ~= "landlock" then
        error("服务器配置 agent.tools.sandbox_backend 必须是 bubblewrap 或 landlock")
    end
    if tools.web_host_port ~= nil then
        loader.integer_field(tools.web_host_port, "agent.tools.web_host_port", 1, 65535)
    end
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
