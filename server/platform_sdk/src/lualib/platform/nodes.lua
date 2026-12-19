local skynet = require("skynet")
local cluster = require("skynet.cluster")
local crypt = require("skynet.crypt")
local BaseNodes = require("network.nodes")

local Nodes = setmetatable({}, { __index = BaseNodes })

function Nodes.key(create)
    local cluster_config = require("etc.cfg").cluster
    local path = assert(cluster_config and cluster_config.key_file, "缺少集群密钥文件路径")
    local file = io.open(path, "r")
    if file then
        local key = file:read("a")
        file:close()
        assert(#key == 64, "集群凭据无效")
        return key
    end
    assert(create, "缺少集群凭据")
    local key = crypt.hexencode(crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey())
    file = assert(io.open(path .. ".tmp", "w"))
    assert(file:write(key))
    assert(file:close())
    assert(os.rename(path .. ".tmp", path))
    return key
end

function Nodes.application(id, endpoint, reset, slot)
    -- app_id 仅允许小写字母、数字和连字符（不含下划线），使用下划线前缀保证正式槽与测试槽绝不撞名。
    local prefix = slot == "test" and "app_test_" or "app_prod_"
    local name = prefix .. id
    cluster.reload({ [name] = endpoint })
    local sender = skynet.call(skynet.uniqueservice("clusterd"), "lua", "sender", name)
    if reset then
        skynet.call(sender, "lua", "changenode", endpoint)
    end
    return cluster.proxy(name, "@application")
end

return Nodes
