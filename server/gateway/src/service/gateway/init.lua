local class = require("class")
local skynet = require("skynet")
local socket = require("skynet.socket")
local websocket = require("http.websocket")
local httpd = require("http.httpd")
local http_internal = require("http.internal")
local sockethelper = require("http.sockethelper")
local Frame = require("network.frame")
local Fragments = require("network.fragments")
local HttpAuth = require("gateway.http_auth")
local HttpApp = require("gateway.http_app")
local AuthStore = require("gateway.auth_store")
local AppRouter = require("gateway.app_router")
local log = require("log")
local error_code = require("error_code")
local config = require("etc.cfg").agent_gateway
local crypto = require("helper.crypto")

local MAX_IN_FLIGHT_PER_CONNECTION = 64
local MAX_WRITE_BUFFER_KB = 16 * 1024

---@class gateway.Connection
---@field id string 连接 ID
---@field fd integer 底层 socket 描述符
---@field username string 所属用户名
---@field session_id string 所属会话 ID
---@field test_scope { app_id: string, as_admin: boolean }? 限时测试会话作用域
---@field last_message_id integer 最近一次收到的请求编号
---@field in_flight integer 当前在途请求数
---@field targets table<string, string> 已访问应用的代次绑定
---@field fragment network.FragmentState 正在拼装的入站分片状态
---@field last_activity_at integer 最近一次入站帧时间戳（厘秒，用于心跳保活与失联判定）
---@field detached boolean 是否已完成断线回收

---@class gateway.UserState
---@field identity { user_id: string, username: string }
---@field permissions { system_role: string, app_admin_ids: string[]? }?
---@field connections table<string, gateway.Connection>

---@class gateway.Gateway
---@field new fun(self: gateway.Gateway): gateway.Gateway
---@field listen_id integer?
---@field version string? Gateway 版本号
---@field next_connection_id integer
---@field next_http_stream_id integer
---@field http_stream_nonce string
---@field handshakes table<integer, table> 正在读取 HTTP 请求头的 fd
---@field http_streams table<integer, table> 在途应用 HTTP 流
---@field http_stream_count integer 当前活跃应用 HTTP 流总数
---@field http_user_stream_counts table<string, integer> 按用户名统计的活跃应用 HTTP 流数
---@field connections table<string, gateway.Connection> 握手完成后的活跃连接
---@field users table<string, gateway.UserState> 按 username 隔离的在线用户状态
---@field auth_store gateway.AuthStore
---@field app_router gateway.AppRouter
---@field keepalive_reclaiming boolean 是否有心跳超时回收在途（防止跨周期重叠回收）
---@field closing boolean
local Gateway = class()

Gateway.commands = {
    update = true,
    publish_batch = true,
    grant_app_admin = true,
    revoke_all_app_admins = true,
    check_app_admin = true,
    issue_test_ticket = true,
}

function Gateway:ctor()
    self.listen_id = nil
    self.version = nil
    self.next_connection_id = 0
    self.next_http_stream_id = 0
    self.http_stream_nonce = crypto.random_hex(8)
    self.handshakes = {}
    self.http_streams = {}
    self.http_stream_count = 0
    self.http_user_stream_counts = {}
    self.connections = {}
    self.users = {}
    self.auth_store = AuthStore:new(self)
    self.app_router = AppRouter:new(self)
    self.keepalive_reclaiming = false
    self.closing = false
end

function Gateway:init()
    Frame.limits()
    self.version = require("helper.node_version").read()
    self.auth_store:init()
    self.app_router:init()
    self.listen_id = assert(socket.listen(config.socket.host, config.socket.port))
    socket.start(self.listen_id, function(fd, addr)
        self:accept(fd, addr)
    end)
    self:_start_keepalive_loop()
    log.info("gateway", "init", "host=%s port=%d", config.socket.host, config.socket.port)
end

---@param connection gateway.Connection
function Gateway:_touch_activity(connection)
    if not self.closing and self.connections[connection.id] == connection then
        connection.last_activity_at = skynet.now()
    end
end

function Gateway:_start_keepalive_loop()
    local interval = config.ping_interval_ticks
    if self.closing or interval <= 0 then
        return
    end
    skynet.timeout(interval, function()
        self:_keepalive_tick()
    end)
end

---@param failed gateway.Connection[]
---@param expired gateway.Connection[]
function Gateway:_reclaim_connections(failed, expired)
    if self.keepalive_reclaiming then
        return
    end
    self.keepalive_reclaiming = true
    local _ <close> = setmetatable({}, {
        __close = function()
            self.keepalive_reclaiming = false
        end,
    })
    local timeout_ticks = config.pong_timeout_ticks
    for _, connection in ipairs(failed) do
        if self.closing then
            break
        end
        if not connection.detached and self.connections[connection.id] == connection then
            if self:_detach(connection) then
                socket.shutdown(connection.fd)
            end
        end
    end
    for _, connection in ipairs(expired) do
        if self.closing then
            break
        end
        if not connection.detached and self.connections[connection.id] == connection then
            local idle = skynet.now() - connection.last_activity_at
            if idle >= timeout_ticks then
                log.info(
                    "gateway",
                    "keepalive_timeout",
                    "connection=%s user=%s idle_ticks=%d",
                    connection.id,
                    connection.username,
                    idle
                )
                if self:_detach(connection) then
                    socket.shutdown(connection.fd)
                end
            end
        end
    end
end

function Gateway:_keepalive_tick()
    local interval = config.ping_interval_ticks
    if self.closing or interval <= 0 then
        return
    end
    -- 先注册下一轮定时器再处理本轮，避免单次异常导致心跳永久停摆。
    skynet.timeout(interval, function()
        self:_keepalive_tick()
    end)
    local now = skynet.now()
    local timeout_ticks = config.pong_timeout_ticks
    local to_ping, expired = {}, {}
    for _, connection in pairs(self.connections) do
        if now - connection.last_activity_at >= timeout_ticks then
            expired[#expired + 1] = connection
        else
            to_ping[#to_ping + 1] = connection
        end
    end
    -- 先同步发完所有健康连接的 Ping，避免后续回收写库阻塞拖延心跳导致健康连接被误踢。
    local failed = {}
    for _, connection in ipairs(to_ping) do
        if not self.closing and not connection.detached and self.connections[connection.id] == connection then
            local ok, err = pcall(websocket.ping, connection.fd)
            if not ok then
                log.failure("gateway", "ping connection=" .. connection.id, err)
                failed[#failed + 1] = connection
            end
        end
    end
    if (#failed > 0 or #expired > 0) and not self.keepalive_reclaiming then
        self:_reclaim_connections(failed, expired)
    end
end

function Gateway:_next_connection_id()
    self.next_connection_id = self.next_connection_id + 1
    return tostring(self.next_connection_id)
end

function Gateway:_next_http_stream_id()
    self.next_http_stream_id = self.next_http_stream_id + 1
    return "http-" .. self.http_stream_nonce .. "-" .. tostring(self.next_http_stream_id)
end

---@param username string
---@return { system_role: string, app_admin_ids: string[]? }?
function Gateway:user_permissions(username)
    local user = self.users[username]
    return user and user.permissions or nil
end

---在同一 VM 内同步更新在线用户权限并推送通知，无跨服务异步时间差。
---@param username string
---@param permissions { system_role: string, app_admin_ids: string[]? }?
function Gateway:apply_permissions(username, permissions)
    local user = self.users[username]
    if not user then return end
    if permissions then
        user.permissions = permissions
    end
    local body = self.app_router:encode_permissions_changed()
    local targets = {}
    for _, connection in pairs(user.connections) do
        if not connection.test_scope then
            targets[#targets + 1] = connection
        end
    end
    for _, connection in ipairs(targets) do
        self:write_frame(connection, 0, "user-management", Frame.notification, body)
    end
end

---在同一 VM 内同步摘除并关闭指定会话的所有活跃连接（退出登录或淘汰时调用，跳过下线续期）。
---@param username string
---@param session_id string
---@param reason string
function Gateway:close_session_connections(username, session_id, reason)
    local doomed_streams = {}
    for _, stream in pairs(self.http_streams) do
        if stream.session_id == session_id then
            doomed_streams[#doomed_streams + 1] = stream
        end
    end
    for _, stream in ipairs(doomed_streams) do
        stream:abort()
    end
    local user = self.users[username]
    if not user then return end
    local doomed = {}
    for _, connection in pairs(user.connections) do
        if connection.session_id == session_id then
            doomed[#doomed + 1] = connection
        end
    end
    for _, connection in ipairs(doomed) do
        self:_close(connection, error_code.websocket_policy_violation, reason, true)
    end
end

---@param connection gateway.Connection
---@param skip_touch boolean?
---@return boolean
function Gateway:_detach(connection, skip_touch)
    if connection.detached then
        return false
    end
    connection.detached = true
    connection.fragment = {}
    if self.connections[connection.id] == connection then
        self.connections[connection.id] = nil
    end
    local user = self.users[connection.username]
    if user and user.connections[connection.id] == connection then
        user.connections[connection.id] = nil
        if not next(user.connections) then
            self.users[connection.username] = nil
        end
    end
    self.auth_store:close_connection(connection.session_id, skip_touch)
    return true
end

---@param connection gateway.Connection
---@param code integer
---@param reason string
---@param skip_touch boolean?
---@return boolean
function Gateway:_close(connection, code, reason, skip_touch)
    if not self:_detach(connection, skip_touch) then
        return false
    end
    websocket.close(connection.fd, code, reason)
    return true
end

---@param connection gateway.Connection
---@param message_id integer
---@param app_id string
---@param kind integer
---@param body string
---@return boolean
function Gateway:write_frame(connection, message_id, app_id, kind, body)
    if self.connections[connection.id] ~= connection then
        return false
    end
    local limits = Frame.limits()
    local total = #body + #app_id + 6
    if total > limits.max_message_bytes then
        log.failure("gateway", "oversized connection=" .. connection.id .. " app=" .. app_id,
            string.format("kind=%d bytes=%d limit=%d", kind, total, limits.max_message_bytes))
        if kind ~= Frame.response then
            return false
        end
        kind, body = Frame.routing_error, string.char(error_code.invalid_param)
            .. "业务消息超过整包上限 " .. limits.max_message_bytes .. " 字节"
    end
    local encoded, payload = pcall(Frame.pack, kind, message_id, app_id, body)
    if not encoded then
        log.failure("gateway", "encode connection=" .. connection.id .. " app=" .. app_id, payload)
        self:_close(connection, error_code.websocket_internal_error, "服务端响应失败")
        return false
    end
    -- Skynet 明文 ws 的 websocket.write 直接调不让出的 C driver.send，同一消息的全部分片同步连续入队，天然不穿插。
    local ok, err = pcall(Fragments.write, payload, function(chunk)
        websocket.write(connection.fd, chunk, "binary")
    end)
    if not ok then
        log.failure("gateway", "write connection=" .. connection.id, err)
        self:_close(connection, error_code.websocket_internal_error, "业务消息发送失败")
        return false
    end
    return self.connections[connection.id] == connection
end

---@param connection gateway.Connection
---@param size_kb integer
function Gateway:_handle_write_warning(connection, size_kb)
    if self.closing or self.connections[connection.id] ~= connection or size_kb < MAX_WRITE_BUFFER_KB then
        return
    end
    log.failure("gateway", "slow_client connection=" .. connection.id,
        string.format("pending_kb=%d limit_kb=%d", size_kb, MAX_WRITE_BUFFER_KB))
    -- 慢客户端已积压 16 MiB 发送缓冲，直接用 socket.shutdown 立即释放缓冲而非等待发完。
    if self:_detach(connection) then
        socket.shutdown(connection.fd)
    end
end

---@param connection gateway.Connection
---@param message string
---@param message_type string
function Gateway:_handle_message(connection, message, message_type)
    if self.closing or self.connections[connection.id] ~= connection then
        return
    end
    self:_touch_activity(connection)
    if message_type ~= "binary" then
        log.info("gateway", "message", "拒绝非二进制消息 connection=%s", connection.id)
        self:_close(connection, error_code.websocket_unsupported_data, "仅支持二进制帧")
        return
    end
    local packet, err_kind, err_msg = Fragments.receive(connection.fragment, message)
    if err_kind then
        local close_code = err_kind == "size"
            and error_code.websocket_message_too_big
            or error_code.websocket_invalid_payload_data
        log.info("gateway", "fragment", "拒绝无效分片 connection=%s reason=%s", connection.id, tostring(err_msg))
        self:_close(connection, close_code, err_msg or "无效分片帧")
        return
    end
    if not packet then
        return
    end
    local decoded, kind, id, app_id, body = pcall(Frame.unpack, packet)
    if not decoded then
        log.failure("gateway", "decode connection=" .. connection.id, kind)
        self:_close(connection, error_code.websocket_invalid_payload_data, "无效公共帧")
        return
    end
    if kind ~= Frame.request then
        log.info("gateway", "message", "拒绝消息方向 connection=%s app=%s", connection.id, app_id)
        self:_close(connection, error_code.websocket_policy_violation, "无效的请求消息")
        return
    end
    if id <= connection.last_message_id then
        log.info("gateway", "message", "忽略重复消息 connection=%s message_id=%d", connection.id, id)
        return
    end
    connection.last_message_id = id
    local session = self.auth_store:get_online_session(connection.session_id)
    local user = self.users[connection.username]
    if not session or not user then
        self:_close(connection, error_code.websocket_policy_violation, "登录会话已过期，请重新登录")
        return
    end
    if connection.in_flight >= MAX_IN_FLIGHT_PER_CONNECTION then
        self:write_frame(connection, id, app_id, Frame.routing_error,
            string.char(error_code.too_many_requests) .. "在途请求过多，请稍后重试")
        return
    end
    connection.in_flight = connection.in_flight + 1
    skynet.fork(function()
        local ok, err = pcall(self.app_router.handle_request, self.app_router, connection, user, id, app_id, body)
        connection.in_flight = connection.in_flight - 1
        if not ok then
            log.failure("gateway", "handle_request connection=" .. connection.id .. " app=" .. app_id, err)
            if self.connections[connection.id] == connection then
                self:write_frame(connection, id, app_id, Frame.routing_error,
                    string.char(error_code.call_fail) .. "应用请求失败")
            end
        end
    end)
end

---@param fd integer
---@param addr string
function Gateway:accept(fd, addr)
    if self.closing then
        socket.close_fd(fd)
        return
    end
    skynet.fork(function()
        self:_serve(fd, addr)
    end)
end

---@param readbytes fun(sz?: integer): string
---@return integer? code
---@return string? url
---@return string? method
---@return table? header
---@return string? buffered
local function read_request_header(readbytes)
    local ok, code, url, method, header, buffered = pcall(function()
        local tmpline = {}
        local rest = http_internal.recvheader(readbytes, tmpline, "")
        if not rest then
            return 413
        end
        local request = tmpline[1]
        if not request then
            return 400
        end
        local req_method, req_url, raw_ver = request:match("^(%a+)%s+(.-)%s+HTTP/([%d%.]+)$")
        if not req_method or not req_url or not raw_ver then
            return 400
        end
        local httpver = tonumber(raw_ver)
        if not httpver or httpver < 1.0 or httpver > 1.1 then
            return 505
        end
        local parsed_header = http_internal.parseheader(tmpline, 2, {})
        if not parsed_header or type(parsed_header["host"]) == "table" then
            return 400
        end
        return 200, req_url, req_method, parsed_header, rest
    end)
    if not ok then
        return nil
    end
    return code, url, method, header, buffered
end

---@param header table<string, any>
---@return boolean
local function valid_websocket_upgrade_header(header)
    local upgrade = header["upgrade"]
    local connection = header["connection"]
    local ws_key = header["sec-websocket-key"]
    local ws_version = header["sec-websocket-version"]
    local ws_protocol = header["sec-websocket-protocol"]
    if type(upgrade) ~= "string" or upgrade:lower() ~= "websocket" then
        return false
    end
    if type(connection) ~= "string" then
        return false
    end
    local has_upgrade = false
    for token in connection:lower():gmatch("[^,%s]+") do
        if token == "upgrade" then
            has_upgrade = true
            break
        end
    end
    if not has_upgrade then
        return false
    end
    if type(ws_key) ~= "string" or ws_key == "" then
        return false
    end
    if ws_version ~= "13" then
        return false
    end
    if ws_protocol ~= nil and type(ws_protocol) ~= "string" then
        return false
    end
    return true
end

---@param expected string?
---@param actual any
local function assert_cluster_key(expected, actual)
    assert(type(expected) == "string" and expected ~= ""
        and type(actual) == "string" and crypto.equals(actual, expected),
        "无效的集群凭据")
end

---@param readbytes fun(sz?: integer): string
---@param header table<string, any>
---@param buffered string
---@param bodylimit integer
---@return integer? code
---@return string? body
---@return table? updated_header
local function read_small_body(readbytes, header, buffered, bodylimit)
    local ok, code, body, updated = pcall(function()
        local mode = header["transfer-encoding"]
        if mode ~= nil then
            if mode ~= "identity" and mode ~= "chunked" then
                return 501
            end
        end
        if mode == "chunked" then
            local decoded, next_header = http_internal.recvchunkedbody(readbytes, bodylimit, header, buffered)
            if not decoded then
                return 413
            end
            return 200, decoded, next_header
        end
        local raw_length = header["content-length"]
        if raw_length ~= nil then
            if type(raw_length) ~= "string" or not raw_length:match("^%d+$") then
                return 400
            end
            local length = math.tointeger(raw_length)
            if not length or length < 0 then
                return 400
            end
            if length > bodylimit then
                return 413
            end
            if #buffered >= length then
                return 200, buffered:sub(1, length), header
            end
            local padding = readbytes(length - #buffered)
            return 200, buffered .. padding, header
        end
        return 200, buffered, header
    end)
    if not ok then
        return nil
    end
    return code, body, updated
end

---@param fd integer
---@param addr string
function Gateway:_serve(fd, addr)
    if self.handshakes[fd] then
        log.info("gateway", "accept", "重复接入 fd=%d", fd)
        return
    end
    if self.closing then
        socket.close_fd(fd)
        return
    end
    local started, start_err = socket.start(fd)
    if not started then
        log.failure("gateway", "start fd=" .. tostring(fd), start_err)
        return
    end
    if self.closing then
        socket.close(fd)
        return
    end
    -- 先只读 <= 8 KiB HTTP 请求头，/apps/<app_id>/... 直接转交应用流式通道，不提前缓存大请求体。
    local timer = { fd = fd, done = false }
    self.handshakes[fd] = timer
    skynet.timeout(config.handshake_timeout_ticks, function()
        if timer.done then return end
        timer.done = true
        if self.handshakes[fd] == timer then
            self.handshakes[fd] = nil
            -- 仅用 socket.shutdown 唤醒阻塞读，由读协程唯一执行 socket.close，避免 L-165 挂死竞态。
            socket.shutdown(fd)
        end
    end)
    local function finish_handshake_timer()
        local timed_out = timer.done or self.handshakes[fd] ~= timer
        timer.done = true
        if self.handshakes[fd] == timer then
            self.handshakes[fd] = nil
        end
        return timed_out
    end
    local readbytes = sockethelper.readfunc(fd)
    local code, url, method, header, buffered = read_request_header(readbytes)
    if timer.done or self.handshakes[fd] ~= timer or not code or self.closing then
        finish_handshake_timer()
        socket.close(fd)
        return
    end
    if code ~= 200 then
        finish_handshake_timer()
        pcall(httpd.write_response, sockethelper.writefunc(fd), code)
        socket.close(fd)
        return
    end
    local path = tostring(url):match("^([^?]*)")
    if HttpApp.is_route(path) then
        if finish_handshake_timer() or self.closing then
            socket.close(fd)
            return
        end
        local ok, err = pcall(HttpApp.handle, self, fd, method, url, path, header, buffered, readbytes)
        if not ok then
            log.failure("gateway", "http_app path=" .. path, err)
            pcall(socket.close, fd)
        end
        return
    end
    local body_code, body, next_header = read_small_body(readbytes, header, buffered, HttpAuth.max_body_bytes)
    local timed_out = finish_handshake_timer()
    if timed_out or not body_code or self.closing then
        socket.close(fd)
        return
    end
    if body_code ~= 200 then
        pcall(httpd.write_response, sockethelper.writefunc(fd), body_code)
        socket.close(fd)
        return
    end
    header = next_header or header
    if HttpAuth.is_route(path) then
        local ok, err = pcall(HttpAuth.handle, self, fd, method, path, header, body)
        if not ok then
            log.failure("gateway", "http_auth path=" .. path, err)
        end
        socket.close(fd)
        return
    end
    if path ~= config.socket.path or method ~= "GET" then
        log.info("gateway", "handshake", "拒绝路径 path=%s method=%s", tostring(path), tostring(method))
        pcall(httpd.write_response, sockethelper.writefunc(fd), path == config.socket.path and 405 or 404)
        socket.close(fd)
        return
    end
    if type(body) == "string" and #body > 0 then
        pcall(httpd.write_response, sockethelper.writefunc(fd), 400)
        socket.close(fd)
        return
    end
    if not valid_websocket_upgrade_header(header) then
        pcall(httpd.write_response, sockethelper.writefunc(fd), 400)
        socket.close(fd)
        return
    end
    local auth_ok, token_or_status, auth_msg, test_app_hash = HttpAuth.authenticate_upgrade(header)
    if not auth_ok then
        log.info("gateway", "upgrade", "拒绝未鉴权连接 status=%s addr=%s", tostring(token_or_status), addr)
        pcall(HttpAuth.write_json, fd, token_or_status, {
            ok = false,
            state = "rejected",
            message = auth_msg or "未授权连接",
        })
        socket.close(fd)
        return
    end
    local opened = self.auth_store:open_connection(token_or_status, test_app_hash)
    if opened.ret ~= error_code.succ then
        local retryable = opened.error and opened.error.retryable == true
        pcall(HttpAuth.write_json, fd, retryable and 503 or 401, {
            ok = false,
            state = retryable and "unavailable" or "rejected",
            retryable = retryable,
            message = opened.error and opened.error.message or "登录会话已过期，请重新登录",
        })
        socket.close(fd)
        return
    end
    if self.closing then
        self.auth_store:close_connection(opened.session.id, true)
        pcall(HttpAuth.write_json, fd, 503, { ok = false, state = "unavailable", message = "服务正在关闭" })
        socket.close(fd)
        return
    end
    local connection = {
        id = self:_next_connection_id(),
        fd = fd,
        username = opened.identity.username,
        session_id = opened.session.id,
        test_scope = opened.session.test_scope,
        last_message_id = 0,
        in_flight = 0,
        targets = {},
        fragment = {},
        last_activity_at = skynet.now(),
        detached = false,
    }
    local handle = {}
    function handle.handshake()
        if self.closing or not self.auth_store:is_session_active(connection.session_id) then
            websocket.close(fd, error_code.websocket_going_away, "服务正在关闭")
            return
        end
        local user = self.users[connection.username]
        if not user then
            user = {
                identity = { username = opened.identity.username, user_id = opened.identity.user_id },
                permissions = opened.permissions,
                connections = {},
            }
            self.users[connection.username] = user
        elseif opened.permissions then
            user.permissions = opened.permissions
        end
        connection.last_activity_at = skynet.now()
        user.connections[connection.id] = connection
        self.connections[connection.id] = connection
        log.info("gateway", "handshake", "connection=%s user=%s addr=%s", connection.id, connection.username, addr)
    end

    function handle.ping()
        self:_touch_activity(connection)
    end

    function handle.pong()
        self:_touch_activity(connection)
    end

    function handle.warning(_, size_kb)
        self:_handle_write_warning(connection, size_kb)
    end

    function handle.message(_, message, kind)
        self:_handle_message(connection, message, kind)
    end

    function handle.close()
        self:_detach(connection)
    end

    function handle.error(_, err)
        log.failure("gateway", "socket connection=" .. connection.id, err)
        self:_detach(connection)
    end

    local accepted, ok, err = pcall(websocket.accept, fd, handle, "ws", addr, {
        upgrade = { method = method, url = url, header = header },
    })
    if not accepted or not ok then
        log.failure("gateway", "accept connection=" .. connection.id, accepted and err or ok)
    end
    self:_detach(connection)
end

function Gateway:update(_, key, snapshot)
    return self.app_router:update(key, snapshot)
end

function Gateway:publish_batch(_, app_id, generation, key, items, slot)
    return self.app_router:publish_batch(app_id, generation, key, items, slot)
end

function Gateway:grant_app_admin(_, key, user_id, app_id)
    assert_cluster_key(self.app_router.key, key)
    return self.auth_store:grant_app_admin(user_id, app_id)
end

function Gateway:revoke_all_app_admins(_, key, app_id)
    assert_cluster_key(self.app_router.key, key)
    return self.auth_store:revoke_all_app_admins(app_id)
end

function Gateway:check_app_admin(_, key, user_id, app_id)
    assert_cluster_key(self.app_router.key, key)
    return self.auth_store:check_app_admin(user_id, app_id)
end

function Gateway:issue_test_ticket(_, key, opts)
    assert_cluster_key(self.app_router.key, key)
    return self.auth_store:issue_test_ticket(opts)
end

function Gateway:close()
    self.closing = true
    if self.listen_id then
        socket.close(self.listen_id)
        self.listen_id = nil
    end
    while true do
        local fd, timer = next(self.handshakes)
        if not fd then break end
        timer.done = true
        self.handshakes[fd] = nil
        socket.shutdown(fd)
    end
    local active_streams = {}
    for _, stream in pairs(self.http_streams) do
        active_streams[#active_streams + 1] = stream
    end
    for _, stream in ipairs(active_streams) do
        stream:abort()
    end
    -- 先原子取走在途活跃会话并立即向所有连接发 1001 关闭帧，再统一刷回持久化会话离线时间。
    local active_sessions = self.auth_store:take_active_sessions()
    while true do
        local _, connection = next(self.connections)
        if not connection then break end
        self:_close(connection, error_code.websocket_going_away, "服务正在关闭", true)
    end
    self.auth_store:flush_sessions(active_sessions)
    return true
end

return Gateway
