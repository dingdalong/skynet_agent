local agent_archive = require("agent_archive")
local crypto = require("helper.crypto")
local Frame = require("network.frame")
local StoreMeta = require("platform.store_meta")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local unistd = require("posix.unistd")

local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.MAX_FILES = 1024
M.MAX_FILE_BYTES = 16 * 1024 * 1024
M.MAX_TOTAL_BYTES = 96 * 1024 * 1024
M.MAX_MANIFEST_BYTES = 64 * 1024
M.MAX_DEPLOY_BYTES = 64 * 1024

local TOP_LEVEL_DEPLOY_KEYS = {
    schemaVersion = true,
    main = true,
    settings = true,
    sandboxes = true,
}

local MAIN_KEYS = {
    schema = true,
    memoryMiB = true,
    egress = true,
    volume = true,
}

local SETTING_KEYS = {
    title = true,
    default = true,
    secret = true,
    required = true,
}

local FORBIDDEN_MOUNT_ROOTS = {
    "/bin", "/boot", "/client-packages", "/cluster", "/dev", "/etc", "/lib", "/lib64",
    "/manifests", "/mongo-secret", "/opt/skynet", "/proc", "/root", "/run", "/sbin",
    "/sys", "/tmp", "/usr", "/var/run",
}

local RESERVED_ENV = {
    APP_ID = true,
    APP_SCHEMA = true,
    APP_SLOT = true,
    APP_REGISTRATION_KEY = true,
    APP_DATABASE_CONFIG = true,
    APP_CENTER_PORT = true,
    APP_CENTER_ADDR = true,
    APP_CLUSTER_PORT = true,
    APP_PROJECT = true,
    APP_IMAGE = true,
    APP_SANDBOX_TOKEN = true,
    APP_DEPLOYER = true,
    APP_BUILDER_ADDR = true,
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
    MONGO_ROOT_PASSWORD_FILE = true,
    MONGO_INITDB_ROOT_PASSWORD = true,
    MONGO_INITDB_ROOT_PASSWORD_FILE = true,
    CLUSTER_KEY_FILE = true,
    PATH = true,
    HOME = true,
}

local function is_array(value)
    return type(value) == "table" and getmetatable(value) == strict.array_mt
end

local function is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

local function ensure_dir(path)
    local current = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        current = (current == "" or current == "/") and (current .. part) or (current .. "/" .. part)
        local mode = lfs.symlinkattributes(current, "mode")
        if not mode then
            assert(lfs.mkdir(current), "创建目录失败: " .. current)
        elseif mode ~= "directory" then
            error("路径不是目录: " .. current)
        end
    end
end

function M.remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode ~= "directory" then
        os.remove(path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            M.remove_tree(path .. "/" .. item)
        end
    end
    lfs.rmdir(path)
end

local function normalize_archive_path(raw)
    if type(raw) ~= "string" or raw == "" or #raw > 1024 or not utf8.len(raw) then
        return nil
    end
    if raw:find("[\\%c]") then
        return nil
    end
    local path = raw:gsub("^%./+", "")
    if path == "" or path == "." then
        return ""
    end
    if path:sub(1, 1) == "/" or path:find("//", 1, true) then
        return nil
    end
    path = path:gsub("/+$", "")
    if path == "" then
        return ""
    end
    for seg in path:gmatch("[^/]+") do
        if seg == "." or seg == ".." then
            return nil
        end
    end
    return path
end

local function allowed_bundle_path(path, kind)
    if path == "deploy.json" or path == "VERSION" then
        return kind == "file"
    end
    if path == "proto" or path == "src" or path == "client" then
        return kind == "dir"
    end
    local top, rest = path:match("^([^/]+)/(.+)$")
    if top == "proto" then
        if kind == "dir" then
            return true
        end
        return rest:sub(-6) == ".proto"
    end
    if top == "src" then
        if rest == "lualib" or rest == "service" then
            return kind == "dir"
        end
        return rest:sub(1, 7) == "lualib/" or rest:sub(1, 8) == "service/"
    end
    return top == "client"
end

local function claim_path(claims, path, is_dir)
    local key = path:lower()
    local kind = is_dir and "directory" or "file"
    local prev = claims[key]
    assert(not prev or (prev.path == path and prev.kind == "directory" and kind == "directory"),
        "归档内存在大小写冲突或同名文件/目录: " .. path)
    claims[key] = { path = path, kind = kind }
end

---安全解压产物归档到指定目录（仅放行普通文件与目录及合法顶层白名单）。
---@param archive_path string
---@param out_dir string
---@return { files: integer, bytes: integer }
function M.extract_archive(archive_path, out_dir)
    ensure_dir(out_dir)
    local reader <close> = agent_archive.open_file(archive_path)
    local seen_files, claims = {}, {}
    local files, bytes = 0, 0
    while true do
        local raw_path, kind, size = reader:next()
        if not raw_path then break end
        local rel = normalize_archive_path(raw_path)
        assert(rel ~= nil, "产物归档包含非法路径: " .. tostring(raw_path))
        if rel == "" then
            assert(kind == "dir", "产物归档根条目类型非法")
            reader:skip()
        else
            assert(allowed_bundle_path(rel, kind), "产物归档包含允许范围外路径: " .. rel)
            if kind == "dir" then
                claim_path(claims, rel, true)
                ensure_dir(out_dir .. "/" .. rel)
                reader:skip()
            elseif kind == "file" then
                assert(not seen_files[rel], "产物归档包含重复文件: " .. rel)
                seen_files[rel] = true
                claim_path(claims, rel, false)
                assert(type(size) == "number" and size >= 0 and size <= M.MAX_FILE_BYTES,
                    "产物归档单文件超过大小上限: " .. rel)
                files = files + 1
                bytes = bytes + size
                assert(files <= M.MAX_FILES, "产物归档文件数量超出上限")
                assert(bytes <= M.MAX_TOTAL_BYTES, "产物归档解压总大小超出上限")
                local dest = out_dir .. "/" .. rel
                local parent = dest:match("^(.+)/[^/]+$")
                if parent then ensure_dir(parent) end
                local out <close> = assert(io.open(dest, "wb"))
                local left = size
                while left > 0 do
                    local chunk = reader:read(math.min(65536, left))
                    assert(out:write(chunk))
                    left = left - #chunk
                end
                assert(out:flush())
            else
                error("产物归档禁止符号链接或特殊文件: " .. tostring(raw_path))
            end
        end
    end
    return { files = files, bytes = bytes }
end

local function read_regular(path, max_bytes, label)
    local attr = lfs.symlinkattributes(path)
    assert(attr and attr.mode == "file", "缺少必填普通文件 " .. label)
    assert(attr.size > 0 and attr.size <= max_bytes, label .. " 文件大小无效")
    local file <close> = assert(io.open(path, "rb"))
    return assert(file:read("a"))
end

local function validate_deploy_json(raw)
    local ok, doc = pcall(strict.decode, raw)
    assert(ok and is_object(doc), "deploy.json 必须是有效的 JSON 对象")
    for k in pairs(doc) do
        assert(TOP_LEVEL_DEPLOY_KEYS[k], "deploy.json 包含不支持的字段: " .. tostring(k))
    end
    assert(doc.schemaVersion == 1, "deploy.json schemaVersion 必须为 1")
    assert(doc.sandboxes == nil, "独立业务应用禁止在 deploy.json 中声明 sandboxes")
    assert(is_object(doc.main), "deploy.json 缺少必填的 main 对象")
    for k in pairs(doc.main) do
        assert(MAIN_KEYS[k], "deploy.json main 包含不支持的字段: " .. tostring(k))
    end

    local schema = doc.main.schema
    assert(type(schema) == "string" and #schema >= 7 and #schema <= 128
        and schema:sub(1, 1) ~= "/" and schema:sub(-1) ~= "/"
        and not schema:find("//", 1, true) and schema:sub(-6) == ".proto",
        "deploy.json main.schema 无效")
    for seg in schema:gmatch("[^/]+") do
        assert(seg ~= "." and seg ~= ".." and seg:match("^[A-Za-z0-9._-]+$"),
            "deploy.json main.schema 包含非法路径段: " .. seg)
    end
    if doc.main.memoryMiB ~= nil then
        local mem = doc.main.memoryMiB
        assert(type(mem) == "number" and mem % 1 == 0 and mem >= 64 and mem <= 16384,
            "deploy.json main.memoryMiB 超出范围")
    end
    if doc.main.egress ~= nil then
        assert(type(doc.main.egress) == "boolean", "deploy.json main.egress 必须是布尔值")
    end
    if doc.main.volume ~= nil then
        assert(is_object(doc.main.volume), "deploy.json main.volume 必须是对象")
        for k in pairs(doc.main.volume) do
            assert(k == "mountPath", "deploy.json main.volume 包含不支持的字段: " .. tostring(k))
        end
        local mp = doc.main.volume.mountPath
        assert(type(mp) == "string" and #mp >= 2 and #mp <= 128 and mp:sub(1, 1) == "/"
            and mp:sub(-1) ~= "/" and not mp:find("//", 1, true),
            "deploy.json main.volume.mountPath 无效")
        for seg in mp:gmatch("[^/]+") do
            assert(seg ~= "." and seg ~= ".." and seg:match("^[A-Za-z0-9._-]+$"),
                "deploy.json main.volume.mountPath 包含非法路径段: " .. seg)
        end
        for _, bad in ipairs(FORBIDDEN_MOUNT_ROOTS) do
            assert(mp ~= bad and mp:sub(1, #bad + 1) ~= bad .. "/",
                "deploy.json main.volume.mountPath 不允许挂载系统或平台目录: " .. mp)
        end
    end
    if doc.settings ~= nil then
        assert(is_object(doc.settings), "deploy.json settings 必须是对象")
        local count = 0
        for key, def in pairs(doc.settings) do
            count = count + 1
            assert(count <= 64, "deploy.json settings 数量超过上限")
            assert(type(key) == "string" and #key >= 1 and #key <= 64 and key:match("^[A-Z_][A-Z0-9_]*$"),
                "deploy.json settings 参数名无效: " .. tostring(key))
            assert(not RESERVED_ENV[key] and key:sub(1, 3) ~= "LD_",
                "deploy.json settings 不能覆盖平台保留键: " .. key)
            assert(is_object(def), "deploy.json settings." .. key .. " 必须是对象")
            for sk in pairs(def) do
                assert(SETTING_KEYS[sk], "deploy.json settings." .. key .. " 包含不支持的字段: " .. tostring(sk))
            end
            local tlen = type(def.title) == "string" and utf8.len(def.title)
            assert(tlen and tlen >= 1 and tlen <= 128 and not def.title:find("%c"),
                "deploy.json settings." .. key .. ".title 无效")
            if def.secret ~= nil then assert(type(def.secret) == "boolean", "secret 必须是布尔值") end
            if def.required ~= nil then assert(type(def.required) == "boolean", "required 必须是布尔值") end
            if def.default ~= nil then
                assert(type(def.default) == "string" and #def.default <= 4096
                    and utf8.len(def.default) and not def.default:find("[%z\r\n]"),
                    "default 必须是有效字符串")
                assert(not (def.secret and def.default ~= ""), "机密参数不能声明默认值: " .. key)
            end
        end
    end
    return schema, {
        schema = schema,
        memory_mib = doc.main.memoryMiB or 512,
        egress = doc.main.egress == true,
        volume_mount_path = type(doc.main.volume) == "table" and doc.main.volume.mountPath or nil,
    }
end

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
    object = true, array = true, string = true, number = true, integer = true, boolean = true, null = true,
}
local CLIENT_MAX_ENTRIES = 512
local CLIENT_MAX_FILES = 256
local CLIENT_MAX_PACKAGE_BYTES = 64 * 1024 * 1024

local function count_keys(value)
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    return count
end

local function valid_client_text(value, min, max)
    local length = type(value) == "string" and utf8.len(value)
    return length and length >= min and length <= max and not value:find("%c")
end

local function valid_client_origin(origin)
    if not valid_client_text(origin, 1, 255) then return false end
    local scheme, authority = origin:match("^(wss?)://([^/]+)/?$")
    if not authority then return false end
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

local function validate_client_list(values, limit, validator, message)
    assert(is_array(values) and #values <= limit, message)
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

local function check_action_value(value, schema, depth)
    assert(depth < 16, "动作 schema 枚举值过深")
    local kind = schema.type
    if kind == "object" then
        assert(is_object(value), "动作 schema 枚举值类型不符")
        local properties = schema.properties or {}
        for _, key in ipairs(schema.required or {}) do assert(value[key] ~= nil, "动作 schema 枚举值缺少字段") end
        for key, item in pairs(value) do
            assert(properties[key], "动作 schema 枚举值包含未知字段")
            check_action_value(item, properties[key], depth + 1)
        end
    elseif kind == "array" then
        assert(is_array(value) and #value <= (schema.maxItems or 1024), "动作 schema 枚举值数组无效")
        for _, item in ipairs(value) do check_action_value(item, schema.items, depth + 1) end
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

local function check_action_schema(schema, depth)
    assert(depth < 16 and is_object(schema), "动作 schema 无效")
    for key in pairs(schema) do assert(SCHEMA_KEYWORDS[key], "动作 schema 含不支持的关键字") end
    local kind = schema.type
    assert(SCHEMA_TYPES[kind], "动作 schema 类型无效")
    assert((kind == "object" or (schema.properties == nil and schema.required == nil
            and schema.additionalProperties == nil))
        and (kind == "array" or (schema.items == nil and schema.maxItems == nil))
        and (kind == "string" or (schema.minLength == nil and schema.maxLength == nil))
        and ((kind == "number" or kind == "integer") or (schema.minimum == nil and schema.maximum == nil)),
        "动作 schema 关键字与类型不符")
    if kind == "object" then
        assert(schema.additionalProperties == false and (schema.properties == nil or is_object(schema.properties))
            and (schema.required == nil or is_array(schema.required)), "动作 schema 对象必须禁止额外字段")
        local properties, required = schema.properties or {}, schema.required or {}
        assert(count_keys(properties) <= 64, "动作 schema 属性过多")
        for key, child in pairs(properties) do
            local length = utf8.len(key)
            assert(length and length >= 1 and length <= 128 and is_object(child), "动作 schema 属性无效")
            check_action_schema(child, depth + 1)
        end
        local seen = {}
        for _, key in ipairs(required) do
            assert(type(key) == "string" and properties[key] and not seen[key], "动作 schema 必填字段无效")
            seen[key] = true
        end
        assert(#required == count_keys(required), "动作 schema 必填字段无效")
    end
    if kind == "array" then
        assert(is_object(schema.items), "动作 schema 数组缺少 items")
        check_action_schema(schema.items, depth + 1)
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
        assert(is_array(schema.enum) and #schema.enum >= 1 and #schema.enum <= 64
            and #schema.enum == count_keys(schema.enum), "动作 schema 枚举无效")
        local base = {}
        for key, value in pairs(schema) do if key ~= "enum" then base[key] = value end end
        for _, choice in ipairs(schema.enum) do check_action_value(choice, base, depth) end
    end
end

local function validate_client_actions(actions)
    assert(is_object(actions) and count_keys(actions) <= 64, "client/manifest.json.actions 必须是对象")
    for name, action in pairs(actions) do
        assert(type(name) == "string" and #name <= 64 and name:match("^[a-z][a-zA-Z0-9.]*$")
            and is_object(action) and valid_client_text(action.title, 1, 128),
            "client/manifest.json.actions 名称或标题无效: " .. tostring(name))
        check_action_schema(action.input, 0)
        check_action_schema(action.output, 0)
    end
end

local function valid_client_permission(permission)
    if not valid_client_text(permission, 1, 160) then
        return false
    end
    if permission == "storage" or permission == "network" or permission == "gateway" or permission == "user.identity" then
        return true
    end
    local target = permission:match("^apps%.call:([a-z0-9%-]+):[a-z][a-zA-Z0-9.]*$")
    return target ~= nil and Frame.valid_app(target)
end

local function validate_client_dir(client_dir, app_id)
    local raw = read_regular(client_dir .. "/manifest.json", M.MAX_MANIFEST_BYTES, "client/manifest.json")
    local ok, manifest = pcall(strict.decode, raw)
    assert(ok and is_object(manifest), "client/manifest.json 必须是 JSON 对象")
    assert(manifest.id == app_id and manifest.schemaVersion == 1 and manifest.stateVersion == 1
        and manifest.minimumHostVersion == 1, "client/manifest.json 标识或版本无效")
    assert(valid_client_text(manifest.name, 1, 64), "client/manifest.json.name 无效")
    assert(type(manifest.version) == "string" and manifest.version:match("^%d+%.%d+%.%d+$"),
        "client/manifest.json.version 无效")
    assert(manifest.description == nil or StoreMeta.valid_single_line(manifest.description, 0,
        StoreMeta.MAX_DESCRIPTION_CHARS), "client/manifest.json.description 无效")
    validate_client_list(manifest.permissions, 64, valid_client_permission, "client/manifest.json.permissions 无效")
    validate_client_list(manifest.networkOrigins, 16, valid_client_origin, "client/manifest.json.networkOrigins 无效")
    assert(manifest.sessionDefaults == nil or is_object(manifest.sessionDefaults),
        "client/manifest.json.sessionDefaults 必须是对象")
    validate_client_actions(manifest.actions)
    assert(is_object(manifest.files) and manifest.files["ui/index.html"] and manifest.files["runtime.js"],
        "客户端包缺少入口文件 ui/index.html 或 runtime.js")

    local disk_files, entries, total_bytes = {}, 0, 0
    local function scan(abs_dir, rel_prefix)
        for item in lfs.dir(abs_dir) do
            if item ~= "." and item ~= ".." then
                entries = entries + 1
                assert(entries <= CLIENT_MAX_ENTRIES, "客户端包条目数超出上限")
                local full = abs_dir .. "/" .. item
                local rel = rel_prefix == "" and item or (rel_prefix .. "/" .. item)
                for seg in rel:gmatch("[^/]+") do
                    assert(seg:match("^[%w._@+~-]+$"), "客户端包路径只能使用字母、数字和 ._@+~- 字符: " .. rel)
                end
                local attr = assert(lfs.symlinkattributes(full))
                if attr.mode == "directory" then
                    scan(full, rel)
                elseif attr.mode == "file" then
                    local size = attr.size or 0
                    local limit = rel == "manifest.json" and M.MAX_MANIFEST_BYTES or M.MAX_FILE_BYTES
                    assert(size <= limit and total_bytes + size <= CLIENT_MAX_PACKAGE_BYTES,
                        "客户端包文件或总体积超过上限: " .. rel)
                    total_bytes = total_bytes + size
                    disk_files[rel] = full
                else
                    error("客户端包仅允许普通文件或目录: " .. rel)
                end
            end
        end
    end
    scan(client_dir, "")
    disk_files["manifest.json"] = nil

    local verified_files, file_count = {}, 0
    for rel, expected_digest in pairs(manifest.files) do
        file_count = file_count + 1
        assert(file_count <= CLIENT_MAX_FILES, "客户端包文件数量超出上限")
        assert(type(expected_digest) == "string" and #expected_digest == 64 and expected_digest:match("^[0-9a-f]+$"),
            "客户端包文件摘要格式无效: " .. tostring(rel))
        local full = assert(disk_files[rel], "客户端包缺少清单声明的文件: " .. tostring(rel))
        local f <close> = assert(io.open(full, "rb"))
        local content = assert(f:read("a"))
        assert(crypto.sha256_hex(content) == expected_digest, "客户端包文件摘要不匹配: " .. tostring(rel))
        verified_files[rel] = content
        disk_files[rel] = nil
    end
    assert(not next(disk_files), "客户端包包含未登记在 manifest.files 中的多余文件")
    StoreMeta.validate_manifest_store(manifest, function(rel)
        return verified_files[rel]
    end, {
        strict = false,
        is_object = is_object,
        is_array = is_array,
    })
    return manifest.name
end

local function copy_tree(src, dst)
    ensure_dir(dst)
    for item in lfs.dir(src) do
        if item ~= "." and item ~= ".." then
            local src_full = src .. "/" .. item
            local dst_full = dst .. "/" .. item
            local mode = lfs.symlinkattributes(src_full, "mode")
            if mode == "directory" then
                copy_tree(src_full, dst_full)
            elseif mode == "file" then
                assert(not lfs.symlinkattributes(dst_full), "校验目录存在冲突目标路径: " .. dst_full)
                local inf <close> = assert(io.open(src_full, "rb"))
                local outf <close> = assert(io.open(dst_full, "wb"))
                assert(outf:write(assert(inf:read("a"))))
                assert(outf:flush())
            end
        end
    end
end

---在与 skynet-platform-sdk-app 完全一致的底座文件树上运行 check_protocol.lua 与 check_modules.lua。
---@param bundle_dir string
---@param app_id string
---@param schema string
---@param sdk_app_root string
---@param opts table?
local function run_sdk_checks(bundle_dir, app_id, schema, sdk_app_root, opts)
    opts = opts or {}
    local stage = bundle_dir .. "/.sdk-check"
    local cleanup <close> = setmetatable({}, {
        __close = function() M.remove_tree(stage) end,
    })
    ensure_dir(stage .. "/common/proto")
    ensure_dir(stage .. "/server/app")
    assert(unistd.link(sdk_app_root .. "/common/enum", stage .. "/common/enum", true))
    assert(unistd.link(sdk_app_root .. "/common/proto/wire.json", stage .. "/common/proto/wire.json", true))
    copy_tree(bundle_dir .. "/proto", stage .. "/common/proto")
    assert(unistd.link(sdk_app_root .. "/server/skynet_base", stage .. "/server/skynet_base", true))
    assert(unistd.link(sdk_app_root .. "/server/platform_sdk", stage .. "/server/platform_sdk", true))
    assert(unistd.link(sdk_app_root .. "/server/app/etc", stage .. "/server/app/etc", true))
    copy_tree(bundle_dir .. "/src", stage .. "/server/app/src")

    local lua_bin = sdk_app_root .. "/server/skynet_base/bin/lua"
    local app_cwd = stage .. "/server/app"
    local exec_opts = {
        cwd = app_cwd,
        timeout_ms = opts.timeout_ms or 30000,
        skynet = opts.skynet,
        launcher = opts.launcher,
    }

    local ok_proto, out_proto, err_proto = process_runner.exec_binary(
        lua_bin,
        { "../platform_sdk/deploy/check_protocol.lua", app_id, schema },
        exec_opts
    )
    assert(ok_proto, "协议校验失败: " .. (err_proto ~= "" and err_proto or out_proto))

    local ok_mod, out_mod, err_mod = process_runner.exec_binary(
        lua_bin,
        { "../skynet_base/deploy/check_modules.lua" },
        exec_opts
    )
    assert(ok_mod, "Lua 模块校验失败: " .. (err_mod ~= "" and err_mod or out_mod))
end

---解压并全面校验上传的独立应用产物归档。
---@param archive_path string
---@param bundle_dir string
---@param app_id string
---@param sdk_app_root string
---@param opts table?
---@return { app_id: string, version: string, schema: string, name: string?, deploy: table }
function M.validate_archive(archive_path, bundle_dir, app_id, sdk_app_root, opts)
    assert(Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id), "应用 ID 无效")
    M.extract_archive(archive_path, bundle_dir)

    local version = read_regular(bundle_dir .. "/VERSION", 64, "VERSION"):gsub("%s+$", "")
    assert(version:match("^%d+%.%d+%.%d+$"), "VERSION 必须是 X.Y.Z 语义化版本")

    local deploy_raw = read_regular(bundle_dir .. "/deploy.json", M.MAX_DEPLOY_BYTES, "deploy.json")
    local schema, deploy_summary = validate_deploy_json(deploy_raw)

    local proto_file = bundle_dir .. "/proto/" .. schema
    assert(lfs.symlinkattributes(proto_file, "mode") == "file", "缺少 main.schema 指定的协议文件: " .. schema)

    local service_name = app_id:gsub("-", "_")
    local entry_file = bundle_dir .. "/src/service/" .. service_name .. "/init.lua"
    assert(lfs.symlinkattributes(entry_file, "mode") == "file",
        "缺少服务入口文件: src/service/" .. service_name .. "/init.lua")

    local client_name = nil
    if lfs.symlinkattributes(bundle_dir .. "/client", "mode") == "directory" then
        client_name = validate_client_dir(bundle_dir .. "/client", app_id)
    end

    if not (opts and opts.skip_sdk_checks) then
        run_sdk_checks(bundle_dir, app_id, schema, sdk_app_root, opts)
    end

    return {
        app_id = app_id,
        version = version,
        schema = schema,
        name = client_name,
        deploy = deploy_summary,
    }
end

return M
