local class = require("class")
local Run = require("agent.run")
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
---@field client agent.llm.openai.Client?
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
    self.purpose = purpose
    self.sequence = 0
end

---@param config llm.Config
function Base:set_config(config)
    assert(type(config) == "table", "LLM 配置必须是 table")
    self.config = table.deep_copy(config)
    self.client = nil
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

---@param value any
---@return any, string?
local function api_detail(value)
    if type(value) ~= "table" then return value, nil end
    local code = Run.provider_code(value.code)
    if code and type(value.message) == "string" then
        return code .. ": " .. value.message, code
    end
    return value.message or value.code, code
end

---@param status integer|string|nil
---@param body any
---@return agent.Error
local function http_error(status, body)
    local detail, provider_code
    if type(body) == "table" then
        local api_error = body.error
        if type(api_error) == "table" then
            detail, provider_code = api_detail(api_error)
        elseif type(api_error) == "string" then
            detail = api_error
        else
            detail = body.message
        end
    end
    if not detail and body ~= nil then
        detail = tostring(body)
    end
    local code = type(status) == "number" and ("llm_http_" .. tostring(status)) or "llm_http_error"
    return Run.error(code, string.format("LLM HTTP %s: %s", tostring(status), detail or "未知错误"), provider_code)
end

---@param event agent.llm.openai.sse.Event
---@return agent.Error
local function terminal_error(event)
    local response = event.response or {}
    if event.type == "response.incomplete" then
        local details = response.incomplete_details or {}
        local reason = details.reason or response.status
        return Run.error("llm_response_incomplete",
            "LLM 响应未完成: " .. tostring(reason or "未知原因"), reason)
    end
    if event.type == "response.failed" then
        local api_error = response.error
        local detail, provider_code = api_error, nil
        if type(api_error) == "table" then
            detail, provider_code = api_detail(api_error)
        end
        return Run.error("llm_response_failed",
            "LLM 响应失败: " .. tostring(detail or response.status or "未知错误"), provider_code)
    end

    local detail, provider_code = event.message, nil
    if not detail and type(event.error) == "table" then
        detail, provider_code = api_detail(event.error)
    elseif not detail then
        detail = event.error
    end
    return Run.error("llm_error_event", "LLM 返回错误事件: " .. tostring(detail or "未知错误"), provider_code)
end

local IMAGE_INCLUDED = "这张工具截图的原图已附在本次请求中。回答图中细节时请直接读图；历史回复描述的是当时模型的视图。"
local IMAGE_OMITTED = "这张工具截图保存在会话中。本次请求使用纯文本视图，可继续引用历史文字；支持图片输入的模型会收到原图。"

---@param output any
---@param allow_image_input boolean
---@return any
local function model_tool_output(output, allow_image_input)
    if type(output) ~= "table" or #output == 0 then return output end
    local items = {}
    for _, part in ipairs(output) do
        if type(part) == "table" and part.type == "input_image" then
            items[#items + 1] = { type = "input_text", text = allow_image_input and IMAGE_INCLUDED or IMAGE_OMITTED }
            if allow_image_input then items[#items + 1] = part end
        else
            items[#items + 1] = part
        end
    end
    return items
end

---当模型不支持图片输入或显式禁用图片（如压缩摘要）时，将用户多模态消息中的图片降级为纯文本占位。
---@param content any
---@param allow_image_input boolean
---@return any
local function model_user_content(content, allow_image_input)
    if allow_image_input or type(content) ~= "table" or #content == 0 then return content end
    local items = {}
    for _, part in ipairs(content) do
        if type(part) == "table" and part.type == "input_image" then
            items[#items + 1] = { type = "input_text", text = "[已省略图片]" }
        else
            items[#items + 1] = part
        end
    end
    return items
end

---@param client agent.llm.openai.Client
---@param input llm.Message[]
---@param on_text_delta llm.OnTextDelta
---@param request llm.Request
---@param options table?
---@param on_reasoning llm.OnReasoningDelta?
---@param allow_image_input boolean?
---@return string|nil
---@return agent.Error|string|nil
---@return llm.Response|nil
local function stream_responses(client, input, on_text_delta, request, options, on_reasoning, allow_image_input)
    assert(type(client) == "table", "LLM 响应客户端必须是 table")
    assert(type(input) == "table", "LLM 输入必须是消息数组")
    assert(type(on_text_delta) == "function", "LLM 文本回调必须是函数")
    if request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end

    local text_parts, text_order = {}, {}
    local completed_response
    local output_items = {}
    local request_terminal_error
    local reasoning, finished = {}, {}
    local function emit_text(delta, key)
        if not text_parts[key] then text_order[#text_order + 1] = key end
        text_parts[key] = (text_parts[key] or "") .. delta
        on_text_delta(delta, key)
    end
    local function complete_text(text, index, part)
        local key = index .. ":" .. part .. ":text"
        if type(text) ~= "string" or text == "" or finished[key] then return end
        local previous = text_parts[key] or ""
        if text:sub(1, #previous) ~= previous then return end
        local delta = text:sub(#previous + 1)
        if delta ~= "" then emit_text(delta, key) end
        finished[key] = true
    end
    local function reasoning_text(text, key, complete)
        if not on_reasoning or finished[key] or type(text) ~= "string" or text == "" then return end
        local previous = reasoning[key] or ""
        local delta = text
        if complete then
            if text:sub(1, #previous) ~= previous then return end
            delta = text:sub(#previous + 1)
        end
        reasoning[key] = previous .. delta
        if complete then finished[key] = true end
        if delta ~= "" or complete then on_reasoning(delta, key, complete) end
    end

    ---@param event agent.llm.openai.sse.Event
    local function on_event(event)
        if event.type == "response.reasoning_text.delta" or event.type == "response.reasoning_summary_text.delta"
            or event.type == "response.reasoning_text.done" or event.type == "response.reasoning_summary_text.done" then
            local kind = event.type:find("summary", 1, true) and "summary" or "text"
            local key = (event.output_index or 0) .. ":" .. (event.content_index or event.summary_index or 0) .. kind
            reasoning_text(event.delta or event.text, key, event.type:sub(-5) == ".done")
        elseif event.type == "response.output_text.delta" then
            local delta = event.delta
            local key = (event.output_index or 0) .. ":" .. (event.content_index or 0) .. ":text"
            if type(delta) == "string" and delta ~= "" and not finished[key] then emit_text(delta, key) end
        elseif event.type == "response.output_text.done" then
            complete_text(event.text, event.output_index or 0, event.content_index or 0)
        elseif event.type == "response.output_item.done" then
            for n, part in ipairs(event.item and event.item.content or {}) do
                if part.type == "output_text" then complete_text(part.text, event.output_index or 0, n - 1) end
            end
            output_items[(event.output_index or #output_items) + 1] = event.item
        elseif event.type == "response.completed" then
            completed_response = event.response
        elseif event.type == "response.incomplete"
            or event.type == "response.failed"
            or event.type == "error" then
            request_terminal_error = terminal_error(event)
        end
    end

    client.current_request = request
    local request_options = table.copy(options or {})
    local omit_images = request_options.omit_images == true
    request_options.omit_images = nil
    request_options.stream = true
    local effective_image_input = allow_image_input == true and not omit_images
    local messages = {}
    for index, item in ipairs(input) do
        local message = table.copy(item)
        for key in pairs(message) do
            if type(key) == "string" and key:sub(1, 1) == "_" then
                message[key] = nil
            end
        end
        message.source = nil
        message.attachments = nil
        message.keep_images = nil
        message.images_compacted = nil
        if message.type == "function_call_output" then
            message.output = model_tool_output(message.output, effective_image_input)
        elseif message.role == "user" then
            message.content = model_user_content(message.content, effective_image_input)
        end
        messages[index] = message
    end
    local ok, status, body = pcall(client.create_response, client, messages, request_options, on_event, request)
    client.current_request = nil
    if request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    if not ok then
        if Run.is_error(status) then return nil, status end
        return nil, Run.error("llm_request_failed", "LLM 请求失败: " .. tostring(status))
    end
    if status == nil then
        if Run.is_error(body) then return nil, body end
        return nil, Run.error("llm_request_failed", "LLM 请求失败: " .. tostring(body))
    end
    if status ~= 200 then
        return nil, http_error(status, body)
    end
    if request_terminal_error then
        return nil, request_terminal_error
    end
    if type(completed_response) ~= "table" then
        return nil, Run.error("llm_stream_truncated", "SSE 流在 response.completed 前结束")
    end

    local output = completed_response.output or {}
    if #output == 0 then output = output_items end
    local calls, has_message = {}, false
    for index, item in ipairs(output) do
        if item.role == "assistant" then has_message = true end
        if item.type == "reasoning" then
            for part_index, part in ipairs(item.content or {}) do
                reasoning_text(part.text, (index - 1) .. ":" .. (part_index - 1) .. "text", true)
            end
            for part_index, part in ipairs(item.summary or {}) do
                reasoning_text(part.text, (index - 1) .. ":" .. (part_index - 1) .. "summary", true)
            end
        end
        if type(item.content) == "table" then
            for part_index, part in ipairs(item.content) do
                if part.type == "output_text" then complete_text(part.text, index - 1, part_index - 1) end
            end
        end
        if item.type == "function_call" then
            if type(item.call_id) ~= "string" or item.call_id == "" or type(item.name) ~= "string"
                or #item.call_id > 128 or item.name == "" or #item.name > 64
                or type(item.arguments) ~= "string" or (item.status and item.status ~= "completed") then
                return nil, Run.error("llm_invalid_tool_call", "模型工具调用不完整")
            end
            if #item.arguments > 262144 then
                return nil, Run.error("llm_tool_arguments_too_long", "模型工具参数过长")
            end
            -- 无必填参数工具（如 find_files）在部分供应商上可能返回空串而非 "{}"，
            -- 在响应已正常完成的前提下归一化为空 JSON 对象；半截 JSON 仍由下方校验拒绝。
            if item.arguments:match("^%s*$") then
                item.arguments = "{}"
            end
            if not item.arguments:match("^%s*{") or not pcall(require("cjson").decode, item.arguments) then
                return nil, Run.error("llm_invalid_tool_arguments", "模型工具参数不完整")
            end
            calls[#calls + 1] = item
        end
    end
    local parts = {}
    for _, key in ipairs(text_order) do parts[#parts + 1] = text_parts[key] end
    local assistant_text = table.concat(parts)
    if assistant_text == "" and #calls == 0 then
        return nil, Run.error("llm_empty_response", "流式响应中没有文本内容")
    end
    if assistant_text ~= "" and not has_message then
        output[#output + 1] = { role = "assistant", content = assistant_text }
    end
    return assistant_text, nil, {
        output = output,
        calls = calls,
        usage = completed_response.usage,
        model = completed_response.model,
    }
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
    local client = self.client
    if not client then
        local Client = require("agent.llm.openai.client")
        local ok, value = pcall(Client.new, Client, config)
        if not ok or type(value) ~= "table" then
            return nil, Run.error("llm_invalid_config", "创建 LLM 客户端失败: " .. tostring(value))
        end
        client, self.client = value, value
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

    local ok, text, err, response = pcall(stream_responses, client, input, text_cb, request, options,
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
