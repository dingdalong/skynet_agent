local Frame = require("network.frame")
local enum = require("enum")

local AiReviewRelease = {}

AiReviewRelease.supports_parallel = false

AiReviewRelease.spec = {
    type = "function",
    name = "ai_review_release",
    description =
        "在提交正式发布（submit_release）前，由平台服务端从受保护 main 分支不可变提交直读全栈明文源码（服务端 Lua/Proto/deploy.json 与前端 TS/TSX/HTML/CSS/manifest.json），"
        .. "使用平台默认模型在独立无状态上下文中执行安全增量或分批全栈安全与质量规范（R1–R7）辅助审查，并将报告持久化绑定到当前提交与镜像。"
        .. "同一版本产出 completed 报告后自动命中缓存；如发现真实问题请修复代码重新推送并部署测试槽后再检，"
        .. "如为合理例外可在 submit_release 时附带 exception_note 交由应用中心管理员审核。",
    parameters = {
        type = "object",
        properties = {
            app_id = { type = "string", description = "待检查的业务应用 ID" },
        },
        required = { "app_id" },
        additionalProperties = false,
    },
}

function AiReviewRelease.prepare(action)
    local args = action.args
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
    action.cwd = action.workspace
    -- 仅基于不可变测试槽镜像做只读抽码与无状态分析，免权限裁判拦截。
    action.needs_permission = false
end

local function format_summary_output(report, cached)
    if type(report) ~= "table" then return "AI 审查已完成" end
    local prefix = cached and "[复用当前镜像报告] " or ""
    if report.status == enum.ai_review_status.failed then
        local skipped = math.tointeger(report.skipped_file_count) or 0
        if skipped > 0 then
            return string.format("%sAI 审查未完成（%s，跳过 %d 个文件）",
                prefix, tostring(report.error or "未知原因"), skipped)
        end
        return string.format("%sAI 审查未完成（%s）", prefix, tostring(report.error or "未知原因"))
    end
    local count = type(report.findings) == "table" and #report.findings or 0
    return string.format("%sAI 审查完成：结论=%s，发现=%d 项。%s",
        prefix, tostring(report.verdict or ""), count, tostring(report.summary or ""))
end

function AiReviewRelease.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local args = action.args
    local actor = runtime:actor()
    assert(actor and actor.user_id and actor.username, "缺少当前用户身份，无法执行上架前 AI 审查")
    local client = runtime:release_client()

    -- Step 1: 向 App Center 鉴权并从当前测试槽 @sha256 不可变镜像抽码（命中 completed 缓存则直接返回）
    local prep = client.prepare_ai_review(actor, { app_id = args.app_id })
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    if type(prep) ~= "table" or prep.ok ~= true then
        local msg = type(prep) == "table" and prep.error or "准备上架前 AI 审查失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    if prep.cached == true and type(prep.ai_review) == "table" then
        record.status = "completed"
        record.error = nil
        record.output = format_summary_output(prep.ai_review, true)
        return {
            ok = true,
            app_id = args.app_id,
            image_id = prep.image_id,
            cached = true,
            ai_review = prep.ai_review,
        }
    end

    -- Step 2: 由 Agent 服务端可信代码直读 Gitea 裸仓源码并在独立无状态上下文执行审查
    local ok_rev, report, cancel_err = pcall(runtime.review_release, runtime, prep, run)
    if not ok_rev then
        local msg = (tostring(report):match("([^\n]+)") or "读取待审源码或执行审查失败"):gsub("^.-:%d+: ", "")
        record.status = "failed"
        record.error = msg
        return { ok = false, retryable = true, error = msg }
    end
    if cancel_err or (run and run.cancelled) then
        record.status = "cancelled"
        return { ok = false, error = cancel_err or "任务已停止" }
    end

    -- Step 3: 交回 App Center 绑定 commit_sha、image_id 与 reviewed_name 持久化，始终以服务端返回的权威版本为准
    local saved = client.save_ai_review(actor, {
        app_id = args.app_id,
        image_id = prep.image_id,
        commit_sha = prep.commit_sha,
        reviewed_name = prep.reviewed_name,
        ai_review = report,
    })
    if type(saved) ~= "table" or saved.ok ~= true or type(saved.ai_review) ~= "table" then
        local msg = type(saved) == "table" and saved.error or "保存 AI 审查报告失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    record.status = "completed"
    record.error = nil
    record.output = format_summary_output(saved.ai_review, saved.saved == false)
    return {
        ok = true,
        app_id = args.app_id,
        image_id = prep.image_id,
        cached = saved.saved == false,
        ai_review = saved.ai_review,
    }
end

return AiReviewRelease
