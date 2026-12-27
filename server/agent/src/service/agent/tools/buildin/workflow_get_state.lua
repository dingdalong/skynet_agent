local cjson = require("cjson")

local WorkflowGetState = {}

WorkflowGetState.supports_parallel = true

WorkflowGetState.spec = {
    type = "function",
    name = "workflow_get_state",
    description =
        "只读查询当前工作台项目的完整状态，包括立项书、里程碑、全部任务（含最新 revision、stage、status、blocked_reason、是否已开工拍基准快照）、待审批提案与近期阻断记录。"
        .. "在提议拆解、调整或修改任务前必须先调用本工具获取最新任务 revision。免权限审查，仅工作台规划指挥官会话可用。",
    parameters = {
        type = "object",
        properties = {
            include_runs = {
                type = "boolean",
                description = "是否附带每条任务最近 5 条执行/审稿记录摘要（默认 true）。",
            },
        },
        additionalProperties = false,
    },
}

local function assert_commander_context(run)
    local session = type(run) == "table" and run.owner or nil
    assert(type(session) == "table", "缺少关联会话上下文")
    assert(run.is_orchestrated ~= true, "后台自动编排轮次禁止调用指挥官工具")
    assert(session.scope == "workbench" and session.workflow_role == "planner",
        "仅工作台规划指挥官会话允许调用工作台状态查询工具")
    assert(type(session.workflow_project_id) == "string" and session.workflow_project_id ~= "",
        "当前会话未绑定有效工作台项目")
    local app = session.owner
    assert(type(app) == "table" and type(app.identity) == "table", "缺少用户应用上下文")
    return app, session
end

function WorkflowGetState.prepare(action)
    action.cwd = action.workspace
    action.needs_permission = false
end

function WorkflowGetState.execute(action, _, run, record)
    local ok_ctx, app, session = pcall(assert_commander_context, run)
    if not ok_ctx then
        local msg = tostring(app):gsub("^.-:%d+:%s*", "")
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local WStore = require("agent.workflow.store")
    local user_id = app.identity.user_id
    local project_id = session.workflow_project_id
    local proj = WStore.get_project(user_id, project_id)
    if not proj then
        local msg = "工作台项目不存在"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local include_runs = action.args.include_runs ~= false
    local milestones = {}
    for _, m in ipairs(WStore.list_milestones(user_id, project_id)) do
        milestones[#milestones + 1] = {
            id = m._id,
            title = m.title,
            goal = m.goal,
            order = m.order,
            status = m.status,
            revision = m.revision,
        }
    end

    local tasks = {}
    for _, t in ipairs(WStore.list_tasks(user_id, project_id)) do
        local entry = {
            id = t._id,
            milestone_id = t.milestone_id or "",
            title = t.title,
            description = t.description or "",
            acceptance_criteria = t.acceptance_criteria or "",
            flow_mode = t.flow_mode or "standard",
            order = t.order or 0,
            stage = t.stage,
            round = t.round or 1,
            status = t.status,
            blocked_reason = t.blocked_reason or "",
            plan_version = t.plan_version or 1,
            has_base_checkpoint = type(t.base_checkpoint_id) == "string" and t.base_checkpoint_id ~= "",
            has_active_exec = type(t.active_exec) == "table" and type(t.active_exec.exec_id) == "string"
                and t.active_exec.exec_id ~= "",
            revision = t.revision or 1,
            parent_task_id = t.parent_task_id or "",
            split_into_task_ids = t.split_into_task_ids or {},
        }
        if include_runs then
            local all_runs = WStore.list_runs(user_id, t._id)
            local tail = {}
            local start_idx = math.max(1, #all_runs - 4)
            for i = start_idx, #all_runs do
                local r = all_runs[i]
                tail[#tail + 1] = {
                    id = r._id,
                    stage = r.stage,
                    round = r.round,
                    plan_version = r.plan_version,
                    role = r.role,
                    kernel_type = r.kernel_type,
                    status = r.status,
                    verdict = r.verdict or "",
                    summary = r.summary or "",
                    blocking_issues = r.blocking_issues or {},
                }
            end
            entry.recent_runs = tail
        end
        tasks[#tasks + 1] = entry
    end

    local pending_proposals = {}
    for _, p in ipairs(WStore.list_proposals(user_id, project_id, "pending")) do
        pending_proposals[#pending_proposals + 1] = {
            id = p._id,
            kind = p.kind,
            source_task_id = p.source_task_id or "",
            target_task_revision = p.target_task_revision,
            rationale = p.rationale or "",
            payload = p.payload,
            revision = p.revision or 1,
        }
    end

    local snapshot = {
        ok = true,
        project = {
            id = proj._id,
            name = proj.name,
            status = proj.status,
            proposal_doc = proj.proposal_doc or "",
            confirm_before_implement = proj.confirm_before_implement == true,
            revision = proj.revision or 1,
        },
        milestones = milestones,
        tasks = tasks,
        pending_proposals = pending_proposals,
    }
    record.output = cjson.encode(snapshot)
    record.error = nil
    record.status = "completed"
    return snapshot
end

return WorkflowGetState
