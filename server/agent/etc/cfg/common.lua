local skynet = require("skynet")
local loader = require("config.loader")
local defaults = loader.defaults()

defaults.database = loader.app_database("database", skynet.getenv("start") == "main")
defaults.application = loader.application_defaults()
defaults.cluster = loader.app_cluster()
defaults.agent = {
    storage_limit_mib = 10240,
    project_instructions_max_bytes = 32768,
    tools = {
        broker_socket = "/run/skynet-project/broker.sock",
        workspace_root = "/work",
        blocked_tcp_ports = "18000,18081,18082,18083",
        timeout_ms = 300000,
        max_processes = 8,
        max_output_bytes = 1048576,
    },
    permission = { timeout_ticks = 3000 },
    max_message_length = 20000,
    session_title_length = 24,
    llm = {
        request_timeout_ticks = 12000,
    },
}

return defaults
