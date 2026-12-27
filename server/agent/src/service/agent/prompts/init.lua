local Prompts = {}

---@class agent.PromptTemplates
---@field base string
---@field tools string
---@field permissions string
---@field permission_judge string
---@field compaction string?
---@field ai_review string?
---@field title_summary string?
---@field subagent string?
---@field task_monitor string?

---@class agent.PromptFacts
---@field workspace string
---@field tools table[]
---@field skills agent.SkillRegistry?
---@field permission agent.PermissionConfig?
---@field tool_config agent.ToolConfig?
---@field prompt_mode "main"|"subagent"|nil

---@param templates agent.PromptTemplates
---@param name string
---@return string
local function template(templates, name)
    assert(type(templates) == "table", "提示词模板必须是 table")
    local text = templates[name]
    assert(type(text) == "string" and text:match("%S"), "提示词模板不能为空: " .. name)
    return text
end

---@return agent.PromptTemplates
function Prompts.load_templates()
    local templates = {}
    for _, name in ipairs({
        "base", "tools", "permissions", "permission_judge", "compaction", "ai_review", "title_summary", "subagent",
        "task_monitor", "workflow_commander",
    }) do
        local path = "src/service/agent/prompts/templates/" .. name .. ".md"
        local file, open_error = io.open(path, "rb")
        assert(file, "无法读取提示词模板 " .. path .. ": " .. tostring(open_error))
        local text, read_error = file:read("a")
        local closed, close_error = file:close()
        assert(text and not read_error, "无法读取提示词模板 " .. path .. ": " .. tostring(read_error))
        assert(closed, "无法关闭提示词模板 " .. path .. ": " .. tostring(close_error))
        assert(utf8.len(text) and not text:find("%z"), "提示词模板必须是 UTF-8 文本: " .. path)
        assert(text:match("%S"), "提示词模板不能为空: " .. path)
        templates[name] = text
    end
    return templates
end

---@param templates agent.PromptTemplates
---@param facts agent.PromptFacts?
---@return llm.Message[]
function Prompts.initial_messages(templates, facts)
    if facts and facts.prompt_mode == "workflow_commander" then
        local messages = { { role = "system", source = "app", content = template(templates, "workflow_commander") } }
        if facts.skills then
            local summary = require("agent.skills").format_summary(facts.skills)
            if summary then
                messages[#messages + 1] = { role = "developer", source = "app", content = summary }
            end
        end
        local names = {}
        for _, spec in ipairs(facts.tools or {}) do names[#names + 1] = spec.name end
        local environment = {
            "<environment_context>",
            "工作目录: " .. tostring(facts.workspace or "/workspace"),
            "操作系统: linux",
            "模式: 工作台规划指挥官（严格只读工作区 + 变更提案白名单，不可直接修改代码或执行命令）",
            "可用工具: " .. (#names > 0 and table.concat(names, ", ") or "无"),
            "</environment_context>",
        }
        messages[#messages + 1] = { role = "developer", source = "app", content = table.concat(environment, "\n") }
        return messages
    end

    if facts and facts.prompt_mode == "subagent" then
        local messages = { { role = "system", source = "app", content = template(templates, "subagent") } }
        if facts.skills then
            local summary = require("agent.skills").format_summary(facts.skills)
            if summary then
                messages[#messages + 1] = { role = "developer", source = "app", content = summary }
            end
        end
        local names = {}
        for _, spec in ipairs(facts.tools or {}) do names[#names + 1] = spec.name end
        local environment = {
            "<environment_context>",
            "工作目录: " .. tostring(facts.workspace or "/workspace"),
            "操作系统: linux",
            "模式: 只读子智能体（不可修改文件或运行命令）",
            "可用工具: " .. (#names > 0 and table.concat(names, ", ") or "无"),
            "</environment_context>",
        }
        messages[#messages + 1] = { role = "developer", source = "app", content = table.concat(environment, "\n") }
        return messages
    end

    local messages = { { role = "system", source = "app", content = template(templates, "base") } }
    if not facts then return messages end

    local names = {}
    for _, spec in ipairs(facts.tools) do names[#names + 1] = spec.name end
    if #names > 0 then
        messages[#messages + 1] = { role = "developer", source = "app", content = template(templates, "tools") }
        messages[#messages + 1] = {
            role = "developer", source = "app", content = template(templates, "permissions"),
        }
    end
    if facts.skills then
        local summary = require("agent.skills").format_summary(facts.skills)
        if summary then
            messages[#messages + 1] = { role = "developer", source = "app", content = summary }
        end
    end
    local environment = { "<environment_context>", "工作目录: " .. facts.workspace,
        "操作系统: linux", "可用工具: " .. (#names > 0 and table.concat(names, ", ") or "无") }
    if #names > 0 then
        environment[#environment + 1] = "Shell: /bin/bash --noprofile --norc"
        environment[#environment + 1] = "默认执行范围: 项目隔离容器（只读根文件系统，仅 /workspace 与 /tmp 可写，TCP 出口受白名单限制）"
        local config = facts.tool_config or {}
        if config.timeout_ms then
            environment[#environment + 1] = "单个命令最长执行毫秒: " .. config.timeout_ms
        end
        if config.max_processes then
            environment[#environment + 1] = "会话进程数量上限: " .. config.max_processes
        end
        if config.max_output_bytes then
            environment[#environment + 1] = "进程输出字节上限: " .. config.max_output_bytes
        end
    end
    environment[#environment + 1] = "</environment_context>"
    messages[#messages + 1] = { role = "developer", source = "app", content = table.concat(environment, "\n") }
    return messages
end

---@param templates agent.PromptTemplates
---@param evidence string
---@return llm.Message[]
function Prompts.permission_messages(templates, evidence)
    assert(type(evidence) == "string", "权限判断证据必须是字符串")
    return {
        { role = "system", source = "app", content = template(templates, "permission_judge") },
        { role = "user",   source = "app", content = evidence },
    }
end

---@param templates agent.PromptTemplates
---@return string
function Prompts.compaction_prompt(templates)
    return template(templates, "compaction")
end

---@param templates agent.PromptTemplates
---@param evidence string
---@return llm.Message[]
function Prompts.ai_review_messages(templates, evidence)
    assert(type(evidence) == "string", "AI 审查证据必须是字符串")
    return {
        { role = "system", source = "app", content = template(templates, "ai_review") },
        { role = "user",   source = "app", content = evidence },
    }
end

---@param templates agent.PromptTemplates
---@param user_text string
---@param assistant_text string
---@return llm.Message[]
function Prompts.title_summary_messages(templates, user_text, assistant_text)
    assert(type(user_text) == "string", "标题总结的用户提问必须是字符串")
    assert(type(assistant_text) == "string", "标题总结的助手回复必须是字符串")
    local content = table.concat({
        "<conversation_excerpt>",
        "【用户提问】",
        user_text,
        "",
        "【助手首轮回复摘要】",
        assistant_text,
        "</conversation_excerpt>",
    }, "\n")
    return {
        { role = "system", source = "app", content = template(templates, "title_summary") },
        { role = "user",   source = "app", content = content },
    }
end

---@param templates agent.PromptTemplates
---@param evidence string
---@return llm.Message[]
function Prompts.task_monitor_messages(templates, evidence)
    assert(type(evidence) == "string", "任务监控证据必须是字符串")
    return {
        { role = "system", source = "app", content = template(templates, "task_monitor") },
        { role = "user",   source = "app", content = evidence },
    }
end

return Prompts
