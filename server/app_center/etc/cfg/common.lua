local loader = require("platform.config")
local defaults = loader.defaults()

defaults.database = loader.mongo_database("database")
defaults.cluster = {
    auth = "allowlist",
    bind_host = "127.0.0.1",
    port = 18081,
    peers = {
        center = "127.0.0.1:18081",
        gateway = "127.0.0.1:18082",
        sandbox_manager = "127.0.0.1:18092",
    },
    key_file = "/cluster/gateway.key",
    exposed = {
        [".app_center"] = {
            commands = {
                directory = true,
                sandbox_policies = true,
                register = true,
                request = true,
                platform_create_app = true,
                platform_issue_build_ticket = true,
                platform_get_test_logs = true,
                platform_submit_release = true,
                platform_prepare_ai_review = true,
                platform_save_ai_review = true,
                verify_build_ticket = true,
                precheck_build = true,
                complete_build = true,
            },
        },
    },
}
defaults.app_center = {
    user_authdb = "app_credentials",
    client_package_root = "/client-packages",
    client_package_timeout_ticks = 4500,
    project = "skynet-agent",
    core_namespace = nil,
    apps_namespace = nil,
    sandbox_manager_addr = "127.0.0.1:18091",
    app_builder_addr = nil,
    platform_web_target = nil,
    web_entry_port = 18788,
    deployer = "./deploy/k8s_deployer.lua",
    crane_insecure = false,
    crane_platform = nil,
    app_storage_class = nil,
    app_volume_access_mode = "ReadWriteOnce",
    app_volume_size = "10Gi",
    deploy_mode = "local",
    mongo_egress_cidrs = {},
    gitea_egress_cidrs = {},
    gitea = nil,
    platform_apps = {},
}

return defaults
