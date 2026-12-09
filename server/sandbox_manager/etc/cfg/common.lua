local loader = require("platform.config")
local defaults = loader.defaults()
defaults.protocol = nil

defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18092,
    peers = {
        center = "127.0.0.1:18081",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".sandbox_manager"] = {
            commands = {
                update_policies = true,
            },
        },
    },
}
defaults.sandbox_manager = {
    listen_host = "127.0.0.1",
    port = 18091,
    project = "skynet-agent",
    apps_namespace = "skynet-agent-apps",
    reap_interval_ticks = 500,
    handshake_timeout_ticks = 1000,
    ctl_timeout_ticks = 6000,
}

return defaults
