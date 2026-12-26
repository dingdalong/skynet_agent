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
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or cluster_port ~= nil or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port,
            key_file = key_file,
        }
    end

    local project = loader.env("APP_PROJECT")
    local base_image = loader.env("APP_BUILDER_BASE_IMAGE")
    local sdk_app_root = loader.env("APP_BUILDER_SDK_APP_ROOT")
    local client_toolchain_root = loader.env("APP_BUILDER_CLIENT_TOOLCHAIN_ROOT")
    local client_toolchain_bin = loader.env("APP_BUILDER_CLIENT_TOOLCHAIN_BIN")
    local git_sandbox_bin = loader.env("APP_BUILDER_GIT_SANDBOX_BIN")
    local crane_insecure = env_bool(loader, "CRANE_INSECURE")
    local crane_platform = loader.env("CRANE_PLATFORM")
    local max_concurrent = loader.env_number("APP_BUILDER_MAX_CONCURRENT_BUILDS")
    local build_timeout_ms = loader.env_number("APP_BUILDER_BUILD_TIMEOUT_MS")
    if project or base_image or sdk_app_root or client_toolchain_root or client_toolchain_bin
        or git_sandbox_bin or crane_insecure ~= nil or crane_platform
        or max_concurrent ~= nil or build_timeout_ms ~= nil then
        env.app_builder = {
            project = project,
            base_image = base_image,
            sdk_app_root = sdk_app_root,
            client_toolchain_root = client_toolchain_root,
            client_toolchain_bin = client_toolchain_bin,
            git_sandbox_bin = git_sandbox_bin,
            crane_insecure = crane_insecure,
            crane_platform = crane_platform,
            max_concurrent_builds = max_concurrent,
            build_timeout_ms = build_timeout_ms,
        }
    end
    return env
end

function Schema.validate(config, loader)
    local builder = loader.table_field(config.app_builder, "app_builder")
    assert(
        loader.string_field(builder.project, "app_builder.project"):match("^[a-z0-9][a-z0-9_-]*$"),
        "服务器配置 app_builder.project 无效"
    )
    local base_image = loader.string_field(builder.base_image, "app_builder.base_image")
    assert(#base_image <= 255 and base_image:match("^[%w][%w./_:@%-]*$"), "服务器配置 app_builder.base_image 无效")
    loader.safe_absolute_path(builder.sdk_app_root, "app_builder.sdk_app_root")
    loader.safe_absolute_path(builder.client_toolchain_root, "app_builder.client_toolchain_root")
    loader.safe_absolute_path(builder.client_toolchain_bin, "app_builder.client_toolchain_bin")
    loader.safe_absolute_path(builder.git_sandbox_bin, "app_builder.git_sandbox_bin")
    loader.boolean_field(builder.crane_insecure, "app_builder.crane_insecure")
    if builder.crane_platform ~= nil then
        loader.string_field(builder.crane_platform, "app_builder.crane_platform")
    end
    loader.integer_field(builder.max_concurrent_builds, "app_builder.max_concurrent_builds", 1, 16)
    loader.integer_field(builder.build_timeout_ms, "app_builder.build_timeout_ms", 10000, 600000)
    loader.integer_field(builder.git_timeout_ms, "app_builder.git_timeout_ms", 5000, 300000)
    loader.integer_field(builder.compile_timeout_ms, "app_builder.compile_timeout_ms", 10000, 300000)
end

return Schema
