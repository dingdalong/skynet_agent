local url = require("agent.llm.openai.url")
local Registry = require("agent.llm.registry")

local MAX_CONTEXT_WINDOW = 4000000
local MAX_PROVIDERS = 16
local MAX_MODELS_PER_PROVIDER = 64
local MAX_TOTAL_MODELS = 128
local MIN_MAX_CONCURRENT_REQUESTS = 1
local MAX_MAX_CONCURRENT_REQUESTS = 100
local DEFAULT_MAX_CONCURRENT_REQUESTS = 10
local FETCH_MODELS_TIMEOUT_TICKS = 1000
local REASONING_EFFORTS = { "low", "medium", "high", "xhigh", "max" }
local DEFAULT_REASONING_EFFORT = "medium"
local REASONING_EFFORT_RANK = {}
for index, effort in ipairs(REASONING_EFFORTS) do
    REASONING_EFFORT_RANK[effort] = index
end

---@class agent.ProviderModel
---@field id string 远端原始模型 ID
---@field name string 显示名称
---@field image_input boolean
---@field context_window integer
---@field web_search boolean?

---@class agent.ModelProviderEntry
---@field id string 供应商唯一标识（仅含字母、数字、下划线与连字符）
---@field name string 供应商显示名称
---@field api_mode string API 模式标识（由 llm/registry 校验）
---@field base_url string 规范化基础地址
---@field api_key string 仅服务端保存的密钥
---@field reasoning_efforts string[] 供应商级思考深度档位（空列表表示不支持思考）
---@field models agent.ProviderModel[]

---@class agent.ModelProvider
---@field providers agent.ModelProviderEntry[]
---@field default_model_id string 全局默认模型键（<provider_id>/<remote_model_id>）
---@field permission_model_id string 全局权限判断模型键（空串表示跟随会话模型）
---@field subagent_model_id string 全局子智能体模型键（空串表示跟随会话模型）
---@field monitor_model_id string 全局任务监控模型键（空串表示跟随会话模型）
---@field monitor_reasoning_effort string 全局任务监控思考深度（空串表示关闭不思考）
---@field max_concurrent_requests integer 全 Agent 应用级 LLM 最大并发请求数（1–100）
---@field revision string
local Provider = {
    REASONING_EFFORTS = REASONING_EFFORTS,
    DEFAULT_REASONING_EFFORT = DEFAULT_REASONING_EFFORT,
    DEFAULT_MAX_CONCURRENT_REQUESTS = DEFAULT_MAX_CONCURRENT_REQUESTS,
    MIN_MAX_CONCURRENT_REQUESTS = MIN_MAX_CONCURRENT_REQUESTS,
    MAX_MAX_CONCURRENT_REQUESTS = MAX_MAX_CONCURRENT_REQUESTS,
    FETCH_MODELS_TIMEOUT_TICKS = FETCH_MODELS_TIMEOUT_TICKS,
}

---@return integer
local function default_max_concurrent_requests()
    local ok, cfg = pcall(require, "etc.cfg")
    local configured = ok and type(cfg) == "table"
        and type(cfg.agent) == "table"
        and type(cfg.agent.llm) == "table"
        and cfg.agent.llm.max_concurrent_requests or nil
    if math.type(configured) == "integer"
        and configured >= MIN_MAX_CONCURRENT_REQUESTS
        and configured <= MAX_MAX_CONCURRENT_REQUESTS then
        return configured
    end
    return DEFAULT_MAX_CONCURRENT_REQUESTS
end

---@param config agent.ModelProvider?
---@return integer
function Provider.effective_max_concurrent_requests(config)
    local raw = type(config) == "table" and config.max_concurrent_requests or nil
    if math.type(raw) == "integer"
        and raw >= MIN_MAX_CONCURRENT_REQUESTS
        and raw <= MAX_MAX_CONCURRENT_REQUESTS then
        return raw
    end
    return default_max_concurrent_requests()
end

local function copy_list(list)
    local out = {}
    for index = 1, #list do
        out[index] = list[index]
    end
    return out
end

local function is_sequence(tbl)
    if type(tbl) ~= "table" then return false end
    local count = #tbl
    local total = 0
    for _ in pairs(tbl) do
        total = total + 1
    end
    return total == count
end

local function normalize_reasoning_efforts(raw)
    if raw == nil then
        return {}, nil
    end
    if not is_sequence(raw) then
        return nil, "供应商的思考深度配置必须是列表"
    end
    local seen = {}
    for index = 1, #raw do
        local value = raw[index]
        if type(value) ~= "string" or not REASONING_EFFORT_RANK[value] then
            return nil, "供应商的思考深度包含无效档位"
        end
        seen[value] = true
    end
    local normalized = {}
    for _, effort in ipairs(REASONING_EFFORTS) do
        if seen[effort] then
            normalized[#normalized + 1] = effort
        end
    end
    return normalized, nil
end

local function valid_provider_id(value)
    return type(value) == "string" and #value >= 1 and #value <= 64 and value:match("^[a-zA-Z0-9_-]+$") ~= nil
end

local function valid_text(value, limit)
    return type(value) == "string" and #value <= limit and utf8.len(value) and value:find("%S")
        and not value:find("%c") and not value:match("^%s") and not value:match("%s$")
end

local function normalize_base_url(value)
    if not valid_text(value, 2048) or value:find("[%s?#\\]") then return nil end
    local parsed = url.parse(value)
    if not parsed then return nil end
    local host = parsed.host:lower()
    if parsed.authority:sub(1, 1) == "[" then
        if not host:match("^[%x:%.]+$") or not host:find(":", 1, true) then return nil end
        host = "[" .. host .. "]"
    elseif not host:match("^[a-z0-9.%-]+$") then
        return nil
    end
    local default_port = parsed.scheme == "https" and 443 or 80
    local port = parsed.port ~= default_port and ":" .. parsed.port or ""
    return parsed.scheme .. "://" .. host .. port .. parsed.path:gsub("/+$", "")
end

---@param provider_id string
---@param remote_model_id string
---@return string
function Provider.compose_model_id(provider_id, remote_model_id)
    return provider_id .. "/" .. remote_model_id
end

---@param composite_id any
---@return string? provider_id
---@return string? remote_model_id
function Provider.split_model_id(composite_id)
    if type(composite_id) ~= "string" or composite_id == "" then return nil, nil end
    local slash = composite_id:find("/", 1, true)
    if not slash or slash == 1 or slash == #composite_id then return nil, nil end
    return composite_id:sub(1, slash - 1), composite_id:sub(slash + 1)
end

---@param config agent.ModelProvider?
---@param composite_id string?
---@return agent.ModelProviderEntry?
---@return agent.ProviderModel?
local function find_model(config, composite_id)
    if type(config) ~= "table" or type(config.providers) ~= "table" then return nil, nil end
    local provider_id, remote_model_id = Provider.split_model_id(composite_id)
    if not provider_id or not remote_model_id then return nil, nil end
    for _, entry in ipairs(config.providers) do
        if entry.id == provider_id then
            for _, model in ipairs(entry.models or {}) do
                if model.id == remote_model_id then
                    return entry, model
                end
            end
            return nil, nil
        end
    end
    return nil, nil
end

local function index_existing_providers(existing)
    local by_id = {}
    if type(existing) ~= "table" or type(existing.providers) ~= "table" then return by_id end
    for _, entry in ipairs(existing.providers) do
        if type(entry) == "table" and type(entry.id) == "string" then
            by_id[entry.id] = entry
        end
    end
    return by_id
end

function Provider.contains(config, id)
    local entry = find_model(config, id)
    return entry ~= nil
end

function Provider.is_valid_reasoning_effort(effort)
    return type(effort) == "string" and REASONING_EFFORT_RANK[effort] ~= nil
end

---@param config agent.ModelProvider?
---@param id string?
---@return string[]
function Provider.model_reasoning_efforts(config, id)
    local entry = find_model(config, id)
    if not entry then return {} end
    local normalized = normalize_reasoning_efforts(entry.reasoning_efforts)
    return normalized or {}
end

---@param config agent.ModelProvider?
---@param id string?
---@param effort string?
---@return boolean
function Provider.supports_reasoning_effort(config, id, effort)
    if not Provider.is_valid_reasoning_effort(effort) then return false end
    for _, item in ipairs(Provider.model_reasoning_efforts(config, id)) do
        if item == effort then return true end
    end
    return false
end

---为指定模型对齐所属供应商的思考深度：不支持返回空串；支持原值直接保留；否则落到全局阶梯中最接近的受支持档位（等距取较低档）。
---@param config agent.ModelProvider?
---@param id string?
---@param preferred string?
---@return string
function Provider.resolve_reasoning_effort(config, id, preferred)
    local supported = Provider.model_reasoning_efforts(config, id)
    if #supported == 0 then return "" end
    local target_rank = REASONING_EFFORT_RANK[DEFAULT_REASONING_EFFORT]
    if Provider.is_valid_reasoning_effort(preferred) then
        for _, item in ipairs(supported) do
            if item == preferred then return preferred end
        end
        target_rank = REASONING_EFFORT_RANK[preferred]
    end
    local best = supported[1]
    local best_distance = math.abs(REASONING_EFFORT_RANK[best] - target_rank)
    for index = 2, #supported do
        local candidate = supported[index]
        local distance = math.abs(REASONING_EFFORT_RANK[candidate] - target_rank)
        if distance < best_distance then
            best = candidate
            best_distance = distance
        end
    end
    return best
end

---返回错误说明时不拼接输入值，避免密钥进入错误响应或日志。
function Provider.validate(args, existing)
    if type(args) ~= "table" or not is_sequence(args.providers)
        or #args.providers < 1 or #args.providers > MAX_PROVIDERS then
        return nil, string.format("请配置 1–%d 个模型供应商", MAX_PROVIDERS)
    end
    local existing_by_id = index_existing_providers(existing)
    local providers, provider_ids, composite_ids = {}, {}, {}
    local total_models = 0

    for _, raw in ipairs(args.providers) do
        if type(raw) ~= "table" then
            return nil, "供应商配置格式无效"
        end
        if not valid_provider_id(raw.id) then
            return nil, "供应商标识无效（仅允许 1–64 位字母、数字、下划线或连字符）"
        end
        if provider_ids[raw.id] then
            return nil, "供应商标识不能重复"
        end
        provider_ids[raw.id] = true

        if not valid_text(raw.name, 64) then
            return nil, "请输入有效的供应商名称（最多 64 字节，首尾不能有空格）"
        end
        local api_mode = raw.api_mode
        if not Registry.is_known(api_mode) then
            return nil, "请选择有效的 API 模式"
        end
        if not Registry.is_supported(api_mode) then
            return nil, "暂不支持该 API 模式"
        end

        local address = normalize_base_url(raw.base_url)
        if not address then
            return nil, "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段"
        end

        local prev = existing_by_id[raw.id]
        local key = raw.api_key or ""
        if key == "" then
            if not prev then
                return nil, "新增供应商时请输入 API Key"
            end
            if prev.base_url ~= address then
                return nil, "服务地址已变更，请重新输入 API Key"
            end
            key = prev.api_key
        end
        if not valid_text(key, 4096) or key:find("%s") then
            return nil, "API Key 格式无效"
        end

        local reasoning_efforts, effort_err = normalize_reasoning_efforts(raw.reasoning_efforts)
        if not reasoning_efforts then
            return nil, effort_err
        end

        if not is_sequence(raw.models) or #raw.models < 1 or #raw.models > MAX_MODELS_PER_PROVIDER then
            return nil, string.format("每个供应商请启用 1–%d 个模型", MAX_MODELS_PER_PROVIDER)
        end
        local models, local_ids = {}, {}
        for _, model in ipairs(raw.models) do
            if type(model) ~= "table" or not valid_text(model.id, 256) or not valid_text(model.name, 128) then
                return nil, "请输入有效的模型 ID 和显示名称（最多 256 和 128 字节）"
            end
            if model.image_input ~= nil and type(model.image_input) ~= "boolean" then
                return nil, "模型的支持图片输入配置必须是布尔值"
            end
            if model.web_search ~= nil and type(model.web_search) ~= "boolean" then
                return nil, "模型的官方联网搜索配置必须是布尔值"
            end
            local context_window = model.context_window
            if context_window == nil then
                context_window = 0
            elseif math.type(context_window) ~= "integer" or context_window < 0 or context_window > MAX_CONTEXT_WINDOW then
                return nil, "模型的上下文窗口必须为 0 或 1–4000000 的整数"
            end
            if local_ids[model.id] then
                return nil, "同一供应商下的模型 ID 不能重复"
            end
            local_ids[model.id] = true
            total_models = total_models + 1
            if total_models > MAX_TOTAL_MODELS then
                return nil, string.format("所有供应商启用的模型总数不能超过 %d 个", MAX_TOTAL_MODELS)
            end
            local composite = Provider.compose_model_id(raw.id, model.id)
            composite_ids[composite] = true
            models[#models + 1] = {
                id = model.id,
                name = model.name,
                image_input = model.image_input == true,
                context_window = context_window,
                web_search = model.web_search == true,
            }
        end

        providers[#providers + 1] = {
            id = raw.id,
            name = raw.name,
            api_mode = api_mode,
            base_url = address,
            api_key = key,
            reasoning_efforts = reasoning_efforts,
            models = models,
        }
    end

    if not composite_ids[args.default_model_id] then
        return nil, "默认模型必须在已启用的模型清单中"
    end
    local permission = args.permission_model_id or ""
    if permission ~= "" and not composite_ids[permission] then
        return nil, "权限判断模型必须在已启用的模型清单中"
    end
    local subagent = args.subagent_model_id or ""
    if subagent ~= "" and not composite_ids[subagent] then
        return nil, "子智能体模型必须在已启用的模型清单中"
    end
    local monitor = args.monitor_model_id or ""
    if monitor ~= "" and not composite_ids[monitor] then
        return nil, "任务监控模型必须在已启用的模型清单中"
    end
    local monitor_effort = args.monitor_reasoning_effort or ""
    if type(monitor_effort) ~= "string" then
        return nil, "无效的任务监控思考深度"
    end
    if monitor_effort ~= "" then
        if not Provider.is_valid_reasoning_effort(monitor_effort) then
            return nil, "无效的任务监控思考深度"
        end
        if monitor ~= "" and not Provider.supports_reasoning_effort({ providers = providers }, monitor, monitor_effort) then
            return nil, "所选任务监控模型不支持该思考深度"
        end
    end
    local max_concurrent = args.max_concurrent_requests
    if max_concurrent == nil or max_concurrent == 0 then
        max_concurrent = default_max_concurrent_requests()
    elseif math.type(max_concurrent) ~= "integer"
        or max_concurrent < MIN_MAX_CONCURRENT_REQUESTS
        or max_concurrent > MAX_MAX_CONCURRENT_REQUESTS then
        return nil, string.format("全局最大并发请求数必须为 %d–%d 的整数",
            MIN_MAX_CONCURRENT_REQUESTS, MAX_MAX_CONCURRENT_REQUESTS)
    end

    return {
        providers = providers,
        default_model_id = args.default_model_id,
        permission_model_id = permission,
        subagent_model_id = subagent,
        monitor_model_id = monitor,
        monitor_reasoning_effort = monitor_effort,
        max_concurrent_requests = max_concurrent,
    }
end

---只读拉取远端供应商模型列表（不落库、不暴露密钥）。
---@param args { provider_id?: string, api_mode?: string, base_url?: string, api_key?: string }
---@param existing agent.ModelProvider?
---@param timeout_ticks integer?
---@return table[]? models
---@return string? err_message
---@return boolean? is_invalid_param
function Provider.fetch_models(args, existing, timeout_ticks)
    if type(args) ~= "table" then
        return nil, "请求参数无效", true
    end
    local adapter, adapter_err = Registry.get_adapter(args.api_mode)
    if not adapter then
        return nil, adapter_err or "暂不支持该 API 模式", true
    end
    if type(adapter.list_models) ~= "function" then
        return nil, "当前 API 模式暂不支持获取模型列表", true
    end
    local address = normalize_base_url(args.base_url)
    if not address then
        return nil, "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段", true
    end
    local key = args.api_key or ""
    if key == "" then
        local existing_by_id = index_existing_providers(existing)
        local prev = type(args.provider_id) == "string" and existing_by_id[args.provider_id] or nil
        if not prev then
            return nil, "请先输入 API Key 再获取模型列表", true
        end
        if prev.base_url ~= address then
            return nil, "服务地址已变更，请重新输入 API Key 后再获取模型列表", true
        end
        key = prev.api_key
    end
    if not valid_text(key, 4096) or key:find("%s") then
        return nil, "API Key 格式无效", true
    end

    local models, fetch_err = adapter.list_models({
        base_url = address,
        api_key = key,
    }, timeout_ticks or FETCH_MODELS_TIMEOUT_TICKS)
    if not models then
        local msg = type(fetch_err) == "table" and fetch_err.message or tostring(fetch_err or "获取模型列表失败")
        -- 防御性清理：若上游错误文本意外回显密钥，立即脱敏。
        if key ~= "" and msg:find(key, 1, true) then
            msg = "获取模型列表失败，请检查服务地址与 API Key"
        end
        return nil, msg, false
    end
    return models, nil, false
end

---统计全部供应商下已启用的模型总数。
---@param config agent.ModelProvider?
---@return integer
function Provider.total_models(config)
    local total = 0
    for _, entry in ipairs(config and config.providers or {}) do
        total = total + #(entry.models or {})
    end
    return total
end

---面向对话用户的公开模型视图：自动带上供应商分组信息、原始模型 ID 与供应商级思考深度档位。
function Provider.public(config)
    local models = {}
    for _, entry in ipairs(config and config.providers or {}) do
        local reasoning_efforts = normalize_reasoning_efforts(entry.reasoning_efforts) or {}
        for _, model in ipairs(entry.models or {}) do
            models[#models + 1] = {
                id = Provider.compose_model_id(entry.id, model.id),
                name = model.name,
                image_input = model.image_input == true,
                context_window = model.context_window or 0,
                reasoning_efforts = copy_list(reasoning_efforts),
                provider_id = entry.id,
                provider_name = entry.name,
                model_id = model.id,
                web_search = model.web_search == true,
            }
        end
    end
    return models
end

---面向管理员的模型服务视图：返回各供应商及受支持 API 模式清单，绝不回显 API Key 明文。
function Provider.admin_view(config)
    local supported_api_modes = Registry.supported_modes()
    if not config then
        return {
            revision = "",
            providers = {},
            default_model_id = "",
            permission_model_id = "",
            subagent_model_id = "",
            monitor_model_id = "",
            monitor_reasoning_effort = "",
            max_concurrent_requests = default_max_concurrent_requests(),
            supported_api_modes = supported_api_modes,
        }
    end
    local providers = {}
    for _, entry in ipairs(config.providers or {}) do
        local reasoning_efforts = normalize_reasoning_efforts(entry.reasoning_efforts) or {}
        local models = {}
        for _, model in ipairs(entry.models or {}) do
            models[#models + 1] = {
                id = model.id,
                name = model.name,
                image_input = model.image_input == true,
                context_window = model.context_window or 0,
                web_search = model.web_search == true,
            }
        end
        providers[#providers + 1] = {
            id = entry.id,
            name = entry.name,
            api_mode = entry.api_mode,
            base_url = entry.base_url,
            api_key_configured = true,
            reasoning_efforts = reasoning_efforts,
            models = models,
        }
    end
    return {
        revision = config.revision,
        providers = providers,
        default_model_id = config.default_model_id,
        permission_model_id = config.permission_model_id,
        subagent_model_id = config.subagent_model_id or "",
        monitor_model_id = config.monitor_model_id or "",
        monitor_reasoning_effort = config.monitor_reasoning_effort or "",
        max_concurrent_requests = Provider.effective_max_concurrent_requests(config),
        supported_api_modes = supported_api_modes,
    }
end

---@param config agent.ModelProvider
---@param composite_id string
---@param reasoning_effort string|boolean|nil 传 false 表示权限/辅助请求不启用思考深度
function Provider.resolve(config, composite_id, reasoning_effort)
    local entry, model = find_model(config, composite_id)
    assert(entry and model, "模型不在可选清单中")
    local llm_cfg = require("etc.cfg").agent.llm
    local resolved_effort = ""
    if reasoning_effort ~= false then
        resolved_effort = Provider.resolve_reasoning_effort(config, composite_id, reasoning_effort)
    end
    return {
        api_mode = entry.api_mode,
        model = model.id,
        base_url = entry.base_url,
        api_key = entry.api_key,
        image_input = model.image_input == true,
        web_search = model.web_search == true,
        context_window = (model.context_window and model.context_window > 0)
            and model.context_window or llm_cfg.default_context_window,
        reasoning_effort = resolved_effort,
        request_timeout_ticks = llm_cfg.request_timeout_ticks,
        stream_idle_timeout_ms = llm_cfg.stream_idle_timeout_ms,
    }
end

return Provider
