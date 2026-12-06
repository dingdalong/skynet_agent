local skynet = require("skynet")
local rpc = require("rpc")
local error_code = require("error_code")
local Frame = require("network.frame")

local router = assert(tonumber((...)))
local responses = 0
local notifications = 0
local errors = 0
local waiters = {}
local running = false

skynet.start(function()
    skynet.dispatch("lua", function(_, _, cmd, ...)
        if cmd == "open_users" then
            local first, last = ...
            for i = first, last do
                local conn_id = "c" .. i
                local code, res = rpc.call(router, "open", "ticket-" .. i, conn_id)
                assert(code == error_code.succ and res and res.ret == error_code.succ, "open failed")
                -- 预热每个用户对 agent 应用的路由绑定，使 publish_batch 投递到对应连接。
                local co = coroutine.running()
                waiters[conn_id .. ":1"] = co
                rpc.send(router, "handle_request", "bench_u" .. i, conn_id, 1, "agent", "warmup")
                skynet.wait(co)
            end
            skynet.ret(skynet.pack(true))
        elseif cmd == "send_response" then
            local conn_id, msg_id, _, kind = ...
            if kind == Frame.notification then
                notifications = notifications + 1
            else
                if kind == Frame.response then
                    responses = responses + 1
                else
                    errors = errors + 1
                end
                local key = conn_id .. ":" .. msg_id
                local co = waiters[key]
                if co then
                    waiters[key] = nil
                    skynet.wakeup(co)
                end
            end
        elseif cmd == "start_req_load" then
            local first, last, payload, interval_ticks = ...
            running = true
            local seq = 10
            for i = first, last do
                skynet.fork(function()
                    local uname = "bench_u" .. i
                    local conn_id = "c" .. i
                    while running do
                        seq = seq + 1
                        local msg_id = seq
                        local co = coroutine.running()
                        waiters[conn_id .. ":" .. msg_id] = co
                        rpc.send(router, "handle_request", uname, conn_id, msg_id, "agent", payload)
                        skynet.wait(co)
                        if interval_ticks > 0 and running then
                            skynet.sleep(interval_ticks)
                        end
                    end
                end)
            end
            skynet.ret(skynet.pack(true))
        elseif cmd == "stop_req_load" then
            running = false
            skynet.ret(skynet.pack(true))
        elseif cmd == "reset_stats" then
            responses = 0
            notifications = 0
            errors = 0
            skynet.ret(skynet.pack(true))
        elseif cmd == "get_stats" then
            skynet.ret(skynet.pack(responses, notifications, errors))
        end
    end)
end)
