local skynet = require("skynet")
local socket = require("skynet.socket")
local pb = require("pb")
local protoc = require("protoc")
local Frame = require("network.frame")
local hashing = require("helper.hash")
local gateway = require("testkit.gateway_socket")
local support = require("testkit.support")
local filesystem = require("agent_filesystem")

local M = {}

local ECHO_REQ_TYPE = "skynet.agent.v1.EchoRepeatReq"
local ECHO_RES_TYPE = "skynet.agent.v1.EchoRepeatRes"
local ECHO_NTF_TYPE = "skynet.agent.v1.EchoRepeatedNtf"
local ECHO_HASH_TO_NAME = {
    [hashing.fnv1a32(ECHO_RES_TYPE)] = { short = "EchoRepeatRes", full = ECHO_RES_TYPE, kind = Frame.response },
    [hashing.fnv1a32(ECHO_NTF_TYPE)] = { short = "EchoRepeatedNtf", full = ECHO_NTF_TYPE, kind = Frame.notification },
}

local function load_echo_state()
    local saved = pb.state(nil)
    local ok, err = pcall(function()
        protoc.reload()
        local compiler = protoc.new()
        compiler.include_imports = true
        compiler.paths = { "../server_template/tests/fixtures/echo" }
        compiler:loadfile("echo.proto")
    end)
    local echo_state = pb.state(saved)
    -- pb.load 会把全局只读指针改指向 echo_state；空载一次把 global_state 切回主协议状态。
    assert(pb.load(""))
    assert(ok, err)
    return echo_state
end

local function encode_echo_request(echo_state, args)
    local saved = pb.state(echo_state)
    local ok, encoded = pcall(pb.encode, ECHO_REQ_TYPE, args)
    pb.state(saved)
    assert(ok, encoded)
    return string.pack(">I4", hashing.fnv1a32(ECHO_REQ_TYPE)) .. encoded
end

local function decode_echo_body(echo_state, body, kind)
    local type_hash, offset = string.unpack(">I4", body)
    local meta = assert(ECHO_HASH_TO_NAME[type_hash], "未知 Echo 消息哈希: " .. tostring(type_hash))
    assert(meta.kind == kind, "Echo 消息方向不匹配")
    local saved = pb.state(echo_state)
    local ok, decoded = pcall(pb.decode, meta.full, body:sub(offset))
    pb.state(saved)
    assert(ok, decoded)
    return meta.short, decoded
end

function M.run(config)
    local clients = {}
    local function connect()
        local client = gateway.AgentSocket:new(config.gateway_url)
        clients[#clients + 1] = client
        return client:connect()
    end
    local function login(username)
        local client, snapshot = gateway.login(config.gateway_url, username)
        clients[#clients + 1] = client
        support.equal(#snapshot.chat_sessions, 0)
        return client
    end
    local function agents(status)
        local addresses = {}
        for index, address in status:gmatch("%.agent_(%d+) (:%x+) ready") do
            addresses[tonumber(index)] = address
        end
        return addresses
    end
    local ok, failure = xpcall(function()
        local output = support.control(config, "status", 500)
        for _, name in ipairs({
            "router", "websocket_1", "websocket_2", "gateway",
        }) do
            assert(output:match("%." .. name .. " :[%da-f]+ ready"), output)
        end
        support.contains(output, "<CMD OK>")
        assert(output:match("%.database :[%da-f]+ ready"), output)
        local app_status = support.console(18003, 'call .main "status"')
        assert(app_status:match("%.database :[%da-f]+ ready"), app_status)
        local center_status = support.console(18004, 'call .main "status"')
        assert(center_status:match("%.database :[%da-f]+ ready"), center_status)
        -- 使用与驱动字段同名的集合，验证节点隔离、条件更新和连接复用。
        local function database(port, args)
            return support.console(port, 'call .database ' .. args)
        end
        local insert = '"insert", "name", { _id = "shared", version = 1 }'
        support.contains(database(18004, insert), "2\t1")
        local app_read = database(18003, '"find_one", "name", { _id = "shared" }')
        support.contains(app_read, "1\t1")
        support.excludes(app_read, "version:")
        support.contains(database(18003, insert), "2\t1")
        local replace = '"replace_one", "name", { _id = "shared", version = 1 }, { _id = "shared", version = 2 }'
        support.contains(database(18003, replace), "2\t1")
        support.contains(database(18003, replace), "2\t0")
        support.contains(database(18004, '"find_one", "name", { _id = "shared" }'), "version:1")
        local initial = agents(app_status)
        support.equal(#initial, 2)
        local idle = gateway.open_account(config.gateway_url, "control-stream", gateway.fixture_password, true)
        clients[#clients + 1] = idle
        local streaming = login("control-stream")
        support.equal(idle:request("AgentSnapshotReq").ret, 1)
        local saved = streaming:send_message(nil, "[e2e:history-set]")
        support.equal(saved.messages[#saved.messages].content, "E2E 历史已保存")
        local script = assert(filesystem.realpath("../server_template/tests/fixtures/hotfix/client_runtime.lua"))
        support.contains(support.console(config.control_port, "inject .main " .. script), "CLIENT_HOTFIX_OK")
        support.contains(support.console(18003, "inject .main " .. script), "CLIENT_HOTFIX_OK")
        local selected = streaming:request("AgentSessionHistoryReq", { session_id = saved.id })
        support.equal(selected.ret, 1)
        support.equal(#selected.chat_session.session.messages, 2)
        support.equal(selected.chat_session.session.messages[2].content, "E2E 历史已保存")
        local history = streaming:send_message(saved.id, "[e2e:history-check]")
        support.equal(history.messages[#history.messages].content, "E2E 历史通过")
        streaming:request("AgentChatReq", { session_id = saved.id, text = "[e2e:stall]" })
        streaming:wait_for(function(event)
            return event.name == "AgentMessageDeltaNtf" and event.payload.delta ~= ""
        end)
        local header_waiting = login("control-peer")
        assert(header_waiting:request("AgentChatReq", { session_id = saved.id, text = "跨用户" }).ret ~= 1)
        header_waiting:request("AgentChatReq",
            { cloud_project = header_waiting:cloud_project(), text = "[e2e:header-stall]" })
        support.same(agents(support.console(18003, 'call .main "status"')), initial)
        support.until_true(function() return support.health(config.model_url).active_requests == 2 end,
            "关服前必须已有流读取和响应头等待中的模型 HTTP 请求")

        -- 慢排空验证：启动需要超过 5 秒排空的 Echo，在 Gateway 在线时关闭 App Center，
        -- 确认单阶段 close 期间 directory 心跳不断、排空结束前的最后通知送达客户端。
        local echo_request_id = assert(os.getenv("ECHO_TEST_REQUEST_ID"), "缺少慢排空测试 Echo 申请 ID")
        local admin = gateway.open_account(config.gateway_url, "fixture-reviewer", gateway.fixture_password)
        clients[#clients + 1] = admin
        support.equal(admin:request("AppCenterReviewReq", {
            app_id = "echo", request_id = echo_request_id, approve = true,
        }).ret, 1)
        support.until_true(function()
            local list = admin:request("AppCenterListReq")
            for _, item in ipairs(list.catalog or {}) do
                if item.app_id == "echo" and item.online then return true end
            end
            return false
        end, "Echo 应用未在预期时间内上线", 1500)

        local echo_state = load_echo_state()
        local echo_client = connect()
        local base_decode = echo_client.protocol.decode_msg
        echo_client.protocol.decode_msg = function(proto, data)
            local kind, id, app, body = Frame.unpack(data)
            if app == "echo" and kind ~= Frame.routing_error then
                local name, payload = decode_echo_body(echo_state, body, kind)
                return id, name, payload
            end
            return base_decode(proto, data)
        end
        local echo_auth_st, echo_auth = gateway.auth_post(config.gateway_url, "register", {
            username = "drain-observer",
            password = gateway.fixture_password,
        }, { bearer_mode = true })
        support.equal(echo_auth_st, 200)
        assert(echo_auth and echo_auth.ok == true)
        support.equal(echo_client:request("LoginReq", { ticket = echo_auth.ticket }).ret, 1)
        local req_id = echo_client:allocate_message_id()
        echo_client:send_frame(Frame.pack(
            Frame.request, req_id, "echo", encode_echo_request(echo_state, { item = { echo_value = "before-drain" } })
        ))
        local echo_res = echo_client:wait_for(function(event)
            return event.message_id == req_id and event.name == "EchoRepeatRes"
        end)
        support.equal(echo_res.payload.item.echo_value, "before-drain")
        local echo_ntf = echo_client:wait_for(function(event)
            return event.name == "EchoRepeatedNtf" and event.payload.item
                and event.payload.item.echo_value == "before-drain"
        end)
        support.equal(echo_ntf.payload.item.echo_value, "before-drain")

        local drain_started = skynet.now()
        support.contains(support.console(18004, 'call .main "shutdown"'), "<CMD OK>")
        local final_ntf = echo_client:wait_for(function(event)
            return event.name == "EchoRepeatedNtf" and event.payload.item
                and event.payload.item.echo_value == "drain-final"
        end, 1500)
        local elapsed_ticks = skynet.now() - drain_started
        assert(elapsed_ticks >= 500, "慢排空耗时应超过 5 秒，实际 ticks=" .. tostring(elapsed_ticks))
        support.equal(final_ntf.payload.item.echo_value, "drain-final")
        support.until_true(function()
            local fd = socket.open("127.0.0.1", 18004)
            if fd then
                socket.close(fd)
                return false
            end
            return true
        end, "应用中心应在慢排空完成后正常退出", 2000)

        support.control(config, "stop", nil, true)
        for _, client in ipairs({ idle, streaming, header_waiting, echo_client }) do
            support.equal(client:wait_for_close(), 1001)
        end
        support.until_true(function() return support.health(config.model_url).active_requests == 0 end,
            "退出前必须释放上游模型连接")
        support.equal(support.health(config.model_url).cancelled_requests, 2, "两个未完成请求都应关闭连接")
        print("服务控制、存量历史热修、慢排空(>5s)通知送达、关闭码与上游连接回收测试通过")
    end, debug.traceback)
    for _, client in ipairs(clients) do client:close() end
    assert(ok, failure)
end

return M
