local Scope = require("testkit.modules")
local error_code = require("error_code")
local Frame = require("network.frame")

describe("网关客户端路由服务", function()
    local scope, service, events, app_requests, disconnects, rpc_call_override

    before_each(function()
        events, app_requests, disconnects = {}, {}, {}
        rpc_call_override = nil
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
            client = false,
            ["client.user"] = false,
            ["etc.cfg"] = {
                agent_gateway = { instance = { client = 1, logind = 1, websocket = 3 } },
            },
            skynet = {
                localname = function(name)
                    return ({
                        [".app_routes"] = 80,
                        [".user_manager"] = 90,
                        [".logind_1"] = 20,
                        [".websocket_1"] = 100,
                        [".websocket_2"] = 200,
                        [".websocket_3"] = 300,
                    })[name]
                end,
                error = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call = function(address, command, ...)
                    if rpc_call_override then
                        local handled, code, result = rpc_call_override(address, command, ...)
                        if handled then return code, result end
                    end
                    if command == "session" then
                        return error_code.succ, true, false
                    end
                    if command == "subscribe" then
                        return error_code.succ, {
                            revision = 1,
                            apps = { {
                                app_id = "echo",
                                address = 50,
                                generation = "gen-1",
                                enabled = true,
                                key = "app-key",
                            } },
                        }
                    end
                    if command == "request" then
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
                    error("unexpected rpc.call: " .. tostring(command))
                end,
                call_no_timeout = function(address, command, ...)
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
        service = require("client"):new()
        service:init()
    end)

    after_each(function()
        scope:restore()
    end)

    local function identity_of(name)
        return { username = name, user_id = "id-" .. name }
    end

    it("登录只校验来源并绑定身份，不触发应用请求", function()
        assert.is_nil(service:open({ source = 10 }, "bad", 100, identity_of("alice"), "s1"))
        assert.is_nil(service:open({ source = 20 }, "bad", 10, identity_of("alice"), "s1"))
        assert.is_nil(service:open({ source = 20 }, "bad", 100, identity_of(""), "s1"))
        local identity = service:open({ source = 20 }, "a", 100, identity_of("alice"), "s1")
        assert.same({ user_id = "id-alice", username = "alice" }, identity)
        assert.same({}, app_requests)
    end)

    it("并发请求共享用户上下文，断开连接后丢弃迟到响应并通知应用断线", function()
        rpc_call_override = function(address, command, key, generation, identity, conn_id, body, draining)
            if command ~= "request" then return false end
            app_requests[#app_requests + 1] = {
                address = address,
                generation = generation,
                identity = identity,
                conn_id = conn_id,
                body = body,
                draining = draining,
                key = key,
            }
            coroutine.yield("reply")
            return true, error_code.succ, "reply:" .. body
        end
        local function start(id)
            service:open({ source = 20 }, id, 100, identity_of("alice"), "s1")
            return coroutine.create(function()
                service:handle_request({ source = 100 }, id, 2, "echo", "ping")
            end)
        end
        local first_conn, second_conn = start("a"), start("b")
        assert.same({ true, "reply" }, { coroutine.resume(first_conn) })
        assert.same({ true, "reply" }, { coroutine.resume(second_conn) })
        service:disconnect({ source = 100 }, "a")
        assert.is_true(coroutine.resume(first_conn))
        assert.is_true(coroutine.resume(second_conn))
        assert.are.equal(1, #events)
        assert.are.equal("b", events[1].id)
        assert.are.equal("reply:ping", events[1].body)
        assert.are.equal(1, #disconnects)
        assert.are.equal(50, disconnects[1].address)
        assert.are.equal("app-key", disconnects[1].args[1])
        assert.are.equal("a", disconnects[1].args[4])
    end)

    it("应用请求失败返回路由错误并保留登录身份，恢复后可重试", function()
        service:open({ source = 20 }, "a", 100, identity_of("alice"), "s1")
        rpc_call_override = function(_, command)
            if command == "request" then return true, error_code.call_fail end
            return false
        end
        service:handle_request({ source = 100 }, "a", 2, "echo", "ping")
        assert.are.equal(Frame.routing_error, events[#events].kind)
        assert.are.equal(error_code.call_fail, events[#events].body.ret)

        rpc_call_override = nil
        service:handle_request({ source = 100 }, "a", 3, "echo", "ping")
        assert.are.equal(Frame.response, events[#events].kind)
        assert.are.equal("reply:ping", events[#events].body)
    end)

    it("共享应用按每个请求绑定身份，推送按目标连接和用户投递并校验来源", function()
        service:sync_routes({ source = 80 }, {
            revision = 2,
            apps = {
                { app_id = "common", enabled = true, address = 77, generation = "g-common" },
            },
        })
        for _, name in ipairs({ "alice", "bob" }) do
            service:open({ source = 20 }, name, 100, identity_of(name), "s-" .. name)
            service:handle_request({ source = 100 }, name, 2, "common", "hi")
        end
        assert.are.equal("alice", app_requests[1].identity.username)
        assert.are.equal("bob", app_requests[2].identity.username)
        events = {}
        assert.has_error(function() service:publish({ source = 88 }, "common") end, "应用通知来源无效")
        service:publish({ source = 80 }, "common", "g-common", "alice", "ntf-1", "bob", 1)
        service:publish({ source = 80 }, "common", "g-common", "alice", "ntf-2", nil, 2)
        assert.are.equal(1, #events)
        assert.are.equal("alice", events[1].id)
        assert.are.equal("ntf-2", events[1].body)
    end)

    it("服务变更整表替换，拒绝过期快照、未授权更新和旧代次推送", function()
        service:open({ source = 20 }, "a", 100, identity_of("alice"), "s1")
        service:handle_request({ source = 100 }, "a", 1, "echo", "bind")
        local snapshot = {
            revision = 3,
            apps = { {
                app_id = "echo",
                address = 50,
                generation = "gen-1",
                enabled = false,
                notification = "ntf-disabled",
            } },
        }
        assert.has_error(function() service:sync_routes({ source = 100 }, snapshot) end, "应用目录来源无效")
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        snapshot.revision = 2
        snapshot.apps[1] = table.copy(snapshot.apps[1])
        snapshot.apps[1].enabled = true
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        service:handle_request({ source = 100 }, "a", 2, "echo", "blocked")
        assert.are.equal(Frame.routing_error, events[#events].kind)
        assert.are.equal(error_code.server_busy, events[#events].body.ret)

        snapshot.revision = 4
        snapshot.apps[1].generation = "gen-2"
        assert.is_true(service:sync_routes({ source = 80 }, snapshot))
        service:handle_request({ source = 100 }, "a", 3, "echo", "ok")
        assert.are.equal(Frame.response, events[#events].kind)

        local count = #events
        service:publish({ source = 80 }, "echo", "gen-1", "alice", "old", "a", 100)
        assert.are.equal(count, #events)
        service:publish({ source = 80 }, "echo", "gen-2", "alice", "new", "a", 1)
        assert.are.equal(count + 1, #events)
        assert.are.equal("new", events[#events].body)
    end)

    it("未知应用返回路由错误，重复登录关闭连接，Agent 专用连接不能访问其他应用", function()
        service:open({ source = 20 }, "a", 100, identity_of("alice"), "s1")
        service:handle_request({ source = 100 }, "a", 2, "unknown", "opaque")
        assert.are.equal(Frame.routing_error, events[#events].kind)
        assert.are.equal(error_code.invalid_param, events[#events].body.ret)

        service:handle_request({ source = 100 }, "a", 3, "login", "bad")
        assert.are.equal("close_connection", events[#events].command)

        service:open({ source = 20 }, "b", 100, identity_of("alice"), "s2", true)
        service:handle_request({ source = 100 }, "b", 4, "echo", "blocked")
        assert.are.equal(Frame.routing_error, events[#events].kind)
        assert.are.equal(error_code.invalid_param, events[#events].body.ret)
    end)

    it("忽略伪造来源和无效连接的请求，重启服务后保留相同用户 ID 绑定", function()
        local first = service:open({ source = 20 }, "a", 100, identity_of("alice"), "s1")
        local before = #events
        service:handle_request({ source = 999 }, "a", 1, "echo", "forged")
        service:handle_request({ source = 100 }, "missing", 2, "echo", "missing")
        assert.are.equal(before, #events)

        local restarted = require("client"):new()
        restarted:init()
        local second = restarted:open({ source = 20 }, "a", 100, identity_of("alice"), "s2")
        assert.are.equal(first.user_id, second.user_id)
    end)
end)
