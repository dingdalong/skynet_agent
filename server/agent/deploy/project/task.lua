local app = "/opt/skynet/server/agent/"
local template = "/opt/skynet/server/server_template/"
package.path = app .. "?.lua;" .. package.path
package.cpath = template .. "luaclib/?.so;" .. package.cpath
-- 在项目容器内监督一次任务，控制连接关闭时由 launcher 结束整个进程组。
local stream = require("deploy.project.stream")
local process = require("agent_process")
local fs = require("agent_filesystem")
local json = require("cjson")
local wire = require("deploy.project.wire")
local root = "/workspace"

local function run(task)
    local dir, argv = root, task.argv
    local file <close> = setmetatable({}, { __close = function(t) if t.path then os.remove(t.path) end end })
    if task.kind == "shell" then
        local cwd = task.cwd
        dir = assert(fs.realpath(cwd:sub(1, 1) == "/" and cwd or root .. "/" .. cwd))
        assert(dir == root or dir:sub(1, #root + 1) == root .. "/", "工作目录超出当前项目")
        if task.mode == "use_default" then
            argv = { "/usr/local/libexec/workspace-sandbox", root, "--tcp=" .. task.ports, "--", table.unpack(argv) }
        else
            assert(task.mode == "require_escalated", "无效的沙盒模式")
        end
    else
        file.path = assert(fs.temporary_file(json.encode(task)))
        argv = { template .. "bin/lua", app .. "deploy/project/tool.lua", task.kind, file.path }
    end
    local env = { "PATH=/usr/local/bin:/usr/bin:/bin", "HOME=/workspace/.agent-home",
        "TMPDIR=/workspace/.agent-tmp", "TERM=xterm-256color", "LANG=C.UTF-8" }
    local child = process.spawn(template .. "bin/process_launcher", dir, argv, env, task.tty)
    local out, err = child:fds()
    local fds = { 0, out, err }
    local deadline = stream.now() + math.min(task.timeout or 300000, 300000) / 1000
    while stream.now() < deadline do
        for _, fd in ipairs(stream.poll(fds, 50)) do
            local data = stream.read(fd)
            if data == "" then
                if fd == 0 then
                    child:close(); return 125
                end
                for i, current in ipairs(fds) do
                    if current == fd then
                        table.remove(fds, i); break
                    end
                end
                stream.close(fd)
            elseif data then
                if fd == 0 then
                    if task.tty then stream.write(out, data) end
                else
                    stream.write(fd == out and 1 or 2, data)
                end
            end
        end
        local code = child:poll()
        if code and #fds == 1 then
            child:close(); return code
        end
    end
    child:close()
    return 125
end

local size = string.unpack(">I4", wire.exact(0, 4))
assert(size <= wire.limit, "项目请求过长")
os.exit(run(json.decode(wire.exact(0, size))))
