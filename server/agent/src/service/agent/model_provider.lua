local url = require("agent.llm.openai.url")
local MAX_CONTEXT_WINDOW = 4000000
local DEFAULT_CONTEXT_WINDOW = 128000

---@class agent.ModelProvider
---@field base_url string
---@field api_key string
---@field models {id:string, name:string, image_input:boolean, context_window:integer}[]
---@field default_model_id string
---@field permission_model_id string
---@field revision string
local Provider = {}

local function normalized_context_window(value)
    if math.type(value) == "integer" and value > 0 and value <= MAX_CONTEXT_WINDOW then
        return value
    end
    return 0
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
        if ids[model.id] then return nil, "模型 ID 不能重复" end
        ids[model.id] = true
        models[#models + 1] = {
            id = model.id,
            name = model.name,
            image_input = model.image_input == true,
            context_window = context_window,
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

---协议视图只暴露模型 ID、显示名称、图片输入能力和上下文窗口。
function Provider.public(provider)
    local models = {}
    for _, model in ipairs(provider and provider.models or {}) do
        models[#models + 1] = {
            id = model.id,
            name = model.name,
            image_input = model.image_input == true,
            context_window = normalized_context_window(model.context_window),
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

function Provider.resolve(provider, id)
    local model = assert(find_model(provider, id), "模型不在可选清单中")
    local llm_cfg = require("etc.cfg").agent.llm
    local configured_window = normalized_context_window(model.context_window)
    local default_window = normalized_context_window(llm_cfg.default_context_window)
    if default_window == 0 then default_window = DEFAULT_CONTEXT_WINDOW end
    return {
        model = id,
        base_url = provider.base_url,
        api_key = provider.api_key,
        image_input = model.image_input == true,
        context_window = configured_window > 0 and configured_window or default_window,
        request_timeout_ticks = llm_cfg.request_timeout_ticks
    }
end

return Provider
