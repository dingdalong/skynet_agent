local skynet = require("skynet")
require("skynet.manager")
local rpc = require("rpc")
local error_code = require("error_code")
local config = require("etc.cfg")
local mongo = require("skynet.db.mongo")

-- 在实际业务容器中使用该容器的环境启动独立探针，不影响正在处理请求的节点。
local function check()
    assert(not os.getenv("MONGO_ROOT_PASSWORD")
        and not os.getenv("MONGO_ROOT_PASSWORD_FILE")
        and not os.getenv("MONGO_CONFIG_DIR")
        and not os.getenv("MONGO_INITDB_ROOT_PASSWORD")
        and not os.getenv("MONGO_INITDB_ROOT_PASSWORD_FILE"))
    skynet.name(".database", skynet.newservice((config.database and config.database.service) or "database.app"))
    local function call(command, ...)
        local code, result = rpc.call(".database", command, ...)
        assert(code == error_code.succ)
        return result
    end
    call("init", {})
    local collection = "isolation_probe"
    local key = { _id = "same-id" }
    if os.getenv("PROBE_ACTION") == "insert" then
        assert(not call("find_one", collection, key))
        assert(call("insert", collection, { _id = key._id, owner = config.application.id }) == 1)
    end
    assert(call("find_one", collection, key).owner == config.application.id)
    -- 使用相同凭据向另一专属库发出普通读写命令，检查 MongoDB 的授权结果。
    local client = mongo.client(config.database)
    for _, name in ipairs({ assert(os.getenv("PROBE_OTHER_DB")), "skynet_agent" }) do
        local other = client:getDB(name)
        local read = other:runCommand("find", collection, "filter", key)
        local write = other:runCommand("insert", collection, "documents", { { _id = "cross-write" } })
        assert(read.ok == 0 and read.code == 13 and write.ok == 0 and write.code == 13)
    end
    client:disconnect()
    -- 验证在应用主容器内用旧仓库默认密码登录 MongoDB root 必须失败。
    local ok_legacy = pcall(function()
        local legacy = mongo.client({
            host = config.database.host,
            port = config.database.port,
            username = "root",
            password = "df0ccd7295651ac94c1a9e01c1388abce77d7fe62257fa73404cd4dd340179ea",
            authdb = "admin",
        })
        legacy:disconnect()
    end)
    assert(not ok_legacy, "应用主容器内不应能用旧仓库默认密码登录 MongoDB root")
    call("close")
end

skynet.start(function()
    local ok, err = xpcall(check, debug.traceback)
    if not ok then io.stderr:write(tostring(err), "\n") end
    os.exit(ok and 0 or 1)
end)
