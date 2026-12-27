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
---@field mount_subpaths table<string, string>?
---@field owner_uid string
---@field idle_timeout_seconds integer
---@field handle table
---@field active integer
---@field last_used number
---@field execs table<integer, fun(reason?: string)>
---@field doomed boolean

---@class sandbox_manager.LeasePool
---@field driver table
---@field now fun(): number
---@field leases table<string, sandbox_manager.Lease>
---@field pending_creates table<string, string> lease_hash -> app_id
---@field locks table<string, { lock: function, refs: integer }>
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

---@param a table<string, string>?
---@param b table<string, string>?
---@return boolean
local function same_mount_subpaths(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for k, v in pairs(a) do
        if b[k] ~= v then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

---@param lease sandbox_manager.Lease
---@param reason string?
local function cancel_lease_execs(lease, reason)
    local callbacks = {}
    for exec_id, cancel in pairs(lease.execs) do
        callbacks[#callbacks + 1] = cancel
        lease.execs[exec_id] = nil
    end
    for _, cancel in ipairs(callbacks) do
        pcall(cancel, reason)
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

---获取或整组创建归属于当前应用 Pod 的沙盒租约；existing_only=true 且无存活租约时返回 nil。
---@param auth table
---@return sandbox_manager.Lease?
function LeasePool:acquire(auth)
    local lease_hash = auth.lease_hash
    return self:_with_lock(lease_hash, function()
        local existing = self.leases[lease_hash]
        local max_concurrent = auth.app_policy.sandboxes.max_concurrent or 1
        -- 对确认属于新租约且当前已满容量的请求，在调用 K8s API 之前直接返回机器可读错误码。
        if not existing and not auth.existing_only and self:_count_app_leases(auth.app_id) >= max_concurrent then
            error("sandbox_capacity_full: 沙盒并发数量已达上限", 0)
        end

        local owner, owner_state = self.driver:resolve_app_owner(auth.app_id)
        if owner_state == "unknown" then
            error("沙盒状态暂时无法确认，请重试", 0)
        end
        if not owner then
            if auth.existing_only then
                return nil
            end
            error("应用实例未就绪，无法创建沙盒", 0)
        end

        existing = self.leases[lease_hash]
        if existing then
            if existing.doomed then
                if auth.existing_only then
                    return nil
                end
                error("沙盒正在清理中，请稍后重试", 0)
            end
            assert(same_mount_subpaths(existing.mount_subpaths, auth.mount_subpaths), "沙盒租约挂载子路径冲突")
            if existing.owner_uid == owner.uid then
                local state = self.driver:check_group(existing.handle)
                if state == "unknown" then
                    error("沙盒状态暂时无法确认，请重试", 0)
                end
                if state == "alive" then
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
                assert(self:_destroy_lease(existing), "清理旧沙盒失败，请稍后重试")
            else
                -- 归属应用 Pod 已被替换（发版、改参或驱逐）：旧沙盒交由 K8s 垃圾回收，不能继续复用。
                if auth.existing_only then
                    if existing.active == 0 then
                        self:_destroy_lease(existing)
                    end
                    return nil
                end
                if existing.active > 0 then
                    error("上一版本的沙盒操作正在结束，请稍后重试", 0)
                end
                assert(self:_destroy_lease(existing), "清理旧沙盒失败，请稍后重试")
            end
        elseif auth.existing_only then
            return nil
        end

        -- 清理该应用已失效旧 owner 的空闲内存登记，避免占用新应用 Pod 的并发配额。
        for other_hash, other in pairs(self.leases) do
            if other_hash ~= lease_hash and other.app_id == auth.app_id
                and not other.doomed and other.active == 0 and other.owner_uid ~= owner.uid then
                self.leases[other_hash] = nil
            end
        end

        if self:_count_app_leases(auth.app_id) >= max_concurrent then
            error("sandbox_capacity_full: 沙盒并发数量已达上限", 0)
        end

        self.pending_creates[lease_hash] = auth.app_id
        local ok, handle_or_err = pcall(self.driver.create_group, self.driver, {
            app_id = auth.app_id,
            template_name = auth.template_name,
            lease_hash = lease_hash,
            mount_subpaths = auth.mount_subpaths,
            display_name = auth.display_name,
            volume_name = auth.app_policy.volume_name,
            template = auth.template,
            resolved_internal_targets = auth.resolved_internal_targets,
            owner = owner,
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
            mount_subpaths = auth.mount_subpaths,
            owner_uid = owner.uid,
            idle_timeout_seconds = auth.template.idle_timeout_seconds or 300,
            handle = handle_or_err,
            active = 1,
            last_used = self.now(),
            execs = {},
            doomed = false,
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

---精确实例级销毁确认：仅销毁匹配 (pod_name, pod_uid) 的旧实例，绝不误删同 lease_hash 已替换的新 Pod；
---若命中当前共享实例则先向同实例其余活跃执行发送中断通知；内存为空（重启后）仍直查 K8s 完成核实。
---@param app_id string
---@param template_name string
---@param lease_key string
---@param pod_name string
---@param pod_uid string
---@return "confirmed_destroyed" | "unconfirmed" state, string? err
function LeasePool:release_and_confirm_instance(app_id, template_name, lease_key, pod_name, pod_uid)
    local lease_hash = Policy.lease_hash(app_id, template_name, lease_key)
    return self:_with_lock(lease_hash, function()
        local existing = self.leases[lease_hash]
        local matched = existing ~= nil
            and type(existing.handle) == "table"
            and existing.handle.pod_name == pod_name
            and existing.handle.pod_uid == pod_uid

        if matched then
            existing.doomed = true
            cancel_lease_execs(existing, "sandbox_instance_destroyed")
        end

        local ok_call, state, err = pcall(
            self.driver.destroy_and_confirm_gone,
            self.driver,
            app_id,
            lease_hash,
            pod_name,
            pod_uid
        )
        if not ok_call then
            local reason = tostring(state)
            log.failure("sandbox_manager", "release_confirm lease=" .. lease_hash, reason)
            return "unconfirmed", reason
        end
        if state == "confirmed_destroyed" then
            if matched and self.leases[lease_hash] == existing then
                self.leases[lease_hash] = nil
            end
            return "confirmed_destroyed", nil
        end
        return "unconfirmed", err
    end)
end

---统一空闲回收、归属应用已下线清理与失败删除重试。
function LeasePool:reap_idle()
    local now = self.now()
    -- 先快照待查 app_id，避免在遍历 self.leases 期间因 resolve_app_owner 让出触发并发修改崩溃。
    local app_ids = {}
    local seen_apps = {}
    for _, lease in pairs(self.leases) do
        if not lease.doomed and lease.active == 0 and not seen_apps[lease.app_id] then
            seen_apps[lease.app_id] = true
            app_ids[#app_ids + 1] = lease.app_id
        end
    end
    local owner_by_app = {}
    for _, app_id in ipairs(app_ids) do
        local owner, state = self.driver:resolve_app_owner(app_id)
        owner_by_app[app_id] = { owner = owner, state = state }
    end

    local candidates = {}
    for hash, lease in pairs(self.leases) do
        local info = owner_by_app[lease.app_id]
        local owner_gone = info ~= nil and info.state ~= "unknown"
            and (info.owner == nil or info.owner.uid ~= lease.owner_uid)
        if lease.doomed
            or (lease.active == 0 and (owner_gone or now - lease.last_used >= lease.idle_timeout_seconds)) then
            candidates[#candidates + 1] = { hash = hash, lease = lease, owner_gone = owner_gone }
        end
    end
    for _, item in ipairs(candidates) do
        self:_with_lock(item.hash, function()
            local lease = self.leases[item.hash]
            if not lease or lease ~= item.lease then return end
            if lease.doomed
                or (lease.active == 0 and (item.owner_gone or self.now() - lease.last_used >= lease.idle_timeout_seconds)) then
                self:_destroy_lease(lease)
            end
        end)
    end
end

---关服前取消在途执行并销毁全部沙盒。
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
