local skynet = require("skynet")
require("skynet.manager")
local cluster = require("skynet.cluster")
local error_code = require("error_code")

local reply_payload = string.rep("r", 256)
local handled_requests = 0

skynet.start(function()
    skynet.register(".mock_app")
    cluster.register("application")
    skynet.dispatch("lua", function(_, _, cmd, ...)
        if cmd == "request" then
            handled_requests = handled_requests + 1
            skynet.ret(skynet.pack(error_code.succ, reply_payload))
        elseif cmd == "push_batches" then
            local gw_proxy, app_id, gen, key, users, batch_size, total_batches, payload = ...
            local sent_items = 0
            local user_count = #users
            local cursor = 0
            for _ = 1, total_batches do
                local items = {}
                for j = 1, batch_size do
                    cursor = (cursor % user_count) + 1
                    items[j] = { username = users[cursor], body = payload }
                end
                local code, ok = skynet.call(gw_proxy, "lua", "publish_batch", app_id, gen, key, items)
                assert(code == error_code.succ and ok == true, "publish_batch rejected")
                sent_items = sent_items + batch_size
            end
            skynet.ret(skynet.pack(sent_items))
        elseif cmd == "get_handled" then
            skynet.ret(skynet.pack(handled_requests))
        else
            skynet.ret(skynet.pack(error_code.succ))
        end
    end)
end)
