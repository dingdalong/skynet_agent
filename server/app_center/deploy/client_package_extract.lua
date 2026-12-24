local crane = require("k8s.crane")
local crypto = require("helper.crypto")
local deploy_manifest = require("deploy.deploy_manifest")
local StoreMeta = require("platform.store_meta")
local store = require("app_center.client_package_store")
local mkdtemp = require("posix.stdlib").mkdtemp
local lfs = require("lfs")
local Frame = require("network.frame")
-- 独立实例区分 JSON 数组与对象；宿主按对象解码 actions、files 等字段，空数组也会被拒绝。
local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)
local M = {}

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

local function is_array(value)
    return type(value) == "table" and getmetatable(value) == strict.array_mt
end

local function is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

local function count_keys(value)
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    return count
end

local function hash_all(stage, paths)
    local digests = {}
    for _, rel in ipairs(paths) do
        local file <close> = assert(io.open(stage .. "/" .. rel, "rb"), "无法读取待摘要文件: " .. rel)
        local raw = assert(file:read("a"))
        digests[rel] = crypto.sha256_hex(raw)
    end
    return digests
end

local function valid_text(value, min, max)
    local length = type(value) == "string" and utf8.len(value)
    return length and length >= min and length <= max and not value:find("%c")
end

local function exact_origin(origin)
    if not valid_text(origin, 1, 255) then return false end
    local scheme, authority = origin:match("^(wss?)://([^/]+)/?$")
    if not authority then return false end
    local host, port = authority:match("^(%[[%x:]+%]):?(%d*)$")
    if not host then host, port = authority:match("^([%w%.%-]+):?(%d*)$") end
    if not host or (port ~= "" and not (tonumber(port) >= 1 and tonumber(port) <= 65535)) then return false end
    return scheme == "wss" or host == "localhost" or host == "127.0.0.1" or host == "[::1]"
end

local function validate_list(values, count, valid, message)
    assert(is_array(values) and #values <= count, message)
    local entries, seen = 0, {}
    for index, value in pairs(values) do
        assert(math.type(index) == "integer" and index >= 1 and index <= #values and valid(value) and not seen[value],
            message)
        seen[value], entries = true, entries + 1
    end
    assert(entries == #values, message)
end

local function valid_permission(permission)
    if not valid_text(permission, 1, 160) then return false end
    if permission == "storage" or permission == "network" or permission == "gateway" or permission == "user.identity" then
        return true
    end
    local target = permission:match("^apps%.call:([a-z0-9%-]+):[a-z][a-zA-Z0-9.]*$")
    return target ~= nil and Frame.valid_app(target)
end

local function bounded_number(value, limit)
    return type(value) == "number" and value == math.floor(value) and value >= 0 and value <= limit
end

-- 与宿主 Schema.validate 一致：枚举值必须满足去掉 enum 后的同一 schema。
local function check_value(value, schema, depth)
    assert(depth < 16, "动作 schema 枚举值过深")
    local kind = schema.type
    if kind == "object" then
        assert(is_object(value), "动作 schema 枚举值类型不符")
        local properties = schema.properties or {}
        for _, key in ipairs(schema.required or {}) do assert(value[key] ~= nil, "动作 schema 枚举值缺少字段") end
        for key, item in pairs(value) do
            assert(properties[key], "动作 schema 枚举值包含未知字段")
            check_value(item, properties[key], depth + 1)
        end
    elseif kind == "array" then
        assert(is_array(value) and #value <= (schema.maxItems or 1024), "动作 schema 枚举值数组无效")
        for _, item in ipairs(value) do check_value(item, schema.items, depth + 1) end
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
local function check_schema(schema, depth)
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
            check_schema(child, depth + 1)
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
        check_schema(schema.items, depth + 1)
    end
    for key, limit in pairs({ minLength = 65536, maxLength = 65536, maxItems = 1024 }) do
        assert(schema[key] == nil or bounded_number(schema[key], limit), "动作 schema 边界无效")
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
        for _, choice in ipairs(schema.enum) do check_value(choice, base, depth) end
    end
end

local function validate_actions(actions)
    assert(is_object(actions) and count_keys(actions) <= 64, "应用动作声明必须是对象")
    for name, action in pairs(actions) do
        assert(type(name) == "string" and #name <= 64 and name:match("^[a-z][a-zA-Z0-9.]*$") and is_object(action)
            and valid_text(action.title, 1, 128), "应用动作名称或标题无效")
        check_schema(action.input, 0)
        check_schema(action.output, 0)
    end
end

-- 包内路径限定为可移植的 ASCII 名称，并按 macOS 默认文件系统的大小写不敏感规则检查冲突。
local function claim_path(claims, path, directory)
    for segment in path:gmatch("[^/]+") do
        assert(segment:match("^[%w._@+~-]+$"), "应用包路径只能使用字母、数字和 ._@+~- 字符")
    end
    local key, kind = path:lower(), directory and "directory" or "file"
    local previous = claims[key]
    assert(not previous or (previous.path == path and previous.kind == "directory" and kind == "directory"),
        "应用包路径仅大小写不同或文件与目录同名")
    claims[key] = { path = path, kind = kind }
end

local function validate(stage, id, files, total)
    local _, raw = store.manifest(stage .. "/manifest.json")
    local manifest = strict.decode(raw)
    assert(is_object(manifest), "应用清单必须是 JSON 对象")
    assert(manifest.id == id and manifest.schemaVersion == 1 and manifest.stateVersion == 1
        and manifest.minimumHostVersion == 1, "应用清单标识或版本无效")
    assert(valid_text(manifest.name, 1, 64) and valid_text(manifest.version, 1, 64)
        and manifest.version:match("^%d+%.%d+%.%d+$")
        and (manifest.description == nil or valid_text(manifest.description, 0, 120)), "应用清单文本无效")
    validate_list(manifest.permissions, 64, valid_permission, "应用权限无效")
    validate_list(manifest.networkOrigins, 16, exact_origin, "应用网络来源无效")
    assert(manifest.sessionDefaults == nil or is_object(manifest.sessionDefaults), "应用会话默认值必须是对象")
    validate_actions(manifest.actions)
    assert(is_object(manifest.files) and manifest.files["ui/index.html"] and manifest.files["runtime.js"],
        "应用包缺少入口文件")
    local count, paths = 0, { "manifest.json" }
    for path, digest in pairs(manifest.files) do
        count = count + 1
        assert(count <= 256 and store.safe_path(path) and path ~= "manifest.json" and store.valid_digest(digest)
            and files[path], "应用清单文件无效")
        paths[#paths + 1] = path
        files[path] = nil
    end
    files["manifest.json"] = nil
    assert(not next(files), "应用包包含清单外文件")
    local digests = hash_all(stage, paths)
    for path, digest in pairs(manifest.files) do
        assert(digests[path] == digest, "应用文件摘要不匹配")
    end
    local store_meta = StoreMeta.validate_manifest_store(manifest, function(rel)
        if not manifest.files[rel] then return nil end
        local file <close> = io.open(stage .. "/" .. rel, "rb")
        if not file then return nil end
        return file:read("a")
    end, {
        strict = false,
        is_object = is_object,
        is_array = is_array,
    })
    local digest = assert(digests["manifest.json"], "应用清单摘要缺失")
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

local function scan_extracted_client(client_dir, id)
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
            assert(entries <= 512, "应用包条目过多")
            local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
            assert(store.safe_path(rel), "归档路径无效")
            local full = abs_dir .. "/" .. name
            local attr = assert(lfs.symlinkattributes(full))
            local directory = attr.mode == "directory"
            assert(directory or attr.mode == "file", "镜像内客户端包仅允许普通文件或目录")
            claim_path(claims, rel, directory)
            if directory then
                walk(full, rel)
            else
                local size = attr.size or 0
                local limit = rel == "manifest.json" and store.max_manifest or store.max_file
                assert(size <= limit and total + size <= store.max_package, "应用文件或应用包过大")
                files[rel] = true
                total = total + size
            end
        end
    end
    walk(client_dir, "")
    return validate(client_dir, id, files, total)
end

local function valid_extract_id(extract_id)
    return type(extract_id) == "string" and extract_id ~= "" and #extract_id <= 64 and
        extract_id:match("^[0-9a-f]+$") ~= nil
end

function M.cleanup(_, _, root, extract_id)
    if type(root) == "string" and root ~= "" and extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        local tmp = store.temp_root(root)
        store.remove_tree(tmp .. "/.stage-" .. extract_id)
        store.remove_tree(tmp .. "/.export-" .. extract_id)
    end
end

local function crane_options(opts)
    opts = opts or {}
    local insecure = opts.insecure
    if insecure == nil then
        local env_val = os.getenv("CRANE_INSECURE")
        insecure = env_val == "1" or env_val == "true" or env_val == "yes"
    end
    local platform = opts.platform or os.getenv("CRANE_PLATFORM")
    if platform == "" then platform = nil end
    return {
        bin = opts.crane_bin,
        insecure = insecure,
        platform = platform,
        timeout_ms = opts.timeout_ms,
        max_files = 512 + 2,
        max_bytes = store.max_package + deploy_manifest.MAX_BYTES + 1024 * 1024,
    }
end

function M.package(_, id, image, root, extract_id, opts)
    local c_opts = crane_options(opts)
    local pinned_image = crane.digest(image, c_opts)

    local tmp = store.temp_root(root)
    store.ensure_directory(tmp)
    local export_dir, stage
    if extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        export_dir = tmp .. "/.export-" .. extract_id
        stage = tmp .. "/.stage-" .. extract_id
        store.remove_tree(export_dir)
        store.remove_tree(stage)
        assert(lfs.mkdir(export_dir))
    else
        export_dir = assert(mkdtemp(tmp .. "/.export-XXXXXX"))
        stage = export_dir:gsub("/%.export%-", "/.stage-", 1)
    end

    local keep_stage = false
    local work <close> = setmetatable({}, {
        __close = function()
            store.remove_tree(export_dir)
            if not keep_stage then store.remove_tree(stage) end
        end,
    })

    local exported = crane.export_paths(pinned_image, export_dir, c_opts)
    assert(exported.deploy_json, "应用镜像缺少必填的 /opt/skynet/deploy.json")
    local attr = assert(lfs.symlinkattributes(exported.deploy_json))
    assert(attr.mode == "file" and attr.size > 0 and attr.size <= deploy_manifest.MAX_BYTES,
        "部署清单大小无效")
    local f <close> = assert(io.open(exported.deploy_json, "rb"))
    local deploy = deploy_manifest.parse(assert(f:read("a")), {
        allow_sandboxes = type(opts) == "table" and opts.allow_sandboxes == true,
    })

    if type(deploy.sandboxes) == "table" and type(deploy.sandboxes.templates) == "table" then
        for _, tpl in pairs(deploy.sandboxes.templates) do
            for _, c in ipairs(tpl.containers or {}) do
                c.image_id = crane.digest(c.image, c_opts)
            end
        end
    end

    if not exported.client_dir then
        return { image_id = pinned_image, deploy = deploy }
    end

    local client = scan_extracted_client(exported.client_dir, id)
    assert(os.rename(exported.client_dir, stage), "移动客户端包暂存目录失败")
    keep_stage = true
    return { image_id = pinned_image, client = client, deploy = deploy, stage = stage }
end

return M
