local skynet = require("skynet.manager")
local cluster = require("skynet.cluster")
local json = require("cjson")
local error_code = require("error_code")

skynet.start(function()
    local port = assert(tonumber(os.getenv("FAKE_CENTER_PORT")))
    local key_file = assert(os.getenv("CLUSTER_KEY_FILE"))
    local policy_file = assert(os.getenv("FAKE_POLICIES_FILE"))
    local kf = assert(io.open(key_file, "rb"))
    local expected_key = assert(kf:read("a"))
    kf:close()

    skynet.register(".fake_center")
    cluster.register("center")
    local bind = os.getenv("FAKE_CENTER_BIND") or "127.0.0.1"
    skynet.call(skynet.uniqueservice("clusterd"), "lua", "listen", bind, port)

    skynet.dispatch("lua", function(_, _, command, key, epoch, revision)
        if command == "sandbox_policies" then
            assert(key == expected_key, "invalid cluster key")
            local pf = assert(io.open(policy_file, "rb"))
            local snap = json.decode(assert(pf:read("a")))
            pf:close()
            if epoch ~= snap.epoch or revision ~= snap.revision then
                skynet.retpack(error_code.succ, snap)
            else
                skynet.retpack(error_code.succ, nil)
            end
            return
        end
        skynet.retpack(error_code.fail)
    end)

    assert(io.open("/tmp/fake-center-ready", "w")):close()
end)
