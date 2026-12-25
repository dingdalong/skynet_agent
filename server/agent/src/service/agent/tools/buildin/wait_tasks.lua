local TaskFiles = require("agent.task_files")

local WaitTasks = {
    supports_parallel = false,
    abort_batch_on_error = false,
}

WaitTasks.spec = {
    type = "function",
    name = "wait_tasks",
    description =
        "在当前工具步骤原地挂起等待异步协作任务完成或做定时等待（挂起期间零 Token 消耗、不额外发起主模型请求）。"
        .. "默认直接回复用户即可在任一任务完成时立即唤醒；仅当你希望攒齐多个任务结果一次性处理、等待特定任务集合或定时等待若干秒后再检查时调用本工具。"
        .. "等待期间若用户插话或停止任务会立即提前返回并带走已到达事件；若当前无匹配运行中任务且未传 delay_seconds 则立即同步返回。",
    parameters = {
        type = "object",
        properties = {
            task_ids = {
                type = "array",
                items = { type = "string" },
            },
            mode = {
                type = "string",
                enum = { "all", "any" },
            },
            delay_seconds = {
                type = "integer",
            },
            reason = {
                type = "string",
            },
        },
        required = {},
        additionalProperties = false,
    },
}

function WaitTasks.prepare(action)
    local args = action.args
    if args.delay_seconds ~= nil then
        assert(math.type(args.delay_seconds) == "integer" and args.delay_seconds >= 1 and args.delay_seconds <= 600,
            "delay_seconds 必须为 1–600 的整数")
    end
    if args.task_ids ~= nil then
        assert(#args.task_ids <= 20, "task_ids 数量不能超过 20 个")
        for _, id in ipairs(args.task_ids) do
            assert(TaskFiles.valid_task_id(id), "task_ids 包含无效的任务标识: " .. tostring(id))
        end
    end
    action.needs_permission = false
end

function WaitTasks.execute(action, _runtime, run, record)
    local scheduler = run and run.scheduler
    if not scheduler then
        record.status = "completed"
        record.output = "当前没有运行中的异步任务"
        return { ok = true, reason = "no_active_tasks", events = {}, still_running = {} }
    end
    local result = scheduler:wait_tasks(action.args)
    if result.ok == false then
        record.status = result.reason == "cancelled" and "cancelled" or "failed"
    else
        record.status = "completed"
    end
    local event_count = type(result.events) == "table" and #result.events or 0
    local running_count = type(result.still_running) == "table" and #result.still_running or 0
    record.output = string.format("等待结束（%s）：收到 %d 条结果，仍有 %d 个任务运行中",
        tostring(result.reason or "completed"), event_count, running_count)
    return result
end

return WaitTasks
