local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local socket = require("skynet.socket")
local websocket = require("http.websocket")
local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local cjson = require("cjson")
local Fragments = require("network.fragments")
local Frame = require("network.frame")
local crypt = require("skynet.crypt")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")
local config = require("etc.cfg").agent_gateway

local COOKIE_NAME = "skynet_session"
local MAX_AUTH_BODY_BYTES = 8192
local AUTH_ROUTES = {
    ["/auth/login"] = "login",
    ["/auth/register"] = "register",
    ["/auth/resume"] = "resume",
    ["/auth/logout"] = "logout",
}

local function extract_cookie(cookie_header, name)
    if type(cookie_header) ~= "string" then return nil end
    for part in cookie_header:gmatch("[^;]+") do
        local key, value = part:match("^%s*([^=%s]+)%s*=%s*(.-)%s*$")
        if key == name then return value end
    end
    return nil
end

local function is_secure_request(header)
    local proto = header and header["x-forwarded-proto"]
    if type(proto) ~= "string" then return false end
    local first = proto:match("^%s*([^,%s]+)")
    return first ~= nil and first:lower() == "https"
end

local function build_cookie(value, max_age, secure)
    local parts = {
        COOKIE_NAME .. "=" .. (value or ""),
        "Path=/auth/",
        "HttpOnly",
        "SameSite=Strict",
    }
    if max_age ~= nil then
        parts[#parts + 1] = "Max-Age=" .. tostring(max_age)
    end
    if secure then
        parts[#parts + 1] = "Secure"
    end
    return table.concat(parts, "; ")
end

local function write_json(fd, status, payload, set_cookie)
    local headers = {
        ["content-type"] = "application/json; charset=utf-8",
        ["cache-control"] = "no-store",
        ["pragma"] = "no-cache",
        ["connection"] = "close",
    }
    if set_cookie then
        headers["set-cookie"] = set_cookie
    end
    httpd.write_response(sockethelper.writefunc(fd), status, cjson.encode(payload), headers)
end

---@class network.Connection
---@field id string
---@field fd integer
---@field logind integer
---@field client_address integer?
---@field last_message_id integer
---@field write_queue function
---@field fragments table

---@class websocket.Websocket
---@field new fun(self: websocket.Websocket): websocket.Websocket
---@field connections table<string, network.Connection>
---@field fds table<integer, string>
---@field handshakes table<integer, table>
---@field boot_id string?
---@field closing boolean
local Websocket = class()

Websocket.commands = {
    accept = "accept",
    bind_client = "bind_client",
    send_response = "send_response",
    close_connection = "close_connection",
}
Websocket.closing_commands = { accept = true, close_connection = true }

function Websocket:ctor()
    self.connections = {}
    self.fds = {}
    self.handshakes = {}
    self.boot_id = nil
    self.closing = false
end

function Websocket:init()
    self.boot_id = crypt.hexencode(crypt.randomkey())
end

---@param connection network.Connection
---@return boolean
function Websocket:_detach(connection)
    if self.connections[connection.id] ~= connection then
        return false
    end
    self.connections[connection.id] = nil
    self.fds[connection.fd] = nil
    connection.fragments = {}
    if connection.client_address then
        rpc.send(connection.client_address, "disconnect", connection.id)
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
    -- 握手前 websocket.accept 可能还没有登记连接。
    if websocket.is_close(connection.fd) then
        socket.close(connection.fd)
    else
        websocket.close(connection.fd, code, reason)
    end
    return true
end

---@param _ base.CommandContext
---@param id string
---@param code integer
---@param reason string
---@return boolean
function Websocket:close_connection(_, id, code, reason)
    local connection = self.connections[id]
    return connection ~= nil and self:_close(connection, code, reason)
end

---@param _ base.CommandContext
---@param id string
---@param client_address integer
---@return boolean
function Websocket:bind_client(_, id, client_address)
    local connection = self.connections[id]
    if not connection or math.type(client_address) ~= "integer" or client_address <= 0 then
        return false
    end
    if connection.client_address and connection.client_address ~= client_address then
        log.info("websocket", "bind_client", "绑定冲突 connection=%s client_address=%s", id, client_address)
        return false
    end
    connection.client_address = client_address
    return true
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

---@param context base.CommandContext
---@param id string
---@param message_id integer
---@param app_id string
---@param kind integer
---@param body string
---@return boolean
function Websocket:send_response(context, id, message_id, app_id, kind, body)
    local connection = self.connections[id]
    if not connection then
        return false
    end
    if context.source ~= connection.client_address and context.source ~= connection.logind then return false end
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
        log.failure("websocket", "encode connection=" .. id .. " app=" .. app_id, payload)
    end
    if not encoded or not self:_write(connection, payload) then
        self:_close(connection, error_code.websocket_internal_error, "服务端响应失败")
        return false
    end
    return true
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
    local maximum = connection.client_address and config.socket.max_message_bytes or Fragments.size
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
    local code, handled
    if connection.client_address then
        code = rpc.send(connection.client_address, "handle_request", connection.id, id, app_id, body)
        handled = true
    else
        -- 只暂停本连接的读协程；logind 回调本服务时仍可执行绑定和写响应。
        code, handled = rpc.call(connection.logind, "handle_request", connection.id, id, app_id, body)
    end
    if code ~= error_code.succ or handled ~= true then
        self:_close(connection, error_code.websocket_internal_error, "服务端消息处理失败")
    end
end

---@param fd integer
---@param method string
---@param path string
---@param header table<string, string>
---@param body string
function Websocket:_handle_auth_http(fd, method, path, header, body)
    local action = AUTH_ROUTES[path]
    if method ~= "POST" then
        write_json(fd, 405, { ok = false, state = "rejected", message = "仅支持 POST 请求" })
        return
    end
    if header["x-skynet-auth"] ~= "1" then
        write_json(fd, 403, { ok = false, state = "rejected", message = "缺少认证请求头" })
        return
    end
    local fetch_site = header["sec-fetch-site"]
    if fetch_site and fetch_site ~= "same-origin" and fetch_site ~= "none" then
        write_json(fd, 403, { ok = false, state = "rejected", message = "拒绝跨站认证请求" })
        return
    end
    local secure = is_secure_request(header)
    local cookie_token = extract_cookie(header["cookie"], COOKIE_NAME)
    if action == "resume" then
        if not cookie_token or cookie_token == "" then
            write_json(fd, 200, { ok = false, state = "none" })
            return
        end
        local code, result = rpc.call_timeout(180, ".user_manager", "http_auth", "resume", { token = cookie_token })
        if code ~= error_code.succ or not result then
            write_json(fd, 200, {
                ok = false,
                state = "unavailable",
                retryable = true,
                message = "暂时无法确认登录状态",
            })
            return
        end
        if result.ret ~= error_code.succ then
            local retryable = result.error and result.error.retryable == true
            local clear_cookie = not retryable and build_cookie("", 0, secure) or nil
            write_json(fd, 200, {
                ok = false,
                state = retryable and "unavailable" or "rejected",
                retryable = retryable,
                message = result.error and result.error.message or "登录会话已过期，请重新登录",
            }, clear_cookie)
            return
        end
        local set_cookie = build_cookie(result.cookie_token, result.persistent and result.max_age or nil, secure)
        write_json(fd, 200, {
            ok = true,
            username = result.identity.username,
            user_id = result.identity.user_id,
            ticket = result.ticket,
        }, set_cookie)
        return
    end
    if action == "logout" then
        local code, result = rpc.call_timeout(180, ".user_manager", "http_auth", "logout", { token = cookie_token })
        if code ~= error_code.succ or not result or result.ret ~= error_code.succ then
            write_json(fd, 503, { ok = false, state = "unavailable", retryable = true, message = "退出未确认，请重试" })
            return
        end
        write_json(fd, 200, { ok = true }, build_cookie("", 0, secure))
        return
    end
    local ok, parsed = pcall(cjson.decode, body or "")
    if not ok or type(parsed) ~= "table" then
        write_json(fd, 400, { ok = false, state = "rejected", message = "请求格式无效" })
        return
    end
    local code, result = rpc.call_timeout(180, ".user_manager", "http_auth", action, parsed)
    if code ~= error_code.succ or not result then
        write_json(fd, 200, {
            ok = false,
            state = "unavailable",
            retryable = true,
            message = "暂时无法确认用户身份",
        })
        return
    end
    if result.ret ~= error_code.succ then
        local retryable = result.error and result.error.retryable == true
        write_json(fd, 200, {
            ok = false,
            state = retryable and "unavailable" or "rejected",
            retryable = retryable,
            message = result.error and result.error.message or "账号操作未完成",
        })
        return
    end
    local set_cookie = build_cookie(result.cookie_token, result.persistent and result.max_age or nil, secure)
    write_json(fd, 200, {
        ok = true,
        username = result.identity.username,
        user_id = result.identity.user_id,
        ticket = result.ticket,
    }, set_cookie)
end

---@param _ base.CommandContext
---@param fd integer
---@param addr string
---@param logind_address integer
function Websocket:accept(_, fd, addr, logind_address)
    if self.fds[fd] or self.handshakes[fd] then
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
    local token = {}
    self.handshakes[fd] = token
    skynet.timeout(config.login_timeout_ticks, function()
        if self.handshakes[fd] == token then
            self.handshakes[fd] = nil
            socket.close(fd)
        end
    end)
    local code, url, method, header, body = httpd.read_request(sockethelper.readfunc(fd), MAX_AUTH_BODY_BYTES)
    local alive = self.handshakes[fd] == token
    self.handshakes[fd] = nil
    if not alive or not code or self.closing then
        socket.close(fd)
        return
    end
    if code ~= 200 then
        pcall(httpd.write_response, sockethelper.writefunc(fd), code)
        socket.close(fd)
        return
    end
    local path = tostring(url):match("^([^?]*)")
    if AUTH_ROUTES[path] then
        local ok, err = pcall(self._handle_auth_http, self, fd, method, path, header, body)
        if not ok then
            log.failure("websocket", "http_auth path=" .. path, err)
        end
        socket.close(fd)
        return
    end
    if path ~= config.socket.path or method ~= "GET" then
        log.info("websocket", "handshake", "拒绝路径 path=%s method=%s", tostring(path), tostring(method))
        pcall(httpd.write_response, sockethelper.writefunc(fd), path == config.socket.path and 405 or 404)
        socket.close(fd)
        return
    end
    local connection = {
        id = string.format("%s:%x:%d", self.boot_id, skynet.self(), skynet.genid()),
        fd = fd,
        logind = logind_address,
        last_message_id = 0,
        write_queue = queue(),
        fragments = {},
    }
    self.connections[connection.id] = connection
    self.fds[fd] = connection.id
    skynet.timeout(config.login_timeout_ticks, function()
        if self.connections[connection.id] == connection and not connection.client_address then
            log.info("websocket", "timeout", "连接登录超时 connection=%s", connection.id)
            self:_close(connection, error_code.websocket_policy_violation, "登录超时")
        end
    end)
    local handle = {}
    function handle.handshake(_, _, _)
        if self.connections[connection.id] ~= connection then
            return
        end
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
    self:_detach(connection)
end

function Websocket:close()
    self.closing = true
    while true do
        local fd = next(self.handshakes)
        if not fd then break end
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
