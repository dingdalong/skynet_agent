local Frame = require("network.frame")

local SubmitRelease = {}

SubmitRelease.supports_parallel = false

SubmitRelease.spec = {
    type = "function",
    name = "submit_release",
    description =
        "将当前应用测试槽中已通过上架前 AI 审查（ai_review_release）的不可变 @sha256 镜像提交为应用中心正式发布待审申请，"
        .. "待应用中心管理员批准后即以同一镜像上线至正式槽。",
    parameters = {
        type = "object",
        properties = {
            app_id = { type = "string" },
            name = { type = "string" },
            exception_note = {
                type = "string",
                description =
                    "可选：写给应用中心审批管理员的例外说明（最多 500 字、不含换行或控制字符），"
                    .. "仅当 AI 审查存在警告、高风险或未完成但属于合理例外时填写；勿与给权限裁判看的 reason 混淆。",
            },
            reason = {
                type = "string",
                description = "可选：写给内部权限裁判的一句话执行意图，不展示给应用中心审批管理员。",
            },
        },
        required = { "app_id" },
        additionalProperties = false,
    },
}

function SubmitRelease.prepare(action)
    local args = action.args
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
    if args.name ~= nil then
        local len = utf8.len(args.name)
        assert(len and len >= 1 and len <= 128 and not args.name:find("%c"), "应用名称无效")
    end
    if args.exception_note ~= nil and args.exception_note ~= "" then
        local len = utf8.len(args.exception_note)
        assert(len and len <= 500 and not args.exception_note:find("%c"),
            "例外说明无效（最多 500 字且不含控制字符）")
    end
    action.cwd = action.workspace
    -- 提交正式发布申请属于面向平台审批流的状态变更，须经独立权限模型审查。
    action.needs_permission = true
end

function SubmitRelease.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local args = action.args
    local actor = runtime:actor()
    assert(actor and actor.user_id and actor.username, "缺少当前用户身份，无法提交正式发布")
    local res = runtime:release_client().submit_release(actor, {
        app_id = args.app_id,
        name = args.name,
        exception_note = args.exception_note,
    })
    if type(res) ~= "table" or res.ok ~= true then
        local msg = type(res) == "table" and res.error or "提交正式发布申请失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end
    record.status = "completed"
    record.error = nil
    record.output = "已提交正式发布待审申请，request_id=" .. tostring(res.request_id)
    return {
        ok = true,
        app_id = args.app_id,
        request_id = res.request_id,
        message = "已将测试槽已验证版本提交至应用中心正式发布审批队列，等待应用中心管理员批准。",
    }
end

return SubmitRelease
