return {
    runtime = {
        control_dir = "/tmp",
        base_root = "../server_template/",
        skynet_root = "../server_template/3rd/skynet/",
    },
    cluster = {
        auth = "allowlist",
        port = assert(tonumber(os.getenv("FAKE_CENTER_PORT"))),
        exposed = {
            [".fake_center"] = {
                commands = {
                    sandbox_policies = true,
                },
            },
        },
    },
}
