local lfs = require("lfs")
local Frame = require("network.frame")

local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.RESERVED = {
    APP_ID = true,
    APP_REGISTRATION_KEY = true,
    APP_DATABASE_CONFIG = true,
    APP_CENTER_PORT = true,
    APP_PROJECT = true,
    APP_IMAGE = true,
    APP_MANIFEST_ROOT = true,
    APP_ENVIRONMENT = true,
    NODE_CONTROL_DIR = true,
    SKYNET_CFG_OVERRIDE = true,
    SKYNET_DEBUG_CONSOLE_PORT = true,
    MONGO_HOST = true,
    MONGO_PORT = true,
    MONGO_ROOT_PASSWORD = true,
    CLUSTER_KEY_FILE = true,
    -- 附加变量也是 App Center 执行 docker compose 时的插值环境，不能改变命令查找和 Docker CLI 行为。
    PATH = true,
    HOME = true,
}

M.RESERVED_PREFIXES = { "DOCKER_", "COMPOSE_", "LD_" }

---@param key string
---@return boolean
local function reserved(key)
    if M.RESERVED[key] then
        return true
    end
    for _, prefix in ipairs(M.RESERVED_PREFIXES) do
        if key:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

local function is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

---@param environments any
---@return table<string, table<string, string>>
function M.validate(environments)
    assert(is_object(environments), "服务器配置 app_center.app_environment 必须是 JSON 对象")
    for app_id, entries in pairs(environments) do
        assert(
            Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id),
            "服务器配置 app_center.app_environment 包含无效应用 ID: " .. tostring(app_id)
        )
        assert(
            is_object(entries),
            "服务器配置 app_center.app_environment." .. app_id .. " 必须是对象"
        )
        for key, value in pairs(entries) do
            assert(
                type(key) == "string" and key:match("^[A-Z_][A-Z0-9_]*$"),
                "服务器配置 app_center.app_environment." .. app_id .. " 环境变量名无效: " .. tostring(key)
            )
            assert(
                not reserved(key),
                "服务器配置 app_center.app_environment 不能覆盖平台保留键: " .. key
            )
            assert(
                type(value) == "string" and not value:find("%z"),
                "服务器配置 app_center.app_environment." .. app_id .. "." .. key .. " 必须是有效字符串"
            )
        end
    end
    return environments
end

---@param raw string?
---@return table<string, table<string, string>>
function M.parse(raw)
    if raw == nil or raw == "" then
        return {}
    end
    assert(type(raw) == "string", "服务器配置 APP_ENVIRONMENT 必须是字符串")
    local ok, decoded = pcall(strict.decode, raw)
    assert(ok, "服务器配置 APP_ENVIRONMENT 不是有效的 JSON")
    return M.validate(decoded)
end

---@param environments table<string, table<string, string>>?
---@param app_id string
---@return table<string, string>
function M.for_app(environments, app_id)
    local result = {}
    local entries = environments and environments[app_id]
    if entries then
        for key, value in pairs(entries) do
            result[key] = value
        end
    end
    return result
end

---@param manifest_root string
---@param app_id string
---@return string?
function M.manifest_path(manifest_root, app_id)
    assert(
        type(manifest_root) == "string"
        and manifest_root:match("^/[%w_./-]+$")
        and not manifest_root:find("..", 1, true),
        "应用部署清单目录无效"
    )
    assert(Frame.valid_app(app_id), "应用 ID 无效")
    local root = manifest_root:gsub("/+$", "")
    local path = root .. "/" .. app_id .. "/compose.yaml"
    if lfs.attributes(path, "mode") == "file" then
        return path
    end
    return nil
end

---生成 Compose 主服务覆盖层。App Center 按容器名和标签识别应用，应用以回环地址向 App Center 注册，
---所以这三项由平台统一设置。Compose 会把覆盖层中的列表追加到清单原值后，权限限制等列表字段留给清单声明。
---@param service string 与应用 ID 同名的主服务
---@param container_name string
---@param labels table<string, string>
---@param image string 已批准的镜像 ID
---@param environment table<string, string> 只交给主服务的环境变量
---@return table
function M.main_service_overlay(service, container_name, labels, image, environment)
    local escaped = {}
    for key, value in pairs(environment) do
        -- Compose 也会对覆盖层里的字符串做变量插值。
        escaped[key] = value:gsub("%$", "$$")
    end
    return {
        services = {
            [service] = {
                image = image,
                container_name = container_name,
                labels = labels,
                network_mode = "host",
                environment = escaped,
            },
        },
    }
end

---为未挂载清单的单容器应用生成默认 Compose 定义，经 stdin 交由 docker compose 统一启停。
---@param service string 与应用 ID 同名的主服务
---@param container_name string
---@param labels table<string, string>
---@param image string 已批准的镜像 ID
---@param environment table<string, string>
---@return table
function M.default_compose(service, container_name, labels, image, environment)
    local overlay = M.main_service_overlay(service, container_name, labels, image, environment)
    local spec = overlay.services[service]
    spec.init = true
    spec.cap_drop = { "ALL" }
    spec.security_opt = { "no-new-privileges:true" }
    return overlay
end

return M
