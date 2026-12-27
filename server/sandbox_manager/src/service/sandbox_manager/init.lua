local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local socket = require("skynet.socket")
local cluster = require("skynet.cluster")
local errno = require("posix.errno")
local unistd = require("posix.unistd")
local crypto = require("helper.crypto")
local process_runner = require("helper.process_runner")
local nodes = require("platform.nodes")
local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")
local config = require("etc.cfg").sandbox_manager
local Wire = require("wire")
local Policy = require("policy")
local LeasePool = require("sandbox_manager.lease_pool")
local K8sDriver = require("sandbox_manager.driver_k8s")

local CANCEL_KILL_GRACE_TICKS = 300
local PIPE_READ_BUDGET_BYTES = 1024 * 1024

---@class sandbox_manager.Service
---@field key string?
---@field center integer?
---@field epoch string?
---@field revision integer
---@field policies table<string, table>
---@field apply_queue function
---@field driver table
---@field lease_pool sandbox_manager.LeasePool
---@field listen_id integer?
---@field handshakes table<integer, table>
---@field active_clients table<integer, boolean>
---@field closing boolean
local SandboxManager = class()

SandboxManager.commands = {
    update_policies = true,
}

function SandboxManager:ctor(options)
    local opts = type(options) == "table" and options or {}
    self.key = nil
    self.center = nil
    self.epoch = nil
    self.revision = 0
    self.policies = {}
    self.apply_queue = queue()
    local apps_namespace = config.apps_namespace or (tostring(config.project):gsub("_", "-") .. "-apps")
    self.driver = opts.driver or K8sDriver:new(config.project, apps_namespace, config.ctl_timeout_ticks)
    self.lease_pool = LeasePool:new(self.driver, opts.clock)
    self.listen_id = nil
    self.handshakes = {}
    self.active_clients = {}
    self.closing = false
end

---@param snapshot table
---@return boolean
function SandboxManager:_install_policies(snapshot)
    if type(snapshot) ~= "table" or type(snapshot.epoch) ~= "string" or type(snapshot.revision) ~= "number" then
        return false
    end
    if self.epoch == snapshot.epoch and self.revision >= snapshot.revision then
        return true
    end
    local next_policies = type(snapshot.apps) == "table" and table.deep_copy(snapshot.apps) or {}
    self.policies = next_policies
    self.epoch = snapshot.epoch
    self.revision = snapshot.revision
    return true
end

---@param snapshot table
---@return boolean
function SandboxManager:_apply_policies(snapshot)
    return self.apply_queue(function()
        return self:_install_policies(snapshot)
    end)
end

function SandboxManager:_poll_policies()
    if not self.center then
        local ok, proxy = pcall(cluster.proxy, "center", "@center")
        if not ok then return end
        self.center = proxy
    end
    local epoch = self.epoch
    local revision = self.revision
    local code, snapshot = rpc.call(self.center, "sandbox_policies", self.key, epoch, revision)
    if code == error_code.succ and snapshot and epoch == self.epoch then
        self:_apply_policies(snapshot)
    elseif code ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("center")
    end
end

function SandboxManager:init()
    self.key = nodes.key()
    cluster.register("sandbox_manager")

    -- 启动时清扫本部署可能残留的孤儿沙盒容器。
    self.driver:cleanup_orphans(false)

    -- 按与 Gateway 一致的 epoch + revision 机制拉取初始沙盒策略。
    local deadline = skynet.now() + 1500
    local snapshot = nil
    repeat
        local ok, proxy = pcall(cluster.proxy, "center", "@center")
        if ok then
            self.center = proxy
            local code, result = rpc.call(self.center, "sandbox_policies", self.key)
            if code == error_code.succ and type(result) == "table" then
                snapshot = result
            end
        end
        if not snapshot then skynet.sleep(20) end
    until snapshot or skynet.now() >= deadline
    assert(snapshot, "沙盒策略目录未就绪")
    self:_apply_policies(snapshot)

    self.listen_id = assert(socket.listen(config.listen_host, config.port))
    socket.start(self.listen_id, function(fd, addr)
        self:_accept(fd, addr)
    end)

    skynet.fork(function()
        while not self.closing do
            skynet.sleep(100)
            if self.closing then break end
            local ok, err = pcall(self._poll_policies, self)
            if not ok then log.failure("sandbox_manager", "poll_policies", err) end
        end
    end)

    skynet.fork(function()
        while not self.closing do
            skynet.sleep(config.reap_interval_ticks)
            if self.closing then break end
            local ok, err = pcall(self.lease_pool.reap_idle, self.lease_pool)
            if not ok then log.failure("sandbox_manager", "reap_idle", err) end
        end
    end)

    log.info("sandbox_manager", "init", "host=%s port=%d project=%s",
        config.listen_host, config.port, config.project)
end

---@param _ any
---@param key string
---@param snapshot table
---@return boolean
function SandboxManager:update_policies(_, key, snapshot)
    assert(type(self.key) == "string" and self.key ~= ""
        and type(key) == "string" and crypto.equals(key, self.key), "无效的集群凭据")
    if self.epoch and self.epoch ~= snapshot.epoch then
        return false
    end
    return self:_apply_policies(snapshot)
end

---@param fd integer
---@param addr string
function SandboxManager:_accept(fd, addr)
    if self.closing then
        socket.close_fd(fd)
        return
    end
    skynet.fork(function()
        self:_serve(fd, addr)
    end)
end

local function make_socket_reader(fd)
    return function(size)
        local data = socket.read(fd, size)
        if not data or #data < size then return nil end
        return data
    end
end

---向非阻塞 stdin fd 完整写入数据块，写满缓冲时以 skynet.sleep(1) 让出，不阻塞工作线程。
---@param get_fd fun(): integer?
---@param data string
---@param is_done fun(): boolean
---@return boolean
local function write_stdin_nonblocking(get_fd, data, is_done)
    local offset = 0
    local total = #data
    while offset < total do
        if is_done() then
            return false
        end
        local fd = get_fd()
        if not fd then
            return false
        end
        local written, _, code = unistd.write(fd, data, total - offset, offset)
        if written then
            if written <= 0 then
                return false
            end
            offset = offset + written
        elseif code == errno.EAGAIN or code == errno.EWOULDBLOCK then
            skynet.sleep(1)
        elseif code ~= errno.EINTR then
            return false
        end
    end
    return true
end

---@param fd integer
---@param auth table
function SandboxManager:_run_exec(fd, auth)
    local lease = self.lease_pool:acquire(auth)
    if not lease then
        pcall(socket.write, fd, Wire.encode_exit(0))
        return
    end

    local exec_id = nil
    local finished = false
    local function finish_once()
        if not finished then
            finished = true
            self.lease_pool:finish_exec(lease, exec_id)
        end
    end
    local lease_guard <close> = setmetatable({}, {
        __close = finish_once,
    })

    local child = self.driver:spawn_exec(
        lease.handle,
        auth.channel.container,
        auth.channel.argv
    )

    local out_fd, err_fd = child:fds()
    local open_out = out_fd and out_fd >= 0 and out_fd or nil
    local open_err = err_fd and err_fd >= 0 and err_fd or nil
    local in_fd = nil
    local exec_done = false
    local client_closed = false
    local stdin_eof_sent = false
    local terminated = false

    local function close_stdin()
        if in_fd and in_fd >= 0 then
            local target = in_fd
            in_fd = nil
            stdin_eof_sent = true
            pcall(unistd.close, target)
        end
    end

    local function close_outputs()
        if open_out then
            local target = open_out
            open_out = nil
            pcall(unistd.close, target)
        end
        if open_err then
            local target = open_err
            open_err = nil
            pcall(unistd.close, target)
        end
    end

    local function terminate_child()
        close_stdin()
        if not terminated and child and child.terminate then
            terminated = true
            pcall(child.terminate, child)
        end
    end

    -- 取得子进程 fd 后立即建立 <close> 守卫，确保后续 set_nonblocking / stdin_fd 等抛错时不泄漏管道 fd。
    local exec_guard <close> = setmetatable({}, {
        __close = function()
            exec_done = true
            close_stdin()
            close_outputs()
            pcall(child.close, child)
            finish_once()
        end,
    })
    local _ = exec_guard

    if open_out then process_runner.set_nonblocking(open_out) end
    if open_err then process_runner.set_nonblocking(open_err) end
    in_fd = child:stdin_fd()

    exec_id = self.lease_pool:register_exec(lease, function(reason)
        if reason == "sandbox_instance_destroyed" and not client_closed then
            pcall(socket.write, fd, Wire.encode_error("sandbox_instance_destroyed"))
        end
        client_closed = true
        terminate_child()
        pcall(socket.shutdown, fd)
    end)

    -- 获取租约并建好远端通道后，先下发 KIND_META = 5 精确实例坐标，支撑客户端先持久化坐标再发载荷的两步屏障。
    local meta_ok, meta_written = pcall(socket.write, fd, Wire.encode_meta({
        lease_hash = lease.lease_hash,
        pod_name = lease.handle and lease.handle.pod_name or nil,
        pod_uid = lease.handle and lease.handle.pod_uid or nil,
    }))
    if not meta_ok or not meta_written then
        client_closed = true
        terminate_child()
        return
    end

    -- 非阻塞直读子进程管道并逐帧转发，避免 skynet.socket.bind 在 EOF 后将类型改为 HALFCLOSE_READ 引发 fd 双关。
    local function forward_pipe(pipe_fd, frame_kind)
        local read_bytes = 0
        while pipe_fd and read_bytes < PIPE_READ_BUDGET_BYTES do
            local chunk, _, code = unistd.read(pipe_fd, 65536)
            if chunk == "" then
                pcall(unistd.close, pipe_fd)
                return nil
            elseif chunk then
                read_bytes = read_bytes + #chunk
                if not client_closed then
                    local pos = 1
                    while pos <= #chunk do
                        local part = chunk:sub(pos, pos + 65535)
                        local ok_w = pcall(socket.write, fd, Wire.encode_frame(frame_kind, part))
                        if not ok_w then
                            client_closed = true
                            break
                        end
                        pos = pos + #part
                    end
                end
            elseif code == errno.EAGAIN or code == errno.EWOULDBLOCK then
                return pipe_fd
            elseif code ~= errno.EINTR then
                pcall(unistd.close, pipe_fd)
                return nil
            end
        end
        return pipe_fd
    end

    -- 转发客户端发来的 kind=4 stdin 帧；若客户端提前断开则关闭 stdin 触发通道优雅取消。
    skynet.fork(function()
        local read_exact = make_socket_reader(fd)
        local ok_read = pcall(function()
            while not exec_done do
                local kind, data = Wire.read_frame(read_exact)
                if not kind then
                    break
                end
                if kind == Wire.KIND_STDIN then
                    if #data == 0 then
                        close_stdin()
                    elseif not stdin_eof_sent then
                        local wrote = write_stdin_nonblocking(
                            function() return in_fd end,
                            data,
                            function() return exec_done or client_closed end
                        )
                        if not wrote then
                            close_stdin()
                        end
                    end
                end
            end
        end)
        if not exec_done then
            client_closed = true
            close_stdin()
            if not ok_read then
                terminate_child()
            else
                skynet.timeout(CANCEL_KILL_GRACE_TICKS, function()
                    if not exec_done then
                        terminate_child()
                    end
                end)
            end
        end
    end)

    local exit_code = child:poll()
    while exit_code == nil do
        open_out = forward_pipe(open_out, Wire.KIND_STDOUT)
        open_err = forward_pipe(open_err, Wire.KIND_STDERR)
        skynet.sleep(1)
        exit_code = child:poll()
    end

    local drain_deadline = skynet.now() + 200
    while (open_out or open_err) and skynet.now() < drain_deadline do
        open_out = forward_pipe(open_out, Wire.KIND_STDOUT)
        open_err = forward_pipe(open_err, Wire.KIND_STDERR)
        if open_out or open_err then
            skynet.sleep(1)
        end
    end

    exec_done = true
    close_stdin()
    close_outputs()
    pcall(child.close, child)
    finish_once()

    if not client_closed then
        pcall(socket.write, fd, Wire.encode_exit(exit_code))
    end
end

---@param fd integer
---@param addr string
function SandboxManager:_serve(fd, addr)
    if self.closing then
        socket.close_fd(fd)
        return
    end
    local started, start_err = socket.start(fd)
    if not started then
        log.failure("sandbox_manager", "start fd=" .. tostring(fd), start_err)
        return
    end
    if self.closing then
        socket.close(fd)
        return
    end

    self.active_clients[fd] = true
    local closed = false
    local function close_client()
        if not closed then
            closed = true
            self.active_clients[fd] = nil
            pcall(socket.close, fd)
        end
    end

    local timer = { done = false }
    self.handshakes[fd] = timer
    skynet.timeout(config.handshake_timeout_ticks, function()
        if timer.done then return end
        timer.done = true
        if self.handshakes[fd] == timer then
            self.handshakes[fd] = nil
            pcall(socket.shutdown, fd)
        end
    end)

    local ok_hs, req = pcall(Wire.read_handshake, make_socket_reader(fd))
    local timed_out = timer.done or self.handshakes[fd] ~= timer
    timer.done = true
    if self.handshakes[fd] == timer then
        self.handshakes[fd] = nil
    end

    if timed_out or self.closing then
        close_client()
        return
    end
    if not ok_hs then
        log.info("sandbox_manager", "handshake", "拒绝无效握手 addr=%s err=%s", tostring(addr), tostring(req))
        pcall(socket.write, fd, Wire.encode_error(req))
        close_client()
        return
    end
    if not req then
        close_client()
        return
    end

    local ok_auth, auth = pcall(Policy.authorize, self.policies, req)
    if not ok_auth then
        log.info("sandbox_manager", "auth", "拒绝未授权请求 addr=%s app=%s err=%s",
            tostring(addr), tostring(req.app_id), tostring(auth))
        pcall(socket.write, fd, Wire.encode_error(auth))
        close_client()
        return
    end

    local ok_run, run_err = xpcall(function()
        if auth.op == "release" then
            local ok_rel = self.lease_pool:release_lease(auth.app_id, auth.template_name, auth.lease_key)
            pcall(socket.write, fd, Wire.encode_exit(ok_rel and 0 or 1))
        elseif auth.op == "release_confirm" then
            local state, rel_err = self.lease_pool:release_and_confirm_instance(
                auth.app_id,
                auth.template_name,
                auth.lease_key,
                auth.pod_name,
                auth.pod_uid
            )
            pcall(socket.write, fd, Wire.encode_meta({
                state = state,
                lease_hash = auth.lease_hash,
                pod_name = auth.pod_name,
                pod_uid = auth.pod_uid,
                error = rel_err,
            }))
            pcall(socket.write, fd, Wire.encode_exit(state == "confirmed_destroyed" and 0 or 1))
        else
            self:_run_exec(fd, auth)
        end
    end, debug.traceback)
    if not ok_run then
        log.failure("sandbox_manager", "exec app=" .. auth.app_id .. " op=" .. auth.op, run_err)
        pcall(socket.write, fd, Wire.encode_error(run_err))
    end
    close_client()
end

---@return boolean
function SandboxManager:close()
    self.closing = true
    if self.listen_id then
        pcall(socket.close, self.listen_id)
        self.listen_id = nil
    end
    while true do
        local fd, timer = next(self.handshakes)
        if not fd then break end
        timer.done = true
        self.handshakes[fd] = nil
        pcall(socket.shutdown, fd)
    end
    for fd in pairs(self.active_clients) do
        pcall(socket.shutdown, fd)
    end
    self.lease_pool:destroy_all()
    return true
end

return SandboxManager
