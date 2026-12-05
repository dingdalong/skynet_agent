local class = require("class")
local cjson = require("cjson")
local httpc = require("http.httpc")
local skynet = require("skynet")
local sse = require("agent.llm.openai.sse")
local url = require("agent.llm.openai.url")
local Run = require("agent.run")

local MAX_ERROR_BODY_BYTES = 65536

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
        Accept = "application/json",
        ["Content-Type"] = "application/json",
        Authorization = "Bearer " .. self.api_key,
    }
    local path = parsed.path
    if parsed.query then
        path = path .. "?" .. parsed.query
    end
    local target = parsed.scheme .. "://" .. parsed.authority

    -- 同一 VM 内连接前同步设置 httpc.timeout 且中间不让出，Skynet connect() 按值捕获超时，
    -- 主模型与权限模型互不干扰（L-049）；总截止时间同时覆盖连接、响应头、流读取和关闭（L-021）。
    local timeout_ticks = self.request_timeout_ticks
    local deadline = skynet.now() + timeout_ticks
    httpc.timeout = timeout_ticks
    local request_ok, stream = pcall(httpc.request_stream, "POST", target, path, nil, headers, body)
    if request and request.cancelled then
        if request_ok and stream then
            pcall(stream.close, stream)
        end
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    if not request_ok then
        if skynet.now() >= deadline then
            return nil, Run.error("llm_timeout", "LLM 请求超时")
        end
        return nil, Run.error("llm_http_request_failed", "Skynet HTTP 请求失败: " .. tostring(stream))
    end
    if not stream then
        return nil, Run.error("llm_http_no_stream", "Skynet HTTP 没有返回响应流")
    end

    -- 请求内装饰 close，先置位再释放，防止定时器、取消和正常结束重复关闭 socket。
    local original_close = stream.close
    local closed = false
    local close_error
    local timed_out = false
    function stream:close()
        if close_error then
            error(close_error, 0)
        end
        if not closed then
            closed = true
            local ok, err = pcall(original_close, self)
            if not ok then
                close_error = err
                error(err, 0)
            end
        end
    end

    if request then
        request.stream = stream
    end
    skynet.timeout(math.max(1, deadline - skynet.now()), function()
        if not closed then
            timed_out = true
            pcall(stream.close, stream)
        end
    end)

    local status = stream.status
    local response_body
    local stream_ok, stream_error = xpcall(function()
        if request and request.cancelled then
            return
        end
        if status == 200 and on_event then
            -- 流式响应边读边解析，不在内存中积攒整条 SSE 文本。
            local parser = sse.Parser:new(on_event)
            for chunk in stream do
                if request and request.cancelled then
                    break
                end
                if chunk and chunk ~= "" then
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

    local close_ok, close_err = pcall(stream.close, stream)
    if request and not close_ok then
        request.close_error = tostring(close_err)
    end
    if request and request.stream == stream then
        request.stream = nil
    end
    if request and request.cancelled then
        return nil, Run.error("llm_cancelled", "用户已取消生成")
    end
    if not close_ok then
        return nil, Run.error("llm_http_close_failed", "关闭 HTTP 响应流失败: " .. tostring(close_err))
    end
    if timed_out then
        return nil, Run.error("llm_timeout", "LLM 请求超时")
    end
    if not stream_ok then
        if Run.is_error(stream_error) then
            return nil, stream_error
        end
        return nil, Run.error("llm_http_read_failed", "读取 Skynet HTTP 响应失败: " .. tostring(stream_error))
    end

    return status, response_body
end

return Client
