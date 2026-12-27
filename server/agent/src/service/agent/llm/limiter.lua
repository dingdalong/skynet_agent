local skynet = require("skynet")
local rpc = require("rpc")
local error_code = require("error_code")
local Run = require("agent.run")
local log = require("log")

local SERVICE_ADDRESS = ".llm_limiter"

local Limiter = {
    SERVICE_ADDRESS = SERVICE_ADDRESS,
}

local fallback_seq = 0

---@return string
local function next_ticket_id()
    local owner = type(skynet.self) == "function" and skynet.self() or 0
    if type(skynet.genid) == "function" then
        return string.format("%x:%d", owner, skynet.genid())
    end
    fallback_seq = fallback_seq + 1
    return string.format("%x:%d", owner, fallback_seq)
end

---@param purpose string?
---@return "high"|"normal"
function Limiter.priority_for_purpose(purpose)
    if purpose == "subagent" or purpose == "monitor" or purpose == "workflow" then
        return "normal"
    end
    return "high"
end

---@param ticket_id string
function Limiter.release(ticket_id)
    if type(ticket_id) ~= "string" or ticket_id == "" then
        return
    end
    local code = rpc.send(SERVICE_ADDRESS, "release", ticket_id)
    if code ~= error_code.succ then
        log.failure("agent.llm.limiter", "release send failed ticket=" .. ticket_id, tostring(code))
        local call_code = rpc.call(SERVICE_ADDRESS, "release", ticket_id)
        if call_code ~= error_code.succ then
            log.failure("agent.llm.limiter", "release call failed ticket=" .. ticket_id, tostring(call_code))
        end
    end
end

---@param ticket_id string
function Limiter.cancel(ticket_id)
    if type(ticket_id) ~= "string" or ticket_id == "" then
        return
    end
    local code = rpc.send(SERVICE_ADDRESS, "cancel", ticket_id)
    if code ~= error_code.succ then
        log.failure("agent.llm.limiter", "cancel send failed ticket=" .. ticket_id, tostring(code))
    end
end

---@param new_limit integer
---@return boolean
function Limiter.set_limit(new_limit)
    local code = rpc.call(SERVICE_ADDRESS, "set_limit", new_limit)
    if code ~= error_code.succ then
        log.failure("agent.llm.limiter", "set_limit limit=" .. tostring(new_limit), tostring(code))
        return false
    end
    return true
end

local LEASE_MT = {
    __index = {
        release = function(self)
            if self.released then return end
            self.released = true
            require("agent.llm.limiter").release(self.ticket_id)
        end,
    },
    __close = function(self)
        self:release()
    end,
}

Limiter.Lease = LEASE_MT

---向节点单例 `.llm_limiter` 申请全局 LLM 并发槽位（使用不限时调用，不传并发上限）。
---获号后返回带 `<close>` 语义的租约，并在返回前再次核查取消状态闭环“刚发号即取消”竞态。
---@param purpose string?
---@param request llm.Request?
---@param run agent.Run?
---@return table? lease
---@return agent.Error? err
function Limiter.acquire(purpose, request, run)
    if (run and run.cancelled) or (request and request.cancelled) then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    local ticket_id = next_ticket_id()
    local priority = Limiter.priority_for_purpose(purpose)
    if request then
        request.limiter_cancel = function()
            require("agent.llm.limiter").cancel(ticket_id)
        end
    end
    local code, result = rpc.call_no_timeout(SERVICE_ADDRESS, "acquire", priority, ticket_id)
    if request then
        request.limiter_cancel = nil
    end
    if code ~= error_code.succ or type(result) ~= "table" then
        log.failure("agent.llm.limiter", "acquire purpose=" .. tostring(purpose), tostring(code))
        return nil, Run.error("llm_limiter_unavailable", "全局并发调度服务不可用")
    end
    if result.granted ~= true then
        local reason = result.reason == "closed" and "应用服务已下线" or "用户已取消生成"
        return nil, Run.error("llm_cancelled", reason)
    end
    local lease = setmetatable({
        ticket_id = ticket_id,
        released = false,
    }, require("agent.llm.limiter").Lease)
    -- 闭环“刚发号瞬间取消”竞态：即便调用方在醒来前被取消，仍须通过幂等 release 立即归还已获槽位。
    if (run and run.cancelled) or (request and request.cancelled) then
        lease:release()
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    return lease, nil
end

return Limiter
