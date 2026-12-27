local crypto = require("helper.crypto")
local Frame = require("network.frame")

local M = {}

---128 位确定性 SHA-256 前缀哈希，用于生成沙盒租约标识与模板指纹。
---@param data string
---@return string
function M.hash_hex(data)
    return crypto.sha256_hex(data):sub(1, 32)
end

---常量时间比较两个非空令牌字符串，避免按首字节提前返回泄露信息。
---@param left any
---@param right any
---@return boolean
function M.constant_time_equal(left, right)
    return type(left) == "string" and #left > 0 and crypto.equals(left, right)
end

---校验挂载子路径：仅允许 `[a-z0-9/_-]`，禁止 `..`、开头/结尾 `/` 与空段 `//`。
---@param subpath any
---@return boolean
function M.valid_subpath(subpath)
    if type(subpath) ~= "string" or #subpath < 1 or #subpath > 256 then
        return false
    end
    if not subpath:match("^[a-z0-9/_-]+$") then
        return false
    end
    if subpath:sub(1, 1) == "/" or subpath:sub(-1) == "/" then
        return false
    end
    if subpath:find("//", 1, true) or subpath:find("..", 1, true) then
        return false
    end
    return true
end

---校验挂载逻辑名称（RFC 1123 小写标识符，1..32 字符）。
---@param name any
---@return boolean
function M.valid_mount_name(name)
    if type(name) ~= "string" or #name < 1 or #name > 32 then
        return false
    end
    if #name == 1 then
        return name:match("^[a-z0-9]$") ~= nil
    end
    return name:match("^[a-z0-9][a-z0-9%-]*[a-z0-9]$") ~= nil
end

---校验沙盒 Pod 名称（仅允许 sb- 前缀的小写连字符标识符）。
---@param pod_name any
---@return boolean
function M.valid_pod_name(pod_name)
    if type(pod_name) ~= "string" or #pod_name < 4 or #pod_name > 253 then
        return false
    end
    return pod_name:match("^sb%-[a-z0-9][a-z0-9%-]*[a-z0-9]$") ~= nil
end

---校验沙盒 Pod UID。
---@param pod_uid any
---@return boolean
function M.valid_pod_uid(pod_uid)
    if type(pod_uid) ~= "string" or #pod_uid < 1 or #pod_uid > 128 then
        return false
    end
    return pod_uid:match("^[A-Za-z0-9._%-]+$") ~= nil
end

---校验租约键。
---@param lease_key any
---@return boolean
function M.valid_lease_key(lease_key)
    if type(lease_key) ~= "string" or #lease_key < 1 or #lease_key > 256 then
        return false
    end
    if not lease_key:match("^[A-Za-z0-9._:/-]+$") then
        return false
    end
    if lease_key:find("..", 1, true) then
        return false
    end
    return true
end

---清洗可选展示名称，用于容器标签便于运维排障。
---@param display_name any
---@return string?
function M.sanitize_display_name(display_name)
    if display_name == nil or display_name == "" then
        return nil
    end
    if type(display_name) ~= "string" then
        return nil
    end
    local cleaned = display_name:gsub("%c", ""):match("^%s*(.-)%s*$")
    if not cleaned or cleaned == "" or not utf8.len(cleaned) then
        return nil
    end
    if #cleaned > 128 then
        local cut = 0
        for pos, codepoint in utf8.codes(cleaned) do
            local char_len = (codepoint < 0x80 and 1)
                or (codepoint < 0x800 and 2)
                or (codepoint < 0x10000 and 3)
                or 4
            if pos + char_len - 1 > 128 then
                break
            end
            cut = pos + char_len - 1
        end
        cleaned = cleaned:sub(1, cut)
        if cleaned == "" then
            return nil
        end
    end
    return cleaned
end

local ALLOWED_INTERNAL_TARGETS = {
    platform_web = "endpoint",
    platform_web_entry_port = "port",
}

---校验 App Center 下发的解析后内部目标地址（host:port）。
---@param endpoint any
---@return boolean
function M.valid_internal_target(endpoint)
    if type(endpoint) ~= "string" or #endpoint < 3 or #endpoint > 255 or endpoint:find("[%s%c]") then
        return false
    end
    local host, raw_port = endpoint:match("^([a-zA-Z0-9%.%-]+):(%d+)$")
    local port = raw_port and math.tointeger(raw_port) or nil
    return host ~= nil and port ~= nil and port >= 1 and port <= 65535
end

---校验并复制解析后的内部目标映射表。
---@param targets any
---@return table<string, string>?
function M.validate_internal_targets(targets)
    if targets == nil then
        return nil
    end
    assert(type(targets) == "table", "沙盒内部目标配置无效")
    local out = {}
    for key, value in pairs(targets) do
        local kind = ALLOWED_INTERNAL_TARGETS[key]
        assert(kind ~= nil, "不支持的沙盒内部目标: " .. tostring(key))
        if kind == "endpoint" then
            assert(M.valid_internal_target(value), "沙盒内部目标地址无效: " .. tostring(value))
            out[key] = value
        else
            local raw = type(value) == "number" and tostring(math.tointeger(value) or "") or tostring(value)
            local port = raw:match("^%d+$") and math.tointeger(raw) or nil
            assert(port and port >= 1 and port <= 65535, "沙盒内部目标端口无效: " .. tostring(value))
            out[key] = tostring(port)
        end
    end
    return next(out) and out or nil
end

---计算租约唯一哈希。
---@param app_id string
---@param template_name string
---@param lease_key string
---@return string
function M.lease_hash(app_id, template_name, lease_key)
    return M.hash_hex(app_id .. "\0" .. template_name .. "\0" .. lease_key)
end

---收集模板中全部容器声明的必填应用卷挂点名集合。
---@param template table
---@return table<string, boolean>
function M.required_mounts(template)
    local required = {}
    for _, c in ipairs(template.containers or {}) do
        if type(c.mount_app_volumes) == "table" then
            for _, vol in ipairs(c.mount_app_volumes) do
                if type(vol) == "table" and type(vol.name) == "string" then
                    required[vol.name] = true
                end
            end
        end
    end
    return required
end

---按当前已同步策略校验首包鉴权请求，返回授权上下文。
---@param policies table<string, table>
---@param req table
---@return table
function M.authorize(policies, req)
    assert(type(req) == "table", "无效的沙盒请求")
    local op = req.op
    if op == nil then
        op = "exec"
    end
    assert(op == "exec" or op == "release" or op == "release_confirm", "不支持的沙盒操作")
    local app_id = req.app_id
    assert(Frame.valid_app(app_id), "应用 ID 无效")
    local app_policy = policies and policies[app_id]
    assert(type(app_policy) == "table" and type(app_policy.sandboxes) == "table", "应用未授权沙盒策略")
    assert(M.constant_time_equal(req.token, app_policy.token), "沙盒鉴权令牌无效")

    local template_name = req.template
    local templates = app_policy.sandboxes.templates
    assert(type(template_name) == "string" and type(templates) == "table" and type(templates[template_name]) == "table",
        "沙盒模板未授权")
    local template = templates[template_name]

    assert(M.valid_lease_key(req.lease_key), "沙盒租约标识无效")
    local lease_hash = M.lease_hash(app_id, template_name, req.lease_key)
    local display_name = M.sanitize_display_name(req.display_name)

    if op == "release" then
        return {
            op = "release",
            app_id = app_id,
            app_policy = app_policy,
            template_name = template_name,
            template = template,
            lease_key = req.lease_key,
            lease_hash = lease_hash,
            display_name = display_name,
        }
    end

    if op == "release_confirm" then
        assert(M.valid_pod_name(req.pod_name), "沙盒实例 pod_name 无效")
        assert(M.valid_pod_uid(req.pod_uid), "沙盒实例 pod_uid 无效")
        return {
            op = "release_confirm",
            app_id = app_id,
            app_policy = app_policy,
            template_name = template_name,
            template = template,
            lease_key = req.lease_key,
            lease_hash = lease_hash,
            pod_name = req.pod_name,
            pod_uid = req.pod_uid,
            display_name = display_name,
        }
    end

    local channel_name = req.channel
    local channels = template.channels
    assert(type(channel_name) == "string" and type(channels) == "table" and type(channels[channel_name]) == "table",
        "沙盒通道未授权")
    local channel = channels[channel_name]

    assert(req.subpath == nil, "沙盒握手已统一改用 mountSubpaths")
    local required = M.required_mounts(template)
    local mount_subpaths = nil
    if next(required) ~= nil then
        assert(type(app_policy.volume_name) == "string" and app_policy.volume_name ~= "", "应用缺少私有卷声明")
        assert(type(req.mountSubpaths) == "table", "沙盒挂载子路径非法")
        mount_subpaths = {}
        for mount_name, subpath in pairs(req.mountSubpaths) do
            assert(M.valid_mount_name(mount_name) and required[mount_name],
                "沙盒挂载名未在模板白名单中声明: " .. tostring(mount_name))
            assert(M.valid_subpath(subpath), "沙盒挂载子路径非法")
            mount_subpaths[mount_name] = subpath
        end
        for mount_name in pairs(required) do
            assert(mount_subpaths[mount_name] ~= nil, "缺少必填沙盒挂载子路径: " .. mount_name)
        end
    elseif req.mountSubpaths ~= nil then
        assert(type(req.mountSubpaths) == "table" and next(req.mountSubpaths) == nil, "沙盒模板未声明应用卷挂载")
    end

    local resolved_internal_targets = M.validate_internal_targets(template.resolved_internal_targets)

    return {
        op = "exec",
        app_id = app_id,
        app_policy = app_policy,
        template_name = template_name,
        template = template,
        resolved_internal_targets = resolved_internal_targets,
        lease_key = req.lease_key,
        lease_hash = lease_hash,
        channel_name = channel_name,
        channel = channel,
        mount_subpaths = mount_subpaths,
        display_name = display_name,
        existing_only = req.existing_only == true,
    }
end

return M
