local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("Agent 本地云端存储上限策略", function()
    local scope, Storage, stored, fail_cmd, now_ticks, exec_calls, exec_handler, fake_skynet

    before_each(function()
        stored = nil
        fail_cmd = nil
        now_ticks = 10
        exec_calls = {}
        exec_handler = nil
        fake_skynet = {
            now = function() return now_ticks end,
            sleep = function() end,
        }
        scope = Scope.new({
            ["agent.storage"] = false,
            skynet = fake_skynet,
            ["helper.process_runner"] = {
                exec_binary = function(binary, args, opts)
                    exec_calls[#exec_calls + 1] = { binary = binary, args = args, opts = opts }
                    if exec_handler then
                        return exec_handler(binary, args, opts)
                    end
                    return true, "", "", 0, false
                end,
            },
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

    it("measure 通过 process_runner 调用 du 统计分批用量并校验异常", function()
        local projects = {
            { path = "/work/u1/p1" },
            { path = "/work/u1/p2" },
        }
        exec_handler = function()
            return true, "12\t/work/u1/p1\n3\t/work/u1/p2\n", "", 0, false
        end
        local total = Storage.measure(projects)
        assert.are.equal(15 * 1024, total)
        assert.are.equal(12 * 1024, projects[1].used_bytes)
        assert.are.equal(3 * 1024, projects[2].used_bytes)
        assert.are.equal(1, #exec_calls)
        assert.are.equal("/usr/bin/du", exec_calls[1].binary)
        assert.same({ "-skx", "--", "/work/u1/p1", "/work/u1/p2" }, exec_calls[1].args)
        assert.are.equal(fake_skynet, exec_calls[1].opts.skynet)
        assert.are.equal("/", exec_calls[1].opts.cwd)
        assert.same({ LC_ALL = "C" }, exec_calls[1].opts.env)
        assert.are.equal(2000, exec_calls[1].opts.timeout_ms)
        assert.are.equal(4 * 1024 * 1024, exec_calls[1].opts.max_bytes)

        -- 超过 128 项时按总截止时间分批执行，后续批次扣减已耗时。
        exec_calls = {}
        local many = {}
        for i = 1, 130 do
            many[i] = { path = "/work/u1/p" .. i }
        end
        exec_handler = function(_, args)
            now_ticks = now_ticks + 40
            local lines = {}
            for i = 3, #args do
                lines[#lines + 1] = "1\t" .. args[i]
            end
            return true, table.concat(lines, "\n") .. "\n", "", 0, false
        end
        assert.are.equal(130 * 1024, Storage.measure(many))
        assert.are.equal(2, #exec_calls)
        assert.are.equal(2000, exec_calls[1].opts.timeout_ms)
        assert.are.equal(1600, exec_calls[2].opts.timeout_ms)

        -- du 失败或结果缺失时明确报错。
        exec_handler = function() return false, "", "du failed", 1, false end
        assert.has_error(function() Storage.measure(projects) end, "云端项目用量统计未完成，请重试")
        exec_handler = function() return true, "12\t/work/u1/p1\n", "", 0, false end
        assert.has_error(function() Storage.measure(projects) end, "云端项目用量结果缺失")
    end)
end)
