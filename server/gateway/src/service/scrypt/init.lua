local class = require("class")
local credentials = require("helper.crypto")

---独立无状态密码派生服务，隔离同步 CPU 密集的 scrypt 运算以免阻塞 .gateway 网络协程。
---@class scrypt.Service
---@field new fun(self: scrypt.Service): scrypt.Service
local Scrypt = class()

Scrypt.commands = {
    derive = true,
}

function Scrypt:ctor()
end

---@param _ base.CommandContext
---@param password string
---@param salt string
---@return string
function Scrypt:derive(_, password, salt)
    assert(type(password) == "string" and type(salt) == "string", "无效的密码派生参数")
    return credentials.derive(password, salt)
end

return Scrypt
