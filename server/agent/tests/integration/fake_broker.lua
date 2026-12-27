-- 供无 Docker 集成测试使用的本地假 Sandbox Manager 夹具，实现与平台 Sandbox Manager 一致的 TCP + 自有帧协议。
local agent_dir = assert(arg[1], "缺少 agent 目录")
local port_file = assert(arg[2], "缺少端口输出文件")
local work_root = assert(arg[3], "缺少工作区根目录")
local lua_bin = assert(arg[4], "缺少 lua 路径")
local launcher = assert(arg[5], "缺少 process_launcher 路径")
local sandbox = assert(arg[6], "缺少 workspace-sandbox 路径")
local expected_token = assert(arg[7], "缺少测试鉴权令牌")
local allowed_ports = arg[8] or "53,80,443"

package.path = agent_dir .. "/?.lua;" .. agent_dir .. "/src/service/?.lua;" .. agent_dir .. "/src/service/?/init.lua;"
    .. package.path
package.cpath = agent_dir .. "/../platform_sdk/luaclib/?.so;"
    .. agent_dir .. "/../skynet_base/luaclib/?.so;" .. package.cpath

local errno = require("posix.errno")
local signal = require("posix.signal")
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait")
local json = require("cjson")
local stream = require("deploy.project.stream")

local task_script = agent_dir .. "/deploy/project/task.lua"
local stopping = false

local KIND_STDOUT = 1
local KIND_STDERR = 2
local KIND_EXIT = 3
local KIND_STDIN = 4
local KIND_META = 5
local KIND_ERROR = 6

local function write_frame(fd, kind, data)
    local body = data or ""
    stream.write(fd, string.pack(">BI4", kind, #body) .. body)
end

local function read_exact(fd, size)
    local parts = {}
    while size > 0 do
        local ready = stream.poll({ fd }, 30000)
        if #ready == 0 then return nil end
        local data = stream.read(fd, size)
        if data == "" then return nil end
        if data then
            parts[#parts + 1] = data
            size = size - #data
        end
    end
    return table.concat(parts)
end

local function run_task(client, handshake)
    local mounts = type(handshake.mountSubpaths) == "table" and handshake.mountSubpaths or {}
    local ws_sub = mounts.workspace or mounts["cli-state"]
    local dir = work_root .. "/" .. ws_sub
    pcall(write_frame, client, KIND_META, json.encode({
        lease_hash = tostring(handshake.lease_key or "fake"),
        pod_name = "sb-fake-pod",
        pod_uid = "fake-pod-uid",
    }))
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
        setenv("LUA_CPATH", agent_dir .. "/../platform_sdk/luaclib/?.so;"
            .. agent_dir .. "/../skynet_base/luaclib/?.so;;", true)
        setenv("SKYNET_SANDBOX_TCP_PORTS", allowed_ports, true)
        unistd.exec(lua_bin, { task_script, dir, launcher, sandbox })
        unistd._exit(127)
    end
    unistd.close(in_r)
    unistd.close(out_w)
    unistd.close(err_w)
    stream.configure(in_w)
    stream.configure(out_r)
    stream.configure(err_r)

    local fds = { out_r, err_r, client }
    local stdin_open = true
    local client_buf = ""
    local function remove_fd(target)
        for i, fd in ipairs(fds) do
            if fd == target then
                table.remove(fds, i)
                return
            end
        end
    end
    local function consume_client_frames()
        while #client_buf >= 5 do
            local kind, len = string.unpack(">BI4", client_buf, 1)
            if #client_buf < 5 + len then break end
            local body = client_buf:sub(6, 5 + len)
            client_buf = client_buf:sub(6 + len)
            if kind == KIND_STDIN and stdin_open then
                if #body == 0 then
                    stdin_open = false
                    stream.close(in_w)
                else
                    stream.write(in_w, body)
                end
            end
        end
    end

    while true do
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
                    write_frame(client, KIND_STDOUT, data)
                elseif fd == err_r then
                    write_frame(client, KIND_STDERR, data)
                elseif fd == client then
                    client_buf = client_buf .. data
                    consume_client_frames()
                end
            end
        end
    end
    if stdin_open then stream.close(in_w) end
    local _, reason, status = wait.wait(pid)
    return reason == "exited" and status or (128 + (status or 1))
end

local function handle_client(client)
    local head = read_exact(client, 4)
    if not head then return end
    local len = string.unpack(">I4", head)
    if len <= 0 or len > 65536 then
        pcall(write_frame, client, KIND_ERROR, "握手长度无效")
        return
    end
    local raw = read_exact(client, len)
    if not raw then return end
    local ok_json, hs = pcall(json.decode, raw)
    if not ok_json or type(hs) ~= "table" then
        pcall(write_frame, client, KIND_ERROR, "握手 JSON 无效")
        return
    end
    if hs.token ~= expected_token then
        pcall(write_frame, client, KIND_ERROR, "沙盒鉴权令牌无效")
        return
    end
    if hs.op == "release" then
        pcall(write_frame, client, KIND_EXIT, "\0")
        return
    end
    if hs.op == "release_confirm" then
        pcall(write_frame, client, KIND_META, json.encode({
            state = "confirmed_destroyed",
            lease_hash = tostring(hs.lease_key or "fake"),
            pod_name = hs.pod_name,
            pod_uid = hs.pod_uid,
        }))
        pcall(write_frame, client, KIND_EXIT, "\0")
        return
    end
    local mounts = hs.mountSubpaths
    if type(mounts) ~= "table" or next(mounts) == nil then
        pcall(write_frame, client, KIND_ERROR, "沙盒挂载子路径非法")
        return
    end
    for _, sp in pairs(mounts) do
        if type(sp) ~= "string" or not sp:match("^[a-z0-9/_-]+$") or sp:find("..", 1, true) then
            pcall(write_frame, client, KIND_ERROR, "沙盒挂载子路径非法")
            return
        end
    end
    local ok, code = pcall(run_task, client, hs)
    if ok then
        pcall(write_frame, client, KIND_EXIT, string.char((math.tointeger(code) or 125) & 255))
    else
        pcall(write_frame, client, KIND_ERROR, tostring(code))
    end
end

assert(signal.signal(signal.SIGTERM, function() stopping = true end))
assert(signal.signal(signal.SIGINT, function() stopping = true end))

local listener = stream.configure(assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0)))
assert(socket.setsockopt(listener, socket.SOL_SOCKET, socket.SO_REUSEADDR, 1))
assert(socket.bind(listener, { family = socket.AF_INET, addr = "127.0.0.1", port = 0 }))
assert(socket.listen(listener, 64))
local bound = assert(socket.getsockname(listener))
local out <close> = assert(io.open(port_file .. ".tmp", "wb"))
assert(out:write(tostring(bound.port)))
assert(out:flush())
assert(os.rename(port_file .. ".tmp", port_file))

while not stopping do
    for _, fd in ipairs(stream.poll({ listener }, 100)) do
        if fd == listener then
            local client = socket.accept(listener)
            if client then
                stream.configure(client)
                local pid = assert(unistd.fork())
                if pid == 0 then
                    stream.close(listener)
                    handle_client(client)
                    stream.close(client)
                    os.exit(0, false)
                end
                stream.close(client)
            end
        end
    end
    while true do
        local pid, _, code = wait.wait(-1, wait.WNOHANG)
        if not pid or pid == 0 or code == errno.ECHILD then break end
    end
end
stream.close(listener)
os.remove(port_file)
