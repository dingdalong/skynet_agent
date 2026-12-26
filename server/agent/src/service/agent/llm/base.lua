local class = require("class")
local Retry = require("agent.llm.retry")
local Run = require("agent.run")
local Registry = require("agent.llm.registry")
local log = require("log")

---@alias llm.OnTextDelta fun(delta: string, key: string?)
---@alias llm.OnReasoningDelta fun(delta: string, key: string, complete: boolean)

---@class llm.StreamCallbacks
---@field on_text llm.OnTextDelta?
---@field on_reasoning llm.OnReasoningDelta?
---@field purpose string? 可选覆盖本次调用的统计/日志用途（如复用主客户端执行 compaction）
---@field no_retry boolean? 显式禁用退避重试（如无取消入口的后台静默请求）
---@field refresh_attempt (fun(): llm.Config?, table?, agent.Error?)? 每次重试前刷新最新模型配置与请求选项
---@field on_rollback_partial (fun())? 第 2 类已吐字断线重试前撤回本步未落库半截输出
---@field on_retry_notice (fun(notice: string))? 更新/清除前端瞬态重试状态提示
---@field on_status (fun(notice: string))? 更新/清除瞬态执行状态提示（如官方联网搜索）
---@field rand_fn (fun(): number)? 测试可注入的确定性随机数函数

---@class llm.Message
---@field role string?
---@field content string|table?
---@field type string?
---@field call_id string?
---@field name string?
---@field arguments string?
---@field output string|table?
---@field source 'app'|'environment'|'project'|'user'|'model'|'tool'|'compaction'|'task_event'|nil 内部宿主来源，不发送给供应商

---@class llm.Response
---@field output llm.Message[]
---@field calls llm.Message[]
---@field citations { url: string, title: string }[]?
---@field usage table?
---@field model string?

---@class llm.Config
---@field api_mode string?
---@field api_key string
---@field base_url string
---@field model string
---@field image_input boolean?
---@field web_search boolean?
---@field context_window integer?
---@field reasoning_effort string?
---@field request_timeout_ticks integer?
---@field stream_idle_timeout_ms integer?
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
---@field limiter_cancel (fun())?
---@field close_error string?
Base.Request = class()

function Base.Request:ctor()
    self.cancelled = false
    self.stream = nil
    self.limiter_cancel = nil
    self.close_error = nil
end

---@return boolean
function Base.Request:cancel()
    self.cancelled = true
    local cancel_limiter = self.limiter_cancel
    self.limiter_cancel = nil
    if cancel_limiter then
        pcall(cancel_limiter)
    end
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
    local call_purpose = self.purpose
    local no_retry, refresh_attempt, on_rollback_partial, on_retry_notice, on_status, rand_fn
    local has_external_stream_output = false
    if type(callbacks) == "function" then
        on_text = callbacks
        has_external_stream_output = true
    elseif type(callbacks) == "table" then
        on_text = callbacks.on_text or function() end
        on_reasoning = callbacks.on_reasoning
        if type(callbacks.purpose) == "string" and callbacks.purpose ~= "" then
            call_purpose = callbacks.purpose
        end
        no_retry = callbacks.no_retry == true
        refresh_attempt = callbacks.refresh_attempt
        on_rollback_partial = callbacks.on_rollback_partial
        on_retry_notice = callbacks.on_retry_notice
        on_status = callbacks.on_status
        rand_fn = callbacks.rand_fn
        has_external_stream_output = callbacks.on_text ~= nil or callbacks.on_reasoning ~= nil
    else
        error("LLM 回调必须是函数或回调表", 0)
    end

    local current_options = options
    local retry_attempt = 0
    local paid_retries_used = 0
    local retry_started_at = nil
    local active_notice = false
    local function set_notice(text)
        if not on_retry_notice then return end
        local next_active = type(text) == "string" and text ~= ""
        if not next_active and not active_notice then return end
        active_notice = next_active
        on_retry_notice(next_active and text or "")
    end

    local permission = self.purpose == "permission"
    local field = permission and "permission_request" or "llm_request"

    while true do
        if run.cancelled then
            set_notice("")
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end

        if retry_attempt > 0 and type(refresh_attempt) == "function" then
            local next_cfg, next_opts, fatal_err = refresh_attempt()
            if run.cancelled then
                set_notice("")
                return nil, Run.error("llm_cancelled", "用户已取消生成")
            end
            if fatal_err then
                set_notice("")
                return nil, fatal_err
            end
            if type(next_cfg) == "table" then
                self:set_config(next_cfg)
            end
            current_options = next_opts
        end

        local config = self.config
        local api_mode = (type(config.api_mode) == "string" and config.api_mode ~= "")
            and config.api_mode or Registry.DEFAULT_API_MODE
        local adapter, adapter_err = Registry.get_adapter(api_mode)
        if not adapter then
            set_notice("")
            return nil, Run.error("llm_unsupported_api_mode", adapter_err or "暂不支持该 API 模式")
        end

        local client = self.client
        if not client or self.adapter ~= adapter then
            local ok, value = pcall(adapter.new_client, config)
            if not ok or type(value) ~= "table" then
                set_notice("")
                return nil, Run.error("llm_invalid_config", "创建 LLM 客户端失败: " .. tostring(value))
            end
            client, self.client, self.adapter = value, value, adapter
        end
        if client.current_request then
            set_notice("")
            return nil, Run.error("llm_client_busy", "LLM 客户端已有请求正在执行")
        end

        self.sequence = self.sequence + 1
        local prefix = (run.id or "standalone") .. ":" .. self.purpose .. ":" .. self.sequence .. ":"
        local request = self.Request:new()
        run[field] = request

        local text_cb = function(delta, key)
            if run.cancelled then return end
            if active_notice and type(delta) == "string" and delta ~= "" then
                set_notice("")
            end
            on_text(delta, key and (prefix .. key) or nil)
        end
        local reasoning_cb
        if not permission and on_reasoning then
            reasoning_cb = function(delta, key, complete)
                if run.cancelled then return end
                if active_notice and type(delta) == "string" and delta ~= "" then
                    set_notice("")
                end
                on_reasoning(delta, prefix .. key, complete)
            end
        end

        local status_cb = (not permission and type(on_status) == "function") and function(notice)
            if run.cancelled then return end
            on_status(type(notice) == "string" and notice or "")
        end or nil

        local lease, limit_err = require("agent.llm.limiter").acquire(call_purpose, request, run)
        if not lease then
            if run[field] == request then run[field] = nil end
            set_notice("")
            return nil, limit_err
        end

        local ok, text, err, response
        do
            local _slot <close> = lease
            local _ = _slot
            ok, text, err, response = pcall(adapter.stream, client, input, text_cb, request, current_options,
                reasoning_cb, config.image_input == true, status_cb)
        end
        if status_cb then status_cb("") end
        if run[field] == request then run[field] = nil end
        if response and response.usage then
            local usage = response.usage
            local cached = usage.input_tokens_details and usage.input_tokens_details.cached_tokens
            log.info("agent.llm", "usage",
                "purpose=%s run=%s model=%s input_tokens=%s cached_tokens=%s output_tokens=%s",
                call_purpose, run.id or "", response.model or config.model,
                tostring(usage.input_tokens), tostring(cached), tostring(usage.output_tokens))
            local Usage = require("agent.usage")
            local extracted = Usage.extract(usage)
            if extracted then
                if call_purpose ~= "title" and type(run) == "table" then
                    run.usage = Usage.add(run.usage, extracted)
                end
                local identity = type(run) == "table" and (run.identity
                    or (run.owner and run.owner.owner and run.owner.owner.identity)) or nil
                local model_label = (type(config.id) == "string" and config.id ~= "")
                    and config.id or (response.model or config.model)
                Usage.record(identity, call_purpose, model_label, extracted)
            end
        end
        if run.cancelled or request.cancelled then
            set_notice("")
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end
        if ok and text ~= nil then
            set_notice("")
            return text, err, response
        end

        local call_err
        if not ok then
            call_err = Run.is_error(text) and text or Run.error("llm_call_failed", "调用 LLM 失败: " .. tostring(text))
        else
            call_err = err or Run.error("llm_request_failed", "LLM 请求失败")
        end

        if no_retry then
            set_notice("")
            return nil, call_err
        end

        local retry_cfg = Retry.resolve_config(config)
        local tier, reason_label = Retry.classify(call_err, retry_cfg)
        if tier == "none" then
            set_notice("")
            return nil, call_err
        end

        local err_meta = Run.is_error(call_err) and type(call_err._retry_meta) == "table" and call_err._retry_meta or nil
        local emitted_any = err_meta and err_meta.emitted_any == true or false

        if tier == "paid" then
            if paid_retries_used >= (retry_cfg.paid_max_retries or 1) then
                set_notice("")
                return nil, call_err
            end
            -- 已向调用方吐出流式增量但调用方未提供半截撤回能力时，绝不重发避免重复拼接。
            if emitted_any and has_external_stream_output and type(on_rollback_partial) ~= "function" then
                set_notice("")
                return nil, call_err
            end
            paid_retries_used = paid_retries_used + 1
            if emitted_any and type(on_rollback_partial) == "function" then
                on_rollback_partial()
            end
        else
            local max_elapsed = retry_cfg.retry_max_elapsed_ms or 0
            if max_elapsed > 0 then
                local now_ticks = require("skynet").now()
                retry_started_at = retry_started_at or now_ticks
                if (now_ticks - retry_started_at) * 10 >= max_elapsed then
                    set_notice("")
                    return nil, call_err
                end
            end
        end

        retry_attempt = retry_attempt + 1
        local delay_ms = Retry.compute_delay_ms(retry_attempt, call_err, retry_cfg, rand_fn)
        if Retry.should_log(retry_attempt) then
            log.info("agent.llm", "retry",
                "purpose=%s run=%s model=%s tier=%s attempt=%d delay_ms=%d reason=%s",
                call_purpose, run.id or "", config.model or "", tier, retry_attempt, delay_ms, Run.reason(call_err))
        end
        set_notice(Retry.format_notice(retry_attempt, delay_ms, reason_label))

        local waited = type(run.wait_retry) == "function" and run:wait_retry(delay_ms) or true
        if not waited or run.cancelled then
            set_notice("")
            return nil, Run.error("llm_cancelled", "用户已取消生成")
        end
    end
end

return Base
