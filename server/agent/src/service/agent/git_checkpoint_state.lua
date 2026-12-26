---影子 Git 检查点运行期锁与 GC 计数独立存储模块（不参与热修，保障业务模块热修时不拆锁、不丢计数）。

---@class agent.GitCheckpointState
---@field repo_locks table<string, function>
---@field prune_gc_counters table<string, integer>
local state = {
    repo_locks = setmetatable({}, { __mode = "v" }),
    prune_gc_counters = {},
}

return state
