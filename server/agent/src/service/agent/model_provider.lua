local url = require("agent.llm.openai.url")
local MAX_CONTEXT_WINDOW = 4000000
local REASONING_EFFORTS = { "low", "medium", "high", "xhigh", "max" }
local DEFAULT_REASONING_EFFORT = "medium"
local REASONING_EFFORT_RANK = {}
for index, effort in ipairs(REASONING_EFFORTS) do
    REASONING_EFFORT_RANK[effort] = index
end

---@class agent.ModelProvider
---@field base_url string
---@field api_key string
---@field models {id:string, name:string, image_input:boolean, context_window:integer, reasoning_efforts:string[]}[]
---@field default_model_id string
---@field permission_model_id string
---@field revision string
local Provider = {
    REASONING_EFFORTS = REASONING_EFFORTS,
    DEFAULT_REASONING_EFFORT = DEFAULT_REASONING_EFFORT,
}

local function copy_list(list)
    local out = {}
    for index = 1, #list do
        out[index] = list[index]
    end
    return out
end

local function normalize_reasoning_efforts(raw, default_if_nil)
    if raw == nil then
        return default_if_nil and copy_list(REASONING_EFFORTS) or {}, nil
    end
    if type(raw) ~= "table" then
        return nil, "模型的思考深度配置必须是列表"
    end
    local count = #raw
    local total_keys = 0
    for _ in pairs(raw) do
        total_keys = total_keys + 1
    end
    if total_keys ~= count then
        return nil, "模型的思考深度配置必须是列表"
    end
    local seen = {}
    for index = 1, count do
        local value = raw[index]
        if type(value) ~= "string" or not REASONING_EFFORT_RANK[value] then
            return nil, "模型的思考深度包含无效档位"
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

local function find_model(provider, id)
    for _, item in ipairs(provider and provider.models or {}) do
        if item.id == id then return item end
    end
    return nil
end

local function valid_text(value, limit)
    return type(value) == "string" and #value <= limit and utf8.len(value) and value:find("%S")
        and not value:find("%c") and not value:match("^%s") and not value:match("%s$")
end

local function base_url(value)
    if not valid_text(value, 2048) or value:find("[%s?#\\]") then return end
    local parsed = url.parse(value)
    if not parsed then return end
    local host = parsed.host:lower()
    if parsed.authority:sub(1, 1) == "[" then
        if not host:match("^[%x:%.]+$") or not host:find(":", 1, true) then return end
        host = "[" .. host .. "]"
    elseif not host:match("^[a-z0-9.%-]+$") then
        return
    end
    local default_port = parsed.scheme == "https" and 443 or 80
    local port = parsed.port ~= default_port and ":" .. parsed.port or ""
    return parsed.scheme .. "://" .. host .. port .. parsed.path:gsub("/+$", "")
end

function Provider.contains(provider, id)
    return find_model(provider, id) ~= nil
end

function Provider.is_valid_reasoning_effort(effort)
    return type(effort) == "string" and REASONING_EFFORT_RANK[effort] ~= nil
end

---@param provider agent.ModelProvider?
---@param id string?
---@return string[]
function Provider.model_reasoning_efforts(provider, id)
    local model = find_model(provider, id)
    if not model then return {} end
    local normalized = normalize_reasoning_efforts(model.reasoning_efforts, true)
    return normalized or {}
end

---@param provider agent.ModelProvider?
---@param id string?
---@param effort string?
---@return boolean
function Provider.supports_reasoning_effort(provider, id, effort)
    if not Provider.is_valid_reasoning_effort(effort) then return false end
    for _, item in ipairs(Provider.model_reasoning_efforts(provider, id)) do
        if item == effort then return true end
    end
    return false
end

---为指定模型对齐思考深度：不支持返回空串；支持原值直接保留；否则落到全局阶梯中最接近的受支持档位（等距取较低档）。
---@param provider agent.ModelProvider?
---@param id string?
---@param preferred string?
---@return string
function Provider.resolve_reasoning_effort(provider, id, preferred)
    local supported = Provider.model_reasoning_efforts(provider, id)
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
    local address = base_url(args.base_url)
    if not address then return nil, "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段" end
    local key = args.api_key or ""
    if key == "" then
        if not existing then return nil, "首次配置时请输入 API Key" end
        if existing.base_url ~= address then return nil, "服务地址已变更，请重新输入 API Key" end
        key = existing.api_key
    end
    if not valid_text(key, 4096) or key:find("%s") then return nil, "API Key 格式无效" end
    if type(args.models) ~= "table" or #args.models < 1 or #args.models > 32 then
        return nil, "请配置 1–32 个模型"
    end
    local models, ids = {}, {}
    for _, model in ipairs(args.models) do
        if not valid_text(model.id, 256) or not valid_text(model.name, 128) then
            return nil, "请输入有效的模型 ID 和显示名称（最多 256 和 128 字节）"
        end
        if model.image_input ~= nil and type(model.image_input) ~= "boolean" then
            return nil, "模型的支持图片输入配置必须是布尔值"
        end
        local context_window = model.context_window
        if context_window == nil then
            context_window = 0
        elseif math.type(context_window) ~= "integer" or context_window < 0 or context_window > MAX_CONTEXT_WINDOW then
            return nil, "模型的上下文窗口必须为 0 或 1–4000000 的整数"
        end
        local reasoning_efforts, effort_err = normalize_reasoning_efforts(model.reasoning_efforts, false)
        if not reasoning_efforts then
            return nil, effort_err
        end
        if ids[model.id] then return nil, "模型 ID 不能重复" end
        ids[model.id] = true
        models[#models + 1] = {
            id = model.id,
            name = model.name,
            image_input = model.image_input == true,
            context_window = context_window,
            reasoning_efforts = reasoning_efforts,
        }
    end
    if not ids[args.default_model_id] then return nil, "默认模型必须在清单中" end
    local permission = args.permission_model_id or ""
    if permission ~= "" and not ids[permission] then return nil, "权限判断模型必须在清单中" end
    return {
        base_url = address,
        api_key = key,
        models = models,
        default_model_id = args.default_model_id,
        permission_model_id = permission
    }
end

---协议视图只暴露模型 ID、显示名称、图片输入能力、上下文窗口与思考深度档位。
function Provider.public(provider)
    local models = {}
    for _, model in ipairs(provider and provider.models or {}) do
        local reasoning_efforts = normalize_reasoning_efforts(model.reasoning_efforts, true) or {}
        models[#models + 1] = {
            id = model.id,
            name = model.name,
            image_input = model.image_input == true,
            context_window = model.context_window or 0,
            reasoning_efforts = reasoning_efforts,
        }
    end
    return models
end

function Provider.admin_view(provider)
    if not provider then return { revision = "", api_key_configured = false, models = {} } end
    return {
        revision = provider.revision,
        base_url = provider.base_url,
        api_key_configured = true,
        models = Provider.public(provider),
        default_model_id = provider.default_model_id,
        permission_model_id = provider.permission_model_id
    }
end

---@param provider agent.ModelProvider
---@param id string
---@param reasoning_effort string|boolean|nil 传 false 表示权限/辅助请求不启用思考深度
function Provider.resolve(provider, id, reasoning_effort)
    local model = assert(find_model(provider, id), "模型不在可选清单中")
    local llm_cfg = require("etc.cfg").agent.llm
    local resolved_effort = ""
    if reasoning_effort ~= false then
        resolved_effort = Provider.resolve_reasoning_effort(provider, id, reasoning_effort)
    end
    return {
        model = id,
        base_url = provider.base_url,
        api_key = provider.api_key,
        image_input = model.image_input == true,
        context_window = (model.context_window and model.context_window > 0)
            and model.context_window or llm_cfg.default_context_window,
        reasoning_effort = resolved_effort,
        request_timeout_ticks = llm_cfg.request_timeout_ticks
    }
end

return Provider
