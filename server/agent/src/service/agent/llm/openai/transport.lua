local skynet = require("skynet")
local socket = require("skynet.socket")
local sockethelper = require("http.sockethelper")
local internal = require("http.internal")

local Transport = {}

---@param host string
---@return boolean
local function is_ip_host(host)
    return host:find("^%d+%.%d+%.%d+%.%d+$") ~= nil or host:find(":", 1, true) ~= nil
end

---@param scheme string
---@param fd integer
---@param hostname string?
---@return table
local function make_interface(scheme, fd, hostname)
    if scheme == "http" then
        return {
            init = nil,
            close = nil,
            read = sockethelper.readfunc(fd),
            write = sockethelper.writefunc(fd),
            readall = function() return sockethelper.readall(fd) end,
        }
    end
    if scheme == "https" then
        local tls = require("http.tlshelper")
        local ssl_ctx = tls.newctx()
        local tls_ctx = tls.newtls("client", ssl_ctx, hostname)
        return {
            init = tls.init_requestfunc(fd, tls_ctx),
            close = tls.closefunc(tls_ctx),
            read = tls.readfunc(fd, tls_ctx),
            write = tls.writefunc(fd, tls_ctx),
            readall = tls.readallfunc(fd, tls_ctx),
        }
    end
    error("不支持的协议: " .. tostring(scheme))
end

---@param host string
---@param port integer
---@param remaining_ticks integer
---@param request llm.Request?
---@return integer|nil
---@return string|nil
local function connect_cancellable(host, port, remaining_ticks, request)
    if remaining_ticks <= 0 then
        return nil, "timeout"
    end
    if request and request.cancelled then
        return nil, "cancelled"
    end
    local fd, err
    local finished, aborted = false, false
    local co = coroutine.running()
    local handle = {
        close = function()
            if not finished then
                aborted = true
                skynet.wakeup(co)
            end
        end,
    }
    if request then
        request.stream = handle
    end
    skynet.fork(function()
        local opened, open_err = socket.open(host, port)
        if aborted or finished then
            if opened then pcall(socket.close, opened) end
            return
        end
        fd, err = opened, open_err
        finished = true
        skynet.wakeup(co)
    end)
    if not finished and not aborted then
        skynet.sleep(remaining_ticks)
    end
    if not finished then
        aborted = true
    end
    if request and request.stream == handle then
        request.stream = nil
    end
    if fd then
        if request and request.cancelled then
            pcall(socket.close, fd)
            return nil, "cancelled"
        end
        return fd, nil
    end
    if request and request.cancelled then
        return nil, "cancelled"
    end
    return nil, err or "timeout"
end

---在单一截止时间预算内建立可随时取消的 HTTP/HTTPS 流式连接。
---@param parsed agent.llm.openai.url.ParsedUrl
---@param method string
---@param path string
---@param headers table<string, string>
---@param body string
---@param deadline integer
---@param request llm.Request?
---@return agent.llm.openai.ResponseStream
function Transport.request_stream(parsed, method, path, headers, body, deadline, request)
    local fd, conn_err = connect_cancellable(parsed.host, parsed.port, deadline - skynet.now(), request)
    if not fd then
        error(conn_err or "connect failed", 0)
    end
    local sni = not is_ip_host(parsed.host) and parsed.host or nil
    local interface_ok, interface = pcall(make_interface, parsed.scheme, fd, sni)
    if not interface_ok then
        pcall(socket.close, fd)
        error(interface, 0)
    end
    local closed, header_done, timed_out = false, false, false
    local function close_once()
        if closed then return end
        closed = true
        pcall(socket.close, fd)
        if interface.close then
            local close_tls = interface.close
            interface.close = nil
            pcall(close_tls)
        end
    end
    local function abort_io()
        if not closed then
            pcall(socket.shutdown, fd)
        end
    end
    local phase_handle = { close = abort_io }
    if request then
        if request.cancelled then
            close_once()
            error("cancelled", 0)
        end
        request.stream = phase_handle
    end
    local left = deadline - skynet.now()
    if left <= 0 then
        if request and request.stream == phase_handle then request.stream = nil end
        close_once()
        error("timeout", 0)
    end
    skynet.timeout(left, function()
        if not header_done and not closed then
            timed_out = true
            abort_io()
        end
    end)
    local ok, statuscode, response_body, response_header = pcall(function()
        if interface.init then
            interface.init(sni)
        end
        return internal.request(interface, method, parsed.authority, path, nil, headers, body)
    end)
    header_done = true
    if request and request.stream == phase_handle then
        request.stream = nil
    end
    if not ok then
        close_once()
        if timed_out then error("timeout", 0) end
        error(statuscode, 0)
    end
    if request and request.cancelled then
        close_once()
        error("cancelled", 0)
    end
    local stream = internal.response_stream(interface, statuscode, response_body, response_header)
    stream._onclose = close_once
    return stream
end

return Transport
