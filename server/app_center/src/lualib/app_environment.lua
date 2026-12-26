local M = {}

M.MAX_SETTING_VALUE_BYTES = 4096

M.RESERVED = {
    APP_ID = true,
    APP_SLOT = true,
    APP_SCHEMA = true,
    APP_REGISTRATION_KEY = true,
    APP_DATABASE_CONFIG = true,
    APP_CENTER_PORT = true,
    APP_CENTER_ADDR = true,
    APP_BUILDER_ADDR = true,
    APP_CLUSTER_PORT = true,
    APP_PROJECT = true,
    APP_IMAGE = true,
    APP_SANDBOX_TOKEN = true,
    APP_DEPLOYER = true,
    PLATFORM_WEB_TARGET = true,
    WEB_ENTRY_PORT = true,
    SANDBOX_MANAGER_ADDR = true,
    SANDBOX_MANAGER_CLUSTER_ADDR = true,
    GATEWAY_CLUSTER_ADDR = true,
    CLUSTER_BIND_HOST = true,
    CORE_NAMESPACE = true,
    APPS_NAMESPACE = true,
    POD_IP = true,
    CRANE_INSECURE = true,
    CRANE_PLATFORM = true,
    NODE_CONTROL_DIR = true,
    SKYNET_CFG_OVERRIDE = true,
    SKYNET_DEBUG_CONSOLE_PORT = true,
    MONGO_HOST = true,
    MONGO_PORT = true,
    MONGO_AUTHDB = true,
    MONGO_DB_NAME = true,
    MONGO_CONFIG_DIR = true,
    MONGO_EGRESS_CIDRS = true,
    MONGO_ROOT_PASSWORD_FILE = true,
    MONGO_INITDB_ROOT_PASSWORD = true,
    MONGO_INITDB_ROOT_PASSWORD_FILE = true,
    DEPLOY_MODE = true,
    GITEA_ADMIN_DIR = true,
    GITEA_URL = true,
    GITEA_ORG = true,
    GITEA_REGISTRY_HOST = true,
    GITEA_INSECURE = true,
    GITEA_EGRESS_CIDRS = true,
    CLUSTER_KEY_FILE = true,
    PATH = true,
    HOME = true,
}

-- 禁止应用参数注入动态链接器环境变量（如 LD_PRELOAD、LD_LIBRARY_PATH）。
M.RESERVED_PREFIXES = { "LD_" }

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
---@param saved_values table<string, string>?
---@return string[]
function M.missing_required(deploy, saved_values)
    local missing = {}
    if type(deploy) ~= "table" or type(deploy.settings) ~= "table" then
        return missing
    end
    local values = type(saved_values) == "table" and saved_values or {}
    for _, def in ipairs(deploy.settings) do
        if def.required then
            local resolved = values[def.key]
            if resolved == nil and not def.secret then
                resolved = def.default_value
            end
            if type(resolved) ~= "string" or resolved == "" then
                missing[#missing + 1] = def.key
            end
        end
    end
    return missing
end

---@param deploy table?
---@param current_values table<string, string>?
---@param current_secrets table<string, boolean>?
---@param inputs table[]?
---@param opts { allow_missing_required?: boolean }?
---@return table<string, string> next_values
---@return table<string, boolean> next_secrets
---@return boolean changed
function M.apply_settings(deploy, current_values, current_secrets, inputs, opts)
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

    local seen_input = {}
    if type(inputs) == "table" then
        for _, item in ipairs(inputs) do
            assert(type(item) == "table", "参数项格式无效")
            local key = item.key
            assert(type(key) == "string" and defs[key], "参数键未在部署清单中声明: " .. tostring(key))
            assert(not seen_input[key], "参数更新包含重复键: " .. key)
            seen_input[key] = true

            local def = defs[key]
            if item.clear then
                next_values[key] = nil
                next_secrets[key] = nil
            else
                local value = item.value
                assert(type(value) == "string", "参数值必须是字符串: " .. key)
                assert(utf8.len(value), "参数值必须是合法 UTF-8: " .. key)
                assert(not value:find("[%z\r\n]"), "参数值不能包含 NUL 或换行: " .. key)
                assert(#value <= M.MAX_SETTING_VALUE_BYTES, "参数值超过 4 KiB 上限: " .. key)
                if def.secret and value == "" then
                    assert(next_values[key] ~= nil, "敏感参数不能为空字符串: " .. key)
                else
                    next_values[key] = value
                    if def.secret then
                        next_secrets[key] = true
                    else
                        next_secrets[key] = nil
                    end
                end
            end
        end
    end

    if not (type(opts) == "table" and opts.allow_missing_required == true) then
        local missing = M.missing_required(deploy, next_values)
        assert(#missing == 0, "缺少必填参数: " .. tostring(missing[1]))
    end

    local changed = false
    local old_values = type(current_values) == "table" and current_values or {}
    local old_secrets = type(current_secrets) == "table" and current_secrets or {}
    for key, value in pairs(next_values) do
        if old_values[key] ~= value or (old_secrets[key] == true) ~= (next_secrets[key] == true) then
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
---@param opts { omit_secret_defaults?: boolean }?
---@return table<string, string>
function M.resolve_env(deploy, saved_values, opts)
    local result = {}
    if type(deploy) ~= "table" or type(deploy.settings) ~= "table" then
        return result
    end
    local omit_secret_defaults = type(opts) == "table" and opts.omit_secret_defaults == true
    local values = type(saved_values) == "table" and saved_values or {}
    for _, def in ipairs(deploy.settings) do
        local key = def.key
        assert(M.valid_env_key(key) and not M.is_reserved(key), "运行参数名无效或属于平台保留键: " .. tostring(key))
        local value = values[key]
        if value == nil and not (omit_secret_defaults and def.secret) then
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

return M
