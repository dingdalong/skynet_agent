local class = require("class")
local skynet = require("skynet")
local socket = require("skynet.socket")
local cjson = require("cjson")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")
local Frame = require("network.frame")
local HttpAuth = require("gateway.http_auth")

local MAX_GLOBAL_STREAMS = 32
local MAX_USER_STREAMS = 4
local MAX_UPLOAD_BYTES = 64 * 1024 * 1024
local CHUNK_BYTES = 256 * 1024
local RPC_TIMEOUT_TICKS = 3000
local ABORT_TIMEOUT_TICKS = 500
local UPLOAD_IDLE_TIMEOUT_TICKS = 3000
local DRAIN_IDLE_TIMEOUT_TICKS = 500
local BACKPRESSURE_PAUSE_KB = 2048
local BACKPRESSURE_STALL_TICKS = 3000
local BACKPRESSURE_CHECK_INTERVAL_TICKS = 500
local MAX_FORWARDED_HEADER_BYTES = 1024
local MAX_RESPONSE_HEADER_BYTES = 4096

local ALLOWED_METHODS = {
    GET = true,
    POST = true,
    PUT = true,
    DELETE = true,
}

local FORWARDED_REQUEST_HEADERS = {
    ["content-type"] = true,
    ["accept"] = true,
    ["if-none-match"] = true,
    ["if-modified-since"] = true,
}

local ALLOWED_RESPONSE_HEADERS = {
    ["content-type"] = true,
    ["content-disposition"] = true,
    ["cache-control"] = true,
    ["etag"] = true,
    ["last-modified"] = true,
}

local STATUS_TEXT = {
    [200] = "OK",
    [201] = "Created",
    [204] = "No Content",
    [400] = "Bad Request",
    [401] = "Unauthorized",
    [403] = "Forbidden",
    [404] = "Not Found",
    [405] = "Method Not Allowed",
    [408] = "Request Timeout",
    [409] = "Conflict",
    [411] = "Length Required",
    [413] = "Payload Too Large",
    [415] = "Unsupported Media Type",
    [429] = "Too Many Requests",
    [500] = "Internal Server Error",
    [502] = "Bad Gateway",
    [503] = "Service Unavailable",
    [504] = "Gateway Timeout",
}

local HttpApp = {
    max_global_streams = MAX_GLOBAL_STREAMS,
    max_user_streams = MAX_USER_STREAMS,
    max_upload_bytes = MAX_UPLOAD_BYTES,
    chunk_bytes = CHUNK_BYTES,
    backpressure_pause_kb = BACKPRESSURE_PAUSE_KB,
    backpressure_stall_ticks = BACKPRESSURE_STALL_TICKS,
    backpressure_check_interval_ticks = BACKPRESSURE_CHECK_INTERVAL_TICKS,
    upload_idle_timeout_ticks = UPLOAD_IDLE_TIMEOUT_TICKS,
    drain_idle_timeout_ticks = DRAIN_IDLE_TIMEOUT_TICKS,
}

---@param path string?
---@return boolean
function HttpApp.is_route(path)
    return type(path) == "string" and path:sub(1, 6) == "/apps/"
end

---@param fd integer
---@param data string
---@return boolean
local function write_raw(fd, data)
    if data == "" then return true end
    local ok, written = pcall(socket.write, fd, data)
    return ok and written ~= false
end

---@param headers table?
---@param lines string[]
local function append_safe_headers(headers, lines)
    local seen = {}
    if type(headers) == "table" then
        for raw_name, raw_value in pairs(headers) do
            if type(raw_name) == "string" and raw_name:match("^[A-Za-z0-9%-]+$") then
                local lower = raw_name:lower()
                if ALLOWED_RESPONSE_HEADERS[lower] and not seen[lower]
                    and type(raw_value) == "string"
                    and #raw_value <= MAX_RESPONSE_HEADER_BYTES
                    and not raw_value:find("[%z\r\n]") then
                    seen[lower] = true
                    lines[#lines + 1] = lower .. ": " .. raw_value .. "\r\n"
                end
            end
        end
    end
    if not seen["cache-control"] then
        lines[#lines + 1] = "cache-control: private, no-store\r\n"
    end
    lines[#lines + 1] = "x-content-type-options: nosniff\r\n"
    lines[#lines + 1] = "content-security-policy: sandbox\r\n"
    lines[#lines + 1] = "x-frame-options: DENY\r\n"
    lines[#lines + 1] = "referrer-policy: no-referrer\r\n"
end

---@param status integer
---@return integer
local function normalize_status(status)
    local code = math.tointeger(status)
    if not code or code < 200 or code > 599 then
        return 500
    end
    return code
end

---手写固定长度 HTTP/1.1 响应（绕开 httpd.write_response 对流函数强加 chunked 的限制）。
---@param fd integer
---@param status integer
---@param headers table?
---@param body string?
---@return boolean
local function write_full_response(fd, status, headers, body)
    local code = normalize_status(status)
    local payload = type(body) == "string" and body or ""
    local lines = {
        string.format("HTTP/1.1 %03d %s\r\n", code, STATUS_TEXT[code] or "Unknown"),
    }
    append_safe_headers(headers, lines)
    lines[#lines + 1] = string.format("content-length: %d\r\n", #payload)
    lines[#lines + 1] = "connection: close\r\n\r\n"
    if not write_raw(fd, table.concat(lines)) then
        return false
    end
    if #payload > 0 then
        return write_raw(fd, payload)
    end
    return true
end

---@param fd integer
---@param status integer
---@param message string
local function write_json_error(fd, status, message)
    write_full_response(fd, status, {
        ["content-type"] = "application/json; charset=utf-8",
        ["cache-control"] = "no-store",
    }, cjson.encode({ error = message }))
end

---@param header table<string, any>
---@return table<string, string>
local function pick_forwarded_headers(header)
    local forwarded = {}
    for name in pairs(FORWARDED_REQUEST_HEADERS) do
        local value = header[name]
        if type(value) == "string" and #value <= MAX_FORWARDED_HEADER_BYTES and not value:find("[\r\n]") then
            forwarded[name] = value
        end
    end
    return forwarded
end

---@param method string
---@param header table<string, any>
---@param buffered string
---@return integer? content_length
---@return integer? err_status
---@return string? err_message
local function parse_body_length(method, header, buffered)
    local transfer_encoding = header["transfer-encoding"]
    if transfer_encoding ~= nil then
        if type(transfer_encoding) ~= "string" or transfer_encoding:lower() ~= "identity" then
            return nil, 411, "不支持分块上传，请提供明确的 Content-Length"
        end
    end
    local raw_length = header["content-length"]
    if raw_length ~= nil then
        if type(raw_length) ~= "string" or not raw_length:match("^%d+$") then
            return nil, 400, "无效的 Content-Length 请求头"
        end
        local length = math.tointeger(raw_length)
        if not length or length < 0 then
            return nil, 400, "无效的 Content-Length 请求头"
        end
        if length > HttpApp.max_upload_bytes then
            return nil, 413, "上传数据超过 64 MiB 上限"
        end
        return length
    end
    if method == "POST" or method == "PUT" then
        return nil, 411, "上传请求必须提供 Content-Length"
    end
    if type(buffered) == "string" and #buffered > 0 then
        return nil, 400, "无效的请求体"
    end
    return 0
end

---@param stream table
local function close_fd_once(stream)
    if stream.fd_closing then return end
    stream.fd_closing = true
    pcall(socket.close, stream.fd)
end

---@param timer table?
local function cancel_timer(timer)
    if timer then
        timer.cancelled = true
    end
end

---@param stream table
local function wake_backpressure(stream)
    local co = stream.wait_co
    if co then
        stream.wait_co = nil
        skynet.wakeup(co)
    end
end

---@param stream gateway.HttpStream
local function abort_stream_local(stream)
    stream.aborted = true
    stream.force_close = true
    cancel_timer(stream.idle_timer)
    cancel_timer(stream.stall_timer)
    stream.idle_timer = nil
    stream.stall_timer = nil
    wake_backpressure(stream)
    -- 使用非让出 socket.shutdown（force_close）立即释放发送缓冲并唤醒阻塞读，避免阻塞 close_session_connections。
    if not stream.fd_shutdown then
        stream.fd_shutdown = true
        pcall(socket.shutdown, stream.fd)
    end
end

---@class gateway.HttpStream
---@field new fun(self: gateway.HttpStream, id: string, fd: integer, username: string, session_id: string): gateway.HttpStream
---@field id string
---@field fd integer
---@field username string
---@field session_id string
---@field aborted boolean
---@field closed boolean
---@field fd_closing boolean
---@field force_close boolean
---@field fd_shutdown boolean
---@field remote_opened boolean
---@field wait_co thread?
---@field idle_timer table?
---@field stall_timer table?
local HttpStream = class()

function HttpStream:ctor(id, fd, username, session_id)
    self.id = id
    self.fd = fd
    self.username = username
    self.session_id = session_id
    self.aborted = false
    self.closed = false
    self.fd_closing = false
    self.force_close = false
    self.fd_shutdown = false
    self.remote_opened = false
    self.wait_co = nil
    self.idle_timer = nil
    self.stall_timer = nil
end

function HttpStream:abort()
    abort_stream_local(self)
end

HttpApp.Stream = HttpStream

---@param fd integer
---@return integer? write_bytes
---@return integer? wbuffer_bytes
local function query_socket_write_state(fd)
    local ok, stats = pcall(socket.netstat)
    if not ok or type(stats) ~= "table" then
        return nil, nil
    end
    for _, info in ipairs(stats) do
        if info.id == fd then
            return math.tointeger(info.write) or 0, math.tointeger(info.wbuffer) or 0
        end
    end
    return nil, nil
end

---在已鉴权且已占并发名额的写请求被应用提前拒收并写出错误响应后，
---按单次读 5s 空闲超时排空剩余请求体至剩余 Content-Length 或对端主动关连（EOF），
---避免尚未读完即关连触发内核 TCP RST 导致客户端丢失 413/409/400 JSON 错误体。
---@param gateway gateway.Gateway
---@param stream table
---@param remaining integer
---@param readbytes fun(sz?: integer): string
local function drain_remaining_body(gateway, stream, remaining, readbytes)
    local left = remaining
    while left > 0 do
        if stream.aborted or stream.closed or stream.fd_closing or gateway.closing then
            return
        end
        local idle_timer = { cancelled = false }
        stream.idle_timer = idle_timer
        skynet.timeout(HttpApp.drain_idle_timeout_ticks, function()
            if idle_timer.cancelled or stream.aborted or stream.closed or stream.fd_closing then return end
            -- 使用 socket.close（而非 socket.shutdown）唤醒阻塞读并保留已入队的错误响应写缓冲。
            close_fd_once(stream)
        end)
        local ok_read, chunk = pcall(readbytes)
        idle_timer.cancelled = true
        if stream.idle_timer == idle_timer then
            stream.idle_timer = nil
        end
        if stream.aborted or stream.closed or stream.fd_closing or gateway.closing then
            return
        end
        if not ok_read or type(chunk) ~= "string" or #chunk == 0 then
            return
        end
        left = left - #chunk
    end
end

---@param gateway gateway.Gateway
---@param stream table
---@param target table
---@param content_length integer
---@param buffered string
---@param readbytes fun(sz?: integer): string
---@return table? download_meta
local function run_upload(gateway, stream, target, content_length, buffered, readbytes)
    local fd = stream.fd
    local remaining = content_length
    local pending = buffered or ""
    while remaining > 0 do
        if stream.aborted or gateway.closing then
            return nil
        end
        local target_size = math.min(HttpApp.chunk_bytes, remaining)
        if #pending < target_size then
            local parts = {}
            local total = 0
            if #pending > 0 then
                parts[1] = pending
                total = #pending
                pending = ""
            end
            while total < target_size do
                if stream.aborted or gateway.closing then
                    return nil
                end
                local idle_timer = { cancelled = false }
                stream.idle_timer = idle_timer
                skynet.timeout(HttpApp.upload_idle_timeout_ticks, function()
                    if idle_timer.cancelled or stream.aborted or stream.closed then return end
                    abort_stream_local(stream)
                end)
                local ok_read, chunk = pcall(readbytes)
                idle_timer.cancelled = true
                if stream.idle_timer == idle_timer then
                    stream.idle_timer = nil
                end
                if not ok_read or type(chunk) ~= "string" or #chunk == 0 then
                    return nil
                end
                parts[#parts + 1] = chunk
                total = total + #chunk
            end
            pending = table.concat(parts)
        end
        if stream.aborted or gateway.closing then
            return nil
        end
        local piece = pending:sub(1, target_size)
        pending = pending:sub(target_size + 1)
        remaining = remaining - #piece
        local code, res, app_err = rpc.call_timeout(RPC_TIMEOUT_TICKS, target.address, "http_write",
            target.key, target.generation, target.identity.username, stream.id, piece)
        if stream.aborted or gateway.closing then
            return nil
        end
        if code == error_code.succ and res == nil and app_err == error_code.server_busy then
            stream.remote_opened = false
            write_json_error(fd, 503, "应用服务已下线")
            return nil
        end
        if code == error_code.timeout then
            write_json_error(fd, 504, "文件上传处理超时")
            return nil
        end
        if code ~= error_code.succ or type(res) ~= "table" then
            write_json_error(fd, 502, "应用文件写入失败")
            return nil
        end
        if res.done then
            stream.remote_opened = false
            local ok_write = write_full_response(fd, res.status or 400, res.headers, res.body or "")
            local unread = math.max(0, remaining - #pending)
            if ok_write and unread > 0 then
                drain_remaining_body(gateway, stream, unread, readbytes)
            end
            return nil
        end
    end
    local code, finish_res, app_err = rpc.call_timeout(RPC_TIMEOUT_TICKS, target.address, "http_finish",
        target.key, target.generation, target.identity.username, stream.id)
    if stream.aborted or gateway.closing then
        return nil
    end
    if code == error_code.succ and finish_res == nil and app_err == error_code.server_busy then
        stream.remote_opened = false
        write_json_error(fd, 503, "应用服务已下线")
        return nil
    end
    if code == error_code.timeout then
        write_json_error(fd, 504, "文件提交超时")
        return nil
    end
    if code ~= error_code.succ or type(finish_res) ~= "table" then
        write_json_error(fd, 502, "应用文件提交失败")
        return nil
    end
    if finish_res.done then
        stream.remote_opened = false
        write_full_response(fd, finish_res.status or 200, finish_res.headers, finish_res.body or "")
        return nil
    end
    if finish_res.mode == "download" then
        return finish_res
    end
    write_json_error(fd, 502, "应用文件响应格式无效")
    return nil
end

---@param gateway gateway.Gateway
---@param stream gateway.HttpStream
---@param target table
---@param download_meta table
local function run_download(gateway, stream, target, download_meta)
    local fd = stream.fd
    local expected_length
    if download_meta.content_length ~= nil then
        local raw_length = download_meta.content_length
        local parsed = type(raw_length) == "number" and math.tointeger(raw_length) or nil
        if not parsed or parsed < 0 then
            log.failure("gateway.http_app", "invalid_content_length app=" .. target.app_id, tostring(raw_length))
            write_json_error(fd, 502, "应用文件响应长度无效")
            return
        end
        expected_length = parsed
    end

    local paused = false
    local stalled = false

    socket.onclose(fd, function()
        if stream.closed then return end
        stream.aborted = true
        cancel_timer(stream.stall_timer)
        stream.stall_timer = nil
        wake_backpressure(stream)
    end)

    socket.warning(fd, function(_, size_kb)
        if stream.aborted or stream.closed then return end
        if size_kb == 0 then
            paused = false
            cancel_timer(stream.stall_timer)
            stream.stall_timer = nil
            wake_backpressure(stream)
        elseif size_kb >= HttpApp.backpressure_pause_kb then
            if not paused then
                paused = true
                local stall_timer = { cancelled = false }
                stream.stall_timer = stall_timer
                local last_progress_at = skynet.now()
                local last_write, last_wbuffer = query_socket_write_state(fd)
                local interval = math.min(HttpApp.backpressure_check_interval_ticks, HttpApp.backpressure_stall_ticks)
                local function check_progress()
                    if stall_timer.cancelled or stream.aborted or stream.closed or not paused then
                        return
                    end
                    local cur_write, cur_wbuffer = query_socket_write_state(fd)
                    if cur_write == nil then
                        stalled = true
                        abort_stream_local(stream)
                        return
                    end
                    if cur_wbuffer == 0 then
                        paused = false
                        stall_timer.cancelled = true
                        if stream.stall_timer == stall_timer then
                            stream.stall_timer = nil
                        end
                        wake_backpressure(stream)
                        return
                    end
                    if last_write == nil then
                        last_write = cur_write
                        last_wbuffer = cur_wbuffer
                    end
                    local progressed = (cur_write > last_write)
                        or (last_wbuffer ~= nil and cur_wbuffer < last_wbuffer)
                    if progressed then
                        last_progress_at = skynet.now()
                        last_write = cur_write
                        last_wbuffer = cur_wbuffer
                    elseif skynet.now() - last_progress_at >= HttpApp.backpressure_stall_ticks then
                        stalled = true
                        abort_stream_local(stream)
                        return
                    end
                    skynet.timeout(interval, check_progress)
                end
                skynet.timeout(interval, check_progress)
            end
        end
    end)

    local code_num = normalize_status(download_meta.status or 200)
    local lines = {
        string.format("HTTP/1.1 %03d %s\r\n", code_num, STATUS_TEXT[code_num] or "OK"),
    }
    append_safe_headers(download_meta.headers, lines)
    if expected_length ~= nil then
        lines[#lines + 1] = string.format("content-length: %d\r\n", expected_length)
    else
        lines[#lines + 1] = "transfer-encoding: chunked\r\n"
    end
    lines[#lines + 1] = "connection: close\r\n\r\n"
    if not write_raw(fd, table.concat(lines)) then
        stream.force_close = true
        return
    end

    local sent_bytes = 0
    while not stream.aborted and not gateway.closing do
        if socket.disconnected(fd) then
            stream.force_close = true
            return
        end
        if paused then
            stream.wait_co = coroutine.running()
            skynet.wait(stream.wait_co)
            stream.wait_co = nil
            if stalled or stream.aborted or gateway.closing or socket.disconnected(fd) then
                stream.force_close = true
                return
            end
        end
        local code, res, app_err = rpc.call_timeout(RPC_TIMEOUT_TICKS, target.address, "http_read",
            target.key, target.generation, target.identity.username, stream.id)
        if stream.aborted or gateway.closing or socket.disconnected(fd) then
            stream.force_close = true
            return
        end
        if code ~= error_code.succ or type(res) ~= "table" or res.error then
            -- 下行流中途报错：强制断连并通知 http_abort，绝不写 chunked 结束帧 0\r\n\r\n。
            stream.force_close = true
            log.failure("gateway.http_app", "http_read app=" .. target.app_id,
                tostring(res and res.error or app_err or code))
            return
        end
        local chunk = res.chunk
        if type(chunk) == "string" and #chunk > 0 then
            if expected_length ~= nil then
                if sent_bytes + #chunk > expected_length then
                    stream.force_close = true
                    log.failure("gateway.http_app", "length_overflow app=" .. target.app_id,
                        string.format("sent=%d chunk=%d expected=%d", sent_bytes, #chunk, expected_length))
                    return
                end
                if not write_raw(fd, chunk) then
                    stream.force_close = true
                    return
                end
                sent_bytes = sent_bytes + #chunk
            else
                if not write_raw(fd, string.format("%x\r\n", #chunk))
                    or not write_raw(fd, chunk)
                    or not write_raw(fd, "\r\n") then
                    stream.force_close = true
                    return
                end
            end
        end
        if res.eof then
            if expected_length ~= nil and sent_bytes ~= expected_length then
                stream.force_close = true
                log.failure("gateway.http_app", "length_truncated app=" .. target.app_id,
                    string.format("sent=%d expected=%d", sent_bytes, expected_length))
                return
            end
            if expected_length == nil then
                if not write_raw(fd, "0\r\n\r\n") then
                    stream.force_close = true
                    return
                end
            end
            stream.remote_opened = false
            return
        end
    end
    stream.force_close = true
end

---处理 /apps/<app_id>/<subpath> 通用应用流式 HTTP 请求（零具体应用逻辑）。
---@param gateway gateway.Gateway
---@param fd integer
---@param method string
---@param url string
---@param path string
---@param header table<string, any>
---@param buffered string
---@param readbytes fun(sz?: integer): string
function HttpApp.handle(gateway, fd, method, url, path, header, buffered, readbytes)
    local app_id, subpath = path:match("^/apps/([^/]+)(/.*)$")
    if not app_id or not Frame.valid_app(app_id) or app_id == "app-center" or app_id == "user-management" then
        write_json_error(fd, 404, "无效的应用文件接口路径")
        pcall(socket.close, fd)
        return
    end
    if not ALLOWED_METHODS[method] then
        write_json_error(fd, 405, "不支持的 HTTP 方法")
        pcall(socket.close, fd)
        return
    end
    local auth_ok, token_or_status, auth_msg, test_app_hash = HttpAuth.authenticate_http(method, header)
    if not auth_ok then
        write_json_error(fd, token_or_status, auth_msg or "未授权访问")
        pcall(socket.close, fd)
        return
    end
    local resolved, sess_status, sess_msg = gateway.auth_store:resolve_http_session(token_or_status, test_app_hash)
    if not resolved then
        write_json_error(fd, sess_status or 401, sess_msg or "登录会话已过期，请重新登录")
        pcall(socket.close, fd)
        return
    end
    local target, target_status, target_msg = gateway.app_router:resolve_http_target(app_id, resolved)
    if not target then
        write_json_error(fd, target_status or 404, target_msg or "应用不可用")
        pcall(socket.close, fd)
        return
    end
    local content_length, len_status, len_msg = parse_body_length(method, header, buffered)
    if not content_length then
        write_json_error(fd, len_status or 400, len_msg or "无效的请求体长度")
        pcall(socket.close, fd)
        return
    end
    if gateway.closing then
        write_json_error(fd, 503, "服务正在关闭")
        pcall(socket.close, fd)
        return
    end
    local username = target.identity.username
    local user_count = gateway.http_user_stream_counts[username] or 0
    if gateway.http_stream_count >= HttpApp.max_global_streams or user_count >= HttpApp.max_user_streams then
        write_json_error(fd, 429, "并发文件传输数已达上限，请稍后重试")
        pcall(socket.close, fd)
        return
    end

    local stream = HttpStream:new(gateway:_next_http_stream_id(), fd, username, resolved.session.id)

    gateway.http_streams[fd] = stream
    gateway.http_stream_count = gateway.http_stream_count + 1
    gateway.http_user_stream_counts[username] = user_count + 1

    local ok, err = xpcall(function()
        local query = url:match("%?(.*)$") or ""
        local meta = {
            method = method,
            path = subpath,
            query = query,
            headers = pick_forwarded_headers(header),
            content_length = content_length,
        }
        stream.remote_opened = true
        local code, opened, app_err = rpc.call_timeout(RPC_TIMEOUT_TICKS, target.address, "http_open",
            target.key, target.generation, target.identity, stream.id, meta)
        if stream.aborted or gateway.closing then
            return
        end
        if code == error_code.succ and opened == nil and app_err == error_code.server_busy then
            stream.remote_opened = false
            write_json_error(fd, 503, "应用服务已下线")
            return
        end
        if code == error_code.timeout then
            write_json_error(fd, 504, "应用文件请求超时")
            return
        end
        if code ~= error_code.succ or type(opened) ~= "table" then
            stream.remote_opened = false
            write_json_error(fd, 502, "应用文件服务不可用")
            return
        end
        if opened.done then
            stream.remote_opened = false
            local ok_write = write_full_response(fd, opened.status or 200, opened.headers, opened.body or "")
            if ok_write and (method == "POST" or method == "PUT") then
                local unread = math.max(0, content_length - #(buffered or ""))
                if unread > 0 then
                    drain_remaining_body(gateway, stream, unread, readbytes)
                end
            end
            return
        end
        local download_meta
        if opened.mode == "upload" then
            download_meta = run_upload(gateway, stream, target, content_length, buffered, readbytes)
        elseif opened.mode == "download" then
            download_meta = opened
        else
            write_json_error(fd, 502, "应用文件响应模式无效")
            return
        end
        if download_meta then
            run_download(gateway, stream, target, download_meta)
        end
    end, debug.traceback)
    if not ok then
        stream.force_close = true
        log.failure("gateway.http_app", "handle app=" .. app_id, err)
    end

    stream.closed = true
    cancel_timer(stream.idle_timer)
    cancel_timer(stream.stall_timer)
    stream.idle_timer = nil
    stream.stall_timer = nil

    if gateway.http_streams[fd] == stream then
        gateway.http_streams[fd] = nil
        gateway.http_stream_count = math.max(0, gateway.http_stream_count - 1)
        local next_user_count = (gateway.http_user_stream_counts[username] or 1) - 1
        if next_user_count <= 0 then
            gateway.http_user_stream_counts[username] = nil
        else
            gateway.http_user_stream_counts[username] = next_user_count
        end
    end

    pcall(socket.onclose, fd, nil)
    if not socket.invalid(fd) then
        pcall(socket.warning, fd, nil)
    end
    if stream.force_close and not stream.fd_shutdown then
        stream.fd_shutdown = true
        pcall(socket.shutdown, fd)
    end
    close_fd_once(stream)

    if stream.remote_opened then
        stream.remote_opened = false
        pcall(rpc.call_timeout, ABORT_TIMEOUT_TICKS, target.address, "http_abort",
            target.key, target.generation, username, stream.id)
    end
end

return HttpApp
