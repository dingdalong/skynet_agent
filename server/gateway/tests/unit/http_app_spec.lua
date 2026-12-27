local Scope = require("testkit.modules")
local cjson = require("cjson")
local crypto = require("helper.crypto")
local error_code = require("error_code")
local names = require("k8s.names")

local function parse_http_response(raw)
    local head_end = raw:find("\r\n\r\n", 1, true)
    assert.is_truthy(head_end, "缺少 HTTP 响应头分隔符: " .. tostring(raw))
    local head = raw:sub(1, head_end - 1)
    local body = raw:sub(head_end + 4)
    local lines = {}
    for line in (head .. "\r\n"):gmatch("(.-)\r\n") do
        lines[#lines + 1] = line
    end
    local status = tonumber(lines[1]:match("^HTTP/1%.1 (%d%d%d)"))
    local headers = {}
    for i = 2, #lines do
        local k, v = lines[i]:match("^([^:]+):%s*(.*)$")
        if k then headers[k:lower()] = v end
    end
    return status, headers, body
end

describe("gateway 通用应用 HTTP 通道（鉴权、在线直查、背压与中途出错断连）", function()
    local scope, HttpAuth, HttpApp, AuthStore, AppRouter
    local gateway_stub, auth_store, app_router
    local socket_writes, socket_closed, socket_shutdowns, socket_warnings, socket_oncloses, socket_invalid_map
    local socket_netstats, now_ticks
    local rpc_handler, rpc_calls, timers, db_calls, wait_calls, wake_calls

    local function make_token(ch)
        return string.rep(ch or "a", 64)
    end

    local function add_online_session(raw_token, opts)
        opts = opts or {}
        local hash = crypto.sha256_hex(raw_token)
        local session_id = "sess-" .. hash
        local username = opts.username or "alice"
        local session = {
            id = session_id,
            identity = { username = username, user_id = opts.user_id or ("u-" .. username) },
            persistent = true,
            token_hash = hash,
            created_at = os.time(),
            last_used_at = os.time(),
            last_persisted_at = os.time(),
            expires_at = os.time() + 3600,
            absolute_expires_at = os.time() + 7200,
            permissions = opts.permissions or { system_role = "user", app_admin_ids = {} },
            test_scope = opts.test_scope,
            count = 1,
        }
        auth_store.sessions[session_id] = session
        if opts.online_ws ~= false then
            gateway_stub.users[username] = gateway_stub.users[username] or {
                identity = session.identity,
                permissions = session.permissions,
                connections = {},
            }
            gateway_stub.users[username].permissions = session.permissions
            gateway_stub.users[username].connections["conn-" .. session_id] = {
                id = "conn-" .. session_id,
                session_id = session_id,
                username = username,
                detached = false,
                test_scope = opts.test_scope,
            }
        end
        return session
    end

    local function new_reader(chunks)
        local index = 0
        return function()
            index = index + 1
            if index > #chunks then error("eof") end
            return chunks[index]
        end
    end

    before_each(function()
        socket_writes, socket_closed, socket_shutdowns, socket_warnings, socket_oncloses, socket_invalid_map =
            {}, {}, {}, {}, {}, {}
        socket_netstats, now_ticks = {}, 100
        rpc_calls, timers, db_calls, wait_calls, wake_calls = {}, {}, {}, {}, {}
        rpc_handler = nil

        scope = Scope.new({
            ["gateway.http_auth"] = false,
            ["gateway.http_app"] = false,
            ["gateway.auth_store"] = false,
            ["gateway.app_router"] = false,
            log = { info = function() end, failure = function() end },
            ["skynet.queue"] = function() return function(fn) return fn() end end,
            ["skynet.cluster"] = { register = function() end, proxy = function() return 70 end },
            ["platform.nodes"] = { key = function() return "cluster-key" end },
            ["network.protocol"] = { new = function() return { init = function() end } end },
            skynet = {
                now = function() return now_ticks end,
                timeout = function(ticks, fn)
                    timers[#timers + 1] = { ticks = ticks, fn = fn }
                end,
                wait = function(co)
                    wait_calls[#wait_calls + 1] = co
                    coroutine.yield("wait")
                end,
                wakeup = function(co)
                    wake_calls[#wake_calls + 1] = co
                    if coroutine.status(co) == "suspended" then
                        coroutine.resume(co)
                    end
                end,
            },
            ["skynet.socket"] = {
                write = function(fd, data)
                    if socket_invalid_map[fd] then return false end
                    socket_writes[fd] = (socket_writes[fd] or "") .. data
                    return true
                end,
                close = function(fd)
                    socket_closed[#socket_closed + 1] = fd
                    socket_invalid_map[fd] = true
                end,
                shutdown = function(fd)
                    socket_shutdowns[fd] = true
                    socket_invalid_map[fd] = true
                end,
                warning = function(fd, cb)
                    socket_warnings[fd] = cb
                end,
                onclose = function(fd, cb)
                    socket_oncloses[fd] = cb
                end,
                invalid = function(fd)
                    return socket_invalid_map[fd] == true
                end,
                disconnected = function(fd)
                    return socket_invalid_map[fd] == true
                end,
                netstat = function()
                    local list = {}
                    for id, info in pairs(socket_netstats) do
                        list[#list + 1] = {
                            id = id,
                            write = info.write or 0,
                            wbuffer = info.wbuffer or 0,
                        }
                    end
                    return list
                end,
            },
            rpc = {
                call = function(target, command, ...)
                    if target == ".database" then
                        db_calls[#db_calls + 1] = { command = command, args = { ... } }
                        return error_code.succ, nil
                    end
                    return error_code.succ
                end,
                call_timeout = function(_, address, command, ...)
                    rpc_calls[#rpc_calls + 1] = { address = address, command = command, args = { ... } }
                    if rpc_handler then
                        return rpc_handler(address, command, ...)
                    end
                    return error_code.succ, { done = true, status = 200, headers = {}, body = "ok" }
                end,
            },
        })

        HttpAuth = require("gateway.http_auth")
        HttpApp = require("gateway.http_app")
        AuthStore = require("gateway.auth_store")
        AppRouter = require("gateway.app_router")

        local seq = 0
        gateway_stub = {
            closing = false,
            users = {},
            http_streams = {},
            http_stream_count = 0,
            http_user_stream_counts = {},
            user_permissions = function(self, username)
                local user = self.users[username]
                return user and user.permissions or nil
            end,
            _next_http_stream_id = function()
                seq = seq + 1
                return "http-" .. tostring(seq)
            end,
            close_session_connections = function() end,
        }
        auth_store = AuthStore:new(gateway_stub)
        app_router = AppRouter:new(gateway_stub)
        gateway_stub.auth_store = auth_store
        gateway_stub.app_router = app_router

        app_router.apps.agent = {
            app_id = "agent",
            enabled = true,
            address = 501,
            key = "k-prod",
            generation = "gen-prod",
        }
        app_router.test_apps.notes = {
            app_id = "notes",
            enabled = true,
            address = 601,
            key = "k-test",
            generation = "gen-test",
        }
    end)

    after_each(function()
        scope:restore()
    end)

    it("通用鉴权：写操作强制 X-Skynet-Auth: 1，Cookie GET 仅放行 same-origin（拒 none/缺失/跨站），原生 Bearer 放行", function()
        local token = make_token("a")
        local other_token = make_token("z")
        -- 1. 写操作缺少 X-Skynet-Auth: 1 -> 403
        local ok, status = HttpAuth.authenticate_http("POST", {
            host = "localhost:18788",
            origin = "http://localhost:18788",
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1_18788=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)

        -- 2. Cookie GET 携带 Sec-Fetch-Site: none -> 403
        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            ["sec-fetch-site"] = "none",
            cookie = "skynet_session_v1_18788=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)

        -- 3. Cookie GET 缺少 Sec-Fetch-Site -> 403
        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            cookie = "skynet_session_v1_18788=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)

        -- 4. Cookie GET 携带 Sec-Fetch-Site: cross-site -> 403
        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            ["sec-fetch-site"] = "cross-site",
            cookie = "skynet_session_v1_18788=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)

        -- 5. Cookie GET 严格 Sec-Fetch-Site: same-origin + 混合 Cookie 头仅精确读取本端口凭据
        local resolved_token
        ok, resolved_token = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. other_token
                .. "; skynet_session_v1_28788=" .. other_token
                .. "; skynet_session_v1_18788=" .. token,
        })
        assert.is_true(ok)
        assert.are.equal(token, resolved_token)

        -- 5b. 仅有其他端口或无后缀 Cookie -> 401；畸形本机端口 -> 400
        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. token .. "; skynet_session_v1_28788=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(401, status)

        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:018788",
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. token,
        })
        assert.is_false(ok)
        assert.are.equal(400, status)

        -- 5c. 本机应用 HTTP 请求绝不向业务应用转发 Cookie 或 Authorization 原始头
        add_online_session(token, { username = "alice" })
        rpc_calls = {}
        HttpApp.handle(gateway_stub, 9, "GET", "/apps/agent/files", "/apps/agent/files", {
            host = "localhost:18788",
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1_18788=" .. token .. "; skynet_session_v1_28788=" .. other_token,
            accept = "application/json",
        }, "", new_reader({}))
        assert.are.equal(200, parse_http_response(socket_writes[9]))
        local open_req = rpc_calls[1].args[5]
        assert.is_nil(open_req.headers.cookie)
        assert.is_nil(open_req.headers.authorization)
        assert.are.equal("application/json", open_req.headers.accept)

        -- 6. 原生 Bearer GET 无需 Sec-Fetch-Site -> 放行；Bearer POST 必须带 X-Skynet-Auth: 1
        ok, resolved_token = HttpAuth.authenticate_http("GET", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        })
        assert.is_true(ok)
        assert.are.equal(token, resolved_token)

        ok, status = HttpAuth.authenticate_http("POST", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)

        -- 7. 浏览器携带 Bearer -> 403
        ok, status = HttpAuth.authenticate_http("GET", {
            host = "localhost:18788",
            origin = "http://localhost:18788",
            authorization = "Bearer " .. token,
        })
        assert.is_false(ok)
        assert.are.equal(403, status)
    end)

    it("纯内存在线会话解析零 DB 查询，离线会话返 401，测试会话越界或撤权返 403", function()
        local prod_token = make_token("b")
        -- 离线未建 WS -> 401 且零 DB 查询
        HttpApp.handle(gateway_stub, 10, "GET", "/apps/agent/files", "/apps/agent/files", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. prod_token,
        }, "", new_reader({}))
        local status = parse_http_response(socket_writes[10])
        assert.are.equal(401, status)
        assert.are.equal(0, #db_calls)

        -- 上线后直通零 DB 查询且不改 session.count
        local sess = add_online_session(prod_token, { username = "alice" })
        HttpApp.handle(gateway_stub, 11, "GET", "/apps/agent/files", "/apps/agent/files", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. prod_token,
        }, "", new_reader({}))
        status = parse_http_response(socket_writes[11])
        assert.are.equal(200, status)
        assert.are.equal(0, #db_calls)
        assert.are.equal(1, sess.count)

        -- 测试会话访问其他 app_id -> 403；访问目标测试槽 -> 路由到 test_apps；撤权后立刻 403
        local test_token = make_token("c")
        local test_host = string.format("skynet-test-%s-18788.localhost:18788", names.app_hash("notes"))
        add_online_session(test_token, {
            username = "dev",
            permissions = { system_role = "user", app_admin_ids = { "notes" } },
            test_scope = { app_id = "notes", as_admin = true },
        })

        HttpApp.handle(gateway_stub, 12, "GET", "/apps/agent/files", "/apps/agent/files", {
            host = test_host,
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. test_token,
        }, "", new_reader({}))
        assert.are.equal(403, parse_http_response(socket_writes[12]))

        rpc_calls = {}
        HttpApp.handle(gateway_stub, 13, "GET", "/apps/notes/files", "/apps/notes/files", {
            host = test_host,
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. test_token,
        }, "", new_reader({}))
        assert.are.equal(200, parse_http_response(socket_writes[13]))
        assert.are.equal(601, rpc_calls[1].address)

        -- 撤销管理权限后立刻拒绝 403
        gateway_stub.users.dev.permissions = { system_role = "user", app_admin_ids = {} }
        HttpApp.handle(gateway_stub, 14, "GET", "/apps/notes/files", "/apps/notes/files", {
            host = test_host,
            ["sec-fetch-site"] = "same-origin",
            cookie = "skynet_session_v1=" .. test_token,
        }, "", new_reader({}))
        assert.are.equal(403, parse_http_response(socket_writes[14]))
    end)

    it("拒收 chunked 上传与缺 Content-Length（411）、超 64 MiB 在读体前拒 413、并发超限返 429", function()
        local token = make_token("d")
        add_online_session(token, { username = "alice" })
        local base_hdr = {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
        }

        -- Transfer-Encoding: chunked -> 411
        local h1 = table.copy(base_hdr)
        h1["transfer-encoding"] = "chunked"
        HttpApp.handle(gateway_stub, 20, "POST", "/apps/agent/upload", "/apps/agent/upload", h1, "", new_reader({}))
        assert.are.equal(411, parse_http_response(socket_writes[20]))
        assert.are.equal(0, #rpc_calls)

        -- 缺少 Content-Length -> 411
        HttpApp.handle(gateway_stub, 21, "POST", "/apps/agent/upload", "/apps/agent/upload", base_hdr, "", new_reader({}))
        assert.are.equal(411, parse_http_response(socket_writes[21]))

        -- 超过 64 MiB -> 413 且未调用读体或 http_open
        local read_called = false
        local h3 = table.copy(base_hdr)
        h3["content-length"] = tostring(64 * 1024 * 1024 + 1)
        HttpApp.handle(gateway_stub, 22, "POST", "/apps/agent/upload", "/apps/agent/upload", h3, "", function()
            read_called = true
            return "x"
        end)
        assert.are.equal(413, parse_http_response(socket_writes[22]))
        assert.is_false(read_called)
        assert.are.equal(0, #rpc_calls)

        -- 单用户并发达上限 4 -> 429
        gateway_stub.http_user_stream_counts.alice = 4
        HttpApp.handle(gateway_stub, 23, "GET", "/apps/agent/files", "/apps/agent/files", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        }, "", new_reader({}))
        assert.are.equal(429, parse_http_response(socket_writes[23]))
    end)

    it("下行背压：>= 2 MiB 暂停，慢速有进展跨过 30s 与 300s 仍完成；连续 30s 无进展才断连并 http_abort", function()
        local token = make_token("e")
        add_online_session(token, { username = "alice" })

        -- 场景 1：触发 2048 KiB 暂停后，期间每 5s 持续有字节发出，累计暂停 40s（跨 30s）且总时钟超 300s 仍不被误断
        local reads = 0
        local aborted = false
        socket_netstats[30] = { write = 0, wbuffer = 2048 * 1024 }
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    mode = "download",
                    status = 200,
                    headers = { ["content-type"] = "application/octet-stream" },
                    content_length = 8,
                }
            end
            if command == "http_read" then
                reads = reads + 1
                if reads == 1 then
                    socket_warnings[30](30, 2048)
                    return error_code.succ, { chunk = "1234", eof = false }
                end
                return error_code.succ, { chunk = "5678", eof = true }
            end
            if command == "http_abort" then
                aborted = true
                return error_code.succ, true
            end
        end

        local co = coroutine.create(function()
            HttpApp.handle(gateway_stub, 30, "GET", "/apps/agent/dl", "/apps/agent/dl", {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. token,
            }, "", new_reader({}))
        end)
        local ok, yielded = coroutine.resume(co)
        assert.is_true(ok)
        assert.are.equal("wait", yielded)
        assert.are.equal(1, reads)
        -- 连续推进 70 次 5s（合计 350s > 300s），每次有 20 KiB 进展 -> 不触发停滞断连
        for _ = 1, 70 do
            now_ticks = now_ticks + 500
            socket_netstats[30].write = socket_netstats[30].write + 20 * 1024
            socket_netstats[30].wbuffer = math.max(1024, socket_netstats[30].wbuffer - 20 * 1024)
            local latest = timers[#timers]
            assert.is_not_nil(latest)
            latest.fn()
            assert.are.equal("suspended", coroutine.status(co))
            assert.is_false(aborted)
        end
        -- 收到 size=0 唤醒后拉取第二块并完成
        socket_netstats[30].wbuffer = 0
        socket_warnings[30](30, 0)
        assert.are.equal("dead", coroutine.status(co))
        assert.is_false(aborted)
        local status, headers, body = parse_http_response(socket_writes[30])
        assert.are.equal(200, status)
        assert.are.equal("8", headers["content-length"])
        assert.are.equal("12345678", body)

        -- 场景 2：暂停期间 write / wbuffer 纹丝不动连续满 30s -> 断连并触发 http_abort，且不写 chunked 结束帧
        reads, aborted, timers, now_ticks = 0, false, {}, 100
        socket_netstats[31] = { write = 1024, wbuffer = 4096 * 1024 }
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    mode = "download",
                    status = 200,
                    headers = { ["content-type"] = "application/gzip" },
                }
            end
            if command == "http_read" then
                reads = reads + 1
                socket_warnings[31](31, 4096)
                return error_code.succ, { chunk = "part1", eof = false }
            end
            if command == "http_abort" then
                aborted = true
                return error_code.succ, true
            end
        end
        local co2 = coroutine.create(function()
            HttpApp.handle(gateway_stub, 31, "GET", "/apps/agent/archive", "/apps/agent/archive", {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. token,
            }, "", new_reader({}))
        end)
        ok, yielded = coroutine.resume(co2)
        assert.is_true(ok)
        assert.are.equal("wait", yielded)
        -- 25s 时尚未达到 30s 停滞阈值 -> 仍保持挂起
        for _ = 1, 5 do
            now_ticks = now_ticks + 500
            timers[#timers].fn()
            assert.are.equal("suspended", coroutine.status(co2))
        end
        -- 第 30s 仍零进展 -> 触发非让出 socket.shutdown 立即释放发送缓冲并 http_abort
        now_ticks = now_ticks + 500
        timers[#timers].fn()
        assert.are.equal("dead", coroutine.status(co2))
        assert.is_true(aborted)
        assert.is_true(socket_shutdowns[31])
        assert.is_nil(socket_writes[31]:find("0\r\n\r\n", 1, true))
        assert.is_nil(socket_shutdowns[30])
    end)

    it("chunked 下行中途报错直接断连且绝不写结尾 0\\r\\n\\r\\n，并触发 http_abort", function()
        local token = make_token("f")
        add_online_session(token, { username = "alice" })
        local reads, aborted = 0, false
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    mode = "download",
                    status = 200,
                    headers = { ["content-type"] = "application/gzip" },
                }
            end
            if command == "http_read" then
                reads = reads + 1
                if reads == 1 then
                    return error_code.succ, { chunk = "abc", eof = false }
                end
                return error_code.succ, { error = "archive read failed" }
            end
            if command == "http_abort" then
                aborted = true
                return error_code.succ, true
            end
        end

        HttpApp.handle(gateway_stub, 40, "GET", "/apps/agent/archive", "/apps/agent/archive", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        }, "", new_reader({}))
        local status, headers, body = parse_http_response(socket_writes[40])
        assert.are.equal(200, status)
        assert.are.equal("chunked", headers["transfer-encoding"])
        assert.are.equal("3\r\nabc\r\n", body)
        assert.is_nil(body:find("0\r\n\r\n", 1, true))
        assert.is_true(aborted)
        assert.is_nil(gateway_stub.http_streams[40])
        assert.are.equal(0, gateway_stub.http_stream_count)
    end)

    it("分块上传逐块发送并在提交后返回 201 JSON，中途客户端断连立即 http_abort", function()
        local token = make_token("9")
        add_online_session(token, { username = "alice" })
        local received, aborted = {}, false
        rpc_handler = function(_, command, ...)
            if command == "http_open" then
                return error_code.succ, { mode = "upload" }
            end
            if command == "http_write" then
                local _, _, _, _, chunk = ...
                received[#received + 1] = chunk
                return error_code.succ, { ok = true }
            end
            if command == "http_finish" then
                return error_code.succ, {
                    done = true,
                    status = 201,
                    headers = { ["content-type"] = "application/json; charset=utf-8" },
                    body = cjson.encode({ bytes = #table.concat(received) }),
                }
            end
            if command == "http_abort" then
                aborted = true
                return error_code.succ, true
            end
        end

        local payload = string.rep("z", 300 * 1024)
        HttpApp.handle(gateway_stub, 50, "POST", "/apps/agent/upload", "/apps/agent/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(#payload),
        }, payload:sub(1, 100), new_reader({ payload:sub(101, 200000), payload:sub(200001) }))
        local status, _, body = parse_http_response(socket_writes[50])
        assert.are.equal(201, status)
        assert.are.equal(#payload, cjson.decode(body).bytes)
        assert.are.equal(2, #received)
        assert.are.equal(256 * 1024, #received[1])
        assert.is_false(aborted)

        -- 慢速持续上传跨过 300s（无总时长帽）：每次读间隔 15s（< 30s 空闲）累计 360s 仍成功完成
        received, aborted, timers, now_ticks = {}, false, {}, 100
        local slow_chunks = {}
        for _ = 1, 24 do
            slow_chunks[#slow_chunks + 1] = string.rep("s", 16 * 1024)
        end
        local slow_idx = 0
        HttpApp.handle(gateway_stub, 52, "POST", "/apps/agent/upload", "/apps/agent/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(24 * 16 * 1024),
        }, "", function()
            slow_idx = slow_idx + 1
            now_ticks = now_ticks + 1500
            if slow_idx > #slow_chunks then error("eof") end
            return slow_chunks[slow_idx]
        end)
        local slow_status, _, slow_body = parse_http_response(socket_writes[52])
        assert.are.equal(201, slow_status)
        assert.are.equal(24 * 16 * 1024, cjson.decode(slow_body).bytes)
        assert.is_false(aborted)

        -- 中途断连 -> 触发 http_abort 且计数归零
        received, aborted = {}, false
        HttpApp.handle(gateway_stub, 51, "POST", "/apps/agent/upload", "/apps/agent/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = "1000000",
        }, "partial", new_reader({}))
        assert.is_true(aborted)
        assert.are.equal(0, gateway_stub.http_stream_count)
    end)

    it("响应头采用严格白名单，剥离 Set-Cookie 等危险头并无条件加装安全头与 CSP: sandbox", function()
        local token = make_token("8")
        add_online_session(token, { username = "alice" })

        -- 场景 1：done 响应试图返回 Set-Cookie、覆盖 CSP、Location、CORS 与多值表
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    done = true,
                    status = 200,
                    headers = {
                        ["Content-Type"] = "text/html; charset=utf-8",
                        ["ETag"] = '"etag-1"',
                        ["Set-Cookie"] = "skynet_session_v1=attacker; Path=/",
                        ["Content-Security-Policy"] = "default-src * 'unsafe-inline'",
                        ["Access-Control-Allow-Origin"] = "*",
                        ["Location"] = "https://evil.example/",
                        ["X-Custom"] = { "a", "b" },
                        ["Last-Modified"] = "Wed, 21 Oct 2026 07:28:00 GMT",
                    },
                    body = "<html><script>alert(1)</script></html>",
                }
            end
        end
        HttpApp.handle(gateway_stub, 60, "GET", "/apps/agent/page", "/apps/agent/page", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        }, "", new_reader({}))
        local status, headers = parse_http_response(socket_writes[60])
        assert.are.equal(200, status)
        assert.are.equal("text/html; charset=utf-8", headers["content-type"])
        assert.are.equal('"etag-1"', headers["etag"])
        assert.are.equal("Wed, 21 Oct 2026 07:28:00 GMT", headers["last-modified"])
        assert.are.equal("private, no-store", headers["cache-control"])
        assert.are.equal("nosniff", headers["x-content-type-options"])
        assert.are.equal("sandbox", headers["content-security-policy"])
        assert.are.equal("DENY", headers["x-frame-options"])
        assert.are.equal("no-referrer", headers["referrer-policy"])
        assert.is_nil(headers["set-cookie"])
        assert.is_nil(headers["access-control-allow-origin"])
        assert.is_nil(headers["location"])
        assert.is_nil(headers["x-custom"])

        -- 场景 2：流式下载响应同样剥离 Set-Cookie 并强制输出 sandbox CSP
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    mode = "download",
                    status = 200,
                    content_length = 4,
                    headers = {
                        ["content-type"] = "application/octet-stream",
                        ["content-disposition"] = 'attachment; filename="a.bin"',
                        ["cache-control"] = "private, max-age=30",
                        ["set-cookie"] = { "skynet_session_v1=attacker" },
                        ["content-security-policy"] = "default-src 'self'",
                    },
                }
            end
            if command == "http_read" then
                return error_code.succ, { chunk = "data", eof = true }
            end
        end
        HttpApp.handle(gateway_stub, 61, "GET", "/apps/agent/dl", "/apps/agent/dl", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
        }, "", new_reader({}))
        local dl_status, dl_headers, dl_body = parse_http_response(socket_writes[61])
        assert.are.equal(200, dl_status)
        assert.are.equal("data", dl_body)
        assert.are.equal('attachment; filename="a.bin"', dl_headers["content-disposition"])
        assert.are.equal("private, max-age=30", dl_headers["cache-control"])
        assert.are.equal("sandbox", dl_headers["content-security-policy"])
        assert.are.equal("nosniff", dl_headers["x-content-type-options"])
        assert.are.equal("DENY", dl_headers["x-frame-options"])
        assert.are.equal("no-referrer", dl_headers["referrer-policy"])
        assert.is_nil(dl_headers["set-cookie"])
    end)

    it("仅对已鉴权且已占名额后应用提前拒收排空剩余请求体，占名额前拒收直接关闭且受关服与 5s 空闲约束", function()
        local token = make_token("9")
        add_online_session(token, { username = "alice" })

        -- 场景 1：opened.done 提前拒收 413（20 MiB 请求体，已有 1024 字节在 buffered）-> 写完 413 后排空剩余并占槽位，排空完归零
        local total_20m = 20 * 1024 * 1024
        local buffered_head = string.rep("h", 1024)
        local drained = 0
        local seen_active_during_drain = 0
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    done = true,
                    status = 413,
                    headers = { ["content-type"] = "application/json; charset=utf-8" },
                    body = cjson.encode({ error = "超出存储上限" }),
                }
            end
        end
        HttpApp.handle(gateway_stub, 70, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(total_20m),
        }, buffered_head, function()
            seen_active_during_drain = gateway_stub.http_stream_count
            local step = math.min(1024 * 1024, (total_20m - #buffered_head) - drained)
            if step <= 0 then error("eof") end
            drained = drained + step
            return string.rep("x", step)
        end)
        local st1, _, body1 = parse_http_response(socket_writes[70])
        assert.are.equal(413, st1)
        assert.are.equal("超出存储上限", cjson.decode(body1).error)
        assert.are.equal(total_20m - #buffered_head, drained)
        assert.are.equal(1, seen_active_during_drain)
        assert.are.equal(0, gateway_stub.http_stream_count)
        assert.is_true(socket_invalid_map[70])
        assert.is_nil(socket_shutdowns[70])

        -- 场景 2：流写中途 res.done 提前拒收 413（已读入 pending 12 KiB）-> 仅排空 remaining - #pending
        local total_mid = 300 * 1024
        local mid_chunks = {
            string.rep("a", 268 * 1024), -- 超出 256 KiB 首批后在 pending 留 12 KiB
            string.rep("b", 32 * 1024),  -- 剩余未读字节
        }
        local mid_idx = 0
        local mid_drained = 0
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, { mode = "upload" }
            elseif command == "http_write" then
                return error_code.succ, {
                    done = true,
                    status = 413,
                    headers = { ["content-type"] = "application/json; charset=utf-8" },
                    body = cjson.encode({ error = "图片超过 2 MiB" }),
                }
            end
        end
        HttpApp.handle(gateway_stub, 71, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(total_mid),
        }, "", function()
            mid_idx = mid_idx + 1
            local piece = mid_chunks[mid_idx]
            if not piece then error("unexpected extra read beyond remaining - #pending") end
            if mid_idx >= 2 then mid_drained = mid_drained + #piece end
            return piece
        end)
        local st2, _, body2 = parse_http_response(socket_writes[71])
        assert.are.equal(413, st2)
        assert.are.equal("图片超过 2 MiB", cjson.decode(body2).error)
        assert.are.equal(32 * 1024, mid_drained)
        assert.are.equal(2, mid_idx)
        assert.are.equal(0, gateway_stub.http_stream_count)

        -- 场景 3：排空期间连续 5s 无新字节 -> 触发 socket.close（而非 socket.shutdown）唤醒读并保留 413 响应
        timers = {}
        rpc_handler = function(_, command)
            if command == "http_open" then
                return error_code.succ, {
                    done = true,
                    status = 413,
                    headers = { ["content-type"] = "application/json; charset=utf-8" },
                    body = cjson.encode({ error = "超时前已写出 413" }),
                }
            end
        end
        local co_drain = coroutine.create(function()
            HttpApp.handle(gateway_stub, 72, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. token,
                ["x-skynet-auth"] = "1",
                ["content-length"] = tostring(10 * 1024 * 1024),
            }, "", function()
                coroutine.yield("blocking_read")
                error("socket closed")
            end)
        end)
        local ok_c, y_c = coroutine.resume(co_drain)
        assert.is_true(ok_c)
        assert.are.equal("blocking_read", y_c)
        assert.are.equal(HttpApp.drain_idle_timeout_ticks, timers[#timers].ticks)
        -- 模拟 5s 空闲定时器触发：必须调用 socket.close 而非 socket.shutdown
        timers[#timers].fn()
        assert.is_true(socket_invalid_map[72])
        assert.is_nil(socket_shutdowns[72])
        assert.is_true(coroutine.resume(co_drain))
        assert.are.equal("dead", coroutine.status(co_drain))
        assert.are.equal(0, gateway_stub.http_stream_count)

        -- 场景 3b：5s 排空超时触发 close_fd_once（fd_closing=true）瞬间恰有边界 DATA 包返回且 left > 0 ->
        -- 必须立刻退出排空而不再次调用 readbytes（防止 Skynet socket.close 清理 socket_pool 后读协程永久挂死与槽位泄漏）
        timers = {}
        local race_reads = 0
        local close_count_before = #socket_closed
        local co_race = coroutine.create(function()
            HttpApp.handle(gateway_stub, 77, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. token,
                ["x-skynet-auth"] = "1",
                ["content-length"] = tostring(10 * 1024 * 1024),
            }, "", function()
                race_reads = race_reads + 1
                coroutine.yield("blocking_read_race")
                return "boundary-data-chunk"
            end)
        end)
        local ok_r, y_r = coroutine.resume(co_race)
        assert.is_true(ok_r)
        assert.are.equal("blocking_read_race", y_r)
        timers[#timers].fn()
        assert.is_true(socket_invalid_map[77])
        assert.is_true(coroutine.resume(co_race))
        assert.are.equal("dead", coroutine.status(co_race))
        assert.are.equal(1, race_reads)
        assert.are.equal(0, gateway_stub.http_stream_count)
        assert.are.equal(close_count_before + 1, #socket_closed)

        -- 场景 4：关服中立即停止排空
        local reads_on_close = 0
        rpc_handler = function(_, command)
            if command == "http_open" then
                gateway_stub.closing = true
                return error_code.succ, {
                    done = true,
                    status = 413,
                    headers = { ["content-type"] = "application/json; charset=utf-8" },
                    body = cjson.encode({ error = "closing" }),
                }
            end
        end
        HttpApp.handle(gateway_stub, 73, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(10 * 1024 * 1024),
        }, "", function()
            reads_on_close = reads_on_close + 1
            return "x"
        end)
        assert.are.equal(0, reads_on_close)
        gateway_stub.closing = false

        -- 场景 5：占名额前拒收（401、429、头判 >64 MiB 413）绝不排空，一次 readbytes 也不调
        local pre_slot_reads = 0
        local function forbid_read()
            pre_slot_reads = pre_slot_reads + 1
            return "x"
        end
        HttpApp.handle(gateway_stub, 74, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. make_token("0"),
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(10 * 1024 * 1024),
        }, "", forbid_read)
        assert.are.equal(401, parse_http_response(socket_writes[74]))

        HttpApp.handle(gateway_stub, 75, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(64 * 1024 * 1024 + 1),
        }, "", forbid_read)
        assert.are.equal(413, parse_http_response(socket_writes[75]))

        gateway_stub.http_stream_count = HttpApp.max_global_streams
        HttpApp.handle(gateway_stub, 76, "POST", "/apps/agent/files/upload", "/apps/agent/files/upload", {
            host = "127.0.0.1:18787",
            authorization = "Bearer " .. token,
            ["x-skynet-auth"] = "1",
            ["content-length"] = tostring(10 * 1024 * 1024),
        }, "", forbid_read)
        assert.are.equal(429, parse_http_response(socket_writes[76]))
        gateway_stub.http_stream_count = 0
        assert.are.equal(0, pre_slot_reads)
    end)

    it("HttpStream 通过导出类表挂载 abort 方法，且 download_meta.content_length 非法时直接返 502 并 http_abort", function()
        local token = make_token("7")
        add_online_session(token, { username = "alice" })

        -- 1. HttpStream 导出类表合规（实例不自挂函数字段）
        local s = HttpApp.Stream:new("http-1", 90, "alice", "sess-1")
        assert.is_nil(rawget(s, "abort"))
        assert.are.equal(HttpApp.Stream.abort, s.abort)
        assert.is_false(s.force_close)
        assert.is_false(s.fd_shutdown)

        -- 2. download_meta.content_length 为负数/字符串/小数 -> 返 502 并触发 http_abort，绝不静默降级为 chunked
        for idx, bad_len in ipairs({ -1, "12", 1.5 }) do
            local aborted = false
            rpc_handler = function(_, command)
                if command == "http_open" then
                    return error_code.succ, {
                        mode = "download",
                        status = 200,
                        content_length = bad_len,
                    }
                end
                if command == "http_abort" then
                    aborted = true
                    return error_code.succ, true
                end
            end
            local fd = 90 + idx
            HttpApp.handle(gateway_stub, fd, "GET", "/apps/agent/bad-len", "/apps/agent/bad-len", {
                host = "127.0.0.1:18787",
                authorization = "Bearer " .. token,
            }, "", new_reader({}))
            local st, hdrs = parse_http_response(socket_writes[fd])
            assert.are.equal(502, st)
            assert.is_nil(hdrs["transfer-encoding"])
            assert.is_true(aborted)
        end
    end)
end)
