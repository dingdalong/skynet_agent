local class = require("class")
local skynet = require("skynet")
local socket = require("skynet.socket")
local cluster = require("skynet.cluster")
local mkdtemp = require("posix.stdlib").mkdtemp
local nodes = require("platform.nodes")
local crane = require("k8s.crane")
local Frame = require("network.frame")
local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")
local config = require("etc.cfg").app_builder
local Wire = require("platform.builder_wire")
local ArchiveValidator = require("archive_validator")
local LayerBuilder = require("layer_builder")

local CLOSE_WAIT_TICKS = 2000

---@class app_builder.Service
---@field new fun(self: app_builder.Service, options?: table): app_builder.Service
---@field key string? 集群共享凭据（仅核心控制面节点持有）
---@field center integer? App Center 集群代理
---@field listen_id integer? TCP 监听句柄
---@field handshakes table<integer, table>
---@field active_clients table<integer, boolean>
---@field active_builds integer
---@field close_waiter thread?
---@field closing boolean
---@field crane_append (fun(base: string, layer: string, tag: string, opts: table): string, string)?
---@field center_call (fun(self: app_builder.Service, command: string, ...): integer, any)?
local AppBuilder = class()

function AppBuilder:ctor(options)
    local opts = type(options) == "table" and options or {}
    self.key = opts.key
    self.center = opts.center
    self.listen_id = nil
    self.handshakes = {}
    self.active_clients = {}
    self.active_builds = 0
    self.close_waiter = nil
    self.closing = false
    self.crane_append = opts.crane_append
    self.center_call = opts.center_call
end

function AppBuilder:_call_center(command, ...)
    if self.center_call then
        return self.center_call(self, command, ...)
    end
    if not self.center then
        local ok, proxy = pcall(cluster.proxy, "center", "@center")
        if not ok or not proxy then
            return error_code.call_fail, "无法连接应用中心"
        end
        self.center = proxy
    end
    local code, result = rpc.call_no_timeout(self.center, command, self.key, ...)
    if code ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("center")
    end
    return code, result
end

function AppBuilder:init()
    self.key = nodes.key()
    self.listen_id = assert(socket.listen(config.listen_host, config.port))
    socket.start(self.listen_id, function(fd, addr)
        self:_accept(fd, addr)
    end)
    log.info("app_builder", "init", "host=%s port=%d base=%s",
        config.listen_host, config.port, config.base_image)
end

function AppBuilder:_accept(fd, addr)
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

---核心构建流水线（便于单测与在线服务复用）：先回查 App Center 校验票据，再校验归档、叠层推镜并直报摘要。
---@param handshake table
---@param receive_archive fun(dest_path: string, expected_bytes: integer)
---@param opts table?
---@return table
function AppBuilder:process_build(handshake, receive_archive, opts)
    opts = opts or {}
    local cfg = opts.config or config
    self.active_builds = self.active_builds + 1
    local _build_guard <close> = setmetatable({}, {
        __close = function()
            self.active_builds = math.max(0, self.active_builds - 1)
            if self.active_builds == 0 and self.close_waiter then
                local waiter = self.close_waiter
                self.close_waiter = nil
                skynet.wakeup(waiter)
            end
        end,
    })
    local _ = _build_guard
    assert(type(handshake) == "table", "无效构建请求")
    local ticket = handshake.build_ticket
    local app_id = handshake.app_id
    local archive_bytes = handshake.archive_bytes
    assert(type(ticket) == "string" and #ticket == 64 and ticket:match("^[0-9a-f]+$"), "缺少有效的构建票据")
    assert(Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id), "应用 ID 无效")
    assert(math.type(archive_bytes) == "integer" and archive_bytes > 0 and archive_bytes <= cfg.max_archive_bytes,
        "产物归档大小超出限制")

    -- 1. 上传开始前即刻回查 App Center 校验构建票据，杜绝未鉴权上传与推镜。
    local verify_code, verify_res = self:_call_center("verify_build_ticket", ticket, app_id)
    assert(verify_code == error_code.succ and type(verify_res) == "table" and verify_res.ok == true,
        type(verify_res) == "table" and verify_res.error or "构建票据校验失败")
    local build_id = assert(type(verify_res.build_id) == "string" and verify_res.build_id ~= "" and verify_res.build_id,
        "应用中心未返回有效 build_id")

    local work_dir = assert(mkdtemp("/tmp/skynet-builder-XXXXXX"))
    local work_guard <close> = setmetatable({}, {
        __close = function() ArchiveValidator.remove_tree(work_dir) end,
    })

    -- 2. 流式落盘产物归档至 0600 临时目录。
    local archive_path = work_dir .. "/upload.tar.gz"
    receive_archive(archive_path, archive_bytes)

    -- 3. 使用与 skynet-platform-sdk-app 同一棵只读底座树校验归档、deploy.json、协议、模块与 .skapp 摘要。
    local bundle_dir = work_dir .. "/bundle"
    local validated = ArchiveValidator.validate_archive(
        archive_path,
        bundle_dir,
        app_id,
        cfg.sdk_app_root,
        {
            skynet = opts.skynet,
            skip_sdk_checks = opts.skip_sdk_checks,
            timeout_ms = 30000,
        }
    )

    -- 3.5 推镜前先向 App Center 预检测试槽资源额度，超额直接提交审批并结束，避免向仓库推送无用镜像标签。
    local pre_code, pre_res = self:_call_center("precheck_build", ticket, app_id, validated.deploy)
    assert(pre_code == error_code.succ and type(pre_res) == "table" and pre_res.ok == true,
        type(pre_res) == "table" and pre_res.error or "测试槽资源额度预检失败")
    if pre_res.status == "pending_test_quota" then
        return pre_res
    end

    -- 4. 打包无特权叠层 tar 并调用 crane append 推镜，获取不可变 @sha256 摘要（无需 crane mutate）。
    local layer_tar = work_dir .. "/layer.tar"
    LayerBuilder.build_layer(bundle_dir, layer_tar)
    local target_registry = cfg.target_registry:gsub("/+$", "")
    local new_tag = string.format("%s/%s-%s:build-%s", target_registry, cfg.project, app_id, build_id)
    local append_fn = self.crane_append or crane.append
    local pinned_image = append_fn(cfg.base_image, layer_tar, new_tag, {
        insecure = cfg.crane_insecure,
        platform = cfg.crane_platform,
        timeout_ms = cfg.build_timeout_ticks * 10,
        skynet = opts.skynet,
    })

    -- 5. 持同一 build_ticket 将不可变 @sha256 摘要直接回报给 App Center 并核销票据（绝不经过 Agent/模型）。
    local report_code, report_res = self:_call_center("complete_build", ticket, {
        app_id = app_id,
        build_id = build_id,
        image = new_tag,
        image_id = pinned_image,
        version = validated.version,
        name = validated.name,
    })
    assert(report_code == error_code.succ and type(report_res) == "table" and report_res.ok == true,
        type(report_res) == "table" and report_res.error or "向应用中心回报构建摘要失败")
    return report_res
end

function AppBuilder:_serve(fd, addr)
    if self.closing then
        socket.close_fd(fd)
        return
    end
    local started, start_err = socket.start(fd)
    if not started then
        log.failure("app_builder", "start fd=" .. tostring(fd), start_err)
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

    local read_exact = make_socket_reader(fd)
    local ok_hs, handshake = pcall(Wire.read_handshake, read_exact)
    local timed_out = timer.done or self.handshakes[fd] ~= timer
    timer.done = true
    if self.handshakes[fd] == timer then
        self.handshakes[fd] = nil
    end

    if timed_out or self.closing then
        close_client()
        return
    end
    if not ok_hs or not handshake then
        if not ok_hs then
            log.info("app_builder", "handshake", "拒绝无效握手 addr=%s err=%s", tostring(addr), tostring(handshake))
            pcall(socket.write, fd, Wire.encode_error(handshake))
        end
        close_client()
        return
    end

    local function receive_archive(dest_path, expected_bytes)
        local upload_done = false
        local upload_timed_out = false
        skynet.timeout(config.build_timeout_ticks or 30000, function()
            if upload_done then return end
            upload_done = true
            upload_timed_out = true
            pcall(socket.shutdown, fd)
        end)
        local upload_guard <close> = setmetatable({}, {
            __close = function() upload_done = true end,
        })
        local file <close> = assert(io.open(dest_path, "wb"))
        local received = 0
        while true do
            local kind, data = Wire.read_frame(read_exact)
            assert(not upload_timed_out, "归档上传超时")
            assert(kind ~= nil, "归档上传连接提前中断")
            if kind == Wire.KIND_CHUNK then
                received = received + #data
                assert(received <= expected_bytes, "上传归档字节数超出声明长度")
                assert(file:write(data))
            elseif kind == Wire.KIND_EOF then
                assert(received == expected_bytes, "上传归档字节数与声明不符")
                assert(file:flush())
                return
            else
                error("不支持的上传帧类型: " .. tostring(kind))
            end
        end
    end

    local ok_build, result = xpcall(function()
        return self:process_build(handshake, receive_archive, { skynet = skynet })
    end, debug.traceback)
    if ok_build then
        pcall(socket.write, fd, Wire.encode_result(result))
    else
        log.failure("app_builder", "build app=" .. tostring(handshake.app_id), result)
        pcall(socket.write, fd, Wire.encode_error(result))
    end
    close_client()
end

function AppBuilder:close()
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
    if self.active_builds > 0 then
        local co = coroutine.running()
        self.close_waiter = co
        local done = false
        local timed_out = false
        skynet.timeout(CLOSE_WAIT_TICKS, function()
            if done then return end
            timed_out = true
            if self.close_waiter == co then
                self.close_waiter = nil
                skynet.wakeup(co)
            end
        end)
        skynet.wait(co)
        done = true
        if self.close_waiter == co then
            self.close_waiter = nil
        end
        if timed_out and self.active_builds > 0 then
            log.failure("app_builder", "close",
                "等待在途构建超时（20s），剩余=" .. tostring(self.active_builds))
        end
    end
    for fd in pairs(self.active_clients) do
        pcall(socket.shutdown, fd)
    end
    return true
end

return AppBuilder
