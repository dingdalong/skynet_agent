local skynet = require("skynet")
local cluster = require("skynet.cluster")
local BaseNodes = require("network.nodes")
local Frame = require("network.frame")

local Nodes = setmetatable({}, { __index = BaseNodes })

function Nodes.key()
    local cluster_config = require("etc.cfg").cluster
    local path = assert(cluster_config and cluster_config.key_file, "缺少集群密钥文件路径")
    local file <close> = assert(io.open(path, "r"), "缺少集群凭据")
    local key = assert(file:read("a"), "集群凭据无效"):gsub("[\r\n]+$", "")
    assert(#key == 64 and key:match("^[0-9a-fA-F]+$") ~= nil, "集群凭据无效")
    return key
end

function Nodes.application(id, endpoint, reset, slot)
    assert(Frame.valid_app(id), "应用 ID 无效")
    assert(slot == nil or slot == "prod" or slot == "test", "应用槽位无效")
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
