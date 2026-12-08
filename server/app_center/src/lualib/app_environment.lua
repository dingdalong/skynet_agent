local lfs = require("lfs")
local Frame = require("network.frame")

local M = {}

M.MAX_SETTING_VALUE_BYTES = 4096

M.RESERVED = {
    APP_ID = true,
    APP_REGISTRATION_KEY = true,
    APP_DATABASE_CONFIG = true,
    APP_CENTER_PORT = true,
    APP_CENTER_ADDR = true,
    APP_CLUSTER_PORT = true,
    APP_PROJECT = true,
    APP_IMAGE = true,
    APP_MANIFEST_ROOT = true,
    APP_ENVIRONMENT = true,
    APP_SANDBOX_TOKEN = true,
    SANDBOX_MANAGER_ADDR = true,
    CLUSTER_BIND_HOST = true,
    NODE_CONTROL_DIR = true,
    SKYNET_CFG_OVERRIDE = true,
    SKYNET_DEBUG_CONSOLE_PORT = true,
    MONGO_HOST = true,
    MONGO_PORT = true,
    MONGO_ROOT_PASSWORD = true,
    MONGO_ROOT_PASSWORD_FILE = true,
    MONGO_INITDB_ROOT_PASSWORD = true,
    MONGO_INITDB_ROOT_PASSWORD_FILE = true,
    CLUSTER_KEY_FILE = true,
    -- 阶段 1、2 仍由 App Center 调用 docker compose，禁止覆盖命令查找与 Docker/Compose 控制键。
    PATH = true,
    HOME = true,
}

M.RESERVED_PREFIXES = { "DOCKER_", "COMPOSE_", "LD_" }

---@param key string
---@return boolean
function M.is_reserved(key)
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

---@param key any
---@return boolean
function M.valid_env_key(key)
    return type(key) == "string" and #key >= 1 and #key <= 64 and key:match("^[A-Z_][A-Z0-9_]*$") ~= nil
end

---@param deploy table?
---@return table<string, table>
function M.setting_defs_by_key(deploy)
    local defs = {}
    if type(deploy) == "table" and type(deploy.settings) == "table" then
        for _, def in ipairs(deploy.settings) do
            if type(def) == "table" and type(def.key) == "string" then
                defs[def.key] = def
            end
        end
    end
    return defs
end

---@param deploy table?
---@param current_values table<string, string>?
---@param current_secrets table<string, boolean>?
---@param inputs table[]?
---@return table<string, string> next_values
---@return table<string, boolean> next_secrets
---@return boolean changed
function M.apply_settings(deploy, current_values, current_secrets, inputs)
    local defs = M.setting_defs_by_key(deploy)
    local next_values = {}
    local next_secrets = {}
    if type(current_values) == "table" then
        for key, value in pairs(current_values) do
            if defs[key] and type(value) == "string" then
                next_values[key] = value
                if defs[key].secret or (type(current_secrets) == "table" and current_secrets[key]) then
                    next_secrets[key] = true
                end
            end
        end
    end

    if inputs ~= nil then
        assert(type(inputs) == "table", "运行参数列表无效")
        local seen = {}
        for _, item in ipairs(inputs) do
            assert(type(item) == "table", "运行参数条目无效")
            local key = item.key
            assert(M.valid_env_key(key) and not M.is_reserved(key), "运行参数名无效或属于平台保留键: " .. tostring(key))
            assert(not seen[key], "运行参数包含重复键: " .. key)
            seen[key] = true
            local def = defs[key]
            assert(def ~= nil, "运行参数未在部署清单中声明: " .. key)
            if item.clear == true then
                next_values[key] = nil
                next_secrets[key] = nil
            else
                local value = item.value
                if value == nil then value = "" end
                assert(type(value) == "string" and #value <= M.MAX_SETTING_VALUE_BYTES and not value:find("%z"),
                    "运行参数值无效: " .. key)
                if def.secret then
                    if value ~= "" then
                        next_values[key] = value
                        next_secrets[key] = true
                    end
                else
                    next_values[key] = value
                end
            end
        end
    end

    for _, def in ipairs(type(deploy) == "table" and deploy.settings or {}) do
        if def.required then
            local effective = next_values[def.key]
            if effective == nil then
                effective = def.default_value
            end
            assert(type(effective) == "string" and effective ~= "", "缺少必填参数: " .. def.key)
        end
    end

    local changed = false
    local old_values = type(current_values) == "table" and current_values or {}
    for key, value in pairs(next_values) do
        if old_values[key] ~= value then
            changed = true
            break
        end
    end
    if not changed then
        for key in pairs(old_values) do
            if next_values[key] == nil then
                changed = true
                break
            end
        end
    end

    return next_values, next_secrets, changed
end

---@param deploy table?
---@param saved_values table<string, string>?
---@return table<string, string>
function M.resolve_env(deploy, saved_values)
    local result = {}
    if type(deploy) ~= "table" or type(deploy.settings) ~= "table" then
        return result
    end
    local values = type(saved_values) == "table" and saved_values or {}
    for _, def in ipairs(deploy.settings) do
        local key = def.key
        assert(M.valid_env_key(key) and not M.is_reserved(key), "运行参数名无效或属于平台保留键: " .. tostring(key))
        local value = values[key]
        if value == nil then
            value = def.default_value
        end
        if type(value) == "string" then
            result[key] = value
        end
    end
    return result
end

---@param approved_deploy table?
---@param pending_deploy table?
---@param saved_values table<string, string>?
---@param saved_secrets table<string, boolean>?
---@return table[]
function M.mask_settings(approved_deploy, pending_deploy, saved_values, saved_secrets)
    local approved_defs = M.setting_defs_by_key(approved_deploy)
    local pending_defs = M.setting_defs_by_key(pending_deploy)
    local keys = {}
    local seen = {}
    for _, source in ipairs({ approved_defs, pending_defs }) do
        for key in pairs(source) do
            if not seen[key] then
                seen[key] = true
                keys[#keys + 1] = key
            end
        end
    end
    table.sort(keys)
    local values = type(saved_values) == "table" and saved_values or {}
    local secrets = type(saved_secrets) == "table" and saved_secrets or {}
    local masked = {}
    for _, key in ipairs(keys) do
        local is_secret = (approved_defs[key] and approved_defs[key].secret)
            or (pending_defs[key] and pending_defs[key].secret)
            or secrets[key] == true
        local raw = values[key]
        if is_secret then
            masked[#masked + 1] = {
                key = key,
                value = "",
                configured = type(raw) == "string" and raw ~= "",
            }
        else
            masked[#masked + 1] = {
                key = key,
                value = type(raw) == "string" and raw or "",
                configured = type(raw) == "string",
            }
        end
    end
    return masked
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
---并由平台统一管理单私有卷挂载与内存上限。
---@param service string 与应用 ID 同名的主服务
---@param container_name string
---@param labels table<string, string>
---@param image string 已批准的镜像 ID
---@param environment table<string, string> 只交给主服务的环境变量
---@param options { memory_mib?: integer, volume?: { name: string, mount_path: string } }?
---@return table
function M.main_service_overlay(service, container_name, labels, image, environment, options)
    local escaped = {}
    for key, value in pairs(environment) do
        -- Compose 也会对覆盖层里的字符串做变量插值。
        escaped[key] = value:gsub("%$", "$$")
    end
    local spec = {
        image = image,
        container_name = container_name,
        labels = labels,
        network_mode = "host",
        environment = escaped,
    }
    local overlay = {
        services = {
            [service] = spec,
        },
    }
    if type(options) == "table" then
        if options.memory_mib ~= nil then
            spec.mem_limit = tostring(options.memory_mib) .. "m"
        end
        if type(options.volume) == "table" then
            local vol_name = assert(options.volume.name, "缺少私有卷名")
            local mount_path = assert(options.volume.mount_path, "缺少私有卷挂载路径")
            spec.volumes = { vol_name .. ":" .. mount_path }
            overlay.volumes = {
                [vol_name] = { external = true },
            }
        end
    end
    return overlay
end

---为未挂载清单的单容器应用生成默认 Compose 定义，经 stdin 交由 docker compose 统一启停。
---@param service string 与应用 ID 同名的主服务
---@param container_name string
---@param labels table<string, string>
---@param image string 已批准的镜像 ID
---@param environment table<string, string>
---@param options { memory_mib?: integer, volume?: { name: string, mount_path: string } }?
---@return table
function M.default_compose(service, container_name, labels, image, environment, options)
    local overlay = M.main_service_overlay(service, container_name, labels, image, environment, options)
    local spec = overlay.services[service]
    spec.init = true
    spec.cap_drop = { "ALL" }
    spec.security_opt = { "no-new-privileges:true" }
    return overlay
end

return M
