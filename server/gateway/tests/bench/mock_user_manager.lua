local skynet = require("skynet")
require("skynet.manager")
local error_code = require("error_code")

skynet.start(function()
    skynet.register(".user_manager")
    skynet.dispatch("lua", function(_, _, cmd, ...)
        if cmd == "login" then
            local ticket = ...
            local idx = ticket:match("^ticket%-(%d+)$") or "1"
            local username = "bench_u" .. idx
            local now = os.time()
            skynet.ret(skynet.pack(error_code.succ, {
                ret = error_code.succ,
                identity = { username = username, user_id = "uid_" .. idx },
                session = "sess_" .. idx,
                persistent = true,
                perm_version = 1,
                permissions = { system_role = "user", app_admin_ids = {} },
                expires_at = now + 86400 * 7,
                absolute_expires_at = now + 86400 * 30,
                agent = false,
            }))
        elseif cmd == "touch_sessions" then
            skynet.ret(skynet.pack(error_code.succ, true, true))
        else
            skynet.ret(skynet.pack(error_code.succ))
        end
    end)
end)
