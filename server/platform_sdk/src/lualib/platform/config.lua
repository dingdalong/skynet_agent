local Loader = require("config.loader")

local Platform = setmetatable({}, { __index = Loader })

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
    assigned.service = service_name or "database.base"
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
    if not id and not schema and instances == nil and not key then
        return nil
    end
    return {
        id = id,
        schema = schema,
        instances = instances,
        key = key,
    }
end

---构造应用节点共享集群默认配置。
---@return server.ClusterConfig
function Platform.app_cluster()
    return {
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
    local app = Loader.table_field(config.application or {}, "application")
    config.application = app
    app.instances = app.instances or config.worker_thread
end

---@param config table
function Platform.validate_application(config)
    local app = Loader.table_field(config.application, "application")
    Loader.integer_field(app.instances, "application.instances", 1, 32)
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
