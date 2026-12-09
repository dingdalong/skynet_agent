local Scope = require("testkit.modules")
local Policy = require("policy")

describe("sandbox_manager 租约池与同生共死回收", function()
    local scope, LeasePool, driver, now, created, destroyed, cleaned_apps, alive_map
    local check_override, destroy_result, on_create, on_destroy, queue_factory

    local function make_policy(max_concurrent, image_id, extra_templates)
        local templates = {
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
        }
        if type(extra_templates) == "table" then
            for name, tpl in pairs(extra_templates) do
                templates[name] = tpl
            end
        end
        return {
            agent = {
                app_id = "agent",
                token = "tok",
                volume_name = "proj_vol_agent",
                sandboxes = {
                    max_concurrent = max_concurrent or 2,
                    templates = templates,
                },
            },
        }
    end

    local function make_auth(policies, lease_key, template_name, opts)
        opts = opts or {}
        return Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = template_name or "workspace",
            lease_key = lease_key or "k1",
            subpath = opts.subpath ~= false and (opts.subpath or "u1/p1") or nil,
            channel = opts.channel or "exec",
            existing_only = opts.existing_only,
        })
    end

    before_each(function()
        now = 100
        created, destroyed, cleaned_apps, alive_map = {}, {}, {}, {}
        check_override, destroy_result, on_create, on_destroy = nil, true, nil, nil
        queue_factory = function()
            return function(fn, ...) return fn(...) end
        end
        scope = Scope.new({
            skynet = {
                now = function() return now * 100 end,
            },
            ["skynet.queue"] = function()
                return queue_factory()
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
                if on_create then on_create(spec) end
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
                if check_override then
                    return check_override(handle)
                end
                for _, cid in pairs(handle.containers) do
                    if not alive_map[cid] then return "dead" end
                end
                return "alive"
            end,
            destroy_group = function(_, lease_hash)
                if on_destroy then on_destroy(lease_hash) end
                destroyed[#destroyed + 1] = lease_hash
                if destroy_result == false then
                    return false, "api unavailable"
                end
                for _, h in ipairs(created) do
                    if h.lease_hash == lease_hash then
                        for _, cid in pairs(h.containers) do
                            alive_map[cid] = false
                        end
                    end
                end
                return true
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

        local auth1 = make_auth(policies, "k1")
        local l1 = pool:acquire(auth1)
        assert.are.equal(1, #created)

        -- 同一租约复用不增加并发租约数
        local l1_again = pool:acquire(auth1)
        assert.are.equal(l1, l1_again)
        assert.are.equal(2, l1.active)
        assert.are.equal(1, #created)

        pool:acquire(make_auth(policies, "k2", "workspace", { subpath = "u1/p2" }))
        assert.are.equal(2, #created)

        assert.error_matches(function()
            pool:acquire(make_auth(policies, "k3", "workspace", { subpath = "u1/p3" }))
        end, "并发数量已达上限")
    end)

    it("同生共死：任一容器崩溃时整组销毁重建，existing_only 不触发创建", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)

        assert.is_nil(pool:acquire(make_auth(policies, "k1", "workspace", { channel = "browser", existing_only = true })))
        assert.are.equal(0, #created)

        local auth = make_auth(policies, "k1")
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
        local auth = make_auth(policies, "k1")
        local cancelled = false
        local lease = pool:acquire(auth)
        local eid = pool:register_exec(lease, function() cancelled = true end)

        now = 200
        pool:reap_idle()
        assert.are.equal(0, #destroyed)

        pool:finish_exec(lease, eid)
        now = 259
        pool:reap_idle()
        assert.are.equal(0, #destroyed)
        now = 260
        pool:reap_idle()
        assert.are.equal(1, #destroyed)

        local lease2 = pool:acquire(auth)
        pool:register_exec(lease2, function() cancelled = true end)
        pool:reconcile_policies({})
        assert.is_true(cancelled)
        assert.are.equal(2, #destroyed)
        assert.are.equal("agent", cleaned_apps[1])
    end)

    it("锁引用计数：空闲回收时有人排队，第三个请求不会建出第二个 Pod", function()
        local ready = {}
        queue_factory = function()
            local owner = nil
            local waiters = {}
            return function(fn, ...)
                local co = coroutine.running()
                if owner and owner ~= co then
                    waiters[#waiters + 1] = co
                    coroutine.yield("wait_lock")
                end
                owner = co
                local res = table.pack(pcall(fn, ...))
                local next_co = table.remove(waiters, 1)
                owner = next_co
                if next_co then
                    ready[#ready + 1] = next_co
                end
                if not res[1] then
                    error(res[2], 0)
                end
                return table.unpack(res, 2, res.n)
            end
        end

        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")

        -- 先建一个随后变空闲超时的租约
        local initial = pool:acquire(auth)
        pool:finish_exec(initial)
        now = 200
        assert.are.equal(1, #created)

        on_destroy = function() coroutine.yield("in_destroy") end
        on_create = function() coroutine.yield("in_create") end

        local co_reap = coroutine.create(function() pool:reap_idle() end)
        local ok_r, ev_r = coroutine.resume(co_reap)
        assert.is_true(ok_r)
        assert.are.equal("in_destroy", ev_r)

        local lease_b, lease_c
        local co_b = coroutine.create(function() lease_b = pool:acquire(auth) end)
        local ok_b, ev_b = coroutine.resume(co_b)
        assert.is_true(ok_b)
        assert.are.equal("wait_lock", ev_b)

        -- 回收完成，锁引用计数仍 > 0，不能删锁
        assert.is_true(coroutine.resume(co_reap))
        assert.is_table(pool.locks[auth.lease_hash])

        -- 唤醒排队的 B，B 进入 create_group 并让出
        local next_b = table.remove(ready, 1)
        assert.are.equal(co_b, next_b)
        local ok_b2, ev_b2 = coroutine.resume(co_b)
        assert.is_true(ok_b2)
        assert.are.equal("in_create", ev_b2)

        -- 第三个请求 C 此时到达，必须挂在同一把锁上等待 B
        local co_c = coroutine.create(function() lease_c = pool:acquire(auth) end)
        local ok_c, ev_c = coroutine.resume(co_c)
        assert.is_true(ok_c)
        assert.are.equal("wait_lock", ev_c)

        -- B 完成创建，随后 C 唤醒并直接复用 B 建出的同一个 Pod
        assert.is_true(coroutine.resume(co_b))
        local next_c = table.remove(ready, 1)
        assert.are.equal(co_c, next_c)
        assert.is_true(coroutine.resume(co_c))

        assert.are.equal(2, #created) -- 初始 1 个 + 回收后重建 1 个，B/C 共享不重复创建
        assert.are.equal(lease_b, lease_c)
        assert.are.equal(2, lease_b.active)
        assert.is_nil(pool.locks[auth.lease_hash])
    end)

    it("状态查询 unknown 时只让本次请求失败，不销毁租约也不影响在途命令", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")

        local cancelled = false
        local l1 = pool:acquire(auth)
        pool:register_exec(l1, function() cancelled = true end)

        check_override = function() return "unknown" end
        assert.error_matches(function()
            pool:acquire(auth)
        end, "沙盒状态暂时无法确认，请重试")
        assert.is_false(cancelled)
        assert.are.equal(0, #destroyed)
        assert.are.equal(1, l1.active)
        assert.are.equal(l1, pool.leases[auth.lease_hash])

        check_override = nil
        local l2 = pool:acquire(auth)
        assert.are.equal(l1, l2)
        assert.are.equal(2, l1.active)
    end)

    it("删除失败后租约保留 doomed 状态不可复用，release 返回失败并由 reap_idle 重试", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")
        local l1 = pool:acquire(auth)
        pool:finish_exec(l1)

        destroy_result = false
        local ok_rel = pool:release_lease("agent", "workspace", "k1")
        assert.is_false(ok_rel)
        assert.is_true(pool.leases[auth.lease_hash].doomed)
        assert.error_matches(function()
            pool:acquire(auth)
        end, "正在清理中")
        assert.is_nil(pool:acquire(make_auth(policies, "k1", "workspace", { existing_only = true })))

        -- API 恢复后 reap_idle 重试成功并清理租约
        destroy_result = true
        pool:reap_idle()
        assert.is_nil(pool.leases[auth.lease_hash])
        local l2 = pool:acquire(auth)
        assert.are.equal(2, #created)
        assert.is_false(l2.doomed)
    end)

    it("创建过程中触发 cleanup_app 时立即销毁新 Pod 并报错", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")

        on_create = function()
            pool:cleanup_app("agent")
        end

        assert.error_matches(function()
            pool:acquire(auth)
        end, "应用沙盒已撤销")
        assert.is_nil(pool.leases[auth.lease_hash])
        assert.are.equal(auth.lease_hash, destroyed[1])
    end)

    it("单个模板下线不影响同应用其他模板，活跃租约待命令结束后再销毁", function()
        local helper_tpl = {
            idle_timeout_seconds = 60,
            egress = false,
            egress_ports = {},
            containers = {
                {
                    name = "worker",
                    image = "helper:local",
                    image_id = "sha256:ccc",
                    user = "65532:65532",
                },
            },
            channels = {
                run = { container = "worker", argv = { "/bin/true" } },
            },
        }
        local policies_both = make_policy(4, "sha256:aaa", { helper = helper_tpl })
        local policies_ws_only = make_policy(4, "sha256:aaa")
        local pool = LeasePool:new(driver, function() return now end)

        local ws_lease = pool:acquire(make_auth(policies_both, "ws-1", "workspace"))
        local ws_cancelled = false
        pool:register_exec(ws_lease, function() ws_cancelled = true end)

        local helper_idle = pool:acquire(make_auth(policies_both, "h-idle", "helper",
            { channel = "run", subpath = false }))
        pool:finish_exec(helper_idle)

        local helper_busy = pool:acquire(make_auth(policies_both, "h-busy", "helper",
            { channel = "run", subpath = false }))
        local busy_cancelled = false
        local busy_eid = pool:register_exec(helper_busy, function() busy_cancelled = true end)

        -- 仅下线 helper 模板，保留 workspace
        pool:reconcile_policies(policies_ws_only)
        assert.are.equal(0, #cleaned_apps)
        assert.is_false(ws_cancelled)
        assert.are.equal(ws_lease, pool.leases[ws_lease.lease_hash])
        assert.is_nil(pool.leases[helper_idle.lease_hash])
        assert.are.equal(1, #destroyed)
        assert.are.equal(helper_idle.lease_hash, destroyed[1])

        -- 活跃中的 helper 租约未被强制中断，标记为 retired
        assert.is_false(busy_cancelled)
        assert.is_true(helper_busy.retired)
        assert.are.equal(helper_busy, pool.leases[helper_busy.lease_hash])

        -- 命令完成后自动销毁
        pool:finish_exec(helper_busy, busy_eid)
        assert.is_nil(pool.leases[helper_busy.lease_hash])
        assert.are.equal(2, #destroyed)
        assert.are.equal(helper_busy.lease_hash, destroyed[2])
    end)
end)
