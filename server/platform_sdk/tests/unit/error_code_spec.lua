local base_error = require("base_error")
local error_code = require("error_code")

describe("error_code 与底座 base_error 对齐", function()
    it("公共错误码保留与底座完全一致的 4 个框架码数值", function()
        for _, key in ipairs({ "succ", "call_fail", "timeout", "invalid_command" }) do
            assert.is_number(base_error[key])
            assert.are.equal(base_error[key], error_code[key], "错误码数值不一致: " .. key)
        end
        assert.are.equal(1, base_error.succ)
        assert.are.equal(17, base_error.call_fail)
        assert.are.equal(18, base_error.timeout)
        assert.are.equal(19, base_error.invalid_command)
    end)
end)
