local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local log = require("log")
local Policy = require("policy")

---@class sandbox_manager.Lease
---@field lease_hash string
---@field app_id string
---@field template_name string
---@field lease_key string
---@field subpath string?
---@field fingerprint string
---@field idle_timeout_seconds integer
---@field handle table
---@field active integer
---@field last_used number
---@field execs table<integer, fun()>
---@field doomed boolean
---@field retired boolean

---@class sandbox_manager.LeasePool
---@field driver table
---@field now fun(): number
---@field leases table<string, sandbox_manager.Lease>
---@field pending_creates table<string, string> lease_hash -> app_id
---@field locks table<string, { lock: function, refs: integer }>
---@field app_generation table<string, integer>
---@field next_exec_id integer
local LeasePool = class()

---@param driver table
---@param clock (fun(): number)?
function LeasePool:ctor(driver, clock)
    self.driver = assert(driver, "缺少沙盒驱动")
    self.now = clock or function()
        return skynet.now() / 100
    end
    self.leases = {}
    self.pending_creates = {}
    self.locks = {}
    self.app_generation = {}
    self.next_exec_id = 0
end

---带引用计数的按租约串行锁：仅在最后一个等待者退出后才清理锁对象。
---@param lease_hash string
---@param fn fun(): ...
---@return ...
function LeasePool:_with_lock(lease_hash, fn)
    local entry = self.locks[lease_hash]
    if not entry then
        entry = { lock = queue(), refs = 0 }
        self.locks[lease_hash] = entry
    end
    entry.refs = entry.refs + 1
    local results = table.pack(pcall(entry.lock, fn))
    entry.refs = entry.refs - 1
    if entry.refs <= 0 and self.locks[lease_hash] == entry then
        self.locks[lease_hash] = nil
    end
    if not results[1] then
        error(results[2], 0)
    end
    return table.unpack(results, 2, results.n)
end

---@param app_id string
---@return integer
function LeasePool:_count_app_leases(app_id)
    local count = 0
    for _, lease in pairs(self.leases) do
        if lease.app_id == app_id then
            count = count + 1
        end
    end
    for hash, owner in pairs(self.pending_creates) do
        if owner == app_id and not self.leases[hash] then
            count = count + 1
        end
    end
    return count
end

---@param lease sandbox_manager.Lease
local function cancel_lease_execs(lease)
    local callbacks = {}
    for exec_id, cancel in pairs(lease.execs) do
        callbacks[#callbacks + 1] = cancel
        lease.execs[exec_id] = nil
    end
    for _, cancel in ipairs(callbacks) do
        pcall(cancel)
    end
end

---按租约标签销毁 Pod；失败时保留 doomed 标记供空闲回收周期重试。
---@param lease sandbox_manager.Lease
---@return boolean ok, string? err
function LeasePool:_destroy_lease(lease)
    cancel_lease_execs(lease)
    lease.doomed = true
    local ok_call, ok_del, err = pcall(self.driver.destroy_group, self.driver, lease.lease_hash)
    if ok_call and ok_del ~= false then
        if self.leases[lease.lease_hash] == lease then
            self.leases[lease.lease_hash] = nil
        end
        return true, nil
    end
    local reason = not ok_call and tostring(ok_del) or tostring(err or "destroy_group failed")
    log.failure("sandbox_manager", "destroy_group lease=" .. lease.lease_hash, reason)
    return false, reason
end

---获取或整组创建沙盒租约；existing_only=true 且无存活租约时返回 nil。
---@param auth table
---@return sandbox_manager.Lease?
function LeasePool:acquire(auth)
    local lease_hash = auth.lease_hash
    return self:_with_lock(lease_hash, function()
        local existing = self.leases[lease_hash]
        if existing then
            if existing.doomed then
                if auth.existing_only then
                    return nil
                end
                error("沙盒正在清理中，请稍后重试", 0)
            end
            assert(existing.subpath == auth.subpath, "沙盒租约挂载子路径冲突")
            if existing.retired then
                if auth.existing_only then
                    return nil
                end
                if existing.active > 0 then
                    error("上一版本的沙盒操作正在结束，请稍后重试", 0)
                end
                assert(self:_destroy_lease(existing), "清理旧沙盒失败，请稍后重试")
            else
                local state = self.driver:check_group(existing.handle)
                if state == "unknown" then
                    error("沙盒状态暂时无法确认，请重试", 0)
                end
                if state == "alive" and existing.fingerprint == auth.fingerprint then
                    existing.active = existing.active + 1
                    existing.last_used = self.now()
                    return existing
                end
                if auth.existing_only then
                    if state == "dead" and existing.active == 0 then
                        self:_destroy_lease(existing)
                    end
                    return nil
                end
                if existing.fingerprint ~= auth.fingerprint and existing.active > 0 then
                    error("上一版本的沙盒操作正在结束，请稍后重试", 0)
                end
                assert(self:_destroy_lease(existing), "清理旧沙盒失败，请稍后重试")
            end
        elseif auth.existing_only then
            return nil
        end

        local max_concurrent = auth.app_policy.sandboxes.max_concurrent or 1
        if self:_count_app_leases(auth.app_id) >= max_concurrent then
            error("沙盒并发数量已达上限", 0)
        end

        local gen = self.app_generation[auth.app_id] or 0
        self.pending_creates[lease_hash] = auth.app_id
        local ok, handle_or_err = pcall(self.driver.create_group, self.driver, {
            app_id = auth.app_id,
            template_name = auth.template_name,
            lease_hash = lease_hash,
            subpath = auth.subpath,
            display_name = auth.display_name,
            volume_name = auth.app_policy.volume_name,
            template = auth.template,
        })
        self.pending_creates[lease_hash] = nil
        if not ok then
            error(handle_or_err, 0)
        end

        local lease = {
            lease_hash = lease_hash,
            app_id = auth.app_id,
            template_name = auth.template_name,
            lease_key = auth.lease_key,
            subpath = auth.subpath,
            fingerprint = auth.fingerprint,
            idle_timeout_seconds = auth.template.idle_timeout_seconds or 300,
            handle = handle_or_err,
            active = 1,
            last_used = self.now(),
            execs = {},
            doomed = false,
            retired = false,
        }

        -- 创建期间若应用被撤销，立即销毁刚建好的 Pod；若删除失败则以 doomed 留表重试。
        if (self.app_generation[auth.app_id] or 0) ~= gen then
            lease.active = 0
            self.leases[lease_hash] = lease
            self:_destroy_lease(lease)
            error("应用沙盒已撤销", 0)
        end

        self.leases[lease_hash] = lease
        return lease
    end)
end

---@param lease sandbox_manager.Lease
---@param cancel_fn fun()
---@return integer
function LeasePool:register_exec(lease, cancel_fn)
    self.next_exec_id = self.next_exec_id + 1
    local id = self.next_exec_id
    lease.execs[id] = cancel_fn
    return id
end

---@param lease sandbox_manager.Lease
---@param exec_id integer?
function LeasePool:finish_exec(lease, exec_id)
    if exec_id then
        lease.execs[exec_id] = nil
    end
    lease.active = math.max(0, lease.active - 1)
    lease.last_used = self.now()
    if lease.active == 0 and lease.retired and not lease.doomed
        and self.leases[lease.lease_hash] == lease then
        self:_with_lock(lease.lease_hash, function()
            local current = self.leases[lease.lease_hash]
            if current == lease and current.active == 0 and current.retired and not current.doomed then
                self:_destroy_lease(current)
            end
        end)
    end
end

---显式释放单个沙盒租约（如用户删除项目）；删除失败返回 false 防止上层误删挂载目录。
---@param app_id string
---@param template_name string
---@param lease_key string
---@return boolean ok, string? err
function LeasePool:release_lease(app_id, template_name, lease_key)
    local lease_hash = Policy.lease_hash(app_id, template_name, lease_key)
    return self:_with_lock(lease_hash, function()
        local existing = self.leases[lease_hash]
        if existing then
            return self:_destroy_lease(existing)
        end
        local ok_call, ok_del, err = pcall(self.driver.destroy_group, self.driver, lease_hash)
        if ok_call and ok_del ~= false then
            return true, nil
        end
        local reason = not ok_call and tostring(ok_del) or tostring(err or "destroy_group failed")
        log.failure("sandbox_manager", "release_lease lease=" .. lease_hash, reason)
        return false, reason
    end)
end

---按应用整组销毁全部沙盒（应用停用、下架或策略撤回时调用）。
---@param app_id string
function LeasePool:cleanup_app(app_id)
    self.app_generation[app_id] = (self.app_generation[app_id] or 0) + 1
    local doomed = {}
    for hash, lease in pairs(self.leases) do
        if lease.app_id == app_id then
            doomed[#doomed + 1] = hash
        end
    end
    for _, hash in ipairs(doomed) do
        self:_with_lock(hash, function()
            local lease = self.leases[hash]
            if lease and lease.app_id == app_id then
                self:_destroy_lease(lease)
            end
        end)
    end
    local ok, err = pcall(self.driver.cleanup_app, self.driver, app_id)
    if not ok then
        log.failure("sandbox_manager", "cleanup_app app=" .. app_id, err)
    end
end

---根据最新策略快照清理已撤回应用、已下线模板或配置已变更的空闲沙盒。
---@param new_policies table<string, table>
function LeasePool:reconcile_policies(new_policies)
    local removed_apps = {}
    local retired_hashes = {}
    local stale_hashes = {}
    for hash, lease in pairs(self.leases) do
        if not lease.doomed then
            local app_policy = new_policies[lease.app_id]
            if not app_policy or type(app_policy.sandboxes) ~= "table" then
                removed_apps[lease.app_id] = true
            elseif type(app_policy.sandboxes.templates) ~= "table"
                or not app_policy.sandboxes.templates[lease.template_name] then
                lease.retired = true
                if lease.active == 0 then
                    retired_hashes[#retired_hashes + 1] = hash
                end
            else
                local expected_fp = Policy.template_fingerprint(app_policy, lease.template_name)
                if lease.fingerprint ~= expected_fp and lease.active == 0 then
                    stale_hashes[#stale_hashes + 1] = { hash = hash, expected_fp = expected_fp }
                end
            end
        end
    end
    for app_id in pairs(removed_apps) do
        self:cleanup_app(app_id)
    end
    for _, hash in ipairs(retired_hashes) do
        self:_with_lock(hash, function()
            local lease = self.leases[hash]
            if lease and lease.retired and lease.active == 0 then
                self:_destroy_lease(lease)
            end
        end)
    end
    for _, item in ipairs(stale_hashes) do
        self:_with_lock(item.hash, function()
            local lease = self.leases[item.hash]
            if lease and not lease.doomed and lease.active == 0 and lease.fingerprint ~= item.expected_fp then
                self:_destroy_lease(lease)
            end
        end)
    end
end

---统一空闲回收与失败删除重试：整个沙盒组共享一个 idleTimeoutSeconds，空闲超时或 doomed 时整组销毁。
function LeasePool:reap_idle()
    local now = self.now()
    local candidates = {}
    for hash, lease in pairs(self.leases) do
        if lease.doomed
            or (lease.active == 0 and (lease.retired or now - lease.last_used >= lease.idle_timeout_seconds)) then
            candidates[#candidates + 1] = hash
        end
    end
    for _, hash in ipairs(candidates) do
        self:_with_lock(hash, function()
            local lease = self.leases[hash]
            if lease and (lease.doomed
                    or (lease.active == 0 and (lease.retired or self.now() - lease.last_used >= lease.idle_timeout_seconds))) then
                self:_destroy_lease(lease)
            end
        end)
    end
end

---关服前取消在途执行并销毁全部沙盒与执行网络。
function LeasePool:destroy_all()
    local hashes = {}
    for hash in pairs(self.leases) do
        hashes[#hashes + 1] = hash
    end
    for _, hash in ipairs(hashes) do
        local lease = self.leases[hash]
        if lease then
            self:_destroy_lease(lease)
        end
    end
    self.leases = {}
    self.locks = {}
    local ok, err = pcall(self.driver.cleanup_orphans, self.driver, true)
    if not ok then
        log.failure("sandbox_manager", "destroy_all cleanup_orphans", err)
    end
end

return LeasePool
