local Scope = require("testkit.modules")
local error_code = require("error_code")
local Frame = require("network.frame")

describe("gateway.app_router 应用目录与路由转发", function()
    local scope, router, mock_gateway, writes, app_requests, center_requests, proxy_calls

    before_each(function()
        writes, app_requests, center_requests, proxy_calls = {}, {}, {}, {}
        local next_proxy = 50

        mock_gateway = {
            closing = false,
            connections = {},
            users = {},
            auth_store = {
                has_dirty_permissions = function() return false end,
                reconcile_permissions = function() return true end,
                platform_request = function(_, session_id, name, args)
                    return { ret = error_code.succ, session_id = session_id, name = name, args = args }
                end,
            },
            write_frame = function(_, connection, message_id, app_id, kind, body)
                local payload = body
                if kind == Frame.routing_error then
                    payload = { ret = body:byte(), message = body:sub(2) }
                end
                writes[#writes + 1] = {
                    id = connection.id,
                    message_id = message_id,
                    app_id = app_id,
                    kind = kind,
                    body = payload,
                }
                return true
            end,
        }

        scope = Scope.new({
            ["gateway.app_router"] = false,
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
            ["platform.nodes"] = {
                key = function() return "cluster-key" end,
                application = function(id, endpoint)
                    proxy_calls[#proxy_calls + 1] = { id = id, endpoint = endpoint }
                    next_proxy = next_proxy + 1
                    return next_proxy
                end,
            },
            ["skynet.cluster"] = {
                register = function() end,
                proxy = function() return 80 end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                fork = function() end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call = function(_, command)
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
                    error("unexpected rpc.call: " .. tostring(command))
                end,
                call_no_timeout = function(address, command, key, generation, identity, body)
                    assert.are.equal("request", command)
                    center_requests[#center_requests + 1] = {
                        address = address,
                        key = key,
                        generation = generation,
                        identity = identity,
                        body = body,
                    }
                    return error_code.succ, "center:" .. body
                end,
                call_timeout = function(ticks, address, command, key, generation, identity, body)
                    assert.are.equal(1500, ticks)
                    assert.are.equal("request", command)
                    app_requests[#app_requests + 1] = {
                        address = address,
                        key = key,
                        generation = generation,
                        identity = identity,
                        body = body,
                    }
                    if body == "draining" then
                        return error_code.succ, nil, error_code.server_busy
                    end
                    return error_code.succ, "reply:" .. body
                end,
            },
        })
        router = require("gateway.app_router"):new(mock_gateway)
        router:init()
    end)

    after_each(function()
        scope:restore()
    end)

    local function bind_user(name, conn_id, permissions)
        local conn = { id = conn_id, username = name, session_id = "s-" .. name, targets = {} }
        local user = mock_gateway.users[name] or {
            identity = { username = name, user_id = "id-" .. name },
            permissions = permissions or { system_role = "user" },
            connections = {},
        }
        user.connections[conn_id] = conn
        mock_gateway.users[name] = user
        mock_gateway.connections[conn_id] = conn
        return conn, user
    end

    it("缓存 (app_id, endpoint) 集群代理并在应用下线或排空时当场拒绝新请求", function()
        assert.are.equal(1, #proxy_calls)
        local conn, user = bind_user("alice", "1")
        router:handle_request(conn, user, 1, "echo", "hello")
        assert.are.equal(1, #app_requests)
        assert.are.equal("reply:hello", writes[1].body)

        -- 路由表尚未撤回时，若远端 app_endpoint 已开始排空，应将 server_busy 透传为可重试的“应用服务已下线”。
        writes = {}
        router:handle_request(conn, user, 2, "echo", "draining")
        assert.are.equal(2, #app_requests)
        assert.are.equal(Frame.routing_error, writes[1].kind)
        assert.are.equal(error_code.server_busy, writes[1].body.ret)
        assert.are.equal("应用服务已下线", writes[1].body.message)

        assert.is_true(router:update("cluster-key", {
            epoch = "e1",
            revision = 2,
            apps = {
                { app_id = "app-center", generation = "e1", enabled = true, notification = "ntf-center" },
                {
                    app_id = "echo",
                    endpoint = "127.0.0.1:21001",
                    generation = "gen-1",
                    enabled = false,
                    transition = "disabling",
                    key = "app-key",
                    notification = "ntf-echo-off",
                },
            },
        }))
        assert.are.equal(1, #proxy_calls)
        writes = {}
        router:handle_request(conn, user, 3, "echo", "blocked")
        assert.are.equal(2, #app_requests)
        assert.are.equal(Frame.routing_error, writes[1].kind)
        assert.are.equal(error_code.server_busy, writes[1].body.ret)

        assert.is_true(router:update("cluster-key", {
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
        assert.are.equal("127.0.0.1:21002", proxy_calls[2].endpoint)

        -- 同端点重建 Pod（enabled 保持 true 但 generation 变化）也应向在线连接推送恢复通知。
        writes = {}
        assert.is_true(router:update("cluster-key", {
            epoch = "e1",
            revision = 4,
            apps = {
                { app_id = "app-center", generation = "e1", enabled = true, notification = "ntf-center" },
                {
                    app_id = "echo",
                    endpoint = "127.0.0.1:21002",
                    generation = "gen-3",
                    enabled = true,
                    key = "app-key-2",
                    notification = "ntf-echo-gen3",
                },
            },
        }))
        assert.are.equal(1, #writes)
        assert.are.equal(Frame.notification, writes[1].kind)
        assert.are.equal("ntf-echo-gen3", writes[1].body)
    end)

    it("统一转发 app-center、业务应用与 user-management 请求", function()
        local conn, user = bind_user("alice", "1", { system_role = "user", app_admin_ids = { "app-center" } })
        router:handle_request(conn, user, 1, "app-center", "list")
        assert.are.equal(1, #center_requests)
        assert.is_true(center_requests[1].identity.administrator)
        assert.are.equal("center:list", writes[1].body)

        router:handle_request(conn, user, 2, "user-management", "UserManagementSelfReq")
        assert.are.equal("UserManagementSelfRes", writes[2].body)

        router:handle_request(conn, user, 3, "user-management", "bad")
        assert.are.equal(Frame.routing_error, writes[3].kind)
        assert.are.equal(error_code.invalid_param, writes[3].body.ret)
    end)

    it("publish_batch 按应用代次与密钥向已绑定该应用的用户连接推送通知", function()
        local c1, u1 = bind_user("alice", "1")
        bind_user("alice", "2")
        router:handle_request(c1, u1, 1, "echo", "bind")
        writes = {}

        assert.is_false(router:publish_batch("echo", "gen-1", "wrong-key", { { username = "alice", body = "n1" } }))
        assert.is_false(router:publish_batch("app-center", "e1", "cluster-key", { { username = "alice", body = "n1" } }))
        assert.is_true(router:publish_batch("echo", "gen-1", "app-key", {
            { username = "alice",   body = "n1" },
            { username = "offline", body = "ignored" },
        }))
        assert.are.equal(1, #writes)
        assert.are.equal("1", writes[1].id)
        assert.are.equal(Frame.notification, writes[1].kind)
        assert.are.equal("n1", writes[1].body)
    end)

    it("test_scope 请求动态核验最新权限，撤权后立即拒绝路由", function()
        assert.is_true(router:update("cluster-key", {
            epoch = "e1",
            revision = 2,
            apps = {
                { app_id = "app-center", generation = "e1", enabled = true, notification = "ntf-center" },
            },
            test_apps = {
                {
                    app_id = "notes",
                    endpoint = "127.0.0.1:21099",
                    generation = "gen-test-1",
                    enabled = true,
                    key = "test-key",
                    notification = "ntf-notes-test",
                },
            },
        }))
        local conn, user = bind_user("dev", "10", { system_role = "user", app_admin_ids = { "notes" } })
        conn.test_scope = { app_id = "notes", as_admin = true }

        writes = {}
        app_requests = {}
        router:handle_request(conn, user, 1, "notes", "ping")
        assert.are.equal(1, #app_requests)
        assert.is_true(app_requests[1].identity.administrator)

        -- 权限被动态收回后，即使连接尚未断开也会立即拒绝路由
        user.permissions = { system_role = "user", app_admin_ids = {} }
        writes = {}
        router:handle_request(conn, user, 2, "notes", "ping")
        assert.are.equal(1, #app_requests)
        assert.are.equal(Frame.routing_error, writes[1].kind)
        assert.matches("失去该应用管理权限", writes[1].body.message)
    end)

    it("reconcile_permissions 前置查库让出期间登出或换代次时，返回后立即拦截或使用最新路由", function()
        local conn, user = bind_user("alice", "20")
        mock_gateway.auth_store.has_dirty_permissions = function() return true end

        -- 场景 1：对账让出期间连接已断开 -> 直接返回，既不发应用 RPC 也不写回包
        mock_gateway.auth_store.reconcile_permissions = function()
            mock_gateway.connections[conn.id] = nil
            return true
        end
        writes, app_requests = {}, {}
        router:handle_request(conn, user, 1, "echo", "after-logout")
        assert.are.equal(0, #app_requests)
        assert.are.equal(0, #writes)

        -- 场景 2：对账让出期间应用已下线 -> 随后读取最新 route_table，当场返回 server_busy，不向旧地址发 RPC
        conn, user = bind_user("alice", "21")
        mock_gateway.auth_store.reconcile_permissions = function()
            router:update("cluster-key", {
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
            })
            return true
        end
        writes, app_requests = {}, {}
        router:handle_request(conn, user, 2, "echo", "after-offline")
        assert.are.equal(0, #app_requests)
        assert.are.equal(Frame.routing_error, writes[#writes].kind)
        assert.are.equal(error_code.server_busy, writes[#writes].body.ret)

        -- 场景 3：update 拒绝空串或错误集群密钥
        assert.has_error(function()
            router:update("wrong-key", { epoch = "e1", revision = 3, apps = {} })
        end)
    end)
end)
