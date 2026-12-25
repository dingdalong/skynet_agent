local enum = {}

---@enum enum.message_status
enum.message_status = {
    unspecified = 0,
    streaming = 1,
    completed = 2,
    cancelled = 3,
    failed = 4,
}

---@enum enum.ai_review_status
enum.ai_review_status = {
    completed = "completed",
    failed = "failed",
}

---@enum enum.ai_review_verdict
enum.ai_review_verdict = {
    pass = "pass",
    warn = "warn",
    block = "block",
}

---@enum enum.ai_review_severity
enum.ai_review_severity = {
    warn = "warn",
    block = "block",
}

---@enum enum.task_kind
enum.task_kind = {
    subagent = "subagent",
    command = "command",
}

---@enum enum.task_status
enum.task_status = {
    running = "running",
    completed = "completed",
    failed = "failed",
    cancelled = "cancelled",
    interrupted = "interrupted",
}

return enum
