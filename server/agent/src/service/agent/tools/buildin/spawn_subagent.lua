local MAX_TITLE_BYTES = 128
local MAX_PROMPT_BYTES = 20000

local SpawnSubagent = {
    supports_parallel = true,
}

SpawnSubagent.spec = {
    type = "function",
    name = "spawn_subagent",
    description =
        "异步派发一个只读调研子智能体在后台独立分析代码、文档、项目图片或测试日志，并将完整报告写入 `.skynet-tasks/<session_id>/<task_id>-t1.md`（上限 256 KiB）。"
        .. "本工具免权限审查且支持同轮并发派发多个子智能体；子智能体不可改文件、不可跑命令也不可嵌套派发。"
        .. "派发后立刻返回 task_id 与报告路径；完成后会自动唤醒主对话，也可配合 wait_tasks 攒齐多个结果。",
    parameters = {
        type = "object",
        properties = {
            title = { type = "string" },
            prompt = { type = "string" },
            reason = { type = "string" },
        },
        required = { "title", "prompt" },
        additionalProperties = false,
    },
}

function SpawnSubagent.prepare(action)
    local args = action.args
    assert(type(args.title) == "string" and args.title:match("%S") and #args.title <= MAX_TITLE_BYTES,
        "title 不能为空且不能超过 128 字节")
    assert(type(args.prompt) == "string" and args.prompt:match("%S") and #args.prompt <= MAX_PROMPT_BYTES,
        "prompt 不能为空且不能超过 20000 字节")
    action.needs_permission = false
end

function SpawnSubagent.execute(action, runtime, run, record)
    local Subagent = require("agent.subagent")
    local result = Subagent.dispatch("spawn", action.args, runtime, run)
    if result.ok then
        record.status = "completed"
        record.output = string.format("已派发只读子智能体 %s（报告：%s）",
            tostring(result.task_id), tostring(result.output_path))
    else
        record.status = "failed"
        record.error = result.error or "派发子智能体失败"
    end
    return result
end

return SpawnSubagent
