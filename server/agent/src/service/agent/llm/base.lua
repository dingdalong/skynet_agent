local class = require("class")
local Run = require("agent.run")
local Registry = require("agent.llm.registry")
local log = require("log")

---@alias llm.OnTextDelta fun(delta: string, key: string?)
---@alias llm.OnReasoningDelta fun(delta: string, key: string, complete: boolean)

---@class llm.StreamCallbacks
---@field on_text llm.OnTextDelta?
---@field on_reasoning llm.OnReasoningDelta?

---@class llm.Message
---@field role string?
---@field content string|table?
---@field type string?
---@field call_id string?
---@field name string?
---@field arguments string?
---@field output string|table?
---@field source 'app'|'environment'|'project'|'user'|'model'|'tool'|'compaction'|nil 内部宿主来源，不发送给供应商

---@class llm.Response
---@field output llm.Message[]
---@field calls llm.Message[]
---@field usage table?
---@field model string?

---@class llm.Config
---@field api_mode string?
---@field api_key string
---@field base_url string
---@field model string
---@field image_input boolean?
---@field context_window integer?
---@field reasoning_effort string?
---@field request_timeout_ticks integer?
---@field id string?

---@class llm.ReasoningBlock
---@field id string
---@field run_id string
---@field model_id string
---@field text string
---@field status string
---@field position integer

---@class llm.Base
---@field new fun(self: llm.Base, config: llm.Config, purpose: string): llm.Base
---@field config llm.Config
---@field client table?
---@field adapter table?
---@field Request llm.Request
---@field purpose string
---@field sequence integer
local Base = class()

---@param config llm.Config
---@param purpose string
function Base:ctor(config, purpose)
    assert(type(config) == "table", "LLM 配置必须是 table")
    self.config = table.deep_copy(config)
    self.client = nil
    self.adapter = nil
    self.purpose = purpose
    self.sequence = 0
end

---@param config llm.Config
function Base:set_config(config)
    assert(type(config) == "table", "LLM 配置必须是 table")
    self.config = table.deep_copy(config)
    self.client = nil
    self.adapter = nil
end

---@class llm.Request
---@field new fun(self: llm.Request): llm.Request
---@field cancelled boolean
---@field stream agent.llm.openai.ResponseStream?
---@field close_error string?
Base.Request = class()

function Base.Request:ctor()
    self.cancelled = false
    self.stream = nil
    self.close_error = nil
end

---@return boolean
function Base.Request:cancel()
    self.cancelled = true
    if self.stream then
        local ok, err = pcall(self.stream.close, self.stream)
        if not ok then
            self.close_error = tostring(err)
            log.failure("llm", "cancel", err)
            return false
        end
    end
    return self.close_error == nil
end

---@param input llm.Message[]
---@param callbacks llm.OnTextDelta|llm.StreamCallbacks
---@param run agent.Run
---@param options table?
---@return string|nil, agent.Error|string|nil, llm.Response|nil
function Base:stream(input, callbacks, run, options)
    if run.cancelled then return nil, Run.error("llm_cancelled", "用户已取消生成") end
    local on_text, on_reasoning
    if type(callbacks) == "function" then
        on_text = callbacks
    elseif type(callbacks) == "table" then
        on_text = callbacks.on_text or function() end
        on_reasoning = callbacks.on_reasoning
    else
        error("LLM 回调必须是函数或回调表", 0)
    end

    local config = self.config
    local api_mode = (type(config.api_mode) == "string" and config.api_mode ~= "")
        and config.api_mode or Registry.DEFAULT_API_MODE
    local adapter, adapter_err = Registry.get_adapter(api_mode)
    if not adapter then
        return nil, Run.error("llm_unsupported_api_mode", adapter_err or "暂不支持该 API 模式")
    end

    local client = self.client
    if not client or self.adapter ~= adapter then
        local ok, value = pcall(adapter.new_client, config)
        if not ok or type(value) ~= "table" then
            return nil, Run.error("llm_invalid_config", "创建 LLM 客户端失败: " .. tostring(value))
        end
        client, self.client, self.adapter = value, value, adapter
    end
    if client.current_request then
        return nil, Run.error("llm_client_busy", "LLM 客户端已有请求正在执行")
    end

    self.sequence = self.sequence + 1
    local prefix = (run.id or "standalone") .. ":" .. self.purpose .. ":" .. self.sequence .. ":"
    local request = self.Request:new()
    local permission = self.purpose == "permission"
    local field = permission and "permission_request" or "llm_request"
    run[field] = request

    local text_cb = function(delta, key)
        if run.cancelled then return end
        on_text(delta, key and (prefix .. key) or nil)
    end
    local reasoning_cb
    if not permission and on_reasoning then
        reasoning_cb = function(delta, key, complete)
            if run.cancelled then return end
            on_reasoning(delta, prefix .. key, complete)
        end
    end

    local ok, text, err, response = pcall(adapter.stream, client, input, text_cb, request, options,
        reasoning_cb, config.image_input == true)
    if run[field] == request then run[field] = nil end
    if response and response.usage then
        local usage = response.usage
        local cached = usage.input_tokens_details and usage.input_tokens_details.cached_tokens
        log.info("agent.llm", "usage",
            "purpose=%s run=%s model=%s input_tokens=%s cached_tokens=%s output_tokens=%s",
            self.purpose, run.id or "", response.model or config.model,
            tostring(usage.input_tokens), tostring(cached), tostring(usage.output_tokens))
    end
    if run.cancelled or request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    if not ok then
        if Run.is_error(text) then return nil, text end
        return nil, Run.error("llm_call_failed", "调用 LLM 失败: " .. tostring(text))
    end
    return text, err, response
end

return Base
