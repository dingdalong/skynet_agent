local Scope = require("testkit.modules")
local Frame = require("network.frame")
local Fragments = require("network.fragments")
local error_code = require("error_code")
local cjson = require("cjson")

describe("gateway 单实例网络主服务（监听、HTTP 认证、WS Upgrade 鉴权与转发）", function()
    local scope, service, http_responses, ws_writes, ws_pings, ws_closes, socket_closes, socket_shutdowns, timeouts, routed
    local listen_cb, http_request, ws_accept_fn, ws_ping_fn, auth_store_mock, router_mock, open_conn_calls
    local fake_now, gateway_cfg, scheduled_timeouts, keepalive_timers

    local function ws_headers(extra)
        local headers = {
            host = "127.0.0.1:18787",
            upgrade = "websocket",
            connection = "Upgrade",
            ["sec-websocket-key"] = "dGhlIHNhbXBsZSBub25jZQ==",
            ["sec-websocket-version"] = "13",
        }
        for k, v in pairs(extra or {}) do
            headers[k] = v
        end
        return headers
    end

    before_each(function()
        http_responses, ws_writes, ws_pings, ws_closes, socket_closes, socket_shutdowns, timeouts, scheduled_timeouts, keepalive_timers, routed =
            {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
        listen_cb, http_request, ws_accept_fn, ws_ping_fn, open_conn_calls = nil, nil, nil, nil, 0
        fake_now = 10000
        gateway_cfg = {
            socket = { host = "127.0.0.1", port = 18787, path = "/agent" },
            handshake_timeout_ticks = 1000,
            ping_interval_ticks = 2500,
            pong_timeout_ticks = 6000,
        }

        auth_store_mock = {
            init = function() end,
            sessions = {},
            http_auth = function(_, action, args)
                if action == "status" then return { ret = error_code.succ, status = "open" } end
                if action == "login" then
                    return {
                        ret = error_code.succ,
                        identity = { username = args.username, user_id = "id-" .. args.username },
                        token = string.rep("a", 64),
                        persistent = args.remember_me == true,
                        max_age = args.remember_me and 30 * 86400 or nil,
                    }
                end
                if action == "resume" then
                    if args.token == string.rep("a", 64) then
                        return {
                            ret = error_code.succ,
                            identity = { username = "alice", user_id = "id-alice" },
                        }
                    end
                    return { ret = error_code.fail, error = { message = "登录会话已过期，请重新登录" } }
                end
                if action == "logout" then
                    auth_store_mock.last_logout_token = args.token
                    return { ret = error_code.succ }
                end
                return { ret = error_code.fail }
            end,
            open_connection = function(self, token)
                open_conn_calls = open_conn_calls + 1
                if token ~= string.rep("a", 64) then
                    return { ret = error_code.fail, error = { message = "登录会话已过期，请重新登录" } }
                end
                local session = {
                    id = "sess-alice",
                    identity = { username = "alice", user_id = "id-alice" },
                    persistent = true,
                    absolute_expires_at = os.time() + 86400,
                    count = 1,
                }
                self.sessions[session.id] = session
                return {
                    ret = error_code.succ,
                    session = session,
                    identity = session.identity,
                    permissions = { system_role = "user" },
                }
            end,
            is_session_active = function(self, id) return self.sessions[id] ~= nil end,
            get_online_session = function(self, id) return self.sessions[id] end,
            close_connection = function(self, id, skip_touch)
                self.last_closed = { id = id, skip_touch = skip_touch }
                self.sessions[id] = nil
            end,
            take_active_sessions = function(self)
                local snap = self.sessions
                self.sessions = {}
                return snap
            end,
            flush_sessions = function(self, snap) self.flushed = snap end,
        }

        router_mock = {
            init = function() end,
            key = "cluster-key",
            update = function() return true end,
            publish_batch = function() return true end,
            encode_permissions_changed = function() return "perm-ntf" end,
            handle_request = function(_, connection, user, id, app_id, body)
                routed[#routed + 1] = {
                    conn_id = connection.id,
                    username = user.identity.username,
                    id = id,
                    app_id = app_id,
                    body = body,
                }
            end,
        }

        local function build_raw_http(req)
            if type(req.raw) == "string" then
                return req.raw
            end
            local lines = { string.format("%s %s HTTP/1.1", req.method or "GET", req.url or "/") }
            local headers = req.header or {}
            local has_cl = false
            for name, value in pairs(headers) do
                if tostring(name):lower() == "content-length" then has_cl = true end
                if type(value) == "table" then
                    for _, item in ipairs(value) do
                        lines[#lines + 1] = string.format("%s: %s", name, tostring(item))
                    end
                else
                    lines[#lines + 1] = string.format("%s: %s", name, tostring(value))
                end
            end
            local body = req.body or ""
            if #body > 0 and not has_cl then
                lines[#lines + 1] = "Content-Length: " .. tostring(#body)
            end
            return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
        end

        scope = Scope.new({
            gateway = false,
            ["gateway.http_auth"] = false,
            ["gateway.http_app"] = false,
            ["gateway.auth_store"] = { new = function() return auth_store_mock end },
            ["gateway.app_router"] = { new = function() return router_mock end },
            ["helper.node_version"] = { read = function() return "1.5.2" end },
            ["etc.cfg"] = {
                agent_gateway = gateway_cfg,
            },
            log = { info = function() end, failure = function() end },
            skynet = {
                now = function() return fake_now end,
                fork = function(fn) fn() end,
                timeout = function(ticks, fn)
                    timeouts[#timeouts + 1] = fn
                    scheduled_timeouts[#scheduled_timeouts + 1] = { ticks = ticks, fn = fn }
                    if ticks == gateway_cfg.ping_interval_ticks then
                        keepalive_timers[#keepalive_timers + 1] = fn
                    end
                end,
            },
            ["skynet.socket"] = {
                listen = function(host, port)
                    assert.are.equal("127.0.0.1", host)
                    assert.are.equal(18787, port)
                    return 99
                end,
                start = function(fd, cb)
                    if fd == 99 then
                        listen_cb = cb
                        return true
                    end
                    return true
                end,
                close = function(fd) socket_closes[#socket_closes + 1] = fd end,
                close_fd = function(fd) socket_closes[#socket_closes + 1] = fd end,
                shutdown = function(fd) socket_shutdowns[#socket_shutdowns + 1] = fd end,
                write = function() return true end,
                warning = function() end,
                onclose = function() end,
                invalid = function() return false end,
                disconnected = function() return false end,
            },
            ["http.sockethelper"] = {
                readfunc = function(fd)
                    if type(http_request.readfunc) == "function" then
                        return http_request.readfunc(fd)
                    end
                    local buf = build_raw_http(http_request)
                    local pos = 1
                    return function(sz)
                        if pos > #buf then error("eof") end
                        if sz then
                            local out = buf:sub(pos, pos + sz - 1)
                            pos = pos + #out
                            if #out < sz then error("short read") end
                            return out
                        end
                        local out = buf:sub(pos)
                        pos = #buf + 1
                        return out
                    end
                end,
                writefunc = function(fd) return fd end,
            },
            ["http.httpd"] = {
                write_response = function(fd, status, body, headers)
                    http_responses[#http_responses + 1] = {
                        fd = fd,
                        status = status,
                        body = body and cjson.decode(body) or nil,
                        headers = headers or {},
                    }
                end,
            },
            ["http.websocket"] = {
                accept = function(fd, handle)
                    if ws_accept_fn then
                        return ws_accept_fn(fd, handle)
                    end
                    handle.handshake()
                    return true
                end,
                write = function(fd, payload, fmt)
                    ws_writes[#ws_writes + 1] = { fd = fd, payload = payload, fmt = fmt }
                end,
                ping = function(fd)
                    ws_pings[#ws_pings + 1] = fd
                    if ws_ping_fn then
                        return ws_ping_fn(fd)
                    end
                end,
                close = function(fd, code, reason)
                    ws_closes[#ws_closes + 1] = { fd = fd, code = code, reason = reason }
                end,
            },
        })
        service = require("gateway"):new()
        service:init()
    end)

    after_each(function()
        scope:restore()
    end)

    it("HTTP /auth/login 为 Web 签发 Path=/ HttpOnly Cookie 并返回 gateway_version", function()
        http_request = {
            code = 200,
            url = "/auth/login",
            method = "POST",
            header = {
                host = "127.0.0.1:18788",
                origin = "http://127.0.0.1:18788",
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ username = "alice", password = "secret", remember_me = true }),
        }
        listen_cb(10, "127.0.0.1:50001")
        assert.are.equal(1, #http_responses)
        assert.are.equal(200, http_responses[1].status)
        assert.are.equal("1.5.2", http_responses[1].body.gateway_version)
        assert.is_nil(http_responses[1].body.token)
        local cookie = http_responses[1].headers["set-cookie"]
        assert.is_truthy(cookie:find("skynet_session_v1=", 1, true))
        assert.is_truthy(cookie:find("Path=/;", 1, true))
        assert.is_truthy(cookie:find("HttpOnly", 1, true))
        assert.is_truthy(cookie:find("SameSite=Strict", 1, true))
        assert.is_nil(cookie:find("Secure", 1, true))

        -- 携带 X-Forwarded-Proto: https 时必须附带 Secure 标记。
        http_request = {
            code = 200,
            url = "/auth/login",
            method = "POST",
            header = {
                host = "skynet.example.com",
                origin = "https://skynet.example.com",
                ["x-forwarded-proto"] = "https",
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ username = "alice", password = "secret", remember_me = true }),
        }
        listen_cb(11, "127.0.0.1:50002")
        assert.are.equal(2, #http_responses)
        assert.are.equal(200, http_responses[2].status)
        local secure_cookie = http_responses[2].headers["set-cookie"]
        assert.is_truthy(secure_cookie:find("HttpOnly", 1, true))
        assert.is_truthy(secure_cookie:find("SameSite=Strict", 1, true))
        assert.is_truthy(secure_cookie:find("Secure", 1, true))
    end)

    it("WS Upgrade 在握手前拒绝无凭证、跨站与浏览器 Bearer 请求并返回 401/403", function()
        -- 1. 缺少凭证 -> 401
        http_request = { code = 200, url = "/agent", method = "GET", header = ws_headers(), body = "" }
        listen_cb(11, "127.0.0.1:50002")
        assert.are.equal(401, http_responses[1].status)

        -- 2. 跨站 Origin -> 403
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({
                host = "127.0.0.1:18788",
                origin = "https://evil.example",
                cookie = "skynet_session_v1=" .. string.rep("a", 64),
            }),
            body = "",
        }
        listen_cb(12, "127.0.0.1:50003")
        assert.are.equal(403, http_responses[2].status)

        -- 3. 浏览器携带 Bearer -> 403
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({
                host = "127.0.0.1:18788",
                origin = "http://127.0.0.1:18788",
                authorization = "Bearer " .. string.rep("a", 64),
            }),
            body = "",
        }
        listen_cb(13, "127.0.0.1:50004")
        assert.are.equal(403, http_responses[3].status)
    end)

    it("WS Upgrade 通过 Cookie 或 Bearer 鉴权后即登录，直接转发业务帧并处理协议错误", function()
        local valid_token = string.rep("a", 64)
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({
                authorization = "Bearer " .. valid_token,
            }),
            body = "",
        }
        ws_accept_fn = function(_, handle)
            handle.handshake()
            local frame1 = Frame.pack(Frame.request, 1, "agent", "payload-1")
            handle.message(20, frame1, "binary")
            -- 重复 message_id 被忽略。
            handle.message(20, frame1, "binary")
            -- 非二进制帧触发 1003 关闭。
            handle.message(20, "text-frame", "text")
            return true
        end
        listen_cb(20, "127.0.0.1:50005")
        assert.are.equal(1, #routed)
        assert.are.equal("alice", routed[1].username)
        assert.are.equal("agent", routed[1].app_id)
        assert.are.equal("payload-1", routed[1].body)
        assert.are.equal(error_code.websocket_unsupported_data, ws_closes[1].code)
        assert.is_nil(next(service.connections))
        assert.is_nil(next(service.users))
        assert.are.equal("sess-alice", auth_store_mock.last_closed.id)
    end)

    it("入站与出站支持固定上限分片，并拒绝畸形分片和超 4 MiB 响应", function()
        local valid_token = string.rep("a", 64)
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({ authorization = "Bearer " .. valid_token }),
            body = "",
        }
        local big_body = string.rep("m", 300 * 1024)
        local big_req = Frame.pack(Frame.request, 1, "agent", big_body)
        local req_chunks = {}
        Fragments.write(big_req, function(chunk) req_chunks[#req_chunks + 1] = chunk end)
        assert.are.equal(2, #req_chunks)

        ws_accept_fn = function(_, handle)
            handle.handshake()
            local _, conn = next(service.connections)
            -- 1. 分片入站：首片不触发路由，末片拼装完成后路由
            handle.message(40, req_chunks[1], "binary")
            assert.are.equal(0, #routed)
            handle.message(40, req_chunks[2], "binary")
            assert.are.equal(1, #routed)
            assert.are.equal(big_body, routed[1].body)

            -- 2. 大包出站：自动切片且每片 <= 256 KiB，拼回完整公共帧
            assert.is_true(service:write_frame(conn, 1, "agent", Frame.response, big_body))
            assert.are.equal(2, #ws_writes)
            local rx_state = {}
            local assembled
            local limits = Frame.limits()
            for _, item in ipairs(ws_writes) do
                assert.is_true(#item.payload <= limits.max_frame_bytes)
                local packet, err_kind = Fragments.receive(rx_state, item.payload)
                assert.is_nil(err_kind)
                if packet then assembled = packet end
            end
            local kind, id, app_id, body = Frame.unpack(assembled)
            assert.are.equal(Frame.response, kind)
            assert.are.equal(1, id)
            assert.are.equal("agent", app_id)
            assert.are.equal(big_body, body)

            -- 3. 超 4 MiB 响应转为 RoutingError
            local before_writes = #ws_writes
            assert.is_true(service:write_frame(conn, 2, "agent", Frame.response,
                string.rep("x", limits.max_message_bytes)))
            assert.are.equal(before_writes + 1, #ws_writes)
            local err_kind_frame, err_id = Frame.unpack(ws_writes[#ws_writes].payload)
            assert.are.equal(Frame.routing_error, err_kind_frame)
            assert.are.equal(2, err_id)

            -- 4. 声明总长 > 4 MiB 的入站分片按 1009 关闭连接
            local bad = string.pack(">BI4I4", Frame.fragment, limits.max_message_bytes + 1, 0)
                .. string.rep("a", limits.fragment_chunk_bytes)
            handle.message(40, bad, "binary")
            return true
        end
        listen_cb(40, "127.0.0.1:50007")
        assert.are.equal(error_code.websocket_message_too_big, ws_closes[1].code)
    end)

    it("在途超限返回 too_many_requests(5)，慢客户端超缓冲阈值立即 shutdown 释放缓冲", function()
        local valid_token = string.rep("a", 64)
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({ authorization = "Bearer " .. valid_token }),
            body = "",
        }
        ws_accept_fn = function(_, handle)
            handle.handshake()
            local _, conn = next(service.connections)
            conn.in_flight = 64
            handle.message(50, Frame.pack(Frame.request, 1, "agent", "busy"), "binary")
            assert.are.equal(1, #ws_writes)
            local kind, id, app_id, body = Frame.unpack(ws_writes[1].payload)
            assert.are.equal(Frame.routing_error, kind)
            assert.are.equal(1, id)
            assert.are.equal("agent", app_id)
            assert.are.equal(error_code.too_many_requests, body:byte(1))

            -- 低于 16 MiB 不关闭，达到 16 MiB 直接摘除连接并调用 socket.shutdown 释放发送缓冲。
            handle.warning(50, 8 * 1024)
            assert.are.equal(0, #socket_shutdowns)
            handle.warning(50, 16 * 1024)
            assert.is_nil(service.connections[conn.id])
            return true
        end
        listen_cb(50, "127.0.0.1:50008")
        assert.are.equal(0, #ws_closes)
        assert.same({ 50 }, socket_shutdowns)
    end)

    it("close() 先向在线连接发 1001 并刷回活跃持久化会话，关服中忽略迟到入站帧不误发 1008", function()
        local valid_token = string.rep("a", 64)
        http_request = {
            code = 200,
            url = "/agent",
            method = "GET",
            header = ws_headers({ authorization = "Bearer " .. valid_token }),
            body = "",
        }
        ws_accept_fn = function(_, handle)
            handle.handshake()
            -- 模拟关服中收到迟到入站帧时直接忽略，不会触发 1008。
            service.closing = true
            handle.message(30, Frame.pack(Frame.request, 1, "agent", "late"), "binary")
            assert.are.equal(0, #ws_closes)
            assert.is_true(service:close())
            return true
        end
        listen_cb(30, "127.0.0.1:50006")
        assert.are.equal(1, #ws_closes)
        assert.are.equal(error_code.websocket_going_away, ws_closes[1].code)
        assert.is_not_nil(auth_store_mock.flushed["sess-alice"])
    end)

    it("显式 Bearer 缺 Authorization 时绝不回落读取 Cookie", function()
        -- /auth/resume 带 X-Skynet-Auth-Mode: bearer + Cookie，无 Authorization -> state = none 且不清 Cookie
        http_request = {
            url = "/auth/resume",
            method = "POST",
            header = {
                host = "127.0.0.1:18787",
                ["x-skynet-auth"] = "1",
                ["x-skynet-auth-mode"] = "bearer",
                cookie = "skynet_session_v1=" .. string.rep("a", 64),
            },
            body = "",
        }
        listen_cb(60, "127.0.0.1:50060")
        assert.are.equal(200, http_responses[1].status)
        assert.is_false(http_responses[1].body.ok)
        assert.are.equal("none", http_responses[1].body.state)
        assert.is_nil(http_responses[1].headers["set-cookie"])

        -- /auth/logout 同理，不把 Cookie 令牌交给 auth_store 登出
        auth_store_mock.last_logout_token = "sentinel"
        http_request = {
            url = "/auth/logout",
            method = "POST",
            header = {
                host = "127.0.0.1:18787",
                ["x-skynet-auth"] = "1",
                ["x-skynet-auth-mode"] = "bearer",
                cookie = "skynet_session_v1=" .. string.rep("a", 64),
            },
            body = "",
        }
        listen_cb(61, "127.0.0.1:50061")
        assert.are.equal(200, http_responses[2].status)
        assert.is_nil(auth_store_mock.last_logout_token)
        assert.is_nil(http_responses[2].headers["set-cookie"])
    end)

    it("拒绝重复 Content-Length、重复 Host 及无效/重复 WS Upgrade 头且不进入 open_connection", function()
        -- 1. 重复 Content-Length -> 400
        http_request = {
            url = "/auth/status",
            method = "POST",
            header = {
                host = "127.0.0.1:18787",
                ["x-skynet-auth"] = "1",
                ["content-length"] = { "0", "0" },
            },
            body = "",
        }
        listen_cb(70, "127.0.0.1:50070")
        assert.are.equal(400, http_responses[1].status)

        -- 2. 非法 Content-Length（非十进制）-> 400
        http_request = {
            url = "/auth/status",
            method = "POST",
            header = {
                host = "127.0.0.1:18787",
                ["x-skynet-auth"] = "1",
                ["content-length"] = "0x10",
            },
            body = "",
        }
        listen_cb(71, "127.0.0.1:50071")
        assert.are.equal(400, http_responses[2].status)

        -- 3. 重复 Host -> 400
        http_request = {
            url = "/auth/status",
            method = "POST",
            header = {
                host = { "127.0.0.1:18787", "evil.example" },
                ["x-skynet-auth"] = "1",
            },
            body = "",
        }
        listen_cb(72, "127.0.0.1:50072")
        assert.are.equal(400, http_responses[3].status)

        -- 4. /agent 缺少 Upgrade 头 -> 400 且未调 open_connection
        http_request = {
            url = "/agent",
            method = "GET",
            header = {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. string.rep("a", 64),
            },
            body = "",
        }
        listen_cb(73, "127.0.0.1:50073")
        assert.are.equal(400, http_responses[4].status)
        assert.are.equal(0, open_conn_calls)

        -- 5. /agent 重复 Sec-WebSocket-Key -> 400 且未调 open_connection
        http_request = {
            url = "/agent",
            method = "GET",
            header = ws_headers({
                ["sec-websocket-key"] = { "key1", "key2" },
                authorization = "Bearer " .. string.rep("a", 64),
            }),
            body = "",
        }
        listen_cb(74, "127.0.0.1:50074")
        assert.are.equal(400, http_responses[5].status)
        assert.are.equal(0, open_conn_calls)
    end)

    it("握手超时与关服仅调用 socket.shutdown 唤醒，由读协程唯一执行 socket.close", function()
        -- 场景 1：握手超时
        http_request = {
            readfunc = function()
                return function()
                    coroutine.yield("reading_header")
                    error("socket closed")
                end
            end,
        }
        local co1 = coroutine.create(function()
            service:_serve(80, "127.0.0.1:50080")
        end)
        local ok1, y1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("reading_header", y1)
        assert.are.equal(0, #socket_closes)
        assert.are.equal(0, #socket_shutdowns)
        -- 定时器仅调用 shutdown，不直接 close
        timeouts[#timeouts]()
        assert.same({ 80 }, socket_shutdowns)
        assert.are.equal(0, #socket_closes)
        assert.is_true(coroutine.resume(co1))
        assert.are.equal("dead", coroutine.status(co1))
        assert.same({ 80 }, socket_closes)

        -- 场景 2：Gateway:close() 唤醒正在握手的连接
        socket_shutdowns, socket_closes = {}, {}
        local co2 = coroutine.create(function()
            service:_serve(81, "127.0.0.1:50081")
        end)
        local ok2, y2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("reading_header", y2)
        service:close()
        -- close() 关闭 listen_id(99)，对在途握手 81 仅调 shutdown
        assert.same({ 81 }, socket_shutdowns)
        assert.same({ 99 }, socket_closes)
        assert.is_true(coroutine.resume(co2))
        assert.are.equal("dead", coroutine.status(co2))
        assert.same({ 99, 81 }, socket_closes)
    end)

    it("每 25s 稳定全量发 Ping（含 Pong RTT 延迟不退化为 50s），仅入站帧刷新活跃时间并回收单向下行失联连接", function()
        local valid_token = string.rep("a", 64)
        local handles = {}
        local function attach_ws(fd)
            http_request = {
                code = 200,
                url = "/agent",
                method = "GET",
                header = ws_headers({ authorization = "Bearer " .. valid_token }),
                body = "",
            }
            ws_accept_fn = function(_, handle)
                handle.handshake()
                handles[fd] = handle
                return true
            end
            -- 保持连接挂在 self.connections 中模拟持续在线。
            local orig_detach = service._detach
            service._detach = function() return false end
            listen_cb(fd, "127.0.0.1:" .. tostring(51000 + fd))
            service._detach = orig_detach
        end

        -- 初始化时已注册首轮 2500 厘秒心跳定时器。
        assert.are.equal(1, #scheduled_timeouts)
        assert.are.equal(2500, scheduled_timeouts[1].ticks)

        attach_ws(101)
        attach_ws(102)
        local conn102 = nil
        for _, c in pairs(service.connections) do
            if c.fd == 102 then conn102 = c end
        end
        assert.is_not_nil(conn102)

        -- 第 1 轮（+25s）：两连接均收到 Ping；101 在 300ms RTT 后回 Pong，102 静默（仅服务端下行发帧不续命）。
        fake_now = fake_now + 2500
        keepalive_timers[#keepalive_timers]()
        assert.are.equal(2, #ws_pings)
        fake_now = fake_now + 30
        handles[101].pong()
        service:write_frame(conn102, 0, "agent", Frame.notification, "downstream-delta")

        -- 第 2 轮（再 +24.7s，总计 50s）：尽管 101 仅空闲 24.7s，仍准时收到 Ping（不跳轮成 50s）；101 再以 50ms RTT 回 Pong。
        ws_pings = {}
        fake_now = fake_now + 2470
        keepalive_timers[#keepalive_timers]()
        assert.are.equal(2, #ws_pings)
        fake_now = fake_now + 5
        handles[101].pong()

        -- 第 3 轮（再 +24.95s，总计 75s，102 已静默 75s >= 60s）：101 收到 Ping 且存活，102 被回收。
        ws_pings = {}
        fake_now = fake_now + 2495
        keepalive_timers[#keepalive_timers]()
        assert.same({ 101 }, ws_pings)
        assert.same({ 102 }, socket_shutdowns)
        local alive_fds = {}
        for _, c in pairs(service.connections) do
            alive_fds[c.fd] = true
        end
        assert.is_true(alive_fds[101])
        assert.is_nil(alive_fds[102])
    end)

    it("回收写库挂起期间：健康连接每轮照常收 Ping、恢复连接不被误踢、跨多周期单飞不重叠且并发新连接接入不崩", function()
        local valid_token = string.rep("a", 64)
        local handles = {}
        local orig_open = auth_store_mock.open_connection
        auth_store_mock.open_connection = function(self, token)
            if token ~= valid_token then return { ret = error_code.fail } end
            local sid = "sess-" .. tostring(open_conn_calls + 1)
            open_conn_calls = open_conn_calls + 1
            local session = {
                id = sid,
                identity = { username = "u" .. tostring(open_conn_calls), user_id = "id-" .. tostring(open_conn_calls) },
                persistent = true,
                absolute_expires_at = os.time() + 86400,
                count = 1,
            }
            self.sessions[sid] = session
            return {
                ret = error_code.succ,
                session = session,
                identity = session.identity,
                permissions = { system_role = "user" },
            }
        end

        local function attach_ws(fd)
            http_request = {
                code = 200,
                url = "/agent",
                method = "GET",
                header = ws_headers({ authorization = "Bearer " .. valid_token }),
                body = "",
            }
            ws_accept_fn = function(_, handle)
                handle.handshake()
                handles[fd] = handle
                return true
            end
            local orig_detach = service._detach
            service._detach = function() return false end
            listen_cb(fd, "127.0.0.1:" .. tostring(52000 + fd))
            service._detach = orig_detach
        end

        attach_ws(201) -- 超时待回收 A（将在写库处挂起）
        attach_ws(202) -- 超时候选 B（A 写库挂起期间恢复回 Pong）
        attach_ws(203) -- 保持健康连接

        -- 204 在 +20s 时接入：到第 1 轮（65s）时仅空闲 45s < 60s（收 Ping），
        -- 但随后静默，到第 2 轮（90s）时已空闲 70s >= 60s，专门用于实测“挂起期间出现新超时连接时，单飞锁阻止第 2 轮重入回收”。
        fake_now = fake_now + 2000
        attach_ws(204)

        -- 推进至总计 65s，期间 203 在 50s 时回过 Pong，201 与 202 均已超时，204 仅空闲 45s。
        fake_now = fake_now + 3000
        handles[203].pong()
        fake_now = fake_now + 1500

        local active_reclaims = 0
        local max_concurrent_reclaims = 0
        local orig_reclaim = service._reclaim_connections
        service._reclaim_connections = function(self, failed, expired)
            active_reclaims = active_reclaims + 1
            if active_reclaims > max_concurrent_reclaims then
                max_concurrent_reclaims = active_reclaims
            end
            local _ <close> = setmetatable({}, {
                __close = function() active_reclaims = active_reclaims - 1 end,
            })
            return orig_reclaim(self, failed, expired)
        end

        local yielded_once = false
        auth_store_mock.close_connection = function(self, sid)
            self.sessions[sid] = nil
            if not yielded_once then
                yielded_once = true
                coroutine.yield("db_touch_blocked")
            end
        end

        -- 启动第 1 轮回收协程：先同步 Ping 203 与 204，随后在回收首个超时连接时挂起。
        local tick1 = keepalive_timers[#keepalive_timers]
        local co = coroutine.create(tick1)
        local ok, tag = coroutine.resume(co)
        assert.is_true(ok)
        assert.are.equal("db_touch_blocked", tag)
        table.sort(ws_pings)
        assert.same({ 203, 204 }, ws_pings)
        assert.is_true(service.keepalive_reclaiming)

        -- 写库阻塞期间：201/202 中尚未被摘除的那条收到 Pong 恢复；204 保持静默；同时大批新连接接入触发 self.connections 扩容。
        local recovered_fd
        for _, c in pairs(service.connections) do
            if c.fd == 201 or c.fd == 202 then
                recovered_fd = c.fd
                handles[c.fd].pong()
            end
        end
        assert.is_not_nil(recovered_fd)
        for new_fd = 301, 316 do
            attach_ws(new_fd)
        end

        -- 阻塞跨越第 2 轮（+25s，204 已空闲 70s >= 60s 进入 expired 候选）：
        -- 健康连接与新连接照常收到 Ping；单飞守卫阻止并发重入第 2 轮回收，204 此时仍留在连接表等待上一轮结束。
        ws_pings = {}
        fake_now = fake_now + 2500
        keepalive_timers[#keepalive_timers]()
        assert.is_true(#ws_pings >= 17)
        assert.are.equal(1, max_concurrent_reclaims)
        local still_waiting_204 = false
        for _, c in pairs(service.connections) do
            if c.fd == 204 then still_waiting_204 = true end
        end
        assert.is_true(still_waiting_204)

        -- 203 与 recovered_fd 再回一次 Pong 保持活跃，再跨第 3 轮（仍阻塞中，204 依然不被并发重入回收）。
        handles[203].pong()
        handles[recovered_fd].pong()
        ws_pings = {}
        fake_now = fake_now + 2500
        keepalive_timers[#keepalive_timers]()
        assert.is_true(#ws_pings >= 17)
        assert.are.equal(1, max_concurrent_reclaims)

        -- 恢复第 1 轮协程写库完成：恢复的 recovered_fd 不被误踢，且 keepalive_reclaiming 归零。
        assert.is_true(coroutine.resume(co))
        assert.are.equal("dead", coroutine.status(co))
        assert.is_false(service.keepalive_reclaiming)
        local remaining = {}
        for _, c in pairs(service.connections) do
            remaining[c.fd] = true
        end
        assert.is_true(remaining[203])
        assert.is_true(remaining[recovered_fd])
        assert.is_true(remaining[204])
        assert.is_true(remaining[301])
        assert.is_true(remaining[316])
        local evicted_fd = recovered_fd == 201 and 202 or 201
        assert.is_nil(remaining[evicted_fd])
        assert.same({ evicted_fd }, socket_shutdowns)

        -- 第 1 轮回收结束后，下一轮心跳（第 4 轮）正常接续回收挂起期间超时的 204，不漏收。
        handles[203].pong()
        handles[recovered_fd].pong()
        for new_fd = 301, 316 do
            handles[new_fd].pong()
        end
        fake_now = fake_now + 2500
        keepalive_timers[#keepalive_timers]()
        local after_tick4 = {}
        for _, c in pairs(service.connections) do
            after_tick4[c.fd] = true
        end
        assert.is_true(after_tick4[203])
        assert.is_true(after_tick4[recovered_fd])
        assert.is_nil(after_tick4[204])
        assert.same({ evicted_fd, 204 }, socket_shutdowns)
        auth_store_mock.open_connection = orig_open
    end)

    it("回收中途抛异常时 <close> 守卫正确释放单飞标记，Ping 失败连接被清理，且 ping_interval_ticks=0 不注册定时器", function()
        local valid_token = string.rep("a", 64)
        local function attach_ws(fd)
            http_request = {
                code = 200,
                url = "/agent",
                method = "GET",
                header = ws_headers({ authorization = "Bearer " .. valid_token }),
                body = "",
            }
            ws_accept_fn = function(_, handle)
                handle.handshake()
                return true
            end
            local orig_detach = service._detach
            service._detach = function() return false end
            listen_cb(fd, "127.0.0.1:" .. tostring(53000 + fd))
            service._detach = orig_detach
        end

        -- 1. Ping 抛错且回收写库抛异常 -> keepalive_reclaiming 仍由 <close> 守卫复位为 false。
        attach_ws(401)
        ws_ping_fn = function() error("broken pipe") end
        auth_store_mock.close_connection = function() error("db crash") end
        local ok_err = pcall(keepalive_timers[#keepalive_timers])
        assert.is_false(ok_err)
        assert.is_false(service.keepalive_reclaiming)

        -- 2. 恢复正常 close_connection 后，下一轮可继续回收 Ping 失败的连接。
        auth_store_mock.close_connection = function(self, sid) self.sessions[sid] = nil end
        attach_ws(402)
        socket_shutdowns = {}
        keepalive_timers[#keepalive_timers]()
        assert.same({ 402 }, socket_shutdowns)
        assert.is_false(service.keepalive_reclaiming)

        -- 3. ping_interval_ticks = 0 时初始化绝不注册定时器。
        scheduled_timeouts = {}
        keepalive_timers = {}
        timeouts = {}
        gateway_cfg.ping_interval_ticks = 0
        local svc_disabled = require("gateway"):new()
        svc_disabled:init()
        assert.are.equal(0, #scheduled_timeouts)
        svc_disabled:_keepalive_tick()
        assert.are.equal(0, #scheduled_timeouts)
    end)

    it("本机 Cookie 方案 B：按 localhost 规范端口读写清理 Cookie，隔离多实例并拒绝畸形端口", function()
        local token_a = string.rep("a", 64)
        local token_b = string.rep("b", 64)
        local token_80 = string.rep("c", 64)
        local token_pub = string.rep("d", 64)
        local token_test = string.rep("e", 64)
        local last_tokens = {}
        local resume_behavior = "ok"
        auth_store_mock.http_auth = function(_, action, args)
            if action == "register" or action == "login" then
                return {
                    ret = error_code.succ,
                    identity = { username = args.username or "alice", user_id = "u-" .. (args.username or "alice") },
                    token = args.username == "bob" and token_b
                        or args.username == "port80" and token_80
                        or args.username == "pub" and token_pub
                        or token_a,
                    persistent = true,
                    max_age = 3600,
                }
            elseif action == "test_ticket" then
                return {
                    ret = error_code.succ,
                    identity = { username = "dev", user_id = "u-dev" },
                    token = token_test,
                    max_age = 7200,
                    test_scope = { app_id = "notes", as_admin = true },
                }
            elseif action == "resume" then
                last_tokens[#last_tokens + 1] = { action = "resume", token = args.token }
                if resume_behavior == "expired" then
                    return { ret = error_code.fail, error = { message = "会话已过期", retryable = false } }
                elseif resume_behavior == "transient" then
                    return { ret = error_code.fail, error = { message = "数据库繁忙", retryable = true } }
                end
                return {
                    ret = error_code.succ,
                    identity = { username = "alice", user_id = "u-alice" },
                }
            elseif action == "logout" then
                last_tokens[#last_tokens + 1] = { action = "logout", token = args.token }
                return { ret = error_code.succ }
            end
            return { ret = error_code.succ, status = "open" }
        end

        -- 1. localhost:18788 注册与登录签发 skynet_session_v1_18788，忽略 X-Forwarded-Host
        http_request = {
            url = "/auth/register",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-forwarded-host"] = "localhost:28788",
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ username = "alice", password = "secret" }),
        }
        listen_cb(501, "127.0.0.1:55001")
        assert.are.equal(200, http_responses[1].status)
        assert.is_truthy(http_responses[1].headers["set-cookie"]:find("^skynet_session_v1_18788=" .. token_a .. ";"))
        assert.is_nil(http_responses[1].headers["set-cookie"]:find("Secure", 1, true))
        assert.is_nil(http_responses[1].headers["set-cookie"]:find("Domain=", 1, true))

        -- 2. localhost（默认 HTTP 端口 80）签发 skynet_session_v1_80
        http_request = {
            url = "/auth/login",
            method = "POST",
            header = {
                host = "localhost",
                origin = "http://localhost",
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ username = "port80", password = "secret" }),
        }
        listen_cb(502, "127.0.0.1:55002")
        assert.are.equal(200, http_responses[2].status)
        assert.is_truthy(http_responses[2].headers["set-cookie"]:find("^skynet_session_v1_80=" .. token_80 .. ";"))

        -- 3. 混合 Cookie 头：localhost:18788 只取 skynet_session_v1_18788，绝不误读 28788 或无后缀名
        local mixed_cookie = "skynet_session_v1=" .. token_pub
            .. "; skynet_session_v1_28788=" .. token_b
            .. "; skynet_session_v1_18788=" .. token_a
        http_request = {
            url = "/auth/resume",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-skynet-auth"] = "1",
                cookie = mixed_cookie,
            },
            body = "",
        }
        listen_cb(503, "127.0.0.1:55003")
        assert.are.equal(200, http_responses[3].status)
        assert.is_true(http_responses[3].body.ok)
        assert.are.equal(token_a, last_tokens[#last_tokens].token)

        -- 4. 仅有错误端口 Cookie 时返回 none，绝不逐个尝试其他名称
        local before_count = #last_tokens
        http_request = {
            url = "/auth/resume",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-skynet-auth"] = "1",
                cookie = "skynet_session_v1=" .. token_pub .. "; skynet_session_v1_28788=" .. token_b,
            },
            body = "",
        }
        listen_cb(504, "127.0.0.1:55004")
        assert.are.equal(200, http_responses[4].status)
        assert.are.equal("none", http_responses[4].body.state)
        assert.are.equal(before_count, #last_tokens)

        -- 5. A 过期仅清 skynet_session_v1_18788，不清 B；临时故障完全不清 Cookie
        resume_behavior = "expired"
        http_request = {
            url = "/auth/resume",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-skynet-auth"] = "1",
                cookie = mixed_cookie,
            },
            body = "",
        }
        listen_cb(505, "127.0.0.1:55005")
        assert.are.equal("rejected", http_responses[5].body.state)
        assert.is_truthy(http_responses[5].headers["set-cookie"]:find("^skynet_session_v1_18788=;.*Max%-Age=0"))

        resume_behavior = "transient"
        http_request = {
            url = "/auth/resume",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-skynet-auth"] = "1",
                cookie = mixed_cookie,
            },
            body = "",
        }
        listen_cb(506, "127.0.0.1:55006")
        assert.are.equal("unavailable", http_responses[6].body.state)
        assert.is_nil(http_responses[6].headers["set-cookie"])

        -- 6. A 退出仅携带并清除 skynet_session_v1_18788，B（28788）不受影响
        resume_behavior = "ok"
        http_request = {
            url = "/auth/logout",
            method = "POST",
            header = {
                host = "localhost:18788",
                origin = "http://localhost:18788",
                ["x-skynet-auth"] = "1",
                cookie = mixed_cookie,
            },
            body = "",
        }
        listen_cb(507, "127.0.0.1:55007")
        assert.is_true(http_responses[7].body.ok)
        assert.are.equal(token_a, last_tokens[#last_tokens].token)
        assert.is_truthy(http_responses[7].headers["set-cookie"]:find("^skynet_session_v1_18788=;.*Max%-Age=0"))

        -- 7. 畸形本机 localhost 端口在 /auth/* 与 WS Upgrade 一律返回 400，绝不回退到 skynet_session_v1
        for idx, bad_host in ipairs({ "localhost:", "localhost:0", "localhost:018788", "localhost:65536", "localhost:abc" }) do
            http_request = {
                url = "/auth/resume",
                method = "POST",
                header = {
                    host = bad_host,
                    ["x-skynet-auth"] = "1",
                    cookie = "skynet_session_v1=" .. token_pub,
                },
                body = "",
            }
            listen_cb(520 + idx, "127.0.0.1:" .. tostring(55100 + idx))
            assert.are.equal(400, http_responses[#http_responses].status, "应拒绝畸形 Host: " .. bad_host)

            http_request = {
                url = "/agent",
                method = "GET",
                header = ws_headers({
                    host = bad_host,
                    cookie = "skynet_session_v1=" .. token_pub,
                }),
                body = "",
            }
            listen_cb(540 + idx, "127.0.0.1:" .. tostring(55200 + idx))
            assert.are.equal(400, http_responses[#http_responses].status, "WS 应拒绝畸形 Host: " .. bad_host)
        end

        -- 8. WS Upgrade 精确选取本端口 Cookie，仅有错误端口 Cookie 返 401
        http_request = {
            url = "/agent",
            method = "GET",
            header = ws_headers({
                host = "localhost:18788",
                origin = "http://localhost:18788",
                cookie = "skynet_session_v1_28788=" .. token_b .. "; skynet_session_v1=" .. token_pub,
            }),
            body = "",
        }
        listen_cb(560, "127.0.0.1:55300")
        assert.are.equal(401, http_responses[#http_responses].status)

        local ws_seen_token = nil
        local orig_open = auth_store_mock.open_connection
        auth_store_mock.open_connection = function(self, tok, test_hash)
            ws_seen_token = tok
            return orig_open(self, token_a, test_hash)
        end
        ws_accept_fn = function(_, handle)
            handle.handshake()
            handle.close()
            return true
        end
        http_request = {
            url = "/agent",
            method = "GET",
            header = ws_headers({
                host = "localhost:28788",
                origin = "http://localhost:28788",
                cookie = mixed_cookie,
            }),
            body = "",
        }
        listen_cb(561, "127.0.0.1:55301")
        assert.are.equal(token_b, ws_seen_token)
        auth_store_mock.open_connection = orig_open

        -- 9. 公网 HTTPS 域名与独立测试子域维持基础名 skynet_session_v1
        http_request = {
            url = "/auth/login",
            method = "POST",
            header = {
                host = "skynet.example.com:8443",
                origin = "https://skynet.example.com:8443",
                ["x-forwarded-proto"] = "https",
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ username = "pub", password = "secret" }),
        }
        listen_cb(562, "127.0.0.1:55302")
        assert.is_truthy(http_responses[#http_responses].headers["set-cookie"]:find("^skynet_session_v1=" .. token_pub .. ";.*Secure"))

        local test_host = "skynet-test-0123456789ab-18788.localhost:18788"
        http_request = {
            url = "/auth/test-ticket",
            method = "POST",
            header = {
                host = test_host,
                origin = "http://" .. test_host,
                ["x-skynet-auth"] = "1",
            },
            body = cjson.encode({ ticket = "t-1" }),
        }
        listen_cb(563, "127.0.0.1:55303")
        assert.is_truthy(http_responses[#http_responses].headers["set-cookie"]:find("^skynet_session_v1=" .. token_test .. ";"))
    end)
end)
