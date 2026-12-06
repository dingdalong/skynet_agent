local skynet = require("skynet")
require("skynet.manager")
local cluster = require("skynet.cluster")
local error_code = require("error_code")

local endpoint = assert(...)

skynet.start(function()
    skynet.register(".mock_center")
    cluster.register("center")
    local snapshot = {
        epoch = "bench-epoch",
        revision = 1,
        apps = {
            {
                app_id = "agent",
                enabled = true,
                generation = "g1",
                endpoint = endpoint,
                key = "bench-app-key",
                notification = "",
                offline_notification = "",
            },
        },
    }
    skynet.dispatch("lua", function(_, _, cmd, ...)
        if cmd == "directory" then
            local _, _, _, rev = ...
            if rev == snapshot.revision then
                skynet.ret(skynet.pack(error_code.succ, nil))
            else
                skynet.ret(skynet.pack(error_code.succ, snapshot))
            end
        else
            skynet.ret(skynet.pack(error_code.succ))
        end
    end)
end)
