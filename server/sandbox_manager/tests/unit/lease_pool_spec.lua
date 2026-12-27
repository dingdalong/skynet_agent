local Scope = require("testkit.modules")
local Policy = require("policy")

describe("sandbox_manager 租约池与同生共死回收", function()
    local scope, LeasePool, driver, now, created, destroyed, alive_map
    local check_override, destroy_result, on_create, on_destroy, queue_factory
    local current_owner, owner_status, resolve_calls, confirm_calls, confirm_result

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
                        mount_app_volumes = {
                            { name = "workspace", mount_path = "/workspace", subpath_required = true, read_only = false },
                        },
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
        local mount_subpaths = opts.mount_subpaths
        if mount_subpaths == nil and opts.subpath ~= false then
            mount_subpaths = { workspace = opts.subpath or "u1/p1" }
        end
        return Policy.authorize(policies, {
            app_id = "agent",
            token = "tok",
            template = template_name or "workspace",
            lease_key = lease_key or "k1",
            mountSubpaths = mount_subpaths,
            channel = opts.channel or "exec",
            existing_only = opts.existing_only,
        })
    end

    before_each(function()
        now = 100
        created, destroyed, alive_map = {}, {}, {}
        check_override, destroy_result, on_create, on_destroy = nil, true, nil, nil
        current_owner = { name = "app-d4f0bc5a29de-pod1", uid = "uid-1" }
        owner_status = "ok"
        resolve_calls = 0
        confirm_calls = {}
        confirm_result = "confirmed_destroyed"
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
            resolve_app_owner = function()
                resolve_calls = resolve_calls + 1
                if owner_status ~= "ok" then
                    return nil, owner_status
                end
                return current_owner, "ok"
            end,
            create_group = function(_, spec)
                if on_create then on_create(spec) end
                seq = seq + 1
                local handle = {
                    lease_hash = spec.lease_hash,
                    pod_name = "sb-agent-pod-" .. seq,
                    pod_uid = "pod-uid-" .. seq,
                    owner_uid = spec.owner and spec.owner.uid or nil,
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
            destroy_and_confirm_gone = function(_, app_id, lease_hash, pod_name, pod_uid)
                confirm_calls[#confirm_calls + 1] = {
                    app_id = app_id,
                    lease_hash = lease_hash,
                    pod_name = pod_name,
                    pod_uid = pod_uid,
                }
                if confirm_result == "confirmed_destroyed" then
                    return "confirmed_destroyed", nil
                end
                return "unconfirmed", "still terminating"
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
        assert.are.equal("uid-1", l1.owner_uid)

        -- 同一租约复用不增加并发租约数
        local l1_again = pool:acquire(auth1)
        assert.are.equal(l1, l1_again)
        assert.are.equal(2, l1.active)
        assert.are.equal(1, #created)

        pool:acquire(make_auth(policies, "k2", "workspace", { subpath = "u1/p2" }))
        assert.are.equal(2, #created)

        -- 满容量新租约先于 resolve_app_owner 早退，返回机器可读 sandbox_capacity_full
        local calls_before = resolve_calls
        assert.error_matches(function()
            pool:acquire(make_auth(policies, "k3", "workspace", { subpath = "u1/p3" }))
        end, "sandbox_capacity_full")
        assert.are.equal(calls_before, resolve_calls)

        -- 同 lease_hash 下 mount_subpaths 冲突直接拦截
        assert.error_matches(function()
            pool:acquire(make_auth(policies, "k1", "workspace", { subpath = "u1/other" }))
        end, "挂载子路径冲突")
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

    it("应用 Pod 替换导致 owner UID 变化时拒绝复用旧租约并重建；reap_idle 回收旧归属空闲租约", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth1 = make_auth(policies, "k1")
        local auth2 = make_auth(policies, "k2", "workspace", { subpath = "u1/p2" })

        local l1 = pool:acquire(auth1)
        pool:finish_exec(l1)
        local l2 = pool:acquire(auth2)
        pool:finish_exec(l2)
        assert.are.equal(2, #created)

        -- 应用 Pod 被替换（发版/改参数/驱逐）产生新 UID
        current_owner = { name = "app-d4f0bc5a29de-pod2", uid = "uid-2" }

        -- existing_only 发现 owner 变化后不复用旧租约
        assert.is_nil(pool:acquire(make_auth(policies, "k1", "workspace", { existing_only = true })))
        assert.are.equal(1, #destroyed)
        assert.is_nil(pool.leases[auth1.lease_hash])

        -- 新建租约归属新 UID，且不会受已过期旧租约占用 max_concurrent 影响
        local l1_new = pool:acquire(auth1)
        assert.are.equal("uid-2", l1_new.owner_uid)
        assert.are.equal(3, #created)

        -- reap_idle 自动清理仍挂旧 owner_uid 的空闲租约 l2，同时保留新归属 l1_new
        pool:finish_exec(l1_new)
        pool:reap_idle()
        assert.is_nil(pool.leases[auth2.lease_hash])
        assert.are.equal(l1_new, pool.leases[auth1.lease_hash])

        -- 应用 Pod 缺失时 acquire 拒绝建沙盒，reap_idle 回收空闲租约
        owner_status = "missing"
        assert.is_nil(pool:acquire(make_auth(policies, "k1", "workspace", { existing_only = true })))
        assert.error_matches(function()
            pool:acquire(auth1)
        end, "应用实例未就绪")
        pool:reap_idle()
        assert.is_nil(pool.leases[auth1.lease_hash])
    end)

    it("统一空闲超时整组回收，且 owner 查询 unknown 时不误杀存量租约", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")
        local lease = pool:acquire(auth)
        local eid = pool:register_exec(lease, function() end)

        now = 200
        pool:reap_idle()
        assert.are.equal(0, #destroyed)

        pool:finish_exec(lease, eid)
        owner_status = "unknown"
        assert.error_matches(function()
            pool:acquire(auth)
        end, "沙盒状态暂时无法确认，请重试")
        now = 259
        pool:reap_idle()
        assert.are.equal(0, #destroyed)
        assert.are.equal(lease, pool.leases[auth.lease_hash])

        owner_status = "ok"
        now = 260
        pool:reap_idle()
        assert.are.equal(1, #destroyed)
        assert.is_nil(pool.leases[auth.lease_hash])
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

    it("reap_idle 在 resolve_app_owner 让出期间并发增删租约不触发 invalid key to next，且 acquire 透传 resolved_internal_targets",
        function()
            local policies = make_policy(4)
            policies.agent.sandboxes.templates.workspace.resolved_internal_targets = {
                platform_web = "web-client.skynet-agent-core.svc:18788",
                platform_web_entry_port = "18788",
            }
            local seen_targets
            on_create = function(spec)
                seen_targets = spec.resolved_internal_targets
            end
            local pool = LeasePool:new(driver, function() return now end)
            local auth1 = make_auth(policies, "k1")
            local auth2 = make_auth(policies, "k2", "workspace", { subpath = "u1/p2" })
            local l1 = pool:acquire(auth1)
            assert.same({
                platform_web = "web-client.skynet-agent-core.svc:18788",
                platform_web_entry_port = "18788",
            }, seen_targets)
            pool:finish_exec(l1)
            local l2 = pool:acquire(auth2)
            pool:finish_exec(l2)

            -- 构造多个不同 app_id 的租约，并在 resolve_app_owner 让出时删除并新增 pool.leases 键
            pool.leases["other-hash"] = {
                lease_hash = "other-hash",
                app_id = "other-app",
                template_name = "workspace",
                lease_key = "ko",
                owner_uid = "uid-other",
                idle_timeout_seconds = 60,
                handle = { lease_hash = "other-hash", containers = {} },
                active = 0,
                last_used = now,
                execs = {},
                doomed = false,
            }
            local orig_resolve = driver.resolve_app_owner
            local mutated = false
            driver.resolve_app_owner = function(self_drv, app_id)
                if not mutated then
                    mutated = true
                    pool.leases[auth1.lease_hash] = nil
                    pool.leases["new-concurrent-hash"] = {
                        lease_hash = "new-concurrent-hash",
                        app_id = "new-app",
                        template_name = "workspace",
                        lease_key = "kn",
                        owner_uid = "uid-new",
                        idle_timeout_seconds = 60,
                        handle = { lease_hash = "new-concurrent-hash", containers = {} },
                        active = 1,
                        last_used = now,
                        execs = {},
                        doomed = false,
                    }
                end
                return orig_resolve(self_drv, app_id)
            end

            assert.has_no.errors(function()
                pool:reap_idle()
            end)
            assert.is_table(pool.leases["new-concurrent-hash"])
        end)

    it("release_and_confirm_instance 绑定具体实例：不误删新 Pod B、通知共享 Pod 其余执行、空内存重启直查 K8s", function()
        local policies = make_policy(2)
        local pool = LeasePool:new(driver, function() return now end)
        local auth = make_auth(policies, "k1")

        -- 创建 Pod A，并模拟共享 Pod 上存在另一个在途执行
        local l1 = pool:acquire(auth)
        local pod_a_name, pod_a_uid = l1.handle.pod_name, l1.handle.pod_uid
        local sibling_reason = nil
        pool:register_exec(l1, function(reason) sibling_reason = reason end)

        -- 1. 销毁命中当前共享实例 Pod A -> 向同实例其余活跃执行发送 sandbox_instance_destroyed 并清除租约
        local st1 = pool:release_and_confirm_instance("agent", "workspace", "k1", pod_a_name, pod_a_uid)
        assert.are.equal("confirmed_destroyed", st1)
        assert.are.equal("sandbox_instance_destroyed", sibling_reason)
        assert.is_nil(pool.leases[auth.lease_hash])

        -- 2. 同 lease_hash 重建新 Pod B；随后迟到的 Pod A release_confirm 绝不能碰新 Pod B
        local l2 = pool:acquire(auth)
        local pod_b_cancelled = false
        pool:register_exec(l2, function() pod_b_cancelled = true end)
        local st2 = pool:release_and_confirm_instance("agent", "workspace", "k1", pod_a_name, pod_a_uid)
        assert.are.equal("confirmed_destroyed", st2)
        assert.is_false(pod_b_cancelled)
        assert.are.equal(l2, pool.leases[auth.lease_hash])
        assert.is_false(l2.doomed)

        -- 3. Sandbox Manager 重启（内存 pool.leases 为空）仍直查驱动核实旧实例
        local fresh_pool = LeasePool:new(driver, function() return now end)
        confirm_result = "unconfirmed"
        local st3, err3 = fresh_pool:release_and_confirm_instance("agent", "workspace", "k1", pod_a_name, pod_a_uid)
        assert.are.equal("unconfirmed", st3)
        assert.is_string(err3)
        assert.are.equal(3, #confirm_calls)
    end)
end)
