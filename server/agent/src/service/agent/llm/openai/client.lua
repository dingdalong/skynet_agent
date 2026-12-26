local class = require("class")
local cjson = require("cjson")
local skynet = require("skynet")
local transport = require("agent.llm.openai.transport")
local sse = require("agent.llm.openai.sse")
local url = require("agent.llm.openai.url")
local Retry = require("agent.llm.retry")
local Run = require("agent.run")

local MAX_ERROR_BODY_BYTES = 65536
local MAX_MODELS_BODY_BYTES = 2 * 1024 * 1024
local DEFAULT_LIST_MODELS_TIMEOUT_TICKS = 1000

---@class agent.llm.openai.ResponseStream
---@field status integer
---@field header? table<string, string>
---@field close fun(self: agent.llm.openai.ResponseStream)

---@class agent.llm.openai.Client
---@field new fun(self: agent.llm.openai.Client, config: llm.Config): agent.llm.openai.Client
---@field api_key string
---@field api_base string
---@field default_model string
---@field request_timeout_ticks integer
---@field stream_idle_timeout_ticks integer
---@field current_request llm.Request?
local Client = class()

---@param config llm.Config
function Client:ctor(config)
    assert(type(config) == "table", "LLM 配置必须是 table")
    local api_key = config.api_key
    local base_url = config.base_url
    local model = config.model
    assert(type(api_key) == "string" and api_key ~= "", "LLM API Key 不能为空")
    assert(type(base_url) == "string" and base_url ~= "", "LLM base_url 不能为空")
    assert(type(model) == "string" and model ~= "", "LLM model 不能为空")

    self.api_key = api_key
    self.api_base = base_url:gsub("/+$", "")
    self.default_model = model
    self.request_timeout_ticks = config.request_timeout_ticks or 12000
    local idle_ms = config.stream_idle_timeout_ms
    if idle_ms == nil then
        local ok_cfg, loaded = pcall(require, "etc.cfg")
        if ok_cfg and type(loaded) == "table" and type(loaded.agent) == "table"
            and type(loaded.agent.llm) == "table"
            and type(loaded.agent.llm.stream_idle_timeout_ms) == "number" then
            idle_ms = loaded.agent.llm.stream_idle_timeout_ms
        else
            idle_ms = 90000
        end
    end
    self.stream_idle_timeout_ticks = idle_ms > 0 and math.max(1, math.floor((idle_ms + 9) / 10)) or 0
    self.current_request = nil
end

---@param input llm.Message[]
---@param options table?
---@param on_event (fun(event: agent.llm.openai.sse.Event))?
---@param request llm.Request?
---@return integer|nil
---@return any
function Client:create_response(input, options, on_event, request)
    if request and request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end

    local parsed, parse_error = url.parse(self.api_base .. "/responses")
    if not parsed then
        return nil, Run.error("llm_invalid_url", "解析 HTTP URL 失败: " .. tostring(parse_error))
    end

    local encoded_input = input
    if type(input) == "table" and #input == 0 and getmetatable(input) == nil then
        encoded_input = setmetatable({}, cjson.array_mt)
    end
    local payload = {
        model = self.default_model,
        input = encoded_input,
    }
    for key, value in pairs(options or {}) do
        payload[key] = value
    end
    local body = cjson.encode(payload)

    local headers = {
        Host = parsed.authority,
        Accept = on_event and "text/event-stream, application/json" or "application/json",
        ["Content-Type"] = "application/json",
        Authorization = "Bearer " .. self.api_key,
    }
    local path = parsed.path
    if parsed.query then
        path = path .. "?" .. parsed.query
    end

    -- 单一截止时间预算统一覆盖 TCP 建连、TLS 握手、响应头、流式读取和关闭，且任意阶段均可立即取消。
    local start_ticks = skynet.now()
    local deadline = start_ticks + self.request_timeout_ticks
    local meta = {
        request_sent = false,
        sent_at = nil,
        elapsed_after_send_ms = 0,
        retry_after_ms = nil,
        callback_error = false,
    }
    local function finalize_meta()
        if meta.request_sent then
            local base = meta.sent_at or start_ticks
            meta.elapsed_after_send_ms = math.max(0, (skynet.now() - base) * 10)
        end
        return meta
    end
    local function with_meta(err)
        if Run.is_error(err) then
            local m = finalize_meta()
            err._retry_meta = err._retry_meta or {}
            err._retry_meta.request_sent = m.request_sent
            err._retry_meta.elapsed_after_send_ms = m.elapsed_after_send_ms
            if m.retry_after_ms ~= nil then
                err._retry_meta.retry_after_ms = m.retry_after_ms
            end
            if m.callback_error then
                err._retry_meta.callback_error = true
            end
        end
        return err
    end

    local request_ok, stream = pcall(transport.request_stream, parsed, "POST", path, headers, body, deadline, request,
        meta)
    if request and request.cancelled then
        if request_ok and stream then
            pcall(stream.close, stream)
        end
        return nil, Run.error("llm_cancelled", "用户已取消生成"), finalize_meta()
    end
    if not request_ok then
        if Run.is_error(stream) then
            return nil, with_meta(stream), finalize_meta()
        end
        if tostring(stream) == "cancelled" then
            return nil, Run.error("llm_cancelled", "用户已取消生成"), finalize_meta()
        end
        if skynet.now() >= deadline or tostring(stream) == "timeout" then
            if not meta.request_sent then
                return nil, with_meta(Run.error("llm_connect_failed", "连接建立超时")), finalize_meta()
            end
            return nil, with_meta(Run.error("llm_timeout", "LLM 请求超时")), finalize_meta()
        end
        if not meta.request_sent then
            return nil, with_meta(Run.error("llm_connect_failed", "连接失败: " .. tostring(stream))), finalize_meta()
        end
        return nil, with_meta(Run.error("llm_http_read_failed", "Skynet HTTP 请求失败: " .. tostring(stream))),
            finalize_meta()
    end
    if not stream then
        return nil, with_meta(Run.error("llm_http_no_stream", "Skynet HTTP 没有返回响应流")), finalize_meta()
    end
    -- 兼容不写 meta.request_sent 的单测 mock transport。
    if not meta.request_sent then
        meta.request_sent = true
        meta.sent_at = start_ticks
    end

    -- 同时接管 _onclose（覆盖 Skynet internal EOF 路径）与 close，确保先置位再释放，避免重复关闭或 EOF 误判超时。
    local original_onclose = stream._onclose
    local original_close = stream.close
    local closed = false
    local finished = false
    local close_error
    local timed_out = false
    local function perform_close(target)
        if close_error then
            error(close_error, 0)
        end
        if not closed then
            closed = true
            local ok, err
            if original_onclose then
                ok, err = pcall(original_onclose, target)
            elseif original_close then
                ok, err = pcall(original_close, target)
            else
                ok = true
            end
            if not ok then
                close_error = err
                error(err, 0)
            end
        end
    end
    if original_onclose then
        stream._onclose = perform_close
    end
    function stream:close()
        perform_close(self)
    end

    if request then
        request.stream = stream
    end
    local remaining = deadline - skynet.now()
    if remaining <= 0 then
        pcall(stream.close, stream)
        if request and request.stream == stream then request.stream = nil end
        return nil, with_meta(Run.error("llm_timeout", "LLM 请求超时")), finalize_meta()
    end
    skynet.timeout(remaining, function()
        if not finished and not closed then
            timed_out = true
            pcall(stream.close, stream)
        end
    end)

    local status = stream.status
    if status ~= 200 then
        meta.retry_after_ms = Retry.parse_retry_after_ms(stream.header)
    end
    local idle_timed_out = false
    local idle_ticks = self.stream_idle_timeout_ticks or 0
    local last_activity_ticks = skynet.now()
    local function arm_idle_watchdog(wait_ticks)
        skynet.timeout(wait_ticks, function()
            if finished or closed or timed_out or (request and request.cancelled) then
                return
            end
            local elapsed = skynet.now() - last_activity_ticks
            if elapsed >= idle_ticks then
                idle_timed_out = true
                pcall(stream.close, stream)
                return
            end
            local next_wait = idle_ticks - elapsed
            local until_deadline = deadline - skynet.now()
            if next_wait > 0 and next_wait < until_deadline then
                arm_idle_watchdog(next_wait)
            end
        end)
    end
    if status == 200 and on_event and idle_ticks > 0 and idle_ticks < remaining then
        arm_idle_watchdog(idle_ticks)
    end

    local response_body
    local in_callback = false
    local stream_ok, stream_error = xpcall(function()
        if request and request.cancelled then
            return
        end
        if status == 200 and on_event then
            -- 流式响应边读边解析，不在内存中积攒整条 SSE 文本。
            local parser = sse.Parser:new(function(ev)
                in_callback = true
                local cb_ok, cb_err = pcall(on_event, ev)
                in_callback = false
                if not cb_ok then
                    meta.callback_error = true
                    error(cb_err, 0)
                end
            end)
            for chunk in stream do
                if request and request.cancelled then
                    break
                end
                if chunk and chunk ~= "" then
                    last_activity_ticks = skynet.now()
                    parser:feed(chunk)
                end
            end
            if not (request and request.cancelled) then
                parser:feed(nil)
            end
        else
            local chunks, total = {}, 0
            for chunk in stream do
                if request and request.cancelled then
                    break
                end
                if chunk and chunk ~= "" and total < MAX_ERROR_BODY_BYTES then
                    local take = chunk:sub(1, MAX_ERROR_BODY_BYTES - total)
                    chunks[#chunks + 1] = take
                    total = total + #take
                end
            end
            local raw = table.concat(chunks)
            local decoded_ok, decoded = pcall(cjson.decode, raw)
            response_body = decoded_ok and decoded or raw
        end
    end, debug.traceback)
    finished = true

    local close_ok, close_err = pcall(stream.close, stream)
    if request and not close_ok then
        request.close_error = tostring(close_err)
    end
    if request and request.stream == stream then
        request.stream = nil
    end
    if request and request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成"), finalize_meta()
    end
    if not close_ok then
        return nil, with_meta(Run.error("llm_http_close_failed", "关闭 HTTP 响应流失败: " .. tostring(close_err))),
            finalize_meta()
    end
    if timed_out then
        return nil, with_meta(Run.error("llm_timeout", "LLM 请求超时")), finalize_meta()
    end
    if idle_timed_out then
        return nil, with_meta(Run.error("llm_stream_idle_timeout", "LLM 流式响应空闲超时")), finalize_meta()
    end
    if not stream_ok then
        if in_callback then
            meta.callback_error = true
        end
        if Run.is_error(stream_error) then
            return nil, with_meta(stream_error), finalize_meta()
        end
        return nil, with_meta(Run.error("llm_http_read_failed", "读取 Skynet HTTP 响应失败: " .. tostring(stream_error))),
            finalize_meta()
    end

    return status, response_body, finalize_meta()
end

---@param config { api_key: string, base_url: string }
---@param timeout_ticks integer?
---@return integer|nil
---@return any
function Client.list_models(config, timeout_ticks)
    assert(type(config) == "table", "LLM 配置必须是 table")
    local api_key = config.api_key
    local base_url = config.base_url
    assert(type(api_key) == "string" and api_key ~= "", "LLM API Key 不能为空")
    assert(type(base_url) == "string" and base_url ~= "", "LLM base_url 不能为空")

    local api_base = base_url:gsub("/+$", "")
    local parsed, parse_error = url.parse(api_base .. "/models")
    if not parsed then
        return nil, Run.error("llm_invalid_url", "解析 HTTP URL 失败: " .. tostring(parse_error))
    end

    local headers = {
        Host = parsed.authority,
        Accept = "application/json",
        Authorization = "Bearer " .. api_key,
    }
    local path = parsed.path
    if parsed.query then
        path = path .. "?" .. parsed.query
    end

    local deadline = skynet.now() + (timeout_ticks or DEFAULT_LIST_MODELS_TIMEOUT_TICKS)
    local request_ok, stream = pcall(transport.request_stream, parsed, "GET", path, headers, "", deadline)
    if not request_ok then
        if skynet.now() >= deadline or tostring(stream) == "timeout" then
            return nil, Run.error("llm_timeout", "获取模型列表超时")
        end
        return nil, Run.error("llm_http_request_failed", "获取模型列表失败: " .. tostring(stream))
    end
    if not stream then
        return nil, Run.error("llm_http_no_stream", "Skynet HTTP 没有返回响应流")
    end

    local original_onclose = stream._onclose
    local original_close = stream.close
    local closed = false
    local finished = false
    local close_error
    local timed_out = false
    local function perform_close(target)
        if close_error then
            error(close_error, 0)
        end
        if not closed then
            closed = true
            local ok, err
            if original_onclose then
                ok, err = pcall(original_onclose, target)
            elseif original_close then
                ok, err = pcall(original_close, target)
            else
                ok = true
            end
            if not ok then
                close_error = err
                error(err, 0)
            end
        end
    end
    if original_onclose then
        stream._onclose = perform_close
    end
    function stream:close()
        perform_close(self)
    end

    local remaining = deadline - skynet.now()
    if remaining <= 0 then
        pcall(stream.close, stream)
        return nil, Run.error("llm_timeout", "获取模型列表超时")
    end
    skynet.timeout(remaining, function()
        if not finished and not closed then
            timed_out = true
            pcall(stream.close, stream)
        end
    end)

    local status = stream.status
    local body_limit = status == 200 and MAX_MODELS_BODY_BYTES or MAX_ERROR_BODY_BYTES
    local too_large = false
    local response_body
    local stream_ok, stream_error = xpcall(function()
        local chunks, total = {}, 0
        for chunk in stream do
            if chunk and chunk ~= "" then
                if status == 200 and total + #chunk > body_limit then
                    too_large = true
                    break
                end
                if total < body_limit then
                    local take = chunk:sub(1, body_limit - total)
                    chunks[#chunks + 1] = take
                    total = total + #take
                end
            end
        end
        if not too_large then
            local raw = table.concat(chunks)
            local decoded_ok, decoded = pcall(cjson.decode, raw)
            response_body = decoded_ok and decoded or raw
        end
    end, debug.traceback)
    finished = true

    local close_ok, close_err = pcall(stream.close, stream)
    if timed_out then
        return nil, Run.error("llm_timeout", "获取模型列表超时")
    end
    if too_large then
        return nil, Run.error("llm_models_too_large", "远端模型列表响应过大")
    end
    if not close_ok then
        return nil, Run.error("llm_http_close_failed", "关闭 HTTP 响应流失败: " .. tostring(close_err))
    end
    if not stream_ok then
        if Run.is_error(stream_error) then
            return nil, stream_error
        end
        return nil, Run.error("llm_http_read_failed", "读取模型列表响应失败: " .. tostring(stream_error))
    end

    return status, response_body
end

return Client
