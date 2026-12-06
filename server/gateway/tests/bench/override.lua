return {
    cluster = {
        exposed = {
            [".mock_center"] = { commands = { directory = true } },
            [".mock_app"] = { commands = { request = true, disconnect = true } },
        },
    },
}
