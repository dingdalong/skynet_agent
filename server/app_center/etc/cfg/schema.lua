local app_environment = require("app_environment")

local Schema = {}

function Schema.env(loader)
    local env = {
        database = loader.mongo_database_env(),
    }
    local center_port = loader.env("APP_CENTER_PORT")
    local gateway_cluster_port = loader.env("GATEWAY_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if center_port or gateway_cluster_port or key_file then
        env.cluster = {
            port = center_port and (tonumber(center_port) or center_port) or nil,
            key_file = key_file,
        }
        if center_port or gateway_cluster_port then
            env.cluster.peers = {
                center = center_port and ("127.0.0.1:" .. center_port) or nil,
                gateway = gateway_cluster_port and ("127.0.0.1:" .. gateway_cluster_port) or nil,
            }
        end
    end
    local package_root = loader.env("CLIENT_PACKAGE_ROOT")
    local project = loader.env("APP_PROJECT")
    local manifest_root = loader.env("APP_MANIFEST_ROOT")
    local raw_environment = loader.env("APP_ENVIRONMENT")
    if package_root or project or manifest_root or raw_environment then
        env.app_center = {
            client_package_root = package_root,
            project = project,
            manifest_root = manifest_root,
            app_environment = raw_environment and app_environment.parse(raw_environment) or nil,
        }
    end
    return env
end

function Schema.validate(config, loader)
    local center = loader.table_field(config.app_center, "app_center")
    loader.string_field(center.user_authdb, "app_center.user_authdb")
    loader.safe_absolute_path(center.client_package_root, "app_center.client_package_root")
    loader.integer_field(center.client_package_timeout_ticks, "app_center.client_package_timeout_ticks", 100, 12000)
    assert(
        loader.string_field(center.project, "app_center.project"):match("^[a-z0-9][a-z0-9_-]*$"),
        "服务器配置 app_center.project 无效"
    )
    loader.safe_absolute_path(center.manifest_root, "app_center.manifest_root")
    app_environment.validate(center.app_environment)
end

return Schema
