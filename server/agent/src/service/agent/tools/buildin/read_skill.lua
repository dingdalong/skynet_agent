local ReadSkill = {}

ReadSkill.supports_parallel = true

ReadSkill.spec = {
    type = "function",
    name = "read_skill",
    description =
        "按名称读取当前会话可用的纯文本技能（平台内置只读规范、个人自定义技能或项目级 .agents/skills/*/SKILL.md）正文，免权限审查且支持并发调用。"
        .. "技能名称必须来自系统上下文中的技能清单。",
    parameters = {
        type = "object",
        properties = {
            name = { type = "string" },
        },
        required = { "name" },
        additionalProperties = false,
    },
}

function ReadSkill.prepare(action)
    local name = action.args.name
    assert(type(name) == "string" and #name >= 1 and #name <= 64 and name:match("^[a-z0-9][a-z0-9%-]*$"),
        "技能名称无效")
    action.cwd = action.workspace
    action.needs_permission = false
end

function ReadSkill.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local name = action.args.name
    local registry = runtime and runtime.skill_registry
    local entry = type(registry) == "table" and type(registry.by_name) == "table" and registry.by_name[name] or nil
    if not entry then
        local available = {}
        if type(registry) == "table" and type(registry.list) == "table" then
            for _, item in ipairs(registry.list) do
                available[#available + 1] = item.name
            end
        end
        local message = "未找到技能: " .. name
        record.status = "failed"
        record.error = message
        return {
            ok = false,
            error = message,
            available = available,
        }
    end
    record.output = entry.content
    record.truncated = false
    record.error = nil
    record.status = "completed"
    return {
        ok = true,
        name = entry.name,
        source = entry.source or "builtin",
        description = entry.description,
        content = entry.content,
    }
end

return ReadSkill
