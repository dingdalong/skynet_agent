local Loader = require("config.loader")

local Platform = setmetatable({}, { __index = Loader })

---读取平台级默认运行参数（在底座默认段之上补充 common_root 协议目录）。
---@return table
function Platform.defaults()
    local skynet = require("skynet")
    local defaults = Loader.defaults()
    local common_root = assert(skynet.getenv("common_root"), "缺少平台配置 common_root")
    defaults.protocol = {
        agent_gateway_schema_dir = common_root .. "proto",
    }
    return defaults
end

---读取配置目录下的单个密钥或参数文件，去除末尾回车与换行；文件不存在时仅在 required=true 时报错。
---@param dir string
---@param filename string
---@param opts { required?: boolean, field?: string }?
---@return string?
function Platform.read_dir_file(dir, filename, opts)
    Loader.safe_absolute_path(dir, "config_dir")
    Loader.string_field(filename, "filename")
    local field = (type(opts) == "table" and opts.field) or (dir .. "/" .. filename)
    local path = dir:gsub("/+$", "") .. "/" .. filename
    local file, err = io.open(path, "rb")
    if not file then
        if type(opts) == "table" and opts.required then
            error(string.format("无法读取服务器配置 %s 指向的文件 %s: %s", field, path, tostring(err)))
        end
        return nil
    end
    local content = file:read("a")
    file:close()
    assert(type(content) == "string", string.format("无法读取服务器配置 %s 指向的文件 %s", field, path))
    local trimmed = content:gsub("[\r\n]+$", "")
    if trimmed == "" then
        if type(opts) == "table" and opts.required then
            error(string.format("服务器配置 %s 指向的文件为空: %s", field, path))
        end
        return nil
    end
    return trimmed
end

---构造平台核心节点 MongoDB 默认配置。
---@param service_name string?
---@return server.DatabaseConfig
function Platform.mongo_database(service_name)
    return Loader.mongo_database("skynet_agent", service_name)
end

---优先从 MONGO_CONFIG_DIR（统一 Secret 挂载目录 `/mongo-config/`）读取 MongoDB 配置；
---未设置时兼容回退至环境变量（供容器内集成与单元测试使用）。
---@return table?
function Platform.mongo_config_env()
    local dir = Loader.env("MONGO_CONFIG_DIR")
    if dir then
        local host = Platform.read_dir_file(dir, "host", { required = true, field = "database.host" })
        local raw_port = Platform.read_dir_file(dir, "port", { required = true, field = "database.port" })
        local username = Platform.read_dir_file(dir, "username", { required = true, field = "database.username" })
        local password = Platform.read_dir_file(dir, "password", { required = true, field = "database.password" })
        local authdb = Platform.read_dir_file(dir, "authdb", { required = false, field = "database.authdb" })
        local name = Platform.read_dir_file(dir, "name", { required = false, field = "database.name" })
        return {
            host = host,
            port = tonumber(raw_port) or raw_port,
            username = username,
            password = password,
            authdb = authdb,
            name = name,
        }
    end
    local base = Loader.mongo_database_env()
    local authdb = Loader.env("MONGO_AUTHDB")
    local name = Loader.env("MONGO_DB_NAME")
    if not base and not authdb and not name then
        return nil
    end
    local out = base or {}
    if authdb then out.authdb = authdb end
    if name then out.name = name end
    return out
end

---从 APP_DATABASE_CONFIG 环境变量构造应用节点专属数据库连接配置。
---@param service_name string?
---@param required boolean?
---@return server.DatabaseConfig?
function Platform.app_database(service_name, required)
    local settings = Loader.env("APP_DATABASE_CONFIG")
    assert(settings or not required, "业务节点缺少应用数据库连接配置")
    if not settings then
        return nil
    end
    local ok, assigned = pcall(require("cjson").decode, settings)
    assert(ok and type(assigned) == "table", "应用数据库连接配置无效")
    assigned.port = math.tointeger(assigned.port)
    assigned.service = service_name or "database.app"
    return assigned
end

---构造应用节点默认配置段。
---@return table
function Platform.application_defaults()
    return {}
end

---读取应用节点环境变量覆盖。
---@return table?
function Platform.application_env()
    local id = Loader.env("APP_ID")
    local schema = Loader.env("APP_SCHEMA")
    local instances = Loader.env_number("APP_INSTANCES")
    local key = Loader.env("APP_REGISTRATION_KEY")
    local slot = Loader.env("APP_SLOT")
    if not id and not schema and instances == nil and not key and not slot then
        return nil
    end
    return {
        id = id,
        schema = schema,
        instances = instances,
        key = key,
        slot = slot,
    }
end

---构造应用节点共享集群默认配置。
---@return server.ClusterConfig
function Platform.app_cluster()
    return {
        auth = "allowlist",
        bind_host = "127.0.0.1",
        port = 0,
        peers = {
            center = "127.0.0.1:18081",
        },
        exposed = {
            [".app_endpoint"] = {
                commands = {
                    hello = true,
                    request = true,
                    drain = true,
                    finish = true,
                    http_open = true,
                    http_write = true,
                    http_finish = true,
                    http_read = true,
                    http_abort = true,
                },
            },
        },
    }
end

---读取应用节点共享集群环境变量覆盖。
---@return table?
function Platform.app_cluster_env()
    local bind_host = Loader.env("CLUSTER_BIND_HOST")
    local port = Loader.env_number("APP_CLUSTER_PORT")
    local center = Loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    if not bind_host and port == nil and not center then
        return nil
    end
    return {
        bind_host = bind_host,
        port = port,
        peers = center and {
            center = center,
        } or nil,
    }
end

---规范化并校验应用节点公共配置段。
---@param config table
function Platform.normalize_application(config)
    local raw_app = config.application
    if raw_app == nil then
        raw_app = {}
    end
    local app = Loader.table_field(raw_app, "application")
    config.application = app
    if app.instances == nil then
        app.instances = config.worker_thread
    end
    if app.slot == nil then
        app.slot = "prod"
    end
end

---@param config table
function Platform.validate_application(config)
    local app = Loader.table_field(config.application, "application")
    Loader.integer_field(app.instances, "application.instances", 1, 32)
    assert(app.slot == "prod" or app.slot == "test", "服务器配置 application.slot 必须是 prod 或 test")
end

---平台级硬校验：强制拒绝 cluster.auth == "none"，并校验可选 protocol 与 key_file。
---@param config table
function Platform.validate_platform(config)
    if config.protocol ~= nil then
        local protocol = Loader.table_field(config.protocol, "protocol")
        Loader.string_field(protocol.agent_gateway_schema_dir, "protocol.agent_gateway_schema_dir")
    end
    if config.cluster ~= nil then
        assert(config.cluster.auth == "allowlist", "平台节点配置 cluster.auth 必须为 allowlist")
        if config.cluster.key_file ~= nil then
            Loader.string_field(config.cluster.key_file, "cluster.key_file")
        end
    end
end

---@param schema table|function?
---@return table
local function wrap_schema(schema)
    return {
        env = function()
            if type(schema) == "table" and schema.env then
                return schema.env(Platform)
            end
            return {}
        end,
        normalize = function(config)
            if type(schema) == "table" and schema.normalize then
                schema.normalize(config, Platform)
            end
        end,
        validate = function(config)
            Platform.validate_platform(config)
            if type(schema) == "function" then
                schema(config, Platform)
            elseif type(schema) == "table" and schema.validate then
                schema.validate(config, Platform)
            end
        end,
    }
end

---@param common table
---@param override table?
---@param schema table|function?
---@param env table?
---@return table
function Platform.build(common, override, schema, env)
    return Loader.build(common, override, wrap_schema(schema), env)
end

---@param schema table|function?
---@return table
function Platform.load(schema)
    return Loader.load(wrap_schema(schema))
end

return Platform
