local loader = require("platform.config")
local defaults = loader.defaults()
defaults.protocol = nil

defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18096,
    peers = {
        center = "127.0.0.1:18081",
    },
    key_file = "/cluster/gateway.key",
    exposed = {},
}
defaults.app_builder = {
    listen_host = "127.0.0.1",
    port = 18095,
    project = "skynet-agent",
    base_image = "registry.skynet-registry.svc:15000/skynet-platform-sdk-app:local",
    target_registry = "registry.skynet-registry.svc:15000",
    sdk_app_root = "/opt/skynet-sdk-app",
    crane_insecure = false,
    crane_platform = nil,
    max_archive_bytes = 64 * 1024 * 1024,
    handshake_timeout_ticks = 1500,
    build_timeout_ticks = 12000,
}

return defaults
