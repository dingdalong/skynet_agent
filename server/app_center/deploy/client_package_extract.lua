local engine = require("docker.engine")
local command = require("docker.command")
local deploy_manifest = require("deploy.deploy_manifest")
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
    local argv = { "sha256sum", "--" }
    for _, rel in ipairs(paths) do
        argv[#argv + 1] = stage .. "/" .. rel
    end
    local output = assert(command.run(argv), "无法计算文件摘要")
    local digests, index = {}, 0
    local prefix = stage .. "/"
    for line in output:gmatch("[^\n]+") do
        local digest, full = line:match("^([0-9a-f]+)  (.+)$")
        index = index + 1
        assert(digest and #digest == 64 and full == prefix .. paths[index], "无法解析文件摘要")
        digests[paths[index]] = digest
    end
    assert(index == #paths, "文件摘要数量不符")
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
    }
end

local function extract(archive, stage, id)
    local reader <close> = require("package_archive")(archive)
    local files, seen, claims, prefix, entries, total = {}, {}, {}, nil, 0, 0
    while true do
        local path, directory, size = reader:next()
        if not path then break end
        entries = entries + 1
        assert(entries <= 512, "应用包条目过多")
        if directory then path = path:gsub("/$", "") end
        if not prefix then
            assert(path == "client" and directory, "镜像中的客户端包必须是 client 目录")
            prefix = "client/"
        else
            assert(path:sub(1, #prefix) == prefix, "容器归档根目录无效")
            path = path:sub(#prefix + 1)
            assert(store.safe_path(path) and not seen[path], "归档路径无效或重复")
            seen[path] = true
            local parent = path:match("^(.+)/[^/]+$")
            while parent do
                claim_path(claims, parent, true)
                parent = parent:match("^(.+)/[^/]+$")
            end
            claim_path(claims, path, directory)
            local target = stage .. "/" .. path
            if directory then
                store.ensure_directory(target)
            else
                local limit = path == "manifest.json" and store.max_manifest or store.max_file
                assert(size <= limit and total + size <= store.max_package, "应用文件或应用包过大")
                assert(not lfs.symlinkattributes(target), "归档文件路径冲突")
                store.ensure_directory(assert(target:match("^(.+)/[^/]+$")))
                local output <close> = assert(io.open(target, "wb"))
                local remaining = size
                while remaining > 0 do
                    local data = reader:read(math.min(remaining, 65536))
                    assert(#data > 0 and #data <= remaining, "归档条目长度不符")
                    assert(output:write(data))
                    remaining = remaining - #data
                end
                assert(output:flush())
                files[path], total = true, total + size
            end
        end
    end
    return validate(stage, id, files, total)
end

local function valid_extract_id(extract_id)
    return type(extract_id) == "string" and extract_id ~= "" and #extract_id <= 64 and
        extract_id:match("^[0-9a-f]+$") ~= nil
end

local function labels(project, id, extract_id)
    local result = { ["io.skynet.project"] = project, ["io.skynet.extract-client"] = "true" }
    result["io.skynet.app"] = id
    if extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        result["io.skynet.extract-id"] = extract_id
    end
    return result
end

function M.cleanup(project, id, root, extract_id)
    for _, record in ipairs(engine.list(labels(project, id, extract_id))) do
        engine.remove(record.Id, true, true, true)
    end
    if type(root) == "string" and root ~= "" and extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        local tmp = store.temp_root(root)
        store.remove_tree(tmp .. "/.stage-" .. extract_id)
        os.remove(tmp .. "/.archive-" .. extract_id)
        os.remove(tmp .. "/.archive-" .. extract_id .. "-deploy")
    end
end

function M.package(project, id, image, root, extract_id)
    local image_id = engine.image_id(image)
    local tmp = store.temp_root(root)
    store.ensure_directory(tmp)
    local stage
    if extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        stage = tmp .. "/.stage-" .. extract_id
        store.remove_tree(stage)
        assert(lfs.mkdir(stage))
    else
        stage = assert(mkdtemp(tmp .. "/.stage-XXXXXX"))
    end
    local archive = stage:gsub("/%.stage%-", "/.archive-", 1)
    local deploy_archive = archive .. "-deploy"
    local keep_stage = false
    local container <close> = setmetatable({}, {
        __close = function(value)
            if value.id then engine.remove(value.id, true, true, true) end
        end
    })
    local work <close> = setmetatable({}, {
        __close = function()
            os.remove(archive)
            os.remove(deploy_archive)
            if not keep_stage then store.remove_tree(stage) end
        end
    })
    local created = engine.request("POST", "/containers/create", {
        Image = image_id, Labels = labels(project, id, extract_id), HostConfig = { NetworkMode = "none" },
    })
    container.id = assert(created.Id)
    local deploy
    if engine.archive(container.id, "/opt/skynet/deploy.json", deploy_archive, deploy_manifest.MAX_BYTES + 16384) then
        deploy = deploy_manifest.extract(deploy_archive)
    else
        deploy = deploy_manifest.default()
    end
    if type(deploy.sandboxes) == "table" and type(deploy.sandboxes.templates) == "table" then
        for _, tpl in pairs(deploy.sandboxes.templates) do
            for _, c in ipairs(tpl.containers or {}) do
                c.image_id = engine.image_id(c.image)
            end
        end
    end
    if not engine.archive(container.id, "/opt/skynet/client", archive, store.max_package + 4 * 1024 * 1024) then
        return { image_id = image_id, deploy = deploy }
    end
    local client = extract(archive, stage, id)
    keep_stage = true
    return { image_id = image_id, client = client, deploy = deploy, stage = stage }
end

return M
