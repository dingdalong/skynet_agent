local AskUser = {}

local MIN_QUESTIONS = 1
local MAX_QUESTIONS = 4
local MIN_OPTIONS = 2
local MAX_OPTIONS = 5
local MAX_ID_BYTES = 64
local MAX_QUESTION_BYTES = 512
local MAX_LABEL_BYTES = 128
local MAX_DESCRIPTION_BYTES = 256

AskUser.supports_parallel = false

AskUser.spec = {
    type = "function",
    name = "ask_user",
    description =
        "当任务存在关键分叉、缺少必要决策信息或动工前需要用户确认方案时，向用户弹出结构化选项卡片并等待回答。"
        .. "免权限审查；每次提供 1–4 个问题，每题提供 2–5 个选项（客户端会自动附带“其他”自由补充输入框）。"
        .. "仅在确有必要时使用，不要为琐碎细节频繁打断用户。",
    parameters = {
        type = "object",
        properties = {
            questions = {
                type = "array",
                items = {
                    type = "object",
                    properties = {
                        id = { type = "string" },
                        question = { type = "string" },
                        multi_select = { type = "boolean" },
                        options = {
                            type = "array",
                            items = {
                                type = "object",
                                properties = {
                                    label = { type = "string" },
                                    description = { type = "string" },
                                },
                                required = { "label" },
                                additionalProperties = false,
                            },
                        },
                    },
                    required = { "id", "question", "options" },
                    additionalProperties = false,
                },
            },
        },
        required = { "questions" },
        additionalProperties = false,
    },
}

local function normalize_text(value, max_bytes, label, allow_empty)
    assert(type(value) == "string" and utf8.len(value) and not value:find("%z"), label .. "必须为有效 UTF-8 文本")
    local trimmed = value:match("^%s*(.-)%s*$") or ""
    if not allow_empty then
        assert(trimmed ~= "", label .. "不能为空")
    end
    assert(#trimmed <= max_bytes, label .. "过长")
    return trimmed
end

local function normalize_id(value)
    local trimmed = normalize_text(value, MAX_ID_BYTES, "问题 ID", false)
    assert(not trimmed:find("%c"), "问题 ID 不能包含控制字符")
    return trimmed
end

function AskUser.prepare(action)
    local raw_questions = action.args.questions
    assert(type(raw_questions) == "table" and #raw_questions >= MIN_QUESTIONS and #raw_questions <= MAX_QUESTIONS,
        "每次提问需包含 1–4 个问题")
    local normalized, seen_ids = {}, {}
    for _, raw in ipairs(raw_questions) do
        local id = normalize_id(raw.id)
        assert(not seen_ids[id], "问题 ID 重复: " .. id)
        seen_ids[id] = true
        local question = normalize_text(raw.question, MAX_QUESTION_BYTES, "问题内容", false)
        assert(type(raw.options) == "table" and #raw.options >= MIN_OPTIONS and #raw.options <= MAX_OPTIONS,
            "每个问题需提供 2–5 个选项")
        local options, seen_labels = {}, {}
        for _, opt in ipairs(raw.options) do
            local label = normalize_text(opt.label, MAX_LABEL_BYTES, "选项名称", false)
            assert(not seen_labels[label], "选项名称重复: " .. label)
            seen_labels[label] = true
            local description = opt.description ~= nil
                and normalize_text(opt.description, MAX_DESCRIPTION_BYTES, "选项说明", true)
                or ""
            options[#options + 1] = {
                label = label,
                description = description,
            }
        end
        normalized[#normalized + 1] = {
            id = id,
            question = question,
            multi_select = raw.multi_select == true,
            options = options,
        }
    end
    action.questions = normalized
    action.cwd = action.workspace
    action.needs_permission = false
end

local function format_answer_summary(questions, answers)
    local by_id = {}
    for _, answer in ipairs(answers) do
        by_id[answer.question_id] = answer
    end
    local lines = {}
    for _, question in ipairs(questions) do
        local answer = by_id[question.id]
        local parts = {}
        if answer and type(answer.selected) == "table" and #answer.selected > 0 then
            parts[#parts + 1] = table.concat(answer.selected, "、")
        end
        if answer and type(answer.other_text) == "string" and answer.other_text ~= "" then
            parts[#parts + 1] = "补充：" .. answer.other_text
        end
        lines[#lines + 1] = "Q: " .. question.question
        lines[#lines + 1] = "A: " .. (#parts > 0 and table.concat(parts, "；") or "（无）")
    end
    return table.concat(lines, "\n")
end

function AskUser.execute(action, _, run, record)
    record.status = "waiting_user"
    local answers, err = run:wait_question(action.call_id or record.id, action.questions)
    if run.cancelled or not answers then
        record.status = "cancelled"
        record.error = err or "任务已停止"
        return { ok = false, error = record.error }
    end
    record.status = "completed"
    record.error = nil
    record.output = format_answer_summary(action.questions, answers)
    return {
        ok = true,
        answers = answers,
    }
end

return AskUser
