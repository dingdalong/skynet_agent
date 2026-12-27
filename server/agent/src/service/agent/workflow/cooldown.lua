local class = require("class")
local skynet = require("skynet")
local config = require("etc.cfg").agent

---用户级配额冷却与沙盒满容合并抖动等待器（按 `kernel_type` 合并，绝不产生 N 路并发轮询，关服或取消立刻唤醒）。
---@class agent.workflow.Cooldown
---@field kernel_state table<string, { until_ms: integer, consecutive: integer, waiters: table<string, { co: thread, reason: string? }> }>
---@field sandbox_waiters table<string, { co: thread, reason: string? }>
---@field sandbox_timer_armed boolean
---@field sandbox_attempts integer
---@field draining boolean
---@field now_ms_fn fun(): integer
---@field sleep_ticks_fn (fun(ticks: integer))?
---@field sandbox_base_ticks integer
---@field sandbox_max_ticks integer
local Cooldown = class()

local DEFAULT_MIN_SECONDS = 60
local DEFAULT_MAX_SECONDS = 1800
local DEFAULT_SANDBOX_BASE_TICKS = 200 -- 2s
local DEFAULT_SANDBOX_MAX_TICKS = 1500 -- 15s

---@param opts table?
function Cooldown:ctor(opts)
    opts = type(opts) == "table" and opts or {}
    self.kernel_state = {}
    self.sandbox_waiters = {}
    self.sandbox_timer_armed = false
    self.sandbox_attempts = 0
    self.draining = false
    self.now_ms_fn = type(opts.now_ms) == "function" and opts.now_ms or function()
        return os.time() * 1000
    end
    self.sandbox_base_ticks = math.max(1, tonumber(opts.sandbox_base_ticks) or DEFAULT_SANDBOX_BASE_TICKS)
    self.sandbox_max_ticks = math.max(self.sandbox_base_ticks,
        tonumber(opts.sandbox_max_ticks) or DEFAULT_SANDBOX_MAX_TICKS)
end

---@return integer, integer
local function cooldown_bounds()
    local wf = config and config.workflow or nil
    local min_s = (wf and tonumber(wf.cooldown_min_seconds)) or DEFAULT_MIN_SECONDS
    local max_s = (wf and tonumber(wf.cooldown_max_seconds)) or DEFAULT_MAX_SECONDS
    if max_s < min_s then max_s = min_s end
    return math.floor(min_s), math.floor(max_s)
end

---@param kernel_type string
---@return table
function Cooldown:_state(kernel_type)
    local st = self.kernel_state[kernel_type]
    if not st then
        st = { until_ms = 0, consecutive = 0, waiters = {} }
        self.kernel_state[kernel_type] = st
    end
    return st
end

---记录一次配额限流并合并计算该 `kernel_type` 的冷却截止时间（60s..1800s 退避）。
---@param kernel_type string
---@param retry_after_seconds number?
---@return integer until_ms
function Cooldown:record_rate_limit(kernel_type, retry_after_seconds)
    local st = self:_state(kernel_type)
    local min_s, max_s = cooldown_bounds()
    local delay_s
    if type(retry_after_seconds) == "number" and retry_after_seconds > 0 then
        delay_s = math.max(min_s, math.min(max_s, math.ceil(retry_after_seconds)))
    else
        local exp = math.min(st.consecutive, 6)
        delay_s = math.min(max_s, min_s * (2 ^ exp))
    end
    st.consecutive = st.consecutive + 1
    local candidate = self.now_ms_fn() + delay_s * 1000
    if candidate > st.until_ms then
        st.until_ms = candidate
    end
    return st.until_ms
end

---内核调用成功后重置连续限流退避计数与沙盒满退避计数。
---@param kernel_type string
function Cooldown:record_success(kernel_type)
    local st = self.kernel_state[kernel_type]
    if st then
        st.consecutive = 0
        if st.until_ms <= self.now_ms_fn() then
            st.until_ms = 0
        end
    end
    self.sandbox_attempts = 0
end

---等待指定内核冷却到期（支持关服排空或任务取消立即唤醒）。
---@param kernel_type string
---@param target_until_ms integer
---@param task_id string
---@return boolean ready
---@return string? stop_reason
function Cooldown:wait_cooldown(kernel_type, target_until_ms, task_id)
    if self.draining then return false, "draining" end
    local st = self:_state(kernel_type)
    local until_ms = math.max(tonumber(target_until_ms) or 0, st.until_ms or 0)
    local remain_ms = until_ms - self.now_ms_fn()
    if remain_ms <= 0 then
        return true, nil
    end
    local co = coroutine.running()
    local entry = { co = co, reason = nil, done = false }
    st.waiters[task_id] = entry
    local ticks = math.max(1, math.ceil(remain_ms / 10))
    skynet.timeout(ticks, function()
        if not entry.done then
            entry.done = true
            if st.waiters[task_id] == entry then
                st.waiters[task_id] = nil
            end
            skynet.wakeup(co)
        end
    end)
    skynet.wait(co)
    if st.waiters[task_id] == entry then
        st.waiters[task_id] = nil
    end
    if self.draining or entry.reason == "draining" then
        return false, "draining"
    end
    if entry.reason then
        return false, entry.reason
    end
    return true, nil
end

---合并抖动等待沙盒容量释放（同用户多个任务共用单个退避定时器，不计失败次数，关服或取消立醒）。
---@param task_id string
---@return boolean ready
---@return string? stop_reason
function Cooldown:wait_sandbox_capacity(task_id)
    if self.draining then return false, "draining" end
    local co = coroutine.running()
    local entry = { co = co, reason = nil, done = false }
    self.sandbox_waiters[task_id] = entry

    if not self.sandbox_timer_armed then
        self.sandbox_timer_armed = true
        local exp = math.min(self.sandbox_attempts, 4)
        self.sandbox_attempts = self.sandbox_attempts + 1
        local base = math.min(self.sandbox_max_ticks, self.sandbox_base_ticks * (2 ^ exp))
        local jitter = math.floor(base * 0.25)
        local delay = base + (jitter > 0 and math.random(0, jitter) or 0)
        skynet.timeout(math.max(1, delay), function()
            self.sandbox_timer_armed = false
            self:_wake_all_sandbox_waiters(nil)
        end)
    end

    skynet.wait(co)
    if self.sandbox_waiters[task_id] == entry then
        self.sandbox_waiters[task_id] = nil
    end
    if self.draining or entry.reason == "draining" then
        return false, "draining"
    end
    if entry.reason then
        return false, entry.reason
    end
    return true, nil
end

---@param reason string?
function Cooldown:_wake_all_sandbox_waiters(reason)
    local pending = self.sandbox_waiters
    self.sandbox_waiters = {}
    for _, entry in pairs(pending) do
        if not entry.done then
            entry.done = true
            entry.reason = reason
            skynet.wakeup(entry.co)
        end
    end
end

---当任一沙盒释放时可主动唤醒等待沙盒容量的协程。
function Cooldown:notify_sandbox_freed()
    self.sandbox_attempts = 0
    if next(self.sandbox_waiters) then
        self:_wake_all_sandbox_waiters(nil)
    end
end

---取消单个任务正在进行的冷却或沙盒容量等待。
---@param task_id string
---@param reason string?
function Cooldown:cancel_task(task_id, reason)
    local tag = reason or "cancelled"
    local sb = self.sandbox_waiters[task_id]
    if sb and not sb.done then
        self.sandbox_waiters[task_id] = nil
        sb.done = true
        sb.reason = tag
        skynet.wakeup(sb.co)
    end
    for _, st in pairs(self.kernel_state) do
        local w = st.waiters[task_id]
        if w and not w.done then
            st.waiters[task_id] = nil
            w.done = true
            w.reason = tag
            skynet.wakeup(w.co)
        end
    end
end

---停服排空：立刻唤醒当前用户全部冷却与沙盒容量等待协程，绝不拖延 drain。
function Cooldown:begin_drain()
    self.draining = true
    self:_wake_all_sandbox_waiters("draining")
    for _, st in pairs(self.kernel_state) do
        local waiters = st.waiters
        st.waiters = {}
        for _, entry in pairs(waiters) do
            if not entry.done then
                entry.done = true
                entry.reason = "draining"
                skynet.wakeup(entry.co)
            end
        end
    end
end

return Cooldown
