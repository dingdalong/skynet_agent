local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("Agent 本地云端存储上限策略", function()
    local scope, Storage, stored, fail_cmd

    before_each(function()
        stored = nil
        fail_cmd = nil
        scope = Scope.new({
            ["agent.storage"] = false,
            skynet = { now = function() return 0 end, sleep = function() end },
            ["etc.cfg"] = { agent = { storage_limit_mib = 5120 } },
            rpc = {
                call = function(address, command, collection, filter, fields)
                    assert.are.equal(".database", address)
                    assert.are.equal("app_settings", collection)
                    assert.same({ _id = "storage_limit" }, filter)
                    if fail_cmd == command then return error_code.call_fail end
                    if command == "find_one" then
                        return error_code.succ, stored
                    end
                    if command == "store_fields" then
                        stored = { _id = "storage_limit", limit_mib = fields.limit_mib }
                        return error_code.succ, 1
                    end
                    error("unexpected db command: " .. tostring(command))
                end,
            },
        })
        Storage = require("agent.storage")
    end)

    after_each(function()
        scope:restore()
    end)

    it("默认读取配置上限，设置覆盖值后生效，恢复默认写回 0", function()
        assert.same({
            default_limit_mib = 5120,
            limit_mib = 5120,
            overridden = false,
        }, Storage.policy())
        assert.are.equal(5120, Storage.limit())

        assert.is_true(Storage.set_policy({ limit_mib = 2048 }))
        assert.same({
            default_limit_mib = 5120,
            limit_mib = 2048,
            overridden = true,
        }, Storage.policy())
        assert.are.equal(2048, Storage.limit())

        assert.is_true(Storage.set_policy({ use_default = true }))
        assert.same({
            default_limit_mib = 5120,
            limit_mib = 5120,
            overridden = false,
        }, Storage.policy())
    end)

    it("拒绝无效上限并透传数据库异常", function()
        for _, bad in ipairs({ {}, { limit_mib = 0 }, { limit_mib = -1 }, { limit_mib = 1.5 }, { limit_mib = "10" } }) do
            assert.is_false(Storage.set_policy(bad))
        end
        fail_cmd = "find_one"
        assert.has_error(function() Storage.policy() end, "云端存储上限读取失败")
        fail_cmd = "store_fields"
        assert.has_error(function() Storage.set_policy({ limit_mib = 1024 }) end, "云端存储上限保存失败")
    end)
end)
