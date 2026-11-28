local stream = require("deploy.project.stream")
local M = { socket = "/run/skynet-project/broker.sock", limit = 2 * 1024 * 1024 }

function M.exact(fd, size)
    local parts = {}
    while size > 0 do
        assert(#stream.poll({ fd }, 30000) > 0, "项目连接读取超时")
        local data = stream.read(fd, size)
        assert(data ~= "", "项目连接已关闭")
        if data then
            parts[#parts + 1] = data
            size = size - #data
        end
    end
    return table.concat(parts)
end

function M.payload(value)
    assert(#value <= M.limit, "项目请求过长")
    return string.pack(">I4", #value) .. value
end

function M.frame(fd, kind, data)
    stream.write(fd, string.pack(">BxxxI4", kind, #data) .. data)
end

return M
