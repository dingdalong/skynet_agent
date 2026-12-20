local Base64 = {}

local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local lookup = {}
for index = 1, #alphabet do
    lookup[alphabet:byte(index)] = index - 1
end

---@param text string
---@param max_len integer?
---@return string
function Base64.decode(text, max_len)
    local limit = max_len or (1024 * 1024)
    assert(type(text) == "string" and #text <= limit, "二进制数据过大或无效")
    local cleaned = text:gsub("%s+", "")
    assert(#cleaned % 4 == 0, "Base64 数据长度无效")
    local out = {}
    for index = 1, #cleaned, 4 do
        local a = assert(lookup[cleaned:byte(index)], "Base64 字符无效")
        local b = assert(lookup[cleaned:byte(index + 1)], "Base64 字符无效")
        local c3, c4 = cleaned:byte(index + 2), cleaned:byte(index + 3)
        if c3 == 61 then assert(c4 == 61, "Base64 填充无效") end
        if c3 == 61 or c4 == 61 then assert(index + 3 == #cleaned, "Base64 填充无效") end
        local c = c3 == 61 and 0 or assert(lookup[c3], "Base64 字符无效")
        local d = c4 == 61 and 0 or assert(lookup[c4], "Base64 字符无效")
        local combined = (a << 18) | (b << 12) | (c << 6) | d
        out[#out + 1] = string.char((combined >> 16) & 0xff)
        if c3 ~= 61 then out[#out + 1] = string.char((combined >> 8) & 0xff) end
        if c4 ~= 61 then out[#out + 1] = string.char(combined & 0xff) end
    end
    return table.concat(out)
end

---@param bytes string
---@return string
function Base64.encode(bytes)
    assert(type(bytes) == "string", "二进制数据必须是字符串")
    local out = {}
    local len = #bytes
    for index = 1, len, 3 do
        local b1 = bytes:byte(index)
        local b2 = index + 1 <= len and bytes:byte(index + 1) or 0
        local b3 = index + 2 <= len and bytes:byte(index + 2) or 0
        local combined = (b1 << 16) | (b2 << 8) | b3
        local c1 = ((combined >> 18) & 0x3f) + 1
        local c2 = ((combined >> 12) & 0x3f) + 1
        local c3 = ((combined >> 6) & 0x3f) + 1
        local c4 = (combined & 0x3f) + 1
        out[#out + 1] = alphabet:sub(c1, c1)
            .. alphabet:sub(c2, c2)
            .. (index + 1 <= len and alphabet:sub(c3, c3) or "=")
            .. (index + 2 <= len and alphabet:sub(c4, c4) or "=")
    end
    return table.concat(out)
end

return Base64
