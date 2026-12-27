local crypt = require("skynet.crypt")
local rpc = require("rpc")
local error_code = require("error_code")
local Run = require("agent.run")

local Store = {}

local ATTEMPT_TICKS = 90

local function now_ms()
    return os.time() * 1000
end

local function database(command, collection, ...)
    local code, result = rpc.call_timeout(ATTEMPT_TICKS, ".database", command, collection, ...)
    if code ~= error_code.succ then
        code, result = rpc.call_timeout(ATTEMPT_TICKS, ".database", command, collection, ...)
    end
    if code ~= error_code.succ then
        error(Run.error("db_unconfirmed", "工作台数据库操作未确认"), 0)
    end
    return result
end

local function random_hex(bytes)
    local parts = {}
    local remaining = bytes
    while remaining > 0 do
        local chunk = crypt.randomkey()
        parts[#parts + 1] = chunk
        remaining = remaining - #chunk
    end
    return crypt.hexencode(table.concat(parts)):sub(1, bytes * 2)
end

function Store.make_project_id()
    return "wp-" .. random_hex(8)
end

function Store.make_milestone_id()
    return "wm-" .. random_hex(8)
end

---生成 `t-<16-hex>` 任务 ID，保证 `wf-<task_id>-base` 长度恒为 26 字符（≤ 64 且严格匹配 `[%w_-]+`）。
function Store.make_task_id()
    return "t-" .. random_hex(8)
end

function Store.make_proposal_id()
    return "wprop-" .. random_hex(8)
end

function Store.make_run_id()
    return "wrun-" .. random_hex(8)
end

function Store.make_op_id()
    return "op-" .. random_hex(8)
end

function Store.make_storage_key()
    return random_hex(16)
end

function Store.base_checkpoint_id_for(task_id)
    assert(type(task_id) == "string" and task_id:match("^t%-[0-9a-f]+$"), "无效的任务 ID")
    return "wf-" .. task_id .. "-base"
end

function Store.now_ms()
    return now_ms()
end

--------------------------------------------------------------------------------
-- workflow_projects
--------------------------------------------------------------------------------

function Store.list_projects(user_id)
    local rows = database("find", "workflow_projects", { user_id = user_id }, { sort = { updated_at = -1 } })
    return type(rows) == "table" and rows or {}
end

function Store.get_project(user_id, project_id)
    if type(project_id) ~= "string" or project_id == "" then return nil end
    return database("find_one", "workflow_projects", { _id = project_id, user_id = user_id })
end

function Store.get_project_by_cloud_id(user_id, cloud_project_id)
    if type(cloud_project_id) ~= "string" or cloud_project_id == "" then return nil end
    return database("find_one", "workflow_projects", {
        user_id = user_id,
        cloud_project_id = cloud_project_id,
    })
end

function Store.insert_project(doc)
    assert(type(doc) == "table" and type(doc._id) == "string" and doc._id ~= "", "缺少项目 _id")
    assert(type(doc.user_id) == "string" and doc.user_id ~= "", "缺少项目 user_id")
    assert(type(doc.username) == "string" and doc.username ~= "", "缺少项目 username")
    doc.schema_version = 1
    doc.revision = math.tointeger(doc.revision) or 1
    doc.updated_at = doc.updated_at or now_ms()
    local n = database("insert", "workflow_projects", doc)
    assert(n == 1, "创建工作台项目写入未确认")
    return doc
end

function Store.update_project_cas(user_id, project_id, expected_revision, set_fields)
    assert(type(expected_revision) == "number", "缺少项目 revision")
    local fields = table.copy(set_fields or {})
    fields.revision = expected_revision + 1
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_projects", {
        _id = project_id,
        user_id = user_id,
        revision = expected_revision,
    }, fields)
    return matched == 1, fields.revision
end

function Store.clear_project_pending_op(user_id, project_id, op_id, set_fields)
    local filter = { _id = project_id, user_id = user_id }
    if type(op_id) == "string" and op_id ~= "" then
        filter["pending_op.op_id"] = op_id
    end
    local extra = nil
    if type(set_fields) == "table" and next(set_fields) ~= nil then
        extra = table.copy(set_fields)
        extra.updated_at = extra.updated_at or now_ms()
    end
    local matched = database("clear_field_if", "workflow_projects", filter, { pending_op = "" }, extra)
    return matched == 1
end

function Store.find_projects_with_pending_op(user_id)
    local rows = database("find", "workflow_projects", {
        user_id = user_id,
        pending_op = { ["$exists"] = true },
    })
    return type(rows) == "table" and rows or {}
end

--------------------------------------------------------------------------------
-- workflow_milestones
--------------------------------------------------------------------------------

function Store.list_milestones(user_id, project_id)
    local rows = database("find", "workflow_milestones", {
        user_id = user_id,
        project_id = project_id,
    }, { sort = { order = 1 } })
    return type(rows) == "table" and rows or {}
end

function Store.get_milestone(user_id, milestone_id)
    if type(milestone_id) ~= "string" or milestone_id == "" then return nil end
    return database("find_one", "workflow_milestones", { _id = milestone_id, user_id = user_id })
end

---幂等按确定性 `_id` 写入里程碑（重复执行不产生重复记录）。
function Store.upsert_milestone_once(doc)
    assert(type(doc) == "table" and type(doc._id) == "string" and doc._id ~= "", "缺少里程碑 _id")
    assert(type(doc.user_id) == "string" and doc.user_id ~= "", "缺少里程碑 user_id")
    local existing = Store.get_milestone(doc.user_id, doc._id)
    if existing then
        return existing, false
    end
    doc.schema_version = 1
    doc.revision = math.tointeger(doc.revision) or 1
    doc.updated_at = doc.updated_at or now_ms()
    local ok, n = pcall(database, "insert", "workflow_milestones", doc)
    if ok and n == 1 then
        return doc, true
    end
    local after = Store.get_milestone(doc.user_id, doc._id)
    if after then
        return after, false
    end
    error(ok and "里程碑写入未确认" or n, 0)
end

function Store.update_milestone_cas(user_id, milestone_id, expected_revision, set_fields)
    assert(type(expected_revision) == "number", "缺少里程碑 revision")
    local fields = table.copy(set_fields or {})
    fields.revision = expected_revision + 1
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_milestones", {
        _id = milestone_id,
        user_id = user_id,
        revision = expected_revision,
    }, fields)
    return matched == 1, fields.revision
end

--------------------------------------------------------------------------------
-- workflow_tasks
--------------------------------------------------------------------------------

function Store.list_tasks(user_id, project_id)
    local filter = { user_id = user_id }
    if type(project_id) == "string" and project_id ~= "" then
        filter.project_id = project_id
    end
    local rows = database("find", "workflow_tasks", filter, { sort = { order = 1 } })
    return type(rows) == "table" and rows or {}
end

function Store.get_task(user_id, task_id)
    if type(task_id) ~= "string" or task_id == "" then return nil end
    return database("find_one", "workflow_tasks", { _id = task_id, user_id = user_id })
end

---幂等按确定性 `_id` 写入任务（用于拆分任务与采纳新增任务提案的崩溃安全恢复）。
function Store.upsert_task_once(doc)
    assert(type(doc) == "table" and type(doc._id) == "string" and doc._id ~= "", "缺少任务 _id")
    assert(type(doc.user_id) == "string" and doc.user_id ~= "", "缺少任务 user_id")
    assert(type(doc.username) == "string" and doc.username ~= "", "缺少任务 username")
    local existing = Store.get_task(doc.user_id, doc._id)
    if existing then
        return existing, false
    end
    doc.schema_version = 1
    doc.revision = math.tointeger(doc.revision) or 1
    doc.plan_version = math.tointeger(doc.plan_version) or 1
    doc.round = math.tointeger(doc.round) or 1
    doc.step_auto_resume_count = math.tointeger(doc.step_auto_resume_count) or 0
    doc.implement_dispatched = doc.implement_dispatched == true
    doc.change_notes = type(doc.change_notes) == "table" and doc.change_notes or {}
    doc.split_into_task_ids = type(doc.split_into_task_ids) == "table" and doc.split_into_task_ids or {}
    doc.stage_sessions = type(doc.stage_sessions) == "table" and doc.stage_sessions or {}
    doc.updated_at = doc.updated_at or now_ms()
    local ok, n = pcall(database, "insert", "workflow_tasks", doc)
    if ok and n == 1 then
        return doc, true
    end
    local after = Store.get_task(doc.user_id, doc._id)
    if after then
        return after, false
    end
    error(ok and "任务写入未确认" or n, 0)
end

function Store.update_task_cas(user_id, task_id, expected_revision, set_fields)
    assert(type(expected_revision) == "number", "缺少任务 revision")
    local fields = table.copy(set_fields or {})
    fields.revision = expected_revision + 1
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_tasks", {
        _id = task_id,
        user_id = user_id,
        revision = expected_revision,
    }, fields)
    return matched == 1, fields.revision
end

function Store.update_task_fields(user_id, task_id, set_fields)
    local fields = table.copy(set_fields or {})
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_tasks", {
        _id = task_id,
        user_id = user_id,
    }, fields)
    return matched == 1
end

function Store.clear_task_fields(user_id, task_id, unset_fields, set_fields, extra_filter)
    local filter = { _id = task_id, user_id = user_id }
    if type(extra_filter) == "table" then
        for k, v in pairs(extra_filter) do filter[k] = v end
    end
    local extra = nil
    if type(set_fields) == "table" and next(set_fields) ~= nil then
        extra = table.copy(set_fields)
        extra.updated_at = extra.updated_at or now_ms()
    end
    local matched = database("clear_field_if", "workflow_tasks", filter, unset_fields, extra)
    return matched == 1
end

function Store.clear_task_pending_op(user_id, task_id, op_id, set_fields)
    local extra_filter = nil
    if type(op_id) == "string" and op_id ~= "" then
        extra_filter = { ["pending_op.op_id"] = op_id }
    end
    return Store.clear_task_fields(user_id, task_id, { pending_op = "" }, set_fields, extra_filter)
end

---在 `active_exec` 不存在时原子预写 `starting` 执行锁（与 `implement_dispatched` / `current_run_id` 同一次原子写）。
function Store.set_task_active_exec_if_absent(user_id, task_id, active_exec, extra_set)
    assert(type(active_exec) == "table" and type(active_exec.exec_id) == "string" and active_exec.exec_id ~= "",
        "task active_exec 缺少 exec_id")
    assert(active_exec.state == "starting", "预写 task active_exec 状态必须为 starting")
    local fields = type(extra_set) == "table" and table.copy(extra_set) or {}
    fields.active_exec = active_exec
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_tasks", {
        _id = task_id,
        user_id = user_id,
        active_exec = { ["$exists"] = false },
    }, fields)
    return matched == 1
end

function Store.update_task_active_exec_if(user_id, task_id, exec_id, sub_fields)
    assert(type(exec_id) == "string" and exec_id ~= "", "缺少 exec_id")
    assert(type(sub_fields) == "table" and next(sub_fields) ~= nil, "缺少 active_exec 更新字段")
    local set_fields = { updated_at = now_ms() }
    for k, v in pairs(sub_fields) do
        set_fields["active_exec." .. k] = v
    end
    local matched = database("update_fields", "workflow_tasks", {
        _id = task_id,
        user_id = user_id,
        ["active_exec.exec_id"] = exec_id,
    }, set_fields)
    return matched == 1
end

function Store.clear_task_active_exec_if(user_id, task_id, exec_id, extra_set)
    assert(type(exec_id) == "string" and exec_id ~= "", "缺少 exec_id")
    return Store.clear_task_fields(user_id, task_id, { active_exec = "" }, extra_set, {
        ["active_exec.exec_id"] = exec_id,
    })
end

function Store.find_tasks_with_pending_op(user_id)
    local rows = database("find", "workflow_tasks", {
        user_id = user_id,
        pending_op = { ["$exists"] = true },
    })
    return type(rows) == "table" and rows or {}
end

function Store.find_tasks_with_active_exec(user_id)
    local rows = database("find", "workflow_tasks", {
        user_id = user_id,
        active_exec = { ["$exists"] = true },
    })
    return type(rows) == "table" and rows or {}
end

function Store.find_tasks_by_statuses(user_id, statuses)
    local rows = database("find", "workflow_tasks", {
        user_id = user_id,
        status = { ["$in"] = statuses },
    }, { sort = { order = 1 } })
    return type(rows) == "table" and rows or {}
end

--------------------------------------------------------------------------------
-- workflow_proposals
--------------------------------------------------------------------------------

function Store.list_proposals(user_id, project_id, status)
    local filter = { user_id = user_id }
    if type(project_id) == "string" and project_id ~= "" then
        filter.project_id = project_id
    end
    if type(status) == "string" and status ~= "" then
        filter.status = status
    end
    local rows = database("find", "workflow_proposals", filter, { sort = { created_at = 1 } })
    return type(rows) == "table" and rows or {}
end

function Store.get_proposal(user_id, proposal_id)
    if type(proposal_id) ~= "string" or proposal_id == "" then return nil end
    return database("find_one", "workflow_proposals", { _id = proposal_id, user_id = user_id })
end

function Store.insert_proposal(doc)
    assert(type(doc) == "table" and type(doc._id) == "string" and doc._id ~= "", "缺少提案 _id")
    assert(type(doc.user_id) == "string" and doc.user_id ~= "", "缺少提案 user_id")
    assert(type(doc.username) == "string" and doc.username ~= "", "缺少提案 username")
    doc.schema_version = 1
    doc.revision = math.tointeger(doc.revision) or 1
    doc.status = doc.status or "pending"
    local now = now_ms()
    doc.created_at = doc.created_at or now
    doc.updated_at = doc.updated_at or now
    local n = database("insert", "workflow_proposals", doc)
    assert(n == 1, "创建工作台提案写入未确认")
    return doc
end

function Store.update_proposal_cas(user_id, proposal_id, expected_revision, set_fields)
    assert(type(expected_revision) == "number", "缺少提案 revision")
    local fields = table.copy(set_fields or {})
    fields.revision = expected_revision + 1
    fields.updated_at = fields.updated_at or now_ms()
    local matched = database("update_fields", "workflow_proposals", {
        _id = proposal_id,
        user_id = user_id,
        revision = expected_revision,
    }, fields)
    return matched == 1, fields.revision
end

function Store.clear_proposal_pending_op(user_id, proposal_id, op_id, set_fields)
    local filter = { _id = proposal_id, user_id = user_id }
    if type(op_id) == "string" and op_id ~= "" then
        filter["pending_op.op_id"] = op_id
    end
    local extra = nil
    if type(set_fields) == "table" and next(set_fields) ~= nil then
        extra = table.copy(set_fields)
        extra.updated_at = extra.updated_at or now_ms()
    end
    local matched = database("clear_field_if", "workflow_proposals", filter, { pending_op = "" }, extra)
    return matched == 1
end

function Store.mark_proposal_approved_idempotent(user_id, proposal_id)
    if type(proposal_id) ~= "string" or proposal_id == "" then return true end
    local prop = Store.get_proposal(user_id, proposal_id)
    if not prop or prop.status == "approved" then return true end
    local matched = database("update_fields", "workflow_proposals", {
        _id = proposal_id,
        user_id = user_id,
        revision = prop.revision,
    }, {
        status = "approved",
        revision = (prop.revision or 1) + 1,
        updated_at = now_ms(),
    })
    return matched == 1
end

function Store.find_proposals_with_pending_op(user_id)
    local rows = database("find", "workflow_proposals", {
        user_id = user_id,
        pending_op = { ["$exists"] = true },
    })
    return type(rows) == "table" and rows or {}
end

--------------------------------------------------------------------------------
-- workflow_runs
--------------------------------------------------------------------------------

function Store.list_runs(user_id, task_id)
    local rows = database("find", "workflow_runs", {
        user_id = user_id,
        task_id = task_id,
    }, { sort = { started_at = 1 } })
    return type(rows) == "table" and rows or {}
end

function Store.get_run(user_id, run_id)
    if type(run_id) ~= "string" or run_id == "" then return nil end
    return database("find_one", "workflow_runs", { _id = run_id, user_id = user_id })
end

function Store.insert_run(doc)
    assert(type(doc) == "table" and type(doc._id) == "string" and doc._id ~= "", "缺少执行记录 _id")
    assert(type(doc.user_id) == "string" and doc.user_id ~= "", "缺少执行记录 user_id")
    doc.schema_version = 1
    doc.revision = math.tointeger(doc.revision) or 1
    doc.result_committed = doc.result_committed == true
    doc.started_at = doc.started_at or now_ms()
    local n = database("insert", "workflow_runs", doc)
    assert(n == 1, "创建执行记录写入未确认")
    return doc
end

function Store.update_run_cas(user_id, run_id, expected_revision, set_fields)
    assert(type(expected_revision) == "number", "缺少执行记录 revision")
    local fields = table.copy(set_fields or {})
    fields.revision = expected_revision + 1
    local matched = database("update_fields", "workflow_runs", {
        _id = run_id,
        user_id = user_id,
        revision = expected_revision,
    }, fields)
    return matched == 1, fields.revision
end

function Store.update_run_fields(user_id, run_id, set_fields)
    local matched = database("update_fields", "workflow_runs", {
        _id = run_id,
        user_id = user_id,
    }, set_fields)
    return matched == 1
end

--------------------------------------------------------------------------------
-- 级联删除（严格按子表到主表顺序，确保中途崩溃始终保留 workflow_projects.pending_op）
--------------------------------------------------------------------------------

function Store.delete_project_records(user_id, project_id)
    database("delete_many", "workflow_runs", { user_id = user_id, project_id = project_id })
    database("delete_many", "workflow_proposals", { user_id = user_id, project_id = project_id })
    database("delete_many", "workflow_tasks", { user_id = user_id, project_id = project_id })
    database("delete_many", "workflow_milestones", { user_id = user_id, project_id = project_id })
    database("delete_many", "workflow_projects", { _id = project_id, user_id = user_id })
end

return Store
