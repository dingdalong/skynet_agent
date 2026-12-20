local socket = require("skynet.socket")
local http_internal = require("http.internal")
local sockethelper = require("http.sockethelper")
local cjson = require("cjson")
local crypto = require("helper.crypto")
local gateway = require("testkit.gateway_socket")
local support = require("testkit.platform_support")

local M = {}

---@param url string
---@return string host
---@return integer port
---@return string authority
local function parse_gateway_addr(url)
    local authority = assert(url:match("^wss?://([^/]+)"), "无法解析网关地址: " .. tostring(url))
    local host, raw_port = authority:match("^([^:]+):(%d+)$")
    assert(host and raw_port, "网关地址缺少端口: " .. authority)
    return host, assert(math.tointeger(raw_port)), authority
end

---@param host string
---@param port integer
---@param method string
---@param path string
---@param headers table<string, string>
---@param body string?
---@return integer status
---@return table<string, any> recv_headers
---@return string raw_body
---@return boolean chunked_eof_ok
local function raw_http_request(host, port, method, path, headers, body)
    local fd = assert(socket.open(host, port), "无法连接 Gateway TCP 端口")
    local ok, status, recv_headers, recv_body, chunked_ok = pcall(function()
        local lines = { string.format("%s %s HTTP/1.1", method, path) }
        local has_host = false
        for name, value in pairs(headers or {}) do
            if name:lower() == "host" then has_host = true end
            lines[#lines + 1] = string.format("%s: %s", name, value)
        end
        if not has_host then
            lines[#lines + 1] = string.format("Host: %s:%d", host, port)
        end
        local head_bytes = table.concat(lines, "\r\n") .. "\r\n\r\n"
        assert(socket.write(fd, head_bytes), "发送 HTTP 请求头失败")
        if type(body) == "string" and #body > 0 then
            local offset = 1
            while offset <= #body do
                local piece = body:sub(offset, offset + 128 * 1024 - 1)
                assert(socket.write(fd, piece), "发送 HTTP 请求体失败")
                offset = offset + #piece
            end
        end

        local readbytes = sockethelper.readfunc(fd)
        local tmpline = {}
        local rest = assert(http_internal.recvheader(readbytes, tmpline, ""), "读取响应头失败")
        local status_line = assert(tmpline[1], "缺少 HTTP 状态行")
        local code = assert(tonumber(status_line:match("^HTTP/[%d%.]+%s+(%d%d%d)")), "状态行无效: " .. status_line)
        local resp_headers = assert(http_internal.parseheader(tmpline, 2, {}), "解析响应头失败")

        if resp_headers["transfer-encoding"] == "chunked" then
            local chunks = {}
            local buf = rest
            local function ensure_bytes(n)
                while #buf < n do
                    local more = socket.read(fd)
                    if not more then return false end
                    buf = buf .. more
                end
                return true
            end
            local function read_line()
                while true do
                    local f, e = buf:find("\r\n", 1, true)
                    if f then
                        local line = buf:sub(1, f - 1)
                        buf = buf:sub(e + 1)
                        return line
                    end
                    local more = socket.read(fd)
                    if not more then return nil end
                    buf = buf .. more
                end
            end
            local clean_eof = false
            while true do
                local sz_line = read_line()
                if not sz_line then break end
                local sz = tonumber(sz_line, 16)
                if not sz then break end
                if sz == 0 then
                    local trailer = read_line()
                    if trailer == "" then
                        clean_eof = true
                    end
                    break
                end
                if not ensure_bytes(sz + 2) then break end
                chunks[#chunks + 1] = buf:sub(1, sz)
                if buf:sub(sz + 1, sz + 2) ~= "\r\n" then break end
                buf = buf:sub(sz + 3)
            end
            return code, resp_headers, table.concat(chunks), clean_eof
        end

        local cl = resp_headers["content-length"] and tonumber(resp_headers["content-length"]) or nil
        if cl then
            local parts = { rest }
            local total = #rest
            while total < cl do
                local more = socket.read(fd)
                if not more then break end
                parts[#parts + 1] = more
                total = total + #more
            end
            local full = table.concat(parts)
            return code, resp_headers, full:sub(1, cl), #full >= cl
        end

        local parts = { rest }
        while true do
            local more = socket.read(fd)
            if not more then break end
            parts[#parts + 1] = more
        end
        return code, resp_headers, table.concat(parts), true
    end)
    socket.close(fd)
    assert(ok, status)
    return status, recv_headers, recv_body, chunked_ok
end

function M.run(config)
    local host, port, authority = parse_gateway_addr(config.gateway_url)
    local clients = {}
    local ok, failure = xpcall(function()
        local admin = gateway.open_account(config.gateway_url, "fixture-reviewer", gateway.fixture_password)
        clients[#clients + 1] = admin
        support.until_true(function()
            local list = admin:request("AppCenterListReq")
            for _, item in ipairs(list.catalog or {}) do
                if item.app_id == "echo" and item.online then return true end
            end
            return false
        end, "Echo 应用未在预期时间内上线", 1500)

        -- 1. 离线会话（未建立 WS）必须返回 401
        local reg_st, reg_auth = gateway.auth_post(config.gateway_url, "register", {
            username = "http-stream-user",
            password = gateway.fixture_password,
        }, { bearer_mode = true })
        support.equal(reg_st, 200)
        local bearer_token = assert(reg_auth and reg_auth.token)

        local st_offline = raw_http_request(host, port, "GET", "/apps/echo/stream/stats", {
            Authorization = "Bearer " .. bearer_token,
        })
        support.equal(st_offline, 401)

        -- 建 WS 上线后再访问即通过
        local ws_client = gateway.AgentSocket:new(config.gateway_url):connect({
            Authorization = "Bearer " .. bearer_token,
        })
        clients[#clients + 1] = ws_client

        -- 2. Cookie 会话通用鉴权校验（仅放行 Sec-Fetch-Site: same-origin，拒 none/缺失/跨站）
        local web_st, _, set_cookie = gateway.auth_post(config.gateway_url, "login", {
            username = "http-stream-user",
            password = gateway.fixture_password,
        }, {
            headers = {
                Origin = "http://" .. authority,
                ["Sec-Fetch-Site"] = "same-origin",
            },
        })
        support.equal(web_st, 200)
        local cookie_pair = assert(tostring(set_cookie):match("(skynet_session_v1=[^;]+)"))
        local web_ws = gateway.AgentSocket:new(config.gateway_url):connect({
            Cookie = cookie_pair,
            Origin = "http://" .. authority,
            ["Sec-Fetch-Site"] = "same-origin",
        })
        clients[#clients + 1] = web_ws

        support.equal(raw_http_request(host, port, "GET", "/apps/echo/stream/stats", {
            Cookie = cookie_pair,
            ["Sec-Fetch-Site"] = "none",
        }), 403)
        support.equal(raw_http_request(host, port, "GET", "/apps/echo/stream/stats", {
            Cookie = cookie_pair,
        }), 403)
        support.equal(raw_http_request(host, port, "GET", "/apps/echo/stream/stats", {
            Cookie = cookie_pair,
            ["Sec-Fetch-Site"] = "same-origin",
        }), 200)

        -- 3. 写操作缺 X-Skynet-Auth: 1 -> 403；chunked 上传 -> 411；超 64 MiB -> 413；app-center / 未实现 HTTP 应用 -> 404
        support.equal(raw_http_request(host, port, "POST", "/apps/echo/stream/upload?key=bad", {
            Authorization = "Bearer " .. bearer_token,
            ["Content-Length"] = "4",
        }, "test"), 403)
        support.equal(raw_http_request(host, port, "POST", "/apps/echo/stream/upload?key=chunked", {
            Authorization = "Bearer " .. bearer_token,
            ["X-Skynet-Auth"] = "1",
            ["Transfer-Encoding"] = "chunked",
        }, "4\r\ntest\r\n0\r\n\r\n"), 411)
        support.equal(raw_http_request(host, port, "POST", "/apps/echo/stream/upload?key=huge", {
            Authorization = "Bearer " .. bearer_token,
            ["X-Skynet-Auth"] = "1",
            ["Content-Length"] = tostring(64 * 1024 * 1024 + 1),
        }), 413)
        support.equal(raw_http_request(host, port, "GET", "/apps/app-center/any", {
            Authorization = "Bearer " .. bearer_token,
        }), 404)
        support.equal(raw_http_request(host, port, "GET", "/apps/agent/files", {
            Authorization = "Bearer " .. bearer_token,
        }), 400)
        support.equal(raw_http_request(host, port, "GET", "/apps/agent/unknown-route", {
            Authorization = "Bearer " .. bearer_token,
        }), 404)

        -- 3b. 响应头白名单与统一 CSP: sandbox（剥离上游 Set-Cookie / 覆盖 CSP / CORS / Location）
        local poison_st, poison_hdrs = raw_http_request(host, port, "GET", "/apps/echo/stream/poison-headers", {
            Authorization = "Bearer " .. bearer_token,
        })
        support.equal(poison_st, 200)
        assert(poison_hdrs["set-cookie"] == nil, "网关绝不能透传上游 Set-Cookie")
        assert(poison_hdrs["access-control-allow-origin"] == nil, "网关绝不能透传非白名单 CORS 头")
        assert(poison_hdrs["location"] == nil, "网关绝不能透传非白名单 Location 头")
        assert(poison_hdrs["x-custom-leak"] == nil, "网关绝不能透传非白名单自定义头")
        support.equal(poison_hdrs["content-type"], "text/html; charset=utf-8")
        support.equal(poison_hdrs["etag"], '"v1"')
        support.equal(poison_hdrs["cache-control"], "private, max-age=60")
        support.equal(poison_hdrs["content-security-policy"], "sandbox")
        support.equal(poison_hdrs["x-content-type-options"], "nosniff")
        support.equal(poison_hdrs["x-frame-options"], "DENY")
        support.equal(poison_hdrs["referrer-policy"], "no-referrer")

        -- 3c. 20 MiB 大体积提前拒收（opened.done 与流写中途 res.done）：Gateway 排空剩余请求体，客户端稳定读到 413 JSON 而非 TCP RST
        local chunk_1m = string.rep("A", 1024 * 1024)
        local big_chunks = {}
        for i = 1, 20 do big_chunks[i] = chunk_1m end
        local big_20m = table.concat(big_chunks)
        local rej1_st, _, rej1_body = raw_http_request(host, port, "POST", "/apps/echo/stream/reject-early", {
            Authorization = "Bearer " .. bearer_token,
            ["X-Skynet-Auth"] = "1",
            ["Content-Length"] = tostring(#big_20m),
            ["Content-Type"] = "application/octet-stream",
        }, big_20m)
        support.equal(rej1_st, 413)
        support.equal(cjson.decode(rej1_body).error, "测试提前拒收 413")

        local rej2_st, _, rej2_body = raw_http_request(host, port, "POST", "/apps/echo/stream/reject-mid", {
            Authorization = "Bearer " .. bearer_token,
            ["X-Skynet-Auth"] = "1",
            ["Content-Length"] = tostring(#big_20m),
            ["Content-Type"] = "application/octet-stream",
        }, big_20m)
        support.equal(rej2_st, 413)
        support.equal(cjson.decode(rej2_body).error, "测试流写中途拒收 413")

        -- 4. 真实跨节点 > 2 MiB 多分块流式上传（2.5 MiB = 10 块 256 KiB）
        local payload = string.rep("0123456789ABCDEF", (2560 * 1024) / 16)
        local expected_sha = crypto.sha256_hex(payload)
        local up_st, _, up_body = raw_http_request(host, port, "POST", "/apps/echo/stream/upload?key=big", {
            Authorization = "Bearer " .. bearer_token,
            ["X-Skynet-Auth"] = "1",
            ["Content-Length"] = tostring(#payload),
            ["Content-Type"] = "application/octet-stream",
        }, payload)
        support.equal(up_st, 201)
        local up_json = cjson.decode(up_body)
        support.equal(up_json.size, #payload)
        support.equal(up_json.sha256, expected_sha)

        -- 5. 固定 Content-Length 流式下载逐字节校验
        local dl_st, dl_hdrs, dl_body, dl_ok = raw_http_request(host, port, "GET", "/apps/echo/stream/download?key=big",
            {
                Authorization = "Bearer " .. bearer_token,
            })
        support.equal(dl_st, 200)
        support.equal(dl_hdrs["content-length"], tostring(#payload))
        assert(dl_ok, "固定长度下载未收齐全部字节")
        support.equal(crypto.sha256_hex(dl_body), expected_sha)

        -- 6. Chunked 流式下载逐字节校验
        local ch_st, ch_hdrs, ch_body, ch_ok = raw_http_request(
            host, port, "GET", "/apps/echo/stream/download?key=big&chunked=1",
            { Authorization = "Bearer " .. bearer_token }
        )
        support.equal(ch_st, 200)
        support.equal(ch_hdrs["transfer-encoding"], "chunked")
        assert(ch_ok, "chunked 正常下载应收到 0\\r\\n\\r\\n 结尾帧")
        support.equal(crypto.sha256_hex(ch_body), expected_sha)

        -- 7. 下行流中途报错：Gateway 必须直接断连且不写 0\r\n\r\n
        local err_st, err_hdrs, err_body, err_ok = raw_http_request(
            host, port, "GET", "/apps/echo/stream/download?key=big&chunked=1&fail_after=2",
            { Authorization = "Bearer " .. bearer_token }
        )
        support.equal(err_st, 200)
        support.equal(err_hdrs["transfer-encoding"], "chunked")
        assert(not err_ok, "下行中途报错绝不能输出 chunked 结束帧 0\\r\\n\\r\\n")
        support.equal(#err_body, 2 * 256 * 1024)

        -- 8. 客户端上传中途断连 -> Gateway 跨节点触发 http_abort 清理
        local abort_fd = assert(socket.open(host, port))
        assert(socket.write(abort_fd, table.concat({
            "POST /apps/echo/stream/upload?key=aborted HTTP/1.1",
            "Host: " .. authority,
            "Authorization: Bearer " .. bearer_token,
            "X-Skynet-Auth: 1",
            "Content-Length: 2097152",
            "",
            string.rep("A", 65536),
        }, "\r\n")))
        socket.close(abort_fd)

        local function read_stats()
            local st, _, body = raw_http_request(host, port, "GET", "/apps/echo/stream/stats", {
                Authorization = "Bearer " .. bearer_token,
            })
            support.equal(st, 200)
            return cjson.decode(body)
        end

        support.until_true(function()
            local stats = read_stats()
            return stats.aborted >= 1 and stats.active == 0
        end, "上传中途断连后应跨节点触发 http_abort 且无残留流", 500)

        -- 9. 客户端下载中途断连 -> Gateway 跨节点触发 http_abort 清理
        local dl_abort_fd = assert(socket.open(host, port))
        assert(socket.write(dl_abort_fd, table.concat({
            "GET /apps/echo/stream/download?bytes=4194304&delay_ticks=15 HTTP/1.1",
            "Host: " .. authority,
            "Authorization: Bearer " .. bearer_token,
            "",
            "",
        }, "\r\n")))
        local first_bytes = socket.read(dl_abort_fd)
        assert(first_bytes and #first_bytes > 0, "未收到下行首包")
        socket.close(dl_abort_fd)

        support.until_true(function()
            local stats = read_stats()
            return stats.aborted >= 2 and stats.active == 0
        end, "下载中途断连后应跨节点触发 http_abort 且无残留流", 500)

        print("跨节点流式 HTTP 通道（鉴权、2.5 MiB 双向流、chunked 中途报错断连、断连 abort 清理）集成测试通过")
    end, debug.traceback)
    for _, client in ipairs(clients) do client:close() end
    assert(ok, failure)
end

return M
