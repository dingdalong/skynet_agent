package.path = package.path .. ";/usr/local/libexec/skynet/lua_lib/?.lua;/usr/local/libexec/skynet/lua_lib/?/init.lua"
package.cpath = package.cpath .. ";/usr/local/libexec/skynet/luaclib/?.so"
-- 在项目工作区容器内直接执行任务；shell 命令经 launcher + workspace-sandbox 监督，工具操作在进程内直接完成。
local stream = require("deploy.project.stream")
local process = require("agent_process")
local fs = require("agent_filesystem")
local lfs = require("lfs")
local json = require("cjson")
local wire = require("deploy.project.wire")
local readonly = require("deploy.project.readonly")
local video_slice = require("deploy.project.video_slice")
local workspace = require("agent.workspace")

local root = arg[1] or "/workspace"
local launcher = arg[2] or "/usr/local/libexec/skynet/process_launcher"
local sandbox = arg[3] or "/usr/local/libexec/workspace-sandbox"
local WEB_FETCH_SCRIPT = "/usr/local/libexec/skynet/lua_lib/deploy/project/web_fetch.mjs"
local READONLY_EXTRA_ROOTS = {
    "/opt/skynet",
    "/usr/local/share/skynet-testkit",
}

local function run_web_fetch(task)
    local ports = os.getenv("SKYNET_SANDBOX_TCP_PORTS")
    if ports == nil then
        ports = "53,80,443"
    end
    local timeout_ms = math.min(math.max(1000, tonumber(task.timeout_ms) or 15000), 15000)
    local payload = json.encode({
        url = task.url,
        max_bytes = task.max_bytes,
        timeout_ms = timeout_ms,
    })
    local argv = {
        sandbox,
        "--tcp=" .. ports,
        "--",
        "node",
        WEB_FETCH_SCRIPT,
        payload,
    }
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=/tmp",
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
        "SKYNET_SANDBOX_TCP_PORTS=" .. ports,
    }
    local child = process.spawn(launcher, root, argv, env)
    local out_fd, err_fd = child:fds()
    local fds = { 0, out_fd, err_fd }
    local deadline = stream.now() + (timeout_ms + 5000) / 1000
    local out_chunks, out_bytes = {}, 0
    local err_chunks, err_bytes = {}, 0
    local max_out = 131072
    local max_err = 4096
    local cancelled = false
    local exited_code, drain_deadline

    local function remove_fd(target)
        for i, fd in ipairs(fds) do
            if fd == target then
                table.remove(fds, i)
                return
            end
        end
    end

    while stream.now() < deadline do
        local wait_ms = #fds == 0 and 5 or 50
        for _, fd in ipairs(stream.poll(fds, wait_ms)) do
            local data = stream.read(fd)
            if data == "" then
                if fd == 0 then
                    cancelled = true
                    break
                end
                remove_fd(fd)
                stream.close(fd)
            elseif data then
                if fd == out_fd then
                    if out_bytes + #data <= max_out then
                        out_chunks[#out_chunks + 1] = data
                        out_bytes = out_bytes + #data
                    end
                elseif fd == err_fd and err_bytes < max_err then
                    local take = data:sub(1, max_err - err_bytes)
                    err_chunks[#err_chunks + 1] = take
                    err_bytes = err_bytes + #take
                end
            end
        end
        if cancelled then break end
        if not exited_code then
            exited_code = child:poll()
            if exited_code ~= nil then
                drain_deadline = stream.now() + 0.2
            end
        end
        if exited_code ~= nil and (#fds <= 1 or stream.now() >= drain_deadline) then
            break
        end
    end

    for _, fd in ipairs(fds) do
        if fd ~= 0 then stream.close(fd) end
    end
    child:close()
    if cancelled then
        return { _cancelled = true }
    end
    if exited_code == nil then
        return { ok = false, error = "网页抓取超时" }
    end
    local raw_out = table.concat(out_chunks)
    local ok_decode, decoded = pcall(json.decode, raw_out)
    if ok_decode and type(decoded) == "table" then
        return decoded
    end
    local err_msg = table.concat(err_chunks):match("^%s*(.-)%s*$")
    if err_msg == "" then err_msg = "网页抓取执行失败" end
    return { ok = false, error = err_msg }
end

local function run_tool(task)
    local kind = task.kind
    if kind == "project" then
        return require("agent.prompts.project").load(root, task.max_bytes)
    end
    if kind == "cwd" then
        local cwd = workspace.resolve(task.cwd, root)
        assert(workspace.inside(cwd, root), "工作目录超出当前项目")
        assert(lfs.attributes(cwd, "mode") == "directory", "命令工作目录不存在")
        return { cwd = cwd }
    end
    if kind == "write_binary" then
        return workspace.write_binary(root, task.path, task.data_base64)
    end
    if kind == "web_fetch" then
        return run_web_fetch(task)
    end
    if kind == "video_slice" then
        return video_slice.run(root, task, {
            launcher = launcher,
            sandbox = sandbox,
            watch_stdin = true,
        })
    end
    if kind == "read_file" then
        return readonly.read_file(root, task, { extra_roots = READONLY_EXTRA_ROOTS })
    end
    if kind == "find_files" then
        return readonly.find_files(root, task, {
            launcher = launcher,
            sandbox = sandbox,
            watch_stdin = true,
            extra_roots = READONLY_EXTRA_ROOTS,
        })
    end
    if kind == "grep_search" then
        return readonly.grep_search(root, task, {
            launcher = launcher,
            sandbox = sandbox,
            watch_stdin = true,
            extra_roots = READONLY_EXTRA_ROOTS,
        })
    end
    assert(kind == "prepare_patch" or kind == "patch", "未知项目工具")
    local patch = kind == "prepare_patch" and fs.prepare_patch or fs.apply_patch
    return json.decode(patch(task.patch, root))
end

local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local unistd = require("posix.unistd")

local FOREGROUND_MAX_TIMEOUT_MS = 300000
local BACKGROUND_MAX_TIMEOUT_MS = 1800000
local MAX_TASK_LOG_BYTES = 2 * 1024 * 1024
local LOG_TRUNCATION_NOTICE = "\n[日志已达 2 MiB 上限，后续输出已截断]\n"

---@param fd integer
---@param data string
---@return boolean
local function write_all_fd(fd, data)
    local offset = 0
    while offset < #data do
        local n, _, code = unistd.write(fd, data, #data - offset, offset)
        if not n then
            if code ~= errno.EINTR then
                return false
            end
        elseif n <= 0 then
            return false
        else
            offset = offset + n
        end
    end
    return true
end

---在容器内为后台命令安全打开日志文件（逐级 O_NOFOLLOW 建目录 + O_CREAT|O_EXCL|O_CLOEXEC 拒跟随符号链接）。
---@param rel_path string
---@return integer? fd
local function open_task_log(rel_path)
    if type(rel_path) ~= "string" or rel_path == "" then
        return nil
    end
    local sid, filename = rel_path:match("^%.skynet%-tasks/([a-zA-Z0-9][a-zA-Z0-9_%-]*)/([a-z0-9][a-z0-9_%-]*%.log)$")
    assert(sid and filename and #sid <= 128 and #filename <= 68, "后台日志路径无效")

    local ok_root, root_err, root_code = fs.mkdir_in_root(root, "", ".skynet-tasks", { exist_ok = true })
    assert(ok_root, "创建任务目录失败: " .. tostring(root_err or root_code))

    -- 确保 .skynet-tasks/.gitignore（*）存在，且绝不跟随符号链接。
    local gitignore_path = root .. "/.skynet-tasks/.gitignore"
    if not lfs.symlinkattributes(gitignore_path) then
        local gfd = fcntl.open(gitignore_path,
            fcntl.O_WRONLY | fcntl.O_CREAT | fcntl.O_EXCL | fcntl.O_CLOEXEC,
            tonumber("644", 8))
        if gfd then
            write_all_fd(gfd, "*\n")
            unistd.close(gfd)
        end
    end

    local ok_sid, sid_err, sid_code = fs.mkdir_in_root(root, ".skynet-tasks", sid, { exist_ok = true })
    assert(ok_sid, "创建会话任务目录失败: " .. tostring(sid_err or sid_code))

    local abs_log = root .. "/" .. rel_path
    local fd, err = fcntl.open(abs_log,
        fcntl.O_WRONLY | fcntl.O_CREAT | fcntl.O_EXCL | fcntl.O_CLOEXEC,
        tonumber("644", 8))
    assert(fd, "创建后台日志文件失败: " .. tostring(err))
    return fd
end

local function run_shell(task)
    local cwd = task.cwd or "."
    local dir = assert(fs.realpath(cwd:sub(1, 1) == "/" and cwd or root .. "/" .. cwd))
    assert(dir == root or dir:sub(1, #root + 1) == root .. "/", "工作目录超出当前项目")
    local ports = os.getenv("SKYNET_SANDBOX_TCP_PORTS")
    if ports == nil then
        ports = "53,80,443"
    end
    local log_fd = task.log_path and open_task_log(task.log_path) or nil
    local log_limit = math.min(math.max(1024, tonumber(task.max_log_bytes) or MAX_TASK_LOG_BYTES), MAX_TASK_LOG_BYTES)
    local log_written = 0
    local log_truncated = false
    local function close_log()
        if log_fd then
            pcall(unistd.close, log_fd)
            log_fd = nil
        end
    end
    local function append_log(chunk)
        if not log_fd or log_truncated or #chunk == 0 then return end
        local budget = math.max(0, log_limit - #LOG_TRUNCATION_NOTICE)
        if log_written + #chunk <= budget then
            if write_all_fd(log_fd, chunk) then
                log_written = log_written + #chunk
            else
                close_log()
            end
            return
        end
        local remaining = budget - log_written
        if remaining > 0 then
            write_all_fd(log_fd, chunk:sub(1, remaining))
            log_written = budget
        end
        write_all_fd(log_fd, LOG_TRUNCATION_NOTICE)
        log_truncated = true
        close_log()
    end

    local argv = {
        sandbox,
        "--tcp=" .. ports,
        "--",
        table.unpack(task.argv),
    }
    local home = "/tmp/agent-home"
    if lfs.attributes(home, "mode") ~= "directory" then lfs.mkdir(home) end
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=" .. home,
        "TMPDIR=/tmp",
        "TERM=xterm-256color",
        "LANG=C.UTF-8",
    }
    local ok_spawn, child = pcall(process.spawn, launcher, dir, argv, env)
    if not ok_spawn then
        close_log()
        error(child, 0)
    end
    local out, err = child:fds()
    local fds = { 0, out, err }
    local max_timeout = task.background == true and BACKGROUND_MAX_TIMEOUT_MS or FOREGROUND_MAX_TIMEOUT_MS
    local deadline = stream.now() + math.min(task.timeout or FOREGROUND_MAX_TIMEOUT_MS, max_timeout) / 1000
    local exited_code, drain_deadline
    while stream.now() < deadline do
        for _, fd in ipairs(stream.poll(fds, 50)) do
            local data = stream.read(fd)
            if data == "" then
                if fd == 0 then
                    close_log()
                    child:close()
                    return 125
                end
                for i, current in ipairs(fds) do
                    if current == fd then
                        table.remove(fds, i)
                        break
                    end
                end
                stream.close(fd)
            elseif data then
                if fd ~= 0 then
                    stream.write(fd == out and 1 or 2, data)
                    append_log(data)
                end
            end
        end
        if not exited_code then
            exited_code = child:poll()
            if exited_code ~= nil then
                drain_deadline = stream.now() + 0.2
            end
        end
        if exited_code ~= nil and (#fds == 1 or stream.now() >= drain_deadline) then
            for i = #fds, 2, -1 do
                stream.close(fds[i])
            end
            close_log()
            child:close()
            return exited_code
        end
    end
    for i = #fds, 2, -1 do
        stream.close(fds[i])
    end
    close_log()
    child:close()
    return 125
end

local size = string.unpack(">I4", wire.exact(0, 4))
assert(size <= wire.limit, "项目请求过长")
local task = json.decode(wire.exact(0, size))
if task.kind == "shell" then
    os.exit(run_shell(task))
elseif task.kind == "external_kernel" or task.kind == "cli_auth" then
    local kernel_exec = require("deploy.project.kernel_exec")
    os.exit(kernel_exec.run(task, { launcher = launcher, sandbox = sandbox }))
else
    local ok, result = pcall(run_tool, task)
    if ok and type(result) == "table" and result._cancelled then
        os.exit(125)
    end
    io.write(json.encode(ok and result or { ok = false, error = tostring(result) }))
    io.flush()
    os.exit(0)
end
