local M = {
    DEFAULT = "native",
}

local VALID_KERNELS = {
    native = true,
    agy = true,
    codex = true,
}

local KERNEL_ORDER = { "native", "agy", "codex" }

local KERNEL_NAMES = {
    native = "内置引擎",
    agy = "Antigravity (Neon)",
    codex = "Codex (GPT)",
}

local CAPABILITIES = {
    native = {
        supports_steer = true,
        supports_fork = true,
        supports_rewind = true,
        supports_ask_user = true,
        supports_structured_output = true,
        supports_image_input = true,
        supports_model_switch = true,
    },
    agy = {
        supports_steer = false,
        supports_fork = false,
        supports_rewind = false,
        supports_ask_user = false,
        supports_structured_output = true,
        supports_image_input = true,
        supports_model_switch = true,
    },
    codex = {
        supports_steer = true,
        supports_fork = false,
        supports_rewind = false,
        supports_ask_user = false,
        supports_structured_output = true,
        supports_image_input = true,
        supports_model_switch = true,
    },
}

---@param kernel_type any
---@return boolean
function M.is_valid(kernel_type)
    return type(kernel_type) == "string" and VALID_KERNELS[kernel_type] == true
end

---归一化内核标识：仅当省略（nil 或空串）时回落默认 "native"；非法值直接抛错（fail-closed）。
---@param kernel_type any
---@return "native"|"agy"|"codex"
function M.normalize(kernel_type)
    if kernel_type == nil or kernel_type == "" then
        return M.DEFAULT
    end
    assert(M.is_valid(kernel_type), "不支持的 Agent 内核类型: " .. tostring(kernel_type))
    return kernel_type
end

---@param kernel_type string?
---@return table
function M.capabilities(kernel_type)
    local normalized = M.normalize(kernel_type)
    return table.copy(CAPABILITIES[normalized])
end

---@param kernel_type string?
---@return string
function M.display_name(kernel_type)
    local normalized = M.normalize(kernel_type)
    return KERNEL_NAMES[normalized] or normalized
end

---@return string[]
function M.list()
    return table.copy(KERNEL_ORDER)
end

---@param kernel_type string?
---@param opts table?
---@return table
function M.create(kernel_type, opts)
    local normalized = M.normalize(kernel_type)
    local mod_name = "agent.kernel." .. normalized
    local ok, mod = pcall(require, mod_name)
    assert(ok and type(mod) == "table" and type(mod.new) == "function",
        "Agent 内核驱动不可用: " .. normalized)
    return mod:new(opts)
end

return M
