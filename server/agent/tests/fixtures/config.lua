return {
    runtime = { debug_console_port = 18003 },
    application = { instances = 2 },
    agent = {
        permission = { timeout_ticks = 100 },
        llm = {
            request_timeout_ticks = 300,
        },
    },
}
