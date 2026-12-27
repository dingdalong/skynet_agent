local skynet = require("skynet")
local loader = require("platform.config")
local defaults = loader.defaults()

defaults.database = loader.app_database("database", skynet.getenv("start") == "main")
defaults.application = loader.application_defaults()
defaults.cluster = loader.app_cluster()
defaults.cluster.exposed[".ai_reviewer"] = {
    commands = {
        run_ai_review = true,
    },
}
defaults.agent = {
    storage_limit_mib = 10240,
    project_instructions_max_bytes = 32768,
    tools = {
        sandbox_addr = "127.0.0.1:18091",
        sandbox_token = nil,
        sandbox_template = "workspace",
        workspace_root = "/work",
        timeout_ms = 300000,
        background_timeout_ms = 1800000,
        max_processes = 8,
        max_output_bytes = 1048576,
    },
    permission = { timeout_ticks = 3000 },
    tasks = {
        max_active_tasks = 5,
        max_background_commands = 3,
        subagent_max_steps = 100,
        monitor_enabled = true,
        monitor_command_silent_seconds = 60,
        monitor_command_periodic_seconds = 180,
        monitor_tool_periodic_seconds = 120,
        monitor_subagent_silent_seconds = 90,
        monitor_subagent_periodic_seconds = 180,
        monitor_main_periodic_seconds = 600,
    },
    max_message_length = 20000,
    session_title_length = 24,
    llm = {
        request_timeout_ticks = 12000,
        stream_idle_timeout_ms = 90000,
        default_context_window = 128000,
        max_concurrent_requests = 10,
        retry_base_delay_ms = 1000,
        retry_max_delay_ms = 60000,
        retry_after_max_ms = 900000,
        paid_failure_threshold_ms = 30000,
        paid_max_retries = 1,
        retry_max_elapsed_ms = 0,
    },
    cli = {
        turn_timeout_ms = 600000,
        auth_timeout_ms = 900000,
        agy_max_concurrent = 4,
        codex_oauth_max_concurrent = 1,
        codex_apikey_max_concurrent = 4,
    },
    workflow = {
        review_max_rounds = 3,
        cooldown_min_seconds = 60,
        cooldown_max_seconds = 1800,
        step_auto_resume_max = 3,
        recovery_batch_size = 100,
    },
}

return defaults
