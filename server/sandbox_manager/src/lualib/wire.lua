local json = require("cjson")

local M = {
    KIND_STDOUT = 1,
    KIND_STDERR = 2,
    KIND_EXIT = 3,
    KIND_STDIN = 4,
    KIND_META = 5,
    KIND_ERROR = 6,
    MAX_HANDSHAKE_BYTES = 64 * 1024,
    MAX_FRAME_BYTES = 4 * 1024 * 1024,
}

---编码首包鉴权握手请求（4 字节大端长度 + UTF-8 JSON）。
---@param payload table
---@return string
function M.encode_handshake(payload)
    local body = json.encode(payload)
    assert(#body > 0 and #body <= M.MAX_HANDSHAKE_BYTES, "沙盒握手请求过长")
    return string.pack(">I4", #body) .. body
end

---从流式读取函数解析首包鉴权握手请求。
---@param read_exact fun(size: integer): string?
---@return table?
function M.read_handshake(read_exact)
    local head = read_exact(4)
    if not head or #head < 4 then
        return nil
    end
    local length = string.unpack(">I4", head)
    assert(length > 0 and length <= M.MAX_HANDSHAKE_BYTES, "沙盒握手长度无效")
    local raw = read_exact(length)
    assert(raw and #raw == length, "沙盒握手数据不完整")
    local ok, decoded = pcall(json.decode, raw)
    assert(ok and type(decoded) == "table", "沙盒握手 JSON 无效")
    return decoded
end

---编码单条自有帧（kind:u8 | len:u32 | data）。
---@param kind integer
---@param data string?
---@return string
function M.encode_frame(kind, data)
    local body = data or ""
    assert(type(kind) == "number" and kind >= 0 and kind <= 255, "无效帧类型")
    assert(#body <= M.MAX_FRAME_BYTES, "沙盒帧数据超过上限")
    return string.pack(">BI4", kind, #body) .. body
end

---从流式读取函数解析单条自有帧；对端干净断开时返回 nil。
---@param read_exact fun(size: integer): string?
---@return integer? kind
---@return string? data
function M.read_frame(read_exact)
    local head = read_exact(5)
    if not head or #head == 0 then
        return nil
    end
    if #head < 5 then
        error("沙盒帧头不完整")
    end
    local kind, length = string.unpack(">BI4", head)
    assert(length <= M.MAX_FRAME_BYTES, "沙盒帧长度超过上限")
    if length == 0 then
        return kind, ""
    end
    local data = read_exact(length)
    assert(data and #data == length, "沙盒帧数据不完整")
    return kind, data
end

---编码退出码帧（kind=3）。
---@param code integer?
---@return string
function M.encode_exit(code)
    local exit_code = math.tointeger(code) or 125
    return M.encode_frame(M.KIND_EXIT, string.char(exit_code & 255))
end

---编码沙盒实例元信息帧（kind=5，UTF-8 JSON）。
---@param meta table
---@return string
function M.encode_meta(meta)
    assert(type(meta) == "table", "沙盒元信息必须是对象")
    local body = json.encode(meta)
    assert(#body <= M.MAX_HANDSHAKE_BYTES, "沙盒元信息帧过长")
    return M.encode_frame(M.KIND_META, body)
end

---解码沙盒实例元信息帧。
---@param data string
---@return table
function M.decode_meta(data)
    assert(type(data) == "string" and #data > 0 and #data <= M.MAX_HANDSHAKE_BYTES, "沙盒元信息帧无效")
    local ok, decoded = pcall(json.decode, data)
    assert(ok and type(decoded) == "table", "沙盒元信息 JSON 无效")
    return decoded
end

---编码错误拒绝帧（kind=6）。
---@param message any
---@return string
function M.encode_error(message)
    local text = tostring(message or "沙盒执行失败")
    text = (text:match("([^\n]+)") or text):gsub("^.-:%d+:%s*", "")
    if #text > 2048 then
        text = text:sub(1, 2048)
    end
    return M.encode_frame(M.KIND_ERROR, text)
end

return M
