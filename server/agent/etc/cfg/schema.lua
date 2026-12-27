local Schema = {}

function Schema.env(loader)
    local env = {
        application = loader.application_env(),
        cluster = loader.app_cluster_env(),
    }
    local storage_limit = loader.env_number("AGENT_STORAGE_LIMIT_MIB")
    local sandbox_addr = loader.env("SANDBOX_MANAGER_ADDR")
    local sandbox_token = loader.env("APP_SANDBOX_TOKEN")
    local workspace_root = loader.env("AGENT_WORKSPACE_ROOT")
    if storage_limit ~= nil or sandbox_addr or sandbox_token or workspace_root then
        env.agent = {
            storage_limit_mib = storage_limit,
        }
        if sandbox_addr or sandbox_token or workspace_root then
            env.agent.tools = {
                sandbox_addr = sandbox_addr,
                sandbox_token = sandbox_token,
                workspace_root = workspace_root,
            }
        end
    end
    return env
end

function Schema.normalize(config, loader)
    (loader or require("platform.config")).normalize_application(config)
    if type(config.agent) == "table" and type(config.agent.tools) == "table" then
        config.agent.tools.app_id = (config.application and config.application.id) or "agent"
    end
end

function Schema.validate(config, loader)
    loader.validate_application(config)
    local agent = loader.table_field(config.agent, "agent")
    loader.integer_field(agent.storage_limit_mib, "agent.storage_limit_mib", 1, 0xffffffff)
    loader.integer_field(agent.project_instructions_max_bytes, "agent.project_instructions_max_bytes", 0)
    loader.integer_field(agent.max_message_length, "agent.max_message_length", 1, 0xffffffff)
    loader.integer_field(agent.session_title_length, "agent.session_title_length", 1)
    local tools = loader.table_field(agent.tools, "agent.tools")
    loader.endpoint_field(tools.sandbox_addr, "agent.tools.sandbox_addr")
    if tools.sandbox_token ~= nil then
        loader.string_field(tools.sandbox_token, "agent.tools.sandbox_token")
    end
    loader.string_field(tools.sandbox_template, "agent.tools.sandbox_template")
    loader.safe_absolute_path(tools.workspace_root, "agent.tools.workspace_root")
    loader.integer_field(tools.timeout_ms, "agent.tools.timeout_ms", 1, 3600000)
    loader.integer_field(tools.background_timeout_ms, "agent.tools.background_timeout_ms", 1, 3600000)
    assert(tools.background_timeout_ms >= tools.timeout_ms,
        "agent.tools.background_timeout_ms 不能小于 agent.tools.timeout_ms")
    loader.integer_field(tools.max_processes, "agent.tools.max_processes", 1, 64)
    loader.integer_field(tools.max_output_bytes, "agent.tools.max_output_bytes", 4096, 4194304)
    local permission = loader.table_field(agent.permission, "agent.permission")
    loader.integer_field(permission.timeout_ticks, "agent.permission.timeout_ticks", 1, 12000)
    local tasks = loader.table_field(agent.tasks, "agent.tasks")
    loader.integer_field(tasks.max_active_tasks, "agent.tasks.max_active_tasks", 1, 20)
    loader.integer_field(tasks.max_background_commands, "agent.tasks.max_background_commands", 1, 10)
    assert(tasks.max_background_commands <= tasks.max_active_tasks,
        "agent.tasks.max_background_commands 不能大于 agent.tasks.max_active_tasks")
    loader.integer_field(tasks.subagent_max_steps, "agent.tasks.subagent_max_steps", 0, 500)
    assert(type(tasks.monitor_enabled) == "boolean", "agent.tasks.monitor_enabled 必须是布尔值")
    loader.integer_field(tasks.monitor_command_silent_seconds, "agent.tasks.monitor_command_silent_seconds", 15, 600)
    loader.integer_field(tasks.monitor_command_periodic_seconds, "agent.tasks.monitor_command_periodic_seconds", 60,
        1800)
    loader.integer_field(tasks.monitor_tool_periodic_seconds, "agent.tasks.monitor_tool_periodic_seconds", 30, 1800)
    loader.integer_field(tasks.monitor_subagent_silent_seconds, "agent.tasks.monitor_subagent_silent_seconds", 30, 600)
    loader.integer_field(tasks.monitor_subagent_periodic_seconds, "agent.tasks.monitor_subagent_periodic_seconds", 60,
        1800)
    loader.integer_field(tasks.monitor_main_periodic_seconds, "agent.tasks.monitor_main_periodic_seconds", 120, 3600)
    local llm = loader.table_field(agent.llm, "agent.llm")
    loader.integer_field(llm.request_timeout_ticks, "agent.llm.request_timeout_ticks", 1)
    loader.integer_field(llm.stream_idle_timeout_ms, "agent.llm.stream_idle_timeout_ms", 0, 600000)
    assert(llm.stream_idle_timeout_ms == 0 or llm.stream_idle_timeout_ms >= 10000,
        "agent.llm.stream_idle_timeout_ms 必须为 0（关闭）或 10000–600000 的整数")
    loader.integer_field(llm.default_context_window, "agent.llm.default_context_window", 1, 4000000)
    loader.integer_field(llm.max_concurrent_requests, "agent.llm.max_concurrent_requests", 1, 100)
    loader.integer_field(llm.retry_base_delay_ms, "agent.llm.retry_base_delay_ms", 100, 60000)
    loader.integer_field(llm.retry_max_delay_ms, "agent.llm.retry_max_delay_ms", 1000, 600000)
    assert(llm.retry_max_delay_ms >= llm.retry_base_delay_ms,
        "agent.llm.retry_max_delay_ms 不能小于 agent.llm.retry_base_delay_ms")
    loader.integer_field(llm.retry_after_max_ms, "agent.llm.retry_after_max_ms", 1000, 3600000)
    loader.integer_field(llm.paid_failure_threshold_ms, "agent.llm.paid_failure_threshold_ms", 1000, 600000)
    loader.integer_field(llm.paid_max_retries, "agent.llm.paid_max_retries", 0, 2)
    loader.integer_field(llm.retry_max_elapsed_ms, "agent.llm.retry_max_elapsed_ms", 0, 86400000)
    local cli = loader.table_field(agent.cli, "agent.cli")
    loader.integer_field(cli.turn_timeout_ms, "agent.cli.turn_timeout_ms", 10000, 1800000)
    loader.integer_field(cli.auth_timeout_ms, "agent.cli.auth_timeout_ms", 10000, 1800000)
    loader.integer_field(cli.agy_max_concurrent, "agent.cli.agy_max_concurrent", 1, 32)
    loader.integer_field(cli.codex_oauth_max_concurrent, "agent.cli.codex_oauth_max_concurrent", 1, 1)
    loader.integer_field(cli.codex_apikey_max_concurrent, "agent.cli.codex_apikey_max_concurrent", 1, 32)
    local workflow = loader.table_field(agent.workflow, "agent.workflow")
    loader.integer_field(workflow.review_max_rounds, "agent.workflow.review_max_rounds", 1, 10)
    loader.integer_field(workflow.cooldown_min_seconds, "agent.workflow.cooldown_min_seconds", 1, 3600)
    loader.integer_field(workflow.cooldown_max_seconds, "agent.workflow.cooldown_max_seconds", 1, 86400)
    assert(workflow.cooldown_max_seconds >= workflow.cooldown_min_seconds,
        "agent.workflow.cooldown_max_seconds 不能小于 agent.workflow.cooldown_min_seconds")
    loader.integer_field(workflow.step_auto_resume_max, "agent.workflow.step_auto_resume_max", 0, 10)
    loader.integer_field(workflow.recovery_batch_size, "agent.workflow.recovery_batch_size", 1, 1000)
end

return Schema
