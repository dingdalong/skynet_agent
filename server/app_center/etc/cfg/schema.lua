local Frame = require("network.frame")

local Schema = {}

local PLATFORM_APP_KEYS = {
    app_id = true,
    name = true,
    image = true,
}

local function parse_bool_str(raw)
    if raw == nil then return nil end
    if raw == "1" or raw == "true" or raw == "yes" then return true end
    if raw == "0" or raw == "false" or raw == "no" then return false end
    return raw
end

local function env_bool(loader, name)
    return parse_bool_str(loader.env(name))
end

local function parse_cidr_list(raw)
    if raw == nil then return nil end
    if type(raw) ~= "string" then return raw end
    local items = {}
    for item in raw:gmatch("[^,%s]+") do
        if item ~= "" then
            items[#items + 1] = item
        end
    end
    return items
end

local function normalize_ipv4_cidr(raw, field)
    assert(type(raw) == "string" and raw ~= "", "服务器配置 " .. field .. " 包含空网段")
    local ip, prefix = raw:match("^([^/]+)/(%d+)$")
    if not ip then
        ip = raw
        prefix = "32"
    end
    local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    local mask = tonumber(prefix)
    assert(a and b and c and d and a <= 255 and b <= 255 and c <= 255 and d <= 255
        and mask and mask >= 0 and mask <= 32,
        "服务器配置 " .. field .. " 必须是合法 IPv4 地址或 CIDR: " .. tostring(raw))
    return string.format("%d.%d.%d.%d/%d", a, b, c, d, mask)
end

local function read_gitea_env(loader)
    local dir = loader.env("GITEA_ADMIN_DIR")
    local url = loader.env("GITEA_URL")
    local org = loader.env("GITEA_ORG")
    local registry_host = loader.env("GITEA_REGISTRY_HOST")
    local insecure = env_bool(loader, "GITEA_INSECURE")
    local username, password, token, egress_cidrs
    if dir then
        url = url or loader.read_dir_file(dir, "url", { required = false, field = "gitea.url" })
        org = org or loader.read_dir_file(dir, "org", { required = false, field = "gitea.org" })
        registry_host = registry_host
            or loader.read_dir_file(dir, "registry_host", { required = false, field = "gitea.registry_host" })
        if insecure == nil then
            insecure = parse_bool_str(loader.read_dir_file(dir, "insecure",
                { required = false, field = "gitea.insecure" }))
        end
        username = loader.read_dir_file(dir, "username", { required = false, field = "gitea.username" })
        password = loader.read_dir_file(dir, "password", { required = false, field = "gitea.password" })
        token = loader.read_dir_file(dir, "token", { required = false, field = "gitea.token" })
        egress_cidrs = parse_cidr_list(
            loader.read_dir_file(dir, "egress_cidrs", { required = false, field = "gitea_egress_cidrs" })
        )
    end
    if not dir and not url and not org and not registry_host and insecure == nil then
        return nil, egress_cidrs
    end
    if not url and not org and not registry_host and not username and not password and not token then
        return nil, egress_cidrs
    end
    return {
        url = url,
        org = org,
        registry_host = registry_host,
        insecure = insecure,
        username = username,
        password = password,
        token = token,
    }, egress_cidrs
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
        database = loader.mongo_config_env(),
    }
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local center_port = loader.env("APP_CENTER_PORT")
    local center_addr = loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    local gateway_cluster_addr = loader.cluster_peer("GATEWAY_CLUSTER_ADDR", "GATEWAY_CLUSTER_PORT")
    local sandbox_cluster_addr = loader.cluster_peer("SANDBOX_MANAGER_CLUSTER_ADDR", "SANDBOX_MANAGER_CLUSTER_PORT")
    local builder_cluster_addr = loader.cluster_peer("APP_BUILDER_CLUSTER_ADDR", "APP_BUILDER_CLUSTER_PORT")
    local key_file = loader.env("CLUSTER_KEY_FILE")
    if bind_host or center_port or center_addr or gateway_cluster_addr or sandbox_cluster_addr
        or builder_cluster_addr or key_file then
        env.cluster = {
            bind_host = bind_host,
            port = center_port and (tonumber(center_port) or center_port) or nil,
            key_file = key_file,
        }
        if center_addr or gateway_cluster_addr or sandbox_cluster_addr or builder_cluster_addr then
            env.cluster.peers = {
                center = center_addr,
                gateway = gateway_cluster_addr,
                sandbox_manager = sandbox_cluster_addr,
                app_builder = builder_cluster_addr,
            }
        end
    end
    local package_root = loader.env("CLIENT_PACKAGE_ROOT")
    local project = loader.env("APP_PROJECT")
    local core_namespace = loader.env("CORE_NAMESPACE")
    local apps_namespace = loader.env("APPS_NAMESPACE")
    local sandbox_addr = loader.cluster_peer("SANDBOX_MANAGER_ADDR", "SANDBOX_MANAGER_PORT")
    local platform_web_target = loader.env("PLATFORM_WEB_TARGET")
    local web_entry_port = loader.env("WEB_ENTRY_PORT")
    local deployer = loader.env("APP_DEPLOYER")
    local crane_insecure = env_bool(loader, "CRANE_INSECURE")
    local crane_platform = loader.env("CRANE_PLATFORM")
    local storage_class = loader.env("APP_STORAGE_CLASS")
    local volume_access_mode = loader.env("APP_VOLUME_ACCESS_MODE")
    local volume_size = loader.env("APP_VOLUME_SIZE")
    local deploy_mode = loader.env("DEPLOY_MODE")
    local mongo_cidrs = parse_cidr_list(loader.env("MONGO_EGRESS_CIDRS"))
    local mongo_dir = loader.env("MONGO_CONFIG_DIR")
    if mongo_cidrs == nil and mongo_dir then
        mongo_cidrs = parse_cidr_list(
            loader.read_dir_file(mongo_dir, "egress_cidrs", { required = false, field = "mongo_egress_cidrs" })
        )
    end
    local gitea_cfg, gitea_dir_cidrs = read_gitea_env(loader)
    local gitea_cidrs = parse_cidr_list(loader.env("GITEA_EGRESS_CIDRS"))
    if gitea_cidrs == nil then
        gitea_cidrs = gitea_dir_cidrs
    end
    local platform_apps = env_json_array(loader, "APP_CENTER_PLATFORM_APPS")
    if package_root or project or core_namespace or apps_namespace or sandbox_addr
        or platform_web_target or web_entry_port or deployer
        or crane_insecure ~= nil or crane_platform or storage_class or volume_access_mode or volume_size
        or deploy_mode or mongo_cidrs ~= nil or gitea_cidrs ~= nil or gitea_cfg ~= nil
        or platform_apps ~= nil then
        env.app_center = {
            client_package_root = package_root,
            project = project,
            core_namespace = core_namespace,
            apps_namespace = apps_namespace,
            sandbox_manager_addr = sandbox_addr,
            platform_web_target = platform_web_target,
            web_entry_port = web_entry_port and (tonumber(web_entry_port) or web_entry_port) or nil,
            deployer = deployer,
            crane_insecure = crane_insecure,
            crane_platform = crane_platform,
            app_storage_class = storage_class,
            app_volume_access_mode = volume_access_mode,
            app_volume_size = volume_size,
            deploy_mode = deploy_mode,
            mongo_egress_cidrs = mongo_cidrs,
            gitea_egress_cidrs = gitea_cidrs,
            gitea = gitea_cfg,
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
        if type(config.cluster) == "table" and type(config.cluster.peers) == "table"
            and (config.cluster.peers.app_builder == nil or config.cluster.peers.app_builder == "") then
            config.cluster.peers.app_builder = "app-builder." .. center.core_namespace .. ".svc:18096"
        end
        if center.deploy_mode == nil or center.deploy_mode == "" then
            center.deploy_mode = "local"
        end
        if type(center.mongo_egress_cidrs) == "table" then
            local norm = {}
            for i = 1, #center.mongo_egress_cidrs do
                norm[i] = normalize_ipv4_cidr(center.mongo_egress_cidrs[i], "app_center.mongo_egress_cidrs")
            end
            center.mongo_egress_cidrs = norm
        end
        if type(center.gitea_egress_cidrs) == "table" then
            local norm = {}
            for i = 1, #center.gitea_egress_cidrs do
                norm[i] = normalize_ipv4_cidr(center.gitea_egress_cidrs[i], "app_center.gitea_egress_cidrs")
            end
            center.gitea_egress_cidrs = norm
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
    assert(center.deploy_mode == "local" or center.deploy_mode == "external-local",
        "服务器配置 app_center.deploy_mode 必须是 local 或 external-local")
    loader.table_field(center.mongo_egress_cidrs, "app_center.mongo_egress_cidrs")
    for i = 1, #center.mongo_egress_cidrs do
        normalize_ipv4_cidr(center.mongo_egress_cidrs[i], "app_center.mongo_egress_cidrs")
    end
    loader.table_field(center.gitea_egress_cidrs, "app_center.gitea_egress_cidrs")
    for i = 1, #center.gitea_egress_cidrs do
        normalize_ipv4_cidr(center.gitea_egress_cidrs[i], "app_center.gitea_egress_cidrs")
    end
    if center.gitea ~= nil then
        local gitea = loader.table_field(center.gitea, "app_center.gitea")
        local url = loader.string_field(gitea.url, "app_center.gitea.url")
        assert(url:match("^https?://[^%s%c]+$"), "服务器配置 app_center.gitea.url 必须是合法 http/https URL")
        loader.string_field(gitea.org, "app_center.gitea.org")
        loader.string_field(gitea.registry_host, "app_center.gitea.registry_host")
        if gitea.insecure == nil then
            gitea.insecure = url:sub(1, 7) == "http://"
        else
            loader.boolean_field(gitea.insecure, "app_center.gitea.insecure")
        end
        if url:sub(1, 8) == "https://" then
            assert(gitea.insecure == false, "HTTPS Gitea 禁止开启 insecure")
        end
    end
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
