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
local workspace = require("agent.workspace")

local root = arg[1] or "/workspace"
local launcher = arg[2] or "/usr/local/libexec/skynet/process_launcher"
local sandbox = arg[3] or "/usr/local/libexec/workspace-sandbox"
local READONLY_EXTRA_ROOTS = {
    "/opt/skynet",
    "/usr/local/share/skynet-testkit",
}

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

local function run_shell(task)
    local cwd = task.cwd or "."
    local dir = assert(fs.realpath(cwd:sub(1, 1) == "/" and cwd or root .. "/" .. cwd))
    assert(dir == root or dir:sub(1, #root + 1) == root .. "/", "工作目录超出当前项目")
    local ports = os.getenv("SKYNET_SANDBOX_TCP_PORTS")
    if ports == nil then
        ports = "53,80,443"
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
    local child = process.spawn(launcher, dir, argv, env)
    local out, err = child:fds()
    local fds = { 0, out, err }
    local deadline = stream.now() + math.min(task.timeout or 300000, 300000) / 1000
    local exited_code, drain_deadline
    while stream.now() < deadline do
        for _, fd in ipairs(stream.poll(fds, 50)) do
            local data = stream.read(fd)
            if data == "" then
                if fd == 0 then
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
            child:close()
            return exited_code
        end
    end
    for i = #fds, 2, -1 do
        stream.close(fds[i])
    end
    child:close()
    return 125
end

local size = string.unpack(">I4", wire.exact(0, 4))
assert(size <= wire.limit, "项目请求过长")
local task = json.decode(wire.exact(0, size))
if task.kind == "shell" then
    os.exit(run_shell(task))
else
    local ok, result = pcall(run_tool, task)
    if ok and type(result) == "table" and result._cancelled then
        os.exit(125)
    end
    io.write(json.encode(ok and result or { ok = false, error = tostring(result) }))
    io.flush()
    os.exit(0)
end
