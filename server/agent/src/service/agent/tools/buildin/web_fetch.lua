local Tools = require("agent.tools")

local DEFAULT_MAX_BYTES = 32 * 1024
local MIN_MAX_BYTES = 1024
local MAX_OUTPUT_BYTES = 32 * 1024
local DEFAULT_TIMEOUT_MS = 15000

local WebFetch = {}

-- 首版强制串行：权限裁判复用单一 LLM 客户端，避免同轮并发多个 web_fetch 撞 llm_client_busy 被误拒。
WebFetch.supports_parallel = false

WebFetch.spec = {
    type = "function",
    name = "web_fetch",
    description =
        "在隔离沙盒中轻量抓取单个公网网页（HTTP/HTTPS）并提取干净正文（HTML 转轻量 Markdown、JSON 或纯文本），"
        .. "全模型通用，适合快速阅读文档页、API 说明与公开网页内容。"
        .. "仅支持公网地址（严禁访问内网、回环或元数据地址），单次最多跟随 5 次重定向、15 秒超时、返回正文不超过 32 KiB。"
        .. "如需访问项目内本地预览服务或操作依赖前端交互渲染的动态网页，请改用 browser 工具。"
        .. "调用时请用 reason 一句话说明抓取目的以便权限审查。",
    parameters = {
        type = "object",
        properties = {
            url = { type = "string" },
            max_bytes = { type = "integer" },
            reason = { type = "string" },
        },
        required = { "url" },
        additionalProperties = false,
    },
}

---@param raw any
---@return string
local function validate_public_url(raw)
    assert(type(raw) == "string" and raw:match("%S") and #raw <= 4096, "网址不能为空或过长")
    local trimmed = raw:match("^%s*(.-)%s*$")
    local scheme = trimmed:match("^([%a][%w%+%-%.]*):")
    assert(scheme, "网址格式无效")
    scheme = scheme:lower()
    assert(scheme == "http" or scheme == "https", "仅支持 http 或 https 网址")
    local authority = trimmed:match("^[%a][%w%+%-%.]*://([^/%?#]+)")
    assert(authority, "网址格式无效")
    assert(not authority:find("@", 1, true), "网址不允许携带用户名或密码")
    local host, port_text
    if authority:sub(1, 1) == "[" then
        host, port_text = authority:match("^%[([^%]]+)%]:(%d+)$")
        if not host then
            host = authority:match("^%[([^%]]+)%]$")
            port_text = ""
        end
    else
        host, port_text = authority:match("^([^:]+):(%d+)$")
        if not host then
            assert(not authority:find(":", 1, true), "网址端口格式无效")
            host, port_text = authority, ""
        end
    end
    assert(host and host ~= "", "网址缺少主机名")
    local lower_host = host:lower()
    assert(lower_host ~= "localhost" and lower_host ~= "127.0.0.1" and lower_host ~= "::1"
        and not lower_host:match("%.localhost$"), "禁止访问本地回环或 localhost 地址")
    local port = port_text ~= "" and math.tointeger(port_text) or (scheme == "https" and 443 or 80)
    assert(port and port >= 1 and port <= 65535, "网址端口无效")
    return trimmed
end

function WebFetch.prepare(action)
    local args = action.args
    local target_url = validate_public_url(args.url)
    local max_bytes = DEFAULT_MAX_BYTES
    if args.max_bytes ~= nil then
        assert(type(args.max_bytes) == "number" and args.max_bytes % 1 == 0
            and args.max_bytes >= MIN_MAX_BYTES and args.max_bytes <= MAX_OUTPUT_BYTES,
            string.format("max_bytes 必须为 %d 到 %d 的整数", MIN_MAX_BYTES, MAX_OUTPUT_BYTES))
        max_bytes = args.max_bytes
    end
    action.url = target_url
    action.target_url = target_url
    action.max_bytes = max_bytes
    action.timeout_ms = DEFAULT_TIMEOUT_MS
    action.needs_permission = true
end

function WebFetch.execute(action, runtime, run, record)
    local result = runtime:web_fetch({
        kind = "web_fetch",
        url = action.url,
        max_bytes = action.max_bytes,
        timeout_ms = action.timeout_ms,
    }, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        record.error = "任务已停止"
        return { ok = false, error = "任务已停止" }
    end
    if type(result) ~= "table" or result.ok == false then
        local msg = type(result) == "table" and tostring(result.error or "网页抓取失败") or "网页抓取失败"
        record.status = "failed"
        record.error = msg
        return {
            ok = false,
            url = action.url,
            final_url = type(result) == "table" and result.final_url or action.url,
            status = type(result) == "table" and result.status or nil,
            error = msg,
        }
    end
    local content = type(result.content) == "string" and result.content or ""
    local capped, cut = Tools.truncate_utf8(content, action.max_bytes)
    local truncated = result.truncated == true or cut
    local header = {}
    if type(result.title) == "string" and result.title ~= "" then
        header[#header + 1] = "标题: " .. result.title
    end
    header[#header + 1] = "地址: " .. tostring(result.final_url or action.url)
    if result.status then
        header[#header + 1] = "状态: HTTP " .. tostring(result.status)
    end
    local preview = table.concat(header, "\n") .. (capped ~= "" and ("\n\n" .. capped) or "")
    record.status = "completed"
    record.truncated = truncated or nil
    record.output = Tools.truncate_utf8(preview, 8192)
    return {
        ok = true,
        url = action.url,
        final_url = result.final_url or action.url,
        status = result.status,
        content_type = result.content_type,
        title = result.title or "",
        content = capped,
        truncated = truncated,
    }
end

return WebFetch
