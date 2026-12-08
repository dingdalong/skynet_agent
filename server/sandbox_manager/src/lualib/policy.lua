local json = require("cjson")
local Frame = require("network.frame")

local M = {}

---128 位确定性 FNV-1a 哈希（双独立偏移与盐值），用于生成沙盒租约标识与容器后缀。
---@param data string
---@return string
function M.hash_hex(data)
    local h1, h2 = 0xcbf29ce484222325, 0x84222325cbf29ce4
    local prime = 0x100000001b3
    for i = 1, #data do
        local byte = data:byte(i)
        h1 = (h1 ~ byte) * prime
        h2 = (h2 ~ ((byte + i) & 0xff)) * prime
    end
    return string.format("%016x%016x", h1, h2)
end

---常量时间比较两个令牌字符串，避免按首字节提前返回泄露信息。
---@param left any
---@param right any
---@return boolean
function M.constant_time_equal(left, right)
    if type(left) ~= "string" or type(right) ~= "string" or #left == 0 or #left ~= #right then
        return false
    end
    local diff = 0
    for index = 1, #left do
        diff = diff | (left:byte(index) ~ right:byte(index))
    end
    return diff == 0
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
        cleaned = cleaned:sub(1, 128)
    end
    return cleaned
end

---计算租约唯一哈希。
---@param app_id string
---@param template_name string
---@param lease_key string
---@return string
function M.lease_hash(app_id, template_name, lease_key)
    return M.hash_hex(app_id .. "\0" .. template_name .. "\0" .. lease_key)
end

---计算模板规范指纹，用于检测应用升级或镜像变更并回收旧沙盒。
---@param app_policy table
---@param template_name string
---@return string
function M.template_fingerprint(app_policy, template_name)
    local tpl = app_policy.sandboxes.templates[template_name]
    local parts = {
        "vol=" .. tostring(app_policy.volume_name or ""),
        "idle=" .. tostring(tpl.idle_timeout_seconds or 300),
        "egress=" .. tostring(tpl.egress == true),
    }
    local ports = {}
    for _, port in ipairs(tpl.egress_ports or {}) do
        ports[#ports + 1] = tostring(port)
    end
    table.sort(ports)
    parts[#parts + 1] = "ports=" .. table.concat(ports, ",")
    for _, c in ipairs(tpl.containers or {}) do
        local cmd = c.command and json.encode(c.command) or ""
        local mv = c.mount_app_volume
            and (tostring(c.mount_app_volume.mount_path) .. ":" .. tostring(c.mount_app_volume.subpath_required))
            or ""
        parts[#parts + 1] = table.concat({
            "c",
            tostring(c.name),
            tostring(c.image_id or c.image),
            tostring(c.user),
            tostring(c.workdir or ""),
            cmd,
            tostring(c.memory_mib or ""),
            tostring(c.pids_limit or ""),
            tostring(c.shm_mib or ""),
            tostring(c.tmpfs_mib or ""),
            mv,
        }, "|")
    end
    return M.hash_hex(table.concat(parts, "\n"))
end

---判断模板是否需要挂载应用私有卷子路径。
---@param template table
---@return boolean
function M.needs_subpath(template)
    for _, c in ipairs(template.containers or {}) do
        if c.mount_app_volume ~= nil then
            return true
        end
    end
    return false
end

---按当前已同步策略校验首包鉴权请求，返回授权上下文。
---@param policies table<string, table>
---@param req table
---@return table
function M.authorize(policies, req)
    assert(type(req) == "table", "无效的沙盒请求")
    local op = req.op or "exec"
    assert(op == "exec" or op == "release", "不支持的沙盒操作")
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

    local channel_name = req.channel
    local channels = template.channels
    assert(type(channel_name) == "string" and type(channels) == "table" and type(channels[channel_name]) == "table",
        "沙盒通道未授权")
    local channel = channels[channel_name]

    local subpath = nil
    if M.needs_subpath(template) then
        assert(type(app_policy.volume_name) == "string" and app_policy.volume_name ~= "", "应用缺少私有卷声明")
        assert(M.valid_subpath(req.subpath), "沙盒挂载子路径非法")
        subpath = req.subpath
    elseif req.subpath ~= nil and req.subpath ~= "" then
        assert(M.valid_subpath(req.subpath), "沙盒挂载子路径非法")
        subpath = req.subpath
    end

    return {
        op = "exec",
        app_id = app_id,
        app_policy = app_policy,
        template_name = template_name,
        template = template,
        lease_key = req.lease_key,
        lease_hash = lease_hash,
        channel_name = channel_name,
        channel = channel,
        subpath = subpath,
        display_name = display_name,
        existing_only = req.existing_only == true,
        fingerprint = M.template_fingerprint(app_policy, template_name),
    }
end

return M
