local json = require("cjson")

local M = {
    KIND_CHUNK = 1,
    KIND_EOF = 2,
    KIND_RESULT = 3,
    KIND_ERROR = 6,
    MAX_HANDSHAKE_BYTES = 16 * 1024,
    MAX_FRAME_BYTES = 1024 * 1024,
    MAX_ARCHIVE_BYTES = 64 * 1024 * 1024,
}

---编码构建请求首包（4 字节大端长度 + UTF-8 JSON）。
---@param payload table
---@return string
function M.encode_handshake(payload)
    local body = json.encode(payload)
    assert(#body > 0 and #body <= M.MAX_HANDSHAKE_BYTES, "构建握手请求过长")
    return string.pack(">I4", #body) .. body
end

---解析构建请求首包。
---@param read_exact fun(size: integer): string?
---@return table?
function M.read_handshake(read_exact)
    local head = read_exact(4)
    if not head or #head < 4 then
        return nil
    end
    local length = string.unpack(">I4", head)
    assert(length > 0 and length <= M.MAX_HANDSHAKE_BYTES, "构建握手长度无效")
    local raw = read_exact(length)
    assert(raw and #raw == length, "构建握手数据不完整")
    local ok, decoded = pcall(json.decode, raw)
    assert(ok and type(decoded) == "table", "构建握手 JSON 无效")
    return decoded
end

---编码单帧（kind:u8 | len:u32 | data）。
---@param kind integer
---@param data string?
---@return string
function M.encode_frame(kind, data)
    assert(data == nil or type(data) == "string", "构建帧数据必须是字符串或 nil")
    local body = data == nil and "" or data
    assert(math.type(kind) == "integer" and kind >= 0 and kind <= 255, "无效构建帧类型")
    assert(#body <= M.MAX_FRAME_BYTES, "构建帧数据超过上限")
    return string.pack(">BI4", kind, #body) .. body
end

---解析单帧；对端干净关闭返回 nil。
---@param read_exact fun(size: integer): string?
---@return integer? kind
---@return string? data
function M.read_frame(read_exact)
    local head = read_exact(5)
    if not head or #head == 0 then
        return nil
    end
    if #head < 5 then
        error("构建帧头不完整")
    end
    local kind, length = string.unpack(">BI4", head)
    assert(length <= M.MAX_FRAME_BYTES, "构建帧长度超过上限")
    if length == 0 then
        return kind, ""
    end
    local data = read_exact(length)
    assert(data and #data == length, "构建帧数据不完整")
    return kind, data
end

---编码 JSON 结果帧（kind=3）。
---@param payload table
---@return string
function M.encode_result(payload)
    local body = json.encode(payload)
    return M.encode_frame(M.KIND_RESULT, body)
end

---编码错误响应帧（kind=6）。
---@param message any
---@return string
function M.encode_error(message)
    local text = tostring(message or "应用构建失败")
    text = (text:match("([^\n]+)") or text):gsub("^.-:%d+:%s*", "")
    if #text > 2048 then
        text = text:sub(1, 2048)
    end
    return M.encode_frame(M.KIND_ERROR, text)
end

return M
