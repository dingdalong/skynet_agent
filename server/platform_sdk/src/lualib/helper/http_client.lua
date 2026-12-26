local cjson = require("cjson")

local HttpClient = {}

HttpClient.DEFAULT_TIMEOUT_MS = 15000
HttpClient.DEFAULT_MAX_RESPONSE_BYTES = 4 * 1024 * 1024

local json_decode = cjson.new()
json_decode.decode_array_with_array_mt(true)

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(input)
    local out = {}
    local len = #input
    for i = 1, len, 3 do
        local b1, b2, b3 = input:byte(i, i + 2)
        local n = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local c1 = math.floor(n / 262144) % 64 + 1
        local c2 = math.floor(n / 4096) % 64 + 1
        local c3 = math.floor(n / 64) % 64 + 1
        local c4 = n % 64 + 1
        out[#out + 1] = B64_CHARS:sub(c1, c1)
            .. B64_CHARS:sub(c2, c2)
            .. (b2 and B64_CHARS:sub(c3, c3) or "=")
            .. (b3 and B64_CHARS:sub(c4, c4) or "=")
    end
    return table.concat(out)
end

---编码 HTTP Basic 认证请求头值。
---@param username string
---@param password string
---@return string
function HttpClient.basic_auth(username, password)
    assert(type(username) == "string" and username ~= "", "Basic Auth 用户名无效")
    assert(type(password) == "string", "Basic Auth 密码无效")
    return "Basic " .. base64_encode(username .. ":" .. password)
end

---解析 HTTP/HTTPS URL 为结构化连接参数（禁止含控制字符或空白）。
---@param raw_url string
---@return { scheme: string, host: string, port: integer, authority: string, path: string }
function HttpClient.parse_url(raw_url)
    assert(type(raw_url) == "string" and raw_url ~= "" and not raw_url:find("[%s%c]"), "URL 格式无效")
    local scheme, rest = raw_url:match("^(https?)://(.+)$")
    assert(scheme and rest and rest ~= "", "仅支持 http:// 或 https:// URL")
    local authority, path = rest:match("^([^/?#]+)(.*)$")
    assert(authority and authority ~= "", "URL 缺少主机地址")
    assert(not authority:find("@", 1, true), "URL 禁止内嵌认证信息，请通过请求头传递凭据")
    if path == "" then
        path = "/"
    elseif path:sub(1, 1) == "?" then
        path = "/" .. path
    end
    -- 剥离 fragment
    path = path:gsub("#.*$", "")

    local default_port = scheme == "https" and 443 or 80
    local host, raw_port = authority:match("^(%[[%x:]+%]):(%d+)$")
    if not host then
        if authority:sub(1, 1) == "[" then
            host = authority:match("^(%[[%x:]+%])$")
        else
            host, raw_port = authority:match("^([^:]+):(%d+)$")
            if not host then
                host = authority:match("^([^:]+)$")
            end
        end
    end
    assert(host and host ~= "", "URL 主机名无效")
    local port = raw_port and math.tointeger(raw_port) or default_port
    assert(port and port >= 1 and port <= 65535, "URL 端口无效")
    return {
        scheme = scheme,
        host = host,
        port = port,
        authority = authority,
        path = path,
    }
end

---@param sockethelper table
---@param scheme string
---@param fd integer
---@param host string
---@param ca_file string?
---@return table
local function make_interface(sockethelper, scheme, fd, host, ca_file)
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
        local agent_tls = require("agent_tls")
        local tls_ctx = agent_tls.new_client(host, ca_file)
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

---@param skynet table
---@param socket table
---@param dns table
---@param host string
---@param port integer
---@param timeout_ticks integer
---@return integer?
---@return string?
local function connect_with_timeout(skynet, socket, dns, host, port, timeout_ticks)
    if timeout_ticks <= 0 then
        return nil, "TCP 建连超时"
    end
    local bare_host = host:match("^%[(.*)%]$") or host
    local fd, err
    local finished, aborted = false, false
    local co = coroutine.running()
    skynet.fork(function()
        local ip, resolve_err = dns.resolve(bare_host, { timeout_ticks = timeout_ticks })
        if aborted or finished then return end
        if not ip then
            err = "DNS 解析失败: " .. tostring(resolve_err or bare_host)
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
            err = "TCP 建连失败: " .. tostring(open_err or "connect failed")
        end
        finished = true
        skynet.wakeup(co)
    end)
    if not finished then
        skynet.sleep(timeout_ticks)
    end
    if not finished then
        aborted = true
    end
    if fd then
        return fd, nil
    end
    return nil, err or "TCP 建连超时"
end

---@param internal table
---@param interface table
---@param status integer
---@param initial_body string
---@param headers table
---@param max_bytes integer
---@return string
local function read_bounded_body(internal, interface, status, initial_body, headers, max_bytes)
    local stream = internal.response_stream(interface, status, initial_body, headers)
    local chunks = {}
    local total = 0
    while stream.connected do
        local chunk = stream:padding()
        if type(chunk) == "string" and #chunk > 0 then
            total = total + #chunk
            assert(total <= max_bytes, "HTTP 响应体超出上限")
            chunks[#chunks + 1] = chunk
        end
    end
    return table.concat(chunks)
end

---发送单次 HTTP/HTTPS 请求（HTTPS 始终严格校验服务端证书与主机名）。
---@param opts { method: string, url: string, headers?: table<string, string>, body?: string, timeout_ms?: integer, ca_file?: string, max_response_bytes?: integer }
---@return boolean ok
---@return { status: integer, headers: table<string, any>, body: string }|string result
function HttpClient.request(opts)
    assert(type(opts) == "table", "HTTP 请求参数必须是 table")
    local method = assert(type(opts.method) == "string" and opts.method ~= "" and opts.method:upper(), "缺少 HTTP 方法")
    local parsed = HttpClient.parse_url(opts.url)
    local timeout_ms = math.tointeger(opts.timeout_ms) or HttpClient.DEFAULT_TIMEOUT_MS
    assert(timeout_ms >= 100 and timeout_ms <= 300000, "HTTP 超时必须在 100ms 到 300000ms 之间")
    local max_bytes = math.tointeger(opts.max_response_bytes) or HttpClient.DEFAULT_MAX_RESPONSE_BYTES
    assert(max_bytes >= 1024 and max_bytes <= 32 * 1024 * 1024, "HTTP 响应上限无效")

    local skynet = require("skynet")
    local socket = require("skynet.socket")
    local dns = require("helper.dns")
    local sockethelper = require("http.sockethelper")
    local internal = require("http.internal")

    local deadline = skynet.now() + math.max(10, math.ceil(timeout_ms / 10))
    local fd, conn_err = connect_with_timeout(skynet, socket, dns, parsed.host, parsed.port, deadline - skynet.now())
    if not fd then
        return false, conn_err or "TCP 建连失败"
    end

    local ok_iface, interface = pcall(make_interface, sockethelper, parsed.scheme, fd, parsed.host, opts.ca_file)
    if not ok_iface then
        pcall(socket.close, fd)
        return false, tostring(interface)
    end

    local closed, done, timed_out = false, false, false
    local function close_once()
        if closed then return end
        closed = true
        pcall(socket.close, fd)
        if interface.close then
            local fn = interface.close
            interface.close = nil
            pcall(fn)
        end
    end
    local left = deadline - skynet.now()
    if left <= 0 then
        close_once()
        return false, "HTTP 请求超时"
    end
    skynet.timeout(left, function()
        if not done and not closed then
            timed_out = true
            pcall(socket.shutdown, fd)
        end
    end)

    local req_headers = {
        Host = parsed.authority,
        Connection = "close",
    }
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do
            req_headers[k] = v
        end
    end

    local ok_req, status_or_err, resp_body, resp_headers = pcall(function()
        if interface.init then
            interface.init()
        end
        local code, init_body, headers = internal.request(
            interface, method, parsed.authority, parsed.path, nil, req_headers, opts.body
        )
        local body = ""
        if method ~= "HEAD" then
            body = read_bounded_body(internal, interface, code, init_body, headers, max_bytes)
        end
        return code, body, headers
    end)
    done = true
    close_once()

    if not ok_req then
        if timed_out then
            return false, "HTTP 请求超时"
        end
        return false, tostring(status_or_err)
    end
    return true, {
        status = status_or_err,
        headers = resp_headers or {},
        body = resp_body or "",
    }
end

---发送 JSON HTTP/HTTPS 请求并解析非空响应体。
---@param opts { method: string, url: string, headers?: table<string, string>, json?: any, body?: string, timeout_ms?: integer, ca_file?: string, max_response_bytes?: integer }
---@return boolean ok
---@return { status: integer, headers: table<string, any>, body: string, json?: any }|string result
function HttpClient.request_json(opts)
    local req = {}
    for k, v in pairs(opts) do
        req[k] = v
    end
    local headers = {}
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do
            headers[k] = v
        end
    end
    headers.Accept = headers.Accept or "application/json"
    if opts.json ~= nil then
        req.body = cjson.encode(opts.json)
        headers["Content-Type"] = headers["Content-Type"] or "application/json"
    end
    req.headers = headers

    local ok, res = HttpClient.request(req)
    if not ok then
        return false, res
    end
    if type(res.body) == "string" and res.body:match("%S") then
        local ok_dec, decoded = pcall(json_decode.decode, res.body)
        if ok_dec then
            res.json = decoded
        end
    end
    return true, res
end

return HttpClient
