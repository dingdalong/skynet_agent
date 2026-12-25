local skynet = require("skynet")
local socket = require("skynet.socket")
local dns = require("helper.dns")
local sockethelper = require("http.sockethelper")
local internal = require("http.internal")
local Run = require("agent.run")

local Transport = {}

local function is_tls_cert_error(err)
    return type(err) == "string" and err:find("[TLS_CERT_ERROR]", 1, true) ~= nil
end

---@param scheme string
---@param fd integer
---@param host string
---@param meta table?
---@return table
local function make_interface(scheme, fd, host, meta)
    local function mark_sent()
        if meta and not meta.request_sent then
            meta.request_sent = true
            meta.sent_at = skynet.now()
        end
    end
    if scheme == "http" then
        local raw_write = sockethelper.writefunc(fd)
        return {
            init = nil,
            close = nil,
            read = sockethelper.readfunc(fd),
            write = function(content)
                mark_sent()
                return raw_write(content)
            end,
            readall = function() return sockethelper.readall(fd) end,
        }
    end
    if scheme == "https" then
        local agent_tls = require("agent_tls")
        local tls_ctx = agent_tls.new_client(host)
        local raw_read = sockethelper.readfunc(fd)
        local raw_write = sockethelper.writefunc(fd)
        local read_buff = ""
        local first_read = true
        local tls_eof = false

        local function read_more()
            if tls_eof then
                error(sockethelper.socket_error("tls closed fd = " .. fd))
            end
            while true do
                local ds = ""
                if first_read then
                    first_read = false
                else
                    ds = raw_read()
                end
                local plain, eof, reply = tls_ctx:read(ds)
                if reply then
                    raw_write(reply)
                end
                if eof then
                    tls_eof = true
                end
                if #plain > 0 then
                    return plain
                end
                if tls_eof then
                    error(sockethelper.socket_error("tls closed fd = " .. fd))
                end
            end
        end

        return {
            init = function()
                local out = tls_ctx:handshake()
                if out then
                    raw_write(out)
                end
                while not tls_ctx:finished() do
                    local incoming = raw_read()
                    local reply = tls_ctx:handshake(incoming)
                    if reply then
                        raw_write(reply)
                    end
                end
            end,
            close = function()
                tls_ctx:close()
            end,
            read = function(sz)
                if not sz then
                    if #read_buff > 0 then
                        local out = read_buff
                        read_buff = ""
                        return out
                    end
                    return read_more()
                end
                while #read_buff < sz do
                    read_buff = read_buff .. read_more()
                end
                local out = read_buff:sub(1, sz)
                read_buff = read_buff:sub(sz + 1)
                return out
            end,
            write = function(content)
                mark_sent()
                local encrypted = tls_ctx:write(content)
                if #encrypted > 0 then
                    return raw_write(encrypted)
                end
            end,
            readall = function()
                local chunks = {}
                if #read_buff > 0 then
                    chunks[#chunks + 1] = read_buff
                    read_buff = ""
                end
                if not tls_eof then
                    if first_read then
                        first_read = false
                        local plain, eof, reply = tls_ctx:read("")
                        if reply then
                            raw_write(reply)
                        end
                        if #plain > 0 then
                            chunks[#chunks + 1] = plain
                        end
                        if eof then
                            tls_eof = true
                        end
                    end
                    if not tls_eof then
                        local ds = sockethelper.readall(fd)
                        if ds and #ds > 0 then
                            local plain = tls_ctx:read(ds)
                            if #plain > 0 then
                                chunks[#chunks + 1] = plain
                            end
                        end
                        tls_eof = true
                    end
                end
                return table.concat(chunks)
            end,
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
        return nil, Run.error("llm_connect_failed", "TCP 建连超时")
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
        local ip, resolve_err = dns.resolve(host, { timeout_ticks = remaining_ticks })
        if aborted or finished then
            return
        end
        if not ip then
            err = Run.error("llm_dns_error", "DNS 解析失败: " .. tostring(resolve_err or host))
            finished = true
            skynet.wakeup(co)
            return
        end
        local opened, open_err = socket.open(ip, port)
        if aborted or finished then
            if opened then pcall(socket.close, opened) end
            return
        end
        fd = opened
        if not opened then
            err = Run.error("llm_connect_failed", "TCP 建连失败: " .. tostring(open_err or "connect failed"))
        end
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
    return nil, err or Run.error("llm_connect_failed", "TCP 建连超时")
end

---在单一截止时间预算内建立可随时取消的 HTTP/HTTPS 流式连接。
---@param parsed agent.llm.openai.url.ParsedUrl
---@param method string
---@param path string
---@param headers table<string, string>
---@param body string
---@param deadline integer
---@param request llm.Request?
---@param meta table?
---@return agent.llm.openai.ResponseStream
function Transport.request_stream(parsed, method, path, headers, body, deadline, request, meta)
    local fd, conn_err = connect_cancellable(parsed.host, parsed.port, deadline - skynet.now(), request)
    if not fd then
        error(conn_err or Run.error("llm_connect_failed", "TCP 建连失败"), 0)
    end
    local interface_ok, interface = pcall(make_interface, parsed.scheme, fd, parsed.host, meta)
    if not interface_ok then
        pcall(socket.close, fd)
        if is_tls_cert_error(interface) then
            error(Run.error("llm_tls_cert_error", tostring(interface)), 0)
        end
        error(Run.error("llm_connect_failed", tostring(interface)), 0)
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
        error(Run.error("llm_connect_failed", "连接建立超时"), 0)
    end
    skynet.timeout(left, function()
        if not header_done and not closed then
            timed_out = true
            abort_io()
        end
    end)
    local tls_done = interface.init == nil
    local ok, statuscode, response_body, response_header = pcall(function()
        if interface.init then
            interface.init()
            tls_done = true
        end
        return internal.request(interface, method, parsed.authority, path, nil, headers, body)
    end)
    header_done = true
    if request and request.stream == phase_handle then
        request.stream = nil
    end
    if not ok then
        close_once()
        if request and request.cancelled then
            error("cancelled", 0)
        end
        if is_tls_cert_error(statuscode) then
            error(Run.error("llm_tls_cert_error", tostring(statuscode)), 0)
        end
        -- TLS 握手未完成或请求体尚未写出前的任何断网/超时均属未发包网络问题，不计入发包后超时。
        if not tls_done or (meta and not meta.request_sent) then
            error(Run.error("llm_connect_failed", timed_out and "TLS 握手超时" or tostring(statuscode)), 0)
        end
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
