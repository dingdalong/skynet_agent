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

---@class sandbox_manager.LeasePool
---@field driver table
---@field now fun(): number
---@field leases table<string, sandbox_manager.Lease>
---@field pending_creates table<string, string> lease_hash -> app_id
---@field locks table<string, function>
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
    self.next_exec_id = 0
end

---@param lease_hash string
---@return function
function LeasePool:_lock(lease_hash)
    local lock = self.locks[lease_hash]
    if not lock then
        lock = queue()
        self.locks[lease_hash] = lock
    end
    return lock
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

---@param lease sandbox_manager.Lease
function LeasePool:_destroy_lease(lease)
    cancel_lease_execs(lease)
    self.leases[lease.lease_hash] = nil
    local ok, err = pcall(self.driver.destroy_group, self.driver, lease.handle)
    if not ok then
        log.failure("sandbox_manager", "destroy_group lease=" .. lease.lease_hash, err)
    end
end

---获取或整组创建沙盒租约；existing_only=true 且无存活租约时返回 nil。
---@param auth table
---@return sandbox_manager.Lease?
function LeasePool:acquire(auth)
    local lease_hash = auth.lease_hash
    return self:_lock(lease_hash)(function()
        local existing = self.leases[lease_hash]
        if existing then
            assert(existing.subpath == auth.subpath, "沙盒租约挂载子路径冲突")
            local alive = self.driver:check_group(existing.handle)
            if alive and existing.fingerprint == auth.fingerprint then
                existing.active = existing.active + 1
                existing.last_used = self.now()
                return existing
            end
            if auth.existing_only then
                if not alive and existing.active == 0 then
                    self:_destroy_lease(existing)
                end
                return nil
            end
            if existing.fingerprint ~= auth.fingerprint and existing.active > 0 then
                error("上一版本的沙盒操作正在结束，请稍后重试", 0)
            end
            self:_destroy_lease(existing)
        elseif auth.existing_only then
            return nil
        end

        local max_concurrent = auth.app_policy.sandboxes.max_concurrent or 1
        if self:_count_app_leases(auth.app_id) >= max_concurrent then
            error("沙盒并发数量已达上限", 0)
        end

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
        }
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
end

---显式释放单个沙盒租约（如用户删除项目）。
---@param app_id string
---@param template_name string
---@param lease_key string
function LeasePool:release_lease(app_id, template_name, lease_key)
    local lease_hash = Policy.lease_hash(app_id, template_name, lease_key)
    self:_lock(lease_hash)(function()
        local existing = self.leases[lease_hash]
        if existing then
            self:_destroy_lease(existing)
        else
            self.driver:destroy_group({ lease_hash = lease_hash })
        end
    end)
    self.locks[lease_hash] = nil
end

---按应用整组销毁全部沙盒（应用停用、下架或策略撤回时调用）。
---@param app_id string
function LeasePool:cleanup_app(app_id)
    local doomed = {}
    for hash, lease in pairs(self.leases) do
        if lease.app_id == app_id then
            doomed[#doomed + 1] = hash
        end
    end
    for _, hash in ipairs(doomed) do
        self:_lock(hash)(function()
            local lease = self.leases[hash]
            if lease and lease.app_id == app_id then
                self:_destroy_lease(lease)
            end
        end)
        self.locks[hash] = nil
    end
    local ok, err = pcall(self.driver.cleanup_app, self.driver, app_id)
    if not ok then
        log.failure("sandbox_manager", "cleanup_app app=" .. app_id, err)
    end
end

---根据最新策略快照清理已撤回应用或模板已变更的空闲沙盒。
---@param new_policies table<string, table>
function LeasePool:reconcile_policies(new_policies)
    local removed_apps = {}
    local stale_hashes = {}
    for hash, lease in pairs(self.leases) do
        local app_policy = new_policies[lease.app_id]
        if not app_policy or not app_policy.sandboxes
            or not app_policy.sandboxes.templates[lease.template_name] then
            removed_apps[lease.app_id] = true
        else
            local expected_fp = Policy.template_fingerprint(app_policy, lease.template_name)
            if lease.fingerprint ~= expected_fp and lease.active == 0 then
                stale_hashes[#stale_hashes + 1] = { hash = hash, expected_fp = expected_fp }
            end
        end
    end
    for app_id in pairs(removed_apps) do
        self:cleanup_app(app_id)
    end
    for _, item in ipairs(stale_hashes) do
        self:_lock(item.hash)(function()
            local lease = self.leases[item.hash]
            if lease and lease.active == 0 and lease.fingerprint ~= item.expected_fp then
                self:_destroy_lease(lease)
            end
        end)
    end
end

---统一空闲回收：整个沙盒组共享一个 idleTimeoutSeconds，空闲超时后整组销毁。
function LeasePool:reap_idle()
    local now = self.now()
    local expired = {}
    for hash, lease in pairs(self.leases) do
        if lease.active == 0 and now - lease.last_used >= lease.idle_timeout_seconds then
            expired[#expired + 1] = hash
        end
    end
    for _, hash in ipairs(expired) do
        self:_lock(hash)(function()
            local lease = self.leases[hash]
            if lease and lease.active == 0 and self.now() - lease.last_used >= lease.idle_timeout_seconds then
                self:_destroy_lease(lease)
            end
        end)
        if not self.leases[hash] then
            self.locks[hash] = nil
        end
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
