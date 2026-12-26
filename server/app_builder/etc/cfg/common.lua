local loader = require("platform.config")
local defaults = loader.defaults()
defaults.protocol = nil

defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18096,
    peers = {},
    key_file = "/cluster/gateway.key",
    exposed = {
        [".app_builder"] = {
            commands = {
                build_from_git = true,
            },
        },
    },
}
defaults.app_builder = {
    project = "skynet-agent",
    base_image = "registry.skynet-registry.svc:15000/skynet-platform-sdk-app:local",
    sdk_app_root = "/opt/skynet-sdk-app",
    client_toolchain_root = "/opt/skynet/client",
    client_toolchain_bin = "/usr/local/bin/skynet-client-toolchain",
    git_sandbox_bin = "/usr/local/libexec/git-sandbox",
    crane_insecure = false,
    crane_platform = nil,
    max_concurrent_builds = 2,
    build_timeout_ms = 180000,
    git_timeout_ms = 60000,
    compile_timeout_ms = 120000,
}

return defaults
