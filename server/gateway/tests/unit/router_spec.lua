local Scope = require("testkit.modules")
local error_code = require("error_code")
local Frame = require("network.frame")

describe("网关单实例 .router 路由服务", function()
    local scope, service, events, app_requests, center_requests, disconnects, touches
    local proxy_calls, rpc_call_override, ticket_logins, touch_confirmed, now_sec, now_ticks, original_time

    before_each(function()
        events, app_requests, center_requests, disconnects, touches, proxy_calls = {}, {}, {}, {}, {}, {}
        rpc_call_override, ticket_logins, touch_confirmed = nil, {}, true
        now_sec, now_ticks = 1700000000, 100
        original_time = os.time
        os.time = function() return now_sec end

        local next_proxy = 50
        scope = Scope.new({
            ["network.protocol"] = {
                new = function()
                    return {
                        init = function() end,
                        decode_body = function(_, body)
                            if body == "bad" then error("bad body") end
                            return body, {}
                        end,
                        encode_body = function(_, name) return name end,
                    }
                end,
            },
            ["network.nodes"] = {
                key = function() return "cluster-key" end,
                application = function(id, endpoint)
                    proxy_calls[#proxy_calls + 1] = { id = id, endpoint = endpoint }
                    next_proxy = next_proxy + 1
                    return next_proxy
                end,
            },
            ["skynet.cluster"] = {
                register = function() end,
                proxy = function(peer, name)
                    assert.are.equal("center", peer)
                    assert.are.equal("@center", name)
                    return 80
                end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "boot" end,
                hexencode = function(v) return v end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            router = false,
            skynet = {
                now = function() return now_ticks end,
                localname = function(name)
                    if name == ".user_manager" then return 40 end
                end,
                sleep = function() end,
                fork = function() end,
                error = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call = function(address, command, ...)
                    if rpc_call_override then
                        local handled, code, result, extra = rpc_call_override(address, command, ...)
                        if handled then return code, result, extra end
                    end
                    if address == ".user_manager" and command == "login" then
                        local ticket = ...
                        local reply = ticket_logins[ticket]
                        ticket_logins[ticket] = nil
                        return error_code.succ,
                            reply or { ret = error_code.fail, error = { message = "invalid ticket" } }
                    end
                    if address == ".user_manager" and command == "touch_sessions" then
                        local batch = ...
                        touches[#touches + 1] = batch
                        if not touch_confirmed then return error_code.succ, 0, false end
                        return error_code.succ, #batch, true
                    end
                    if command == "directory" then
                        return error_code.succ, {
                            epoch = "e1",
                            revision = 1,
                            apps = {
                                {
                                    app_id = "app-center",
                                    generation = "e1",
                                    enabled = true,
                                    notification = "ntf-center",
                                    offline_notification = "ntf-center-off",
                                },
                                {
                                    app_id = "echo",
                                    endpoint = "127.0.0.1:21001",
                                    generation = "gen-1",
                                    enabled = true,
                                    key = "app-key",
                                    notification = "ntf-echo",
                                    offline_notification = "ntf-echo-off",
                                },
                            },
                        }
                    end
                    if command == "request" then
                        if address == 80 then
                            local key, boot, generation, identity, conn_id, body = ...
                            center_requests[#center_requests + 1] = {
                                key = key,
                                boot = boot,
                                generation = generation,
                                identity = identity,
                                conn_id = conn_id,
                                body = body,
                            }
                            return error_code.succ, "center:" .. body
                        end
                        local key, generation, identity, conn_id, body, draining = ...
                        app_requests[#app_requests + 1] = {
                            address = address,
                            generation = generation,
                            identity = identity,
                            conn_id = conn_id,
                            body = body,
                            draining = draining,
                            key = key,
                        }
                        return error_code.succ, "reply:" .. body
                    end
                    error("unexpected rpc.call: " .. tostring(address) .. "." .. tostring(command))
                end,
                call_no_timeout = function(address, command, ...)
                    return require("rpc").call(address, command, ...)
                end,
                call_timeout = function(_, address, command, ...)
                    return require("rpc").call(address, command, ...)
                end,
                send = function(address, command, ...)
                    if command == "disconnect" then
                        disconnects[#disconnects + 1] = { address = address, args = { ... } }
                        return error_code.succ
                    end
                    if command == "send_response" then
                        local id, seq, app_id, kind, body = ...
                        local payload = body
                        if kind == Frame.routing_error then
                            payload = { ret = body:byte(), message = body:sub(2) }
                        end
                        events[#events + 1] = {
                            address = address,
                            command = command,
                            id = id,
                            seq = seq,
                            app_id = app_id,
                            kind = kind,
                            body = payload,
                        }
                        return error_code.succ
                    end
                    events[#events + 1] = { address = address, command = command, args = { ... } }
                    return error_code.succ
                end,
            },
        })
        service = require("router"):new()
        service:init()
    end)

    after_each(function()
        os.time = original_time
        scope:restore()
    end)

    local next_ticket = 0
    local function open_conn(name, id, opts)
        opts = opts or {}
        next_ticket = next_ticket + 1
        local ticket = "ticket-" .. next_ticket
        ticket_logins[ticket] = {
            ret = error_code.succ,
            identity = { username = name, user_id = "id-" .. name },
            session = opts.session or ("s-" .. name),
            permissions = opts.permissions or { system_role = "user" },
            perm_version = opts.perm_version or 1,
            expires_at = opts.expires_at or (now_sec + 7 * 86400),
            absolute_expires_at = opts.absolute_expires_at or (now_sec + 30 * 86400),
            persistent = opts.persistent ~= false,
            agent = opts.agent == true,
        }
        return service:open({ source = opts.ws or 100 }, ticket, id)
    end

    it("缓存 (app_id, endpoint) 集群代理，目录更新不变地址时不重复建代理", function()
        assert.are.equal(1, #proxy_calls)
        assert.same({ id = "echo", endpoint = "127.0.0.1:21001" }, proxy_calls[1])
        -- 相同 endpoint 的新版本快照直接复用原代理。
        assert.is_true(service:update({}, "cluster-key", "boot", {
            epoch = "e1",
            revision = 2,
            apps = {
                { app_id = "app-center", generation = "e1", enabled = true, notification = "ntf-center" },
                {
                    app_id = "echo",
                    endpoint = "127.0.0.1:21001",
                    generation = "gen-1",
                    enabled = false,
                    key = "app-key",
                    notification = "ntf-echo-off",
                },
            },
        }))
        assert.are.equal(1, #proxy_calls)
        -- 端口变化时才重建代理。
        assert.is_true(service:update({}, "cluster-key", "boot", {
            epoch = "e1",
            revision = 3,
            apps = {
                { app_id = "app-center", generation = "e1", enabled = true, notification = "ntf-center" },
                {
                    app_id = "echo",
                    endpoint = "127.0.0.1:21002",
                    generation = "gen-2",
                    enabled = true,
                    key = "app-key-2",
                    notification = "ntf-echo-on",
                },
            },
        }))
        assert.are.equal(2, #proxy_calls)
        assert.same({ id = "echo", endpoint = "127.0.0.1:21002" }, proxy_calls[2])
    end)

    it("业务热路径完全本地校验权限与过期，不调用 user_manager；权限推送立即生效", function()
        open_conn("alice", "c1", { permissions = { system_role = "user" } })
        service:handle_request({ source = 100 }, "alice", "c1", 1, "echo", "hi")
        assert.is_false(app_requests[1].identity.administrator)
        -- app-center 直接调用 self.center，不再经虚假端口。
        service:handle_request({ source = 100 }, "alice", "c1", 2, "app-center", "list")
        assert.is_false(center_requests[1].identity.administrator)

        -- 管理员改权限主动推送到 .router 后，立刻生效并下发通知；旧版本号与伪造来源被忽略。
        service:user_permissions_changed({ source = 999 }, "alice", { system_role = "super_admin" }, 99)
        assert.are.equal("user", service.users.alice.permissions.system_role)
        service:user_permissions_changed({ source = 40 }, "alice",
            { system_role = "user", app_admin_ids = { "echo", "app-center" } }, 2)
        assert.are.equal("user-management", events[#events].app_id)
        assert.are.equal(Frame.notification, events[#events].kind)
        -- 迟到的低版本登录快照或权限推送不得覆盖新权限。
        service:user_permissions_changed({ source = 40 }, "alice", { system_role = "user" }, 1)
        open_conn("alice", "c2", { permissions = { system_role = "user" }, perm_version = 1 })
        assert.same({ system_role = "user", app_admin_ids = { "echo", "app-center" } }, service.users.alice.permissions)

        service:handle_request({ source = 100 }, "alice", "c1", 3, "echo", "hi2")
        assert.is_true(app_requests[2].identity.administrator)
        service:handle_request({ source = 100 }, "alice", "c1", 4, "app-center", "list2")
        assert.is_true(center_requests[2].identity.administrator)
    end)

    it("同会话多连接共享滑动窗口，刷盘失败保留待写并在 close() 同步补写", function()
        open_conn("alice", "host", {
            session = "sess-1",
            persistent = true,
            expires_at = now_sec + 7 * 86400,
            absolute_expires_at = now_sec + 30 * 86400,
        })
        open_conn("alice", "agent", {
            session = "sess-1",
            persistent = true,
            agent = true,
            expires_at = now_sec + 7 * 86400,
            absolute_expires_at = now_sec + 30 * 86400,
        })
        -- 6 天后仅 Agent 连接活跃，宿主连接滑动窗口同步延长，第 8 天不误踢。
        now_sec = now_sec + 6 * 86400
        service:handle_request({ source = 100 }, "alice", "agent", 1, "agent", "ping")
        now_sec = now_sec + 2 * 86400
        service:handle_request({ source = 100 }, "alice", "host", 2, "echo", "still-valid")
        assert.are.equal(1, #app_requests)

        -- DB 写失败时保留 pending_touches，close() 时同步补刷。
        touch_confirmed = false
        service:_flush_touches()
        assert.are.equal(1, #touches)
        assert.is_not_nil(service.pending_touches["sess-1"])

        touch_confirmed = true
        service:close()
        assert.are.equal(2, #touches)
        assert.is_nil(service.pending_touches["sess-1"])
    end)

    it("本地拦截过期会话并立即摘除，后续排队请求不再转发", function()
        open_conn("alice", "c1", {
            session = "sess-1",
            persistent = true,
            expires_at = now_sec + 7 * 86400,
            absolute_expires_at = now_sec + 30 * 86400,
        })
        now_sec = now_sec + 3600
        service:handle_request({ source = 100 }, "alice", "c1", 1, "echo", "ping")
        assert.are.equal(0, #touches)
        service:_flush_touches()
        assert.are.equal(1, #touches)
        assert.same({ { id = "sess-1", last_used_at = now_sec } }, touches[1])

        -- 超过绝对上限后本地立即摘除连接并关闭，不再访问应用。
        now_sec = now_sec + 30 * 86400
        local before = #app_requests
        service:handle_request({ source = 100 }, "alice", "c1", 2, "echo", "late")
        assert.are.equal(before, #app_requests)
        assert.are.equal("close_connection", events[#events].command)
        assert.is_nil(service.users.alice)
    end)

    it("应用直推 publish 按 app_id + generation + key 校验来源并投递目标连接", function()
        open_conn("alice", "c1")
        open_conn("alice", "c2")
        service:handle_request({ source = 100 }, "alice", "c1", 1, "echo", "bind")
        events = {}
        assert.is_false(service:publish({}, "echo", "gen-1", "wrong-key", "alice", "bad", nil))
        assert.is_false(service:publish({}, "echo", "old-gen", "app-key", "alice", "bad", nil))
        assert.is_false(service:publish({}, "app-center", "e1", "app-key", "alice", "bad", nil))
        assert.are.equal(0, #events)

        assert.is_true(service:publish({}, "echo", "gen-1", "app-key", "alice", "ntf-1", "c2"))
        assert.are.equal(0, #events)
        assert.is_true(service:publish({}, "echo", "gen-1", "app-key", "alice", "ntf-2", nil))
        assert.are.equal(1, #events)
        assert.are.equal("c1", events[1].id)
        assert.are.equal("ntf-2", events[1].body)
    end)

    it("最后一条连接断开时清理 self.users，session_expired 立即摘除连接并建立短时吊销屏障", function()
        open_conn("alice", "c1", { session = "s1", ws = 100 })
        open_conn("alice", "c2", { session = "s1", ws = 200 })
        open_conn("alice", "c3", { session = "s2", ws = 100 })
        service:handle_request({ source = 100 }, "alice", "c1", 1, "echo", "bind")
        events = {}

        -- 伪造来源不得触发 session_expired。
        service:session_expired({ source = 999 }, "alice", "s1")
        assert.are.equal(0, #events)

        service:session_expired({ source = 40 }, "alice", "s1")
        local closed_ids = {}
        for _, event in ipairs(events) do
            if event.command == "close_connection" then closed_ids[event.args[1]] = true end
        end
        assert.same({ c1 = true, c2 = true }, closed_ids)
        -- c1、c2 已立即摘除并通知应用断开，排队请求不再执行。
        assert.are.equal(1, #disconnects)
        local before = #app_requests
        service:handle_request({ source = 100 }, "alice", "c1", 2, "echo", "queued")
        assert.are.equal(before, #app_requests)
        -- 迟到的同 session open 被吊销屏障拦截。
        local late = open_conn("alice", "c4", { session = "s1", ws = 100 })
        assert.are_not.equal(error_code.succ, late.ret)

        -- websocket 随后上报的 disconnect 幂等无副作用；支持仅传 connection_id 清理。
        service:disconnect({ source = 100 }, "alice", "c1")
        assert.are.equal(1, #disconnects)
        service:disconnect({ source = 100 }, nil, "c3")
        assert.is_nil(service.users.alice)
    end)

    it("publish_batch 校验应用代次与密钥并按顺序批量投递给对应用户连接", function()
        assert.are.equal(error_code.succ, open_conn("alice", "c1", { session = "s1" }).ret)
        assert.are.equal(error_code.succ, open_conn("bob", "c2", { session = "s2" }).ret)
        service.users.alice.connections.c1.targets.echo = "gen-1"
        service.users.bob.connections.c2.targets.echo = "gen-1"

        assert.is_false(service:publish_batch({}, "echo", "gen-1", "wrong-key", {
            { username = "alice", body = "n1" },
        }))
        assert.are.equal(0, #events)

        assert.is_true(service:publish_batch({}, "echo", "gen-1", "app-key", {
            { username = "alice",   body = "n1" },
            { username = "offline", body = "ignored" },
            { username = "bob",     body = "n2",     connection = "c2" },
            { username = "bob",     body = "n3",     connection = "other" },
        }))
        assert.are.equal(2, #events)
        assert.are.equal("c1", events[1].id)
        assert.are.equal(Frame.notification, events[1].kind)
        assert.are.equal("n1", events[1].body)
        assert.are.equal("c2", events[2].id)
        assert.are.equal(Frame.notification, events[2].kind)
        assert.are.equal("n2", events[2].body)
    end)
end)
