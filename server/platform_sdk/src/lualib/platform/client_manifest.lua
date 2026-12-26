---子应用客户端包清单、动作 schema、网络来源与文件完整性共享校验模块（app_builder 与 app_center 共用单一真源）。
local crypto = require("helper.crypto")
local Frame = require("network.frame")
local StoreMeta = require("platform.store_meta")
local lfs = require("lfs")

-- 独立实例区分 JSON 数组与对象；宿主按对象解码 actions、files 等字段，空数组也会被拒绝。
local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.MAX_MANIFEST_BYTES = 64 * 1024
M.MAX_FILE_BYTES = 16 * 1024 * 1024
M.MAX_PACKAGE_BYTES = 64 * 1024 * 1024
M.MAX_FILES = 256
M.MAX_ENTRIES = 512

local SCHEMA_KEYWORDS = {
    type = true,
    properties = true,
    required = true,
    additionalProperties = true,
    items = true,
    enum = true,
    minimum = true,
    maximum = true,
    minLength = true,
    maxLength = true,
    maxItems = true,
}

local SCHEMA_TYPES = {
    object = true,
    array = true,
    string = true,
    number = true,
    integer = true,
    boolean = true,
    null = true,
}

---@param value any
---@return boolean
function M.is_array(value)
    return type(value) == "table" and getmetatable(value) == strict.array_mt
end

---@param value any
---@return boolean
function M.is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

local function count_keys(value)
    local count = 0
    for _ in pairs(value) do
        count = count + 1
    end
    return count
end

---校验单行 UTF-8 文本长度范围并拒绝控制字符。
---@param value any
---@param min_chars integer
---@param max_chars integer
---@return boolean
function M.valid_text(value, min_chars, max_chars)
    local length = type(value) == "string" and utf8.len(value)
    return length ~= nil and length >= min_chars and length <= max_chars and not value:find("%c")
end

---校验 SHA-256 十六进制摘要（64 位小写）。
---@param value any
---@return boolean
function M.valid_digest(value)
    return type(value) == "string" and #value == 64 and value:match("^[0-9a-f]+$") ~= nil
end

---校验包内相对路径安全（非空、UTF-8、无反斜杠/控制字符/绝对前缀/..）。
---@param path any
---@return boolean
function M.safe_path(path)
    if type(path) ~= "string" or path == "" or #path > 1024 or not utf8.len(path)
        or path:find("[\\%c]") or path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true)
    then
        return false
    end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." then
            return false
        end
    end
    return true
end

---校验客户端声明的外部 WebSocket 来源（仅允许 wss:// 或回环 ws://，端口前冒号必选且范围 1..65535）。
---@param origin any
---@return boolean
function M.valid_origin(origin)
    if not M.valid_text(origin, 1, 255) then
        return false
    end
    local scheme, authority = origin:match("^(wss?)://([^/]+)/?$")
    if not authority then
        return false
    end
    local host, port = authority:match("^(%[[%x:]+%]):(%d+)$")
    if not host then
        host = authority:match("^(%[[%x:]+%])$")
        port = ""
    end
    if not host then
        host, port = authority:match("^([%w%.%-]+):(%d+)$")
    end
    if not host then
        host = authority:match("^([%w%.%-]+)$")
        port = ""
    end
    if not host or (port ~= "" and not (tonumber(port) >= 1 and tonumber(port) <= 65535)) then
        return false
    end
    return scheme == "wss" or host == "localhost" or host == "127.0.0.1" or host == "[::1]"
end

---校验子应用权限白名单（禁止宿主保留权限）。
---@param permission any
---@return boolean
function M.valid_permission(permission)
    if not M.valid_text(permission, 1, 160) then
        return false
    end
    if permission == "storage" or permission == "network" or permission == "gateway" or permission == "user.identity" then
        return true
    end
    local target = permission:match("^apps%.call:([a-z0-9%-]+):[a-z][a-zA-Z0-9.]*$")
    return target ~= nil and Frame.valid_app(target)
end

local function validate_list(values, limit, validator, message)
    assert(M.is_array(values) and #values <= limit, message)
    local entries, seen = 0, {}
    for index, value in pairs(values) do
        assert(math.type(index) == "integer" and index >= 1 and index <= #values
            and validator(value) and not seen[value], message)
        seen[value], entries = true, entries + 1
    end
    assert(entries == #values, message)
end

local function bounded_int(value, limit)
    return type(value) == "number" and value == math.floor(value) and value >= 0 and value <= limit
end

-- 与宿主 Schema.validate 一致：枚举值必须满足去掉 enum 后的同一 schema。
local function check_action_value(value, schema, depth)
    assert(depth < 16, "动作 schema 枚举值过深")
    local kind = schema.type
    if kind == "object" then
        assert(M.is_object(value), "动作 schema 枚举值类型不符")
        local properties = schema.properties or {}
        for _, key in ipairs(schema.required or {}) do
            assert(value[key] ~= nil, "动作 schema 枚举值缺少字段")
        end
        for key, item in pairs(value) do
            assert(properties[key], "动作 schema 枚举值包含未知字段")
            check_action_value(item, properties[key], depth + 1)
        end
    elseif kind == "array" then
        assert(M.is_array(value) and #value <= (schema.maxItems or 1024), "动作 schema 枚举值数组无效")
        for _, item in ipairs(value) do
            check_action_value(item, schema.items, depth + 1)
        end
    elseif kind == "string" then
        local length = type(value) == "string" and utf8.len(value)
        assert(length and length >= (schema.minLength or 0) and length <= (schema.maxLength or 65536),
            "动作 schema 枚举字符串无效")
    elseif kind == "number" or kind == "integer" then
        assert(type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
            and (kind ~= "integer" or value == math.floor(value))
            and value >= (schema.minimum or -math.huge) and value <= (schema.maximum or math.huge),
            "动作 schema 枚举数值无效")
    elseif kind == "boolean" then
        assert(type(value) == "boolean", "动作 schema 枚举值类型不符")
    else
        assert(value == strict.null, "动作 schema 枚举值类型不符")
    end
end

-- 与宿主 Schema.check 保持同一封闭子集，避免批准宿主必然拒绝的动作声明。
---校验动作入参/出参 schema 是否属于平台封闭子集。
---@param schema any
---@param depth integer?
function M.check_action_schema(schema, depth)
    depth = depth or 0
    assert(depth < 16 and M.is_object(schema), "动作 schema 无效")
    for key in pairs(schema) do
        assert(SCHEMA_KEYWORDS[key], "动作 schema 含不支持的关键字")
    end
    local kind = schema.type
    assert(SCHEMA_TYPES[kind], "动作 schema 类型无效")
    assert((kind == "object" or (schema.properties == nil and schema.required == nil
            and schema.additionalProperties == nil))
        and (kind == "array" or (schema.items == nil and schema.maxItems == nil))
        and (kind == "string" or (schema.minLength == nil and schema.maxLength == nil))
        and ((kind == "number" or kind == "integer") or (schema.minimum == nil and schema.maximum == nil)),
        "动作 schema 关键字与类型不符")
    if kind == "object" then
        assert(schema.additionalProperties == false and (schema.properties == nil or M.is_object(schema.properties))
            and (schema.required == nil or M.is_array(schema.required)), "动作 schema 对象必须禁止额外字段")
        local properties, required = schema.properties or {}, schema.required or {}
        assert(count_keys(properties) <= 64, "动作 schema 属性过多")
        for key, child in pairs(properties) do
            local length = utf8.len(key)
            assert(length and length >= 1 and length <= 128 and M.is_object(child), "动作 schema 属性无效")
            M.check_action_schema(child, depth + 1)
        end
        local seen = {}
        for _, key in ipairs(required) do
            assert(type(key) == "string" and properties[key] and not seen[key], "动作 schema 必填字段无效")
            seen[key] = true
        end
        assert(#required == count_keys(required), "动作 schema 必填字段无效")
    end
    if kind == "array" then
        assert(M.is_object(schema.items), "动作 schema 数组缺少 items")
        M.check_action_schema(schema.items, depth + 1)
    end
    for key, limit in pairs({ minLength = 65536, maxLength = 65536, maxItems = 1024 }) do
        assert(schema[key] == nil or bounded_int(schema[key], limit), "动作 schema 边界无效")
    end
    for _, key in ipairs({ "minimum", "maximum" }) do
        local value = schema[key]
        assert(value == nil or (type(value) == "number" and value == value and value ~= math.huge
            and value ~= -math.huge), "动作 schema 数值边界无效")
    end
    assert((schema.minLength or 0) <= (schema.maxLength or 65536)
        and (schema.minimum or -math.huge) <= (schema.maximum or math.huge), "动作 schema 边界颠倒")
    if schema.enum ~= nil then
        assert(M.is_array(schema.enum) and #schema.enum >= 1 and #schema.enum <= 64
            and #schema.enum == count_keys(schema.enum), "动作 schema 枚举无效")
        local base = {}
        for key, value in pairs(schema) do
            if key ~= "enum" then
                base[key] = value
            end
        end
        for _, choice in ipairs(schema.enum) do
            check_action_value(choice, base, depth)
        end
    end
end

---校验应用清单中的 actions 声明对象。
---@param actions any
function M.validate_actions(actions)
    assert(M.is_object(actions) and count_keys(actions) <= 64, "应用动作声明必须是对象")
    for name, action in pairs(actions) do
        assert(type(name) == "string" and #name <= 64 and name:match("^[a-z][a-zA-Z0-9.]*$")
            and M.is_object(action) and M.valid_text(action.title, 1, 128), "应用动作名称或标题无效")
        M.check_action_schema(action.input, 0)
        M.check_action_schema(action.output, 0)
    end
end

-- 包内路径限定为可移植的 ASCII 名称，并按 macOS 默认文件系统的大小写不敏感规则检查冲突。
---登记包内路径，校验字符集与大小写不敏感冲突。
---@param claims table<string, { path: string, kind: string }>
---@param path string
---@param is_dir boolean
function M.claim_portable_path(claims, path, is_dir)
    for segment in path:gmatch("[^/]+") do
        assert(segment:match("^[%w._@+~-]+$"), "应用包路径只能使用字母、数字和 ._@+~- 字符")
    end
    local key, kind = path:lower(), is_dir and "directory" or "file"
    local previous = claims[key]
    assert(not previous or (previous.path == path and previous.kind == "directory" and kind == "directory"),
        "应用包路径仅大小写不同或文件与目录同名")
    claims[key] = { path = path, kind = kind }
end

---全面校验已解包的客户端目录（目录结构、大小限制、manifest 字段、SHA-256 摘要与商店素材）。
---@param client_dir string
---@param app_id string
---@return table
function M.validate_directory(client_dir, app_id)
    local files, claims, entries, total = {}, {}, 0, 0
    local function walk(abs_dir, rel_prefix)
        local names = {}
        for name in lfs.dir(abs_dir) do
            if name ~= "." and name ~= ".." then
                names[#names + 1] = name
            end
        end
        table.sort(names)
        for _, name in ipairs(names) do
            entries = entries + 1
            assert(entries <= M.MAX_ENTRIES, "应用包条目过多")
            local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
            assert(M.safe_path(rel), "归档路径无效")
            local full = abs_dir .. "/" .. name
            local attr = assert(lfs.symlinkattributes(full))
            local is_dir = attr.mode == "directory"
            assert(is_dir or attr.mode == "file", "客户端包仅允许普通文件或目录")
            M.claim_portable_path(claims, rel, is_dir)
            if is_dir then
                walk(full, rel)
            else
                local size = attr.size or 0
                local limit = rel == "manifest.json" and M.MAX_MANIFEST_BYTES or M.MAX_FILE_BYTES
                assert(size <= limit and total + size <= M.MAX_PACKAGE_BYTES, "应用文件或应用包过大")
                files[rel] = true
                total = total + size
            end
        end
    end
    walk(client_dir, "")

    assert(files["manifest.json"], "缺少必填普通文件 client/manifest.json")
    local manifest_path = client_dir .. "/manifest.json"
    local mf <close> = assert(io.open(manifest_path, "rb"), "无法读取应用清单")
    local raw = assert(mf:read(M.MAX_MANIFEST_BYTES + 1), "应用清单为空")
    assert(#raw > 0 and #raw <= M.MAX_MANIFEST_BYTES, "应用清单大小无效")

    local ok, manifest = pcall(strict.decode, raw)
    assert(ok and M.is_object(manifest), "应用清单必须是 JSON 对象")
    assert(manifest.id == app_id and manifest.schemaVersion == 1 and manifest.stateVersion == 1
        and manifest.minimumHostVersion == 1, "应用清单标识或版本无效")
    assert(M.valid_text(manifest.name, 1, 64) and M.valid_text(manifest.version, 1, 64)
        and manifest.version:match("^%d+%.%d+%.%d+$")
        and (manifest.description == nil or StoreMeta.valid_single_line(manifest.description, 0,
            StoreMeta.MAX_DESCRIPTION_CHARS)), "应用清单文本无效")
    validate_list(manifest.permissions, 64, M.valid_permission, "应用权限无效")
    validate_list(manifest.networkOrigins, 16, M.valid_origin, "应用网络来源无效")
    assert(manifest.sessionDefaults == nil or M.is_object(manifest.sessionDefaults), "应用会话默认值必须是对象")
    M.validate_actions(manifest.actions)
    assert(M.is_object(manifest.files) and manifest.files["ui/index.html"] and manifest.files["runtime.js"],
        "应用包缺少入口文件")

    local count = 0
    files["manifest.json"] = nil
    for rel, expected_digest in pairs(manifest.files) do
        count = count + 1
        assert(count <= M.MAX_FILES and M.safe_path(rel) and rel ~= "manifest.json"
            and M.valid_digest(expected_digest) and files[rel], "应用清单文件无效")
        files[rel] = nil
    end
    assert(not next(files), "应用包包含清单外文件")

    for rel, expected_digest in pairs(manifest.files) do
        local f <close> = assert(io.open(client_dir .. "/" .. rel, "rb"), "无法读取待摘要文件: " .. rel)
        local body = assert(f:read("a"))
        assert(crypto.sha256_hex(body) == expected_digest, "应用文件摘要不匹配")
    end

    local store_meta = StoreMeta.validate_manifest_store(manifest, function(rel)
        if not manifest.files[rel] then
            return nil
        end
        local file <close> = io.open(client_dir .. "/" .. rel, "rb")
        if not file then
            return nil
        end
        return file:read("a")
    end, {
        strict = false,
        is_object = M.is_object,
        is_array = M.is_array,
    })

    local digest = crypto.sha256_hex(raw)
    return {
        name = manifest.name,
        version = manifest.version,
        description = manifest.description,
        digest = digest,
        build = digest:sub(1, 12),
        size = total,
        permissions = manifest.permissions,
        network_origins = manifest.networkOrigins,
        category = store_meta.category,
        introduction = store_meta.introduction,
        release_notes = store_meta.release_notes,
        icon = store_meta.icon,
        screenshots = store_meta.screenshots,
    }
end

return M
