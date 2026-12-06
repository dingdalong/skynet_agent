local Scope = require("testkit.modules")
local credentials = require("user_credentials")

describe("scrypt 独立密码派生服务", function()
    local scope, service

    before_each(function()
        scope = Scope.new({
            scrypt = false,
        })
        service = require("scrypt"):new()
    end)

    after_each(function()
        scope:restore()
    end)

    it("稳定派生密码摘要并校验入参类型", function()
        local salt = credentials.random_bytes(16)
        local hash1 = service:derive({}, "secret-password", salt)
        local hash2 = service:derive({}, "secret-password", salt)
        assert.is_true(credentials.equals(hash1, hash2))
        assert.is_false(credentials.equals(hash1, service:derive({}, "other-password", salt)))
        assert.has_error(function() service:derive({}, nil, salt) end)
        assert.has_error(function() service:derive({}, "secret-password", 123) end)
    end)
end)
