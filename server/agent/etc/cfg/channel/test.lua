return {
    runtime = { control_port = 18003 },
    application = { instances = 2 },
    agent = {
        -- 原生回归直接驱动进程工具，打包的测试节点仍使用项目容器。
        tools = { project_containers = os.getenv("AGENT_PROJECT_CONTAINERS") == "1" },
        permission = { timeout_ticks = 100 },
        llm = {
            request_timeout_ticks = 300,
        },
    },
}
