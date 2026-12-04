local Runtime = {}

---@alias agent.ToolRuntime agent.tools.runtime.Server

---创建服务端云端工作区工具执行器。
---@param options agent.Options
---@return agent.ToolRuntime
function Runtime.new(options)
    return require("agent.tools.runtime.server"):new(options)
end

return Runtime
