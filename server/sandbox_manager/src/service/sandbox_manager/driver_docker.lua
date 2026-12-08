local class = require("class")
local skynet = require("skynet")
local socket = require("skynet.socket")
local json = require("cjson")
local unistd = require("posix.unistd")
local fs = require("agent_filesystem")
local process = require("agent_process")

local LAUNCHER_BIN = "../server_template/bin/process_launcher"
local LUA_BIN = "../server_template/bin/lua"
local DOCKER_BIN = "/usr/bin/docker"
local CTL_SCRIPT = "./deploy/docker_ctl.lua"

---@class sandbox_manager.DockerDriver
---@field project string
---@field timeout_ticks integer
local DockerDriver = class()

---@param project string
---@param timeout_ticks integer?
function DockerDriver:ctor(project, timeout_ticks)
    self.project = assert(project, "缺少项目名称")
    self.timeout_ticks = timeout_ticks or 6000
end

---经独立子进程非阻塞执行 Docker 控制脚本，避免阻塞 Skynet 工作线程。
---@param payload table
---@return table
function DockerDriver:_ctl(payload)
    local request <close> = setmetatable({ path = assert(fs.temporary_file(json.encode(payload))) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local result <close> = setmetatable({ path = assert(fs.temporary_file("")) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local env = {
        "APP_PROJECT=" .. self.project,
        "PATH=/usr/local/bin:/usr/bin:/bin",
    }
    local child = process.spawn(LAUNCHER_BIN, ".", { LUA_BIN, CTL_SCRIPT, request.path, result.path }, env)
    local child_guard <close> = setmetatable({ child = child }, {
        __close = function(holder)
            if holder.child then
                if holder.child.terminate then pcall(holder.child.terminate, holder.child) end
                pcall(holder.child.close, holder.child)
                holder.child = nil
            end
        end,
    })
    local readers = 0
    if child.fds then
        local out_fd, err_fd = child:fds()
        local function drain(fd)
            if not fd or fd < 0 then return end
            local ok_bind, sid = pcall(socket.bind, fd)
            if not ok_bind or not sid then
                pcall(unistd.close, fd)
                return
            end
            readers = readers + 1
            skynet.fork(function()
                pcall(function()
                    while socket.read(sid) do end
                end)
                pcall(socket.close, sid)
                pcall(unistd.close, fd)
                readers = readers - 1
            end)
        end
        drain(out_fd)
        drain(err_fd)
    end
    local deadline = skynet.now() + self.timeout_ticks
    local status = child:poll()
    while status == nil and skynet.now() < deadline do
        skynet.sleep(1)
        status = child:poll()
    end
    local timed_out = status == nil
    if timed_out and child.terminate then
        child:terminate()
        local reap_deadline = skynet.now() + 50
        while status == nil and skynet.now() < reap_deadline do
            skynet.sleep(1)
            status = child:poll()
        end
    end
    child_guard.child = nil
    child:close()
    local drain_deadline = skynet.now() + 20
    while readers > 0 and skynet.now() < drain_deadline do
        skynet.sleep(1)
    end
    assert(not timed_out and status == 0, timed_out and ("沙盒控制超时 " .. tostring(payload.action))
        or ("沙盒控制进程异常退出 " .. tostring(payload.action) .. " code=" .. tostring(status)))
    local raw = assert(fs.read_file(result.path, 65536))
    assert(#raw > 0, "沙盒控制无返回结果 " .. tostring(payload.action))
    local response = json.decode(raw)
    assert(response.value ~= nil, response.error or ("沙盒控制失败 " .. tostring(payload.action)))
    return response.value
end

---@param remove_network boolean?
function DockerDriver:cleanup_orphans(remove_network)
    self:_ctl({ action = "cleanup_orphans", remove_network = remove_network == true })
end

---@param app_id string
function DockerDriver:cleanup_app(app_id)
    self:_ctl({ action = "cleanup_app", app_id = app_id })
end

---@param spec table
---@return { lease_hash: string, containers: table<string, string> }
function DockerDriver:create_group(spec)
    local created = self:_ctl({
        action = "create_group",
        app_id = spec.app_id,
        template_name = spec.template_name,
        lease_hash = spec.lease_hash,
        subpath = spec.subpath,
        display_name = spec.display_name,
        volume_name = spec.volume_name,
        template = spec.template,
    })
    return {
        lease_hash = spec.lease_hash,
        containers = assert(created.containers, "沙盒组创建未返回容器句柄"),
    }
end

---@param handle { lease_hash: string, containers: table<string, string> }
---@return boolean
function DockerDriver:check_group(handle)
    local result = self:_ctl({
        action = "check_group",
        containers = handle.containers,
    })
    return result.alive == true
end

---@param handle { lease_hash: string, containers: table<string, string>? }
function DockerDriver:destroy_group(handle)
    self:_ctl({
        action = "destroy_group",
        lease_hash = handle.lease_hash,
        containers = handle.containers,
    })
end

---通过 process_launcher + docker exec -i 在指定沙盒容器内启动流式通道进程。
---@param handle { containers: table<string, string> }
---@param container_name string
---@param argv string[]
---@return userdata child
function DockerDriver:spawn_exec(handle, container_name, argv)
    local cid = assert(handle.containers and handle.containers[container_name],
        "找不到沙盒容器: " .. tostring(container_name))
    local full_argv = { DOCKER_BIN, "exec", "-i", cid }
    for _, arg in ipairs(argv) do
        full_argv[#full_argv + 1] = arg
    end
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
    }
    return process.spawn(LAUNCHER_BIN, ".", full_argv, env, true)
end

return DockerDriver
