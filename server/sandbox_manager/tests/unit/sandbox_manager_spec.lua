local Scope = require("testkit.modules")

describe("sandbox_manager 策略同步与 epoch+revision 对账", function()
    local scope, SandboxManager, cleaned_apps, orphan_calls

    before_each(function()
        cleaned_apps = {}
        orphan_calls = 0
        scope = Scope.new({
            skynet = {
                now = function() return 1000 end,
                fork = function() end,
                sleep = function() end,
                timeout = function() end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            ["skynet.socket"] = {
                listen = function() return 1 end,
                start = function() return true end,
                close = function() end,
                close_fd = function() end,
                shutdown = function() end,
                write = function() return true end,
            },
            ["skynet.cluster"] = {
                register = function() end,
                proxy = function() return 10 end,
            },
            ["etc.cfg"] = {
                sandbox_manager = {
                    listen_host = "127.0.0.1",
                    port = 18091,
                    project = "skynet-test",
                    reap_interval_ticks = 500,
                    handshake_timeout_ticks = 1000,
                    ctl_timeout_ticks = 6000,
                },
            },
            ["network.nodes"] = {
                key = function() return string.rep("a", 64) end,
            },
            rpc = {
                call = function() return 0, nil end,
            },
            log = {
                info = function() end,
                failure = function() end,
            },
            ["sandbox_manager.driver_docker"] = {
                new = function()
                    return {
                        cleanup_orphans = function() orphan_calls = orphan_calls + 1 end,
                        cleanup_app = function(_, app_id) cleaned_apps[#cleaned_apps + 1] = app_id end,
                        destroy_group = function() end,
                    }
                end,
            },
            ["sandbox_manager"] = false,
            ["sandbox_manager.lease_pool"] = false,
        })
        SandboxManager = require("sandbox_manager")
    end)

    after_each(function()
        scope:restore()
    end)

    it("按 epoch + revision 拒绝乱序旧版本，接受新纪元并支持 cleanup_app", function()
        local sm = SandboxManager:new()
        sm.key = string.rep("a", 64)

        assert.is_true(sm:_apply_policies({
            epoch = "ep-1",
            revision = 3,
            apps = {
                agent = { app_id = "agent", token = "t1", sandboxes = { max_concurrent = 2, templates = {} } },
            },
        }))
        assert.are.equal("ep-1", sm.epoch)
        assert.are.equal(3, sm.revision)
        assert.is_table(sm.policies.agent)

        -- 同纪元旧版本直接忽略
        assert.is_true(sm:update_policies(nil, sm.key, {
            epoch = "ep-1",
            revision = 2,
            apps = {},
        }))
        assert.are.equal(3, sm.revision)
        assert.is_table(sm.policies.agent)

        -- 跨纪元推送被 update_policies 拒绝（留给轮询拉取完整新纪元快照）
        assert.is_false(sm:update_policies(nil, sm.key, {
            epoch = "ep-2",
            revision = 1,
            apps = {},
        }))
        assert.are.equal("ep-1", sm.epoch)

        -- 新纪元经 _apply_policies 拉取后成功切换
        assert.is_true(sm:_apply_policies({
            epoch = "ep-2",
            revision = 1,
            apps = {
                agent = { app_id = "agent", token = "t2", sandboxes = { max_concurrent = 4, templates = {} } },
            },
        }))
        assert.are.equal("ep-2", sm.epoch)
        assert.are.equal("t2", sm.policies.agent.token)

        -- cleanup_app 立即撤回策略并通知驱动清容器
        assert.is_true(sm:cleanup_app(nil, sm.key, "agent"))
        assert.is_nil(sm.policies.agent)
        assert.are.equal("agent", cleaned_apps[1])

        -- 错误密钥直接拒绝
        assert.has_error(function()
            sm:cleanup_app(nil, "wrong-key", "agent")
        end)
    end)
end)
