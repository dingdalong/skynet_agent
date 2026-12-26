local Run = require("agent.run")

local CONFIG_KEYS = {
    "retry_base_delay_ms",
    "retry_max_delay_ms",
    "retry_after_max_ms",
    "paid_failure_threshold_ms",
    "paid_max_retries",
    "retry_max_elapsed_ms",
}

local NON_RETRYABLE_CODES = {
    llm_cancelled = true,
    context_length_exceeded = true,
    llm_invalid_url = true,
    llm_tls_cert_error = true,
    llm_invalid_config = true,
    llm_unsupported_api_mode = true,
    llm_client_busy = true,
    llm_callback_failed = true,
}

local BILLING_PROVIDER_CODES = {
    insufficient_quota = true,
    insufficient_balance = true,
    insufficient_credits = true,
    billing_hard_limit_reached = true,
    account_deactivated = true,
}

local RATE_LIMIT_PROVIDER_CODES = {
    rate_limit_exceeded = true,
    usage_limit_reached = true,
}

local TRANSIENT_PROVIDER_CODES = {
    server_error = true,
    internal_error = true,
    server_overloaded = true,
    rate_limit_exceeded = true,
    usage_limit_reached = true,
}

local RETRYABLE_HTTP_STATUS = {
    [408] = true,
    [429] = true,
    [500] = true,
    [502] = true,
    [503] = true,
    [504] = true,
}

local Retry = {}

---解析生效的重试配置（直接读取已校验的 etc.cfg.agent.llm，并保留单模型 llm_cfg 覆盖）。
---@param llm_cfg table?
---@return table
function Retry.resolve_config(llm_cfg)
    local loaded = require("etc.cfg")
    local global_llm = type(loaded) == "table" and type(loaded.agent) == "table" and loaded.agent.llm or nil
    assert(type(global_llm) == "table", "etc.cfg.agent.llm 未配置")
    local resolved = {}
    for _, key in ipairs(CONFIG_KEYS) do
        local override = type(llm_cfg) == "table" and llm_cfg[key] or nil
        local value = override ~= nil and override or global_llm[key]
        assert(type(value) == "number", "etc.cfg.agent.llm." .. key .. " 未配置或无效")
        resolved[key] = value
    end
    if resolved.retry_max_delay_ms < resolved.retry_base_delay_ms then
        resolved.retry_max_delay_ms = resolved.retry_base_delay_ms
    end
    return resolved
end

---解析 HTTP Retry-After 头（仅支持非负数字秒，无效时返回 nil）。
---@param headers table<string, any>?
---@return integer?
function Retry.parse_retry_after_ms(headers)
    if type(headers) ~= "table" then return nil end
    local raw = headers["retry-after"] or headers["Retry-After"]
    if raw == nil then
        for k, v in pairs(headers) do
            if type(k) == "string" and k:lower() == "retry-after" then
                raw = v
                break
            end
        end
    end
    if type(raw) == "number" then
        if raw >= 0 and raw < 1e9 then
            return math.floor(raw * 1000)
        end
        return nil
    end
    if type(raw) ~= "string" then return nil end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if not trimmed or not trimmed:match("^%d+%.?%d*$") then return nil end
    local seconds = tonumber(trimmed)
    if not seconds or seconds < 0 or seconds >= 1e9 then return nil end
    return math.floor(seconds * 1000)
end

---在脱敏前检查原始供应商错误对象，区分永久欠费与滚动限额。
---@param raw_code any
---@param raw_type any
---@param raw_message any
---@return "billing"|"rate_limit"|nil
function Retry.classify_provider_error(raw_code, raw_type, raw_message)
    local function norm(v)
        return type(v) == "string" and v:lower() or ""
    end
    local code = norm(raw_code)
    local err_type = norm(raw_type)
    local msg = norm(raw_message)

    if BILLING_PROVIDER_CODES[code] or BILLING_PROVIDER_CODES[err_type]
        or code:find("billing", 1, true)
        or code:find("insufficient_quota", 1, true)
        or code:find("insufficient_balance", 1, true)
        or code:find("insufficient_credit", 1, true)
        or code:find("credit_balance", 1, true)
        or err_type:find("billing", 1, true)
        or msg:find("billing hard limit", 1, true)
        or msg:find("insufficient balance", 1, true)
        or msg:find("credit balance is too low", 1, true)
        or msg:find("exceeded your current quota", 1, true) then
        return "billing"
    end

    if RATE_LIMIT_PROVIDER_CODES[code] or RATE_LIMIT_PROVIDER_CODES[err_type]
        or code:find("rate_limit", 1, true)
        or code:find("usage_limit", 1, true)
        or err_type:find("rate_limit", 1, true) then
        return "rate_limit"
    end

    return nil
end

---按“是否可能已经花钱”将错误分为三类（未在白名单中列出的未知错误默认 fail-closed 返回 "none"）。
---返回值：
--- - "none": 不重试（配置/证书/欠费/未知错）
--- - "paid": 可能已花钱（已出字断线，或发包超 30s 后超时/5xx/断连），最多重试 1 次
--- - "free": 基本不花钱（DNS/建连/TLS 握手断网/限流/滚动限额/30s 内快速 5xx），无限阶梯退避
---@param err any
---@param cfg table?
---@return "none"|"paid"|"free" tier
---@return string label
function Retry.classify(err, cfg)
    if not Run.is_error(err) then
        return "none", "未知错误"
    end
    local code = err.code
    if NON_RETRYABLE_CODES[code] then
        return "none", code
    end

    local meta = type(err._retry_meta) == "table" and err._retry_meta or {}
    if meta.kind == "billing" or BILLING_PROVIDER_CODES[err.provider_code] then
        return "none", "账户额度不足"
    end
    if meta.callback_error == true then
        return "none", "回调处理失败"
    end

    local status = meta.http_status
    if type(status) ~= "number" and type(code) == "string" then
        local parsed_status = code:match("^llm_http_(%d%d%d)$")
        if parsed_status then status = tonumber(parsed_status) end
    end

    -- 1. 请求根本没发出去：DNS 失败、建连超时/失败、TLS 握手断网，不花钱，归第 3 类。
    if code == "llm_dns_error" then
        return "free", "域名解析失败"
    end
    if code == "llm_connect_failed" then
        return "free", "网络连接失败"
    end

    -- 2. 明确的白名单瞬态错误判别（未命中的全部 fail-closed 返回 "none"）。
    local is_rate_limit = status == 429
        or meta.kind == "rate_limit"
        or RATE_LIMIT_PROVIDER_CODES[err.provider_code] == true
    local is_transient_http = type(status) == "number" and RETRYABLE_HTTP_STATUS[status] == true
    local is_stream_io = code == "llm_timeout"
        or code == "llm_stream_idle_timeout"
        or code == "llm_stream_truncated"
        or code == "llm_http_read_failed"
    local is_transient_event = (code == "llm_response_failed" or code == "llm_error_event")
        and TRANSIENT_PROVIDER_CODES[err.provider_code] == true

    if not (is_rate_limit or is_transient_http or is_stream_io or is_transient_event) then
        return "none", code or "未知错误"
    end

    -- 3. 已明确可重试的瞬态错误，按是否可能已花钱切分第 2 类与第 3 类。
    if meta.emitted_any == true then
        return "paid", "响应中断"
    end
    if is_rate_limit then
        return "free", err.provider_code == "usage_limit_reached" and "滚动额度暂满" or "上游限流"
    end

    local resolved = cfg or Retry.resolve_config()
    local threshold_ms = assert(
        type(resolved.paid_failure_threshold_ms) == "number" and resolved.paid_failure_threshold_ms,
        "paid_failure_threshold_ms 无效")
    local elapsed_ms = type(meta.elapsed_after_send_ms) == "number" and meta.elapsed_after_send_ms or 0

    -- 请求体发出超过 30 秒才失败（含 llm_timeout、流式空闲超时、中转站 504 或断连）归入第 2 类，防反复烧钱。
    if meta.request_sent ~= false
        and (elapsed_ms >= threshold_ms or code == "llm_timeout" or code == "llm_stream_idle_timeout") then
        if code == "llm_stream_idle_timeout" then
            return "paid", "模型流式响应空闲超时"
        end
        if code == "llm_timeout" then
            return "paid", "模型响应超时"
        end
        return "paid", "上游响应超时"
    end

    if status and status >= 500 then
        return "free", "上游服务暂不可用"
    end
    return "free", "网络连接中断"
end

---计算第 attempt 次重试前的退避等待毫秒数（优先 Retry-After 并夹紧，否则阶梯指数退避封顶 + ±25% 抖动）。
---@param attempt integer 从 1 开始
---@param err any
---@param cfg table?
---@param rand_fn (fun(): number)? 返回 [0, 1)，测试可注入
---@return integer
function Retry.compute_delay_ms(attempt, err, cfg, rand_fn)
    local resolved = cfg or Retry.resolve_config()
    local meta = Run.is_error(err) and type(err._retry_meta) == "table" and err._retry_meta or nil
    if meta and type(meta.retry_after_ms) == "number" and meta.retry_after_ms > 0 then
        local cap = assert(type(resolved.retry_after_max_ms) == "number" and resolved.retry_after_max_ms,
            "retry_after_max_ms 无效")
        return math.max(100, math.min(math.floor(meta.retry_after_ms), cap))
    end
    local base = assert(type(resolved.retry_base_delay_ms) == "number" and resolved.retry_base_delay_ms,
        "retry_base_delay_ms 无效")
    local max_delay = assert(type(resolved.retry_max_delay_ms) == "number" and resolved.retry_max_delay_ms,
        "retry_max_delay_ms 无效")
    local shift = math.max(0, math.min(attempt - 1, 16))
    local raw = math.min(max_delay, base * (2 ^ shift))
    local r = type(rand_fn) == "function" and rand_fn() or math.random()
    local factor = 0.75 + 0.5 * math.max(0, math.min(1, r))
    return math.max(100, math.floor(raw * factor + 0.5))
end

---步进采样控制日志频次，避免长时间断网或限流写爆磁盘日志。
---@param attempt integer
---@return boolean
function Retry.should_log(attempt)
    return attempt <= 3 or attempt == 5 or (attempt % 10 == 0)
end

---构造面向前端展示的瞬态重试状态文案。
---@param attempt integer
---@param delay_ms integer
---@param label string
---@return string
function Retry.format_notice(attempt, delay_ms, label)
    local seconds = math.max(1, math.ceil((delay_ms or 1000) / 1000))
    return string.format("%s，%d 秒后进行第 %d 次重试（可随时停止或切换模型）…",
        label or "模型服务暂不可用", seconds, attempt)
end

return Retry
