package.path = "/opt/skynet/server/agent/?.lua;" .. package.path
package.cpath = "/opt/skynet/server/server_template/luaclib/?.so;" .. package.cpath
-- 仅将浏览器容器的 Unix Socket 连接转发到本机 Web 宿主回环端口，不暴露其他宿主端口。
local errno = require("posix.errno")
local poll = require("posix.poll")
local signal = require("posix.signal")
local socket = require("posix.sys.socket")
local stat = require("posix.sys.stat")
local unistd = require("posix.unistd")
local stream = require("deploy.project.stream")

local socket_path = assert(arg[1], "缺少桥接 socket 路径")
local port = assert(math.tointeger(arg[2]), "缺少有效的 Web 宿主端口")
assert(port >= 1 and port <= 65535, "Web 宿主端口超出范围")

local max_pairs = 64
local pairs_list = {}
local stopping = false

local function close_pair(pair)
    if pair.closed then return end
    pair.closed = true
    if pair.client then pcall(unistd.close, pair.client) end
    if pair.upstream then pcall(unistd.close, pair.upstream) end
end

local function connect_upstream()
    local fd, err = socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0)
    if not fd then return nil, err end
    stream.configure(fd)
    local ok, connect_err, code = socket.connect(fd, { family = socket.AF_INET, addr = "127.0.0.1", port = port })
    if not ok and code ~= errno.EINPROGRESS then
        unistd.close(fd)
        return nil, connect_err
    end
    return fd
end

local function flush_buffer(fd, buffer)
    if #buffer == 0 then return true end
    local written, _, code = unistd.write(fd, buffer[1])
    if not written then
        if code == errno.EAGAIN or code == errno.EWOULDBLOCK or code == errno.EINTR then return true end
        return false
    end
    if written < #buffer[1] then
        buffer[1] = buffer[1]:sub(written + 1)
    else
        table.remove(buffer, 1)
    end
    return true
end

local function step_read(src, dst, out_buf, pair, half_key)
    local data, _, code = unistd.read(src, 32768)
    if not data then
        if code == errno.EAGAIN or code == errno.EWOULDBLOCK or code == errno.EINTR then return true end
        return false
    end
    if data == "" then
        pair[half_key] = true
        if #out_buf == 0 then pcall(socket.shutdown, dst, socket.SHUT_WR) end
        return true
    end
    out_buf[#out_buf + 1] = data
    return true
end

assert(signal.signal(signal.SIGTERM, function() stopping = true end))
assert(signal.signal(signal.SIGINT, function() stopping = true end))
assert(signal.signal(signal.SIGPIPE, signal.SIG_IGN))

local previous = stat.lstat(socket_path)
if previous and stat.S_ISSOCK(previous.st_mode) ~= 0 then assert(unistd.unlink(socket_path)) end
local listener = stream.configure(assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)))
local old_mask = stat.umask(0x7f)
local bound, bind_err = socket.bind(listener, { family = socket.AF_UNIX, path = socket_path })
stat.umask(old_mask)
assert(bound, bind_err)
assert(socket.listen(listener, 64))

local watch_stdin = os.getenv("SKYNET_BRIDGE_WATCH_STDIN") ~= "0"
if watch_stdin then pcall(stream.configure, 0) end

local ok, err = xpcall(function()
    while not stopping do
        local fds = {}
        if #pairs_list < max_pairs then fds[listener] = { events = { IN = true } } end
        if watch_stdin then fds[0] = { events = { IN = true } } end
        local owner = {}
        for _, pair in ipairs(pairs_list) do
            if not pair.closed then
                local c_events, u_events = {}, {}
                if not pair.client_eof and #pair.to_upstream < 32 then c_events.IN = true end
                if #pair.to_client > 0 then c_events.OUT = true end
                if not pair.upstream_eof and #pair.to_client < 32 then u_events.IN = true end
                if #pair.to_upstream > 0 then u_events.OUT = true end
                if next(c_events) then
                    fds[pair.client] = { events = c_events }
                    owner[pair.client] = pair
                end
                if next(u_events) then
                    fds[pair.upstream] = { events = u_events }
                    owner[pair.upstream] = pair
                end
            end
        end
        local ready, poll_err, poll_code = poll.poll(fds, 250)
        if not ready then
            if poll_code ~= errno.EINTR then error(poll_err) end
            ready = 0
        end
        if ready > 0 then
            if watch_stdin and fds[0] and fds[0].revents and (fds[0].revents.IN or fds[0].revents.HUP) then
                local chunk, _, read_code = unistd.read(0, 256)
                if chunk == "" or (chunk == nil and read_code ~= errno.EAGAIN and read_code ~= errno.EINTR) then
                    stopping = true
                end
            end
            if fds[listener] and fds[listener].revents and fds[listener].revents.IN then
                while #pairs_list < max_pairs do
                    local client, _, code = socket.accept(listener)
                    if not client then
                        if code == errno.EAGAIN or code == errno.EWOULDBLOCK or code == errno.EINTR then break end
                        break
                    end
                    stream.configure(client)
                    local upstream = connect_upstream()
                    if upstream then
                        pairs_list[#pairs_list + 1] = {
                            client = client,
                            upstream = upstream,
                            to_upstream = {},
                            to_client = {},
                            client_eof = false,
                            upstream_eof = false,
                            closed = false
                        }
                    else
                        unistd.close(client)
                    end
                end
            end
            for fd, entry in pairs(fds) do
                local pair = owner[fd]
                local rev = entry.revents
                if pair and not pair.closed and rev then
                    if rev.ERR or rev.NVAL then
                        close_pair(pair)
                    else
                        if fd == pair.client then
                            if rev.OUT and not flush_buffer(pair.client, pair.to_client) then
                                close_pair(pair)
                            elseif rev.OUT and pair.upstream_eof and #pair.to_client == 0 then
                                pcall(socket.shutdown, pair.client, socket.SHUT_WR)
                            end
                            if not pair.closed and (rev.IN or rev.HUP)
                                and not step_read(pair.client, pair.upstream, pair.to_upstream, pair, "client_eof") then
                                close_pair(pair)
                            end
                        elseif fd == pair.upstream then
                            if rev.OUT and not flush_buffer(pair.upstream, pair.to_upstream) then
                                close_pair(pair)
                            elseif rev.OUT and pair.client_eof and #pair.to_upstream == 0 then
                                pcall(socket.shutdown, pair.upstream, socket.SHUT_WR)
                            end
                            if not pair.closed and (rev.IN or rev.HUP)
                                and not step_read(pair.upstream, pair.client, pair.to_client, pair, "upstream_eof") then
                                close_pair(pair)
                            end
                        end
                        if not pair.closed and pair.client_eof and pair.upstream_eof
                            and #pair.to_client == 0 and #pair.to_upstream == 0 then
                            close_pair(pair)
                        end
                    end
                end
            end
        end
        for index = #pairs_list, 1, -1 do
            if pairs_list[index].closed then table.remove(pairs_list, index) end
        end
    end
end, debug.traceback)

for _, pair in ipairs(pairs_list) do close_pair(pair) end
pcall(unistd.close, listener)
os.remove(socket_path)
assert(ok, err)
