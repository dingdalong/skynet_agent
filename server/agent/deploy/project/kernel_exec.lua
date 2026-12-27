package.path = package.path .. ";/usr/local/libexec/skynet/lua_lib/?.lua;/usr/local/libexec/skynet/lua_lib/?/init.lua"
package.cpath = package.cpath .. ";/usr/local/libexec/skynet/luaclib/?.so"
-- 沙盒内受控外部内核与 CLI 授权通道入口：
-- 1. 经 process_launcher + workspace-sandbox 双向透传 stdin/stdout/stderr；
-- 2. launcher 使用 execv()，所有可执行程序必须为绝对路径；
-- 3. 仅当 child:poll() 返回且子进程 stdout/stderr 管道均彻底到达 EOF 时，
--    输出带不可伪造 exec_nonce 的 skynet_exec_terminated 帧并以退出码 0 结束；
--    若管道超时未 EOF 或被强杀，拒发结束帧并以非零码退出，迫使上层触发精确实例销毁确认。

local errno = require("posix.errno")
local unistd = require("posix.unistd")
local lfs = require("lfs")
local json = require("cjson")
local process = require("agent_process")
local stream = require("deploy.project.stream")
local wire = require("deploy.project.wire")

local DEFAULT_LAUNCHER = "/usr/local/libexec/skynet/process_launcher"
local DEFAULT_SANDBOX = "/usr/local/libexec/workspace-sandbox"
local DEFAULT_TIMEOUT_MS = 600000
local MAX_TIMEOUT_MS = 1800000
local DEFAULT_PIPE_EOF_TIMEOUT_MS = 1000
local DEFAULT_STDIN_EOF_GRACE_MS = 3000
local SENTINEL_PREFIX = "SKYNET_EXEC_TERMINATED:"

local M = {
    SENTINEL_PREFIX = SENTINEL_PREFIX,
}

local function mkdir_p(path)
    if lfs.attributes(path, "mode") == "directory" then
        return
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= path then
        mkdir_p(parent)
    end
    local ok, err = lfs.mkdir(path)
    assert(ok or lfs.attributes(path, "mode") == "directory", err)
end

local function allowed_mkdir_path(path)
    if type(path) ~= "string" or #path < 2 or #path > 256 or path:find("%z") or path:find("..", 1, true) then
        return false
    end
    return path:sub(1, 11) == "/cli-state/"
        or path:sub(1, 12) == "/proj-state/"
        or path:sub(1, 5) == "/tmp/"
end

local function write_chunk_nonblocking(fd, data)
    local written, _, code = unistd.write(fd, data, #data, 0)
    if written and written > 0 then
        return data:sub(written + 1), true
    end
    if code == errno.EAGAIN or code == errno.EWOULDBLOCK or code == errno.EINTR then
        return data, true
    end
    return "", false
end

---在沙盒内执行一次外部内核或 CLI 授权进程并双向桥接流式 I/O。
---@param task table
---@param opts { launcher?: string, sandbox?: string, stdin_fd?: integer, stdout_fd?: integer, stderr_fd?: integer }?
---@return integer channel_exit_code
function M.run(task, opts)
    opts = opts or {}
    assert(type(task) == "table", "无效的外部内核任务")
    assert(task.kind == "external_kernel" or task.kind == "cli_auth",
        "不支持的通道任务类型: " .. tostring(task.kind))
    assert(type(task.exec_nonce) == "string" and #task.exec_nonce >= 8 and #task.exec_nonce <= 128
        and task.exec_nonce:match("^[A-Za-z0-9_%-]+$"), "缺少合法 exec_nonce")
    assert(type(task.argv) == "table" and #task.argv >= 1, "缺少执行命令参数")
    for i = 1, #task.argv do
        assert(type(task.argv[i]) == "string" and #task.argv[i] > 0 and not task.argv[i]:find("%z"),
            "命令参数无效")
    end
    assert(task.argv[1]:sub(1, 1) == "/", "process_launcher 使用 execv，目标程序必须是绝对路径")

    local launcher = opts.launcher or DEFAULT_LAUNCHER
    local sandbox = opts.sandbox or DEFAULT_SANDBOX
    local parent_in = opts.stdin_fd or 0
    local parent_out = opts.stdout_fd or 1
    local parent_err = opts.stderr_fd or 2

    if type(task.mkdirs) == "table" then
        for _, dir_path in ipairs(task.mkdirs) do
            assert(allowed_mkdir_path(dir_path), "不允许创建目录: " .. tostring(dir_path))
            mkdir_p(dir_path)
        end
    end

    local default_cwd = task.kind == "cli_auth" and "/cli-state" or "/workspace"
    local cwd = type(task.cwd) == "string" and task.cwd ~= "" and task.cwd or default_cwd
    assert(lfs.attributes(cwd, "mode") == "directory", "工作目录不存在: " .. tostring(cwd))

    local ports = os.getenv("SKYNET_SANDBOX_TCP_PORTS")
    if ports == nil then
        ports = "53,80,443"
    end

    local full_argv
    if task.wrap_sandbox ~= false then
        assert(type(sandbox) == "string" and sandbox:sub(1, 1) == "/", "sandbox 路径必须是绝对路径")
        full_argv = { sandbox, "--tcp=" .. ports, "--" }
        for i = 1, #task.argv do
            full_argv[#full_argv + 1] = task.argv[i]
        end
    else
        full_argv = {}
        for i = 1, #task.argv do
            full_argv[i] = task.argv[i]
        end
    end

    local env = {}
    if type(task.env) == "table" then
        for i = 1, #task.env do
            local item = task.env[i]
            assert(type(item) == "string" and item:find("=", 1, true) and not item:find("%z"), "环境变量格式无效")
            env[#env + 1] = item
        end
    else
        env = {
            "PATH=/usr/local/bin:/usr/bin:/bin",
            "HOME=/cli-state",
            "TMPDIR=/tmp",
            "LANG=C.UTF-8",
        }
    end

    local child = process.spawn(launcher, cwd, full_argv, env, true)
    local out_fd, err_fd = child:fds()
    local in_fd = child:stdin_fd()
    if out_fd and out_fd >= 0 then stream.configure(out_fd) end
    if err_fd and err_fd >= 0 then stream.configure(err_fd) end
    if in_fd and in_fd >= 0 then stream.configure(in_fd) else in_fd = nil end
    pcall(stream.configure, parent_in)

    local function close_child_stdin()
        if in_fd then
            local target = in_fd
            in_fd = nil
            pcall(stream.close, target)
        end
    end

    local in_buf = ""
    if type(task.initial_stdin) == "string" and #task.initial_stdin > 0 and in_fd then
        in_buf = task.initial_stdin
    end
    local close_after_initial = task.close_stdin_immediately == true

    local function flush_child_stdin()
        if not in_fd then
            in_buf = ""
            return
        end
        while #in_buf > 0 do
            local rest, ok = write_chunk_nonblocking(in_fd, in_buf)
            if not ok then
                in_buf = ""
                close_child_stdin()
                return
            end
            if #rest == #in_buf then
                break
            end
            in_buf = rest
        end
        if #in_buf == 0 and close_after_initial then
            close_child_stdin()
        end
    end
    flush_child_stdin()

    local timeout_ms = math.min(math.max(1000, tonumber(task.timeout_ms) or DEFAULT_TIMEOUT_MS), MAX_TIMEOUT_MS)
    local pipe_eof_timeout_sec = math.max(50, tonumber(task.pipe_eof_timeout_ms) or DEFAULT_PIPE_EOF_TIMEOUT_MS) / 1000
    local stdin_eof_grace_sec = math.max(0, tonumber(task.stdin_eof_grace_ms) or DEFAULT_STDIN_EOF_GRACE_MS) / 1000
    local deadline = stream.now() + timeout_ms / 1000

    local parent_stdin_open = true
    local out_open = out_fd ~= nil and out_fd >= 0
    local err_open = err_fd ~= nil and err_fd >= 0
    local exited_code = nil
    local pipe_eof_deadline = nil
    local stdin_eof_kill_at = nil
    local forced_kill = false
    local timed_out = false

    while true do
        local now = stream.now()
        if now >= deadline then
            timed_out = true
            break
        end
        if exited_code == nil and stdin_eof_kill_at and now >= stdin_eof_kill_at then
            forced_kill = true
            break
        end
        if exited_code ~= nil then
            if not out_open and not err_open then
                break
            end
            if pipe_eof_deadline and now >= pipe_eof_deadline then
                break
            end
        end

        flush_child_stdin()

        local watch = {}
        if parent_stdin_open then watch[#watch + 1] = parent_in end
        if out_open then watch[#watch + 1] = out_fd end
        if err_open then watch[#watch + 1] = err_fd end

        if #watch > 0 then
            for _, fd in ipairs(stream.poll(watch, 20)) do
                local data = stream.read(fd)
                if data == "" then
                    if fd == parent_in then
                        parent_stdin_open = false
                        local had_open_stdin = in_fd ~= nil
                        if #in_buf == 0 then
                            close_child_stdin()
                        else
                            close_after_initial = true
                        end
                        if exited_code == nil and task.kill_on_stdin_eof ~= false then
                            local grace = had_open_stdin and stdin_eof_grace_sec or 0
                            stdin_eof_kill_at = stream.now() + grace
                        end
                    elseif fd == out_fd then
                        out_open = false
                        pcall(stream.close, out_fd)
                    elseif fd == err_fd then
                        err_open = false
                        pcall(stream.close, err_fd)
                    end
                elseif data then
                    if fd == parent_in then
                        if in_fd then
                            in_buf = in_buf .. data
                            flush_child_stdin()
                        end
                    elseif fd == out_fd then
                        stream.write(parent_out, data)
                    elseif fd == err_fd then
                        stream.write(parent_err, data)
                    end
                end
            end
        end

        if exited_code == nil then
            exited_code = child:poll()
            if exited_code ~= nil then
                close_child_stdin()
                pipe_eof_deadline = stream.now() + pipe_eof_timeout_sec
            end
        end
    end

    close_child_stdin()
    if out_open then pcall(stream.close, out_fd) end
    if err_open then pcall(stream.close, err_fd) end
    child:close()

    if exited_code ~= nil and not out_open and not err_open and not forced_kill and not timed_out then
        local sentinel = "\n" .. SENTINEL_PREFIX .. json.encode({
            event = "skynet_exec_terminated",
            nonce = task.exec_nonce,
            cli_exit_code = exited_code,
        }) .. "\n"
        stream.write(parent_err, sentinel)
        return 0
    end
    return 125
end

if (...) ~= "deploy.project.kernel_exec" then
    local size = string.unpack(">I4", wire.exact(0, 4))
    assert(size <= wire.limit, "外部内核请求过长")
    local task = json.decode(wire.exact(0, size))
    os.exit(M.run(task, {
        launcher = arg[1] or DEFAULT_LAUNCHER,
        sandbox = arg[2] or DEFAULT_SANDBOX,
    }))
end

return M
