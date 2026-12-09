return {
    agent_gateway = {
        socket = {
            host = "127.0.0.1",
            port = 19987,
            path = "/agent",
        },
    },
    cluster = {
        auth = "allowlist",
        exposed = {
            [".mock_center"] = { commands = { directory = true } },
            [".mock_app"] = { commands = { request = true } },
        },
    },
}
