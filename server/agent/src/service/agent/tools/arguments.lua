local Arguments = {}
local scalar_types = { string = true, boolean = true, number = true, integer = true }

local function number(args, name, default, minimum, maximum)
    local value = args[name] == nil and default or args[name]
    assert(type(value) == "number" and value % 1 == 0 and value >= minimum and value <= maximum,
        "参数 " .. name .. " 必须为 " .. minimum .. " 到 " .. maximum .. " 的整数")
    return value
end

local function is_sequence(value)
    if type(value) ~= "table" then return false end
    local count = 0
    for key in pairs(value) do
        count = count + 1
        if math.type(key) ~= "integer" or key < 1 or key > #value then
            return false
        end
    end
    return count == #value
end

local function check_required_list(required, properties, label)
    if required == nil then return end
    assert(type(required) == "table", "工具必填参数声明无效: " .. label)
    assert(#required > 0, "工具无必填参数时请省略 required，避免 cjson 编码为空对象 {}: " .. label)
    local count = 0
    for index, name in pairs(required) do
        count = count + 1
        assert(math.type(index) == "integer" and index >= 1 and index <= #required
            and properties[name], "工具必填参数无效: " .. label .. " " .. tostring(name))
    end
    assert(count == #required, "工具必填参数列表不连续: " .. label)
end

local function check_schema(schema, label, depth)
    assert(depth <= 8, "工具参数嵌套过深: " .. label)
    assert(type(schema) == "table" and type(schema.type) == "string", "工具参数声明无效: " .. label)
    if scalar_types[schema.type] then
        if schema.enum ~= nil then
            assert(type(schema.enum) == "table" and #schema.enum > 0, "工具参数枚举无效: " .. label)
        end
        return
    end
    if schema.type == "array" then
        assert(type(schema.items) == "table", "工具数组参数缺少 items 声明: " .. label)
        check_schema(schema.items, label .. "[]", depth + 1)
        return
    end
    if schema.type == "object" then
        assert(type(schema.properties) == "table", "工具对象参数缺少 properties 声明: " .. label)
        for name, property in pairs(schema.properties) do
            assert(type(name) == "string", "工具对象属性名无效: " .. label)
            check_schema(property, label .. "." .. name, depth + 1)
        end
        check_required_list(schema.required, schema.properties, label)
        return
    end
    error("工具参数类型无效: " .. label .. " " .. tostring(schema.type), 0)
end

local function validate_value(value, schema, label)
    if scalar_types[schema.type] then
        assert(type(value) == (schema.type == "integer" and "number" or schema.type), "参数类型无效: " .. label)
        if schema.type == "integer" then assert(value % 1 == 0, "参数必须为整数: " .. label) end
        if type(value) == "string" then assert(not value:find("%z"), "参数不能包含 NUL") end
        if type(schema.enum) == "table" then
            local matched = false
            for _, allowed in ipairs(schema.enum) do
                if allowed == value then
                    matched = true
                    break
                end
            end
            assert(matched, "参数值不在允许范围内: " .. label)
        end
        return
    end
    if schema.type == "array" then
        assert(is_sequence(value), "参数必须为数组: " .. label)
        for index = 1, #value do
            validate_value(value[index], schema.items, label .. "[" .. index .. "]")
        end
        return
    end
    if schema.type == "object" then
        assert(type(value) == "table", "参数必须为对象: " .. label)
        local properties = schema.properties or {}
        for key, item in pairs(value) do
            local property = properties[key]
            assert(property, "未知工具参数: " .. label .. "." .. tostring(key))
            validate_value(item, property, label .. "." .. tostring(key))
        end
        for _, key in ipairs(schema.required or {}) do
            assert(value[key] ~= nil, "缺少工具参数: " .. label .. "." .. tostring(key))
        end
    end
end

---在注册时核对模型描述，避免给模型提供无法执行的工具。
function Arguments.check_spec(spec, path)
    assert(type(spec) == "table" and spec.type == "function" and type(spec.name) == "string"
        and spec.name:match("%S") and type(spec.description) == "string" and spec.description:match("%S"),
        "工具描述无效: " .. path)
    local params = spec.parameters
    assert(type(params) == "table" and params.type == "object" and type(params.properties) == "table",
        "工具参数声明无效: " .. path)
    for name, property in pairs(params.properties) do
        assert(type(name) == "string", "工具参数名无效: " .. path)
        check_schema(property, path .. " " .. name, 1)
    end
    check_required_list(params.required, params.properties, path)
end

---@param tool table 已登记的工具模块
function Arguments.prepare(tool, args, root, config)
    assert(type(args) == "table", "工具参数必须是 JSON 对象")
    local spec = tool.spec
    for key, value in pairs(args) do
        local property = spec.parameters.properties[key]
        assert(property, "未知工具参数: " .. tostring(key))
        validate_value(value, property, tostring(key))
    end
    for _, key in ipairs(spec.parameters.required or {}) do assert(args[key] ~= nil, "缺少工具参数: " .. key) end
    local action = { name = spec.name, args = args, workspace = root }
    if type(args.reason) == "string" then
        local trimmed = args.reason:match("^%s*(.-)%s*$")
        if trimmed ~= "" then action.reason = trimmed end
    end
    if spec.parameters.properties.max_output_tokens then
        action.max_tokens = number(args, "max_output_tokens", 4000, 1, 16384)
    end
    if spec.parameters.properties.timeout_ms then
        local max_timeout = config.timeout_ms
        if type(tool.max_timeout_ms) == "function" then
            max_timeout = tool.max_timeout_ms(args, config) or max_timeout
        end
        action.timeout = number(args, "timeout_ms", config.timeout_ms, 1, max_timeout)
    end
    return action
end

return Arguments
