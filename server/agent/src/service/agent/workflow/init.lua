local class = require("class")
local log = require("log")
local error_code = require("error_code")
local config = require("etc.cfg").agent
local WStore = require("agent.workflow.store")
local Workspace = require("agent.workspace")
local GitCheckpoint = require("agent.git_checkpoint")

---@class agent.Workflow
---@field app agent.App
---@field recovered boolean
---@field draining boolean
---@field active_coros table<thread, boolean>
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

Workflow.OCCUPIED_STATUSES = OCCUPIED_STATUSES
Workflow.VALID_PROPOSAL_KINDS = VALID_PROPOSAL_KINDS

local function failure(code, message, retryable)
    return { ret = code, error = { message = message, retryable = retryable or false } }
end

---判定单条任务是否占用项目串行施工槽。
---规则：处于 5 类活跃/待确认态，或 `paused` 且已拍基准快照 `base_checkpoint_id`，均视为占用项目。
---@param task table?
---@return boolean
function Workflow.is_task_occupied(task)
    if type(task) ~= "table" then return false end
    if OCCUPIED_STATUSES[task.status] then return true end
    if task.status == "paused" and type(task.base_checkpoint_id) == "string" and task.base_checkpoint_id ~= "" then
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
        if Workflow.is_task_occupied(task) then
            return true
        end
        if type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
            and task.active_exec.exec_id ~= "" then
            return true
        end
    end
    return false
end

---@param app agent.App
function Workflow:ctor(app)
    self.app = app
    self.recovered = false
    self.draining = false
    self.active_coros = {}
end

---@return string, string
function Workflow:_identity()
    return self.app.identity.user_id, self.app.identity.username
end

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
                or (type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
                    and task.active_exec.exec_id ~= "")) then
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

---尝试拉起项目下一条待执行任务（任务 2.2 接入完整流水线，此处保持安全钩子）。
---@param project_id string
function Workflow:try_dispatch_next(project_id)
    if self.draining or self.app.closed then return end
    if type(self.on_dispatch_next) == "function" then
        self:on_dispatch_next(project_id)
    end
end

function Workflow:begin_drain()
    self.draining = true
end

function Workflow:await_drained()
    local skynet = require("skynet")
    while next(self.active_coros) do
        skynet.sleep(1)
    end
end

--------------------------------------------------------------------------------
-- 单一权威 pending_op 执行器（5 类跨集合/跨磁盘操作全幂等可崩溃续跑）
--------------------------------------------------------------------------------

---执行 `workflow_projects.pending_op`（`create_workspace` / `delete_project`）。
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
            -- 存储上限不足：回滚尚未公开的项目记录，不留半成品
            WStore.delete_project_records(user_id, proj._id)
            return false, "已达到个人云端存储上限，无法新建工作台项目"
        end
        WStore.clear_project_pending_op(user_id, proj._id, op.op_id, {
            cloud_project_id = entry.id,
            storage_key = entry.storage_key or proj.storage_key,
        })
        return true, nil
    elseif op.kind == "delete_project" then
        -- 唯一权威恢复路径：不写 app.project_catalog.pending，直接级联清理会话/沙盒/目录/影子库，最后删 5 张集合。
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

---双树 4 态幂等回滚执行器（供任务拆分/作废与崩溃恢复复用；任何异常保留现场转 `needs_human`）。
---@param proj table
---@param task table
---@param op table
---@return boolean ok
---@return string? err_code
---@return string? err_msg
function Workflow:_execute_dual_tree_rollback(proj, task, op)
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

---执行 `workflow_tasks.pending_op`（`split` / `drop`，唯一权威恢复记录）。
---@param task table
---@return boolean ok
---@return string? err_message
function Workflow:execute_task_pending_op(task)
    local op = type(task) == "table" and task.pending_op or nil
    if type(op) ~= "table" then return true, nil end
    local user_id, username = self:_identity()
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then
        return false, "所属工作台项目不存在"
    end

    -- 1. 如有未确认销毁的独占可写沙盒 `active_exec`，绝不允许回滚或释放项目！
    if type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
        and task.active_exec.exec_id ~= "" then
        return false, "任务关联的独占沙盒尚未确认销毁，禁止执行回滚或结束任务"
    end

    -- 2. 如需回滚工作区，执行双树 4 态幂等回滚。
    if op.workspace_action == "rollback" and type(task.base_checkpoint_id) == "string"
        and task.base_checkpoint_id ~= "" then
        local rb_ok, rb_code, rb_err = self:_execute_dual_tree_rollback(proj, task, op)
        if not rb_ok then
            if rb_code == "stale" then
                -- 未修改现场，撤销 pending_op 让老板刷新预览重新确认
                WStore.clear_task_pending_op(user_id, task._id, op.op_id)
            else
                -- 异常/partial/偏离：严禁删 wf-*-base，清掉 pending_op 避免死循环并转 needs_human 交人工！
                WStore.clear_task_pending_op(user_id, task._id, op.op_id, {
                    status = "needs_human",
                    blocked_reason = rb_code or "rollback_error",
                })
            end
            return false, rb_err
        end
    end

    -- 3. 写入子任务（幂等按确定性 ID）并置原任务终态。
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

    -- 4. 若源于 `split_task` 提案，任务终态确认后再幂等回标提案 `approved`。
    if type(op.source_proposal_id) == "string" and op.source_proposal_id ~= "" then
        pcall(WStore.mark_proposal_approved_idempotent, user_id, op.source_proposal_id)
    end

    -- 5. 终态确认后再删除 `wf-<task_id>-base` 基准引用并尝试拉起项目下一条任务。
    if type(task.base_checkpoint_id) == "string" and task.base_checkpoint_id ~= "" then
        local ok_root, project_root = pcall(require("agent.projects").by_id, self.app, proj.cloud_project_id)
        if ok_root and type(project_root) == "string" then
            local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
            pcall(GitCheckpoint.delete_checkpoint, project_root, repo_dir, task.base_checkpoint_id)
        end
        pcall(WStore.clear_task_fields, user_id, task._id, { base_checkpoint_id = "" })
    end

    self:try_dispatch_next(task.project_id)
    return true, nil
end

---执行 `workflow_proposals.pending_op`（覆盖 `update_proposal` / `add_milestone` / `add_task` / `update_task`）。
---@param proposal table
---@return boolean ok
---@return string? err_message
function Workflow:execute_proposal_pending_op(proposal)
    local op = type(proposal) == "table" and proposal.pending_op or nil
    if type(op) ~= "table" then return true, nil end
    local user_id, username = self:_identity()
    local kind = op.proposal_kind or proposal.kind
    local payload = type(op.payload) == "table" and op.payload or {}

    if kind == "update_proposal" then
        local proj = WStore.get_project(user_id, proposal.project_id)
        if not proj then
            WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, { status = "rejected" })
            return false, "所属工作台项目不存在"
        end
        if type(payload.proposal_doc) == "string" then
            WStore.update_project_cas(user_id, proj._id, proj.revision, {
                proposal_doc = payload.proposal_doc,
            })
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
    elseif kind == "update_task" then
        local tid = op.target_id or proposal.source_task_id
        local task = WStore.get_task(user_id, tid)
        if not task then
            WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, { status = "rejected" })
            return false, "目标任务不存在"
        end
        local expected_rev = math.tointeger(op.target_task_revision) or math.tointeger(proposal.target_task_revision)
        if task.source_proposal_id ~= proposal._id then
            if expected_rev and task.revision ~= expected_rev then
                WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id)
                return false, "目标任务已发生变更，该修改提案已过期"
            end
            local next_fields = {
                source_proposal_id = proposal._id,
            }
            if type(payload.title) == "string" and payload.title ~= "" then
                next_fields.title = payload.title
            end
            if type(payload.description) == "string" then
                next_fields.description = payload.description
            end
            if type(payload.acceptance_criteria) == "string" then
                next_fields.acceptance_criteria = payload.acceptance_criteria
            end
            if VALID_FLOW_MODES[payload.flow_mode] then
                next_fields.flow_mode = payload.flow_mode
            end
            -- 方案实质修改递增 plan_version 令旧审稿失效；若已开工转 needs_human，方案阶段重置 round=1。
            if payload.title ~= nil or payload.description ~= nil or payload.acceptance_criteria ~= nil then
                next_fields.plan_version = (task.plan_version or 1) + 1
                if task.stage == "review_loop" or task.stage == "self_review" or task.stage == "final_review" then
                    next_fields.stage = "draft_plan"
                    next_fields.round = 1
                elseif task.stage == "implement" or task.stage == "awaiting_acceptance"
                    or task.stage == "pending_start" then
                    next_fields.status = "needs_human"
                    next_fields.blocked_reason = "plan_updated"
                end
            end
            local updated = WStore.update_task_cas(user_id, task._id, task.revision, next_fields)
            if not updated then
                WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id)
                return false, "目标任务已发生并发变更，请重新核对提案"
            end
        end
    else
        return false, "不支持在此恢复的提案类型: " .. tostring(kind)
    end

    WStore.clear_proposal_pending_op(user_id, proposal._id, op.op_id, {
        status = "approved",
        revision = (proposal.revision or 1) + 1,
    })
    return true, nil
end

--------------------------------------------------------------------------------
-- 正式业务入口（创建/删除项目、拆分/作废任务、提案审批）
--------------------------------------------------------------------------------

---新建工作台项目（立项即建空工作区目录，严格同 scope 判重，通过单一权威 `pending_op` 防半成品）。
---@param args table
---@return table
function Workflow:create_project(args)
    local user_id, username = self:_identity()
    local name = type(args.name) == "string" and (args.name:match("^%s*(.-)%s*$") or "") or ""
    if not Workspace.valid_name(name) then
        return failure(error_code.invalid_param, "请输入有效的单个项目名称")
    end
    -- 工作台 scope 内严格同名报错（不与 chat 同名项目冲突）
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
        role_bindings = type(args.role_bindings) == "table" and args.role_bindings or {},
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
    return { ret = error_code.succ, project = WStore.get_project(user_id, project_id) }
end

---删除工作台项目（仅走 `workflow_projects.pending_op` 唯一权威路径，存在任一占用任务或未清理 `active_exec` 一律拒绝）。
---@param args table
---@return table
function Workflow:delete_project(args)
    local user_id = self.app.identity.user_id
    local proj = WStore.get_project(user_id, args.project_id)
    if not proj then
        return failure(error_code.fail, "工作台项目不存在")
    end
    if type(proj.pending_op) == "table" then
        local ok_exec, err_msg = self:execute_project_pending_op(proj)
        if not ok_exec then return failure(error_code.call_fail, err_msg or "项目清理未完成，请重试", true) end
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
    return { ret = error_code.succ }
end

---正式业务入口：拆分任务（手工拆分与批准 `split_task` 提案统一复用；唯一权威 `workflow_tasks.pending_op`）。
---@param args table
---@return table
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
    if type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
        and task.active_exec.exec_id ~= "" then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核查并销毁旧沙盒", true)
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

    local has_base = type(task.base_checkpoint_id) == "string" and task.base_checkpoint_id ~= ""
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
    return {
        ret = error_code.succ,
        task = WStore.get_task(user_id, task._id),
        sub_task_ids = (WStore.get_task(user_id, task._id) or {}).split_into_task_ids or {},
    }
end

---正式业务入口：作废任务（唯一权威 `workflow_tasks.pending_op`）。
---@param args table
---@return table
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
    if type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
        and task.active_exec.exec_id ~= "" then
        return failure(error_code.server_busy, "任务独占沙盒尚未确认销毁，请先核查并销毁旧沙盒", true)
    end
    local proj = WStore.get_project(user_id, task.project_id)
    if not proj then
        return failure(error_code.fail, "所属工作台项目不存在")
    end

    local has_base = type(task.base_checkpoint_id) == "string" and task.base_checkpoint_id ~= ""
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
    return { ret = error_code.succ, task = WStore.get_task(user_id, task._id) }
end

---正式业务入口：批准提案（`split_task` 统一复用 `Workflow:split_task()`，其余 4 类由 `workflow_proposals.pending_op` 唯一恢复）。
---@param args table
---@return table
function Workflow:approve_proposal(args)
    local user_id = self.app.identity.user_id
    local prop = WStore.get_proposal(user_id, args.proposal_id)
    if not prop then
        return failure(error_code.fail, "目标提案不存在")
    end
    if prop.status ~= "pending" then
        return failure(error_code.invalid_param, "该提案已处理，无法重复审批")
    end

    -- split_task 提案直接走 Workflow:split_task()，由目标 workflow_tasks.pending_op 承担唯一权威恢复，绝不双写 pending_op！
    if prop.kind == "split_task" then
        local payload = type(prop.payload) == "table" and prop.payload or {}
        return self:split_task({
            task_id = prop.source_task_id or payload.task_id,
            expected_revision = prop.target_task_revision,
            sub_tasks = payload.sub_tasks,
            workspace_action = args.workspace_action,
            expected_tree_id = args.expected_tree_id,
            source_proposal_id = prop._id,
        })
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
    return { ret = error_code.succ, proposal = WStore.get_proposal(user_id, prop._id) }
end

---幂等恢复当前用户全部残留 `pending_op`（在用户锁内由 `_ensure_app` 抢先请求或开机分批恢复共同调用）。
function Workflow:ensure_recovered()
    if self.recovered or self.draining or self.app.closed then
        return true
    end
    local user_id = self.app.identity.user_id
    -- 1. 恢复挂起的任务操作（split / drop）
    for _, task in ipairs(WStore.find_tasks_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_task_pending_op, self, task)
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_task_pending_op task=" .. tostring(task._id),
                ok_call and err or ok_exec)
        end
    end
    -- 2. 恢复挂起的提案采纳
    for _, prop in ipairs(WStore.find_proposals_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_proposal_pending_op, self, prop)
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_proposal_pending_op proposal=" .. tostring(prop._id),
                ok_call and err or ok_exec)
        end
    end
    -- 3. 恢复挂起的项目创建/删除（放最后确保任务先收口）
    for _, proj in ipairs(WStore.find_projects_with_pending_op(user_id)) do
        local ok_call, ok_exec, err = pcall(self.execute_project_pending_op, self, proj)
        if not ok_call or not ok_exec then
            log.failure("agent.workflow", "recover_project_pending_op project=" .. tostring(proj._id),
                ok_call and err or ok_exec)
        end
    end
    self.recovered = true
    return true
end

return Workflow
