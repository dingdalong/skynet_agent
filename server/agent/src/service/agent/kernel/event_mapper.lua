local json = require("cjson")

local EventMapper = {}

local MAX_TOOL_OUTPUT_BYTES = 32768

local function json_present(val)
    return val ~= nil and val ~= json.null
end

---@param text any
---@param max_bytes integer?
---@return string
function EventMapper.truncate_output(text, max_bytes)
    if type(text) ~= "string" then return "" end
    local cap = max_bytes or MAX_TOOL_OUTPUT_BYTES
    if #text <= cap then return text end
    return text:sub(-cap)
end

---@param val any
---@return string
function EventMapper.encode_arguments(val)
    if type(val) == "string" then return val end
    if type(val) == "table" then
        local ok, encoded = pcall(json.encode, val)
        if ok and type(encoded) == "string" then return encoded end
    end
    return "{}"
end

local function to_uint(val)
    local n = tonumber(val)
    if not n or n ~= n or n < 0 then return 0 end
    return math.floor(n)
end

---从 Codex 错误对象中提取 `httpStatusCode`（兼容顶层与嵌套对象形态，如 WebSocket `responseStreamDisconnected`）。
---@param info any
---@return integer?
local function extract_http_status(info)
    if type(info) ~= "table" then return nil end
    local direct = math.tointeger(info.httpStatusCode or info.http_status_code or info.statusCode)
    if direct then return direct end
    for _, key in ipairs({
        "responseStreamDisconnected",
        "responseStreamConnectionFailed",
        "httpConnectionFailed",
        "networkError",
    }) do
        local sub = info[key]
        if type(sub) == "table" then
            local code = math.tointeger(sub.httpStatusCode or sub.http_status_code or sub.statusCode)
            if code then return code end
        end
    end
    for _, val in pairs(info) do
        if type(val) == "table" then
            local code = math.tointeger(val.httpStatusCode or val.http_status_code or val.statusCode)
            if code then return code end
        end
    end
    return nil
end

---对 Codex 错误做脱敏四分类（绝不透传可能含密钥片段的 `additionalDetails` 原文）。
---@param err any
---@return { kind: string, retry_after_seconds?: integer, immediate_interrupt?: boolean, message: string }
function EventMapper.classify_codex_error(err)
    if type(err) == "string" then
        local lower = err:lower()
        if lower:find("unauthorized", 1, true) or lower:find("401", 1, true) or lower:find("403", 1, true) then
            return { kind = "cli_auth_expired", immediate_interrupt = true, message = "Codex 授权已过期或无效，请重新登录" }
        end
        if lower:find("rate limit", 1, true) or lower:find("429", 1, true) or lower:find("usage limit", 1, true) then
            return { kind = "cli_rate_limited", message = "Codex 配额或频率受限，请稍后重试" }
        end
        if lower:find("timeout", 1, true) or lower:find("overload", 1, true) or lower:find("connection", 1, true) then
            return { kind = "cli_transient", message = "Codex 远端服务暂时不可用或连接波动" }
        end
        return { kind = "cli_failed", message = "Codex 执行失败" }
    end

    if type(err) ~= "table" then
        return { kind = "cli_failed", message = "Codex 执行失败" }
    end

    local info = err.codexErrorInfo or err.codex_error_info
    if info == nil and type(err.error) == "table" then
        info = err.error.codexErrorInfo or err.error.codex_error_info
    end
    local http_status = extract_http_status(info) or extract_http_status(err)
    local retry_after = math.tointeger(err.retryAfterSeconds or err.retry_after_seconds)

    if info == "unauthorized" or http_status == 401 or http_status == 403 then
        return {
            kind = "cli_auth_expired",
            immediate_interrupt = true,
            message = "Codex 授权已过期或无效，请重新登录",
        }
    end

    if http_status == 429
        or info == "rateLimitExceeded"
        or info == "usageLimitExceeded"
        or info == "sessionBudgetExceeded"
        or (type(info) == "string" and info:find("SpendLimitExceeded", 1, true) ~= nil) then
        return {
            kind = "cli_rate_limited",
            retry_after_seconds = retry_after,
            message = "Codex 配额或频率受限，请稍后重试",
        }
    end

    if info == "serverOverloaded"
        or info == "internalServerError"
        or info == "flexUnavailable"
        or info == "policyCapacityUnavailable"
        or (http_status and http_status >= 500)
        or (type(info) == "table" and (info.responseStreamDisconnected ~= nil
            or info.responseStreamConnectionFailed ~= nil
            or info.httpConnectionFailed ~= nil)) then
        return {
            kind = "cli_transient",
            retry_after_seconds = retry_after,
            message = "Codex 远端服务暂时不可用或连接波动",
        }
    end

    if info == "modelNotFound"
        or info == "badRequest"
        or info == "contextWindowExceeded"
        or info == "sandboxError"
        or info == "tooManyDenials" then
        return {
            kind = "cli_failed",
            message = "Codex 请求被拒绝（模型、参数或上下文超出限制）",
        }
    end

    local msg = type(err.message) == "string" and err.message or ""
    if msg ~= "" then
        local lower = msg:lower()
        if lower:find("unauthorized", 1, true) or lower:find("authentication", 1, true) then
            return { kind = "cli_auth_expired", immediate_interrupt = true, message = "Codex 授权已过期或无效，请重新登录" }
        end
        if lower:find("rate limit", 1, true) or lower:find("quota", 1, true) then
            return { kind = "cli_rate_limited", retry_after_seconds = retry_after, message = "Codex 配额或频率受限，请稍后重试" }
        end
    end

    return { kind = "cli_failed", message = "Codex 执行失败" }
end

---对 Agy 错误做脱敏四分类（覆盖 ACP `-32000`/`-32602`、`AGY_ADC_AUTH` 与 `stream-json` 软拒）。
---@param err any
---@return { kind: string, retry_after_seconds?: integer, message: string }
function EventMapper.classify_agy_error(err)
    local code = type(err) == "table" and math.tointeger(err.code) or nil
    local raw_msg = type(err) == "table" and (err.message or err.error) or err
    local msg = type(raw_msg) == "string" and raw_msg or ""
    local lower = msg:lower()

    if code == -32000
        or lower:find("authentication required", 1, true)
        or lower:find("unauthenticated", 1, true)
        or lower:find("adcauth", 1, true)
        or lower:find("failed to load credentials", 1, true)
        or code == 401 or code == 403 then
        return { kind = "cli_auth_expired", message = "Agy 授权已过期或未登录，请重新授权" }
    end

    if code == 429
        or lower:find("rate limit", 1, true)
        or lower:find("quota", 1, true)
        or lower:find("resource_exhausted", 1, true) then
        local retry_after = type(err) == "table" and math.tointeger(err.retry_after_seconds) or nil
        return { kind = "cli_rate_limited", retry_after_seconds = retry_after, message = "Agy 配额或频率受限，请稍后重试" }
    end

    if code == -32602
        or lower:find("unknown model", 1, true)
        or lower:find("invalid param", 1, true)
        or lower:find("denied_actions", 1, true)
        or lower:find("structured_output", 1, true) then
        return { kind = "cli_failed", message = "Agy 请求参数/模型无效或操作被拒绝" }
    end

    if (code and code >= 500)
        or lower:find("timeout", 1, true)
        or lower:find("unavailable", 1, true)
        or lower:find("connection reset", 1, true)
        or lower:find("econn", 1, true) then
        return { kind = "cli_transient", message = "Agy 上游服务暂时不可用或网络波动" }
    end

    return { kind = "cli_failed", message = "Agy 执行失败" }
end

---标准化 Token 用量对象。
---@param raw table?
---@param source "codex"|"agy_acp"|"agy_stream"
---@return table?
function EventMapper.normalize_usage(raw, source)
    if type(raw) ~= "table" then return nil end
    if source == "codex" then
        local inner = type(raw.last) == "table" and raw.last
            or (type(raw.total) == "table" and raw.total or raw)
        local input_tokens = to_uint(inner.inputTokens or inner.input_tokens)
        local cached_tokens = math.min(input_tokens, to_uint(inner.cachedInputTokens or inner.cached_tokens))
        local output_tokens = to_uint(inner.outputTokens or inner.output_tokens)
        local reasoning_tokens = to_uint(inner.reasoningOutputTokens or inner.reasoning_tokens)
        return {
            input_tokens = input_tokens,
            cached_tokens = cached_tokens,
            output_tokens = output_tokens,
            reasoning_tokens = reasoning_tokens,
            requests = 1,
        }
    elseif source == "agy_acp" then
        local input_tokens = to_uint(raw.inputTokens or raw.input_tokens)
        local cached_read = to_uint(raw.cachedReadTokens or raw.cached_read_tokens)
        local cached_write = to_uint(raw.cachedWriteTokens or raw.cached_write_tokens)
        local cached_tokens = math.min(input_tokens, cached_read + cached_write)
        local output_tokens = to_uint(raw.outputTokens or raw.output_tokens)
        local thought_tokens = to_uint(raw.thoughtTokens or raw.thinking_tokens)
        return {
            input_tokens = input_tokens,
            cached_tokens = cached_tokens,
            output_tokens = output_tokens,
            reasoning_tokens = thought_tokens,
            requests = 1,
        }
    else
        local input_tokens = to_uint(raw.input_tokens or raw.inputTokens)
        local cached_tokens = math.min(input_tokens, to_uint(raw.cached_tokens or raw.cachedReadTokens))
        local output_tokens = to_uint(raw.output_tokens or raw.outputTokens)
        local thought_tokens = to_uint(raw.thinking_tokens or raw.thoughtTokens)
        return {
            input_tokens = input_tokens,
            cached_tokens = cached_tokens,
            output_tokens = output_tokens,
            reasoning_tokens = thought_tokens,
            requests = 1,
        }
    end
end

local CODEX_TOOL_TYPES = {
    commandExecution = true,
    fileChange = true,
    mcpToolCall = true,
    webSearch = true,
    collabAgentToolCall = true,
    dynamicToolCall = true,
}

---@param item table
---@return boolean
function EventMapper.is_codex_tool_item(item)
    return type(item) == "table" and type(item.type) == "string" and CODEX_TOOL_TYPES[item.type] == true
end

---@param item table
---@return table? record
function EventMapper.codex_tool_start(item)
    if not EventMapper.is_codex_tool_item(item) then return nil end
    local id = type(item.id) == "string" and item.id ~= "" and item.id or ("codex-tool-" .. tostring(os.time()))
    local name = item.type
    local args = {}
    if item.type == "commandExecution" then
        name = "exec_command"
        args = { cmd = item.command, cwd = item.cwd }
    elseif item.type == "fileChange" then
        name = "file_change"
        args = { changes = item.changes }
    elseif item.type == "mcpToolCall" then
        name = type(item.tool) == "string" and item.tool ~= "" and item.tool or "mcp_tool"
        args = item.arguments or {}
    elseif item.type == "webSearch" then
        name = "web_search"
        args = { query = item.query }
    end
    return {
        id = id,
        name = name,
        arguments = EventMapper.encode_arguments(args),
        status = "running",
        output = "",
        working_directory = type(item.cwd) == "string" and item.cwd or nil,
    }
end

---@param item table
---@param prev table?
---@return table record, table clean_result
function EventMapper.codex_tool_complete(item, prev)
    local base = prev and table.copy(prev) or EventMapper.codex_tool_start(item) or {
        id = tostring(item.id or "codex-tool"),
        name = tostring(item.type or "tool"),
        arguments = "{}",
        output = "",
    }
    local raw_status = tostring(item.status or "completed")
    local status = (raw_status == "failed" or raw_status == "declined") and "failed"
        or (raw_status == "interrupted" or raw_status == "cancelled") and "cancelled"
        or "completed"
    local exit_code = math.tointeger(item.exitCode or item.exit_code)
    local output = item.aggregatedOutput or item.output or base.output or ""
    output = EventMapper.truncate_output(output)
    if type(item.command) == "string" and item.command ~= "" and item.type == "commandExecution" then
        base.arguments = EventMapper.encode_arguments({ cmd = item.command, cwd = item.cwd or base.working_directory })
    end
    local changed_files = nil
    if type(item.changes) == "table" then
        changed_files = {}
        local normalized_changes = {}
        for _, ch in ipairs(item.changes) do
            if type(ch) == "table" and type(ch.path) == "string" and ch.path ~= "" then
                changed_files[#changed_files + 1] = ch.path
                normalized_changes[#normalized_changes + 1] = {
                    path = ch.path,
                    kind = ch.kind,
                    diff = type(ch.diff) == "string" and EventMapper.truncate_output(ch.diff, 16384) or nil,
                }
            end
        end
        if #normalized_changes > 0 then
            base.arguments = EventMapper.encode_arguments({ changes = normalized_changes })
        end
        if #changed_files == 0 then changed_files = nil end
    end
    local err_msg = nil
    if status == "failed" then
        err_msg = type(item.error) == "string" and item.error
            or (type(item.error) == "table" and type(item.error.message) == "string" and item.error.message)
            or (exit_code and string.format("命令退出码 %d", exit_code) or "工具执行失败")
    end
    base.status = status
    base.exit_code = exit_code
    base.output = output
    base.changed_files = changed_files
    base.error = err_msg
    local clean_result = {
        ok = status == "completed",
        status = status,
        exit_code = exit_code,
        output = output,
        changed_files = changed_files,
        error = err_msg,
    }
    return base, clean_result
end

---提取 Codex 最终文本：带 `output_schema` 时**严格仅取 `phase == "final_answer"`**，绝不混入 `commentary`。
---@param items table[]
---@param require_final_answer boolean
---@return string?
function EventMapper.extract_codex_final_text(items, require_final_answer)
    if type(items) ~= "table" then return nil end
    local final_parts = {}
    local fallback_parts = {}
    for _, item in ipairs(items) do
        if type(item) == "table" and item.type == "agentMessage" and type(item.text) == "string" then
            if item.phase == "final_answer" then
                final_parts[#final_parts + 1] = item.text
            elseif not require_final_answer then
                fallback_parts[#fallback_parts + 1] = item.text
            end
        end
    end
    if #final_parts > 0 then
        return table.concat(final_parts, "\n")
    end
    if not require_final_answer and #fallback_parts > 0 then
        return table.concat(fallback_parts, "\n")
    end
    return nil
end

---标准化 Agy ACP `tool_call` / `tool_call_update` 事件。
---@param update table
---@param prev table?
---@return table record, boolean is_terminal, table? clean_result
function EventMapper.agy_acp_tool(update, prev)
    local id = type(update.toolCallId) == "string" and update.toolCallId ~= "" and update.toolCallId
        or (prev and prev.id)
        or ("agy-tool-" .. tostring(os.time()))
    local name = (type(update.title) == "string" and update.title ~= "" and update.title)
        or (type(update.kind) == "string" and update.kind ~= "" and update.kind)
        or (prev and prev.name)
        or "tool"
    local arguments = prev and prev.arguments or "{}"
    if json_present(update.rawInput) then
        arguments = EventMapper.encode_arguments(update.rawInput)
    end
    local raw_status = type(update.status) == "string" and update.status
        or (prev and prev.status) or "running"
    local status = "running"
    local is_terminal = false
    if raw_status == "completed" or raw_status == "done" then
        status = "completed"
        is_terminal = true
    elseif raw_status == "failed" or raw_status == "error" then
        status = "failed"
        is_terminal = true
    elseif raw_status == "cancelled" or raw_status == "canceled" then
        status = "cancelled"
        is_terminal = true
    end

    local output = prev and prev.output or ""
    if json_present(update.rawOutput) then
        if type(update.rawOutput) == "string" then
            output = EventMapper.truncate_output(update.rawOutput)
        elseif type(update.rawOutput) == "table" then
            local ok_e, enc = pcall(json.encode, update.rawOutput)
            if ok_e then output = EventMapper.truncate_output(enc) end
        end
    elseif type(update.content) == "table" then
        local chunks = {}
        for _, block in ipairs(update.content) do
            if type(block) == "table" then
                if type(block.text) == "string" then
                    chunks[#chunks + 1] = block.text
                elseif type(block.content) == "table" and type(block.content.text) == "string" then
                    chunks[#chunks + 1] = block.content.text
                end
            end
        end
        if #chunks > 0 then
            output = EventMapper.truncate_output(table.concat(chunks, "\n"))
        end
    end

    local err_msg = prev and prev.error or nil
    if status == "failed" and (not err_msg or err_msg == "") then
        err_msg = (output ~= "" and output:sub(1, 512)) or "工具执行失败"
    end

    local record = {
        id = id,
        name = name,
        arguments = arguments,
        status = status,
        output = output,
        error = err_msg,
    }
    local clean_result = nil
    if is_terminal then
        clean_result = {
            ok = status == "completed",
            status = status,
            output = output,
            error = err_msg,
        }
    end
    return record, is_terminal, clean_result
end

---校验 Agy headless `stream-json` 终态 `result` 事件，严防退出码 0 软拒假成功。
---@param event table
---@param output_schema table?
---@return { ok: boolean, error_kind?: string, message?: string, text?: string, structured_result?: table, usage?: table }
function EventMapper.validate_agy_stream_result(event, output_schema)
    if type(event) ~= "table" then
        return { ok = false, error_kind = "cli_failed", message = "Agy 未返回有效结果事件" }
    end
    local usage = EventMapper.normalize_usage(event.usage, "agy_stream")
    if type(event.denied_actions) == "table" and #event.denied_actions > 0 then
        return {
            ok = false,
            error_kind = "cli_failed",
            message = "Agy 存在未获批准的拒绝操作（denied_actions 非空）",
            usage = usage,
        }
    end
    local status = type(event.status) == "string" and event.status:upper() or ""
    if status ~= "" and status ~= "SUCCESS" and status ~= "COMPLETED" then
        local err_payload = json_present(event.error) and event.error
            or (json_present(event.message) and event.message or status)
        local classified = EventMapper.classify_agy_error(err_payload)
        return {
            ok = false,
            error_kind = classified.kind,
            retry_after_seconds = classified.retry_after_seconds,
            message = classified.message,
            usage = usage,
        }
    end

    local text = type(event.response) == "string" and event.response or ""
    if type(output_schema) == "table" then
        local structured = nil
        if type(event.structured_output) == "table" then
            structured = event.structured_output
        elseif text ~= "" then
            local trimmed = text:match("^%s*(.-)%s*$") or ""
            local ok_d, decoded = pcall(json.decode, trimmed)
            if ok_d and type(decoded) == "table" then
                structured = decoded
            end
        end
        if type(structured) ~= "table" then
            return {
                ok = false,
                error_kind = "cli_failed",
                message = "Agy 未返回合法的结构化 JSON 输出",
                usage = usage,
            }
        end
        return {
            ok = true,
            text = text ~= "" and text or json.encode(structured),
            structured_result = structured,
            usage = usage,
        }
    end

    if text == "" then
        return {
            ok = false,
            error_kind = "cli_failed",
            message = "Agy 返回空回复",
            usage = usage,
        }
    end
    return {
        ok = true,
        text = text,
        usage = usage,
    }
end

return EventMapper
