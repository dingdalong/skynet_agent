local skynet = require("skynet")
local socket = require("skynet.socket")
local cluster = require("skynet.cluster")
local json = require("cjson")
local lfs = require("lfs")
local rpc = require("rpc")
local error_code = require("error_code")
local dns = require("helper.dns")
local nodes = require("platform.nodes")
local Wire = require("platform.builder_wire")
local config = require("etc.cfg")

local CHUNK_BYTES = 128 * 1024
local UPLOAD_TIMEOUT_TICKS = 30000
local CENTER_RPC_TIMEOUT_TICKS = 6000
-- App Center 内部 _call_gateway 鉴权最多占 15s：prepare 需叠加 crane 45s + 余量取 75s，save 取 30s。
local PREPARE_REVIEW_TIMEOUT_TICKS = 7500
local SAVE_REVIEW_TIMEOUT_TICKS = 3000

local Client = {}

local function parse_endpoint(addr)
    assert(type(addr) == "string" and addr ~= "", "缺少 APP_BUILDER_ADDR 配置")
    local host, raw_port = addr:match("^%[([%x:]+)%]:(%d+)$")
    if not host then
        host, raw_port = addr:match("^([^:%s]+):(%d+)$")
    end
    local port = raw_port and math.tointeger(raw_port) or nil
    assert(host and port and port >= 1 and port <= 65535, "APP_BUILDER_ADDR 地址无效: " .. tostring(addr))
    return host, port
end

local function connect_tcp(addr)
    local host, port = parse_endpoint(addr)
    local deadline = skynet.now() + 100
    local last_err
    while true do
        local remaining = deadline - skynet.now()
        if remaining <= 0 then
            error("无法连接应用构建器: " .. tostring(last_err or "timeout"), 0)
        end
        local ip, resolve_err = dns.resolve(host, { timeout_ticks = remaining })
        if ip then
            local sid, err = socket.open(ip, port)
            if sid then
                return sid
            end
            last_err = err
        else
            last_err = resolve_err
        end
        if skynet.now() < deadline then
            skynet.sleep(2)
        end
    end
end

local function call_center(command, args, timeout_ticks)
    local app_cfg = config.application or {}
    local caller_app_id = assert(app_cfg.id, "缺少当前应用 ID")
    local caller_key = assert(app_cfg.key, "缺少当前应用注册凭据")
    local ok_proxy, center = pcall(cluster.proxy, "center", "@center")
    if not ok_proxy or not center then
        return { ok = false, error = "无法连接应用中心" }
    end
    local code, result = rpc.call_timeout(
        timeout_ticks or CENTER_RPC_TIMEOUT_TICKS,
        center,
        command,
        caller_app_id,
        caller_key,
        args
    )
    if code ~= error_code.succ then
        if nodes.reconnect then nodes.reconnect("center") end
        return { ok = false, error = "应用中心控制面调用失败" }
    end
    if type(result) ~= "table" then
        return { ok = false, error = "应用中心返回结果无效" }
    end
    return result
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.issue_build_ticket(actor, args)
    return call_center("platform_issue_build_ticket", {
        app_id = args.app_id,
        name = args.name,
        description = args.description,
        reset = args.reset == true,
        as_admin = args.as_admin ~= false,
        user_id = actor.user_id,
        username = actor.username,
    })
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.get_test_logs(actor, args)
    return call_center("platform_get_test_logs", {
        app_id = args.app_id,
        tail_lines = args.tail_lines,
        user_id = actor.user_id,
        username = actor.username,
    })
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.prepare_ai_review(actor, args)
    return call_center("platform_prepare_ai_review", {
        app_id = args.app_id,
        user_id = actor.user_id,
        username = actor.username,
    }, PREPARE_REVIEW_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.save_ai_review(actor, args)
    return call_center("platform_save_ai_review", {
        app_id = args.app_id,
        image_id = args.image_id,
        reviewed_name = args.reviewed_name,
        ai_review = args.ai_review,
        user_id = actor.user_id,
        username = actor.username,
    }, SAVE_REVIEW_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.submit_release(actor, args)
    return call_center("platform_submit_release", {
        app_id = args.app_id,
        name = args.name,
        exception_note = args.exception_note,
        user_id = actor.user_id,
        username = actor.username,
    })
end

---将已打包的产物归档分块流式上传至独立 App Builder 并等待构建与测试槽部署结果。
---@param builder_addr string
---@param build_ticket string
---@param app_id string
---@param archive_path string
---@param timeout_ticks integer?
---@param reader userdata|table? 已按 O_NOFOLLOW 打开的安全只读句柄
---@return table
function Client.upload_to_builder(builder_addr, build_ticket, app_id, archive_path, timeout_ticks, reader)
    local archive_bytes
    if reader ~= nil then
        archive_bytes = assert(math.tointeger(reader:size()), "产物归档大小无效")
    else
        local attr = assert(lfs.symlinkattributes(archive_path), "产物归档不存在: " .. tostring(archive_path))
        assert(attr.mode == "file", "产物归档必须是普通文件")
        archive_bytes = assert(math.tointeger(attr.size), "产物归档大小无效")
    end
    assert(archive_bytes > 0 and archive_bytes <= Wire.MAX_ARCHIVE_BYTES, "产物归档大小超过 64 MiB 上限")

    local sid = connect_tcp(builder_addr)
    local done = false
    skynet.timeout(timeout_ticks or UPLOAD_TIMEOUT_TICKS, function()
        if not done then
            pcall(socket.shutdown, sid)
        end
    end)
    local guard <close> = setmetatable({}, {
        __close = function()
            done = true
            pcall(socket.close, sid)
        end,
    })
    local _ = guard

    local handshake = Wire.encode_handshake({
        build_ticket = build_ticket,
        app_id = app_id,
        archive_bytes = archive_bytes,
    })
    assert(socket.write(sid, handshake), "发送构建握手失败")

    if reader ~= nil then
        while true do
            local chunk, read_err = reader:read(CHUNK_BYTES)
            assert(read_err == nil, "读取产物归档失败: " .. tostring(read_err))
            if not chunk or #chunk == 0 then break end
            assert(socket.write(sid, Wire.encode_frame(Wire.KIND_CHUNK, chunk)), "上传产物分块失败")
        end
    else
        local file <close> = assert(io.open(archive_path, "rb"))
        while true do
            local chunk = file:read(CHUNK_BYTES)
            if not chunk or #chunk == 0 then break end
            assert(socket.write(sid, Wire.encode_frame(Wire.KIND_CHUNK, chunk)), "上传产物分块失败")
        end
    end
    assert(socket.write(sid, Wire.encode_frame(Wire.KIND_EOF, "")), "发送产物结束帧失败")

    local function read_exact(size)
        local data = socket.read(sid, size)
        if not data or #data < size then return nil end
        return data
    end
    local kind, payload = Wire.read_frame(read_exact)
    assert(kind ~= nil, "应用构建器未返回结果（可能超时或连接断开）")
    if kind == Wire.KIND_ERROR then
        error(payload ~= "" and payload or "应用构建失败", 0)
    end
    assert(kind == Wire.KIND_RESULT, "应用构建器返回未知帧类型: " .. tostring(kind))
    local ok, decoded = pcall(json.decode, payload)
    assert(ok and type(decoded) == "table", "应用构建器返回结果 JSON 无效")
    return decoded
end

return Client
