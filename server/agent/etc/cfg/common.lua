local skynet = require("skynet")
local loader = require("config.loader")
local defaults = loader.defaults()

local storage_limit = os.getenv("AGENT_STORAGE_LIMIT_MIB")
if not storage_limit or storage_limit == "" then
    storage_limit = "10240"
end

defaults.database = loader.app_database("database", skynet.getenv("start") == "main")
defaults.application = loader.application_defaults()
defaults.cluster = {
    port = 0,
    peers = {
        center = "127.0.0.1:" .. (os.getenv("APP_CENTER_PORT") or "18081"),
    },
    exposed = {
        [".app_endpoint"] = {
            commands = {
                hello = true,
                request = true,
                disconnect = true,
                events = true,
                drain = true,
                finish = true,
            },
            require_app_key = true,
        },
    },
}
defaults.agent = {
    storage_limit_mib = math.tointeger(storage_limit),
    project_instructions_max_bytes = 32768,
    tools = {
        project_containers = true,
        sandbox_backend = os.getenv("AGENT_SANDBOX_BACKEND") or "native",
        tcp_ports = os.getenv("AGENT_TOOL_TCP_PORTS"),
        web_host_port = math.tointeger(os.getenv("WEB_CLIENT_PORT") or ""),
        workspace_root = os.getenv("AGENT_WORKSPACE_ROOT") or "./work_dir",
        timeout_ms = 300000,
        max_processes = 8,
        max_output_bytes = 1048576,
    },
    permission = { rules_enabled = true, timeout_ticks = 3000 },
    max_message_length = 20000,
    session_title_length = 24,
    llm = {
        request_timeout_ticks = 12000,
    },
}

return defaults
