local skynet = require("skynet")
require("skynet.manager")
local error_code = require("error_code")
local credentials = require("user_credentials")
local crypt = require("skynet.crypt")

local accounts = {}
local sessions = {}

skynet.start(function()
    skynet.register(".database")
    local now = os.time()
    for i = 1, 100 do
        local name = "bench_u" .. i
        local token = string.format("%064x", i)
        local hash = crypt.hexencode(credentials.sha256(token))
        accounts[name] = {
            _id = name,
            user_id = "uid-" .. i,
            system_role = "user",
        }
        sessions["sess-" .. hash] = {
            _id = "sess-" .. hash,
            user_id = "uid-" .. i,
            username = name,
            persistent = true,
            token_hash = hash,
            created_at = now,
            last_used_at = now,
            expires_at = now + 7 * 86400,
            absolute_expires_at = now + 30 * 86400,
        }
    end
    skynet.dispatch("lua", function(_, _, cmd, col, filter)
        if cmd == "find_one" then
            if col == "user_accounts" then
                if filter.bootstrap then
                    skynet.ret(skynet.pack(error_code.succ, { _id = "admin", bootstrap = true }))
                    return
                end
                skynet.ret(skynet.pack(error_code.succ, accounts[filter._id]))
                return
            elseif col == "user_sessions" then
                skynet.ret(skynet.pack(error_code.succ, sessions[filter._id]))
                return
            end
            skynet.ret(skynet.pack(error_code.succ, nil))
        else
            skynet.ret(skynet.pack(error_code.succ, 1))
        end
    end)
end)
