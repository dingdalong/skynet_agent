local DEFAULT_API_MODE = "openai_responses"

---@class agent.llm.ApiModeSpec
---@field id string
---@field label string
---@field implemented boolean
---@field adapter_module string?
---@field default_reasoning_efforts string[]
---@field url_hint string

local MODES = {
    {
        id = "openai_responses",
        label = "OpenAI Responses",
        implemented = true,
        adapter_module = "agent.llm.adapters.openai_responses",
        default_reasoning_efforts = { "low", "medium", "high", "xhigh", "max" },
        url_hint = "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
    },
    {
        id = "openai_chat",
        label = "OpenAI Chat Completions",
        implemented = false,
        default_reasoning_efforts = { "low", "medium", "high" },
        url_hint = "支持 Chat Completions API 的基础地址。",
    },
    {
        id = "anthropic",
        label = "Anthropic Claude",
        implemented = false,
        default_reasoning_efforts = { "low", "medium", "high", "max" },
        url_hint = "Anthropic Messages API 基础地址。",
    },
    {
        id = "gemini",
        label = "Google Gemini",
        implemented = false,
        default_reasoning_efforts = { "low", "medium", "high" },
        url_hint = "Google Gemini API 基础地址。",
    },
}

local MODE_BY_ID = {}
for _, mode in ipairs(MODES) do
    MODE_BY_ID[mode.id] = mode
end

local function copy_list(list)
    local out = {}
    for index = 1, #list do
        out[index] = list[index]
    end
    return out
end

local Registry = {
    DEFAULT_API_MODE = DEFAULT_API_MODE,
}

---@param api_mode any
---@return boolean
function Registry.is_known(api_mode)
    return type(api_mode) == "string" and MODE_BY_ID[api_mode] ~= nil
end

---@param api_mode any
---@return boolean
function Registry.is_supported(api_mode)
    local mode = type(api_mode) == "string" and MODE_BY_ID[api_mode] or nil
    return mode ~= nil and mode.implemented == true
end

---@param api_mode any
---@return table?
function Registry.get(api_mode)
    local mode = type(api_mode) == "string" and MODE_BY_ID[api_mode] or nil
    if not mode then return nil end
    return {
        id = mode.id,
        label = mode.label,
        implemented = mode.implemented == true,
        default_reasoning_efforts = copy_list(mode.default_reasoning_efforts),
        url_hint = mode.url_hint,
    }
end

---仅返回当前服务端已实现可用的 API 模式，用于管理页下拉选择与保存校验。
---@return { id: string, label: string, default_reasoning_efforts: string[], url_hint: string }[]
function Registry.supported_modes()
    local out = {}
    for _, mode in ipairs(MODES) do
        if mode.implemented then
            out[#out + 1] = {
                id = mode.id,
                label = mode.label,
                default_reasoning_efforts = copy_list(mode.default_reasoning_efforts),
                url_hint = mode.url_hint,
            }
        end
    end
    return out
end

---@param api_mode any
---@return table? adapter
---@return string? err
function Registry.get_adapter(api_mode)
    local mode = type(api_mode) == "string" and MODE_BY_ID[api_mode] or nil
    if not mode then
        return nil, "未知的 API 模式"
    end
    if not mode.implemented or not mode.adapter_module then
        return nil, "暂不支持该 API 模式"
    end
    return require(mode.adapter_module), nil
end

return Registry
