-- 独立 Lua 入口共用。所有参数单独引用，标准输入不进入命令行。
local M = {}
local function quote(value)
    assert(type(value) == "string" and not value:find("%z"), "无效的命令参数")
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

function M.run(argv, input, env)
    local words = {}
    for key, value in pairs(env or {}) do
        assert(key:match("^[A-Z_][A-Z_0-9]*$"), "无效的环境变量名")
        words[#words + 1] = key .. "=" .. quote(value)
    end
    for _, value in ipairs(argv) do words[#words + 1] = quote(value) end
    local command = table.concat(words, " ")
    if input == nil then
        local pipe = assert(io.popen(command, "r"))
        local data = pipe:read("a")
        return pipe:close() and data or nil
    end
    -- popen 是单向管道。mkstemp 创建的私有文件只接收子进程输出。
    local output = os.tmpname()
    local cleanup <close> = setmetatable({}, { __close = function() os.remove(output) end })
    local pipe = assert(io.popen(command .. " >" .. quote(output), "w"))
    local sent = pipe:write(input)
    if not pipe:close() or not sent then return nil end
    local file <close> = assert(io.open(output, "rb"))
    return file:read("a")
end

return M
