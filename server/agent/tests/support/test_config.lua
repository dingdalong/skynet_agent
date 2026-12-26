local Scope = require("testkit.modules")
local loader = require("platform.config")
local schema = require("etc.cfg.schema")

local TestConfig = {}

local cached_base = nil

---@param target table
---@param patch table
local function deep_merge(target, patch)
    for key, value in pairs(patch) do
        if type(value) == "table" and type(target[key]) == "table" then
            deep_merge(target[key], value)
        else
            target[key] = type(value) == "table" and table.deep_copy(value) or value
        end
    end
end

---@return table
local function base_config()
    if cached_base then
        return cached_base
    end
    local scope = Scope.new({
        skynet = {
            getenv = function(key)
                if key == "thread" then return "8" end
                if key == "common_root" then return "../../common/" end
                if key == "start" then return "test" end
            end,
        },
        ["etc.cfg"] = false,
        ["etc.cfg.common"] = false,
    })
    local ok, built = pcall(function()
        local common = require("etc.cfg.common")
        return loader.build(common, { runtime = { debug_console_port = 18005 } }, schema)
    end)
    scope:restore()
    assert(ok, tostring(built))
    cached_base = built
    return cached_base
end

---基于真实 `etc.cfg.common` + `etc.cfg.schema` 构建完整测试配置，并按需覆写局部字段。
---@param overrides table?
---@return table
function TestConfig.build(overrides)
    local cfg = table.deep_copy(base_config())
    if type(overrides) == "table" then
        deep_merge(cfg, overrides)
    end
    return cfg
end

---@return fun(): fun(fn: function, ...): ...
function TestConfig.queue()
    return function()
        return function(fn, ...)
            return fn(...)
        end
    end
end

---@param prefix string?
---@return table
function TestConfig.crypt(prefix)
    local seq = 0
    local tag = type(prefix) == "string" and prefix or "k"
    return {
        randomkey = function()
            seq = seq + 1
            return string.format("%s%07x", tag, seq)
        end,
        hexencode = function(v)
            return tostring(v)
        end,
    }
end

return TestConfig
