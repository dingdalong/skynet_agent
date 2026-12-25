local TaskFiles = require("agent.task_files")

local CancelTask = {
    supports_parallel = true,
}

CancelTask.spec = {
    type = "function",
    name = "cancel_task",
    description = "取消当前会话中正在运行的单个异步协作任务（子智能体或后台命令），立即释放其进程与并发资源，不影响其他正在运行的任务。",
    parameters = {
        type = "object",
        properties = {
            task_id = { type = "string" },
            reason = { type = "string" },
        },
        required = { "task_id" },
        additionalProperties = false,
    },
}

function CancelTask.prepare(action)
    assert(TaskFiles.valid_task_id(action.args.task_id), "无效的任务标识")
    action.needs_permission = false
end

function CancelTask.execute(action, _runtime, run, record)
    local scheduler = run and run.scheduler
    if not scheduler then
        record.status = "failed"
        record.error = "当前会话没有活跃的任务调度器"
        return { ok = false, error = record.error }
    end
    local ok, err = scheduler:cancel_task(action.args.task_id)
    if not ok then
        record.status = "failed"
        record.error = err or "取消任务失败"
        return { ok = false, error = record.error }
    end
    record.status = "completed"
    record.output = "已请求取消任务: " .. action.args.task_id
    return { ok = true, task_id = action.args.task_id, status = "cancelling" }
end

return CancelTask
