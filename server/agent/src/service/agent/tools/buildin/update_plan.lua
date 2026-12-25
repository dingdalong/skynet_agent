local UpdatePlan = {}

local MIN_STEPS = 1
local MAX_STEPS = 12
local MAX_TITLE_BYTES = 200

local VALID_STATUS = {
    pending = true,
    in_progress = true,
    done = true,
    skipped = true,
}

UpdatePlan.supports_parallel = false
-- 仅更新纯展示进度清单、无工作区副作用，参数小错交回模型修正，不阻断同轮后续其他工具执行。
UpdatePlan.abort_batch_on_error = false

UpdatePlan.spec = {
    type = "function",
    name = "update_plan",
    description =
        "在多步骤复杂任务中更新并向用户展示当前任务计划进度清单（1–12 步）。"
        .. "每次提交完整的有序步骤列表，每步包含简短中文或与用户一致语言的 title 与 status（pending/in_progress/done/skipped）。"
        .. "仅在需要 3 步以上的复杂任务中使用，简单问答或单步修改无需调用。",
    parameters = {
        type = "object",
        properties = {
            steps = {
                type = "array",
                items = {
                    type = "object",
                    properties = {
                        title = { type = "string" },
                        status = {
                            type = "string",
                            enum = { "pending", "in_progress", "done", "skipped" },
                        },
                    },
                    required = { "title", "status" },
                    additionalProperties = false,
                },
            },
        },
        required = { "steps" },
        additionalProperties = false,
    },
}

---@param raw_steps any
---@return { title: string, status: string }[]
function UpdatePlan.normalize_steps(raw_steps)
    assert(type(raw_steps) == "table" and #raw_steps >= MIN_STEPS and #raw_steps <= MAX_STEPS,
        "任务计划需包含 1–12 个步骤")
    local normalized = {}
    for index = 1, #raw_steps do
        local item = raw_steps[index]
        assert(type(item) == "table", "计划步骤格式无效")
        assert(type(item.title) == "string" and utf8.len(item.title) and not item.title:find("%z"),
            "步骤标题必须为有效 UTF-8 文本")
        local title = item.title:match("^%s*(.-)%s*$") or ""
        assert(title ~= "" and not title:find("%c") and #title <= MAX_TITLE_BYTES,
            "步骤标题不能为空、不能含控制字符且不超过 200 字节")
        assert(type(item.status) == "string" and VALID_STATUS[item.status],
            "步骤状态必须是 pending/in_progress/done/skipped 之一")
        normalized[index] = {
            title = title,
            status = item.status,
        }
    end
    return normalized
end

function UpdatePlan.prepare(action)
    action.steps = UpdatePlan.normalize_steps(action.args.steps)
    action.cwd = action.workspace
    action.needs_permission = false
end

function UpdatePlan.execute(action, _, run, record)
    if run.cancelled then
        record.status = "cancelled"
        record.error = "任务已停止"
        return { ok = false, error = record.error }
    end
    local steps = action.steps
    if run.owner and type(run.owner.set_plan) == "function" then
        run.owner:set_plan(run, steps)
    end
    local done_count, in_progress_count, skipped_count = 0, 0, 0
    for _, step in ipairs(steps) do
        if step.status == "done" then
            done_count = done_count + 1
        elseif step.status == "in_progress" then
            in_progress_count = in_progress_count + 1
        elseif step.status == "skipped" then
            skipped_count = skipped_count + 1
        end
    end
    record.status = "completed"
    record.error = nil
    record.output = string.format("已更新计划（共 %d 步，已完成 %d 步，进行中 %d 步）",
        #steps, done_count, in_progress_count)
    return {
        ok = true,
        total = #steps,
        done = done_count,
        in_progress = in_progress_count,
        skipped = skipped_count,
    }
end

return UpdatePlan
