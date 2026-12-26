local TaskFiles = require("agent.task_files")

local MAX_TITLE_BYTES = 128
local MAX_PROMPT_BYTES = 20000

local MessageSubagent = {
    supports_parallel = true,
}

MessageSubagent.spec = {
    type = "function",
    name = "message_subagent",
    description =
        "向当前会话内已完成或已取消/意外中断但仍标记 resumable=true 的只读子智能体发送追问或断点续跑指令，"
        .. "沿用其原 task_id 并基于已保存的上下文快照继续分析（保留前序上下文前缀），"
        .. "产出新一轮报告 `.skynet-tasks/<session_id>/<task_id>-t<turn>.md`。"
        .. "运行中的子智能体不可并发重入；若子智能体不可追问/不可续跑，请改用 spawn_subagent 基于已有报告新派。",
    parameters = {
        type = "object",
        properties = {
            task_id = { type = "string" },
            prompt = { type = "string" },
            title = { type = "string" },
            reason = { type = "string" },
        },
        required = { "task_id", "prompt" },
        additionalProperties = false,
    },
}

function MessageSubagent.prepare(action)
    local args = action.args
    assert(TaskFiles.valid_task_id(args.task_id), "无效的任务标识")
    assert(type(args.prompt) == "string" and args.prompt:match("%S") and #args.prompt <= MAX_PROMPT_BYTES,
        "prompt 不能为空且不能超过 20000 字节")
    if args.title ~= nil then
        assert(type(args.title) == "string" and args.title:match("%S") and #args.title <= MAX_TITLE_BYTES,
            "title 不能为空且不能超过 128 字节")
    end
    action.needs_permission = false
end

function MessageSubagent.execute(action, runtime, run, record)
    local Subagent = require("agent.subagent")
    local result = Subagent.dispatch("message", action.args, runtime, run)
    if result.ok then
        record.status = "completed"
        record.output = string.format("已向子智能体 %s 发起第 %d 轮追问（报告：%s）",
            tostring(result.task_id), tonumber(result.turn_count) or 2, tostring(result.output_path))
    else
        record.status = "failed"
        record.error = result.error or "追问子智能体失败"
    end
    return result
end

return MessageSubagent
