local class = require("class")

---@class agent.Error
---@field code string 可公开的结构化错误码
---@field message string 内部诊断说明（不直接写入外发日志）
---@field provider_code string? 经白名单校验的供应商错误码

---@class agent.Run
---@field new fun(self: agent.Run): agent.Run
---@field cancelled boolean
---@field llm_request llm.Request?
---@field permission_request llm.Request?
---@field executions table<string, agent.ToolRuntime> 按运行或进程 ID 取消调用
---@field id string?
---@field session_id string?
---@field owner agent.session.AgentSession?
---@field message_id string?
---@field assistant agent.session.Message
---@field close_error string?
---@field stage string 当前执行阶段，只用于服务端诊断
---@field message_position integer
---@field context_count integer?
local Run = class()

---结构化错误元表，保持模块级稳定引用以兼容热更新。
Run.Error = {
    __tostring = function(self)
        return self.message or self.code
    end,
}

local provider_codes = {
    invalid_api_key = true,
    authentication_error = true,
    insufficient_quota = true,
    insufficient_balance = true,
    invalid_request_error = true,
    invalid_request = true,
    model_not_found = true,
    context_length_exceeded = true,
    rate_limit_exceeded = true,
    server_error = true,
    internal_error = true,
    server_overloaded = true,
    max_output_tokens = true,
    content_filter = true,
}

---供应商可自由填写错误码，未知值和自由文本一样可能含有敏感内容。
---@param value any
---@return string?
function Run.provider_code(value)
    return provider_codes[value] and value or nil
end

---@param code string
---@param message string?
---@param provider_code any
---@return agent.Error
function Run.error(code, message, provider_code)
    assert(type(code) == "string" and code:match("^[a-z0-9_]+$"), "结构化错误码无效")
    local current = require("agent.run")
    return setmetatable({
        code = code,
        message = message or code,
        provider_code = current.provider_code(provider_code),
    }, current.Error)
end

---@param value any
---@return boolean
function Run.is_error(value)
    return type(value) == "table" and getmetatable(value) == require("agent.run").Error
end

---@param err any
---@return string
function Run.reason(err)
    if err == nil then return "missing_error" end
    if Run.is_error(err) then
        if err.provider_code and Run.provider_code(err.provider_code) then
            return err.code .. " " .. err.provider_code
        end
        return err.code
    end
    if type(err) == "string" then
        local line = err:match("^[^\r\n]*") or ""
        -- 未分类异常仅保留当前 VM 已加载的 Agent 模块源码位置，不暴露原始正文或路径。
        local module, number = line:match("src/service/agent/([%w_/]+)%.lua:(%d+):")
        if module and #number <= 6 and package.loaded["agent." .. module:gsub("/", ".")] then
            return "internal_error " .. module .. ".lua:" .. number
        end
        return "unclassified_error"
    end
    return "unclassified_error"
end

function Run:ctor()
    self.stage = "start"
    self.cancelled, self.executions = false, {}
    self.llm_request = nil
    self.permission_request = nil
    self.close_error = nil
    self.id = nil
    self.session_id = nil
    self.message_id = nil
    self.assistant = { reasoning = {}, tool_calls = {}, replies = {}, compactions = {} }
    self.owner = nil
    self.message_position = 0
    self.context_count = nil
end

---@param stage string
---@param err any
function Run:log_failure(stage, err)
    require("log").info("agent.session", "run", "session=%s run=%s stage=%s reason=%s",
        self.session_id, self.id, stage, Run.reason(err))
end

function Run:next_position()
    self.message_position = self.message_position + 1
    return self.message_position
end

function Run:cancel()
    self.cancelled = true
    local main, permission = self.llm_request, self.permission_request
    local ok = not main or main:cancel()
    if permission and not permission:cancel() then ok = false end
    for id, runtime in pairs(self.executions) do runtime:terminate(id) end
    self.close_error = main and main.close_error or permission and permission.close_error
    return ok
end

return Run
