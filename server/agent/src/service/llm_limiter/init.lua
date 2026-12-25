local class = require("class")
local skynet = require("skynet")
local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")
local Metrics = require("helper.metrics")

local MIN_CONCURRENT = 1
local MAX_CONCURRENT = 100
local DEFAULT_CONCURRENT = 10
local DB_TIMEOUT_TICKS = 300

---@class llm_limiter.WaitEntry
---@field ticket_id string
---@field priority "high"|"normal"
---@field co thread
---@field granted boolean
---@field cancelled boolean
---@field closed boolean

---@class llm_limiter.Service
---@field new fun(self: llm_limiter.Service): llm_limiter.Service
---@field limit integer
---@field active table<string, boolean>
---@field active_count integer
---@field high_queue llm_limiter.WaitEntry[]
---@field normal_queue llm_limiter.WaitEntry[]
---@field waiting_by_ticket table<string, llm_limiter.WaitEntry>
---@field closing boolean
local LlmLimiter = class()

LlmLimiter.MIN_CONCURRENT = MIN_CONCURRENT
LlmLimiter.MAX_CONCURRENT = MAX_CONCURRENT
LlmLimiter.DEFAULT_CONCURRENT = DEFAULT_CONCURRENT

LlmLimiter.commands = {
    acquire = true,
    release = true,
    cancel = true,
    set_limit = true,
    stats = true,
}

LlmLimiter.closing_commands = {
    release = true,
    cancel = true,
    stats = true,
}

---@return integer
local function default_limit()
    local ok, cfg = pcall(require, "etc.cfg")
    local configured = ok and type(cfg) == "table"
        and type(cfg.agent) == "table"
        and type(cfg.agent.llm) == "table"
        and cfg.agent.llm.max_concurrent_requests or nil
    if math.type(configured) == "integer" and configured >= MIN_CONCURRENT and configured <= MAX_CONCURRENT then
        return configured
    end
    return DEFAULT_CONCURRENT
end

---@param value any
---@return integer?
local function validate_limit(value)
    if math.type(value) ~= "integer" or value < MIN_CONCURRENT or value > MAX_CONCURRENT then
        return nil
    end
    return value
end

function LlmLimiter:ctor()
    self.limit = DEFAULT_CONCURRENT
    self.active = {}
    self.active_count = 0
    self.high_queue = {}
    self.normal_queue = {}
    self.waiting_by_ticket = {}
    self.closing = false
end

---启动时从数据库读取一次持久化并发上限；数据库查询失败或配置非法直接启动失败退出（fail-closed）。
function LlmLimiter:init()
    local fallback = default_limit()
    local code, doc = rpc.call_timeout(DB_TIMEOUT_TICKS, ".database", "find_one", "app_settings",
        { _id = "model_provider" })
    assert(code == error_code.succ, "无法从数据库读取模型并发上限配置: code=" .. tostring(code))
    if doc ~= nil then
        assert(type(doc) == "table", "数据库模型服务配置格式无效")
        local raw = doc.max_concurrent_requests
        if raw == nil or raw == 0 then
            self.limit = fallback
        else
            local parsed = validate_limit(raw)
            assert(parsed ~= nil, "数据库模型并发上限配置无效: " .. tostring(raw))
            self.limit = parsed
        end
    else
        self.limit = fallback
    end
    log.info("llm_limiter", "init", "limit=%d", self.limit)
end

---@param queue llm_limiter.WaitEntry[]
---@return llm_limiter.WaitEntry?
local function pop_active_entry(queue)
    while #queue > 0 do
        local entry = table.remove(queue, 1)
        if not entry.cancelled and not entry.closed then
            return entry
        end
    end
    return nil
end

---按高优优先于普通的顺序放行等待队列，直到达到并发上限或两队均空。
function LlmLimiter:_dispatch_next()
    while not self.closing and self.active_count < self.limit do
        local entry = pop_active_entry(self.high_queue) or pop_active_entry(self.normal_queue)
        if not entry then
            return
        end
        self.waiting_by_ticket[entry.ticket_id] = nil
        self.active[entry.ticket_id] = true
        self.active_count = self.active_count + 1
        entry.granted = true
        skynet.wakeup(entry.co)
    end
end

---@param queue llm_limiter.WaitEntry[]
---@param target llm_limiter.WaitEntry
local function remove_from_queue(queue, target)
    for index = 1, #queue do
        if queue[index] == target then
            table.remove(queue, index)
            return
        end
    end
end

---为一次 LLM 请求申请全局并发槽位；满槽时按优先级挂起排队，绝不拒绝请求。
---@param _context base.CommandContext?
---@param priority "high"|"normal"?
---@param ticket_id string
---@return { granted: boolean, reason?: string }
function LlmLimiter:acquire(_context, priority, ticket_id)
    assert(type(ticket_id) == "string" and ticket_id ~= "" and #ticket_id <= 128, "无效的并发排队 ticket_id")
    assert(not self.active[ticket_id] and not self.waiting_by_ticket[ticket_id],
        "重复的并发排队 ticket_id: " .. ticket_id)
    if self.closing then
        return { granted = false, reason = "closed" }
    end
    local normalized_priority = priority == "normal" and "normal" or "high"
    local has_ahead = #self.high_queue > 0 or (normalized_priority == "normal" and #self.normal_queue > 0)
    if self.active_count < self.limit and not has_ahead then
        self.active[ticket_id] = true
        self.active_count = self.active_count + 1
        return { granted = true }
    end

    local entry = {
        ticket_id = ticket_id,
        priority = normalized_priority,
        co = coroutine.running(),
        granted = false,
        cancelled = false,
        closed = false,
    }
    local target_queue = normalized_priority == "normal" and self.normal_queue or self.high_queue
    target_queue[#target_queue + 1] = entry
    self.waiting_by_ticket[ticket_id] = entry

    while not entry.granted and not entry.cancelled and not entry.closed do
        skynet.wait(entry.co)
    end
    if entry.granted then
        return { granted = true }
    end
    if entry.closed then
        return { granted = false, reason = "closed" }
    end
    return { granted = false, reason = "cancelled" }
end

---幂等归还已占用的并发槽位，并按优先级唤醒下一排队请求。
---@param _context base.CommandContext?
---@param ticket_id string
---@return boolean
function LlmLimiter:release(_context, ticket_id)
    if type(ticket_id) ~= "string" or ticket_id == "" then
        return false
    end
    if self.active[ticket_id] then
        self.active[ticket_id] = nil
        self.active_count = self.active_count - 1
        self:_dispatch_next()
    end
    return true
end

---取消仍在排队中的领号请求；若该票据刚刚获槽放行，不报错而是由调用方 `<close>` 幂等归还。
---@param _context base.CommandContext?
---@param ticket_id string
---@return boolean
function LlmLimiter:cancel(_context, ticket_id)
    if type(ticket_id) ~= "string" or ticket_id == "" then
        return false
    end
    local entry = self.waiting_by_ticket[ticket_id]
    if not entry then
        return false
    end
    self.waiting_by_ticket[ticket_id] = nil
    entry.cancelled = true
    local target_queue = entry.priority == "normal" and self.normal_queue or self.high_queue
    remove_from_queue(target_queue, entry)
    skynet.wakeup(entry.co)
    return true
end

---仅管理员保存模型配置成功后调用，在线热更新并发上限并在调大时立即放行排队请求。
---@param _context base.CommandContext?
---@param new_limit integer
---@return boolean
function LlmLimiter:set_limit(_context, new_limit)
    local parsed = assert(validate_limit(new_limit), "并发上限必须为 1–100 的整数")
    local previous = self.limit
    self.limit = parsed
    log.info("llm_limiter", "set_limit", "previous=%d limit=%d active=%d high_waiting=%d normal_waiting=%d",
        previous, self.limit, self.active_count, #self.high_queue, #self.normal_queue)
    self:_dispatch_next()
    return true
end

---服务开始关闭前立即唤醒全部排队中的 acquire 协程，避免阻塞 base.Service 的在途命令排空。
function LlmLimiter:begin_close()
    self.closing = true
    local to_wake = {}
    for _, queue in ipairs({ self.high_queue, self.normal_queue }) do
        for index = 1, #queue do
            local entry = queue[index]
            entry.closed = true
            self.waiting_by_ticket[entry.ticket_id] = nil
            to_wake[#to_wake + 1] = entry.co
        end
        for index = #queue, 1, -1 do
            queue[index] = nil
        end
    end
    for _, co in ipairs(to_wake) do
        skynet.wakeup(co)
    end
end

---@return { limit: integer, active: integer, high_waiting: integer, normal_waiting: integer, closing: boolean }
function LlmLimiter:stats()
    return {
        limit = self.limit,
        active = self.active_count,
        high_waiting = #self.high_queue,
        normal_waiting = #self.normal_queue,
        closing = self.closing,
    }
end

---@param service_label string
---@return helper.MetricFamily[]
function LlmLimiter:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("agent_llm_limiter_limit", "gauge", "Configured global LLM concurrency limit")
    reg:define("agent_llm_limiter_active", "gauge", "Current in-flight LLM requests holding slots")
    reg:define("agent_llm_limiter_waiting", "gauge", "Current queued LLM requests waiting for slots")
    reg:set("agent_llm_limiter_limit", nil, self.limit)
    reg:set("agent_llm_limiter_active", nil, self.active_count)
    reg:set("agent_llm_limiter_waiting", { priority = "high" }, #self.high_queue)
    reg:set("agent_llm_limiter_waiting", { priority = "normal" }, #self.normal_queue)
    return reg:export()
end

return LlmLimiter
