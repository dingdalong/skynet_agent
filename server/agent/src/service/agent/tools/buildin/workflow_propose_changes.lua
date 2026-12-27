local cjson = require("cjson")
local error_code = require("error_code")

local WorkflowProposeChanges = {}

WorkflowProposeChanges.supports_parallel = false

local VALID_KINDS = {
    update_proposal = true,
    add_milestone = true,
    add_task = true,
    split_task = true,
    update_task = true,
}

WorkflowProposeChanges.spec = {
    type = "function",
    name = "workflow_propose_changes",
    description =
        "向工作台提交待用户审批的结构变更提案（绝不直接修改代码或跳过审批）。"
        .. "支持 5 类提案：update_proposal（更新立项书）、add_milestone（新增里程碑）、add_task（新增任务）、split_task（拆分任务）、update_task（修改任务）。"
        .. "规则：split_task 与 update_task 必须携带目标任务的最新 target_task_revision；严禁包含 workspace_action（保留/回滚代码仅由用户在审批界面决定）。",
    parameters = {
        type = "object",
        properties = {
            kind = {
                type = "string",
                enum = { "update_proposal", "add_milestone", "add_task", "split_task", "update_task" },
                description = "变更提案类型。",
            },
            rationale = {
                type = "string",
                description = "提议原因与影响说明。",
            },
            source_task_id = {
                type = "string",
                description = "当 kind 为 split_task 或 update_task 时必填：目标任务 ID。",
            },
            target_task_revision = {
                type = "integer",
                description = "当 kind 为 split_task 或 update_task 时必填：通过 workflow_get_state 查到的目标任务当前 revision。",
            },
            payload = {
                type = "object",
                description = "提案具体内容（严禁包含 workspace_action）："
                    .. "update_proposal 填 proposal_doc；"
                    .. "add_milestone 填 title/goal/order；"
                    .. "add_task 填 milestone_id/title/description/acceptance_criteria/flow_mode/order；"
                    .. "split_task 填 sub_tasks（2–20 条）；"
                    .. "update_task 填需修改的 title/description/acceptance_criteria/flow_mode。",
                properties = {
                    proposal_doc = { type = "string" },
                    title = { type = "string" },
                    goal = { type = "string" },
                    milestone_id = { type = "string" },
                    description = { type = "string" },
                    acceptance_criteria = { type = "string" },
                    flow_mode = { type = "string", enum = { "standard", "fast_track" } },
                    order = { type = "integer" },
                    sub_tasks = {
                        type = "array",
                        items = {
                            type = "object",
                            properties = {
                                title = { type = "string" },
                                description = { type = "string" },
                                acceptance_criteria = { type = "string" },
                                flow_mode = { type = "string", enum = { "standard", "fast_track" } },
                                milestone_id = { type = "string" },
                                order = { type = "integer" },
                            },
                            required = { "title" },
                            additionalProperties = false,
                        },
                    },
                },
                additionalProperties = false,
            },
        },
        required = { "kind", "rationale", "payload" },
        additionalProperties = false,
    },
}

local function assert_commander_context(run)
    local session = type(run) == "table" and run.owner or nil
    assert(type(session) == "table", "缺少关联会话上下文")
    assert(run.is_orchestrated ~= true, "后台自动编排轮次禁止调用指挥官提案工具")
    assert(session.scope == "workbench" and session.workflow_role == "planner",
        "仅工作台规划指挥官会话允许提交工作台变更提案")
    assert(type(session.workflow_project_id) == "string" and session.workflow_project_id ~= "",
        "当前会话未绑定有效工作台项目")
    local app = session.owner
    assert(type(app) == "table" and type(app.workflow) == "table", "缺少工作台编排模块上下文")
    return app, session
end

function WorkflowProposeChanges.prepare(action)
    local args = action.args
    assert(type(args.kind) == "string" and VALID_KINDS[args.kind], "无效的提案类型")
    assert(type(args.rationale) == "string" and args.rationale:match("%S"), "请填写提议理由 rationale")
    assert(type(args.payload) == "table", "payload 必须是对象")
    assert(args.workspace_action == nil and args.payload.workspace_action == nil,
        "提案严禁携带 workspace_action，代码保留或回滚仅由用户在审批时决定")
    if args.kind == "split_task" or args.kind == "update_task" then
        local tid = type(args.source_task_id) == "string" and args.source_task_id
            or (type(args.payload.task_id) == "string" and args.payload.task_id or "")
        assert(tid ~= "", "split_task 与 update_task 必须提供 source_task_id")
        assert(math.tointeger(args.target_task_revision) ~= nil,
            "split_task 与 update_task 必须提供整数 target_task_revision")
    end
    action.cwd = action.workspace
    action.needs_permission = false
end

function WorkflowProposeChanges.execute(action, _, run, record)
    local ok_ctx, app, session = pcall(assert_commander_context, run)
    if not ok_ctx then
        local msg = tostring(app):gsub("^.-:%d+:%s*", "")
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local args = action.args
    local res = app.workflow:create_proposal({
        project_id = session.workflow_project_id,
        source_session_id = session.id,
        source_task_id = args.source_task_id or (type(args.payload) == "table" and args.payload.task_id or ""),
        target_task_revision = args.target_task_revision,
        kind = args.kind,
        rationale = args.rationale,
        payload = args.payload,
        workspace_action = args.workspace_action,
    })
    if res.ret ~= error_code.succ then
        local msg = (type(res.error) == "table" and res.error.message) or "提交工作台变更提案失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local out = {
        ok = true,
        proposal_id = res.proposal._id,
        kind = res.proposal.kind,
        status = res.proposal.status,
        message = "提案已写入待审批列表，等待用户在工作台审核批准后生效。",
    }
    record.output = cjson.encode(out)
    record.error = nil
    record.status = "completed"
    return out
end

return WorkflowProposeChanges
