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

describe("websocket（含合并登录与 HTTP 认证）", function()
    local scope, instance, handles, timers, sent, writes, closed, call
    local fail_write, wait_write, next_id, raw_closed, http_requests, http_responses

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
        handles[fd].message(fd, codec:encode_msg(id, "LoginReq", args or { username = "alice", password = "secret" }),
            "binary")
    end

    before_each(function()
        handles, timers, sent, writes, closed = {}, {}, {}, {}, {}
        raw_closed, http_requests, http_responses = {}, {}, {}
        fail_write, wait_write, next_id = false, false, 0
        call = function(address, command, ...)
            if address == ".user_manager" and command == "login" then
                local name = ...
                return error_code.succ, {
                    ret = error_code.succ,
                    identity = { username = name, user_id = "u-" .. name },
                    session = "sess-" .. name,
                    permissions = { system_role = "user" },
                    expires_at = 2000000000,
                    absolute_expires_at = 2000000000,
                    persistent = true,
                }
            end
            if address == 30 and command == "open" then
                local _, _, _, identity = ...
                return error_code.succ, identity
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
                    socket = { path = "/agent", max_message_bytes = 200000 },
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
            ["skynet.queue"] = function()
                return function(callback)
                    if wait_write then coroutine.yield("writing") end
                    return callback()
                end
            end,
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

    it("HTTP 认证端点签发 HttpOnly SameSite=Strict Cookie 且防御 CSRF", function()
        local bad_method = http_call(50, "/auth/login", "GET", { ["x-skynet-auth"] = "1" })
        assert.are.equal(405, bad_method.status)

        local no_header = http_call(51, "/auth/login", "POST", {}, "{}")
        assert.are.equal(403, no_header.status)

        local cross_site = http_call(52, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["sec-fetch-site"] = "cross-site",
        }, "{}")
        assert.are.equal(403, cross_site.status)

        local no_cookie = http_call(53, "/auth/resume", "POST", { ["x-skynet-auth"] = "1" })
        assert.are.equal(200, no_cookie.status)
        assert.same({ ok = false, state = "none" }, cjson.decode(no_cookie.body))
        assert.is_nil(no_cookie.header["set-cookie"])

        call = function(address, command, action, args)
            assert.are.equal(".user_manager", address)
            assert.are.equal("http_auth", command)
            if action == "login" then
                assert.are.equal("alice", args.username)
                return error_code.succ, {
                    ret = error_code.succ,
                    identity = { username = "alice", user_id = "u1" },
                    ticket = string.rep("a", 64),
                    cookie_token = string.rep("b", 64),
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
            return error_code.succ, { ret = error_code.succ }
        end

        local logged = http_call(54, "/auth/login", "POST", {
            ["x-skynet-auth"] = "1",
            ["x-forwarded-proto"] = "https",
        }, cjson.encode({ username = "alice", password = "secret", remember_me = true }))
        assert.are.equal(200, logged.status)
        local payload = cjson.decode(logged.body)
        assert.is_true(payload.ok)
        assert.are.equal("alice", payload.username)
        assert.are.equal(string.rep("a", 64), payload.ticket)
        assert.is_nil(payload.cookie_token)
        assert.is_nil(payload.resume_token)
        assert.are.equal(
            "skynet_session=" ..
            string.rep("b", 64) .. "; Path=/auth/; HttpOnly; SameSite=Strict; Max-Age=604800; Secure",
            logged.header["set-cookie"])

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

    it("websocket 内直接编排登录、打开 .router 并写回 LoginRes，后续业务帧带 username 异步转发", function()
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

    it("登录前校验身份或打开 .router 失败时写回失败响应再关闭并回收上下文", function()
        accept(1)
        local base_call = call
        call = function(address, command)
            if address == ".user_manager" and command == "login" then return error_code.call_fail end
            return base_call(address, command)
        end
        login_message(1, 1)
        assert.are.equal(1, #writes)
        local _, _, failed = codec:decode_msg(writes[1][2])
        assert.are.equal(error_code.call_fail, failed.ret)
        assert.is_true(failed.error.retryable)
        assert.are.equal(1011, closed[1][2])

        accept(2)
        call = function(address, command, ...)
            if address == 30 and command == "open" then return error_code.call_fail end
            return base_call(address, command, ...)
        end
        login_message(2, 1)
        assert.same({ 30, "disconnect", "alice" }, { sent[1][1], sent[1][2], sent[1][3] })
        assert.are.equal(1011, closed[2][2])
    end)

    it("分片收齐后只路由一次，断线和错序不会交付半包", function()
        local fragments = require("network.fragments")
        local body = string.rep("z", 150000)
        local packet = Frame.pack(Frame.request, 2, "echo", body)
        local parts = {}
        fragments.write(packet, 200000, function(part) parts[#parts + 1] = part end)

        accept(1)
        handles[1].message(1, parts[1], "binary")
        assert.are.equal(1009, closed[1][2])

        local old = accept(2)
        login_message(2, 1)
        handles[2].message(2, parts[1], "binary")
        assert.same({}, sent)
        handles[2].close()
        assert.same({}, old.fragments)

        accept(2)
        login_message(2, 1)
        handles[2].message(2, parts[2], "binary")
        assert.are.equal(1007, closed[2][2])

        local current = accept(2)
        login_message(2, 1)
        handles[2].message(2, string.pack(">BI4I4", 5, #packet, 0) .. packet:sub(1, 11), "binary")
        for offset = 11, #packet - 1, fragments.size do
            local part = string.pack(">BI4I4", 5, #packet, offset) .. packet:sub(offset + 1, offset + fragments.size)
            handles[2].message(2, part, "binary")
        end
        assert.same({ 30, "handle_request", "alice", current.id, 2, "echo", body }, sent[#sent])
    end)

    it("双向整包超限时返回明确错误，不交付截断数据", function()
        local maximum = 4 * 1024 * 1024
        package.loaded["etc.cfg"].agent_gateway.socket.max_message_bytes = maximum
        local connection = accept(1)
        login_message(1, 1)
        writes = {}
        local body = string.rep("x", maximum - 6 - #"echo" + 1)
        assert.is_true(instance:send_response({ source = 30 }, connection.id, 7, "echo", Frame.response, body))
        assert.are.equal(1, #writes)
        local kind, id, app, error_body = Frame.unpack(writes[1][2])
        assert.same({ Frame.routing_error, 7, "echo" }, { kind, id, app })
        assert.matches(tostring(maximum), error_body)
        handles[1].message(1, string.pack(">BI4I4", 5, maximum + 1, 0) .. "x", "binary")
        assert.are.equal(1009, closed[1][2])
        assert.same({ { 30, "disconnect", "alice", connection.id } }, sent)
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

    it("排队写入期间关闭连接，恢复后不写旧响应；只接受 .router 的写与关连接命令", function()
        local connection = accept(1)
        assert.is_false(instance:send_response({ source = 99 }, connection.id, 1, "login", 2, login_res))
        assert.is_false(instance:close_connection({ source = 99 }, connection.id, 1000, "forged"))

        wait_write = true
        local result
        local writer = coroutine.create(function()
            result = instance:send_response({ source = 30 }, connection.id, 1, "login", 2, login_res)
        end)
        assert.same({ true, "writing" }, { coroutine.resume(writer) })
        instance:close_connection({ source = 30 }, connection.id, 1000, "close")
        assert.is_true(coroutine.resume(writer))
        assert.is_false(result)
        assert.are.equal(0, #writes)
    end)

    it("写入和编码失败清理连接并通知 .router", function()
        local connection = accept(1)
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
