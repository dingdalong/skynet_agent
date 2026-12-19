local Frame = require("network.frame")

local Schema = {}

local PLATFORM_APP_KEYS = {
    app_id = true,
    name = true,
    image = true,
}

local function env_bool(loader, name)
    local raw = loader.env(name)
    if raw == nil then return nil end
    if raw == "1" or raw == "true" or raw == "yes" then return true end
    if raw == "0" or raw == "false" or raw == "no" then return false end
    return raw
end

local function env_json_array(loader, name)
    local raw = loader.env(name)
    if raw == nil then return nil end
    local strict = require("cjson").new()
    strict.decode_array_with_array_mt(true)
    local ok, decoded = pcall(strict.decode, raw)
    if not ok or type(decoded) ~= "table" or getmetatable(decoded) ~= strict.array_mt then
        return raw
    end
    local items = {}
    for index = 1, #decoded do
        items[index] = decoded[index]
    end
    return items
end

function Schema.env(loader)
    local env = {
        database = loader.mongo_database_env(),
    }
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local center_port = loader.env("APP_CENTER_PORT")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local gateway_cluster_addr = loader.cluster_peer("GATEWAY_CLUSTER_ADDR", "GATEWAY_CLUSTER_PORT")
    local sandbox_cluster_addr = loader.cluster_peer("SANDBOX_MANAGER_CLUSTER_ADDR", "SANDBOX_MANAGER_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or center_port or center_addr or gateway_cluster_addr or sandbox_cluster_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = center_port and (tonumber(center_port) or center_port) or nil,
            key_file = key_file,
        }
        if center_addr or gateway_cluster_addr or sandbox_cluster_addr then
            env.cluster.peers = {
                center = center_addr,
                gateway = gateway_cluster_addr,
                sandbox_manager = sandbox_cluster_addr,
            }
        end
    end
    local package_root = loader.env("CLIENT_PACKAGE_ROOT")
    local project = loader.env("APP_PROJECT")
    local core_namespace = loader.env("CORE_NAMESPACE")
    local apps_namespace = loader.env("APPS_NAMESPACE")
    local sandbox_addr = loader.cluster_peer("SANDBOX_MANAGER_ADDR", "SANDBOX_MANAGER_PORT")
    local builder_addr = loader.cluster_peer("APP_BUILDER_ADDR", "APP_BUILDER_PORT")
    local platform_web_target = loader.env("PLATFORM_WEB_TARGET")
    local web_entry_port = loader.env("WEB_ENTRY_PORT")
    local deployer = loader.env("APP_DEPLOYER")
    local crane_insecure = env_bool(loader, "CRANE_INSECURE")
    local crane_platform = loader.env("CRANE_PLATFORM")
    local storage_class = loader.env("APP_STORAGE_CLASS")
    local volume_access_mode = loader.env("APP_VOLUME_ACCESS_MODE")
    local volume_size = loader.env("APP_VOLUME_SIZE")
    local platform_apps = env_json_array(loader, "APP_CENTER_PLATFORM_APPS")
    if package_root or project or core_namespace or apps_namespace or sandbox_addr or builder_addr
        or platform_web_target or web_entry_port or deployer
        or crane_insecure ~= nil or crane_platform or storage_class or volume_access_mode or volume_size
        or platform_apps ~= nil then
        env.app_center = {
            client_package_root = package_root,
            project = project,
            core_namespace = core_namespace,
            apps_namespace = apps_namespace,
            sandbox_manager_addr = sandbox_addr,
            app_builder_addr = builder_addr,
            platform_web_target = platform_web_target,
            web_entry_port = web_entry_port and (tonumber(web_entry_port) or web_entry_port) or nil,
            deployer = deployer,
            crane_insecure = crane_insecure,
            crane_platform = crane_platform,
            app_storage_class = storage_class,
            app_volume_access_mode = volume_access_mode,
            app_volume_size = volume_size,
            platform_apps = platform_apps,
        }
    end
    return env
end

function Schema.normalize(config)
    local center = config.app_center
    if type(center) == "table" and type(center.project) == "string" then
        local prefix = center.project:gsub("_", "-")
        if center.core_namespace == nil or center.core_namespace == "" then
            center.core_namespace = prefix .. "-core"
        end
        if center.apps_namespace == nil or center.apps_namespace == "" then
            center.apps_namespace = prefix .. "-apps"
        end
        local port = math.type(center.web_entry_port) == "integer" and center.web_entry_port or 18788
        if center.platform_web_target == nil or center.platform_web_target == "" then
            center.platform_web_target = "web-client." .. center.core_namespace .. ".svc.cluster.local:" .. port
        end
        if center.app_builder_addr == nil or center.app_builder_addr == "" then
            center.app_builder_addr = "app-builder." .. center.core_namespace .. ".svc.cluster.local:18095"
        end
    end
end

local function valid_namespace(value, field, loader)
    local ns = loader.string_field(value, field)
    assert(#ns <= 63 and ns:match("^[a-z0-9][a-z0-9-]*[a-z0-9]$"), "服务器配置 " .. field .. " 无效")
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
    valid_namespace(center.core_namespace, "app_center.core_namespace", loader)
    valid_namespace(center.apps_namespace, "app_center.apps_namespace", loader)
    loader.endpoint_field(center.sandbox_manager_addr, "app_center.sandbox_manager_addr")
    loader.endpoint_field(center.app_builder_addr, "app_center.app_builder_addr")
    loader.endpoint_field(center.platform_web_target, "app_center.platform_web_target")
    loader.integer_field(center.web_entry_port, "app_center.web_entry_port", 1, 65535)
    loader.string_field(center.deployer, "app_center.deployer")
    loader.boolean_field(center.crane_insecure, "app_center.crane_insecure")
    if center.crane_platform ~= nil then
        loader.string_field(center.crane_platform, "app_center.crane_platform")
    end
    if center.app_storage_class ~= nil then
        loader.string_field(center.app_storage_class, "app_center.app_storage_class")
    end
    assert(center.app_volume_access_mode == "ReadWriteOnce" or center.app_volume_access_mode == "ReadWriteMany",
        "服务器配置 app_center.app_volume_access_mode 必须是 ReadWriteOnce 或 ReadWriteMany")
    assert(loader.string_field(center.app_volume_size, "app_center.app_volume_size"):match("^%d+[MG]i$"),
        "服务器配置 app_center.app_volume_size 无效")
    local platform_apps = loader.table_field(center.platform_apps, "app_center.platform_apps")
    local count = #platform_apps
    assert(count <= 32, "服务器配置 app_center.platform_apps 数量过多")
    local total = 0
    for key in pairs(platform_apps) do
        total = total + 1
        assert(type(key) == "number" and key % 1 == 0 and key >= 1 and key <= count,
            "服务器配置 app_center.platform_apps 必须是连续数组")
    end
    assert(total == count, "服务器配置 app_center.platform_apps 必须是连续数组")
    local seen_apps = {}
    for index = 1, count do
        local label = "app_center.platform_apps[" .. index .. "]"
        local item = loader.table_field(platform_apps[index], label)
        for key in pairs(item) do
            assert(PLATFORM_APP_KEYS[key], "服务器配置 " .. label .. " 包含未知字段: " .. tostring(key))
        end
        local app_id = loader.string_field(item.app_id, label .. ".app_id")
        assert(Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id),
            "服务器配置 " .. label .. ".app_id 无效")
        assert(not seen_apps[app_id], "服务器配置 app_center.platform_apps 包含重复 app_id: " .. app_id)
        seen_apps[app_id] = true
        local name = loader.string_field(item.name, label .. ".name")
        local name_len = utf8.len(name)
        assert(name_len and name_len >= 1 and name_len <= 128 and not name:find("%c"),
            "服务器配置 " .. label .. ".name 无效")
        local image = loader.string_field(item.image, label .. ".image")
        assert(#image <= 255 and image:match("^[%w][%w./_:@%-]*$"),
            "服务器配置 " .. label .. ".image 无效")
    end
end

return Schema
