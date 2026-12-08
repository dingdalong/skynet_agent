local AppEnvironment = require("app_environment")

local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.MAX_BYTES = 64 * 1024
M.DEFAULT_MEMORY_MIB = 512
M.MIN_MEMORY_MIB = 64
M.MAX_MEMORY_MIB = 16384
M.MAX_SETTINGS = 64

local TOP_LEVEL_KEYS = {
    schemaVersion = true,
    main = true,
    settings = true,
}

local MAIN_KEYS = {
    memoryMiB = true,
    egress = true,
    volume = true,
}

local VOLUME_KEYS = {
    mountPath = true,
}

local SETTING_KEYS = {
    title = true,
    default = true,
    secret = true,
    required = true,
}

local FORBIDDEN_MOUNT_ROOTS = {
    "/bin",
    "/boot",
    "/client-packages",
    "/cluster",
    "/dev",
    "/etc",
    "/lib",
    "/lib64",
    "/manifests",
    "/mongo-secret",
    "/opt/skynet",
    "/proc",
    "/root",
    "/run",
    "/sbin",
    "/sys",
    "/tmp",
    "/usr",
    "/var/run",
}

local function is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

local function check_whitelist(obj, allowed, label)
    for key in pairs(obj) do
        assert(allowed[key], label .. " 包含不支持的字段: " .. tostring(key))
    end
end

local function valid_title(value)
    local len = type(value) == "string" and utf8.len(value)
    return len and len >= 1 and len <= 128 and not value:find("%c")
end

local function validate_mount_path(path)
    assert(type(path) == "string" and #path >= 2 and #path <= 128, "部署清单 volume.mountPath 长度无效")
    assert(path:sub(1, 1) == "/" and path:sub(-1) ~= "/", "部署清单 volume.mountPath 必须是不以斜杠结尾的绝对路径")
    assert(not path:find("//", 1, true), "部署清单 volume.mountPath 不能包含空路径段")
    for segment in path:gmatch("[^/]+") do
        assert(segment ~= "." and segment ~= ".." and segment:match("^[A-Za-z0-9._-]+$"),
            "部署清单 volume.mountPath 包含非法路径段: " .. segment)
    end
    for _, forbidden in ipairs(FORBIDDEN_MOUNT_ROOTS) do
        assert(path ~= forbidden and path:sub(1, #forbidden + 1) ~= forbidden .. "/",
            "部署清单 volume.mountPath 不允许挂载到系统或平台目录: " .. path)
    end
    return path
end

---返回镜像未携带 `/opt/skynet/deploy.json` 时的默认受限部署声明。
---@return table
function M.default()
    return {
        schema_version = 1,
        memory_mib = M.DEFAULT_MEMORY_MIB,
        egress = false,
        settings = {},
    }
end

---严格按白名单校验并规范化 `/opt/skynet/deploy.json` 内容。
---@param raw string
---@return table
function M.parse(raw)
    assert(type(raw) == "string" and #raw > 0 and #raw <= M.MAX_BYTES, "部署清单大小无效")
    local ok, doc = pcall(strict.decode, raw)
    assert(ok and is_object(doc), "部署清单必须是有效的 JSON 对象")
    check_whitelist(doc, TOP_LEVEL_KEYS, "部署清单")
    assert(type(doc.schemaVersion) == "number" and doc.schemaVersion == 1, "部署清单 schemaVersion 必须为 1")

    local memory_mib = M.DEFAULT_MEMORY_MIB
    local egress = false
    local volume_mount_path = nil

    if doc.main ~= nil then
        assert(is_object(doc.main), "部署清单 main 必须是对象")
        check_whitelist(doc.main, MAIN_KEYS, "部署清单 main")
        if doc.main.memoryMiB ~= nil then
            local value = doc.main.memoryMiB
            assert(type(value) == "number" and value % 1 == 0
                and value >= M.MIN_MEMORY_MIB and value <= M.MAX_MEMORY_MIB,
                string.format("部署清单 main.memoryMiB 必须是 %d 到 %d 的整数", M.MIN_MEMORY_MIB, M.MAX_MEMORY_MIB))
            memory_mib = value
        end
        if doc.main.egress ~= nil then
            assert(type(doc.main.egress) == "boolean", "部署清单 main.egress 必须是布尔值")
            egress = doc.main.egress
        end
        if doc.main.volume ~= nil then
            assert(is_object(doc.main.volume), "部署清单 main.volume 必须是对象")
            check_whitelist(doc.main.volume, VOLUME_KEYS, "部署清单 main.volume")
            volume_mount_path = validate_mount_path(doc.main.volume.mountPath)
        end
    end

    local settings = {}
    if doc.settings ~= nil then
        assert(is_object(doc.settings), "部署清单 settings 必须是对象")
        local keys = {}
        for key in pairs(doc.settings) do
            keys[#keys + 1] = key
        end
        assert(#keys <= M.MAX_SETTINGS, "部署清单 settings 数量超过上限")
        table.sort(keys)
        for _, key in ipairs(keys) do
            assert(AppEnvironment.valid_env_key(key), "部署清单 settings 参数名无效: " .. tostring(key))
            assert(not AppEnvironment.is_reserved(key), "部署清单 settings 不能覆盖平台保留键: " .. key)
            local def = doc.settings[key]
            assert(is_object(def), "部署清单 settings." .. key .. " 必须是对象")
            check_whitelist(def, SETTING_KEYS, "部署清单 settings." .. key)
            assert(valid_title(def.title), "部署清单 settings." .. key .. ".title 必须是有效标题")
            local secret = false
            if def.secret ~= nil then
                assert(type(def.secret) == "boolean", "部署清单 settings." .. key .. ".secret 必须是布尔值")
                secret = def.secret
            end
            local required = false
            if def.required ~= nil then
                assert(type(def.required) == "boolean", "部署清单 settings." .. key .. ".required 必须是布尔值")
                required = def.required
            end
            local default_value
            if def.default ~= nil then
                assert(type(def.default) == "string"
                    and #def.default <= AppEnvironment.MAX_SETTING_VALUE_BYTES
                    and not def.default:find("%z"),
                    "部署清单 settings." .. key .. ".default 必须是有效字符串")
                assert(not (secret and def.default ~= ""), "部署清单机密参数不能声明默认值: " .. key)
                default_value = def.default
            end
            settings[#settings + 1] = {
                key = key,
                title = def.title,
                default_value = default_value,
                secret = secret,
                required = required,
            }
        end
    end

    return {
        schema_version = 1,
        memory_mib = memory_mib,
        egress = egress,
        volume_mount_path = volume_mount_path,
        settings = settings,
    }
end

---从 Docker `/archive` 导出的单文件 tar 归档中安全提取并校验 `deploy.json`。
---@param archive_path string
---@return table
function M.extract(archive_path)
    local reader <close> = require("package_archive")(archive_path)
    local path, directory, size = reader:next()
    assert(path == "deploy.json" and not directory, "镜像中的 /opt/skynet/deploy.json 必须是普通文件")
    assert(size > 0 and size <= M.MAX_BYTES, "部署清单大小无效")
    local chunks = {}
    local remaining = size
    while remaining > 0 do
        local data = reader:read(math.min(remaining, 65536))
        assert(#data > 0 and #data <= remaining, "部署清单归档长度不符")
        chunks[#chunks + 1] = data
        remaining = remaining - #data
    end
    assert(reader:next() == nil, "部署清单归档包含多余条目")
    return M.parse(table.concat(chunks))
end

return M
