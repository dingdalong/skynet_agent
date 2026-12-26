---任务监控运行期状态独立存储模块（不参与热修，避免业务模块热修时重置计数或触发数据字段冲突）。

---@class agent.MonitorState
---@field next_seq integer
---@field active_handles table<string, agent.monitor.Handle>
---@field active_count integer
---@field in_flight_count integer
local state = {
    next_seq = 0,
    active_handles = {},
    active_count = 0,
    in_flight_count = 0,
}

return state
