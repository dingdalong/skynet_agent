return {
    runtime = {
        control_dir = "/tmp",
        base_root = "../skynet_base/",
        skynet_root = "../skynet_base/3rd/skynet/",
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
