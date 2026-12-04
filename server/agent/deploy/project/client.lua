package.path = "/opt/skynet/server/agent/?.lua;" .. package.path
package.cpath = "/opt/skynet/server/server_template/luaclib/?.so;" .. package.cpath
-- 连接随 process_launcher 的生命周期关闭。Docker 输出帧分别写入两个标准流。
local stream = require("deploy.project.stream")
local json = require("cjson")
local wire = require("deploy.project.wire")

-- 转发到远端 PTY 的输入在本地保持逐字节原样。
local function raw_input()
    local t = require("posix.termio")
    local attr = assert(t.tcgetattr(0))
    attr.iflag = attr.iflag & ~(t.IGNBRK | t.BRKINT | t.PARMRK | t.ISTRIP | t.INLCR | t.IGNCR | t.ICRNL | t.IXON)
    attr.oflag = attr.oflag & ~t.OPOST
    attr.lflag = attr.lflag & ~(t.ECHO | t.ECHONL | t.ICANON | t.ISIG | t.IEXTEN)
    attr.cflag = (attr.cflag & ~(t.CSIZE | t.PARENB)) | t.CS8
    attr.cc[t.VMIN], attr.cc[t.VTIME] = 1, 0
    assert(t.tcsetattr(0, t.TCSANOW, attr))
end

local function main()
    local file <close> = assert(io.open(arg[1], "rb"))
    local header = assert(file:read(wire.limit + 1))
    local task = json.decode(header).task
    local sock = stream.connect(wire.socket)
    stream.write(sock, wire.payload(header))
    local fds = { sock }
    if task and task.tty then
        raw_input()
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
