local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local socket = require("skynet.socket")
local websocket = require("http.websocket")
local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local Fragments = require("network.fragments")
local Frame = require("network.frame")
local Protocol = require("network.protocol")
local HttpAuth = require("http_auth")
local username = require("username")
local crypt = require("skynet.crypt")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")
local config = require("etc.cfg").agent_gateway

---@class network.Connection
---@field id string 连接 ID
---@field fd integer 底层 socket 描述符
---@field authenticated boolean 是否已完成登录并绑定到 .router
---@field username string? 所属用户名
---@field last_message_id integer 最近一次收到的请求编号
---@field write_queue function 串行写队列
---@field fragments table 分片重组缓冲
---@field timer table 登录超时状态

---@class websocket.Websocket
---@field new fun(self: websocket.Websocket): websocket.Websocket
---@field connections table<string, network.Connection> 握手完成后的活跃连接
---@field handshakes table<integer, table> 正在读取 HTTP 请求或进行 WebSocket 握手的 fd
---@field boot_id string? 本次服务实例标识
---@field version string? Gateway 版本号
---@field router integer? 本机 .router 服务地址
---@field codec network.Protocol 登录协议编解码器
---@field closing boolean 是否正在关闭
local Websocket = class()

Websocket.commands = {
    accept = true,
    send_response = true,
    close_connection = true,
}
Websocket.closing_commands = { accept = true, close_connection = true }

function Websocket:ctor()
    self.connections = {}
    self.handshakes = {}
    self.boot_id = nil
    self.version = nil
    self.router = nil
    self.codec = Protocol:new()
    self.closing = false
end

function Websocket:init()
    self.boot_id = crypt.hexencode(crypt.randomkey())
    self.codec:init("login")
    self.version = require("helper.node_version").read()
    self.router = assert(skynet.localname(".router"), "缺少网关路由服务")
end

---@param connection network.Connection
---@return boolean
function Websocket:_detach(connection)
    if self.connections[connection.id] ~= connection then
        return false
    end
    self.connections[connection.id] = nil
    connection.timer.done = true
    connection.fragments = {}
    if connection.authenticated and connection.username then
        rpc.send(self.router, "disconnect", connection.username, connection.id)
    end
    return true
end

---@param connection network.Connection
---@param code integer
---@param reason string
---@return boolean
function Websocket:_close(connection, code, reason)
    if not self:_detach(connection) then
        return false
    end
    websocket.close(connection.fd, code, reason)
    return true
end

---@param context base.CommandContext
---@param id string
---@param code integer
---@param reason string
---@return boolean
function Websocket:close_connection(context, id, code, reason)
    if context.source ~= self.router then return false end
    local connection = self.connections[id]
    return connection ~= nil and self:_close(connection, code, reason)
end

---@param connection network.Connection
---@param payload string
---@return boolean
function Websocket:_write(connection, payload)
    return connection.write_queue(function()
        if self.connections[connection.id] ~= connection then
            return false
        end
        local ok, err = pcall(Fragments.write, payload, config.socket.max_message_bytes, function(part)
            websocket.write(connection.fd, part, "binary")
        end)
        if not ok then
            log.failure("websocket", "write connection=" .. connection.id, err)
            self:_close(connection, error_code.websocket_internal_error, "业务消息发送失败")
            return false
        end
        return self.connections[connection.id] == connection
    end)
end

---@param connection network.Connection
---@param message_id integer
---@param app_id string
---@param kind integer
---@param body string
---@return boolean
function Websocket:_write_frame(connection, message_id, app_id, kind, body)
    if #body + #app_id + 6 > config.socket.max_message_bytes then
        local reason = "业务消息超过网关上限 " .. config.socket.max_message_bytes .. " 字节"
        if kind ~= Frame.response then
            self:_close(connection, 1009, reason)
            return false
        end
        kind, body = Frame.routing_error, string.char(error_code.invalid_param) .. reason
    end
    local encoded, payload = pcall(Frame.pack, kind, message_id, app_id, body)
    if not encoded then
        log.failure("websocket", "encode connection=" .. connection.id .. " app=" .. app_id, payload)
    end
    if not encoded or not self:_write(connection, payload) then
        self:_close(connection, error_code.websocket_internal_error, "服务端响应失败")
        return false
    end
    return true
end

---@param context base.CommandContext
---@param id string
---@param message_id integer
---@param app_id string
---@param kind integer
---@param body string
---@return boolean
function Websocket:send_response(context, id, message_id, app_id, kind, body)
    if context.source ~= self.router then return false end
    local connection = self.connections[id]
    if not connection then return false end
    return self:_write_frame(connection, message_id, app_id, kind, body)
end

---@param connection network.Connection
---@param message_id integer
---@param ret error_code
---@param message string
---@param app_id string?
---@param retryable boolean?
function Websocket:_fail_login(connection, message_id, ret, message, app_id, retryable)
    log.info("websocket", "login", "拒绝登录 connection=%s code=%d", connection.id, ret)
    local kind, body
    if app_id then
        kind, body = Frame.routing_error, string.char(ret) .. message
    else
        kind = Frame.response
        body = self.codec:encode_body("LoginRes", {
            ret = ret,
            error = { message = message, retryable = retryable == true or ret == error_code.call_fail },
        })
    end
    self:_write_frame(connection, message_id, app_id or "login", kind, body)
    local close_code = ret == error_code.call_fail
        and error_code.websocket_internal_error or error_code.websocket_policy_violation
    self:_close(connection, close_code, message)
end

---@param connection network.Connection
---@param message_id integer
---@param app_id string
---@param body string
function Websocket:_handle_login(connection, message_id, app_id, body)
    if app_id ~= "login" then
        self:_fail_login(connection, message_id, error_code.invalid_param, "连接尚未登录", app_id)
        return
    end
    local ok, name, args = pcall(self.codec.decode_body, self.codec, body, "Req")
    if ok and name == "LoginRegistrationStatusReq" then
        local code, result = rpc.call(".user_manager", "registration_status")
        if self.connections[connection.id] ~= connection then return end
        local response = self.codec:encode_body("LoginRegistrationStatusRes", code == error_code.succ and result or {
            ret = error_code.call_fail,
            error = { message = "暂时无法读取注册状态", retryable = true },
        })
        self:_write_frame(connection, message_id, "login", Frame.response, response)
        return
    end
    if not ok or name ~= "LoginReq" then
        self:_fail_login(connection, message_id, error_code.invalid_param, "无效登录请求")
        return
    end
    local user_name = username.normalize(args.username)
    if not user_name then
        self:_fail_login(connection, message_id, error_code.invalid_param, "用户名须为 1–32 个字符")
        return
    end
    local code, login = rpc.call(".user_manager", "login", user_name, args)
    if self.connections[connection.id] ~= connection then return end
    if code ~= error_code.succ or not login then
        self:_fail_login(connection, message_id, error_code.call_fail, "暂时无法确认用户身份")
        return
    end
    if login.ret ~= error_code.succ then
        self:_fail_login(connection, message_id, login.ret, login.error.message, nil, login.error.retryable)
        return
    end
    local identity = login.identity
    local opened, bound = rpc.call(self.router, "open", identity.username, connection.id, skynet.self(), identity, {
        session = login.session,
        permissions = login.permissions,
        expires_at = login.expires_at,
        absolute_expires_at = login.absolute_expires_at,
        persistent = login.persistent,
        agent = login.agent,
    })
    if self.connections[connection.id] ~= connection then
        if opened == error_code.succ and bound then
            rpc.send(self.router, "disconnect", identity.username, connection.id)
        end
        return
    end
    if opened ~= error_code.succ or not bound then
        rpc.send(self.router, "disconnect", identity.username, connection.id)
        self:_fail_login(connection, message_id, error_code.call_fail, "客户端上下文初始化失败")
        return
    end
    connection.authenticated = true
    connection.username = identity.username
    connection.timer.done = true
    local response = self.codec:encode_body("LoginRes", {
        ret = error_code.succ,
        identity = identity,
        gateway_version = self.version,
        max_message_bytes = config.socket.max_message_bytes,
        resume_token = login.resume_token,
    })
    self:_write_frame(connection, message_id, "login", Frame.response, response)
end

---@param connection network.Connection
---@param message string
---@param message_type string
function Websocket:_handle_message(connection, message, message_type)
    if self.connections[connection.id] ~= connection then
        return
    end
    if message_type ~= "binary" then
        log.info("websocket", "message", "拒绝非二进制消息 connection=%s", connection.id)
        self:_close(connection, error_code.websocket_unsupported_data, "仅支持二进制帧")
        return
    end
    local maximum = connection.authenticated and config.socket.max_message_bytes or Fragments.size
    local valid, packet, oversized = pcall(Fragments.receive, connection.fragments, message, maximum)
    if oversized then
        self:_close(connection, 1009, oversized)
        return
    end
    if not valid then
        log.failure("websocket", "fragment connection=" .. connection.id, packet)
        self:_close(connection, error_code.websocket_invalid_payload_data, "无效的业务消息分片")
        return
    end
    if not packet then return end
    local decoded, kind, id, app_id, body = pcall(Frame.unpack, packet)
    if not decoded then
        log.failure("websocket", "decode connection=" .. connection.id, kind)
        self:_close(connection, error_code.websocket_invalid_payload_data, "无效公共帧")
        return
    end
    if kind ~= Frame.request then
        log.info("websocket", "message", "拒绝消息方向 connection=%s name=%s", connection.id, app_id)
        self:_close(connection, error_code.websocket_policy_violation, "无效的请求消息")
        return
    end
    if id <= connection.last_message_id then
        log.info("websocket", "message", "忽略重复消息 connection=%s message_id=%d", connection.id, id)
        return
    end
    connection.last_message_id = id
    if connection.authenticated then
        local code = rpc.send(self.router, "handle_request", connection.username, connection.id, id, app_id, body)
        if code ~= error_code.succ then
            self:_close(connection, error_code.websocket_internal_error, "服务端消息处理失败")
        end
    else
        self:_handle_login(connection, id, app_id, body)
    end
end

---@param _ base.CommandContext
---@param fd integer
---@param addr string
function Websocket:accept(_, fd, addr)
    if self.handshakes[fd] then
        log.info("websocket", "accept", "重复接入 fd=%d", fd)
        return
    end
    if self.closing then
        socket.close_fd(fd)
        return
    end
    local started, start_err = socket.start(fd)
    if not started then
        log.failure("websocket", "start fd=" .. tostring(fd), start_err)
        return
    end
    -- 合并握手与登录为单条超时计时器，登录成功或连接关闭即失效。
    local timer = { fd = fd, connection = nil, done = false }
    self.handshakes[fd] = timer
    skynet.timeout(config.login_timeout_ticks, function()
        if timer.done then return end
        timer.done = true
        if self.handshakes[fd] == timer then
            self.handshakes[fd] = nil
            socket.close(fd)
        elseif timer.connection and self.connections[timer.connection.id] == timer.connection
            and not timer.connection.authenticated
        then
            log.info("websocket", "timeout", "连接登录超时 connection=%s", timer.connection.id)
            self:_close(timer.connection, error_code.websocket_policy_violation, "登录超时")
        end
    end)
    local code, url, method, header, body = httpd.read_request(sockethelper.readfunc(fd), HttpAuth.max_body_bytes)
    if timer.done or self.handshakes[fd] ~= timer or not code or self.closing then
        timer.done = true
        if self.handshakes[fd] == timer then self.handshakes[fd] = nil end
        socket.close(fd)
        return
    end
    if code ~= 200 then
        timer.done = true
        self.handshakes[fd] = nil
        pcall(httpd.write_response, sockethelper.writefunc(fd), code)
        socket.close(fd)
        return
    end
    local path = tostring(url):match("^([^?]*)")
    if HttpAuth.is_route(path) then
        timer.done = true
        self.handshakes[fd] = nil
        local ok, err = pcall(HttpAuth.handle, fd, method, path, header, body)
        if not ok then
            log.failure("websocket", "http_auth path=" .. path, err)
        end
        socket.close(fd)
        return
    end
    if path ~= config.socket.path or method ~= "GET" then
        timer.done = true
        self.handshakes[fd] = nil
        log.info("websocket", "handshake", "拒绝路径 path=%s method=%s", tostring(path), tostring(method))
        pcall(httpd.write_response, sockethelper.writefunc(fd), path == config.socket.path and 405 or 404)
        socket.close(fd)
        return
    end
    local connection = {
        id = string.format("%s:%x:%d", self.boot_id, skynet.self(), skynet.genid()),
        fd = fd,
        authenticated = false,
        username = nil,
        last_message_id = 0,
        write_queue = queue(),
        fragments = {},
        timer = timer,
    }
    timer.connection = connection
    local handle = {}
    function handle.handshake()
        if timer.done or self.closing or self.handshakes[fd] ~= timer then
            timer.done = true
            if self.handshakes[fd] == timer then self.handshakes[fd] = nil end
            websocket.close(fd, 1001, "服务正在关闭")
            return
        end
        -- 握手完成后才登记 connections，避免 websocket.accept 尚未就绪时的关闭竞态。
        self.handshakes[fd] = nil
        self.connections[connection.id] = connection
        log.info("websocket", "handshake", "connection=%s addr=%s", connection.id, addr)
    end

    function handle.message(_, message, kind)
        self:_handle_message(connection, message, kind)
    end

    function handle.close()
        self:_detach(connection)
    end

    function handle.error(_, err)
        log.failure("websocket", "socket connection=" .. connection.id, err)
        self:_detach(connection)
    end

    local accepted, ok, err = pcall(websocket.accept, fd, handle, "ws", addr, {
        upgrade = { method = method, url = url, header = header },
    })
    if not accepted or not ok then
        log.failure("websocket", "accept connection=" .. connection.id, accepted and err or ok)
    end
    timer.done = true
    if self.handshakes[fd] == timer then self.handshakes[fd] = nil end
    self:_detach(connection)
end

function Websocket:close()
    self.closing = true
    while true do
        local fd, timer = next(self.handshakes)
        if not fd then break end
        timer.done = true
        self.handshakes[fd] = nil
        socket.close(fd)
    end
    while true do
        local _, connection = next(self.connections)
        if not connection then
            return
        end
        self:_close(connection, 1001, "服务正在关闭")
    end
end

return Websocket
