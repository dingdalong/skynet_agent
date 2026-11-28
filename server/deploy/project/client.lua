package.path = "/opt/skynet/server/?.lua;" .. package.path
package.cpath = "/opt/skynet/server/luaclib/?.so;" .. package.cpath
-- 连接随 process_launcher 的生命周期关闭。Docker 输出帧分别写入两个标准流。
local stream = require("project_stream")
local json = require("cjson")
local wire = require("deploy.project.wire")

local function main()
    local file <close> = assert(io.open(arg[1], "rb"))
    local header = assert(file:read(wire.limit + 1))
    local task = json.decode(header).task
    local sock = stream.connect(wire.socket)
    stream.write(sock, wire.payload(header))
    local fds = { sock }
    if task and task.tty then
        stream.raw(0)
        fds[2] = 0
    end
    while true do
        for _, fd in ipairs(stream.poll(fds, -1)) do
            if fd == sock then
                local kind, size = string.unpack(">BxxxI4", wire.exact(sock, 8))
                assert(size <= 16 * 1024 * 1024, "无效的输出帧")
                local data = wire.exact(sock, size)
                if kind == 3 then return assert(data:byte()) end
                assert(kind == 1 or kind == 2, "无效的输出流")
                stream.write(kind, data)
            else
                local data = stream.read(0)
                if data == "" then fds[2] = nil elseif data then stream.write(sock, data) end
            end
        end
    end
end
local ok, code = pcall(main)
if not ok then io.stderr:write("项目执行服务连接失败: ", tostring(code), "\n") end
os.exit(ok and code or 125)
