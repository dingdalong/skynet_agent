local cjson = require("cjson")
local Client = require("agent.llm.openai.client")
local Retry = require("agent.llm.retry")
local Run = require("agent.run")

local MAX_CONTEXT_WINDOW = 4000000
local MAX_REMOTE_MODELS = 500
local MAX_CITATIONS = 32
local IMAGE_INCLUDED = "这张工具截图的原图已附在本次请求中。回答图中细节时请直接读图；历史回复描述的是当时模型的视图。"
local IMAGE_OMITTED = "这张工具截图保存在会话中。本次请求使用纯文本视图，可继续引用历史文字；支持图片输入的模型会收到原图。"

local Adapter = {}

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
---@param meta table?
---@return agent.Error
local function http_error(status, body, meta)
    local detail, provider_code, retry_kind
    if type(body) == "table" then
        local api_error = body.error
        if type(api_error) == "table" then
            -- 在 Run.provider_code 脱敏之前完成欠费与滚动限额判别，避免未入白名单的欠费错误码被误当限流。
            retry_kind = Retry.classify_provider_error(api_error.code, api_error.type, api_error.message)
            detail, provider_code = api_detail(api_error)
        elseif type(api_error) == "string" then
            retry_kind = Retry.classify_provider_error(nil, nil, api_error)
            detail = api_error
        else
            retry_kind = Retry.classify_provider_error(body.code, body.type, body.message)
            detail = body.message
        end
    elseif type(body) == "string" then
        retry_kind = Retry.classify_provider_error(nil, nil, body)
    end
    if not detail and body ~= nil then
        detail = tostring(body)
    end
    local code = type(status) == "number" and ("llm_http_" .. tostring(status)) or "llm_http_error"
    local err = Run.error(code, string.format("LLM HTTP %s: %s", tostring(status), detail or "未知错误"), provider_code)
    err._retry_meta = {
        http_status = type(status) == "number" and status or nil,
        kind = retry_kind,
        retry_after_ms = type(meta) == "table" and meta.retry_after_ms or nil,
        request_sent = type(meta) ~= "table" or meta.request_sent ~= false,
        elapsed_after_send_ms = type(meta) == "table" and meta.elapsed_after_send_ms or 0,
    }
    return err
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
        local detail, provider_code, retry_kind = api_error, nil, nil
        if type(api_error) == "table" then
            retry_kind = Retry.classify_provider_error(api_error.code, api_error.type, api_error.message)
            detail, provider_code = api_detail(api_error)
        elseif type(api_error) == "string" then
            retry_kind = Retry.classify_provider_error(nil, nil, api_error)
        end
        local err = Run.error("llm_response_failed",
            "LLM 响应失败: " .. tostring(detail or response.status or "未知错误"), provider_code)
        if retry_kind then err._retry_meta = { kind = retry_kind } end
        return err
    end

    local detail, provider_code, retry_kind = event.message, nil, nil
    if not detail and type(event.error) == "table" then
        retry_kind = Retry.classify_provider_error(event.error.code, event.error.type, event.error.message)
        detail, provider_code = api_detail(event.error)
    elseif not detail then
        retry_kind = Retry.classify_provider_error(event.code, nil, event.error)
        detail = event.error
    else
        retry_kind = Retry.classify_provider_error(event.code, nil, detail)
    end
    local err = Run.error("llm_error_event", "LLM 返回错误事件: " .. tostring(detail or "未知错误"), provider_code)
    if retry_kind then err._retry_meta = { kind = retry_kind } end
    return err
end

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

local function valid_text(value, limit)
    return type(value) == "string" and #value <= limit and utf8.len(value) and value:find("%S")
        and not value:find("%c") and not value:match("^%s") and not value:match("%s$")
end

local function truncate_utf8(text, limit)
    if #text <= limit then return text end
    local cut = 0
    for pos in utf8.codes(text) do
        if pos - 1 > limit then break end
        cut = pos - 1
    end
    return cut > 0 and text:sub(1, cut) or text:sub(1, limit)
end

---@param raw_url any
---@param raw_title any
---@return { url: string, title: string }?
local function normalize_citation(raw_url, raw_title)
    if type(raw_url) ~= "string" then return nil end
    local trimmed = raw_url:match("^%s*(.-)%s*$")
    if trimmed == "" or #trimmed > 2048 or not utf8.len(trimmed) then return nil end
    local scheme = trimmed:match("^([%a][%w%+%-%.]*):")
    if not scheme then return nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil end
    local host = trimmed:match("^[%a][%w%+%-%.]*://([^/%?#]+)")
    if not host or host == "" then return nil end
    local title = ""
    if type(raw_title) == "string" then
        title = raw_title:gsub("[%c]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
        if title ~= "" and not utf8.len(title) then title = "" end
        if #title > 256 then title = truncate_utf8(title, 256) end
    end
    if title == "" then title = host end
    return { url = trimmed, title = title }
end

---@param output table[]
---@return { url: string, title: string }[]
local function extract_citations(output)
    local citations, seen = {}, {}
    local function push(raw_url, raw_title)
        if #citations >= MAX_CITATIONS then return end
        local entry = normalize_citation(raw_url, raw_title)
        if entry and not seen[entry.url] then
            seen[entry.url] = true
            citations[#citations + 1] = entry
        end
    end
    for _, item in ipairs(output or {}) do
        if type(item) == "table" and type(item.content) == "table" then
            for _, part in ipairs(item.content) do
                if type(part) == "table" and type(part.annotations) == "table" then
                    for _, ann in ipairs(part.annotations) do
                        if type(ann) == "table" and ann.type == "url_citation" then
                            push(ann.url, ann.title)
                        end
                    end
                end
            end
        end
    end
    if #citations == 0 then
        for _, item in ipairs(output or {}) do
            if type(item) == "table" and item.type == "web_search_call"
                and type(item.action) == "table" and type(item.action.sources) == "table" then
                for _, src in ipairs(item.action.sources) do
                    if type(src) == "table" then
                        push(src.url, src.title)
                    end
                end
            end
        end
    end
    return citations
end

local function list_contains_image(list)
    if type(list) ~= "table" then return false end
    for _, value in ipairs(list) do
        if type(value) == "string" and value:lower() == "image" then
            return true
        end
    end
    return false
end

local function detect_image_input(entry)
    if entry.image_input == true or entry.vision == true then return true end
    if type(entry.capabilities) == "table" and entry.capabilities.vision == true then return true end
    if list_contains_image(entry.input_modalities) or list_contains_image(entry.modalities) then return true end
    if type(entry.architecture) == "table" and list_contains_image(entry.architecture.input_modalities) then
        return true
    end
    return false
end

local function detect_context_window(entry)
    for _, field in ipairs({ "context_window", "context_length", "max_context_length", "input_token_limit" }) do
        local raw = entry[field]
        local parsed = math.tointeger(raw)
        if parsed and parsed >= 1 and parsed <= MAX_CONTEXT_WINDOW then
            return parsed
        end
    end
    return 0
end

---@param config llm.Config
---@return agent.llm.openai.Client
function Adapter.new_client(config)
    return Client:new(config)
end

---@param client agent.llm.openai.Client
---@param input llm.Message[]
---@param on_text_delta llm.OnTextDelta
---@param request llm.Request
---@param options table?
---@param on_reasoning llm.OnReasoningDelta?
---@param allow_image_input boolean?
---@param on_status (fun(notice: string))?
---@return string|nil
---@return agent.Error|string|nil
---@return llm.Response|nil
function Adapter.stream(client, input, on_text_delta, request, options, on_reasoning, allow_image_input, on_status)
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
    local emitted_any = false
    local function emit_text(delta, key)
        if not text_parts[key] then text_order[#text_order + 1] = key end
        text_parts[key] = (text_parts[key] or "") .. delta
        if delta ~= "" then
            emitted_any = true
            if type(on_status) == "function" then on_status("") end
        end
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
        if delta ~= "" or complete then
            if delta ~= "" then emitted_any = true end
            on_reasoning(delta, key, complete)
        end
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
        elseif event.type == "response.web_search_call.in_progress"
            or event.type == "response.web_search_call.searching" then
            if type(on_status) == "function" then on_status("正在联网搜索…") end
        elseif event.type == "response.web_search_call.completed" then
            if type(on_status) == "function" then on_status("") end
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
    local web_search = request_options.web_search == true
    request_options.web_search = nil
    if web_search then
        local tools = {}
        local has_web_search = false
        for _, spec in ipairs(request_options.tools or {}) do
            tools[#tools + 1] = spec
            if type(spec) == "table" and spec.type == "web_search" then
                has_web_search = true
            end
        end
        if not has_web_search then
            tools[#tools + 1] = { type = "web_search" }
        end
        request_options.tools = tools
    end
    local reasoning_effort = request_options.reasoning_effort
    request_options.reasoning_effort = nil
    if type(reasoning_effort) == "string" and reasoning_effort ~= "" then
        request_options.reasoning = { effort = reasoning_effort }
    end
    local output_schema = request_options.output_schema
    request_options.output_schema = nil
    if type(output_schema) == "table" then
        request_options.text = {
            format = {
                type = "json_schema",
                name = "structured_output",
                strict = true,
                schema = output_schema,
            },
        }
    end
    request_options.stream = true
    local effective_image_input = allow_image_input == true and not omit_images
    local messages = {}
    for _, item in ipairs(input) do
        if web_search or item.type ~= "web_search_call" then
            local message = table.copy(item)
            for key in pairs(message) do
                if type(key) == "string" and key:sub(1, 1) == "_" then
                    message[key] = nil
                end
            end
            message.source = nil
            message.attachments = nil
            message.image_paths = nil
            message.keep_images = nil
            message.images_compacted = nil
            if message.type == "function_call_output" then
                message.output = model_tool_output(message.output, effective_image_input)
            elseif message.role == "user" then
                message.content = model_user_content(message.content, effective_image_input)
            end
            messages[#messages + 1] = message
        end
    end
    local ok, status, body, response_meta = pcall(client.create_response, client, messages, request_options, on_event,
        request)
    client.current_request = nil
    local function attach_retry_meta(err)
        if Run.is_error(err) then
            local m = type(err._retry_meta) == "table" and err._retry_meta or {}
            if emitted_any then m.emitted_any = true end
            if type(response_meta) == "table" then
                if m.request_sent == nil then m.request_sent = response_meta.request_sent end
                if m.elapsed_after_send_ms == nil then
                    m.elapsed_after_send_ms = response_meta.elapsed_after_send_ms
                end
                if m.retry_after_ms == nil and response_meta.retry_after_ms ~= nil then
                    m.retry_after_ms = response_meta.retry_after_ms
                end
                if response_meta.callback_error then m.callback_error = true end
            end
            err._retry_meta = m
        end
        return err
    end
    if request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    if not ok then
        if Run.is_error(status) then return nil, attach_retry_meta(status) end
        return nil, attach_retry_meta(Run.error("llm_request_failed", "LLM 请求失败: " .. tostring(status)))
    end
    if status == nil then
        if Run.is_error(body) then return nil, attach_retry_meta(body) end
        return nil, attach_retry_meta(Run.error("llm_request_failed", "LLM 请求失败: " .. tostring(body)))
    end
    if status ~= 200 then
        return nil, attach_retry_meta(http_error(status, body, response_meta))
    end
    if request_terminal_error then
        return nil, attach_retry_meta(request_terminal_error)
    end
    if type(completed_response) ~= "table" then
        return nil, attach_retry_meta(Run.error("llm_stream_truncated", "SSE 流在 response.completed 前结束"))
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
            if not item.arguments:match("^%s*{") or not pcall(cjson.decode, item.arguments) then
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
    local citations = extract_citations(output)
    return assistant_text, nil, {
        output = output,
        calls = calls,
        citations = #citations > 0 and citations or nil,
        usage = completed_response.usage,
        model = completed_response.model,
    }
end

---@param config { base_url: string, api_key: string }
---@param timeout_ticks integer?
---@return { id: string, name: string, context_window: integer, image_input: boolean }[]?
---@return agent.Error?
function Adapter.list_models(config, timeout_ticks)
    local status, body = Client.list_models(config, timeout_ticks)
    if status == nil then
        if Run.is_error(body) then return nil, body end
        return nil, Run.error("llm_request_failed", "获取模型列表失败: " .. tostring(body))
    end
    if status ~= 200 then
        return nil, http_error(status, body)
    end
    if type(body) ~= "table" then
        return nil, Run.error("llm_invalid_models_response", "远端模型列表格式无效")
    end
    local raw_list = type(body.data) == "table" and body.data or body
    local count = #raw_list
    if type(body.data) ~= "table" and count == 0 and next(body) ~= nil then
        return nil, Run.error("llm_invalid_models_response", "远端模型列表格式无效")
    end
    local seen, models = {}, {}
    for index = 1, count do
        local entry = raw_list[index]
        if type(entry) == "table" and valid_text(entry.id, 256) and not seen[entry.id] then
            seen[entry.id] = true
            local raw_name = entry.display_name or entry.name
            local display_name = valid_text(raw_name, 128) and raw_name or truncate_utf8(entry.id, 128)
            models[#models + 1] = {
                id = entry.id,
                name = display_name,
                context_window = detect_context_window(entry),
                image_input = detect_image_input(entry),
                web_search = entry.web_search == true,
            }
            if #models >= MAX_REMOTE_MODELS then break end
        end
    end
    table.sort(models, function(left, right) return left.id < right.id end)
    return models, nil
end

return Adapter
