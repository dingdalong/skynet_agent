local class = require("class")
local skynet = require("skynet")
local log = require("log")
local error_code = require("error_code")
local config = require("etc.cfg").agent
local WStore = require("agent.workflow.store")
local Cooldown = require("agent.workflow.cooldown")
local Pipeline = require("agent.workflow.pipeline")
local Workspace = require("agent.workspace")
local GitCheckpoint = require("agent.git_checkpoint")
local KernelRegistry = require("agent.kernel.registry")
local CliAuth = require("agent.cli_auth")
local Provider = require("agent.model_provider")
local AgentSession = require("agent.session")
local Persistence = require("agent.persistence")
local Runtime = require("agent.tools.runtime")

---@class agent.Workflow
---@field app agent.App
---@field recovered boolean
---@field draining boolean
---@field cooldown agent.workflow.Cooldown
---@field active_coros table<thread, boolean>
---@field running_tasks table<string, boolean>
---@field active_runs table<string, agent.Run>
---@field cancel_reasons table<string, string>
---@field on_dispatch_next fun(self: agent.Workflow, project_id: string)?
local Workflow = class()

local OCCUPIED_STATUSES = {
    running = true,
    cooling_down = true,
    pending_start = true,
    needs_human = true,
    awaiting_acceptance = true,
}

local VALID_PROPOSAL_KINDS = {
    update_proposal = true,
    add_milestone = true,
    add_task = true,
    split_task = true,
    update_task = true,
}

local VALID_FLOW_MODES = {
    standard = true,
    fast_track = true,
}

local VALID_ROLES = {
    planner = true,
    drafter = true,
    reviewer = true,
    final_reviewer = true,
    developer = true,
}

local STRUCTURED_REQUIRED_ROLES = {
    reviewer = true,
    final_reviewer = true,
}

local VALID_MILESTONE_STATUSES = {
    draft = true,
    active = true,
    completed = true,
    dropped = true,
}

local PLAN_BLOCKED_REASONS = {
    review_max_rounds = true,
    review_rejected = true,
    final_review_rejected = true,
    step_failed_max_retries = true,
    plan_updated = true,
    change_requested = true,
    checkpoint_failed = true,
    provider_unavailable = true,
    stage_session_failed = true,
    unsupported_structured_output = true,
}

local IMPLEMENT_BLOCKED_REASONS = {
    implement_interrupted = true,
    change_requested = true,
    remote_stop_unconfirmed = true,
    partial_rollback = true,
    rollback_state_diverged = true,
    rollback_error = true,
    active_exec_conflict = true,
    meta_persist_failed = true,
    implement_start_failed = true,
    plan_updated = true,
    provider_unavailable = true,
    stage_session_failed = true,
}

Workflow.OCCUPIED_STATUSES = OCCUPIED_STATUSES
Workflow.VALID_PROPOSAL_KINDS = VALID_PROPOSAL_KINDS
Workflow.VALID_FLOW_MODES = VALID_FLOW_MODES

local function failure(code, message, retryable)
    return { ret = code, error = { message = message, retryable = retryable or false } }
end

local function has_active_exec(task)
    return type(task) == "table"
        and type(task.active_exec) == "table"
        and type(task.active_exec.exec_id) == "string"
        and task.active_exec.exec_id ~= ""
end

local function has_base_checkpoint(task)
    return type(task) == "table"
        and type(task.base_checkpoint_id) == "string"
        and task.base_checkpoint_id ~= ""
end

local function is_implement_entered(task)
    return type(task) == "table" and (
        task.stage == "implement"
        or task.stage == "awaiting_acceptance"
        or task.implement_dispatched == true
        or has_base_checkpoint(task)
    )
end

---校验任务当前是否允许编辑（供手动编辑与 `update_task` 提案审批统一复用）。
---@param task table
---@return boolean ok
---@return integer? err_code
---@return string? err_msg
---@return boolean? retryable
local function check_task_editable(task)
    if task.status == "done" or task.status == "split" or task.status == "dropped" then
        return false, error_code.invalid_param, "已终结任务不可编辑", false
    end
    if task.status == "running" or task.status == "cooling_down" then
        return false, error_code.server_busy, "任务正在执行中，请先暂停或提交在途变更后再编辑", true
    end
    if has_active_exec(task) then
        return false, error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核查并销毁旧沙盒后再编辑", true
    end
    if type(task.pending_op) == "table" then
        return false, error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true
    end
    return true
end

---统一的实质修改状态推进规则（供手工编辑与 `update_task` 提案审批共用）：
---未开工的 `paused`/`queued`/`pending_approval`/`draft` 保持原状态不抢占施工槽，同时递增 `plan_version` 使旧审稿失效；
---仅已占用施工槽的 `pending_start`/`awaiting_acceptance`/`needs_human` 或已开工任务转为 `needs_human(plan_updated)`。
---@param task table
---@param has_nonempty_plan_edit boolean
---@param next_fields table
local function apply_substantive_edit_transition(task, has_nonempty_plan_edit, next_fields)
    next_fields.plan_version = (task.plan_version or 1) + 1
    next_fields.current_run_id = ""

    local effective_flow = next_fields.flow_mode or task.flow_mode or "standard"
    local unstarted_non_occupying = task.status == "draft"
        or task.status == "pending_approval"
        or task.status == "queued"
        or (task.status == "paused" and not is_implement_entered(task))

    if unstarted_non_occupying then
        if task.stage == "review_loop" or task.stage == "self_review"
            or task.stage == "final_review" or task.stage == "pending_start" then
            if effective_flow == "fast_track" and task.stage == "pending_start" then
                next_fields.stage = "pending_start"
            else
                next_fields.stage = has_nonempty_plan_edit and "review_loop" or "draft_plan"
                next_fields.round = 1
            end
        end
        return
    end

    if task.stage == "review_loop" or task.stage == "self_review" or task.stage == "final_review" then
        next_fields.stage = has_nonempty_plan_edit and "review_loop" or "draft_plan"
        next_fields.round = 1
    elseif task.stage == "pending_start" or task.stage == "implement" or task.stage == "awaiting_acceptance"
        or has_base_checkpoint(task) then
        next_fields.status = "needs_human"
        next_fields.blocked_reason = "plan_updated"
    end
end

---比对两组已规范化子任务的核心业务内容（忽略确定性随机 ID），防止原地重试静默忽略新拆分内容。
---@param a table[]?
---@param b table[]?
---@return boolean
local function sub_tasks_content_equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
        return false
    end
    for i = 1, #a do
        local x, y = a[i], b[i]
        if type(x) ~= "table" or type(y) ~= "table" then return false end
        if (x.title or "") ~= (y.title or "")
            or (x.description or "") ~= (y.description or "")
            or (x.acceptance_criteria or "") ~= (y.acceptance_criteria or "")
            or (x.flow_mode or "standard") ~= (y.flow_mode or "standard")
            or (x.milestone_id or "") ~= (y.milestone_id or "")
            or (x.order or 0) ~= (y.order or 0) then
            return false
        end
    end
    return true
end

---原地重试 `pending_op` 意图一致性核对（防 rollback 超时后改选 keep 误回滚，或新拆分内容被静默忽略）。
---@param task table
---@param expected_kind "split"|"drop"
---@param args table
---@return boolean ok
---@return integer? err_code
---@return string? err_msg
---@return boolean? retryable
local function verify_task_pending_op_intent(task, expected_kind, args)
    local op = task.pending_op
    if op.kind ~= expected_kind then
        return false, error_code.server_busy, "任务存在未完成的其他结构变更操作，请先按原操作重试完成恢复", true
    end

    local has_base = has_base_checkpoint(task)
    local req_action = type(args.workspace_action) == "string" and args.workspace_action or ""
    local req_tree = type(args.expected_tree_id) == "string" and args.expected_tree_id or ""
    if has_base then
        if req_action ~= "keep" and req_action ~= "rollback" then
            return false, error_code.invalid_param,
                expected_kind == "split" and "已开工任务拆分时必须明确选择保留改动或回滚代码"
                or "已开工任务作废时必须明确选择保留改动或回滚代码",
                false
        end
        if req_action == "rollback" and req_tree == "" then
            return false, error_code.invalid_param, "选择回滚代码时必须提供当前预览 expected_tree_id", false
        end
    else
        req_action = "keep"
        req_tree = ""
    end

    local op_action = op.workspace_action or "keep"
    if req_action ~= op_action then
        local op_label = op_action == "rollback" and "回滚代码" or "保留当前改动"
        return false, error_code.server_busy,
            string.format("任务已存在未完成的原操作（策略为「%s」），与本次请求不一致，请按原策略重试或刷新确认现场", op_label),
            true
    end
    local finalize_target_only = false
    if op_action == "rollback" then
        local op_expected = type(op.expected_tree_id) == "string" and op.expected_tree_id or ""
        local op_target = type(op.target_base_tree_id) == "string" and op.target_base_tree_id or ""
        local matches_expected = op_expected ~= "" and req_tree == op_expected
        local matches_target = op_target ~= "" and req_tree == op_target
        if not matches_expected and not matches_target then
            return false, error_code.server_busy,
                "任务已存在未完成的回滚操作，且本次工作区快照与原回滚授权不一致，请刷新确认现场后再按原操作恢复",
                true
        end
        if not matches_expected and matches_target then
            finalize_target_only = true
        end
    end

    if expected_kind == "split" then
        local req_prop = type(args.source_proposal_id) == "string" and args.source_proposal_id or ""
        local op_prop = type(op.source_proposal_id) == "string" and op.source_proposal_id or ""
        if req_prop ~= op_prop then
            return false, error_code.server_busy,
                "任务已存在来自其他入口的未完成拆分操作，请先按原入口重试完成恢复",
                true
        end
        local req_subs, sub_err = Workflow.normalize_sub_tasks(
            args.sub_tasks,
            task.order or 0,
            task.milestone_id,
            task.flow_mode
        )
        if not req_subs then
            return false, error_code.invalid_param, sub_err, false
        end
        if not sub_tasks_content_equal(req_subs, op.sub_tasks) then
            return false, error_code.server_busy,
                "任务已存在未完成的原拆分操作，且本次提交的子任务内容与原操作不一致，请使用原拆分内容重试完成恢复",
                true
        end
    end

    return true, nil, nil, nil, { finalize_target_only = finalize_target_only }
end

---判定单条任务是否占用项目串行施工槽。
---规则：处于 5 类活跃/待确认态，或 `paused` 且已拍基准快照 `base_checkpoint_id`，均视为占用项目。
---@param task table?
---@return boolean
function Workflow.is_task_occupied(task)
    if type(task) ~= "table" then return false end
    if OCCUPIED_STATUSES[task.status] then return true end
    if task.status == "paused" and has_base_checkpoint(task) then
        return true
    end
    return false
end

---判定项目是否存在占用任务或未清理的独占执行锁 `active_exec`。
---@param tasks table[]?
---@return boolean
function Workflow.is_project_occupied(tasks)
    if type(tasks) ~= "table" then return false end
    for _, task in ipairs(tasks) do
        if Workflow.is_task_occupied(task) or has_active_exec(task) then
            return true
        end
    end
    return false
end

---校验工作台角色绑定配置（指挥官固定 `native`，审稿角色强制 `supports_structured_output == true`）。
---@param raw any
---@return table? normalized
---@return string? err_message
function Workflow.validate_role_bindings(raw)
    if raw == nil then return {}, nil end
    if type(raw) ~= "table" then return nil, "角色绑定格式无效" end
    local out = {}
    for role, cfg in pairs(raw) do
        if not VALID_ROLES[role] then
            return nil, "未知的工作台角色: " .. tostring(role)
        end
        if type(cfg) ~= "table" then
            return nil, "角色配置格式无效: " .. role
        end
        local kt = type(cfg.kernel_type) == "string" and cfg.kernel_type ~= ""
            and cfg.kernel_type or KernelRegistry.DEFAULT
        if not KernelRegistry.is_valid(kt) then
            return nil, string.format("角色 %s 指定的内核无效", role)
        end
        if role == "planner" and kt ~= KernelRegistry.DEFAULT then
            return nil, "规划指挥官角色首版仅支持内置引擎（native）"
        end
        if STRUCTURED_REQUIRED_ROLES[role] and not KernelRegistry.capabilities(kt).supports_structured_output then
            return nil, string.format("审稿角色 %s 所选内核不支持结构化输出", role)
        end
        local effort = type(cfg.reasoning_effort) == "string" and cfg.reasoning_effort or ""
        if effort ~= "" and kt ~= KernelRegistry.DEFAULT and not CliAuth.is_valid_external_effort(effort) then
            return nil, string.format("角色 %s 指定的思考深度无效", role)
        end
        if effort ~= "" and kt == KernelRegistry.DEFAULT and not Provider.is_valid_reasoning_effort(effort) then
            return nil, string.format("角色 %s 指定的思考深度无效", role)
        end
        out[role] = {
            kernel_type = kt,
            model_id = type(cfg.model_id) == "string" and cfg.model_id or "",
            reasoning_effort = effort,
            fast_mode = cfg.fast_mode == true,
        }
    end
    return out, nil
end

---@param app agent.App
function Workflow:ctor(app)
    self.app = app
    self.recovered = false
    self.draining = false
    self.cooldown = Cooldown:new()
    self.active_coros = {}
    self.running_tasks = {}
    self.active_runs = {}
    self.cancel_reasons = {}
end

---@return string, string
function Workflow:_identity()
    return self.app.identity.user_id, self.app.identity.username
end

--------------------------------------------------------------------------------
-- 协议序列化与实时推送辅助
--------------------------------------------------------------------------------

---@param doc table?
---@return table?
function Workflow.to_proto_project(doc)
    if type(doc) ~= "table" then return nil end
    local bindings = {}
    for role, cfg in pairs(doc.role_bindings or {}) do
        bindings[#bindings + 1] = {
            role = role,
            kernel_type = cfg.kernel_type or KernelRegistry.DEFAULT,
            model_id = cfg.model_id or "",
            reasoning_effort = cfg.reasoning_effort or "",
            fast_mode = cfg.fast_mode == true,
        }
    end
    table.sort(bindings, function(a, b) return a.role < b.role end)
    return {
        id = doc._id or "",
        status = doc.status or "proposal",
        name = doc.name or "",
        proposal_doc = doc.proposal_doc or "",
        cloud_project_id = doc.cloud_project_id or "",
        role_bindings = bindings,
        confirm_before_implement = doc.confirm_before_implement == true,
        planner_session_id = doc.planner_session_id or "",
        revision = doc.revision or 1,
        updated_at = doc.updated_at or 0,
    }
end

---@param doc table?
---@return table?
function Workflow.to_proto_milestone(doc)
    if type(doc) ~= "table" then return nil end
    return {
        id = doc._id or "",
        project_id = doc.project_id or "",
        title = doc.title or "",
        goal = doc.goal or "",
        order = doc.order or 0,
        status = doc.status or "draft",
        source_proposal_id = doc.source_proposal_id or "",
        revision = doc.revision or 1,
        updated_at = doc.updated_at or 0,
    }
end

---@param doc table?
---@return table?
function Workflow.to_proto_task(doc)
    if type(doc) ~= "table" then return nil end
    local stage_sessions = {}
    for stage, sid in pairs(doc.stage_sessions or {}) do
        stage_sessions[#stage_sessions + 1] = { stage = stage, session_id = sid }
    end
    table.sort(stage_sessions, function(a, b) return a.stage < b.stage end)
    local notes = {}
    for _, item in ipairs(doc.change_notes or {}) do
        if type(item) == "table" then
            notes[#notes + 1] = { note = item.note or "", created_at = item.created_at or 0, source = item.source or "" }
        elseif type(item) == "string" then
            notes[#notes + 1] = { note = item, created_at = 0, source = "" }
        end
    end
    local ae = nil
    if has_active_exec(doc) then
        ae = {
            exec_id = doc.active_exec.exec_id or "",
            state = doc.active_exec.state or "",
            template_name = doc.active_exec.template_name or "",
            lease_key = doc.active_exec.lease_key or "",
            pod_name = doc.active_exec.pod_name or "",
            pod_uid = doc.active_exec.pod_uid or "",
            started_at = doc.active_exec.started_at or 0,
        }
    end
    return {
        id = doc._id or "",
        project_id = doc.project_id or "",
        milestone_id = doc.milestone_id or "",
        title = doc.title or "",
        description = doc.description or "",
        acceptance_criteria = doc.acceptance_criteria or "",
        flow_mode = doc.flow_mode or "standard",
        order = doc.order or 0,
        stage = doc.stage or "pending_approval",
        round = doc.round or 1,
        status = doc.status or "pending_approval",
        blocked_reason = doc.blocked_reason or "",
        plan_content = doc.plan_content or "",
        plan_version = doc.plan_version or 1,
        review_summary = doc.review_summary or "",
        base_checkpoint_id = doc.base_checkpoint_id or "",
        current_run_id = doc.current_run_id or "",
        implement_dispatched = doc.implement_dispatched == true,
        active_exec = ae,
        step_auto_resume_count = doc.step_auto_resume_count or 0,
        change_notes = notes,
        parent_task_id = doc.parent_task_id or "",
        split_into_task_ids = doc.split_into_task_ids or {},
        stage_sessions = stage_sessions,
        cooldown_until = doc.cooldown_until or 0,
        source_proposal_id = doc.source_proposal_id or "",
        revision = doc.revision or 1,
        updated_at = doc.updated_at or 0,
    }
end

---@param doc table?
---@return table?
function Workflow.to_proto_proposal(doc)
    if type(doc) ~= "table" then return nil end
    local cjson = require("cjson")
    local payload_json = ""
    if type(doc.payload) == "table" then
        local ok_e, encoded = pcall(cjson.encode, doc.payload)
        if ok_e then payload_json = encoded end
    elseif type(doc.payload) == "string" then
        payload_json = doc.payload
    end
    return {
        id = doc._id or "",
        project_id = doc.project_id or "",
        source_session_id = doc.source_session_id or "",
        source_task_id = doc.source_task_id or "",
        target_task_revision = math.tointeger(doc.target_task_revision) or 0,
        kind = doc.kind or "",
        rationale = doc.rationale or "",
        payload_json = payload_json,
        status = doc.status or "pending",
        revision = doc.revision or 1,
        created_at = doc.created_at or 0,
        updated_at = doc.updated_at or 0,
    }
end

---@param doc table?
---@return table?
function Workflow.to_proto_run(doc)
    if type(doc) ~= "table" then return nil end
    return {
        id = doc._id or "",
        project_id = doc.project_id or "",
        task_id = doc.task_id or "",
        stage = doc.stage or "",
        round = doc.round or 1,
        plan_version = doc.plan_version or 1,
        role = doc.role or "",
        kernel_type = doc.kernel_type or "",
        model_id = doc.model_id or "",
        session_id = doc.session_id or "",
        agent_run_id = doc.agent_run_id or "",
        status = doc.status or "",
        verdict = doc.verdict or "",
        summary = doc.summary or "",
        blocking_issues = doc.blocking_issues or {},
        result_committed = doc.result_committed == true,
        checkpoint_id = doc.checkpoint_id or "",
        revision = doc.revision or 1,
        started_at = doc.started_at or 0,
        finished_at = doc.finished_at or 0,
    }
end

---@param project_id string
---@param deleted boolean?
function Workflow:publish_project(project_id, deleted)
    if self.app.closed then return end
    if deleted then
        pcall(self.app.publish, self.app, "AgentWorkflowProjectUpdatedNtf", {
            project_id = project_id,
            deleted = true,
        })
        return
    end
    local proj = WStore.get_project(self.app.identity.user_id, project_id)
    if proj then
        pcall(self.app.publish, self.app, "AgentWorkflowProjectUpdatedNtf", {
            project_id = project_id,
            deleted = false,
            project = Workflow.to_proto_project(proj),
        })
    end
end

---@param task_id string
function Workflow:publish_task(task_id)
    if self.app.closed then return end
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, task_id)
    if not task then return end
    local runs = WStore.list_runs(user_id, task_id)
    local proto_runs = {}
    for _, r in ipairs(runs) do
        proto_runs[#proto_runs + 1] = Workflow.to_proto_run(r)
    end
    pcall(self.app.publish, self.app, "AgentWorkflowTaskUpdatedNtf", {
        project_id = task.project_id,
        task = Workflow.to_proto_task(task),
        runs = proto_runs,
    })
end

---@param proposal_id string
function Workflow:publish_proposal(proposal_id)
    if self.app.closed then return end
    local prop = WStore.get_proposal(self.app.identity.user_id, proposal_id)
    if prop then
        pcall(self.app.publish, self.app, "AgentWorkflowProposalUpdatedNtf", {
            project_id = prop.project_id,
            proposal = Workflow.to_proto_proposal(prop),
        })
    end
end

--------------------------------------------------------------------------------
-- 写锁定与会话保护守卫（fail-closed）
--------------------------------------------------------------------------------

---判定工作台对应的云端项目是否处于写锁定态（fail-closed：查询失败一律按锁定拒绝）。
---@param cloud_project_id string
---@return boolean locked
---@return string? reason
function Workflow:is_cloud_project_write_locked(cloud_project_id)
    if type(cloud_project_id) ~= "string" or cloud_project_id == "" then
        return true, "缺少项目标识"
    end
    local user_id = self.app.identity.user_id
    local ok_p, proj = pcall(WStore.get_project_by_cloud_id, user_id, cloud_project_id)
    if not ok_p then
        log.failure("agent.workflow", "write_guard_project user=" .. user_id .. " cloud=" .. cloud_project_id, proj)
        return true, "无法核实工作台项目状态，已拒绝写入"
    end
    if not proj then
        return true, "工作台项目记录缺失，已拒绝写入"
    end
    if type(proj.pending_op) == "table" then
        return true, "工作台项目正在执行结构变更，暂不允许写入文件"
    end
    local ok_t, tasks = pcall(WStore.list_tasks, user_id, proj._id)
    if not ok_t then
        log.failure("agent.workflow", "write_guard_tasks user=" .. user_id .. " project=" .. proj._id, tasks)
        return true, "无法核实工作台任务状态，已拒绝写入"
    end
    if Workflow.is_project_occupied(tasks) then
        return true, "当前工作台项目存在进行中、待确认或已开工暂停的任务，已锁定工作区写入"
    end
    return false, nil
end

---判定单条工作台会话是否受保护不可删除（占用态任务关联会话或存在未完 pending_op 严禁删除；历史已终结步骤会话允许删并保留 workflow_runs）。
---@param session agent.session.AgentSession
---@return boolean protected
---@return string? reason
function Workflow:is_session_protected(session)
    if type(session) ~= "table" or (session.scope or "chat") ~= "workbench" then
        return false, nil
    end
    local user_id = self.app.identity.user_id
    local project_id = session.workflow_project_id
    local proj = nil
    if type(project_id) == "string" and project_id ~= "" then
        local ok_p, found = pcall(WStore.get_project, user_id, project_id)
        if not ok_p then return true, "无法核实工作台项目状态，暂不允许删除会话" end
        proj = found
    elseif type(session.project_id) == "string" and session.project_id ~= "" then
        local ok_p, found = pcall(WStore.get_project_by_cloud_id, user_id, session.project_id)
        if not ok_p then return true, "无法核实工作台项目状态，暂不允许删除会话" end
        proj = found
    end
    if not proj then
        return false, nil
    end
    if type(proj.pending_op) == "table" then
        return true, "工作台项目存在未完成操作，暂不允许删除会话"
    end
    if proj.planner_session_id == session.id and proj.status ~= "archived" then
        return true, "工作台项目活跃规划会话不可单独删除"
    end
    local ok_t, tasks = pcall(WStore.list_tasks, user_id, proj._id)
    if not ok_t then
        return true, "无法核实工作台任务状态，暂不允许删除会话"
    end
    for _, task in ipairs(tasks) do
        local refs_session = false
        if type(task.stage_sessions) == "table" then
            for _, sid in pairs(task.stage_sessions) do
                if sid == session.id then
                    refs_session = true
                    break
                end
            end
        end
        if refs_session and (Workflow.is_task_occupied(task) or type(task.pending_op) == "table"
                or has_active_exec(task)) then
            return true, "该会话关联着占用状态的工作台任务，暂不允许删除"
        end
    end
    return false, nil
end

---校验并规范化子任务数组（用于手工拆分与批准 `split_task` 提案写入单一权威 `pending_op`）。
---@param raw_list table[]
---@param base_order integer
---@param default_milestone_id string?
---@param default_flow_mode string?
---@return table[]? normalized
---@return string? err_message
function Workflow.normalize_sub_tasks(raw_list, base_order, default_milestone_id, default_flow_mode)
    if type(raw_list) ~= "table" or #raw_list < 2 or #raw_list > 20 then
        return nil, "拆分至少需要 2 条、最多 20 条子任务"
    end
    local out = {}
    local seen_ids = {}
    for i, item in ipairs(raw_list) do
        if type(item) ~= "table" then
            return nil, "子任务格式无效"
        end
        local title = type(item.title) == "string" and (item.title:match("^%s*(.-)%s*$") or "") or ""
        if title == "" or #title > 256 or not utf8.len(title) then
            return nil, string.format("第 %d 条子任务标题无效", i)
        end
        local desc = type(item.description) == "string" and item.description or ""
        local criteria = type(item.acceptance_criteria) == "string" and item.acceptance_criteria or ""
        local flow_mode = type(item.flow_mode) == "string" and item.flow_mode ~= ""
            and item.flow_mode or (default_flow_mode or "standard")
        if not VALID_FLOW_MODES[flow_mode] then
            return nil, string.format("第 %d 条子任务流程模式无效", i)
        end
        local tid = type(item.id) == "string" and item.id:match("^t%-[0-9a-f]+$") and item.id or WStore.make_task_id()
        if seen_ids[tid] then
            tid = WStore.make_task_id()
        end
        seen_ids[tid] = true
        out[#out + 1] = {
            id = tid,
            milestone_id = (type(item.milestone_id) == "string" and item.milestone_id ~= "")
                and item.milestone_id or (default_milestone_id or ""),
            title = title,
            description = desc,
            acceptance_criteria = criteria,
            flow_mode = flow_mode,
            order = math.tointeger(item.order) or (base_order + i),
        }
    end
    return out, nil
end

--------------------------------------------------------------------------------
-- 统一拉单入口与排空控制
--------------------------------------------------------------------------------

---统一施工槽与项目可用性校验（供恢复、人工恢复、确认开工、打回返工等全部重入执行入口复用）。
---@param proj table?
---@param exclude_task_id string
---@return boolean ok
---@return integer? err_code
---@return string? err_msg
---@return boolean? retryable
function Workflow:_ensure_project_slot_available(proj, exclude_task_id)
    if not proj then
        return false, error_code.fail, "所属工作台项目不存在", false
    end
    if proj.status ~= "active" then
        return false, error_code.invalid_param, "请先批准项目立项并保持项目处于推进中", false
    end
    if type(proj.pending_op) == "table" then
        return false, error_code.server_busy, "项目存在未完成的结构变更，请稍后再试", true
    end
    local tasks = WStore.list_tasks(self.app.identity.user_id, proj._id)
    for _, peer in ipairs(tasks) do
        if peer._id ~= exclude_task_id and (Workflow.is_task_occupied(peer) or has_active_exec(peer)) then
            return false, error_code.server_busy, "同项目已有其他任务正在占用施工槽，请先等待其完成", true
        end
    end
    return true
end

---唯一拉单入口：在开机恢复、批准入队、验收完成、作废、拆分、未开工暂停 6 处统一调用。
---@param project_id string
function Workflow:try_dispatch_next(project_id)
    if self.draining or self.app.closed then return end
    if type(self.on_dispatch_next) == "function" then
        self:on_dispatch_next(project_id)
        return
    end
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, project_id)
    if not proj or proj.status ~= "active" or type(proj.pending_op) == "table" then
        return
    end
    local tasks = WStore.list_tasks(user_id, project_id)
    if Workflow.is_project_occupied(tasks) then
        return
    end
    local next_task = nil
    for _, t in ipairs(tasks) do
        if t.status == "queued" and type(t.pending_op) ~= "table" then
            next_task = t
            break
        end
    end
    if not next_task then return end

    if next_task.flow_mode == "fast_track" then
        local next_status = Pipeline.enter_implement_or_pending_start(self, proj, next_task)
        if next_status == "running" then
            Pipeline.run_task_loop(self, next_task._id)
        end
        return
    end

    local ok_cas = WStore.update_task_cas(user_id, next_task._id, next_task.revision, {
        stage = "draft_plan",
        round = 1,
        status = "running",
        blocked_reason = "",
        current_run_id = "",
        step_auto_resume_count = 0,
    })
    if not ok_cas then return end
    self:publish_task(next_task._id)
    Pipeline.run_task_loop(self, next_task._id)
end

function Workflow:begin_drain()
    self.draining = true
    self.cooldown:begin_drain()
end

function Workflow:await_drained()
    while next(self.active_coros) do
        skynet.sleep(1)
    end
end

---取消正在运行或冷却中的任务并等待终止屏障完成（供 pause_task / request_task_change 共用）。
---@param task_id string
---@param reason string
---@return string termination_state
function Workflow:_stop_active_task_and_wait(task_id, reason)
    self.cancel_reasons[task_id] = reason
    self.cooldown:cancel_task(task_id, reason)
    local run = self.active_runs[task_id]
    local term_state = "confirmed_exited"
    if run then
        pcall(run.cancel, run)
        term_state = run:await_terminated() or run.termination_state or "unconfirmed"
    end
    while self.running_tasks[task_id] do
        skynet.sleep(1)
    end
    self.cancel_reasons[task_id] = nil
    return term_state
end

--------------------------------------------------------------------------------
-- 单一权威 pending_op 执行器（5 类跨集合/跨磁盘操作全幂等可崩溃续跑）
--------------------------------------------------------------------------------

---@param proj table
---@return boolean ok
---@return string? err_message
function Workflow:execute_project_pending_op(proj)
    local op = type(proj) == "table" and proj.pending_op or nil
    if type(op) ~= "table" then return true, nil end
    local user_id = self.app.identity.user_id
    local Projects = require("agent.projects")

    if op.kind == "create_workspace" then
        local created, entry = Projects.create_cloud(self.app, proj.name, {
            scope = "workbench",
            storage_key = op.storage_key or proj.storage_key,
            project_id = op.cloud_project_id or proj.cloud_project_id,
            allow_existing_same_id = true,
        })
        if not created then
            WStore.delete_project_records(user_id, proj._id)
            return false, "已达到个人云端存储上限，无法新建工作台项目"
        end
        WStore.clear_project_pending_op(user_id, proj._id, op.op_id, {
            cloud_project_id = entry.id,
            storage_key = entry.storage_key or proj.storage_key,
        })
        return true, nil
    elseif op.kind == "delete_project" then
        local cloud_id = proj.cloud_project_id or op.cloud_project_id
        local storage_key = proj.storage_key or op.storage_key
        if type(cloud_id) == "string" and cloud_id ~= "" then
            Projects.purge_workbench_project(self.app, cloud_id, storage_key)
        elseif type(storage_key) == "string" and storage_key ~= "" then
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, storage_key)
            GitCheckpoint.remove_repo(repo_dir)
            Workspace.remove(config.tools.workspace_root, user_id, storage_key)
        end
        WStore.delete_project_records(user_id, proj._id)
        return true, nil
    end

    return false, "未知的项目挂起操作类型: " .. tostring(op.kind)
end

---双树 4 态幂等回滚执行器（供任务拆分/作废、needs_human 撤回重做与崩溃恢复复用）。
---@param proj table
---@param task table
---@param op table
---@param opts { finalize_target_only?: boolean }?
---@return boolean ok
---@return string? err_code
---@return string? err_msg
function Workflow:_execute_dual_tree_rollback(proj, task, op, opts)
    local user_id = self.app.identity.user_id
    local base_cp = task.base_checkpoint_id
    if type(base_cp) ~= "string" or base_cp == "" then
        return true, nil, nil
    end
    local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
    if not ok_root or type(project_root) ~= "string" then
        return false, "rollback_error", "项目工作区目录不可用，已保留现场交人工核实"
    end
    local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)

    local ok_ins, inspect = pcall(GitCheckpoint.inspect_trees, project_root, repo_dir, base_cp)
    if not ok_ins or type(inspect) ~= "table" or not inspect.ok then
        return false, "rollback_error",
            (type(inspect) == "table" and inspect.error) or tostring(inspect) or "检查基准快照失败，已保留现场"
    end

    local current_tree = inspect.current_tree_id
    local target_tree = op.target_base_tree_id or inspect.target_tree_id
    local expected_tree = op.expected_tree_id

    -- 分支 1：当前树已等于目标基准树（包含正常空改动或崩溃前已回滚落地）→ 目标已达成，幂等跳过重复回滚。
    if type(target_tree) == "string" and target_tree ~= "" and current_tree == target_tree then
        return true, nil, nil
    end

    -- 仅凭目标基准树收尾的重试（未匹配原授权 expected_tree_id）绝不允许重新授权执行 Git 回滚！
    if type(opts) == "table" and opts.finalize_target_only == true then
        return false, "target_not_reached",
            "工作区尚未处于目标基准快照，禁止凭基准快照重新触发回滚，请刷新预览后按原操作重试"
    end

    -- 分支 2：当前树等于老板确认时的原树 → 正常执行带 expected_tree_id 的回滚。
    if type(expected_tree) == "string" and expected_tree ~= "" and current_tree == expected_tree then
        local ok_rb, res = pcall(GitCheckpoint.rollback, project_root, repo_dir, base_cp, {
            expected_tree_id = expected_tree,
            require_expected_tree = true,
        })
        if not ok_rb or type(res) ~= "table" then
            return false, "rollback_error", "执行工作区回滚异常，已保留现场"
        end
        if res.ok == true or res.no_changes == true then
            return true, nil, nil
        end
        if res.stale == true then
            return false, "stale", res.error or "工作区文件在预览后已变化，请刷新预览重新确认"
        end
        if res.partial == true then
            return false, "partial_rollback", res.error or "工作区回滚部分完成，已保留备份交人工核实"
        end
        return false, "rollback_error", res.error or "工作区回滚失败，已保留现场"
    end

    -- 分支 3：当前树与两棵树均不相等 → 严禁自动刷新强滚，转 needs_human 交人工核实。
    return false, "rollback_state_diverged", "工作区状态已偏离预期快照与目标基准，已停止自动恢复并交人工核实"
end

---@param task table
---@param opts { defer_dispatch?: boolean, finalize_target_only?: boolean }?
---@return boolean ok
---@return string? err_message
function Workflow:execute_task_pending_op(task, opts)
    local op = type(task) == "table" and task.pending_op or nil
    if type(op) ~= "table" then return true, nil end
    local user_id, username = self:_identity()
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then
        return false, "所属工作台项目不存在"
    end

    if has_active_exec(task) then
        return false, "任务关联的独占沙盒尚未确认销毁，禁止执行回滚或结束任务"
    end

    if op.workspace_action == "rollback" and has_base_checkpoint(task) then
        local rb_ok, rb_code, rb_err = self:_execute_dual_tree_rollback(proj, task, op, opts)
        if not rb_ok then
            if rb_code == "target_not_reached" then
                return false, rb_err
            elseif rb_code == "stale" then
                WStore.clear_task_pending_op(user_id, task._id, op.op_id)
            else
                WStore.clear_task_pending_op(user_id, task._id, op.op_id, {
                    status = "needs_human",
                    blocked_reason = rb_code or "rollback_error",
                })
                self:publish_task(task._id)
            end
            return false, rb_err
        end
    end

    local terminal_status = op.kind == "split" and "split" or "dropped"
    local split_ids = {}
    if op.kind == "split" then
        for _, sub in ipairs(op.sub_tasks or {}) do
            split_ids[#split_ids + 1] = sub.id
            WStore.upsert_task_once({
                _id = sub.id,
                user_id = user_id,
                username = username,
                project_id = task.project_id,
                milestone_id = sub.milestone_id or task.milestone_id or "",
                title = sub.title,
                description = sub.description or "",
                acceptance_criteria = sub.acceptance_criteria or "",
                flow_mode = sub.flow_mode or "standard",
                order = sub.order,
                stage = "pending_approval",
                round = 1,
                status = "pending_approval",
                blocked_reason = "",
                plan_content = "",
                plan_version = 1,
                review_summary = "",
                parent_task_id = task._id,
                source_proposal_id = op.source_proposal_id or "",
            })
        end
    end

    local set_terminal = {
        status = terminal_status,
        blocked_reason = "",
        revision = (task.revision or 1) + 1,
    }
    if op.kind == "split" then
        set_terminal.split_into_task_ids = split_ids
    end
    local cleared = WStore.clear_task_pending_op(user_id, task._id, op.op_id, set_terminal)
    if not cleared then
        local latest = WStore.get_task(user_id, task._id)
        if not latest or latest.status ~= terminal_status then
            return false, "任务终态写入未确认，请重试"
        end
    end

    if type(op.source_proposal_id) == "string" and op.source_proposal_id ~= "" then
        pcall(WStore.mark_proposal_approved_idempotent, user_id, op.source_proposal_id)
        self:publish_proposal(op.source_proposal_id)
    end

    if has_base_checkpoint(task) then
        local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
        if ok_root and type(project_root) == "string" then
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
            pcall(GitCheckpoint.delete_checkpoint, project_root, repo_dir, task.base_checkpoint_id)
        end
        pcall(WStore.clear_task_fields, user_id, task._id, { base_checkpoint_id = "" })
    end

    self:publish_task(task._id)
    for _, sid in ipairs(split_ids) do
        self:publish_task(sid)
    end
    if not (type(opts) == "table" and opts.defer_dispatch == true) then
        self:try_dispatch_next(task.project_id)
    end
    return true, nil
end

---@param proposal table
---@return boolean ok
---@return string? err_message
function Workflow:execute_proposal_pending_op(proposal)
    local op = type(proposal) == "table" and proposal.pending_op or nil
    if type(op) ~= "table" then return true, nil end
    local user_id, username = self:_identity()
    local kind = op.proposal_kind or proposal.kind
    local payload = type(op.payload) == "table" and op.payload or {}
    local changed_task_id = nil

    if kind == "update_proposal" then
        local proj = WStore.get_project(user_id, proposal.project_id)
        if not proj then
            WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, { status = "rejected" })
            return false, "所属工作台项目不存在"
        end
        if type(payload.proposal_doc) == "string" and proj.proposal_doc ~= payload.proposal_doc then
            local ok_u = WStore.update_project_cas(user_id, proj._id, proj.revision, {
                proposal_doc = payload.proposal_doc,
            })
            if not ok_u then
                return false, "项目状态已并发变更，请重试采纳提案"
            end
            self:publish_project(proj._id)
        end
    elseif kind == "add_milestone" then
        local mid = assert(type(op.target_id) == "string" and op.target_id ~= "" and op.target_id, "缺少确定性里程碑 ID")
        WStore.upsert_milestone_once({
            _id = mid,
            user_id = user_id,
            project_id = proposal.project_id,
            title = tostring(payload.title or "新里程碑"),
            goal = tostring(payload.goal or ""),
            order = math.tointeger(payload.order) or 1,
            status = "draft",
            source_proposal_id = proposal._id,
        })
        self:publish_project(proposal.project_id)
    elseif kind == "add_task" then
        local tid = assert(type(op.target_id) == "string" and op.target_id ~= "" and op.target_id, "缺少确定性任务 ID")
        WStore.upsert_task_once({
            _id = tid,
            user_id = user_id,
            username = username,
            project_id = proposal.project_id,
            milestone_id = tostring(payload.milestone_id or ""),
            title = tostring(payload.title or "新任务"),
            description = tostring(payload.description or ""),
            acceptance_criteria = tostring(payload.acceptance_criteria or ""),
            flow_mode = VALID_FLOW_MODES[payload.flow_mode] and payload.flow_mode or "standard",
            order = math.tointeger(payload.order) or 1,
            stage = "pending_approval",
            round = 1,
            status = "pending_approval",
            blocked_reason = "",
            plan_content = "",
            plan_version = 1,
            review_summary = "",
            source_proposal_id = proposal._id,
        })
        changed_task_id = tid
    elseif kind == "update_task" then
        local tid = op.target_id or proposal.source_task_id
        local task = WStore.get_task(user_id, tid)
        if not task then
            WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, { status = "rejected" })
            return false, "目标任务不存在"
        end
        local expected_rev = math.tointeger(op.target_task_revision) or math.tointeger(proposal.target_task_revision)
        if task.source_proposal_id ~= proposal._id then
            local editable, _, edit_err = check_task_editable(task)
            if not editable then
                WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id)
                return false, edit_err
            end
            if expected_rev and task.revision ~= expected_rev then
                WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id)
                return false, "目标任务已发生变更，该修改提案已过期"
            end
            local next_fields = {
                source_proposal_id = proposal._id,
            }
            local substantive = false
            if type(payload.title) == "string" and payload.title ~= "" then
                next_fields.title = payload.title
                if payload.title ~= task.title then substantive = true end
            end
            if type(payload.description) == "string" then
                next_fields.description = payload.description
                if payload.description ~= task.description then substantive = true end
            end
            if type(payload.acceptance_criteria) == "string" then
                next_fields.acceptance_criteria = payload.acceptance_criteria
                if payload.acceptance_criteria ~= task.acceptance_criteria then substantive = true end
            end
            if type(payload.plan_content) == "string" then
                next_fields.plan_content = payload.plan_content
                if payload.plan_content ~= task.plan_content then substantive = true end
            end
            if VALID_FLOW_MODES[payload.flow_mode] then
                next_fields.flow_mode = payload.flow_mode
            end
            if substantive then
                local has_nonempty_plan = type(payload.plan_content) == "string"
                    and payload.plan_content:match("%S") ~= nil
                apply_substantive_edit_transition(task, has_nonempty_plan, next_fields)
            end
            local updated = WStore.update_task_cas(user_id, task._id, task.revision, next_fields)
            if not updated then
                WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id)
                return false, "目标任务已发生并发变更，请重新核对提案"
            end
            changed_task_id = task._id
        end
    else
        return false, "不支持在此恢复的提案类型: " .. tostring(kind)
    end

    local cleared = WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, {
        status = "approved",
        revision = (proposal.revision or 1) + 1,
    })
    if not cleared then
        local latest = WStore.get_proposal(user_id, proposal._id)
        if not latest or latest.status ~= "approved" or type(latest.pending_op) == "table" then
            return false, "提案终态写入未确认，请重试"
        end
    end
    self:publish_proposal(proposal._id)
    if changed_task_id then
        self:publish_task(changed_task_id)
    end
    return true, nil
end

--------------------------------------------------------------------------------
-- 正式业务入口：项目管理
--------------------------------------------------------------------------------

function Workflow:list_projects()
    local user_id = self.app.identity.user_id
    local rows = WStore.list_projects(user_id)
    local out = {}
    for _, proj in ipairs(rows) do
        if type(proj.pending_op) ~= "table" or proj.pending_op.kind ~= "delete_project" then
            out[#out + 1] = Workflow.to_proto_project(proj)
        end
    end
    return { ret = error_code.succ, projects = out }
end

function Workflow:get_project_detail(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then
        return failure(error_code.fail, "工作台项目不存在")
    end
    local milestones, tasks, proposals, runs = {}, {}, {}, {}
    for _, m in ipairs(WStore.list_milestones(user_id, proj._id)) do
        milestones[#milestones + 1] = Workflow.to_proto_milestone(m)
    end
    for _, t in ipairs(WStore.list_tasks(user_id, proj._id)) do
        tasks[#tasks + 1] = Workflow.to_proto_task(t)
        for _, r in ipairs(WStore.list_runs(user_id, t._id)) do
            runs[#runs + 1] = Workflow.to_proto_run(r)
        end
    end
    for _, p in ipairs(WStore.list_proposals(user_id, proj._id)) do
        proposals[#proposals + 1] = Workflow.to_proto_proposal(p)
    end
    return {
        ret = error_code.succ,
        project = Workflow.to_proto_project(proj),
        milestones = milestones,
        tasks = tasks,
        proposals = proposals,
        runs = runs,
    }
end

function Workflow:create_project(args)
    local user_id, username = self:_identity()
    local name = type(args.name) == "string" and (args.name:match("^%s*(.-)%s*$") or "") or ""
    if not Workspace.valid_name(name) then
        return failure(error_code.invalid_param, "请输入有效的单个项目名称")
    end
    local role_bindings, rb_err = Workflow.validate_role_bindings(args.role_bindings)
    if not role_bindings then
        return failure(error_code.invalid_param, rb_err)
    end
    for _, existing in ipairs(WStore.list_projects(user_id)) do
        if existing.name == name and existing.status ~= "archived" then
            return failure(error_code.invalid_param, "工作台已存在同名项目，请更换名称")
        end
    end
    local existing_catalog = require("agent.projects").list(self.app, "workbench")
    for _, entry in ipairs(existing_catalog) do
        if entry.cloud_project == name then
            return failure(error_code.invalid_param, "工作台已存在同名项目，请更换名称")
        end
    end

    local project_id = WStore.make_project_id()
    local storage_key = WStore.make_storage_key()
    local cloud_project_id = "project/" .. storage_key
    local op_id = WStore.make_op_id()
    local doc = WStore.insert_project({
        _id = project_id,
        user_id = user_id,
        username = username,
        status = "proposal",
        name = name,
        proposal_doc = type(args.proposal_doc) == "string" and args.proposal_doc or "",
        cloud_project_id = cloud_project_id,
        storage_key = storage_key,
        role_bindings = role_bindings,
        confirm_before_implement = args.confirm_before_implement == true,
        planner_session_id = "",
        pending_op = {
            op_id = op_id,
            kind = "create_workspace",
            storage_key = storage_key,
            cloud_project_id = cloud_project_id,
        },
        revision = 1,
    })
    local ok_exec, err_msg = self:execute_project_pending_op(doc)
    if not ok_exec then
        return failure(error_code.fail, err_msg or "创建工作台项目失败")
    end
    local fresh = WStore.get_project(user_id, project_id)
    self:publish_project(project_id)
    return { ret = error_code.succ, project = fresh, proto_project = Workflow.to_proto_project(fresh) }
end

function Workflow:update_project(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    if type(proj.pending_op) == "table" then
        return failure(error_code.server_busy, "项目存在未完成的结构变更，请稍后再试", true)
    end
    local fields = {}
    if type(args.proposal_doc) == "string" then
        fields.proposal_doc = args.proposal_doc
    end
    if args.role_bindings ~= nil then
        local normalized, rb_err = Workflow.validate_role_bindings(args.role_bindings)
        if not normalized then
            return failure(error_code.invalid_param, rb_err)
        end
        fields.role_bindings = normalized
    end
    if args.confirm_before_implement ~= nil then
        fields.confirm_before_implement = args.confirm_before_implement == true
    end
    if next(fields) == nil then
        return { ret = error_code.succ, project = proj, proto_project = Workflow.to_proto_project(proj) }
    end
    local ok_cas = WStore.update_project_cas(user_id, proj._id, proj.revision, fields)
    if not ok_cas then
        return failure(error_code.fail, "项目状态已并发变更，请刷新后重试")
    end
    local fresh = WStore.get_project(user_id, proj._id)
    self:publish_project(proj._id)
    return { ret = error_code.succ, project = fresh, proto_project = Workflow.to_proto_project(fresh) }
end

function Workflow:approve_proposal_doc(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    if proj.status ~= "proposal" then
        return failure(error_code.invalid_param, "仅立项中的项目可以批准立项")
    end
    local fields = { status = "active" }
    if type(args.proposal_doc) == "string" then
        fields.proposal_doc = args.proposal_doc
    end
    local ok_cas = WStore.update_project_cas(user_id, proj._id, proj.revision, fields)
    if not ok_cas then
        return failure(error_code.fail, "项目状态已变更，请刷新后重试")
    end
    local fresh = WStore.get_project(user_id, proj._id)
    self:publish_project(proj._id)
    self:try_dispatch_next(proj._id)
    return { ret = error_code.succ, project = fresh, proto_project = Workflow.to_proto_project(fresh) }
end

function Workflow:archive_project(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    local tasks = WStore.list_tasks(user_id, proj._id)
    if Workflow.is_project_occupied(tasks) then
        return failure(error_code.server_busy, "项目存在占用状态的任务或未确认沙盒，无法归档", true)
    end
    local ok_cas = WStore.update_project_cas(user_id, proj._id, proj.revision, { status = "archived" })
    if not ok_cas then
        return failure(error_code.fail, "项目状态已变更，请刷新后重试")
    end
    local fresh = WStore.get_project(user_id, proj._id)
    self:publish_project(proj._id)
    return { ret = error_code.succ, project = fresh, proto_project = Workflow.to_proto_project(fresh) }
end

function Workflow:open_planner_session(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    if type(proj.planner_session_id) == "string" and proj.planner_session_id ~= "" then
        local existing = self.app.sessions[proj.planner_session_id]
        if existing and not existing.storage_failed then
            if existing.unloaded then
                pcall(Persistence.reload, self.app, existing)
                existing = self.app.sessions[proj.planner_session_id]
            end
            if existing and not existing.storage_failed then
                return { ret = error_code.succ, session_id = existing.id, chat_session = existing:snapshot() }
            end
        end
    end
    if not self.app.model_provider then
        local ok_p, doc = pcall(Persistence.model_provider)
        if ok_p and doc then
            self.app.model_provider = doc
            self.app.model_provider_loaded = true
        end
    end
    if not self.app.model_provider then
        return failure(error_code.fail, "Agent 管理员尚未配置模型服务，无法启动规划指挥官")
    end
    local binding = Pipeline.resolve_role_binding(self.app, proj, "planner")
    local model_id = (binding.model_id ~= "" and Provider.contains(self.app.model_provider, binding.model_id))
        and binding.model_id or self.app:default_model_id()
    if model_id == "" then
        return failure(error_code.fail, "没有可用的内置模型，请先在管理员配置中设置默认模型")
    end
    local effort = binding.reasoning_effort ~= "" and binding.reasoning_effort
        or self.app:default_reasoning_effort_for(model_id)
    local ok_s, sess = pcall(
        AgentSession.new,
        AgentSession,
        self.app,
        model_id,
        nil,
        proj.name,
        effort,
        KernelRegistry.DEFAULT,
        false,
        {
            project_id = proj.cloud_project_id,
            scope = "workbench",
            workflow_role = "planner",
            workflow_project_id = proj._id,
        }
    )
    if not ok_s or not sess then
        return failure(error_code.call_fail, "创建规划指挥官会话失败", true)
    end
    sess.title = proj.name .. " · 规划指挥官"
    sess.title_locked = true
    self.app.sessions[sess.id] = sess
    table.insert(self.app.session_order, 1, sess.id)
    WStore.update_project_cas(user_id, proj._id, proj.revision, { planner_session_id = sess.id })
    local snap = sess:snapshot()
    pcall(self.app.publish, self.app, "AgentSessionUpdatedNtf", { chat_session = snap })
    self:publish_project(proj._id)
    return { ret = error_code.succ, session_id = sess.id, chat_session = snap }
end

function Workflow:delete_project(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args.project_id)
    if not proj then
        return failure(error_code.fail, "工作台项目不存在")
    end
    if type(proj.pending_op) == "table" then
        if proj.pending_op.kind ~= "delete_project" then
            return failure(error_code.server_busy, "项目存在未完成的初始化操作，请稍后重试", true)
        end
        local ok_exec, err_msg = self:execute_project_pending_op(proj)
        if not ok_exec then return failure(error_code.call_fail, err_msg or "项目清理未完成，请重试", true) end
        self:publish_project(proj._id, true)
        return { ret = error_code.succ }
    end
    local tasks = WStore.list_tasks(user_id, proj._id)
    if Workflow.is_project_occupied(tasks) then
        return failure(error_code.server_busy, "项目存在进行中、待确认、已开工暂停或未确认沙盒的任务，无法删除", true)
    end
    for _, session in pairs(self.app.sessions) do
        if session.project_id == proj.cloud_project_id and session.run then
            return failure(error_code.server_busy, "项目有正在进行的规划对话，请先停止后再删除", true)
        end
    end
    local op_id = WStore.make_op_id()
    local ok_cas = WStore.update_project_cas(user_id, proj._id, proj.revision, {
        pending_op = {
            op_id = op_id,
            kind = "delete_project",
            cloud_project_id = proj.cloud_project_id,
            storage_key = proj.storage_key,
        },
    })
    if not ok_cas then
        return failure(error_code.fail, "项目状态已变化，请刷新后重试")
    end
    local updated = WStore.get_project(user_id, proj._id)
    local ok_exec, err_msg = self:execute_project_pending_op(updated)
    if not ok_exec then
        return failure(error_code.call_fail, err_msg or "删除工作台项目未完成，请重试", true)
    end
    self:publish_project(proj._id, true)
    return { ret = error_code.succ }
end

--------------------------------------------------------------------------------
-- 正式业务入口：里程碑与任务全生命周期
--------------------------------------------------------------------------------

function Workflow:create_milestone(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    local title = type(args.title) == "string" and (args.title:match("^%s*(.-)%s*$") or "") or ""
    if title == "" or #title > 256 or not utf8.len(title) then
        return failure(error_code.invalid_param, "里程碑标题无效")
    end
    local existing = WStore.list_milestones(user_id, proj._id)
    local doc = WStore.upsert_milestone_once({
        _id = WStore.make_milestone_id(),
        user_id = user_id,
        project_id = proj._id,
        title = title,
        goal = type(args.goal) == "string" and args.goal or "",
        order = math.tointeger(args.order) or (#existing + 1),
        status = "draft",
        source_proposal_id = "",
    })
    self:publish_project(proj._id)
    return { ret = error_code.succ, milestone = doc, proto_milestone = Workflow.to_proto_milestone(doc) }
end

function Workflow:update_milestone(args)
    local user_id = self.app.identity.user_id
    local ms = WStore.get_milestone(user_id, args and args.milestone_id)
    if not ms then return failure(error_code.fail, "目标里程碑不存在") end
    local fields = {}
    if type(args.title) == "string" and args.title:match("%S") then
        fields.title = args.title:match("^%s*(.-)%s*$")
    end
    if type(args.goal) == "string" then fields.goal = args.goal end
    if math.tointeger(args.order) then fields.order = math.tointeger(args.order) end
    if type(args.status) == "string" and args.status ~= "" then
        if not VALID_MILESTONE_STATUSES[args.status] then
            return failure(error_code.invalid_param, "无效的里程碑状态")
        end
        fields.status = args.status
    end
    if next(fields) == nil then
        return { ret = error_code.succ, milestone = ms, proto_milestone = Workflow.to_proto_milestone(ms) }
    end
    local ok_cas = WStore.update_milestone_cas(user_id, ms._id, ms.revision, fields)
    if not ok_cas then return failure(error_code.fail, "里程碑状态已变更，请刷新后重试") end
    local fresh = WStore.get_milestone(user_id, ms._id)
    self:publish_project(ms.project_id)
    return { ret = error_code.succ, milestone = fresh, proto_milestone = Workflow.to_proto_milestone(fresh) }
end

function Workflow:create_task(args)
    local user_id, username = self:_identity()
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    local title = type(args.title) == "string" and (args.title:match("^%s*(.-)%s*$") or "") or ""
    if title == "" or #title > 256 or not utf8.len(title) then
        return failure(error_code.invalid_param, "任务标题无效")
    end
    local flow_mode = type(args.flow_mode) == "string" and args.flow_mode ~= "" and args.flow_mode or "standard"
    if not VALID_FLOW_MODES[flow_mode] then
        return failure(error_code.invalid_param, "无效的任务流程模式")
    end
    local existing = WStore.list_tasks(user_id, proj._id)
    local doc = WStore.upsert_task_once({
        _id = WStore.make_task_id(),
        user_id = user_id,
        username = username,
        project_id = proj._id,
        milestone_id = type(args.milestone_id) == "string" and args.milestone_id or "",
        title = title,
        description = type(args.description) == "string" and args.description or "",
        acceptance_criteria = type(args.acceptance_criteria) == "string" and args.acceptance_criteria or "",
        flow_mode = flow_mode,
        order = math.tointeger(args.order) or (#existing + 1),
        stage = "pending_approval",
        round = 1,
        status = "pending_approval",
        blocked_reason = "",
        plan_content = "",
        plan_version = 1,
        review_summary = "",
        source_proposal_id = "",
    })
    self:publish_task(doc._id)
    return { ret = error_code.succ, task = doc, proto_task = Workflow.to_proto_task(doc) }
end

---编辑任务定义或方案正文：实质修改自动递增 `plan_version` 使旧版本审稿结论失效，绝不覆盖原 `base_checkpoint_id`。
function Workflow:update_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    local editable, edit_code, edit_err, edit_retryable = check_task_editable(task)
    if not editable then
        return failure(edit_code, edit_err, edit_retryable)
    end
    if args.expected_revision ~= nil and task.revision ~= math.tointeger(args.expected_revision) then
        return failure(error_code.invalid_param, "任务版本已过期，请刷新后重试")
    end
    local fields = {}
    local substantive = false
    if type(args.title) == "string" and args.title:match("%S") then
        local trimmed = args.title:match("^%s*(.-)%s*$")
        if trimmed ~= task.title then
            fields.title = trimmed
            substantive = true
        end
    end
    if type(args.description) == "string" and args.description ~= task.description then
        fields.description = args.description
        substantive = true
    end
    if type(args.acceptance_criteria) == "string" and args.acceptance_criteria ~= task.acceptance_criteria then
        fields.acceptance_criteria = args.acceptance_criteria
        substantive = true
    end
    if type(args.plan_content) == "string" and args.plan_content ~= task.plan_content then
        fields.plan_content = args.plan_content
        substantive = true
    end
    if type(args.milestone_id) == "string" then
        fields.milestone_id = args.milestone_id
    end
    if type(args.flow_mode) == "string" and args.flow_mode ~= "" then
        if not VALID_FLOW_MODES[args.flow_mode] then
            return failure(error_code.invalid_param, "无效的流程模式")
        end
        fields.flow_mode = args.flow_mode
    end
    if math.tointeger(args.order) then
        fields.order = math.tointeger(args.order)
    end
    if substantive then
        local has_nonempty_plan = type(args.plan_content) == "string"
            and args.plan_content:match("%S") ~= nil
        apply_substantive_edit_transition(task, has_nonempty_plan, fields)
    end
    if next(fields) == nil then
        return { ret = error_code.succ, task = task, proto_task = Workflow.to_proto_task(task) }
    end
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, fields)
    if not ok_cas then return failure(error_code.fail, "任务状态已并发变更，请刷新后重试") end
    local fresh = WStore.get_task(user_id, task._id)
    self:publish_task(task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

function Workflow:approve_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "pending_approval" and task.status ~= "draft" then
        return failure(error_code.invalid_param, "当前任务状态不可批准入队")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then return failure(error_code.fail, "所属工作台项目不存在") end
    if proj.status ~= "active" then
        return failure(error_code.invalid_param, "请先批准项目立项后再启动任务")
    end
    local flow_mode = type(args.flow_mode) == "string" and args.flow_mode ~= ""
        and args.flow_mode or task.flow_mode or "standard"
    if not VALID_FLOW_MODES[flow_mode] then
        return failure(error_code.invalid_param, "无效的任务流程模式")
    end
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        flow_mode = flow_mode,
        status = "queued",
        blocked_reason = "",
    })
    if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
    self:publish_task(task._id)
    self:try_dispatch_next(task.project_id)
    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---暂停任务：等待终止屏障确认；已存在 `base_checkpoint_id` 或 `active_exec` 时暂停后仍占用项目绝不拉下一条！
function Workflow:pause_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if task.status ~= "queued" and task.status ~= "running"
        and task.status ~= "cooling_down" and task.status ~= "pending_start" then
        return failure(error_code.invalid_param, "当前任务状态不可暂停")
    end

    if task.status == "running" or task.status == "cooling_down" then
        local term_state = self:_stop_active_task_and_wait(task._id, "pause")
        task = WStore.get_task(user_id, task._id)
        if not task then return failure(error_code.fail, "目标任务不存在") end
        if term_state == "unconfirmed" or has_active_exec(task) or task.blocked_reason == "remote_stop_unconfirmed" then
            return failure(error_code.call_fail,
                "远端沙盒退出状态未确认，已保留现场并转人工核实，禁止暂停放行或回滚", false)
        end
    end

    local ok_set = WStore.clear_task_fields(user_id, task._id, { cooldown_until = "" }, {
        status = "paused",
        blocked_reason = "",
        revision = (task.revision or 1) + 1,
    })
    if not ok_set then return failure(error_code.fail, "暂停任务写入未确认，请重试") end
    local fresh = WStore.get_task(user_id, task._id)
    self:publish_task(task._id)

    -- 严格暂停占用规则：仅当尚未开始编码（无 base_checkpoint_id 且无 active_exec）时，才允许拉起下一条！
    if fresh and not has_base_checkpoint(fresh) and not has_active_exec(fresh) then
        self:try_dispatch_next(fresh.project_id)
    end
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---恢复已暂停任务。
function Workflow:resume_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "paused" then
        return failure(error_code.invalid_param, "仅已暂停的任务可以恢复")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务存在未确认销毁的旧沙盒，请先核实销毁", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    local slot_ok, slot_code, slot_err, slot_retry = self:_ensure_project_slot_available(proj, task._id)
    if not slot_ok then
        return failure(slot_code, slot_err, slot_retry)
    end

    if task.stage == "pending_approval" then
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision,
            { status = "queued", blocked_reason = "" })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        self:try_dispatch_next(task.project_id)
    elseif task.stage == "pending_start" then
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision,
            { status = "pending_start", blocked_reason = "" })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
    elseif task.stage == "implement" then
        -- 老板显式恢复已暂停的编码任务：重置 implement_dispatched=false 与 current_run_id（保留原 base_checkpoint_id）重新开新 run_id！
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "running",
            blocked_reason = "",
            implement_dispatched = false,
            current_run_id = "",
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    else
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "running",
            blocked_reason = "",
            current_run_id = "",
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    end
    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---开工前二次确认：`pending_start -> implement`（`standard` 与 `fast_track` 共用）。
function Workflow:confirm_start_implement(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "pending_start" then
        return failure(error_code.invalid_param, "当前任务不在待开工确认状态")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务存在未确认销毁的旧沙盒，请先核实销毁", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    local slot_ok, slot_code, slot_err, slot_retry = self:_ensure_project_slot_available(proj, task._id)
    if not slot_ok then
        return failure(slot_code, slot_err, slot_retry)
    end
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        stage = "implement",
        status = "running",
        blocked_reason = "",
        implement_dispatched = false,
        current_run_id = "",
        step_auto_resume_count = 0,
    })
    if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
    self:publish_task(task._id)
    Pipeline.run_task_loop(self, task._id)
    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---老板验收通过：先写库 `done` 确认后再删 `wf-*-base`，最后统一调 `try_dispatch_next`。
function Workflow:accept_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "awaiting_acceptance" then
        return failure(error_code.invalid_param, "仅待验收任务可以确认通过")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，无法完成验收", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        status = "done",
        blocked_reason = "",
    })
    if not ok_cas then return failure(error_code.fail, "验收写入未确认，请刷新后重试") end

    if proj and has_base_checkpoint(task) then
        local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
        if ok_root and type(project_root) == "string" then
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
            pcall(GitCheckpoint.delete_checkpoint, project_root, repo_dir, task.base_checkpoint_id)
        end
        pcall(WStore.clear_task_fields, user_id, task._id, { base_checkpoint_id = "" })
    end

    self:publish_task(task._id)
    self:try_dispatch_next(task.project_id)
    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---老板验收打回（附返工说明）：追加 `change_notes`，严格保留原 `wf-*-base` 绝不覆盖，新开 run 重入 `implement`。
function Workflow:reject_acceptance(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "awaiting_acceptance" then
        return failure(error_code.invalid_param, "仅待验收任务可以打回返工")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核实销毁", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    local slot_ok, slot_code, slot_err, slot_retry = self:_ensure_project_slot_available(proj, task._id)
    if not slot_ok then
        return failure(slot_code, slot_err, slot_retry)
    end
    local note = type(args.note) == "string" and (args.note:match("^%s*(.-)%s*$") or "") or ""
    if note == "" then
        return failure(error_code.invalid_param, "打回返工时请填写修改意见")
    end
    local notes = type(task.change_notes) == "table" and table.deep_copy(task.change_notes) or {}
    notes[#notes + 1] = { note = note, created_at = WStore.now_ms(), source = "reject_acceptance" }

    -- 严禁修改或清空 task.base_checkpoint_id，保证最终 Diff 涵盖首次与返工全部改动；清 current_run_id 杜绝误用首次提交结果！
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        stage = "implement",
        status = "running",
        blocked_reason = "",
        implement_dispatched = false,
        current_run_id = "",
        change_notes = notes,
        step_auto_resume_count = 0,
    })
    if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
    self:publish_task(task._id)
    Pipeline.run_task_loop(self, task._id)
    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---在途需求变更：追加 `change_notes`；未开工任务仅记录意见并保持原状态，绝不借 `change_requested` 绕过审批、门禁或项目串行施工槽。
function Workflow:request_task_change(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status == "done" or task.status == "split" or task.status == "dropped" then
        return failure(error_code.invalid_param, "已终结任务不可提交在途变更")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    local note = type(args.note) == "string" and (args.note:match("^%s*(.-)%s*$") or "") or ""
    if note == "" then
        return failure(error_code.invalid_param, "请填写变更说明")
    end

    if task.status == "running" or task.status == "cooling_down" then
        local term_state = self:_stop_active_task_and_wait(task._id, "change_requested")
        task = WStore.get_task(user_id, task._id)
        if not task then return failure(error_code.fail, "目标任务不存在") end
        if term_state == "unconfirmed" or has_active_exec(task) or task.blocked_reason == "remote_stop_unconfirmed" then
            -- 仍记录用户的变更意见，但保持 remote_stop_unconfirmed 阻断，不掩盖未确认风险。
            local notes = type(task.change_notes) == "table" and table.deep_copy(task.change_notes) or {}
            notes[#notes + 1] = { note = note, created_at = WStore.now_ms(), source = "change_request" }
            WStore.update_task_cas(user_id, task._id, task.revision, { change_notes = notes })
            self:publish_task(task._id)
            return failure(error_code.call_fail,
                "已记录变更意见，但远端沙盒退出未确认，请先核实销毁旧沙盒后再继续", false)
        end
    end

    local notes = type(task.change_notes) == "table" and table.deep_copy(task.change_notes) or {}
    notes[#notes + 1] = { note = note, created_at = WStore.now_ms(), source = "change_request" }

    -- 若任务存在未确认销毁的旧沙盒，仅追加变更意见，绝不掩盖原阻断状态。
    if has_active_exec(task) then
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, { change_notes = notes })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        local fresh = WStore.get_task(user_id, task._id)
        self:publish_task(task._id)
        return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
    end

    -- 未开工（草稿/待审批/排队中/未开工暂停）或快车道待开工确认：保留原状态，不转 needs_human，绝不赋予直接编码资格！
    local keep_original_status = task.status == "draft"
        or task.status == "pending_approval"
        or task.status == "queued"
        or (task.status == "paused" and not is_implement_entered(task))
        or (task.status == "pending_start" and task.flow_mode == "fast_track")
    if keep_original_status then
        local fields = { change_notes = notes }
        if task.stage == "review_loop" or task.stage == "self_review" or task.stage == "final_review" then
            fields.plan_version = (task.plan_version or 1) + 1
            fields.stage = "draft_plan"
            fields.round = 1
            fields.current_run_id = ""
        end
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, fields)
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        local fresh = WStore.get_task(user_id, task._id)
        self:publish_task(task._id)
        return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
    end

    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        status = "needs_human",
        blocked_reason = "change_requested",
        change_notes = notes,
    })
    if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
    local fresh = WStore.get_task(user_id, task._id)
    self:publish_task(task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---核实并确认销毁残留的独占可写沙盒 `active_exec`（严禁无退出证据强制清锁，亦禁止销毁当前活跃运行中的沙盒）。
function Workflow:retry_destroy_active_exec(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if not has_active_exec(task) then
        return { ret = error_code.succ, state = "cleared", task = task, proto_task = Workflow.to_proto_task(task) }
    end
    if self.running_tasks[task._id] or self.active_runs[task._id] then
        return failure(error_code.server_busy, "任务当前正在执行中，请先通过暂停或停止入口中止后再核查沙盒", true)
    end
    local ae = task.active_exec
    if task.status == "running" and ae.state ~= "unconfirmed" then
        return failure(error_code.server_busy, "任务处于正常运行状态，请先暂停任务后再核查旧沙盒", true)
    end
    if ae.state == "starting" then
        local cleared = WStore.clear_task_active_exec_if(user_id, task._id, ae.exec_id, {
            implement_dispatched = false,
        })
        if not cleared then
            return failure(error_code.call_fail, "清理启动锁未确认，请重试", true)
        end
        self:_clear_matching_codex_exec(ae.exec_id)
        local fresh = WStore.get_task(user_id, task._id)
        self:publish_task(task._id)
        return { ret = error_code.succ, state = "cleared", task = fresh, proto_task = Workflow.to_proto_task(fresh) }
    end
    if type(ae.pod_name) ~= "string" or ae.pod_name == ""
        or type(ae.pod_uid) ~= "string" or ae.pod_uid == "" then
        return failure(error_code.call_fail, "旧沙盒实例坐标缺失，无法确认销毁，已保持锁定保护工作区", false)
    end
    local confirm_state, derr = Runtime.release_and_confirm({
        template = ae.template_name,
        lease_key = ae.lease_key,
        pod_name = ae.pod_name,
        pod_uid = ae.pod_uid,
        display_name = "wf-recover-" .. task._id,
    }, config.tools or {})
    if confirm_state ~= "confirmed_destroyed" then
        pcall(WStore.update_task_active_exec_if, user_id, task._id, ae.exec_id, { state = "unconfirmed" })
        self:publish_task(task._id)
        return failure(error_code.call_fail, derr or "仍无法确认旧沙盒已销毁，已保持现场锁定", true)
    end
    local cleared = WStore.clear_task_active_exec_if(user_id, task._id, ae.exec_id)
    if not cleared then
        return failure(error_code.call_fail, "清理任务执行锁未确认，请重试", true)
    end
    self:_clear_matching_codex_exec(ae.exec_id)
    self.cooldown:notify_sandbox_freed()
    local fresh = WStore.get_task(user_id, task._id)
    self:publish_task(task._id)
    return { ret = error_code.succ, state = "cleared", task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---@param exec_id string
function Workflow:_clear_matching_codex_exec(exec_id)
    local codex_status = self.app.cli_auth_status and self.app.cli_auth_status.codex or nil
    if type(codex_status) == "table" and type(codex_status.active_exec) == "table"
        and codex_status.active_exec.exec_id == exec_id then
        local ok_c, cleared = pcall(Persistence.clear_codex_active_exec_if, self.app, exec_id)
        if ok_c and cleared then
            codex_status.active_exec = nil
        end
    end
end

---`needs_human` 人工恢复入口：严格按 `blocked_reason` 校验合法去向，复用项目施工槽校验，凡进入 `implement` 均须已进入编码或经统一开工门禁。
function Workflow:recover_needs_human(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args and args.task_id)
    if not task then return failure(error_code.fail, "目标任务不存在") end
    if task.status ~= "needs_human" then
        return failure(error_code.invalid_param, "当前任务不在人工介入状态")
    end
    if type(task.pending_op) == "table" then
        return failure(error_code.server_busy, "任务存在未完成的结构变更操作，请先完成原操作重试", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务存在未确认销毁的独占沙盒，请先执行「重新检查并销毁旧沙盒」", true)
    end
    if task.stage == "pending_approval" then
        return failure(error_code.invalid_param, "未批准入队的任务无法通过人工恢复直接启动")
    end
    local proj = WStore.get_project(user_id, task.project_id)
    local slot_ok, slot_code, slot_err, slot_retry = self:_ensure_project_slot_available(proj, task._id)
    if not slot_ok then
        return failure(slot_code, slot_err, slot_retry)
    end

    local action = type(args.action) == "string" and args.action or ""
    local reason = task.blocked_reason or ""
    local note = type(args.note) == "string" and (args.note:match("^%s*(.-)%s*$") or "") or ""
    local notes = type(task.change_notes) == "table" and table.deep_copy(task.change_notes) or {}
    if note ~= "" then
        notes[#notes + 1] = { note = note, created_at = WStore.now_ms(), source = "needs_human_" .. action }
    end

    -- 1. 凭据过期专项恢复：先核验对应角色内核已重新授权；编码阶段仍须显式 continue_implement。
    if reason == "cli_auth_expired" then
        local role = task.stage == "implement" and "developer"
            or (task.stage == "review_loop" and "reviewer"
                or (task.stage == "final_review" and "final_reviewer" or "drafter"))
        local binding = Pipeline.resolve_role_binding(self.app, proj, role)
        if binding.kernel_type ~= KernelRegistry.DEFAULT then
            local view = CliAuth.view_kernel(self.app, binding.kernel_type)
            if not view.authorized then
                return failure(error_code.invalid_param, "对应外部内核仍未完成授权，请先重新登录")
            end
        end
        if is_implement_entered(task) then
            if action ~= "continue_implement" and action ~= "rollback_and_redo" then
                return failure(error_code.invalid_param, "编码阶段凭据过期恢复必须显式选择继续编码或回滚重做")
            end
        elseif action == "resume_stage" then
            if task.stage == "pending_start" then
                return failure(error_code.invalid_param, "待开工阶段请通过方案或开工确认入口继续")
            end
            local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
                status = "running",
                blocked_reason = "",
                current_run_id = "",
                change_notes = notes,
                step_auto_resume_count = 0,
            })
            if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
            self:publish_task(task._id)
            Pipeline.run_task_loop(self, task._id)
            local fresh = WStore.get_task(user_id, task._id)
            return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
        else
            return failure(error_code.invalid_param, "只读阶段凭据过期恢复请使用 resume_stage")
        end
    end

    -- 2. 方案/审稿类阻塞恢复
    if action == "redraft" then
        if not PLAN_BLOCKED_REASONS[reason] and not IMPLEMENT_BLOCKED_REASONS[reason] then
            return failure(error_code.invalid_param, "当前阻塞原因不支持重新起草")
        end
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "draft_plan",
            round = 1,
            plan_version = (task.plan_version or 1) + 1,
            status = "running",
            blocked_reason = "",
            current_run_id = "",
            change_notes = notes,
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    elseif action == "rereview" then
        if not PLAN_BLOCKED_REASONS[reason] then
            return failure(error_code.invalid_param, "当前阻塞原因不支持直接重审")
        end
        if type(task.plan_content) ~= "string" or not task.plan_content:match("%S") then
            return failure(error_code.invalid_param, "缺少方案正文，无法直接进入互审")
        end
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "review_loop",
            round = 1,
            status = "running",
            blocked_reason = "",
            current_run_id = "",
            change_notes = notes,
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    elseif action == "approve_plan" then
        if not PLAN_BLOCKED_REASONS[reason] then
            return failure(error_code.invalid_param, "当前阻塞原因不支持人工拍板方案")
        end
        if type(task.plan_content) ~= "string" or not task.plan_content:match("%S") then
            return failure(error_code.invalid_param, "缺少方案正文，无法拍板通过")
        end
        if note ~= "" then
            local ok_note = WStore.update_task_cas(user_id, task._id, task.revision, { change_notes = notes })
            if not ok_note then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
            task = WStore.get_task(user_id, task._id)
            if not task then return failure(error_code.fail, "目标任务不存在") end
        end
        local next_status = Pipeline.enter_implement_or_pending_start(self, proj, task)
        if not next_status then
            return failure(error_code.fail, "任务或项目状态已并发变更，请刷新后重试")
        end
        if next_status == "running" then
            Pipeline.run_task_loop(self, task._id)
        end
    elseif action == "continue_implement" then
        if not IMPLEMENT_BLOCKED_REASONS[reason] and reason ~= "cli_auth_expired" then
            return failure(error_code.invalid_param, "当前阻塞原因不支持直接继续编码")
        end
        if not is_implement_entered(task) then
            return failure(error_code.invalid_param, "任务尚未进入编码阶段，禁止直接继续编码，请通过方案审稿或开工确认路径推进")
        end
        -- 保留原 base_checkpoint_id，重置 implement_dispatched=false 与 current_run_id 以开启本次显式确认的新编码 run！
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "implement",
            status = "running",
            blocked_reason = "",
            implement_dispatched = false,
            current_run_id = "",
            change_notes = notes,
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    elseif action == "rollback_and_redo" then
        if not IMPLEMENT_BLOCKED_REASONS[reason] and reason ~= "cli_auth_expired" then
            return failure(error_code.invalid_param, "当前阻塞原因不支持撤回至起点后重做")
        end
        if not has_base_checkpoint(task) then
            return failure(error_code.invalid_param, "任务尚未建立基准快照，无法执行撤回重做")
        end
        local expected_tree = type(args.expected_tree_id) == "string" and args.expected_tree_id or ""
        if expected_tree == "" then
            return failure(error_code.invalid_param, "撤回重做必须提供当前预览 expected_tree_id")
        end
        local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
        if not ok_root then return failure(error_code.fail, "项目目录不可用") end
        local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
        local target_tree, tree_err = GitCheckpoint.read_tree_id(project_root, repo_dir, task.base_checkpoint_id)
        if not target_tree then
            return failure(error_code.fail, tree_err or "任务基准快照不存在")
        end
        local rb_ok, rb_code, rb_err = self:_execute_dual_tree_rollback(proj, task, {
            expected_tree_id = expected_tree,
            target_base_tree_id = target_tree,
        })
        if not rb_ok then
            if rb_code ~= "stale" then
                WStore.update_task_cas(user_id, task._id, task.revision, {
                    blocked_reason = rb_code or "rollback_error",
                })
                self:publish_task(task._id)
            end
            return failure(error_code.fail, rb_err or "回滚工作区失败")
        end
        -- 保留原 base_checkpoint_id，清 implement_dispatched 与 current_run_id 后重新进入 implement！
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "implement",
            status = "running",
            blocked_reason = "",
            implement_dispatched = false,
            current_run_id = "",
            change_notes = notes,
            step_auto_resume_count = 0,
        })
        if not ok_cas then return failure(error_code.fail, "任务状态已变更，请刷新后重试") end
        self:publish_task(task._id)
        Pipeline.run_task_loop(self, task._id)
    else
        return failure(error_code.invalid_param, "不支持的人工恢复动作: " .. tostring(action))
    end

    local fresh = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = fresh, proto_task = Workflow.to_proto_task(fresh) }
end

---正式业务入口：拆分任务（手工拆分与批准 `split_task` 提案统一复用；唯一权威 `workflow_tasks.pending_op`）。
function Workflow:split_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args.task_id)
    if not task then
        return failure(error_code.fail, "目标任务不存在")
    end
    if task.status == "done" or task.status == "split" or task.status == "dropped" then
        return failure(error_code.invalid_param, "已终结任务不可拆分")
    end
    if task.status == "running" or task.status == "cooling_down" then
        return failure(error_code.server_busy, "请先暂停或停止正在运行的任务后再拆分", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核查并销毁旧沙盒", true)
    end
    if type(task.pending_op) == "table" then
        local intent_ok, intent_code, intent_err, intent_retry, intent_opts =
            verify_task_pending_op_intent(task, "split", args)
        if not intent_ok then
            return failure(intent_code, intent_err, intent_retry)
        end
        local ok_exec, err_msg = self:execute_task_pending_op(task, intent_opts)
        if not ok_exec then
            return failure(error_code.fail, err_msg or "拆分任务恢复执行失败", true)
        end
        local final_task = WStore.get_task(user_id, task._id)
        return {
            ret = error_code.succ,
            task = final_task,
            proto_task = Workflow.to_proto_task(final_task),
            sub_task_ids = (final_task or {}).split_into_task_ids or {},
        }
    end
    if args.expected_revision ~= nil and task.revision ~= math.tointeger(args.expected_revision) then
        return failure(error_code.invalid_param, "目标任务已发生变更，请刷新后重试")
    end
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then
        return failure(error_code.fail, "所属工作台项目不存在")
    end

    local sub_tasks, sub_err = Workflow.normalize_sub_tasks(
        args.sub_tasks,
        task.order or 0,
        task.milestone_id,
        task.flow_mode
    )
    if not sub_tasks then
        return failure(error_code.invalid_param, sub_err)
    end

    local has_base = has_base_checkpoint(task)
    local workspace_action = type(args.workspace_action) == "string" and args.workspace_action or ""
    local target_base_tree_id = nil
    local expected_tree_id = type(args.expected_tree_id) == "string" and args.expected_tree_id or ""
    if has_base then
        if workspace_action ~= "keep" and workspace_action ~= "rollback" then
            return failure(error_code.invalid_param, "已开工任务拆分时必须明确选择保留改动或回滚代码")
        end
        if workspace_action == "rollback" then
            if expected_tree_id == "" then
                return failure(error_code.invalid_param, "选择回滚代码时必须提供当前预览 expected_tree_id")
            end
            local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
            if not ok_root then
                return failure(error_code.fail, "项目目录不可用，无法锁定基准快照")
            end
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
            local tree_id, tree_err = GitCheckpoint.read_tree_id(project_root, repo_dir, task.base_checkpoint_id)
            if not tree_id then
                return failure(error_code.fail, tree_err or "任务基准快照不存在，无法回滚")
            end
            target_base_tree_id = tree_id
        end
    else
        workspace_action = "keep"
    end

    local op_id = WStore.make_op_id()
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        pending_op = {
            op_id = op_id,
            kind = "split",
            sub_tasks = sub_tasks,
            workspace_action = workspace_action,
            expected_tree_id = expected_tree_id,
            target_base_tree_id = target_base_tree_id,
            source_proposal_id = type(args.source_proposal_id) == "string" and args.source_proposal_id or "",
        },
    })
    if not ok_cas then
        return failure(error_code.fail, "任务状态已并发变更，请刷新后重试")
    end

    local fresh = WStore.get_task(user_id, task._id)
    local ok_exec, err_msg = self:execute_task_pending_op(fresh)
    if not ok_exec then
        return failure(error_code.fail, err_msg or "拆分任务执行失败")
    end
    local final_task = WStore.get_task(user_id, task._id)
    return {
        ret = error_code.succ,
        task = final_task,
        proto_task = Workflow.to_proto_task(final_task),
        sub_task_ids = (final_task or {}).split_into_task_ids or {},
    }
end

---正式业务入口：作废任务（唯一权威 `workflow_tasks.pending_op`）。
function Workflow:drop_task(args)
    local user_id = self.app.identity.user_id
    local task = WStore.get_task(user_id, args.task_id)
    if not task then
        return failure(error_code.fail, "目标任务不存在")
    end
    if task.status == "done" or task.status == "split" or task.status == "dropped" then
        return failure(error_code.invalid_param, "已终结任务不可作废")
    end
    if task.status == "running" or task.status == "cooling_down" then
        return failure(error_code.server_busy, "请先暂停或停止正在运行的任务后再作废", true)
    end
    if has_active_exec(task) then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核查并销毁旧沙盒", true)
    end
    if type(task.pending_op) == "table" then
        local intent_ok, intent_code, intent_err, intent_retry, intent_opts =
            verify_task_pending_op_intent(task, "drop", args)
        if not intent_ok then
            return failure(intent_code, intent_err, intent_retry)
        end
        local ok_exec, err_msg = self:execute_task_pending_op(task, intent_opts)
        if not ok_exec then
            return failure(error_code.fail, err_msg or "作废任务恢复执行失败", true)
        end
        local final_task = WStore.get_task(user_id, task._id)
        return { ret = error_code.succ, task = final_task, proto_task = Workflow.to_proto_task(final_task) }
    end
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then
        return failure(error_code.fail, "所属工作台项目不存在")
    end

    local has_base = has_base_checkpoint(task)
    local workspace_action = type(args.workspace_action) == "string" and args.workspace_action or ""
    local target_base_tree_id = nil
    local expected_tree_id = type(args.expected_tree_id) == "string" and args.expected_tree_id or ""
    if has_base then
        if workspace_action ~= "keep" and workspace_action ~= "rollback" then
            return failure(error_code.invalid_param, "已开工任务作废时必须明确选择保留改动或回滚代码")
        end
        if workspace_action == "rollback" then
            if expected_tree_id == "" then
                return failure(error_code.invalid_param, "选择回滚代码时必须提供当前预览 expected_tree_id")
            end
            local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
            if not ok_root then
                return failure(error_code.fail, "项目目录不可用，无法锁定基准快照")
            end
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
            local tree_id, tree_err = GitCheckpoint.read_tree_id(project_root, repo_dir, task.base_checkpoint_id)
            if not tree_id then
                return failure(error_code.fail, tree_err or "任务基准快照不存在，无法回滚")
            end
            target_base_tree_id = tree_id
        end
    else
        workspace_action = "keep"
    end

    local op_id = WStore.make_op_id()
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        pending_op = {
            op_id = op_id,
            kind = "drop",
            workspace_action = workspace_action,
            expected_tree_id = expected_tree_id,
            target_base_tree_id = target_base_tree_id,
        },
    })
    if not ok_cas then
        return failure(error_code.fail, "任务状态已并发变更，请刷新后重试")
    end

    local fresh = WStore.get_task(user_id, task._id)
    local ok_exec, err_msg = self:execute_task_pending_op(fresh)
    if not ok_exec then
        return failure(error_code.fail, err_msg or "作废任务执行失败")
    end
    local final_task = WStore.get_task(user_id, task._id)
    return { ret = error_code.succ, task = final_task, proto_task = Workflow.to_proto_task(final_task) }
end

--------------------------------------------------------------------------------
-- 正式业务入口：AI 动态变更提案
--------------------------------------------------------------------------------

---提交 AI 动态变更提案（强制禁含 `workspace_action`，`split_task`/`update_task` 强绑当前 `target_task_revision`）。
function Workflow:create_proposal(args)
    local user_id, username = self:_identity()
    local proj = WStore.get_project(user_id, args and args.project_id)
    if not proj then return failure(error_code.fail, "工作台项目不存在") end
    local kind = type(args.kind) == "string" and args.kind or ""
    if not VALID_PROPOSAL_KINDS[kind] then
        return failure(error_code.invalid_param, "不支持的提案类型: " .. tostring(kind))
    end
    local payload = type(args.payload) == "table" and table.deep_copy(args.payload) or {}
    if payload.workspace_action ~= nil or args.workspace_action ~= nil then
        return failure(error_code.invalid_param, "提案严禁携带 workspace_action，代码保留或回滚仅由用户在审批时决定")
    end

    local source_task_id = type(args.source_task_id) == "string" and args.source_task_id
        or (type(payload.task_id) == "string" and payload.task_id or "")
    local target_task_revision = nil
    if kind == "split_task" or kind == "update_task" then
        if source_task_id == "" then
            return failure(error_code.invalid_param, "拆分或修改任务提案必须指定目标任务 ID")
        end
        local task = WStore.get_task(user_id, source_task_id)
        if not task or task.project_id ~= proj._id then
            return failure(error_code.fail, "目标任务不存在")
        end
        local req_rev = math.tointeger(args.target_task_revision)
        if not req_rev then
            return failure(error_code.invalid_param, "拆分或修改任务提案必须提供 target_task_revision")
        end
        if req_rev ~= task.revision then
            return failure(error_code.invalid_param,
                string.format("target_task_revision 已过期（提供 %d，当前 %d），请重新读取最新状态后再提议",
                    req_rev, task.revision))
        end
        target_task_revision = req_rev
        if kind == "split_task" then
            local normalized, sub_err = Workflow.normalize_sub_tasks(
                payload.sub_tasks,
                task.order or 0,
                task.milestone_id,
                task.flow_mode
            )
            if not normalized then
                return failure(error_code.invalid_param, sub_err)
            end
            payload.sub_tasks = normalized
        end
    end

    local doc = WStore.insert_proposal({
        _id = WStore.make_proposal_id(),
        user_id = user_id,
        username = username,
        project_id = proj._id,
        source_session_id = type(args.source_session_id) == "string" and args.source_session_id or "",
        source_task_id = source_task_id,
        target_task_revision = target_task_revision,
        kind = kind,
        rationale = type(args.rationale) == "string" and args.rationale or "",
        payload = payload,
        status = "pending",
    })
    self:publish_proposal(doc._id)
    return { ret = error_code.succ, proposal = doc, proto_proposal = Workflow.to_proto_proposal(doc) }
end

function Workflow:approve_proposal(args)
    local user_id = self.app.identity.user_id
    local prop = WStore.get_proposal(user_id, args.proposal_id)
    if not prop then
        return failure(error_code.fail, "目标提案不存在")
    end
    if prop.status ~= "pending" then
        return failure(error_code.invalid_param, "该提案已处理，无法重复审批")
    end

    -- 原地重试幂等恢复：已有 pending_op 时直接继续执行原 op_id 与原目标 ID，绝不覆写操作意图或重复建记录！
    if type(prop.pending_op) == "table" then
        local ok_exec, err_msg = self:execute_proposal_pending_op(prop)
        if not ok_exec then
            return failure(error_code.fail, err_msg or "采纳提案恢复未完成，请重试", true)
        end
        local final_prop = WStore.get_proposal(user_id, prop._id)
        return { ret = error_code.succ, proposal = final_prop, proto_proposal = Workflow.to_proto_proposal(final_prop) }
    end

    if prop.kind == "split_task" then
        local payload = type(prop.payload) == "table" and prop.payload or {}
        local target_task_id = prop.source_task_id or payload.task_id
        local existing_target = WStore.get_task(user_id, target_task_id)
        if existing_target and existing_target.status == "split"
            and type(existing_target.split_into_task_ids) == "table"
            and #existing_target.split_into_task_ids > 0 then
            local first_sub = WStore.get_task(user_id, existing_target.split_into_task_ids[1])
            if first_sub and first_sub.source_proposal_id == prop._id then
                WStore.mark_proposal_approved_idempotent(user_id, prop._id)
                self:publish_proposal(prop._id)
                local final_prop = WStore.get_proposal(user_id, prop._id)
                return {
                    ret = error_code.succ,
                    task = existing_target,
                    proto_task = Workflow.to_proto_task(existing_target),
                    sub_task_ids = existing_target.split_into_task_ids,
                    proposal = final_prop,
                    proto_proposal = Workflow.to_proto_proposal(final_prop),
                }
            end
        end
        local split_res = self:split_task({
            task_id = target_task_id,
            expected_revision = prop.target_task_revision,
            sub_tasks = payload.sub_tasks,
            workspace_action = args.workspace_action,
            expected_tree_id = args.expected_tree_id,
            source_proposal_id = prop._id,
        })
        if split_res.ret == error_code.succ then
            local final_prop = WStore.get_proposal(user_id, prop._id)
            split_res.proposal = final_prop
            split_res.proto_proposal = Workflow.to_proto_proposal(final_prop)
        end
        return split_res
    end

    if not VALID_PROPOSAL_KINDS[prop.kind] then
        return failure(error_code.invalid_param, "不支持的提案类型")
    end

    local payload = type(prop.payload) == "table" and table.deep_copy(prop.payload) or {}
    local target_id = ""
    if prop.kind == "add_milestone" then
        target_id = WStore.make_milestone_id()
    elseif prop.kind == "add_task" then
        target_id = WStore.make_task_id()
    elseif prop.kind == "update_task" then
        target_id = prop.source_task_id or payload.task_id or ""
        local task = WStore.get_task(user_id, target_id)
        if not task then
            return failure(error_code.fail, "目标任务不存在")
        end
        local editable, edit_code, edit_err, edit_retryable = check_task_editable(task)
        if not editable then
            return failure(edit_code, edit_err, edit_retryable)
        end
        if prop.target_task_revision ~= nil and task.revision ~= math.tointeger(prop.target_task_revision) then
            return failure(error_code.invalid_param, "目标任务已发生变更，该提案已过期，请拒绝后重新生成")
        end
    end

    local op_id = WStore.make_op_id()
    local ok_cas = WStore.update_proposal_cas(user_id, prop._id, prop.revision, {
        pending_op = {
            op_id = op_id,
            kind = "apply_proposal",
            proposal_kind = prop.kind,
            target_id = target_id,
            target_task_revision = prop.target_task_revision,
            payload = payload,
        },
    })
    if not ok_cas then
        return failure(error_code.fail, "提案状态已变化，请刷新后重试")
    end

    local fresh = WStore.get_proposal(user_id, prop._id)
    local ok_exec, err_msg = self:execute_proposal_pending_op(fresh)
    if not ok_exec then
        return failure(error_code.fail, err_msg or "采纳提案失败")
    end
    local final_prop = WStore.get_proposal(user_id, prop._id)
    return { ret = error_code.succ, proposal = final_prop, proto_proposal = Workflow.to_proto_proposal(final_prop) }
end

function Workflow:reject_proposal(args)
    local user_id = self.app.identity.user_id
    local prop = WStore.get_proposal(user_id, args and args.proposal_id)
    if not prop then return failure(error_code.fail, "目标提案不存在") end
    if prop.status ~= "pending" then
        return failure(error_code.invalid_param, "该提案已处理")
    end
    if type(prop.pending_op) == "table" then
        return failure(error_code.server_busy, "该提案存在未完成的采纳操作，请重试批准完成恢复，不可中途拒绝", true)
    end
    if prop.kind == "split_task" then
        local payload = type(prop.payload) == "table" and prop.payload or {}
        local target_task = WStore.get_task(user_id, prop.source_task_id or payload.task_id)
        if target_task and type(target_task.pending_op) == "table"
            and target_task.pending_op.source_proposal_id == prop._id then
            return failure(error_code.server_busy, "该拆分提案已有未完成的执行操作，请重试批准完成恢复，不可中途拒绝", true)
        end
        if target_task and target_task.status == "split"
            and type(target_task.split_into_task_ids) == "table"
            and #target_task.split_into_task_ids > 0 then
            local first_sub = WStore.get_task(user_id, target_task.split_into_task_ids[1])
            if first_sub and first_sub.source_proposal_id == prop._id then
                return failure(error_code.server_busy, "该拆分提案已完成拆分，请重试批准同步状态，不可拒绝", true)
            end
        end
    end
    local ok_cas = WStore.update_proposal_cas(user_id, prop._id, prop.revision, { status = "rejected" })
    if not ok_cas then return failure(error_code.fail, "提案状态已变化，请刷新后重试") end
    self:publish_proposal(prop._id)
    local fresh = WStore.get_proposal(user_id, prop._id)
    return { ret = error_code.succ, proposal = fresh, proto_proposal = Workflow.to_proto_proposal(fresh) }
end

--------------------------------------------------------------------------------
-- 4 来源分批开机恢复 & 抢先请求统一入口（幂等、按副作用分流）
--------------------------------------------------------------------------------

---恢复单个存在崩溃遗留 `active_exec` 或 `running`/`cooling_down` 的任务。
---@param task table
function Workflow:_recover_task_state(task)
    -- 跳过当前进程已持有活跃运行协程或执行实例的任务，绝不把本进程刚拉起的任务误判为崩溃遗留！
    if self.running_tasks[task._id] or self.active_runs[task._id] then
        return
    end
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj or proj.status ~= "active" or type(proj.pending_op) == "table" then
        return
    end

    -- 1. 优先处理崩溃遗留的 `active_exec`
    if has_active_exec(task) then
        local ae = task.active_exec
        if ae.state == "starting" then
            -- 崩溃发生在发送执行载荷之前：安全按 exec_id 清零并回退 implement_dispatched=false！
            WStore.clear_task_active_exec_if(user_id, task._id, ae.exec_id, {
                implement_dispatched = false,
            })
            self:_clear_matching_codex_exec(ae.exec_id)
            task = WStore.get_task(user_id, task._id)
            if not task then return end
        else
            -- 崩溃发生在载荷已发送之后（running/unconfirmed）：绝不自动清锁、绝不自动重跑！
            if ae.state ~= "unconfirmed" then
                pcall(WStore.update_task_active_exec_if, user_id, task._id, ae.exec_id, { state = "unconfirmed" })
            end
            if type(task.current_run_id) == "string" and task.current_run_id ~= "" then
                local run = WStore.get_run(user_id, task.current_run_id)
                if run and run.status == "running" then
                    WStore.update_run_fields(user_id, run._id, {
                        status = "crash_interrupted",
                        result_committed = false,
                        finished_at = WStore.now_ms(),
                    })
                end
            end
            if task.status ~= "needs_human" or task.blocked_reason ~= "remote_stop_unconfirmed" then
                WStore.update_task_cas(user_id, task._id, task.revision, {
                    status = "needs_human",
                    blocked_reason = "remote_stop_unconfirmed",
                })
                self:publish_task(task._id)
            end
            return
        end
    end

    -- 2. 处理 `cooling_down` 任务
    if task.status == "cooling_down" then
        Pipeline.run_task_loop(self, task._id)
        return
    end

    if task.status ~= "running" then
        return
    end

    -- 3. 核验 `current_run_id` 是否满足全部 4 项绑定（run._id / stage+plan_version / status==completed / result_committed==true）
    local committed = Pipeline.find_committed_current_run(user_id, task)
    if committed then
        Pipeline.run_task_loop(self, task._id)
        return
    end

    -- 4. 按副作用性质分流恢复
    if task.stage == "implement" then
        if task.implement_dispatched == true then
            -- 编码已派发且未收到双前提 committed 结果：绝不自动重跑！标记 crash_interrupted 转 needs_human！
            if type(task.current_run_id) == "string" and task.current_run_id ~= "" then
                local run = WStore.get_run(user_id, task.current_run_id)
                if run and run.status == "running" then
                    WStore.update_run_fields(user_id, run._id, {
                        status = "crash_interrupted",
                        result_committed = false,
                        finished_at = WStore.now_ms(),
                    })
                end
            end
            WStore.update_task_cas(user_id, task._id, task.revision, {
                status = "needs_human",
                blocked_reason = "implement_interrupted",
            })
            self:publish_task(task._id)
            return
        end
        -- 尚未派发（刚拍完 wf-*-base 或刚清理 starting 锁）：可安全拉起执行！
        Pipeline.run_task_loop(self, task._id)
        return
    end

    -- 5. 只读方案阶段恢复：正常 shutdown_interrupted 免费自动恢复；异常崩溃按 step_auto_resume_max 计数（1..3 重跑，第 4 次转人工）。
    local max_resume = (config and config.workflow and math.tointeger(config.workflow.step_auto_resume_max)) or 3
    local prev_run = (type(task.current_run_id) == "string" and task.current_run_id ~= "")
        and WStore.get_run(user_id, task.current_run_id) or nil
    if prev_run and prev_run.status == "running" then
        WStore.update_run_fields(user_id, prev_run._id, {
            status = "crash_interrupted",
            finished_at = WStore.now_ms(),
        })
        local next_count = (task.step_auto_resume_count or 0) + 1
        if next_count > max_resume then
            WStore.update_task_cas(user_id, task._id, task.revision, {
                status = "needs_human",
                blocked_reason = "step_failed_max_retries",
                step_auto_resume_count = next_count,
            })
            self:publish_task(task._id)
            return
        end
        WStore.update_task_cas(user_id, task._id, task.revision, {
            step_auto_resume_count = next_count,
        })
        self:publish_task(task._id)
    end
    Pipeline.run_task_loop(self, task._id)
end

---幂等恢复当前用户全部残留 `pending_op`、异常 `active_exec`、活跃任务与排队任务。
---在用户锁内由 `_ensure_app`（抢先请求）与 `recover_workflows`（开机分批扫描）共用，零重入零漏恢复。
function Workflow:ensure_recovered()
    if self.recovered or self.draining or self.app.closed then
        return true
    end
    local user_id = self.app.identity.user_id
    local queued_projects = {}

    -- 1. 先恢复三类单一权威 `pending_op`（恢复期间暂缓自动拉单，避免新任务写入 active_exec 被后续恢复扫描误判为崩溃遗留）
    for _, task in ipairs(WStore.find_tasks_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_task_pending_op, self, task, { defer_dispatch = true })
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_task_pending_op task=" .. tostring(task._id),
                ok_call and err or ok_exec)
        elseif type(task.project_id) == "string" and task.project_id ~= "" then
            queued_projects[task.project_id] = true
        end
    end
    for _, prop in ipairs(WStore.find_proposals_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_proposal_pending_op, self, prop)
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_proposal_pending_op proposal=" .. tostring(prop._id),
                ok_call and err or ok_exec)
        end
    end
    for _, proj in ipairs(WStore.find_projects_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_project_pending_op, self, proj)
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_project_pending_op project=" .. tostring(proj._id),
                ok_call and err or ok_exec)
        end
    end

    -- 2. 再处理崩溃遗留 `active_exec` 以及 `running`/`cooling_down` 任务（自动跳过本进程已持有的活跃任务）
    local seen_tasks = {}
    for _, task in ipairs(WStore.find_tasks_with_active_exec(user_id)) do
        seen_tasks[task._id] = true
        if not self.running_tasks[task._id] and not self.active_runs[task._id] then
            local ok_r, err_r = pcall(self._recover_task_state, self, task)
            if not ok_r then
                log.failure("agent.workflow", "recover_active_exec task=" .. tostring(task._id), err_r)
            end
        end
    end
    for _, task in ipairs(WStore.find_tasks_by_statuses(user_id, { "running", "cooling_down", "queued" })) do
        if task.status == "queued" then
            queued_projects[task.project_id] = true
        elseif not seen_tasks[task._id] and not self.running_tasks[task._id] and not self.active_runs[task._id] then
            seen_tasks[task._id] = true
            local ok_r, err_r = pcall(self._recover_task_state, self, task)
            if not ok_r then
                log.failure("agent.workflow", "recover_task task=" .. tostring(task._id), err_r)
            end
        end
    end

    -- 3. 标记已恢复，再统一为存在排队任务或刚释放施工槽的项目拉起下一条
    self.recovered = true
    for project_id in pairs(queued_projects) do
        local ok_d, err_d = pcall(self.try_dispatch_next, self, project_id)
        if not ok_d then
            log.failure("agent.workflow", "recover_dispatch project=" .. tostring(project_id), err_d)
        end
    end
    return true
end

return Workflow
