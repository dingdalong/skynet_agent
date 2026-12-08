local Scope = require("testkit.modules")
local Policy = require("policy")

describe("sandbox_manager 租约池与同生共死回收", function()
    local scope, LeasePool, driver, now, created, destroyed, cleaned_apps, alive_map

    local function make_policy(max_concurrent, image_id)
        return {
            agent = {
                app_id = "agent",
                token = "tok",
                volume_name = "proj_vol_agent",
                sandboxes = {
                    max_concurrent = max_concurrent or 2,
                    templates = {
                        workspace = {
                            idle_timeout_seconds = 60,
                            egress = true,
                            egress_ports = { 53, 80, 443 },
                            containers = {
                                {
                                    name = "runner",
                                    image = "ws:local",
                                    image_id = image_id or "sha256:aaa",
                                    user = "65532:65532",
                                    mount_app_volume = { mount_path = "/workspace", subpath_required = true },
                                },
                                {
                                    name = "browser",
                                    image = "br:local",
                                    image_id = "sha256:bbb",
                                    user = "65532:65532",
                                },
                            },
                            channels = {
                                exec = { container = "runner", argv = { "/bin/true" } },
                                browser = { container = "browser", argv = { "node", "bridge.mjs" } },
                            },
                        },
                    },
                },
            },
        }
    end

    before_each(function()
        now = 100
        created, destroyed, cleaned_apps, alive_map = {}, {}, {}, {}
        scope = Scope.new({
            skynet = {
                now = function() return now * 100 end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            log = {
                info = function() end,
                failure = function() end,
            },
            ["sandbox_manager.lease_pool"] = false,
        })
        LeasePool = require("sandbox_manager.lease_pool")
        local seq = 0
        driver = {
            create_group = function(_, spec)
                seq = seq + 1
                local handle = {
                    lease_hash = spec.lease_hash,
                    containers = {
                        runner = "runner-" .. seq,
                        browser = "browser-" .. seq,
                    },
                }
                created[#created + 1] = handle
                alive_map[handle.containers.runner] = true
                alive_map[handle.containers.browser] = true
                return handle
            end,
            check_group = function(_, handle)
                for _, cid in pairs(handle.containers) do
                    if not alive_map[cid] then return false end
                end
                return true
            end,
            destroy_group = function(_, handle)
                destroyed[#destroyed + 1] = handle
                for _, cid in pairs(handle.containers or {}) do
                    alive_map[cid] = false
                end
            end,
            cleanup_app = function(_, app_id)
                cleaned_apps[#cleaned_apps + 1] = app_id
            end,
            cleanup_orphans = function() end,
        }
    end)

    after_each(function()
        scope:restore()
    end)

    it("强制校验 maxConcurrent 并发上限并在同租约复用时不重复计数", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)

        local auth1 = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k1",
            subpath = "u1/p1",
            channel = "exec",
        })
        local l1 = pool:acquire(auth1)
        assert.are.equal(1, #created)

        -- 同一租约复用不增加并发租约数
        local l1_again = pool:acquire(auth1)
        assert.are.equal(l1, l1_again)
        assert.are.equal(2, l1.active)
        assert.are.equal(1, #created)

        local auth2 = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k2",
            subpath = "u1/p2",
            channel = "exec",
        })
        pool:acquire(auth2)
        assert.are.equal(2, #created)

        local auth3 = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k3",
            subpath = "u1/p3",
            channel = "exec",
        })
        assert.error_matches(function()
            pool:acquire(auth3)
        end, "并发数量已达上限")
    end)

    it("同生共死：任一容器崩溃时整组销毁重建，existing_only 不触发创建", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)

        local close_auth = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k1",
            subpath = "u1/p1",
            channel = "browser",
            existing_only = true,
        })
        assert.is_nil(pool:acquire(close_auth))
        assert.are.equal(0, #created)

        local auth = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k1",
            subpath = "u1/p1",
            channel = "exec",
        })
        local l1 = pool:acquire(auth)
        pool:finish_exec(l1)
        assert.are.equal("runner-1", l1.handle.containers.runner)

        -- 模拟 browser 伴随容器死亡 -> 下次请求整组销毁重建
        alive_map["browser-1"] = false
        local l2 = pool:acquire(auth)
        assert.are.equal(1, #destroyed)
        assert.are.equal(2, #created)
        assert.are.equal("runner-2", l2.handle.containers.runner)
    end)

    it("统一空闲超时整组回收与策略撤回清理", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = "workspace",
            lease_key = "k1",
            subpath = "u1/p1",
            channel = "exec",
        })
        local cancelled = false
        local lease = pool:acquire(auth)
        local eid = pool:register_exec(lease, function() cancelled = true end)

        -- 活跃中不回收
        now = 200
        pool:reap_idle()
        assert.are.equal(0, #destroyed)

        -- 空闲超过 60s 后回收
        pool:finish_exec(lease, eid)
        now = 259
        pool:reap_idle()
        assert.are.equal(0, #destroyed)
        now = 260
        pool:reap_idle()
        assert.are.equal(1, #destroyed)

        -- 策略撤回触发整应用清理并取消在途任务
        local lease2 = pool:acquire(auth)
        pool:register_exec(lease2, function() cancelled = true end)
        pool:reconcile_policies({})
        assert.is_true(cancelled)
        assert.are.equal(2, #destroyed)
        assert.are.equal("agent", cleaned_apps[1])
    end)
end)
