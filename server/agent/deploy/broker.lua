local errno = require("posix.errno")
local lfs = require("lfs")
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait")
local socket = require("posix.sys.socket")
local stat = require("posix.sys.stat")
local signal = require("posix.signal")
local stream = require("deploy.project.stream")
local json = require("cjson")
local engine = require("docker.engine")
local wire = require("deploy.project.wire")

local project = assert(os.getenv("APP_PROJECT"))
local owner_label, key_label = "io.skynet.project-executor", "io.skynet.workspace"
local service_label = "com.docker.compose.service"
local browser_control_root = "/run/skynet-browser-control"
local workspace_idle_seconds, browser_idle_seconds = 60, 300
local leases, handlers, pending = {}, {}, {}

local function owned(key, service)
    local labels = { [owner_label] = project }
    if key then labels[key_label] = key end
    if service then labels[service_label] = service end
    return engine.list(labels)
end

-- 128 位确定性 FNV-1a 哈希（双独立偏移与盐值），无需外部 sha256sum 或 uconv。
local function hash_hex(data)
    local h1, h2 = 0xcbf29ce484222325, 0x84222325cbf29ce4
    local prime = 0x100000001b3
    for i = 1, #data do
        local byte = data:byte(i)
        h1 = (h1 ~ byte) * prime
        h2 = (h2 ~ ((byte + i) & 0xff)) * prime
    end
    return string.format("%016x%016x", h1, h2)
end

local function project_key(header)
    assert(type(header) == "table" and type(header.directory) == "string", "无效的项目目录")
    local account, dir = header.directory:match("^([0-9a-f]+)/projects%-by%-id/([0-9a-f]+)$")
    assert(account and #account <= 128 and dir and #dir == 32, "无效的项目目录")
    local id = header.project_id
    assert(type(id) == "string" and #id > 0 and #id <= 512, "无效的项目标识")
    return hash_hex(header.directory .. "\0" .. id)
end

local function check_display_name(display)
    assert(type(display) == "string" and #display <= 255 and display:match("%S") and not display:find("%c"),
        "无效的项目名称")
    return display
end

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                remove_tree(path .. "/" .. entry)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(unistd.unlink, path)
    end
end

local function control_dir(key)
    return browser_control_root .. "/" .. key
end

local function prepare_control_dir(key)
    local path = control_dir(key)
    remove_tree(path)
    assert(stat.mkdir(path, tonumber("700", 8)))
    assert(unistd.chown(path, 65532, 65532))
    return path
end

local function remove_control_dir(key)
    remove_tree(control_dir(key))
end

local function clean_all_control_dirs()
    if lfs.symlinkattributes(browser_control_root, "mode") ~= "directory" then return end
    for entry in lfs.dir(browser_control_root) do
        if entry ~= "." and entry ~= ".." then
            remove_tree(browser_control_root .. "/" .. entry)
        end
    end
end

local function remove_service(key, service)
    for _, item in ipairs(owned(key, service)) do
        engine.remove(item.Id, true, true, true)
    end
    if service == "browser" then
        remove_control_dir(key)
    end
end

local function remove_project(key)
    remove_service(key, "browser")
    remove_service(key, "workspace")
    leases[key] = nil
end

local function create_and_start(prefix, key, spec)
    for length = 8, #key, 4 do
        local name = prefix .. key:sub(1, length)
        local created, conflict = engine.create(name, spec)
        if created and created.Id then
            local ok, err = pcall(engine.start, created.Id)
            if ok then return created.Id end
            pcall(engine.remove, created.Id, true, true, true)
            error(err)
        end
        assert(conflict == 409, "容器创建失败")
    end
    error("容器名称已被占用: " .. prefix)
end

local function start_workspace(ctx, image_id, key, header)
    local display = check_display_name(header.project_name)
    local spec = {
        Image = image_id,
        User = "65532:65532",
        WorkingDir = "/workspace",
        Entrypoint = { "/usr/bin/sleep" },
        Cmd = { "infinity" },
        Labels = {
            ["com.docker.compose.project"] = ctx.group,
            [service_label] = "workspace",
            [owner_label] = project,
            [key_label] = key,
            ["io.skynet.project-name"] = display,
        },
        HostConfig = {
            Init = true,
            ReadonlyRootfs = true,
            CapDrop = { "ALL" },
            SecurityOpt = { "no-new-privileges:true" },
            Memory = 2 * 1024 * 1024 * 1024,
            PidsLimit = 512,
            NetworkMode = ctx.network,
            Tmpfs = { ["/tmp"] = "rw,nosuid,nodev,mode=1777,size=512m" },
            Mounts = {
                {
                    Type = "volume",
                    Source = ctx.work_volume,
                    Target = "/workspace",
                    VolumeOptions = {
                        NoCopy = true,
                        Subpath = header.directory,
                    },
                },
            },
        },
    }
    return create_and_start(project .. "-ws-", key, spec)
end

local function start_browser(ctx, image_id, key, workspace_cid, header)
    local display = check_display_name(header.project_name)
    prepare_control_dir(key)
    local spec = {
        Image = image_id,
        User = "65532:65532",
        Env = {
            "AGENT_TOOL_TCP_PORTS=" .. (os.getenv("AGENT_TOOL_TCP_PORTS") or "53,80,443"),
            "AGENT_BLOCKED_TCP_PORTS=" .. (os.getenv("AGENT_BLOCKED_TCP_PORTS") or "18000,18081,18082,18083"),
            "SKYNET_BROWSER_SOCKET=/run/skynet-browser/daemon.sock",
        },
        Labels = {
            ["com.docker.compose.project"] = ctx.group,
            [service_label] = "browser",
            [owner_label] = project,
            [key_label] = key,
            ["io.skynet.project-name"] = display,
            ["io.skynet.role"] = "browser",
        },
        HostConfig = {
            Init = true,
            ReadonlyRootfs = true,
            CapDrop = { "ALL" },
            SecurityOpt = { "no-new-privileges:true" },
            Memory = 1024 * 1024 * 1024,
            PidsLimit = 256,
            ShmSize = 256 * 1024 * 1024,
            NetworkMode = "container:" .. workspace_cid,
            Tmpfs = { ["/tmp"] = "rw,nosuid,nodev,mode=1777,size=256m" },
            Mounts = {
                {
                    Type = "volume",
                    Source = ctx.browser_volume,
                    Target = "/run/skynet-browser",
                    VolumeOptions = {
                        NoCopy = true,
                        Subpath = key,
                    },
                },
            },
        },
    }
    local ok, cid = pcall(create_and_start, project .. "-browser-", key, spec)
    if not ok then
        remove_control_dir(key)
        error(cid)
    end
    return cid
end

-- 主管进程串行分配容器；每条命令的数据流在独立子进程中处理。
local function acquire_context()
    local app = engine.inspect(project .. "-app-agent")
    local labels = app.Config.Labels
    assert(app.State.Running and engine.matches(labels, {
        ["io.skynet.project"] = project, [service_label] = "agent" }), "Agent 未运行")
    local group = assert(labels["com.docker.compose.project"], "Agent 缺少 Compose 项目标签")
    local work_volume
    for _, mount in ipairs(app.Mounts or {}) do
        if mount.Destination == "/work" and mount.Type == "volume" then
            work_volume = mount.Name
            break
        end
    end
    assert(work_volume, "Agent 未挂载工作区卷")
    local executors = engine.list({
        ["com.docker.compose.project"] = group,
        [service_label] = "project-executor",
    })
    local executor = assert(executors[1] and engine.inspect(executors[1].Id), "项目执行器容器未找到")
    local browser_volume
    for _, mount in ipairs(executor.Mounts or {}) do
        if mount.Destination == browser_control_root and mount.Type == "volume" then
            browser_volume = mount.Name
            break
        end
    end
    assert(browser_volume, "项目执行器未挂载浏览器控制卷")
    local network_name
    for name in pairs((executor.NetworkSettings and executor.NetworkSettings.Networks) or {}) do
        network_name = name
        break
    end
    assert(network_name, "项目执行器未加入隔离执行网络")
    return {
        group = group,
        work_volume = work_volume,
        browser_volume = browser_volume,
        network = network_name,
    }
end

local function acquire_workspace(ctx, header, key)
    local ok, image_id = pcall(engine.image_id, project .. "-agent-workspace:local")
    assert(ok and image_id, "工作区执行镜像未构建")
    local record = owned(key, "workspace")[1]
    if record and record.ImageID ~= image_id then
        local old = leases[key]
        assert(not old or old.active == 0, "上一版本的项目操作正在结束")
        remove_project(key)
        record = nil
    end
    local cid
    if record then
        cid = record.Id
        if record.State ~= "running" then
            -- 工作容器停止后网络命名空间会重建，旧浏览器容器必须一并重建。
            remove_service(key, "browser")
            if leases[key] then leases[key].browser = nil end
            engine.start(cid)
        end
    else
        remove_service(key, "browser")
        if leases[key] then leases[key].browser = nil end
        cid = start_workspace(ctx, image_id, key, header)
    end
    local lease = leases[key] or { active = 0, last_used = stream.now() }
    lease.workspace = cid
    leases[key] = lease
    return cid
end

local function acquire_browser(ctx, workspace_cid, header, key)
    local ok, image_id = pcall(engine.image_id, project .. "-agent-browser:local")
    assert(ok and image_id, "浏览器执行镜像未构建")
    local record = owned(key, "browser")[1]
    if record then
        local detail = engine.inspect(record.Id, true)
        local expected_net = "container:" .. workspace_cid
        if not detail or detail.Image ~= image_id or detail.HostConfig.NetworkMode ~= expected_net
            or not detail.State.Running or lfs.symlinkattributes(control_dir(key), "mode") ~= "directory" then
            local old = leases[key]
            if detail and detail.Image ~= image_id then
                assert(not old or old.active == 0, "上一版本的浏览器操作正在结束")
            end
            remove_service(key, "browser")
            record = nil
        end
    end
    local cid = record and record.Id or start_browser(ctx, image_id, key, workspace_cid, header)
    leases[key].browser = cid
    return cid
end

local function acquire(header, key)
    local ctx = acquire_context()
    local workspace_cid = acquire_workspace(ctx, header, key)
    if header.task and header.task.kind == "browser" then
        return acquire_browser(ctx, workspace_cid, header, key)
    end
    return workspace_cid
end

local function execute_workspace(client, cid, task)
    local eid = engine.request("POST", "/containers/" .. cid .. "/exec", {
        AttachStdin = true,
        AttachStdout = true,
        AttachStderr = true,
        Cmd = { "/usr/local/libexec/skynet/lua", "/usr/local/libexec/skynet/lua_lib/deploy/project/task.lua" },
    }).Id
    local remote = stream.connect(engine.socket)
    local body = '{"Detach":false,"Tty":false}'
    stream.write(remote, ("POST %s/exec/%s/start HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\n" ..
        "Upgrade: tcp\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(engine.api, eid, #body,
        body))
    local response = ""
    while not response:find("\r\n\r\n", 1, true) do
        assert(#response < 8192 and #stream.poll({ remote }, 30000) > 0, "Docker exec 握手失败")
        local data = stream.read(remote)
        assert(data ~= "", "Docker exec 连接中断")
        response = response .. (data or "")
    end
    assert(response:match("^HTTP/1%.[01] 101 "), "Docker exec 未升级连接")
    local tail = response:match("\r\n\r\n(.*)$")
    if #tail > 0 then stream.write(client, tail) end
    stream.write(remote, wire.payload(json.encode(task)))
    local fds = { remote, client }
    while true do
        for _, fd in ipairs(stream.poll(fds, -1)) do
            local data = stream.read(fd)
            if fd == remote and data == "" then
                stream.close(remote)
                for _ = 1, 50 do
                    local status = engine.request("GET", "/exec/" .. eid .. "/json")
                    if not status.Running then return math.tointeger(status.ExitCode) or 125 end
                    stream.poll({}, 20)
                end
                error("项目进程退出状态未确认")
            elseif data == "" then
                socket.shutdown(remote, socket.SHUT_WR)
                fds[2] = nil
            elseif data then
                -- Docker 自带八字节帧头，原样转发 stdout/stderr；客户端已断开时丢弃剩余输出。
                if fd == remote then
                    if fds[2] then stream.write(client, data) end
                else
                    stream.write(remote, data)
                end
            end
        end
    end
end

local function connect_browser_socket(client, key)
    local sock_path = control_dir(key) .. "/daemon.sock"
    local deadline = stream.now() + 15
    while true do
        local ok, fd = pcall(stream.connect, sock_path)
        if ok then return fd end
        assert(stream.now() < deadline, "连接浏览器守护进程超时: " .. tostring(fd))
        for _, ready_fd in ipairs(stream.poll({ client }, 50)) do
            if ready_fd == client and stream.read(client) == "" then
                return nil
            end
        end
    end
end

local function execute_browser(client, key, task)
    local remote = connect_browser_socket(client, key)
    if not remote then return 125 end
    local remote_guard <close> = setmetatable({ fd = remote }, {
        __close = function(holder)
            if holder.fd then
                pcall(stream.close, holder.fd)
                holder.fd = nil
            end
        end,
    })
    stream.write(remote, wire.payload(json.encode(task)))
    local fds = { remote, client }
    local chunks, total, expected = {}, 0, nil
    while true do
        for _, fd in ipairs(stream.poll(fds, -1)) do
            local data = stream.read(fd)
            if fd == client and data == "" then
                -- 客户端断开即关闭 daemon.sock，通知浏览器守护进程中断并重置会话。
                return 125
            elseif fd == remote and data == "" then
                error("浏览器守护进程连接提前断开")
            elseif fd == remote and data then
                chunks[#chunks + 1] = data
                total = total + #data
                if not expected and total >= 4 then
                    local combined = table.concat(chunks)
                    expected = string.unpack(">I4", combined, 1)
                    assert(expected > 0 and expected <= wire.limit, "浏览器响应长度无效")
                    chunks = { combined:sub(5) }
                    total = #chunks[1]
                end
                if expected and total >= expected then
                    local body = table.concat(chunks):sub(1, expected)
                    local pos = 1
                    while pos <= #body do
                        local chunk = body:sub(pos, pos + 65535)
                        wire.frame(client, 1, chunk)
                        pos = pos + #chunk
                    end
                    return 0
                end
            end
        end
    end
end

local function fail(fd, message)
    io.stderr:write("项目执行失败: ", tostring(message), "\n")
    pcall(wire.frame, fd, 2, "项目执行环境不可用\n")
    pcall(wire.frame, fd, 3, string.char(125))
end

local function dispatch(listener, fd, header)
    local key = project_key(header)
    if header.release then
        remove_project(key)
        wire.frame(fd, 3, "\0")
        return
    end
    local cid
    local task = header.task
    local is_browser = task and task.kind == "browser"
    if is_browser and task.action == "close" and task.existing_only then
        local record = owned(key, "browser")[1]
        if not record or record.State ~= "running" then
            wire.frame(fd, 1, '{"ok":true,"action":"close","closed":false}')
            wire.frame(fd, 3, "\0")
            return
        end
        cid = record.Id
    else
        cid = acquire(header, key)
    end
    local pid = assert(unistd.fork())
    if pid == 0 then
        assert(signal.signal(signal.SIGTERM, signal.SIG_DFL))
        stream.close(listener)
        for other in pairs(pending) do if other ~= fd then stream.close(other) end end
        local ok, code
        if is_browser then
            ok, code = pcall(execute_browser, fd, key, task)
        else
            ok, code = pcall(execute_workspace, fd, cid, task)
        end
        if ok then
            local exit_code = math.tointeger(code) or 125
            pcall(wire.frame, fd, 3, string.char(exit_code & 255))
        else
            fail(fd, code)
        end
        os.exit(0, false)
    end
    local lease = leases[key]
    if lease then
        handlers[pid] = lease
        lease.active = lease.active + 1
    end
end

local function reap()
    while true do
        local pid, err, code = wait.wait(-1, wait.WNOHANG)
        if pid == 0 or code == errno.ECHILD or code == errno.EINTR then break end
        assert(pid, err)
        local lease = handlers[pid]
        handlers[pid] = nil
        if lease then
            lease.active = math.max(0, lease.active - 1)
            lease.last_used = stream.now()
        end
    end
    local now = stream.now()
    for key, lease in pairs(leases) do
        local idle_limit = lease.browser and browser_idle_seconds or workspace_idle_seconds
        if lease.active == 0 and now - lease.last_used >= idle_limit then
            remove_project(key)
        end
    end
end

local function receive(listener, fd, state)
    local data = stream.read(fd, state.remaining)
    if not data then return false end
    if data == "" then return true end
    state.parts[#state.parts + 1] = data
    state.remaining = state.remaining - #data
    if state.remaining > 0 then return false end
    local value = table.concat(state.parts)
    if not state.header then
        local length = string.unpack(">I4", value)
        assert(length > 0 and length <= wire.limit, "无效的项目执行请求")
        state.parts, state.remaining, state.header = {}, length, true
        return false
    end
    dispatch(listener, fd, json.decode(value))
    return true
end

local function remove_all()
    for _, item in ipairs(owned(nil, "browser")) do engine.remove(item.Id, true, true, true) end
    for _, item in ipairs(owned(nil, "workspace")) do engine.remove(item.Id, true, true, true) end
    for _, item in ipairs(owned()) do engine.remove(item.Id, true, true, true) end
    clean_all_control_dirs()
end

json.encode_escape_forward_slash(false)
local stopping = false
assert(signal.signal(signal.SIGTERM, function() stopping = true end))
remove_all()
local previous = stat.lstat(wire.socket)
if previous and stat.S_ISSOCK(previous.st_mode) ~= 0 then assert(unistd.unlink(wire.socket)) end
local listener = stream.configure(assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)))
-- 绑定时就限制为 0600，再交给 Agent 容器的运行用户。
local old_mask = stat.umask(0x7f)
local bound, failure = socket.bind(listener, { family = socket.AF_UNIX, path = wire.socket })
stat.umask(old_mask)
assert(bound, failure)
assert(unistd.chown(wire.socket, 65532, 65532))
assert(socket.listen(listener, 64))
local ok, err = xpcall(function()
    while not stopping do
        local fds = { listener }
        for fd, state in pairs(pending) do
            if stream.now() >= state.deadline then
                stream.close(fd)
                pending[fd] = nil
            else
                fds[#fds + 1] = fd
            end
        end
        for _, fd in ipairs(stream.poll(fds, 250)) do
            if fd == listener then
                local client, message, code = socket.accept(listener)
                if client then
                    stream.configure(client)
                    pending[client] = { parts = {}, remaining = 4, deadline = stream.now() + 30 }
                elseif code ~= errno.EAGAIN and code ~= errno.EINTR then
                    error(message)
                end
            else
                local success, done = pcall(receive, listener, fd, pending[fd])
                if not success then fail(fd, done) end
                if not success or done then
                    pending[fd] = nil
                    stream.close(fd)
                end
            end
        end
        reap()
    end
end, debug.traceback)
stream.close(listener)
os.remove(wire.socket)
remove_all()
assert(ok, err)
