-- 项目控制连接与工具进程共用的非阻塞 I/O。所有 fd 留在当前进程，不传给外部命令。
local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local poll = require("posix.poll").poll
local signal = require("posix.signal")
local socket = require("posix.sys.socket")
local time = require("posix.time")
local unistd = require("posix.unistd")
local M = { close = unistd.close }
assert(signal.signal(signal.SIGPIPE, signal.SIG_IGN))

function M.configure(fd)
    assert(fcntl.fcntl(fd, fcntl.F_SETFD, fcntl.FD_CLOEXEC))
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))
    return fd
end

function M.connect(path)
    local fd = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
    local ok, err = socket.connect(fd, { family = socket.AF_UNIX, path = path })
    if not ok then
        unistd.close(fd); error(err)
    end
    return M.configure(fd)
end

function M.now()
    local ts = assert(time.clock_gettime(time.CLOCK_MONOTONIC))
    return ts.tv_sec + ts.tv_nsec / 1e9
end

function M.poll(fds, timeout)
    local events = {}
    for _, fd in ipairs(fds) do events[fd] = { events = { IN = true } } end
    local count, err, code = poll(events, timeout)
    local ready = {}
    if code == errno.EINTR or count == 0 then return ready end
    assert(count, err)
    for _, fd in ipairs(fds) do
        local r = events[fd].revents
        if r.IN or r.HUP or r.ERR or r.NVAL then ready[#ready + 1] = fd end
    end
    return ready
end

function M.read(fd, size)
    local data, err, code = unistd.read(fd, math.min(size or 32768, 32768))
    if code == errno.EINTR or code == errno.EAGAIN then return nil end
    if code == errno.EIO then return "" end -- Linux PTY 的对端已经关闭。
    return assert(data, err)
end

function M.write(fd, data)
    local offset = 0
    while offset < #data do
        local n, err, code = unistd.write(fd, data, #data - offset, offset)
        if code == errno.EAGAIN then
            local ready, message, reason = poll({ [fd] = { events = { OUT = true } } }, 30000)
            if reason ~= errno.EINTR then assert(ready and ready > 0, message or "项目连接写入超时") end
        elseif code ~= errno.EINTR then
            assert(n and n > 0, err)
            offset = offset + n
        end
    end
end

return M
