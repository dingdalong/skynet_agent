local class = require("class")
local skynet = require("skynet")
local cluster = require("skynet.cluster")
local crypto = require("helper.crypto")
local config = require("etc.cfg")
local log = require("log")
local AiReview = require("agent.ai_review")
local Prompts = require("agent.prompts")
local ReviewGitSource = require("agent.review_git_source")

local function extract_error_message(err, fallback)
    if type(err) == "table" and type(err.message) == "string" then
        return err.message
    end
    local msg = (tostring(err):match("([^\n]+)") or fallback or "AI 审查失败"):gsub("^.-:%d+: ", "")
    return msg
end

---@class agent.AiReviewerService
---@field running table<string, boolean>
---@field templates table?
---@field expected_key string?
---@field collect_fn function?
---@field review_fn function?
---@field closing boolean
local AiReviewer = class()

AiReviewer.commands = {
    run_ai_review = true,
}

function AiReviewer:ctor(options)
    local opts = type(options) == "table" and options or {}
    self.running = {}
    self.templates = opts.templates
    self.expected_key = opts.expected_key
    self.collect_fn = opts.collect_fn
    self.review_fn = opts.review_fn
    self.closing = false
end

function AiReviewer:init()
    self.expected_key = self.expected_key or (config.application and config.application.key)
    self.templates = self.templates or Prompts.load_templates()
    cluster.register("ai_reviewer")
    log.info("ai_reviewer", "init", "专属 AI 审查服务已就绪")
end

---Agent 节点专属受控集群 RPC（仅经 agent/etc/cfg/common.lua cluster.exposed 暴露，强校验 registration_key）。
---@param _ctx table
---@param reg_key string
---@param task table
---@param opts table?
---@return table
function AiReviewer:run_ai_review(_ctx, reg_key, task, opts)
    local expected = self.expected_key or (config.application and config.application.key)
    if type(expected) ~= "string" or expected == ""
        or type(reg_key) ~= "string" or not crypto.equals(expected, reg_key) then
        return { ok = false, error = "无效的应用注册凭据" }
    end
    if self.closing then
        return { ok = false, retryable = true, error = "审查服务正在关闭，请稍后重试" }
    end
    if type(task) ~= "table" or type(task.app_id) ~= "string" or task.app_id == "" then
        return { ok = false, error = "缺少有效的 AI 审查任务" }
    end
    local app_id = task.app_id
    if self.running[app_id] then
        return { ok = false, busy = true, error = "该应用已有 AI 审查正在进行中，请稍候" }
    end

    self.running[app_id] = true
    local _guard <close> = setmetatable({}, {
        __close = function()
            self.running[app_id] = nil
        end,
    })
    local _ = _guard

    opts = opts or {}
    local collect_fn = self.collect_fn or ReviewGitSource.collect
    local ok_src, collected = pcall(collect_fn, task, {
        skynet = opts.skynet == nil and skynet or opts.skynet,
        timeout_ms = opts.git_timeout_ms,
    })
    if not ok_src then
        local msg = extract_error_message(collected, "读取 Gitea 待审源码失败，请稍后重试")
        log.failure("ai_reviewer", "collect app=" .. app_id, msg)
        return { ok = false, retryable = true, error = msg }
    end

    local effective = {}
    for k, v in pairs(task) do effective[k] = v end
    effective.files = collected.files
    effective.skipped_file_count = collected.skipped_file_count
    effective.skipped_files = collected.skipped_files
    effective.review_mode = collected.review_mode
    effective.base_commit_sha = collected.base_commit_sha
    effective.diff_summary = collected.diff_summary
    effective.diff_text = collected.diff_text

    local review_fn = self.review_fn or AiReview.run
    local ok_rev, report, cancel_err = pcall(review_fn, effective, {
        run = { id = "ai-reviewer-" .. app_id },
        templates = self.templates or Prompts.load_templates(),
        provider = opts.provider,
        llm_factory = opts.llm_factory,
        max_chunk_bytes = opts.max_chunk_bytes,
        max_chunks = opts.max_chunks,
    })
    if not ok_rev then
        local msg = extract_error_message(report, "执行 AI 审查失败")
        log.failure("ai_reviewer", "review app=" .. app_id, msg)
        return { ok = false, retryable = true, error = msg }
    end
    if cancel_err or type(report) ~= "table" then
        return { ok = false, retryable = true, error = tostring(cancel_err or "AI 审查未返回有效报告") }
    end
    return {
        ok = true,
        report = report,
    }
end

function AiReviewer:begin_close()
    self.closing = true
end

function AiReviewer:close()
    self.closing = true
    return true
end

return AiReviewer
