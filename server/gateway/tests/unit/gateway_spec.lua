local Scope = require("testkit.modules")
local Frame = require("network.frame")
local Fragments = require("network.fragments")
local error_code = require("error_code")
local cjson = require("cjson")

describe("gateway 单实例网络主服务（监听、HTTP 认证、WS Upgrade 鉴权与转发）", function()
    local scope, service, http_responses, ws_writes, ws_closes, socket_closes, socket_shutdowns, timeouts, routed
    local listen_cb, http_request, ws_accept_fn, auth_store_mock, router_mock, open_conn_calls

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
        http_responses, ws_writes, ws_closes, socket_closes, socket_shutdowns, timeouts, routed =
            {}, {}, {}, {}, {}, {}, {}
        listen_cb, http_request, ws_accept_fn, open_conn_calls = nil, nil, nil, 0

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
                agent_gateway = {
                    socket = { host = "127.0.0.1", port = 18787, path = "/agent" },
                    handshake_timeout_ticks = 1000,
                },
            },
            log = { info = function() end, failure = function() end },
            skynet = {
                fork = function(fn) fn() end,
                timeout = function(_, fn) timeouts[#timeouts + 1] = fn end,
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
end)
