local errno = require("posix.errno")
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait")
local socket = require("posix.sys.socket")
local stat = require("posix.sys.stat")
local signal = require("posix.signal")
local stream = require("deploy.project.stream")
local json = require("cjson")
local engine = require("docker.engine")
local compose = require("docker.compose")
local command = require("docker.command")
local wire = require("deploy.project.wire")
local project = assert(os.getenv("APP_PROJECT"))
local manifest = "deploy/compose.yaml"
local owner_label, key_label = "io.skynet.project-executor", "io.skynet.workspace"
local service_label = "com.docker.compose.service"
local workspace_idle_seconds, browser_idle_seconds = 60, 300
local leases, handlers, pending = {}, {}, {}

local function owned(key, service)
    return engine.list({ [owner_label] = project, [key_label] = key, [service_label] = service })
end

-- 保持项目标识的既有字节表示：JSON 字符串对、逗号空格、非 ASCII 的 UTF-16 转义。
local function quoted_id(value)
    local quoted = json.encode(value)
    return (quoted:gsub(utf8.charpattern, function(char)
        local code = utf8.codepoint(char)
        if code < 127 then return char end
        if code <= 65535 then return ("\\u%04x"):format(code) end
        code = code - 65536
        return ("\\u%04x\\u%04x"):format(0xd800 + (code >> 10), 0xdc00 + (code & 1023))
    end))
end

local function project_key(header)
    local account, family, dir = header.directory:match("^([0-9a-f]+)/([^/]+)/([^/]+)$")
    assert(account and (family == "projects" or family == "projects-by-id") and #dir <= 255 and dir:match("%S")
        and dir ~= "." and dir ~= ".." and not dir:find("[%c\\]"), "无效的项目目录")
    local id = header.project_id
    assert(type(id) == "string" and #id > 0 and #id <= 512, "无效的项目标识")
    local data = "[" .. quoted_id(header.directory) .. ", " .. quoted_id(id) .. "]"
    return assert(assert(command.run({ "sha256sum" }, data)):match("^(%x+)"))
end

local function project_slug(display)
    assert(type(display) == "string" and #display <= 255 and display:match("%S") and not display:find("%c"),
        "无效的项目名称")
    local latin = assert(command.run({ "uconv", "-x", "NFKC; Han-Latin; Latin-ASCII; Lower" }, display))
    local slug = latin:gsub("[^a-z0-9]+", "-"):gsub("^-", ""):sub(1, 48):gsub("-$", "")
    if slug == "" then slug = "workspace" end
    return slug
end

local function remove_service(key, service)
    for _, item in ipairs(owned(key, service)) do
        engine.remove(item.Id, true, true, true)
    end
end

local function remove_project(key)
    remove_service(key, "browser")
    remove_service(key, "workspace")
    leases[key] = nil
end

local function start_workspace(group, image, key, header)
    local display = header.project_name
    local slug = project_slug(display)
    local env = {
        APP_IMAGE = image,
        WORKSPACE_KEY = key,
        WORKSPACE_PROJECT_NAME = display,
        WORKSPACE_SUBPATH = header.directory
    }
    for length = 4, #key, 4 do
        local name = slug .. "-" .. key:sub(1, length)
        if not engine.inspect(name, true) then
            local result = compose.run(group, manifest,
                { "run", "--detach", "--no-deps", "-T", "--interactive=false", "--name", name, "workspace" }, nil, env)
            local record = engine.inspect(name, true)
            if record and engine.matches(record.Config.Labels,
                    { [owner_label] = project, [key_label] = key, [service_label] = "workspace" }) then
                if result and record.State.Running then return record.Id end
                engine.remove(record.Id, true, true, true)
                error("项目容器启动失败")
            end
            assert(record, "项目容器创建失败")
        end
    end
    error("项目容器名称已被占用")
end

local function start_browser(group, key, workspace_cid, header)
    local display = header.project_name
    local slug = project_slug(display)
    local env = {
        APP_PROJECT = project,
        WORKSPACE_KEY = key,
        WORKSPACE_PROJECT_NAME = display,
        BROWSER_WORKSPACE_CONTAINER = workspace_cid,
        WEB_CLIENT_PORT = os.getenv("WEB_CLIENT_PORT") or "",
        AGENT_TOOL_TCP_PORTS = os.getenv("AGENT_TOOL_TCP_PORTS") or "53,80,443"
    }
    for length = 4, #key, 4 do
        local name = slug .. "-browser-" .. key:sub(1, length)
        if not engine.inspect(name, true) then
            local result = compose.run(group, manifest,
                { "--profile", "browser", "run", "--detach", "--no-deps", "-T", "--interactive=false",
                    "--name", name, "browser" }, nil, env)
            local record = engine.inspect(name, true)
            if record and engine.matches(record.Config.Labels,
                    { [owner_label] = project, [key_label] = key, [service_label] = "browser" }) then
                if result and record.State.Running then return record.Id end
                engine.remove(record.Id, true, true, true)
                error("浏览器容器启动失败")
            end
            assert(record, "浏览器容器创建失败")
        end
    end
    error("浏览器容器名称已被占用")
end

-- 主管进程串行分配容器；每条命令的双向数据流在独立子进程中处理。
local function acquire_agent()
    local app = engine.inspect(project .. "-app-agent")
    local labels = app.Config.Labels
    assert(app.State.Running and engine.matches(labels, {
        ["io.skynet.project"] = project, [service_label] = "agent" }), "Agent 未运行")
    return app, labels["com.docker.compose.project"]
end

local function acquire_workspace(app, group, header, key)
    local record = owned(key, "workspace")[1]
    if record and record.ImageID ~= app.Image then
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
        cid = start_workspace(group, app.Image, key, header)
    end
    local lease = leases[key] or { active = 0, last_used = stream.now() }
    lease.workspace = cid
    leases[key] = lease
    return cid
end

local function acquire_browser(group, workspace_cid, header, key)
    local ok, image_id = pcall(engine.image_id, project .. "-agent-browser:local")
    assert(ok and image_id, "浏览器执行镜像未构建")
    local record = owned(key, "browser")[1]
    if record then
        local detail = engine.inspect(record.Id, true)
        local expected_net = "container:" .. workspace_cid
        if not detail or detail.Image ~= image_id or detail.HostConfig.NetworkMode ~= expected_net
            or not detail.State.Running then
            local old = leases[key]
            if detail and detail.Image ~= image_id then
                assert(not old or old.active == 0, "上一版本的浏览器操作正在结束")
            end
            engine.remove(record.Id, true, true, true)
            record = nil
        end
    end
    local cid = record and record.Id or start_browser(group, key, workspace_cid, header)
    leases[key].browser = cid
    return cid
end

local function acquire(header, key)
    local app, group = acquire_agent()
    local workspace_cid = acquire_workspace(app, group, header, key)
    if header.task and header.task.kind == "browser" then
        return acquire_browser(group, workspace_cid, header, key)
    end
    return workspace_cid
end

local function execute(client, cid, task)
    local cmd = task.kind == "browser"
        and { "node", "/opt/skynet/browser/client.mjs" }
        or { "/opt/skynet/server/server_template/bin/lua", "/opt/skynet/server/agent/deploy/project/task.lua" }
    local eid = engine.request("POST", "/containers/" .. cid .. "/exec", {
        AttachStdin = true,
        AttachStdout = true,
        AttachStderr = true,
        Cmd = cmd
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
                    if not status.Running then return status.ExitCode end
                    stream.poll({}, 20)
                end
                error("项目进程退出状态未确认")
            elseif data == "" then
                socket.shutdown(remote, socket.SHUT_WR)
                fds[2] = nil
            elseif data then
                -- Docker 自带八字节帧头，原样转发 stdout/stderr。
                stream.write(fd == remote and client or remote, data)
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
    if task and task.kind == "browser" and task.action == "close" and task.existing_only then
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
        local ok, code = pcall(execute, fd, cid, header.task)
        if ok then pcall(wire.frame, fd, 3, string.char(code & 255)) else fail(fd, code) end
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
