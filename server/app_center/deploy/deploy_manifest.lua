local AppEnvironment = require("app_environment")

local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.MAX_BYTES = 64 * 1024
M.DEFAULT_MEMORY_MIB = 512
M.MIN_MEMORY_MIB = 64
M.MAX_MEMORY_MIB = 16384
M.MAX_SETTINGS = 64
M.MAX_SANDBOX_CONCURRENT = 64
M.MAX_SANDBOX_TEMPLATES = 8
M.MAX_SANDBOX_CONTAINERS = 4
M.MAX_SANDBOX_CHANNELS = 16
M.MAX_SANDBOX_PORTS = 32
M.MAX_SANDBOX_ARGV = 32

local TOP_LEVEL_KEYS = {
    schemaVersion = true,
    main = true,
    settings = true,
    sandboxes = true,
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

local SANDBOXES_KEYS = {
    maxConcurrent = true,
    templates = true,
}

local TEMPLATE_KEYS = {
    idleTimeoutSeconds = true,
    egress = true,
    egressPorts = true,
    containers = true,
    channels = true,
}

local CONTAINER_KEYS = {
    name = true,
    image = true,
    user = true,
    workdir = true,
    command = true,
    memoryMiB = true,
    pidsLimit = true,
    shmMiB = true,
    tmpfsMiB = true,
    mountAppVolume = true,
}

local MOUNT_APP_VOLUME_KEYS = {
    mountPath = true,
    subpathRequired = true,
}

local CHANNEL_KEYS = {
    container = true,
    argv = true,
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

local function is_array(value)
    return type(value) == "table" and getmetatable(value) == strict.array_mt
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

local function check_int(value, min_val, max_val, label)
    assert(type(value) == "number" and value % 1 == 0 and value >= min_val and value <= max_val,
        string.format("%s 必须是 %d 到 %d 的整数", label, min_val, max_val))
    return value
end

local function validate_mount_path(path, label)
    local prefix = label or "部署清单 volume.mountPath"
    assert(type(path) == "string" and #path >= 2 and #path <= 128, prefix .. " 长度无效")
    assert(path:sub(1, 1) == "/" and path:sub(-1) ~= "/", prefix .. " 必须是不以斜杠结尾的绝对路径")
    assert(not path:find("//", 1, true), prefix .. " 不能包含空路径段")
    for segment in path:gmatch("[^/]+") do
        assert(segment ~= "." and segment ~= ".." and segment:match("^[A-Za-z0-9._-]+$"),
            prefix .. " 包含非法路径段: " .. segment)
    end
    for _, forbidden in ipairs(FORBIDDEN_MOUNT_ROOTS) do
        assert(path ~= forbidden and path:sub(1, #forbidden + 1) ~= forbidden .. "/",
            prefix .. " 不允许挂载到系统或平台目录: " .. path)
    end
    return path
end

local function validate_argv(raw, label)
    assert(is_array(raw) and #raw >= 1 and #raw <= M.MAX_SANDBOX_ARGV, label .. " 必须是非空字符串数组")
    local count = 0
    local out = {}
    for index, item in pairs(raw) do
        assert(math.type(index) == "integer" and index >= 1 and index <= #raw, label .. " 数组索引无效")
        assert(type(item) == "string" and #item >= 1 and #item <= 1024 and not item:find("%z"),
            label .. " 参数项无效")
        count = count + 1
        out[index] = item
    end
    assert(count == #raw, label .. " 数组不能包含空洞")
    return out
end

local function validate_image(value, label)
    assert(type(value) == "string" and #value >= 1 and #value <= 255
        and value:match("^[%w][%w./_:@%-]*$"), label .. " 镜像名称无效")
    return value
end

local function parse_sandboxes(raw, has_app_volume)
    assert(is_object(raw), "部署清单 sandboxes 必须是对象")
    check_whitelist(raw, SANDBOXES_KEYS, "部署清单 sandboxes")
    local max_concurrent = check_int(raw.maxConcurrent, 1, M.MAX_SANDBOX_CONCURRENT,
        "部署清单 sandboxes.maxConcurrent")
    assert(is_object(raw.templates), "部署清单 sandboxes.templates 必须是对象")

    local tpl_names = {}
    for name in pairs(raw.templates) do
        tpl_names[#tpl_names + 1] = name
    end
    assert(#tpl_names >= 1 and #tpl_names <= M.MAX_SANDBOX_TEMPLATES,
        "部署清单 sandboxes.templates 必须包含 1 到 " .. M.MAX_SANDBOX_TEMPLATES .. " 个模板")
    table.sort(tpl_names)

    local templates = {}
    for _, tpl_name in ipairs(tpl_names) do
        assert(type(tpl_name) == "string" and tpl_name:match("^[a-z][a-z0-9_-]*$") and #tpl_name <= 32,
            "部署清单沙盒模板名无效: " .. tostring(tpl_name))
        local tpl = raw.templates[tpl_name]
        local tpl_label = "部署清单 sandboxes.templates." .. tpl_name
        assert(is_object(tpl), tpl_label .. " 必须是对象")
        check_whitelist(tpl, TEMPLATE_KEYS, tpl_label)

        local idle_timeout = 300
        if tpl.idleTimeoutSeconds ~= nil then
            idle_timeout = check_int(tpl.idleTimeoutSeconds, 10, 3600, tpl_label .. ".idleTimeoutSeconds")
        end

        local egress = false
        if tpl.egress ~= nil then
            assert(type(tpl.egress) == "boolean", tpl_label .. ".egress 必须是布尔值")
            egress = tpl.egress
        end

        local egress_ports = {}
        if tpl.egressPorts ~= nil then
            assert(is_array(tpl.egressPorts) and #tpl.egressPorts <= M.MAX_SANDBOX_PORTS,
                tpl_label .. ".egressPorts 必须是端口数组")
            assert(egress or #tpl.egressPorts == 0, tpl_label .. " 关闭 egress 时不能声明 egressPorts")
            local seen_ports = {}
            local count = 0
            for index, port in pairs(tpl.egressPorts) do
                assert(math.type(index) == "integer" and index >= 1 and index <= #tpl.egressPorts,
                    tpl_label .. ".egressPorts 索引无效")
                check_int(port, 1, 65535, tpl_label .. ".egressPorts")
                assert(not seen_ports[port], tpl_label .. ".egressPorts 包含重复端口: " .. tostring(port))
                seen_ports[port] = true
                count = count + 1
                egress_ports[index] = port
            end
            assert(count == #tpl.egressPorts, tpl_label .. ".egressPorts 不能包含空洞")
        end

        assert(is_array(tpl.containers) and #tpl.containers >= 1 and #tpl.containers <= M.MAX_SANDBOX_CONTAINERS,
            tpl_label .. ".containers 必须包含 1 到 " .. M.MAX_SANDBOX_CONTAINERS .. " 个容器")
        local containers = {}
        local container_names = {}
        local container_count = 0
        for index, c in pairs(tpl.containers) do
            assert(math.type(index) == "integer" and index >= 1 and index <= #tpl.containers,
                tpl_label .. ".containers 索引无效")
            container_count = container_count + 1
            local c_label = tpl_label .. ".containers[" .. tostring(index) .. "]"
            assert(is_object(c), c_label .. " 必须是对象")
            check_whitelist(c, CONTAINER_KEYS, c_label)
            assert(type(c.name) == "string" and c.name:match("^[a-z][a-z0-9_-]*$") and #c.name <= 32,
                c_label .. ".name 无效")
            assert(not container_names[c.name], c_label .. ".name 重复: " .. c.name)
            container_names[c.name] = true

            local image = validate_image(c.image, c_label .. ".image")
            assert(c.user == "65532:65532", c_label .. ".user 必须固定为 65532:65532")

            local workdir = nil
            if c.workdir ~= nil then
                workdir = validate_mount_path(c.workdir, c_label .. ".workdir")
            end
            local command = nil
            if c.command ~= nil then
                command = validate_argv(c.command, c_label .. ".command")
            end
            local memory_mib = M.DEFAULT_MEMORY_MIB
            if c.memoryMiB ~= nil then
                memory_mib = check_int(c.memoryMiB, M.MIN_MEMORY_MIB, M.MAX_MEMORY_MIB, c_label .. ".memoryMiB")
            end
            local pids_limit = 256
            if c.pidsLimit ~= nil then
                pids_limit = check_int(c.pidsLimit, 32, 4096, c_label .. ".pidsLimit")
            end
            local shm_mib = nil
            if c.shmMiB ~= nil then
                shm_mib = check_int(c.shmMiB, 16, 2048, c_label .. ".shmMiB")
            end
            local tmpfs_mib = 256
            if c.tmpfsMiB ~= nil then
                tmpfs_mib = check_int(c.tmpfsMiB, 16, 4096, c_label .. ".tmpfsMiB")
            end
            local mount_app_volume = nil
            if c.mountAppVolume ~= nil then
                assert(has_app_volume, c_label .. ".mountAppVolume 需要主容器声明 main.volume")
                assert(is_object(c.mountAppVolume), c_label .. ".mountAppVolume 必须是对象")
                check_whitelist(c.mountAppVolume, MOUNT_APP_VOLUME_KEYS, c_label .. ".mountAppVolume")
                assert(c.mountAppVolume.subpathRequired == true,
                    c_label .. ".mountAppVolume.subpathRequired 必须为 true")
                mount_app_volume = {
                    mount_path = validate_mount_path(c.mountAppVolume.mountPath,
                        c_label .. ".mountAppVolume.mountPath"),
                    subpath_required = true,
                }
            end

            containers[index] = {
                name = c.name,
                image = image,
                user = c.user,
                workdir = workdir,
                command = command,
                memory_mib = memory_mib,
                pids_limit = pids_limit,
                shm_mib = shm_mib,
                tmpfs_mib = tmpfs_mib,
                mount_app_volume = mount_app_volume,
            }
        end
        assert(container_count == #tpl.containers, tpl_label .. ".containers 不能包含空洞")

        assert(is_object(tpl.channels), tpl_label .. ".channels 必须是对象")
        local ch_names = {}
        for name in pairs(tpl.channels) do
            ch_names[#ch_names + 1] = name
        end
        assert(#ch_names >= 1 and #ch_names <= M.MAX_SANDBOX_CHANNELS,
            tpl_label .. ".channels 必须包含 1 到 " .. M.MAX_SANDBOX_CHANNELS .. " 个通道")
        table.sort(ch_names)

        local channels = {}
        for _, ch_name in ipairs(ch_names) do
            assert(type(ch_name) == "string" and ch_name:match("^[a-z][a-z0-9_-]*$") and #ch_name <= 32,
                tpl_label .. ".channels 名称无效: " .. tostring(ch_name))
            local ch = tpl.channels[ch_name]
            local ch_label = tpl_label .. ".channels." .. ch_name
            assert(is_object(ch), ch_label .. " 必须是对象")
            check_whitelist(ch, CHANNEL_KEYS, ch_label)
            assert(type(ch.container) == "string" and container_names[ch.container],
                ch_label .. ".container 必须指向模板内已声明容器")
            channels[ch_name] = {
                container = ch.container,
                argv = validate_argv(ch.argv, ch_label .. ".argv"),
            }
        end

        templates[tpl_name] = {
            idle_timeout_seconds = idle_timeout,
            egress = egress,
            egress_ports = egress_ports,
            containers = containers,
            channels = channels,
        }
    end

    return {
        max_concurrent = max_concurrent,
        templates = templates,
    }
end

---收集部署清单中全部沙盒容器镜像声明（按模板名与容器顺序稳定排列）。
---@param deploy table?
---@return { template: string, container: string, image: string, image_id?: string }[]
function M.sandbox_images(deploy)
    local result = {}
    if type(deploy) ~= "table" or type(deploy.sandboxes) ~= "table"
        or type(deploy.sandboxes.templates) ~= "table" then
        return result
    end
    local tpl_names = {}
    for name in pairs(deploy.sandboxes.templates) do
        tpl_names[#tpl_names + 1] = name
    end
    table.sort(tpl_names)
    for _, tpl_name in ipairs(tpl_names) do
        local tpl = deploy.sandboxes.templates[tpl_name]
        for _, c in ipairs(tpl.containers or {}) do
            result[#result + 1] = {
                template = tpl_name,
                container = c.name,
                image = c.image,
                image_id = c.image_id,
            }
        end
    end
    return result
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
            memory_mib = check_int(doc.main.memoryMiB, M.MIN_MEMORY_MIB, M.MAX_MEMORY_MIB, "部署清单 main.memoryMiB")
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

    local sandboxes = nil
    if doc.sandboxes ~= nil then
        sandboxes = parse_sandboxes(doc.sandboxes, volume_mount_path ~= nil)
    end

    return {
        schema_version = 1,
        memory_mib = memory_mib,
        egress = egress,
        volume_mount_path = volume_mount_path,
        settings = settings,
        sandboxes = sandboxes,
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
