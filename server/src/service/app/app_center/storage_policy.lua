local config = require("etc.cfg").app_center
local rpc = require("rpc")
local error_code = require("error_code")
local StoragePolicy = {}

function StoragePolicy.get()
    local code, doc = rpc.call(".database", "find_one", "platform_settings", { _id = "agent_storage_limit" })
    assert(code == error_code.succ, "云端存储上限读取失败")
    local amount = doc and assert(math.tointeger(doc.limit_mib), "云端存储上限无效") or 0
    assert(amount >= 0 and amount <= 0xffffffff, "云端存储上限无效")
    return {
        default_limit_mib = config.agent_storage_limit_mib,
        limit_mib = amount > 0 and amount or config.agent_storage_limit_mib,
        overridden = amount > 0,
    }
end

function StoragePolicy.set(args)
    local amount = args.limit_mib
    if args.use_default == true then
        amount = 0
    elseif math.type(amount) ~= "integer" or amount < 1 or amount > 0xffffffff then
        return false
    end
    local code, count = rpc.call(".database", "store_fields", "platform_settings",
        { _id = "agent_storage_limit" }, { limit_mib = amount })
    assert(code == error_code.succ and count == 1, "云端存储上限保存失败")
    return true
end

return StoragePolicy
