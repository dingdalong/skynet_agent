local Scope = require("testkit.modules")
local error_code = require("error_code")
require("helper.protobuf").load("../../common/proto", "gateway.proto")
local codec = require("network.protocol"):new()
codec:init("login")
local login = codec:encode_body("LoginReq", { username = "alice", password = "fixture-password" })

describe("logind", function()
    local scope, instance, calls, fail, open_callback, write_callback
    before_each(function()
        calls, fail = {}, {}
        open_callback, write_callback = nil, nil
        scope = Scope.new({
            ["etc.cfg"] = { agent_gateway = { socket = { max_message_bytes = 500000 } } },
            ["logind"] = false,
            ["log"] = false,
            skynet = { error = function() end },
            ["rpc"] = {
                call_timeout = function(_, address, command, name)
                    assert.are.equal(".user_manager", address)
                    assert.are.equal("login", command)
                    if fail.identity then return error_code.call_fail end
                    return error_code.succ,
                        { ret = 1, identity = { username = name, user_id = "user" }, session = "session" }
                end,
                call = function(address, command, ...)
                    local args = table.pack(...)
                    calls[#calls + 1] = { address, command, ... }
                    if command == "open" and open_callback then open_callback(args[1]) end
                    if command == "send_response" and write_callback then write_callback() end
                    if fail[command] then return table.unpack(fail[command]) end
                    return error_code.succ, command == "open" and { user_id = "user", sessions = {} } or true
                end,
                send = function(address, command, ...) calls[#calls + 1] = { address, command, ... } end,
            },
        })
        instance = require("logind"):new()
        instance:init({ client_services = { 11, 12 } })
    end)
    after_each(function() scope:restore() end)

    it("按用户名固定路由并按 open、绑定、响应编排登录", function()
        assert.is_true(instance:handle_request({ source = 20 }, "c1", 1, "login", login))
        assert.same({ 12, "open", "c1", 20, { username = "alice", user_id = "user" }, "session" }, calls[1])
        assert.same({ 20, "bind_client", "c1", 12 }, calls[2])
        assert.are.equal("send_response", calls[3][2])
        assert.are.equal(error_code.succ, select(2, codec:decode_body(calls[3][7], "Res")).ret)
        instance:handle_request({ source = 20 }, "c2", 1, "login", login)
        assert.are.equal(12, calls[4][1])
    end)
    it("无法确认持久身份时拒绝登录并允许重试", function()
        fail.identity = true
        instance:handle_request({ source = 20 }, "c", 1, "login", login)
        local _, result = codec:decode_body(calls[1][7], "Res")
        assert.are.equal(error_code.call_fail, result.ret)
        assert.is_true(result.error.retryable)
        assert.are.equal("close_connection", calls[2][2])
    end)
    it("初始化失败清理客户端上下文后写入失败响应并关闭", function()
        fail.open = { error_code.call_fail }
        instance:handle_request({ source = 20 }, "c", 1, "login", login)
        assert.are.equal("disconnect", calls[2][2])
        assert.are.equal("send_response", calls[3][2])
        assert.are.equal("close_connection", calls[4][2])
    end)
    it("绑定失败回收新连接，绑定后写入失败不重复回收", function()
        fail.bind_client = { error_code.succ, false }
        instance:handle_request({ source = 20 }, "c", 1, "login", login)
        assert.are.equal("disconnect", calls[3][2])
        calls, fail = {}, { send_response = { error_code.call_fail } }
        assert.is_false(instance:handle_request({ source = 20 }, "d", 1, "login", login))
        assert.are.equal(3, #calls)
    end)
    it("等待失败响应真正写入后才关闭", function()
        write_callback = function() coroutine.yield("writing") end
        local co = coroutine.create(function()
            instance:handle_request({ source = 20 }, "c", 1, "AgentChatReq", {})
        end)
        assert.same({ true, "writing" }, { coroutine.resume(co) })
        assert.are.equal(1, #calls)
        assert.is_true(coroutine.resume(co))
        assert.are.equal("close_connection", calls[2][2])
    end)
    it("一个连接等待 open 时另一个连接独立完成", function()
        open_callback = function(id) if id == "a" then coroutine.yield("opening") end end
        local co = coroutine.create(function()
            instance:handle_request({ source = 20 }, "a", 1, "login", login)
        end)
        assert.same({ true, "opening" }, { coroutine.resume(co) })
        assert.is_true(instance:handle_request({ source = 21 }, "b", 1, "login", login))
        assert.is_true(coroutine.resume(co))
    end)
end)
