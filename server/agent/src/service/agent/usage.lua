local rpc = require("rpc")
local error_code = require("error_code")
local log = require("log")

local Usage = {}

local RECORD_TIMEOUT_TICKS = 90
local QUERY_TIMEOUT_TICKS = 180
local SECONDS_PER_DAY = 86400

local PURPOSE_LABELS = {
    main = "主对话",
    permission = "权限判断",
    compaction = "上下文压缩",
    title = "自动标题",
    ai_review = "AI 审查",
    subagent = "子智能体",
    monitor = "任务监控",
    workflow = "工作台编排",
}

local VALID_PURPOSES = {
    main = true,
    permission = true,
    compaction = true,
    title = true,
    ai_review = true,
    subagent = true,
    monitor = true,
    workflow = true,
}

---@param value any
---@return integer
local function to_uint(value)
    local n = tonumber(value)
    if not n or n ~= n or n < 0 then return 0 end
    return math.floor(n)
end

---从供应商返回的 usage 对象提取标准化单次请求 Token 计数。
---@param raw table?
---@return { input_tokens: integer, cached_tokens: integer, output_tokens: integer, requests: integer }?
function Usage.extract(raw)
    if type(raw) ~= "table" then return nil end
    local input_tokens = to_uint(raw.input_tokens)
    local cached_raw = type(raw.input_tokens_details) == "table" and raw.input_tokens_details.cached_tokens
        or raw.cached_tokens
    local cached_tokens = math.min(input_tokens, to_uint(cached_raw))
    local output_tokens = to_uint(raw.output_tokens)
    return {
        input_tokens = input_tokens,
        cached_tokens = cached_tokens,
        output_tokens = output_tokens,
        requests = 1,
    }
end

---将一次请求用量累加到目标汇总对象（用于单轮 run.usage）。
---@param target table?
---@param delta table?
---@return table?
function Usage.add(target, delta)
    if type(delta) ~= "table" then return target end
    local acc = type(target) == "table" and target or {
        input_tokens = 0,
        cached_tokens = 0,
        output_tokens = 0,
        requests = 0,
    }
    acc.input_tokens = (acc.input_tokens or 0) + to_uint(delta.input_tokens)
    acc.cached_tokens = (acc.cached_tokens or 0) + to_uint(delta.cached_tokens)
    acc.output_tokens = (acc.output_tokens or 0) + to_uint(delta.output_tokens)
    acc.requests = (acc.requests or 0) + math.max(1, to_uint(delta.requests))
    return acc
end

---@param now_sec integer?
---@return string
function Usage.utc_date(now_sec)
    return tostring(os.date("!%Y-%m-%d", now_sec or os.time()))
end

---单次限时 RPC 累加 usage_daily（严禁超时重发，防止 $inc 双倍计数；失败仅记日志不阻断主对话）。
---@param identity { user_id: string, username?: string }?
---@param purpose string?
---@param model string?
---@param usage_entry table?
---@param now_sec integer?
---@return boolean
function Usage.record(identity, purpose, model, usage_entry, now_sec)
    if type(identity) ~= "table" or type(identity.user_id) ~= "string" or identity.user_id == "" then
        return false
    end
    if type(purpose) ~= "string" or not VALID_PURPOSES[purpose] then
        return false
    end
    if type(model) ~= "string" or model == "" then
        return false
    end
    if type(usage_entry) ~= "table" then
        return false
    end
    local ts = math.floor(now_sec or os.time())
    local entry = {
        date = Usage.utc_date(ts),
        user_id = identity.user_id,
        username = type(identity.username) == "string" and identity.username or "",
        model = model,
        purpose = purpose,
        input_tokens = to_uint(usage_entry.input_tokens),
        cached_tokens = to_uint(usage_entry.cached_tokens),
        output_tokens = to_uint(usage_entry.output_tokens),
        requests = math.max(1, to_uint(usage_entry.requests)),
        updated_at = ts * 1000,
    }
    local ok, code = pcall(rpc.call_timeout, RECORD_TIMEOUT_TICKS, ".database", "inc_usage", entry)
    if not ok or code ~= error_code.succ then
        log.info("agent.usage", "record_skipped",
            "user=%s purpose=%s model=%s ok=%s code=%s",
            identity.user_id, purpose, model, tostring(ok), tostring(code))
        return false
    end
    return true
end

---@param range string?
---@param now_sec integer?
---@return string? since_date
---@return string? err_message
function Usage.resolve_since_date(range, now_sec)
    local r = (type(range) == "string" and range ~= "") and range or "7d"
    local ts = math.floor(now_sec or os.time())
    if r == "today" then
        return Usage.utc_date(ts), nil
    elseif r == "7d" then
        return Usage.utc_date(ts - 6 * SECONDS_PER_DAY), nil
    elseif r == "30d" then
        return Usage.utc_date(ts - 29 * SECONDS_PER_DAY), nil
    elseif r == "all" then
        return nil, nil
    end
    return nil, "无效的统计时间范围"
end

---在用户串行锁外查询 Token 用量汇总；scope="all" 严格按 fail-closed 要求管理员权限。
---@param identity table
---@param args table?
---@param now_sec integer?
---@return table
function Usage.query(identity, args, now_sec)
    local scope = (type(args) == "table" and type(args.scope) == "string" and args.scope ~= "")
        and args.scope or "me"
    if scope ~= "me" and scope ~= "all" then
        return { ret = error_code.invalid_param, error = { message = "无效的统计视角" } }
    end
    if scope == "all" and identity.administrator ~= true then
        return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } }
    end
    local since_date, range_err = Usage.resolve_since_date(type(args) == "table" and args.range or nil, now_sec)
    if range_err then
        return { ret = error_code.invalid_param, error = { message = range_err } }
    end

    local query_opts = {
        since_date = since_date,
        include_users = scope == "all",
    }
    if scope ~= "all" then
        query_opts.user_id = identity.user_id
    end
    local ok, code, result = pcall(rpc.call_timeout, QUERY_TIMEOUT_TICKS, ".database", "query_usage", query_opts)
    if not ok or code ~= error_code.succ or type(result) ~= "table" then
        return {
            ret = error_code.call_fail,
            error = { message = "用量统计查询超时或失败，请稍后重试", retryable = true },
        }
    end
    for _, item in ipairs(result.by_purpose or {}) do
        item.label = PURPOSE_LABELS[item.key] or item.key
    end
    return {
        ret = error_code.succ,
        total = result.total or { input_tokens = 0, cached_tokens = 0, output_tokens = 0, requests = 0 },
        by_model = result.by_model or {},
        by_purpose = result.by_purpose or {},
        by_user = scope == "all" and (result.by_user or {}) or {},
    }
end

return Usage
