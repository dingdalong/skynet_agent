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

    -- 统一经 App Center 单飞调度 @ai_reviewer 执行并持久化，与界面按钮共用防重入与运行态。
    local res = client.run_ai_review(actor, { app_id = args.app_id })
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    if type(res) ~= "table" or res.ok ~= true or type(res.ai_review) ~= "table" then
        local msg = type(res) == "table" and res.error or "执行上架前 AI 审查失败"
        record.status = "failed"
        record.error = msg
        return {
            ok = false,
            retryable = type(res) == "table" and res.retryable == true or nil,
            error = msg,
        }
    end

    local cached = res.cached == true
    record.status = "completed"
    record.error = nil
    record.output = format_summary_output(res.ai_review, cached)
    return {
        ok = true,
        app_id = args.app_id,
        image_id = res.image_id,
        commit_sha = res.commit_sha,
        cached = cached,
        ai_review = res.ai_review,
    }
end

return AiReviewRelease
