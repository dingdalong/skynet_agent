-- 供无 Docker 集成测试使用的本地项目执行器夹具，实现与 deploy/broker.lua 相同的 Unix socket 协议。
local agent_dir = assert(arg[1], "缺少 agent 目录")
local sock_path = assert(arg[2], "缺少 socket 路径")
local work_root = assert(arg[3], "缺少工作区根目录")
local lua_bin = assert(arg[4], "缺少 lua 路径")
local launcher = assert(arg[5], "缺少 process_launcher 路径")
local sandbox = assert(arg[6], "缺少 workspace-sandbox 路径")

package.path = agent_dir .. "/?.lua;" .. agent_dir .. "/src/service/?.lua;" .. agent_dir .. "/src/service/?/init.lua;"
    .. package.path
package.cpath = agent_dir .. "/../server_template/luaclib/?.so;" .. package.cpath

local errno = require("posix.errno")
local signal = require("posix.signal")
local socket = require("posix.sys.socket")
local stat = require("posix.sys.stat")
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait")
local json = require("cjson")
local stream = require("deploy.project.stream")
local wire = require("deploy.project.wire")

local task_script = agent_dir .. "/deploy/project/task.lua"
local stopping = false

local function run_task(client, header)
    local dir = work_root .. "/" .. header.directory
    local in_r, in_w = assert(unistd.pipe())
    local out_r, out_w = assert(unistd.pipe())
    local err_r, err_w = assert(unistd.pipe())
    local pid = assert(unistd.fork())
    if pid == 0 then
        unistd.close(in_w)
        unistd.close(out_r)
        unistd.close(err_r)
        unistd.dup2(in_r, 0)
        unistd.dup2(out_w, 1)
        unistd.dup2(err_w, 2)
        unistd.close(in_r)
        unistd.close(out_w)
        unistd.close(err_w)
        local setenv = require("posix.stdlib").setenv
        setenv("LUA_PATH", agent_dir .. "/?.lua;" .. agent_dir .. "/src/service/?.lua;"
            .. agent_dir .. "/src/service/?/init.lua;;", true)
        setenv("LUA_CPATH", agent_dir .. "/../server_template/luaclib/?.so;;", true)
        unistd.exec(lua_bin, { task_script, dir, launcher, sandbox })
        unistd._exit(127)
    end
    unistd.close(in_r)
    unistd.close(out_w)
    unistd.close(err_w)
    stream.configure(in_w)
    stream.configure(out_r)
    stream.configure(err_r)
    stream.write(in_w, wire.payload(json.encode(header.task)))

    local fds = { out_r, err_r, client }
    local stdin_open = true
    local function remove_fd(target)
        for i, fd in ipairs(fds) do
            if fd == target then
                table.remove(fds, i)
                return
            end
        end
    end
    while #fds > (stdin_open and 1 or 0) do
        local has_pipe = false
        for _, fd in ipairs(fds) do
            if fd == out_r or fd == err_r then
                has_pipe = true
                break
            end
        end
        if not has_pipe then break end
        for _, fd in ipairs(stream.poll(fds, 100)) do
            local data = stream.read(fd)
            if data == "" then
                remove_fd(fd)
                if fd == client then
                    if stdin_open then
                        stdin_open = false
                        stream.close(in_w)
                    end
                else
                    stream.close(fd)
                end
            elseif data then
                if fd == out_r then
                    stream.write(client, string.pack(">BxxxI4", 1, #data) .. data)
                elseif fd == err_r then
                    stream.write(client, string.pack(">BxxxI4", 2, #data) .. data)
                end
            end
        end
    end
    if stdin_open then stream.close(in_w) end
    local _, reason, status = wait.wait(pid)
    return reason == "exited" and status or (128 + (status or 1))
end

assert(signal.signal(signal.SIGTERM, function() stopping = true end))
assert(signal.signal(signal.SIGINT, function() stopping = true end))
os.remove(sock_path)
local listener = stream.configure(assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)))
assert(socket.bind(listener, { family = socket.AF_UNIX, path = sock_path }))
assert(socket.listen(listener, 64))
io.write("FAKE_BROKER_READY\n")
io.flush()

local pending = {}
while not stopping do
    local fds = { listener }
    for fd in pairs(pending) do fds[#fds + 1] = fd end
    for _, fd in ipairs(stream.poll(fds, 100)) do
        if fd == listener then
            local client = socket.accept(listener)
            if client then
                stream.configure(client)
                pending[client] = { parts = {}, remaining = 4, header = false }
            end
        else
            local state = pending[fd]
            local data = stream.read(fd, state.remaining)
            if data == "" then
                pending[fd] = nil
                stream.close(fd)
            elseif data then
                state.parts[#state.parts + 1] = data
                state.remaining = state.remaining - #data
                if state.remaining == 0 then
                    local value = table.concat(state.parts)
                    if not state.header then
                        local len = string.unpack(">I4", value)
                        state.parts, state.remaining, state.header = {}, len, true
                    else
                        local header = json.decode(value)
                        pending[fd] = nil
                        if header.release then
                            pcall(wire.frame, fd, 3, "\0")
                            stream.close(fd)
                        else
                            local pid = assert(unistd.fork())
                            if pid == 0 then
                                stream.close(listener)
                                for other in pairs(pending) do stream.close(other) end
                                local ok, code = pcall(run_task, fd, header)
                                if ok then
                                    pcall(wire.frame, fd, 3, string.char(code & 255))
                                else
                                    pcall(wire.frame, fd, 2, tostring(code) .. "\n")
                                    pcall(wire.frame, fd, 3, string.char(125))
                                end
                                stream.close(fd)
                                os.exit(0, false)
                            end
                            stream.close(fd)
                        end
                    end
                end
            end
        end
    end
    while true do
        local pid, _, code = wait.wait(-1, wait.WNOHANG)
        if not pid or pid == 0 or code == errno.ECHILD then break end
    end
end
stream.close(listener)
os.remove(sock_path)
