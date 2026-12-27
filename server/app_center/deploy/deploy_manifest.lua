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
M.MAX_SANDBOX_VOLUMES = 4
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
    schema = true,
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
    internalTargets = true,
    containers = true,
    channels = true,
}

local ALLOWED_INTERNAL_TARGETS = {
    platform_web = true,
}

local CONTAINER_KEYS = {
    name = true,
    image = true,
    user = true,
    workdir = true,
    command = true,
    memoryMiB = true,
    shmMiB = true,
    tmpfsMiB = true,
    mountAppVolumes = true,
}

local MOUNT_APP_VOLUME_KEYS = {
    name = true,
    mountPath = true,
    subpathRequired = true,
    readOnly = true,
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
    "/gitea-admin",
    "/lib",
    "/lib64",
    "/manifests",
    "/mongo-config",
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

local function opt_int(value, default, min_val, max_val, label)
    if value == nil then return default end
    return check_int(value, min_val, max_val, label)
end

local function opt_bool(value, default, label)
    if value == nil then return default end
    assert(type(value) == "boolean", label .. " 必须是布尔值")
    return value
end

local function sorted_keys(tbl)
    local keys = {}
    for key in pairs(tbl) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

local function valid_identifier(name)
    if type(name) ~= "string" or #name < 1 or #name > 32 then
        return false
    end
    if #name == 1 then
        return name:match("^[a-z0-9]$") ~= nil
    end
    return name:match("^[a-z0-9][a-z0-9%-]*[a-z0-9]$") ~= nil
end

local function validate_schema(path)
    assert(type(path) == "string" and #path >= 7 and #path <= 128, "部署清单 main.schema 必须是必填的相对 .proto 路径")
    assert(path:sub(1, 1) ~= "/" and path:sub(-1) ~= "/", "部署清单 main.schema 不能以斜杠开头或结尾")
    assert(not path:find("//", 1, true), "部署清单 main.schema 不能包含空路径段")
    assert(path:sub(-6) == ".proto", "部署清单 main.schema 必须以 .proto 结尾")
    for segment in path:gmatch("[^/]+") do
        assert(segment ~= "." and segment ~= ".." and segment:match("^[A-Za-z0-9._-]+$"),
            "部署清单 main.schema 包含非法路径段: " .. segment)
    end
    return path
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
        assert(type(item) == "string" and #item >= 1 and #item <= 1024 and utf8.len(item) and not item:find("%z"),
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

    local tpl_names = sorted_keys(raw.templates)
    assert(#tpl_names >= 1 and #tpl_names <= M.MAX_SANDBOX_TEMPLATES,
        "部署清单 sandboxes.templates 必须包含 1 到 " .. M.MAX_SANDBOX_TEMPLATES .. " 个模板")

    local templates = {}
    for _, tpl_name in ipairs(tpl_names) do
        assert(valid_identifier(tpl_name), "部署清单沙盒模板名无效: " .. tostring(tpl_name))
        local tpl = raw.templates[tpl_name]
        local tpl_label = "部署清单 sandboxes.templates." .. tpl_name
        assert(is_object(tpl), tpl_label .. " 必须是对象")
        check_whitelist(tpl, TEMPLATE_KEYS, tpl_label)

        local idle_timeout = opt_int(tpl.idleTimeoutSeconds, 300, 10, 3600, tpl_label .. ".idleTimeoutSeconds")
        local egress = opt_bool(tpl.egress, false, tpl_label .. ".egress")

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

        local internal_targets = {}
        if tpl.internalTargets ~= nil then
            assert(is_array(tpl.internalTargets) and #tpl.internalTargets <= 8,
                tpl_label .. ".internalTargets 必须是字符串数组")
            local seen_targets = {}
            local count = 0
            for index, target in pairs(tpl.internalTargets) do
                assert(math.type(index) == "integer" and index >= 1 and index <= #tpl.internalTargets,
                    tpl_label .. ".internalTargets 索引无效")
                assert(type(target) == "string" and ALLOWED_INTERNAL_TARGETS[target],
                    tpl_label .. ".internalTargets 包含不支持的内部目标: " .. tostring(target))
                assert(not seen_targets[target], tpl_label .. ".internalTargets 包含重复项: " .. target)
                seen_targets[target] = true
                count = count + 1
                internal_targets[index] = target
            end
            assert(count == #tpl.internalTargets, tpl_label .. ".internalTargets 不能包含空洞")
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
            assert(valid_identifier(c.name), c_label .. ".name 无效")
            assert(not container_names[c.name], c_label .. ".name 重复: " .. c.name)
            container_names[c.name] = true

            local image = validate_image(c.image, c_label .. ".image")
            assert(c.user == "65532:65532", c_label .. ".user 必须固定为 65532:65532")

            local workdir = c.workdir ~= nil and validate_mount_path(c.workdir, c_label .. ".workdir") or nil
            local command = c.command ~= nil and validate_argv(c.command, c_label .. ".command") or nil
            local memory_mib = opt_int(c.memoryMiB, M.DEFAULT_MEMORY_MIB, M.MIN_MEMORY_MIB, M.MAX_MEMORY_MIB,
                c_label .. ".memoryMiB")
            local shm_mib = opt_int(c.shmMiB, nil, 16, 2048, c_label .. ".shmMiB")
            local tmpfs_mib = opt_int(c.tmpfsMiB, 256, 16, 4096, c_label .. ".tmpfsMiB")
            local mount_app_volumes = nil
            if c.mountAppVolumes ~= nil then
                assert(has_app_volume, c_label .. ".mountAppVolumes 需要主容器声明 main.volume")
                assert(is_array(c.mountAppVolumes) and #c.mountAppVolumes >= 1
                    and #c.mountAppVolumes <= M.MAX_SANDBOX_VOLUMES,
                    c_label .. ".mountAppVolumes 必须包含 1 到 " .. M.MAX_SANDBOX_VOLUMES .. " 个卷挂载")
                mount_app_volumes = {}
                local seen_vol_names = {}
                local seen_mount_paths = {}
                local vol_count = 0
                for vol_index, vol in pairs(c.mountAppVolumes) do
                    assert(math.type(vol_index) == "integer" and vol_index >= 1 and vol_index <= #c.mountAppVolumes,
                        c_label .. ".mountAppVolumes 索引无效")
                    vol_count = vol_count + 1
                    local v_label = c_label .. ".mountAppVolumes[" .. tostring(vol_index) .. "]"
                    assert(is_object(vol), v_label .. " 必须是对象")
                    check_whitelist(vol, MOUNT_APP_VOLUME_KEYS, v_label)
                    assert(valid_identifier(vol.name), v_label .. ".name 无效")
                    assert(not seen_vol_names[vol.name], v_label .. ".name 重复: " .. vol.name)
                    seen_vol_names[vol.name] = true
                    local mount_path = validate_mount_path(vol.mountPath, v_label .. ".mountPath")
                    assert(not seen_mount_paths[mount_path], v_label .. ".mountPath 重复: " .. mount_path)
                    seen_mount_paths[mount_path] = true
                    assert(vol.subpathRequired == true, v_label .. ".subpathRequired 必须为 true")
                    local read_only = opt_bool(vol.readOnly, false, v_label .. ".readOnly")
                    mount_app_volumes[vol_index] = {
                        name = vol.name,
                        mount_path = mount_path,
                        subpath_required = true,
                        read_only = read_only,
                    }
                end
                assert(vol_count == #c.mountAppVolumes, c_label .. ".mountAppVolumes 不能包含空洞")
            end

            containers[index] = {
                name = c.name,
                image = image,
                user = c.user,
                workdir = workdir,
                command = command,
                memory_mib = memory_mib,
                shm_mib = shm_mib,
                tmpfs_mib = tmpfs_mib,
                mount_app_volumes = mount_app_volumes,
            }
        end
        assert(container_count == #tpl.containers, tpl_label .. ".containers 不能包含空洞")

        assert(is_object(tpl.channels), tpl_label .. ".channels 必须是对象")
        local ch_names = sorted_keys(tpl.channels)
        assert(#ch_names >= 1 and #ch_names <= M.MAX_SANDBOX_CHANNELS,
            tpl_label .. ".channels 必须包含 1 到 " .. M.MAX_SANDBOX_CHANNELS .. " 个通道")

        local channels = {}
        for _, ch_name in ipairs(ch_names) do
            assert(valid_identifier(ch_name), tpl_label .. ".channels 名称无效: " .. tostring(ch_name))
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
            internal_targets = #internal_targets > 0 and internal_targets or nil,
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
    for _, tpl_name in ipairs(sorted_keys(deploy.sandboxes.templates)) do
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

---严格按白名单校验并规范化 `/opt/skynet/deploy.json` 内容。
---@param raw string
---@param opts { allow_sandboxes?: boolean }?
---@return table
function M.parse(raw, opts)
    assert(type(raw) == "string" and #raw > 0 and #raw <= M.MAX_BYTES, "部署清单大小无效")
    local ok, doc = pcall(strict.decode, raw)
    assert(ok and is_object(doc), "部署清单必须是有效的 JSON 对象")
    check_whitelist(doc, TOP_LEVEL_KEYS, "部署清单")
    assert(type(doc.schemaVersion) == "number" and doc.schemaVersion == 1, "部署清单 schemaVersion 必须为 1")

    assert(is_object(doc.main), "部署清单缺少必填的 main 对象")
    check_whitelist(doc.main, MAIN_KEYS, "部署清单 main")
    local schema = validate_schema(doc.main.schema)
    local memory_mib = opt_int(doc.main.memoryMiB, M.DEFAULT_MEMORY_MIB, M.MIN_MEMORY_MIB, M.MAX_MEMORY_MIB,
        "部署清单 main.memoryMiB")
    local egress = opt_bool(doc.main.egress, false, "部署清单 main.egress")
    local volume_mount_path = nil
    if doc.main.volume ~= nil then
        assert(is_object(doc.main.volume), "部署清单 main.volume 必须是对象")
        check_whitelist(doc.main.volume, VOLUME_KEYS, "部署清单 main.volume")
        volume_mount_path = validate_mount_path(doc.main.volume.mountPath)
    end

    local settings = {}
    if doc.settings ~= nil then
        assert(is_object(doc.settings), "部署清单 settings 必须是对象")
        local keys = sorted_keys(doc.settings)
        assert(#keys <= M.MAX_SETTINGS, "部署清单 settings 数量超过上限")
        for _, key in ipairs(keys) do
            assert(AppEnvironment.valid_env_key(key), "部署清单 settings 参数名无效: " .. tostring(key))
            assert(not AppEnvironment.is_reserved(key), "部署清单 settings 不能覆盖平台保留键: " .. key)
            local def = doc.settings[key]
            local def_label = "部署清单 settings." .. key
            assert(is_object(def), def_label .. " 必须是对象")
            check_whitelist(def, SETTING_KEYS, def_label)
            assert(valid_title(def.title), def_label .. ".title 必须是有效标题")
            local secret = opt_bool(def.secret, false, def_label .. ".secret")
            local required = opt_bool(def.required, false, def_label .. ".required")
            local default_value
            if def.default ~= nil then
                assert(type(def.default) == "string"
                    and #def.default <= AppEnvironment.MAX_SETTING_VALUE_BYTES
                    and utf8.len(def.default)
                    and not def.default:find("[%z\r\n]"),
                    def_label .. ".default 必须是有效字符串")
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
        assert(type(opts) == "table" and opts.allow_sandboxes == true, "仅平台应用允许声明 sandboxes 沙盒模板")
        sandboxes = parse_sandboxes(doc.sandboxes, volume_mount_path ~= nil)
    end

    return {
        schema_version = 1,
        schema = schema,
        memory_mib = memory_mib,
        egress = egress,
        volume_mount_path = volume_mount_path,
        settings = settings,
        sandboxes = sandboxes,
    }
end

return M
