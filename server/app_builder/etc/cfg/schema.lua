local Schema = {}

local function env_bool(loader, name)
    local raw = loader.env(name)
    if raw == nil then return nil end
    if raw == "1" or raw == "true" or raw == "yes" then return true end
    if raw == "0" or raw == "false" or raw == "no" then return false end
    return raw
end

function Schema.env(loader)
    local env = {}
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local cluster_port = loader.env_number("APP_BUILDER_CLUSTER_PORT")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or cluster_port ~= nil or center_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port,
            key_file = key_file,
        }
        if center_addr then
            env.cluster.peers = {
                center = center_addr,
            }
        end
    end

    local listen_host = loader.env("APP_BUILDER_LISTEN_HOST")
    local port = loader.env_number("APP_BUILDER_PORT")
    local project = loader.env("APP_PROJECT")
    local base_image = loader.env("APP_BUILDER_BASE_IMAGE")
    local target_registry = loader.env("APP_BUILDER_TARGET_REGISTRY")
    local sdk_app_root = loader.env("APP_BUILDER_SDK_APP_ROOT")
    local crane_insecure = env_bool(loader, "CRANE_INSECURE")
    local crane_platform = loader.env("CRANE_PLATFORM")
    if listen_host or port ~= nil or project or base_image or target_registry or sdk_app_root
        or crane_insecure ~= nil or crane_platform then
        env.app_builder = {
            listen_host = listen_host,
            port = port,
            project = project,
            base_image = base_image,
            target_registry = target_registry,
            sdk_app_root = sdk_app_root,
            crane_insecure = crane_insecure,
            crane_platform = crane_platform,
        }
    end
    return env
end

function Schema.validate(config, loader)
    local builder = loader.table_field(config.app_builder, "app_builder")
    local listen_host = loader.string_field(builder.listen_host, "app_builder.listen_host")
    local allowed_host = listen_host == "127.0.0.1"
        or listen_host == "::1"
        or listen_host == "0.0.0.0"
    assert(allowed_host, "App Builder 监听地址无效")
    loader.integer_field(builder.port, "app_builder.port", 1, 65535)
    assert(
        loader.string_field(builder.project, "app_builder.project"):match("^[a-z0-9][a-z0-9_-]*$"),
        "服务器配置 app_builder.project 无效"
    )
    local base_image = loader.string_field(builder.base_image, "app_builder.base_image")
    assert(#base_image <= 255 and base_image:match("^[%w][%w./_:@%-]*$"), "服务器配置 app_builder.base_image 无效")
    local target_registry = loader.string_field(builder.target_registry, "app_builder.target_registry")
    assert(#target_registry <= 255 and target_registry:match("^[%w][%w.:/_%-]*$"),
        "服务器配置 app_builder.target_registry 无效")
    loader.safe_absolute_path(builder.sdk_app_root, "app_builder.sdk_app_root")
    loader.boolean_field(builder.crane_insecure, "app_builder.crane_insecure")
    if builder.crane_platform ~= nil then
        loader.string_field(builder.crane_platform, "app_builder.crane_platform")
    end
    loader.integer_field(builder.max_archive_bytes, "app_builder.max_archive_bytes", 1024, 128 * 1024 * 1024)
    loader.integer_field(builder.handshake_timeout_ticks, "app_builder.handshake_timeout_ticks", 100, 6000)
    loader.integer_field(builder.build_timeout_ticks, "app_builder.build_timeout_ticks", 100, 60000)
end

return Schema
