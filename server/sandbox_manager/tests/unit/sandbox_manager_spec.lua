local Scope = require("testkit.modules")
local Wire = require("wire")

describe("sandbox_manager 策略同步与 epoch+revision 对账", function()
    local scope, SandboxManager, orphan_calls, written_frames

    before_each(function()
        orphan_calls = 0
        written_frames = {}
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
                write = function(fd, data)
                    written_frames[#written_frames + 1] = { fd = fd, data = data }
                    return true
                end,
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
            ["platform.nodes"] = {
                key = function() return string.rep("a", 64) end,
            },
            rpc = {
                call = function() return 0, nil end,
            },
            log = {
                info = function() end,
                failure = function() end,
            },
            ["sandbox_manager.driver_k8s"] = {
                new = function()
                    return {
                        cleanup_orphans = function() orphan_calls = orphan_calls + 1 end,
                        resolve_app_owner = function() return { name = "app-demo-1", uid = "uid-1" }, "ok" end,
                        destroy_group = function() return true end,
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

    it("按 epoch + revision 拒绝乱序旧版本，接受新纪元并拒绝错误密钥", function()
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

        -- 错误密钥直接拒绝
        assert.has_error(function()
            sm:update_policies(nil, "wrong-key", { epoch = "ep-2", revision = 2, apps = {} })
        end)
    end)

    it("_run_exec 在 child:poll 抛错时经 <close> 守卫确保活跃计数归零", function()
        local closed_child = false
        local sm = SandboxManager:new({
            driver = {
                resolve_app_owner = function()
                    return { name = "app-d4f0bc5a29de-pod1", uid = "uid-1" }, "ok"
                end,
                create_group = function(_, spec)
                    return {
                        lease_hash = spec.lease_hash,
                        pod_name = "sb-demo-1",
                        pod_uid = "uid-pod-1",
                        owner_uid = spec.owner.uid,
                    }
                end,
                check_group = function() return "alive" end,
                destroy_group = function() return true end,
                cleanup_orphans = function() end,
                spawn_exec = function()
                    return {
                        fds = function() return -1, -1 end,
                        stdin_fd = function() return -1 end,
                        poll = function() error("simulated poll crash") end,
                        terminate = function() end,
                        close = function() closed_child = true end,
                    }
                end,
            },
        })

        local auth = {
            op = "exec",
            app_id = "agent",
            app_policy = { sandboxes = { max_concurrent = 2 } },
            template_name = "workspace",
            template = { idle_timeout_seconds = 60 },
            lease_key = "k1",
            lease_hash = "1122334455667788",
            channel_name = "exec",
            channel = { container = "runner", argv = { "/bin/true" } },
        }

        assert.error_matches(function()
            sm:_run_exec(99, auth)
        end, "simulated poll crash")

        local lease = sm.lease_pool.leases[auth.lease_hash]
        assert.is_table(lease)
        assert.are.equal(0, lease.active)
        assert.is_nil(next(lease.execs))
        assert.is_true(closed_child)

        -- 核验 _run_exec 在等待 poll 之前已先向客户端下发 KIND_META = 5 精确实例坐标
        assert.are.equal(1, #written_frames)
        local pos = 1
        local raw = written_frames[1].data
        local k, d = Wire.read_frame(function(n)
            local out = raw:sub(pos, pos + n - 1)
            pos = pos + n
            return out
        end)
        assert.are.equal(Wire.KIND_META, k)
        assert.same({
            lease_hash = "1122334455667788",
            pod_name = "sb-demo-1",
            pod_uid = "uid-pod-1",
        }, Wire.decode_meta(d))
    end)

    it("共享实例被 release_and_confirm_instance 销毁时向同实例活跃执行发出 sandbox_instance_destroyed 错误帧", function()
        local terminated_child = false
        local sm = SandboxManager:new({
            driver = {
                resolve_app_owner = function()
                    return { name = "app-d4f0bc5a29de-pod1", uid = "uid-1" }, "ok"
                end,
                create_group = function(_, spec)
                    return {
                        lease_hash = spec.lease_hash,
                        pod_name = "sb-shared-1",
                        pod_uid = "uid-shared-1",
                        owner_uid = spec.owner.uid,
                    }
                end,
                check_group = function() return "alive" end,
                destroy_group = function() return true end,
                destroy_and_confirm_gone = function() return "confirmed_destroyed", nil end,
                cleanup_orphans = function() end,
                spawn_exec = function()
                    return {
                        fds = function() return -1, -1 end,
                        stdin_fd = function() return -1 end,
                        poll = function() return 0 end,
                        terminate = function() terminated_child = true end,
                        close = function() end,
                    }
                end,
            },
        })
        local Policy = require("policy")
        local lh = Policy.lease_hash("agent", "workspace", "k1")
        local lease = sm.lease_pool:acquire({
            op = "exec",
            app_id = "agent",
            app_policy = { sandboxes = { max_concurrent = 2 } },
            template_name = "workspace",
            template = { idle_timeout_seconds = 60 },
            lease_key = "k1",
            lease_hash = lh,
            channel_name = "exec",
            channel = { container = "runner", argv = { "/bin/true" } },
        })
        sm.lease_pool:register_exec(lease, function(reason)
            if reason == "sandbox_instance_destroyed" then
                written_frames[#written_frames + 1] = { fd = 88, data = Wire.encode_error(reason) }
            end
            terminated_child = true
        end)
        local st = sm.lease_pool:release_and_confirm_instance(
            "agent", "workspace", "k1", "sb-shared-1", "uid-shared-1")
        assert.are.equal("confirmed_destroyed", st)
        assert.is_true(terminated_child)
        assert.are.equal(1, #written_frames)
        local pos = 1
        local raw = written_frames[1].data
        local k, d = Wire.read_frame(function(n)
            local out = raw:sub(pos, pos + n - 1)
            pos = pos + n
            return out
        end)
        assert.are.equal(Wire.KIND_ERROR, k)
        assert.are.equal("sandbox_instance_destroyed", d)
    end)
end)
