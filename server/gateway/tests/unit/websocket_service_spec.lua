local Scope = require("testkit.modules")
local error_code = require("error_code")
local cjson = require("cjson")
local protobuf = require("helper.protobuf")
local Frame = require("network.frame")
local Protocol = require("testkit.wire_protocol")

protobuf.load("../../common/proto", "gateway.proto")
local codec = Protocol:new()
codec:init()
local login_res = codec:encode_body("LoginRes", { ret = 1 })

describe("websocket（单帧 256 KiB 与统一 HTTP 认证）", function()
    local scope, instance, handles, timers, sent, writes, closed, call
    local fail_write, next_id, raw_closed, http_requests, http_responses

    local function find_connection(fd)
        for _, conn in pairs(instance.connections) do
            if conn.fd == fd then return conn end
        end
    end

    local function accept(fd, request)
        http_requests[fd] = request or { 200, "/agent", "GET", { upgrade = "websocket" }, "" }
        local co = coroutine.create(function() instance:accept({}, fd, "local") end)
        assert.same({ true, "accepting" }, { coroutine.resume(co) })
        -- 握手完成前不应出现在 connections 中。
        assert.is_nil(find_connection(fd))
        handles[fd].handshake(fd, http_requests[fd][4], http_requests[fd][2])
        return assert(find_connection(fd)), co
    end

    local function http_call(fd, url, method, header, body)
        http_requests[fd] = { 200, url, method, header or {}, body or "" }
        instance:accept({}, fd, "local")
        return http_responses[#http_responses]
    end

    local function login_message(fd, id, args)
        handles[fd].message(fd, codec:encode_msg(id, "LoginReq", args or { ticket = string.rep("a", 64) }), "binary")
    end

    before_each(function()
        handles, timers, sent, writes, closed = {}, {}, {}, {}, {}
        raw_closed, http_requests, http_responses = {}, {}, {}
        fail_write, next_id = false, 0
        call = function(address, command, ...)
            if address == 30 and command == "open" then
                return error_code.succ, {
                    ret = error_code.succ,
                    identity = { username = "alice", user_id = "u-alice" },
                }
            end
            return error_code.succ, { ret = error_code.succ }
        end
        scope = Scope.new({
            ["skynet.crypt"] = { randomkey = function() return "salt" end, hexencode = tostring },
            ["helper.node_version"] = { read = function() return "1.2.3" end },
            ["websocket"] = false,
            ["http_auth"] = false,
            ["log"] = false,
            ["etc.cfg"] = {
                agent_gateway = {
                    socket = { path = "/agent" },
                    login_timeout_ticks = 1000,
                },
            },
            skynet = {
                error = function() end,
                self = function() return 10 end,
                localname = function(name)
                    if name == ".router" then return 30 end
                end,
                genid = function()
                    next_id = next_id + 1
                    return next_id
                end,
                timeout = function(_, callback) timers[#timers + 1] = callback end,
            },
            ["skynet.socket"] = {
                start = function() return true end,
                close_fd = function(fd) raw_closed[#raw_closed + 1] = fd end,
                close = function(fd) raw_closed[#raw_closed + 1] = fd end,
            },
            ["http.sockethelper"] = {
                readfunc = function(fd) return fd end,
                writefunc = function(fd) return fd end,
            },
            ["http.httpd"] = {
                read_request = function(fd)
                    local req = http_requests[fd] or { 200, "/agent", "GET", { upgrade = "websocket" }, "" }
                    return table.unpack(req)
                end,
                write_response = function(fd, status, body, header)
                    http_responses[#http_responses + 1] = {
                        fd = fd,
                        status = status,
                        body = body,
                        header = header,
                    }
                    return true
                end,
            },
            ["rpc"] = {
                call = function(...) return call(...) end,
                send = function(...)
                    sent[#sent + 1] = { ... }
                    return error_code.succ
                end,
            },
            ["http.websocket"] = {
                accept = function(fd, handle)
                    handles[fd] = handle
                    coroutine.yield("accepting")
                    return true
                end,
                close = function(fd, code) closed[#closed + 1] = { fd, code } end,
                write = function(fd, data)
                    if fail_write then error("write failed") end
                    writes[#writes + 1] = { fd, data }
                end,
            },
        })
        instance = require("websocket"):new()
        instance:init()
    end)
    after_each(function() scope:restore() end)

    it("HTTP 认证端点统一支持 /auth/{status,login,register,resume,logout} 与 Cookie/Bearer 双模式", function()
        local bad_method = http_call(50, "/auth/login", "GET", { ["x-skynet-auth"] = "1" })
        assert.are.equal(405, bad_method.status)

        local no_header = http_call(51, "/auth/login", "POST", {}, "{}")
        assert.are.equal(403, no_header.status)

        local cross_site = http_call(52, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["sec-fetch-site"] = "cross-site",
        }, "{}")
        assert.are.equal(403, cross_site.status)

        -- 浏览器带 Sec-Fetch-Site 或 Origin 时均禁止请求 bearer 模式，并校验 Origin 与 Host 一致。
        local browser_bearer = http_call(59, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["sec-fetch-site"] = "same-origin",
            ["x-skynet-auth-mode"] = "bearer",
        }, "{}")
        assert.are.equal(403, browser_bearer.status)

        local origin_bearer = http_call(64, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            origin = "http://192.168.1.10:18788",
            host = "192.168.1.10:18788",
            ["x-skynet-auth-mode"] = "bearer",
        }, "{}")
        assert.are.equal(403, origin_bearer.status)

        local evil_origin = http_call(65, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            origin = "https://evil.example",
            host = "app.example",
        }, "{}")
        assert.are.equal(403, evil_origin.status)

        -- 畸形 Content-Length 与超限请求体必须在 JSON 解码前拦截。
        local neg_cl = http_call(66, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["content-length"] = "-1",
        }, "{}")
        assert.are.equal(400, neg_cl.status)

        local dup_cl = http_call(67, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["content-length"] = { "2", "2" },
        }, "{}")
        assert.are.equal(400, dup_cl.status)

        local oversized_body = http_call(68, "/auth/resume", "POST", {
            ["x-skynet-auth"] = "1",
        }, string.rep("x", 8193))
        assert.are.equal(413, oversized_body.status)

        local no_cookie = http_call(53, "/auth/resume", "POST", { ["x-skynet-auth"] = "1" })
        assert.are.equal(200, no_cookie.status)
        assert.same({ ok = false, state = "none" }, cjson.decode(no_cookie.body))
        assert.is_nil(no_cookie.header["set-cookie"])

        call = function(address, command, action, args)
            assert.are.equal(".user_manager", address)
            assert.are.equal("http_auth", command)
            if action == "status" then
                return error_code.succ, { ret = error_code.succ, status = "setup_required" }
            end
            if action == "login" then
                assert.are.equal("alice", args.username)
                return error_code.succ, {
                    ret = error_code.succ,
                    identity = { username = "alice", user_id = "u1" },
                    ticket = string.rep("a", 64),
                    token = string.rep("b", 64),
                    persistent = true,
                    max_age = 604800,
                }
            end
            if action == "resume" and args.token == "transient" then
                return error_code.call_fail
            end
            if action == "resume" and args.token == "expired" then
                return error_code.succ, { ret = error_code.fail, error = { message = "登录会话已过期，请重新登录" } }
            end
            if action == "resume" and args.token == string.rep("b", 64) then
                return error_code.succ, {
                    ret = error_code.succ,
                    identity = { username = "alice", user_id = "u1" },
                    ticket = string.rep("c", 64),
                    persistent = true,
                }
            end
            return error_code.succ, { ret = error_code.succ }
        end

        local status_res = http_call(49, "/auth/status", "POST", { ["x-skynet-auth"] = "1" })
        assert.are.equal(200, status_res.status)
        assert.same({ ok = true, status = "setup_required" }, cjson.decode(status_res.body))

        -- Web Cookie 模式：签发 HttpOnly Cookie，不在响应体暴露 token；X-Forwarded-Proto 取最右侧反代项。
        local logged = http_call(54, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            origin = "https://app.example",
            host = "app.example:443",
            ["x-forwarded-proto"] = { "http", "http, https" },
        }, cjson.encode({ username = "alice", password = "secret", remember_me = true }))
        assert.are.equal(200, logged.status)
        local payload = cjson.decode(logged.body)
        assert.is_true(payload.ok)
        assert.are.equal("alice", payload.username)
        assert.are.equal(string.rep("a", 64), payload.ticket)
        assert.is_nil(payload.token)
        assert.are.equal(
            "skynet_session=" ..
            string.rep("b", 64) .. "; Path=/auth/; HttpOnly; SameSite=Strict; Max-Age=604800; Secure",
            logged.header["set-cookie"])

        -- 续期支持多条 Cookie 头，且不轮换令牌、不下发新 Set-Cookie。
        local resumed_cookie = http_call(60, "/auth/resume", "POST", {
            ["x-skynet-auth"] = "1",
            cookie = { "other=1", "skynet_session=" .. string.rep("b", 64) },
        })
        assert.are.equal(200, resumed_cookie.status)
        assert.are.equal(string.rep("c", 64), cjson.decode(resumed_cookie.body).ticket)
        assert.is_nil(resumed_cookie.header["set-cookie"])

        -- 原生 Bearer 模式：登录在响应体返回 token 且不设 Cookie，resume/logout 读 Authorization。
        local native_login = http_call(61, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["x-skynet-auth-mode"] = "bearer",
        }, cjson.encode({ username = "alice", password = "secret", remember_me = true }))
        assert.are.equal(200, native_login.status)
        assert.is_nil(native_login.header["set-cookie"])
        local native_payload = cjson.decode(native_login.body)
        assert.are.equal(string.rep("b", 64), native_payload.token)
        assert.are.equal(string.rep("a", 64), native_payload.ticket)

        local native_resume = http_call(62, "/auth/resume", "POST", {
            ["x-skynet-auth"] = "1",
            authorization = "Bearer " .. string.rep("b", 64),
        })
        assert.are.equal(200, native_resume.status)
        assert.is_nil(native_resume.header["set-cookie"])
        assert.are.equal(string.rep("c", 64), cjson.decode(native_resume.body).ticket)

        local native_logout = http_call(63, "/auth/logout", "POST", {
            ["x-skynet-auth"] = "1",
            authorization = "Bearer " .. string.rep("b", 64),
        })
        assert.are.equal(200, native_logout.status)
        assert.is_nil(native_logout.header["set-cookie"])

        local transient = http_call(55, "/auth/resume", "POST", {
            ["x-skynet-auth"] = "1",
            cookie = "skynet_session=transient",
        })
        assert.are.equal(200, transient.status)
        assert.are.equal("unavailable", cjson.decode(transient.body).state)
        assert.is_nil(transient.header["set-cookie"])

        local expired = http_call(56, "/auth/resume", "POST", {
            ["x-skynet-auth"] = "1",
            cookie = "skynet_session=expired",
        })
        assert.are.equal(200, expired.status)
        assert.are.equal("rejected", cjson.decode(expired.body).state)
        assert.are.equal("skynet_session=; Path=/auth/; HttpOnly; SameSite=Strict; Max-Age=0",
            expired.header["set-cookie"])

        local previous_call = call
        call = function() return error_code.call_fail end
        local failed_logout = http_call(58, "/auth/logout", "POST", { ["x-skynet-auth"] = "1" })
        assert.are.equal(503, failed_logout.status)
        assert.is_nil(failed_logout.header["set-cookie"])
        call = previous_call

        local out = http_call(57, "/auth/logout", "POST", {
            ["x-skynet-auth"] = "1",
            cookie = "skynet_session=" .. string.rep("b", 64),
        })
        assert.are.equal(200, out.status)
        assert.are.equal("skynet_session=; Path=/auth/; HttpOnly; SameSite=Strict; Max-Age=0",
            out.header["set-cookie"])
    end)

    it("websocket 仅用一次性 ticket 编排登录，打开 .router 并写回 LoginRes", function()
        local connection = accept(1)
        login_message(1, 1)
        assert.is_true(connection.authenticated)
        assert.are.equal("alice", connection.username)
        assert.are.equal(1, #writes)
        local _, name, decoded = codec:decode_msg(writes[1][2])
        assert.are.equal("LoginRes", name)
        assert.are.equal(error_code.succ, decoded.ret)
        assert.are.equal("1.2.3", decoded.gateway_version)

        local app_packet = Frame.pack(Frame.request, 2, "echo", "opaque-body")
        handles[1].message(1, app_packet, "binary")
        handles[1].message(1, app_packet, "binary")
        assert.same({ 30, "handle_request", "alice", connection.id, 2, "echo", "opaque-body" }, sent[1])
        assert.are.equal(1, #sent)
    end)

    it("打开 .router 失败或拒绝登录时写回失败响应再关闭并回收上下文", function()
        accept(1)
        call = function(address, command)
            assert.are.equal(30, address)
            assert.are.equal("open", command)
            return error_code.succ, { ret = error_code.fail, error = { message = "登录会话已过期，请重新登录" } }
        end
        login_message(1, 1)
        assert.are.equal(1, #writes)
        local _, _, rejected = codec:decode_msg(writes[1][2])
        assert.are.equal(error_code.fail, rejected.ret)
        assert.is_false(rejected.error.retryable)
        assert.are.equal(1008, closed[1][2])

        accept(2)
        call = function(address, command)
            assert.are.equal(30, address)
            assert.are.equal("open", command)
            return error_code.call_fail
        end
        login_message(2, 1)
        assert.are.equal(2, #writes)
        local _, _, failed = codec:decode_msg(writes[2][2])
        assert.are.equal(error_code.call_fail, failed.ret)
        assert.is_true(failed.error.retryable)
        assert.are.equal(30, sent[1][1])
        assert.are.equal("disconnect", sent[1][2])
        assert.is_nil(sent[1][3])
        assert.are.equal(1011, closed[2][2])
    end)

    it("发方向严格单帧 256 KiB：超限拒发响应返回 RoutingError、拒发通知不断链", function()
        local connection = accept(1)
        login_message(1, 1)
        writes = {}
        local oversized_body = string.rep("x", Frame.max_bytes - 6 - #"echo" + 1)
        -- 响应超限：返回 RoutingError 而不发送超大帧。
        assert.is_true(instance:send_response({ source = 30 }, connection.id, 7, "echo", Frame.response, oversized_body))
        assert.are.equal(1, #writes)
        local kind, id, app, error_body = Frame.unpack(writes[1][2])
        assert.same({ Frame.routing_error, 7, "echo" }, { kind, id, app })
        assert.matches(tostring(Frame.max_bytes), error_body)
        -- 通知超限：直接拒发，不关闭连接。
        assert.is_false(instance:send_response({ source = 30 }, connection.id, 0, "echo", Frame.notification,
            oversized_body))
        assert.are.equal(1, #writes)
        assert.are.equal(0, #closed)
    end)

    it("拒绝带正文的 GET /agent，并在预握手超时或关服时不重复关闭 fd", function()
        local bad_ws = http_call(70, "/agent", "GET", { upgrade = "websocket" }, "unexpected-body")
        assert.are.equal(400, bad_ws.status)

        raw_closed = {}
        local read_paused = package.loaded["http.httpd"].read_request
        package.loaded["http.httpd"].read_request = function()
            coroutine.yield("reading")
            return 200, "/agent", "GET", { upgrade = "websocket" }, ""
        end
        local co = coroutine.create(function() instance:accept({}, 71, "local") end)
        assert.same({ true, "reading" }, { coroutine.resume(co) })
        -- 预握手超时先拿走关闭所有权并关闭 fd=71。
        timers[#timers]()
        assert.same({ 71 }, raw_closed)
        -- read_request 随后被排队数据唤醒返回，不得再次 socket.close(71)。
        assert.is_true(coroutine.resume(co))
        assert.same({ 71 }, raw_closed)

        package.loaded["http.httpd"].read_request = read_paused
    end)

    it("只合并一条登录超时计时器，登录成功后不超时且断开仅通知一次", function()
        local first = accept(1)
        assert.are.equal(1, #timers)
        accept(2)
        assert.are.equal(2, #timers)
        login_message(1, 1)
        for _, timer in ipairs(timers) do timer() end
        assert.same({ { 2, 1008 } }, closed)

        instance:close_connection({ source = 30 }, first.id, 1000, "close")
        handles[1].close()
        instance:close_connection({ source = 30 }, first.id, 1000, "close")
        assert.same({ { 30, "disconnect", "alice", first.id } }, sent)
    end)

    it("只接受 .router 的写与关连接命令，写入和编码失败清理连接并通知 .router", function()
        local connection = accept(1)
        assert.is_false(instance:send_response({ source = 99 }, connection.id, 1, "login", 2, login_res))
        assert.is_false(instance:close_connection({ source = 99 }, connection.id, 1000, "forged"))

        login_message(1, 1)
        fail_write = true
        assert.is_false(instance:send_response({ source = 30 }, connection.id, 1, "login", 2, login_res))
        assert.same({ 30, "disconnect", "alice", connection.id }, sent[1])
        local other = accept(2)
        assert.is_false(instance:send_response({ source = 30 }, other.id, 1, "@invalid", 2, ""))
        assert.are.equal(2, #closed)
    end)

    for _, case in ipairs({
        { "文本", "text", "text", 1003 },
        { "短帧", "bad", "binary", 1007 },
        { "零 ID", string.pack(">BI4s1", 1, 0, "login"), "binary", 1007 },
        { "旧分片帧", string.pack(">BI4I4", 5, 70000, 0) .. "abc", "binary", 1007 },
        { "响应方向", codec:encode_msg(1, "LoginRes", {}), "binary", 1008 },
        { "通知方向", Frame.pack(Frame.notification, 0, "echo", "opaque"), "binary", 1008 },
        { "空应用 ID", string.pack(">BI4s1", 1, 1, ""), "binary", 1007 },
    }) do
        it("拒绝" .. case[1], function()
            local connection = accept(1)
            login_message(1, 1)
            handles[1].message(1, case[2], case[3])
            assert.are.equal(case[4], closed[1][2])
            assert.same({ { 30, "disconnect", "alice", connection.id } }, sent)
        end)
    end

    it("关闭后收到迟到 accept 立即释放未接管的 fd", function()
        instance:close()
        instance:accept({}, 91, "late")
        assert.same({ 91 }, raw_closed)
        assert.same({}, instance.connections)
    end)
end)
