local skynet = require("skynet")
local log = require("log")
local config = require("etc.cfg").agent
local WStore = require("agent.workflow.store")
local Workspace = require("agent.workspace")
local GitCheckpoint = require("agent.git_checkpoint")
local KernelRegistry = require("agent.kernel.registry")
local CliAuth = require("agent.cli_auth")
local Provider = require("agent.model_provider")
local AgentSession = require("agent.session")
local Persistence = require("agent.persistence")

---固定全只读方案流程 + 独占可写编码沙盒销毁屏障 + 按副作用分流恢复流水线。
local Pipeline = {}

---审稿结构化输出 JSON Schema（兼容 native / agy --json-schema / codex outputSchema）。
local REVIEW_OUTPUT_SCHEMA = {
    type = "object",
    additionalProperties = false,
    required = { "verdict", "summary", "blocking_issues", "suggestions" },
    properties = {
        verdict = { type = "string", enum = { "approve", "revise", "reject" } },
        summary = { type = "string" },
        blocking_issues = { type = "array", items = { type = "string" } },
        suggestions = { type = "array", items = { type = "string" } },
    },
}

---自动编码（implement）默认禁止的高危外部副作用与规划专用工具。
local IMPLEMENT_DISALLOWED_TOOLS = {
    ask_user = true,
    app_repo = true,
    deploy_test_app = true,
    ai_review_release = true,
    submit_release = true,
    workflow_get_state = true,
    workflow_propose_changes = true,
}

Pipeline.REVIEW_OUTPUT_SCHEMA = REVIEW_OUTPUT_SCHEMA
Pipeline.IMPLEMENT_DISALLOWED_TOOLS = IMPLEMENT_DISALLOWED_TOOLS

---@return integer, integer
local function workflow_limits()
    local wf = config and config.workflow or nil
    local max_rounds = (wf and math.tointeger(wf.review_max_rounds)) or 3
    local max_resume = (wf and math.tointeger(wf.step_auto_resume_max)) or 3
    return math.max(1, max_rounds), math.max(0, max_resume)
end

---@param registry agent.ToolRegistry?
---@return string[]
function Pipeline.implement_tool_whitelist(registry)
    local names = {}
    local seen = {}
    for _, spec in ipairs(registry and registry.specs or {}) do
        local name = spec.name
        if type(name) == "string" and not IMPLEMENT_DISALLOWED_TOOLS[name] and not seen[name] then
            seen[name] = true
            names[#names + 1] = name
        end
    end
    return names
end

---为指定角色解析内核与模型配置（审稿角色强制 `supports_structured_output == true`）。
---@param app agent.App
---@param proj table
---@param role "drafter"|"reviewer"|"final_reviewer"|"developer"
---@return { kernel_type: string, model_id: string, reasoning_effort: string, fast_mode: boolean }
function Pipeline.resolve_role_binding(app, proj, role)
    local bindings = type(proj.role_bindings) == "table" and proj.role_bindings or {}
    local entry = bindings[role]
    if type(entry) ~= "table" and role == "final_reviewer" then
        entry = bindings.reviewer
    end
    if type(entry) ~= "table" and role == "developer" then
        entry = bindings.drafter
    end
    local kernel_type = (type(entry) == "table" and KernelRegistry.is_valid(entry.kernel_type))
        and entry.kernel_type or KernelRegistry.DEFAULT
    local model_id = type(entry) == "table" and type(entry.model_id) == "string" and entry.model_id or ""
    local reasoning_effort = type(entry) == "table" and type(entry.reasoning_effort) == "string"
        and entry.reasoning_effort or ""
    local fast_mode = type(entry) == "table" and entry.fast_mode == true

    if kernel_type == KernelRegistry.DEFAULT then
        if model_id == "" or not Provider.contains(app.model_provider, model_id) then
            model_id = app:default_model_id()
        end
        if reasoning_effort == "" and model_id ~= "" then
            reasoning_effort = app:default_reasoning_effort_for(model_id)
        end
    else
        if model_id == "" then
            model_id = CliAuth.default_model_id(app, kernel_type)
        end
    end
    return {
        kernel_type = kernel_type,
        model_id = model_id,
        reasoning_effort = reasoning_effort,
        fast_mode = fast_mode,
    }
end

---@param app agent.App
---@param kernel_type string
---@return boolean ok
---@return string? err_message
local function refresh_native_provider_if_needed(app, kernel_type)
    if kernel_type ~= KernelRegistry.DEFAULT then
        return true, nil
    end
    local ok, doc = pcall(Persistence.model_provider)
    if not ok then
        log.failure("agent.workflow", "refresh_model_provider user=" .. tostring(app.identity.user_id), doc)
        return false, "模型服务配置读取失败"
    end
    app.model_provider = doc
    app.model_provider_loaded = true
    if not doc then
        return false, "Agent 管理员尚未配置模型服务"
    end
    return true, nil
end

---获取或新建步骤关联的只读/执行实时会话（写入 `task.stage_sessions[stage_key]` 供前端一键穿透）。
---@param wf agent.Workflow
---@param proj table
---@param task table
---@param stage_key string
---@param role string
---@param binding { kernel_type: string, model_id: string, reasoning_effort: string, fast_mode: boolean }
---@return agent.session.AgentSession?, string?
local function ensure_stage_session(wf, proj, task, stage_key, role, binding)
    local app = wf.app
    local user_id = app.identity.user_id
    local stage_sessions = type(task.stage_sessions) == "table" and table.copy(task.stage_sessions) or {}
    local existing_id = stage_sessions[stage_key]
    if type(existing_id) == "string" and existing_id ~= "" then
        local existing = app.sessions[existing_id]
        if existing and not existing.storage_failed and not existing.read_only
            and existing.kernel_type == binding.kernel_type then
            if existing.unloaded then
                pcall(Persistence.reload, app, existing)
                existing = app.sessions[existing_id]
            end
            if existing and not existing.storage_failed and not existing.read_only
                and existing.kernel_type == binding.kernel_type then
                if existing.model_id ~= binding.model_id and binding.model_id ~= "" then
                    existing.model_id = binding.model_id
                    existing.reasoning_effort = binding.reasoning_effort or ""
                    existing.fast_mode = binding.fast_mode == true
                    if existing.kernel and existing.kernel_type ~= KernelRegistry.DEFAULT then
                        existing.kernel:set_model(existing.model_id, existing.reasoning_effort, existing.fast_mode)
                    end
                end
                return existing, nil
            end
        end
    end

    local ok_sess, sess = pcall(
        AgentSession.new,
        AgentSession,
        app,
        binding.model_id,
        nil,
        proj.name,
        binding.reasoning_effort or "",
        binding.kernel_type,
        binding.fast_mode == true,
        {
            project_id = proj.cloud_project_id,
            scope = "workbench",
            workflow_role = role,
            workflow_project_id = proj._id,
            workflow_task_id = task._id,
        }
    )
    if not ok_sess or not sess then
        return nil, tostring(sess or "创建工作台步骤会话失败")
    end
    sess.title = string.format("[%s] %s (%s)", task.title or task._id, stage_key, role)
    sess.title_locked = true
    app.sessions[sess.id] = sess
    table.insert(app.session_order, 1, sess.id)

    stage_sessions[stage_key] = sess.id
    WStore.update_task_fields(user_id, task._id, { stage_sessions = stage_sessions })
    task.stage_sessions = stage_sessions
    return sess, nil
end

---格式化任务需求上下文，供各固定步骤消费（MongoDB 唯一真源，零 `.workflow/` 文件镜像）。
---@param proj table
---@param task table
---@param extra string?
---@return string
local function format_task_context(proj, task, extra)
    local parts = {
        "## 项目立项背景",
        string.format("项目名称：%s", tostring(proj.name or "")),
    }
    if type(proj.proposal_doc) == "string" and proj.proposal_doc ~= "" then
        parts[#parts + 1] = proj.proposal_doc
    end
    parts[#parts + 1] = "\n## 当前任务目标"
    parts[#parts + 1] = string.format("任务标题：%s（版本 v%d）", tostring(task.title or ""), task.plan_version or 1)
    if type(task.description) == "string" and task.description ~= "" then
        parts[#parts + 1] = "任务描述：\n" .. task.description
    end
    if type(task.acceptance_criteria) == "string" and task.acceptance_criteria ~= "" then
        parts[#parts + 1] = "验收标准：\n" .. task.acceptance_criteria
    end
    if type(task.change_notes) == "table" and #task.change_notes > 0 then
        local notes = {}
        for i, item in ipairs(task.change_notes) do
            local txt = type(item) == "table" and item.note or tostring(item)
            notes[#notes + 1] = string.format("%d. %s", i, tostring(txt))
        end
        parts[#parts + 1] = "补充变更与返工意见：\n" .. table.concat(notes, "\n")
    end
    if type(extra) == "string" and extra ~= "" then
        parts[#parts + 1] = "\n" .. extra
    end
    return table.concat(parts, "\n")
end

---@param raw any
---@return table?
local function validate_review_result(raw)
    if type(raw) ~= "table" then return nil end
    local v = raw.verdict
    if v ~= "approve" and v ~= "revise" and v ~= "reject" then
        return nil
    end
    local summary = type(raw.summary) == "string" and raw.summary or ""
    local blocking = {}
    if type(raw.blocking_issues) == "table" then
        for _, item in ipairs(raw.blocking_issues) do
            if type(item) == "string" and item ~= "" then
                blocking[#blocking + 1] = item
            end
        end
    end
    local suggestions = {}
    if type(raw.suggestions) == "table" then
        for _, item in ipairs(raw.suggestions) do
            if type(item) == "string" and item ~= "" then
                suggestions[#suggestions + 1] = item
            end
        end
    end
    return {
        verdict = v,
        summary = summary,
        blocking_issues = blocking,
        suggestions = suggestions,
    }
end

---统一核对最新任务是否仍与本次执行的 run_id / stage / round / plan_version 严格绑定（正常推进与重启恢复共用）。
---@param task table?
---@param run_id string
---@param expected_stage string
---@param expected_round integer
---@param expected_plan_version integer
---@return boolean
function Pipeline.matches_run_context(task, run_id, expected_stage, expected_round, expected_plan_version)
    if type(task) ~= "table" then return false end
    if task.current_run_id ~= run_id then return false end
    if task.stage ~= expected_stage then return false end
    if (task.round or 1) ~= (expected_round or 1) then return false end
    if (task.plan_version or 1) ~= (expected_plan_version or 1) then return false end
    return true
end

---4 项严格核对：仅当 `run._id == task.current_run_id`、阶段/轮次/方案版本一致、业务完成且 `result_committed == true` 时返回该 run。
---@param user_id string
---@param task table
---@return table?
function Pipeline.find_committed_current_run(user_id, task)
    if type(task) ~= "table" or type(task.current_run_id) ~= "string" or task.current_run_id == "" then
        return nil
    end
    local run = WStore.get_run(user_id, task.current_run_id)
    if not run then return nil end
    if not Pipeline.matches_run_context(task, run._id, run.stage, run.round or 1, run.plan_version or 1) then
        return nil
    end
    if run.status ~= "completed" then return nil end
    if run.result_committed ~= true then return nil end
    if (run.stage == "review_loop" and run.role == "reviewer") or run.stage == "final_review" then
        if run.verdict ~= "approve" and run.verdict ~= "revise" and run.verdict ~= "reject" then
            return nil
        end
    end
    return run
end

---统一 `implement` 二次确认门禁：`standard` 终审通过、`fast_track` 出队与人工拍板共用同一入口。
---每次决策前强制回读最新项目状态与门禁配置，并校验任务 CAS 返回值。
---@param wf agent.Workflow
---@param _proj table?
---@param task table
---@return string? next_status
function Pipeline.enter_implement_or_pending_start(wf, _proj, task)
    local user_id = wf.app.identity.user_id
    local latest_proj = WStore.get_project(user_id, task.project_id)
    if not latest_proj or latest_proj.status ~= "active" or type(latest_proj.pending_op) == "table" then
        return nil
    end
    if latest_proj.confirm_before_implement == true then
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "pending_start",
            status = "pending_start",
            blocked_reason = "",
            current_run_id = "",
            step_auto_resume_count = 0,
        })
        if not ok_cas then return nil end
        wf:publish_task(task._id)
        return "pending_start"
    end
    local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
        stage = "implement",
        status = "running",
        blocked_reason = "",
        implement_dispatched = false,
        current_run_id = "",
        step_auto_resume_count = 0,
    })
    if not ok_cas then return nil end
    wf:publish_task(task._id)
    return "running"
end

---@param wf agent.Workflow
---@param proj table
---@param task table
---@param run table
---@return boolean continue_loop
local function advance_from_committed_run(wf, proj, task, run)
    local user_id = wf.app.identity.user_id
    local max_rounds = workflow_limits()
    local stage = task.stage

    if stage == "draft_plan" then
        local plan = (type(run.output_text) == "string" and run.output_text ~= "")
            and run.output_text or task.plan_content
        if type(plan) ~= "string" or plan == "" then
            return false
        end
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            plan_content = plan,
            stage = "review_loop",
            round = task.round or 1,
            step_auto_resume_count = 0,
            blocked_reason = "",
        })
        if not ok_cas then return false end
        wf:publish_task(task._id)
        return true
    elseif stage == "review_loop" then
        if run.role == "reviewer" then
            if run.verdict == "approve" then
                local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
                    stage = "self_review",
                    step_auto_resume_count = 0,
                    blocked_reason = "",
                })
                if not ok_cas then return false end
                wf:publish_task(task._id)
                return true
            elseif run.verdict == "reject" or (task.round or 1) >= max_rounds then
                local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
                    status = "needs_human",
                    blocked_reason = run.verdict == "reject" and "review_rejected" or "review_max_rounds",
                    step_auto_resume_count = 0,
                })
                if not ok_cas then return false end
                wf:publish_task(task._id)
                return false
            end
            -- reviewer 要求 revise 且未达上限：由后续主循环直接执行 drafter 修订
            return true
        else
            -- drafter 修订已完成：合并方案正文并递增轮次进入下一轮互审
            local fields = {
                round = (task.round or 1) + 1,
                step_auto_resume_count = 0,
                blocked_reason = "",
            }
            if type(run.output_text) == "string" and run.output_text ~= "" then
                fields.plan_content = run.output_text
            end
            local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, fields)
            if not ok_cas then return false end
            wf:publish_task(task._id)
            return true
        end
    elseif stage == "self_review" then
        local summary = (type(run.summary) == "string" and run.summary ~= "")
            and run.summary or (task.review_summary or "")
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            review_summary = summary,
            stage = "final_review",
            step_auto_resume_count = 0,
            blocked_reason = "",
        })
        if not ok_cas then return false end
        wf:publish_task(task._id)
        return true
    elseif stage == "final_review" then
        if run.verdict == "approve" then
            local next_status = Pipeline.enter_implement_or_pending_start(wf, proj, task)
            return next_status == "running"
        end
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "needs_human",
            blocked_reason = "final_review_rejected",
            step_auto_resume_count = 0,
        })
        if not ok_cas then return false end
        wf:publish_task(task._id)
        return false
    elseif stage == "implement" then
        local ok_cas = WStore.update_task_cas(user_id, task._id, task.revision, {
            stage = "awaiting_acceptance",
            status = "awaiting_acceptance",
            blocked_reason = "",
            step_auto_resume_count = 0,
        })
        if not ok_cas then return false end
        wf:publish_task(task._id)
        return false
    end
    return false
end

---处理只读方案阶段失败/限流/沙盒满/取消/停服，返回是否继续循环。
---@param wf agent.Workflow
---@param task table
---@param run_id string
---@param kernel_type string
---@param outcome table
---@return boolean continue_loop
local function handle_readonly_failure(wf, task, run_id, kernel_type, outcome)
    local user_id = wf.app.identity.user_id
    local _, max_resume = workflow_limits()
    local now = WStore.now_ms()
    local err_kind = outcome.error_kind or "cli_failed"
    local cancel_reason = wf.cancel_reasons[task._id]

    if wf.draining or wf.app.closed then
        WStore.update_run_fields(user_id, run_id, {
            status = "shutdown_interrupted",
            finished_at = now,
        })
        -- 正常停服不增加 step_auto_resume_count，下次开机免费续跑。
        return false
    end

    if cancel_reason ~= nil or err_kind == "cancelled" then
        WStore.update_run_fields(user_id, run_id, {
            status = "cancelled",
            finished_at = now,
        })
        return false
    end

    if outcome.termination_state == "unconfirmed" or err_kind == "remote_stop_unconfirmed" then
        WStore.update_run_fields(user_id, run_id, {
            status = "failed",
            summary = "远端沙盒退出状态未确认",
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh and fresh.status == "running"
            and Pipeline.matches_run_context(fresh, run_id, task.stage, task.round or 1, task.plan_version or 1) then
            if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                    status = "needs_human",
                    blocked_reason = "remote_stop_unconfirmed",
                }) then
                wf:publish_task(fresh._id)
            end
        end
        return false
    end

    if err_kind == "sandbox_capacity_full" then
        WStore.update_run_fields(user_id, run_id, {
            status = "cancelled",
            summary = "沙盒容量已满，进入合并抖动排队等待",
            finished_at = now,
        })
        local ready = wf.cooldown:wait_sandbox_capacity(task._id)
        return ready and not wf.draining and not wf.app.closed and wf.cancel_reasons[task._id] == nil
    end

    if err_kind == "cli_rate_limited" then
        local until_ms = wf.cooldown:record_rate_limit(kernel_type, outcome.retry_after_seconds)
        WStore.update_run_fields(user_id, run_id, {
            status = "rate_limited",
            summary = "触发配额限流，进入冷却等待",
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if not fresh or fresh.status ~= "running"
            or not Pipeline.matches_run_context(fresh, run_id, task.stage, task.round or 1, task.plan_version or 1) then
            return false
        end
        if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "cooling_down",
                cooldown_until = until_ms,
            }) then
            return false
        end
        wf:publish_task(fresh._id)
        local ready = wf.cooldown:wait_cooldown(kernel_type, until_ms, task._id)
        if not ready or wf.draining or wf.app.closed or wf.cancel_reasons[task._id] ~= nil then
            return false
        end
        local after = WStore.get_task(user_id, task._id)
        if not after or after.status ~= "cooling_down" then return false end
        WStore.clear_task_fields(user_id, after._id, { cooldown_until = "" }, {
            status = "running",
            revision = (after.revision or 1) + 1,
        })
        wf:publish_task(after._id)
        return true
    end

    if err_kind == "cli_auth_expired" then
        WStore.update_run_fields(user_id, run_id, {
            status = "failed",
            summary = "内核凭据已过期",
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh and fresh.status == "running"
            and Pipeline.matches_run_context(fresh, run_id, task.stage, task.round or 1, task.plan_version or 1) then
            if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                    status = "needs_human",
                    blocked_reason = "cli_auth_expired",
                }) then
                wf:publish_task(fresh._id)
            end
        end
        return false
    end

    -- 其余只读阶段临时失败/异常崩溃：单步自动重试 1..max_resume 次，第 max_resume+1 次转 needs_human。
    WStore.update_run_fields(user_id, run_id, {
        status = "crash_interrupted",
        summary = tostring(outcome.error and outcome.error.message or outcome.message or err_kind),
        finished_at = now,
    })
    local fresh = WStore.get_task(user_id, task._id)
    if not fresh or fresh.status ~= "running"
        or not Pipeline.matches_run_context(fresh, run_id, task.stage, task.round or 1, task.plan_version or 1) then
        return false
    end
    local next_count = (fresh.step_auto_resume_count or 0) + 1
    if next_count <= max_resume then
        if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                step_auto_resume_count = next_count,
            }) then
            return false
        end
        wf:publish_task(fresh._id)
        return true
    end
    if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
            status = "needs_human",
            blocked_reason = "step_failed_max_retries",
            step_auto_resume_count = next_count,
        }) then
        wf:publish_task(fresh._id)
    end
    return false
end

---执行单个只读步骤并返回 `(outcome, run_id, binding)`。
---@param wf agent.Workflow
---@param proj table
---@param task table
---@param stage_key string
---@param role "drafter"|"reviewer"|"final_reviewer"
---@param prompt string
---@param role_instruction string
---@param output_schema table?
---@return table? outcome
---@return string? run_id
---@return table? binding
local function execute_readonly_step(wf, proj, task, stage_key, role, prompt, role_instruction, output_schema)
    local user_id = wf.app.identity.user_id
    local binding = Pipeline.resolve_role_binding(wf.app, proj, role)

    if output_schema ~= nil and not KernelRegistry.capabilities(binding.kernel_type).supports_structured_output then
        local fresh = WStore.get_task(user_id, task._id)
        if fresh then
            WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = "unsupported_structured_output",
            })
            wf:publish_task(fresh._id)
        end
        return nil, nil, binding
    end

    local prov_ok, prov_err = refresh_native_provider_if_needed(wf.app, binding.kernel_type)
    if not prov_ok then
        local fresh = WStore.get_task(user_id, task._id)
        if fresh then
            WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = "provider_unavailable",
            })
            wf:publish_task(fresh._id)
        end
        log.failure("agent.workflow", "provider_unavailable task=" .. task._id, prov_err)
        return nil, nil, binding
    end

    local stage_session, sess_err = ensure_stage_session(wf, proj, task, stage_key, role, binding)
    if not stage_session then
        log.failure("agent.workflow", "stage_session task=" .. task._id, sess_err)
        local fresh = WStore.get_task(user_id, task._id)
        if fresh then
            WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = "stage_session_failed",
            })
            wf:publish_task(fresh._id)
        end
        return nil, nil, binding
    end

    local run_id = WStore.make_run_id()
    WStore.insert_run({
        _id = run_id,
        user_id = user_id,
        project_id = proj._id,
        task_id = task._id,
        stage = task.stage,
        round = task.round or 1,
        plan_version = task.plan_version or 1,
        role = role,
        kernel_type = binding.kernel_type,
        model_id = binding.model_id,
        session_id = stage_session.id,
        agent_run_id = "",
        status = "running",
        verdict = "",
        summary = "",
        blocking_issues = {},
        result_committed = false,
        checkpoint_id = "",
    })
    WStore.update_task_fields(user_id, task._id, { current_run_id = run_id })
    task.current_run_id = run_id
    wf:publish_task(task._id)

    local outcome, agent_run_id = stage_session:run_orchestrated_turn({
        text = prompt,
        mode = "read_only",
        is_orchestrated = true,
        disable_ask_user = true,
        role_instruction = role_instruction,
        output_schema = output_schema,
    }, {
        on_run_started = function(agent_run)
            wf.active_runs[task._id] = agent_run
            if wf.draining or wf.app.closed or wf.cancel_reasons[task._id] ~= nil then
                pcall(agent_run.cancel, agent_run)
            end
        end,
    })
    wf.active_runs[task._id] = nil
    if type(agent_run_id) == "string" and agent_run_id ~= "" then
        pcall(WStore.update_run_fields, user_id, run_id, { agent_run_id = agent_run_id })
    end
    return outcome, run_id, binding
end

---执行可写编码阶段（`implement`）：独占可写沙盒 + `wf-<task_id>-base` 保护 + 两步屏障 + 正常退出亦确认销毁 + 绝不自动重跑已派发轮次。
---@param wf agent.Workflow
---@param proj table
---@param task table
---@return boolean continue_loop
local function execute_implement_stage(wf, proj, task)
    local user_id = wf.app.identity.user_id

    -- 1. 如已存在残留未确认销毁的 `active_exec`，严禁重复派发！
    if type(task.active_exec) == "table" and type(task.active_exec.exec_id) == "string"
        and task.active_exec.exec_id ~= "" then
        WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "needs_human",
            blocked_reason = "remote_stop_unconfirmed",
        })
        wf:publish_task(task._id)
        return false
    end

    -- 2. 若已派发过且未经人工显式恢复（例如重启后误入），严禁自动重跑！
    if task.implement_dispatched == true then
        WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "needs_human",
            blocked_reason = "implement_interrupted",
        })
        wf:publish_task(task._id)
        return false
    end

    -- 3. 首次开工拍 `wf-<task_id>-base`；返工/恢复绝不覆盖原基准快照！
    if type(task.base_checkpoint_id) ~= "string" or task.base_checkpoint_id == "" then
        local ok_root, project_root = pcall(require("agent.projects").by_id, wf.app, proj.cloud_project_id)
        if not ok_root or type(project_root) ~= "string" then
            WStore.update_task_cas(user_id, task._id, task.revision, {
                status = "needs_human",
                blocked_reason = "checkpoint_failed",
            })
            wf:publish_task(task._id)
            return false
        end
        local base_cp_id = WStore.base_checkpoint_id_for(task._id)
        local repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, user_id, proj.storage_key)
        local ok_cp, cp = pcall(GitCheckpoint.create, project_root, repo_dir, base_cp_id)
        if not ok_cp or type(cp) ~= "table" or cp.checkpoint_id ~= base_cp_id then
            log.failure("agent.workflow", "base_checkpoint task=" .. task._id, cp)
            WStore.update_task_cas(user_id, task._id, task.revision, {
                status = "needs_human",
                blocked_reason = "checkpoint_failed",
            })
            wf:publish_task(task._id)
            return false
        end
        local ok_set = WStore.update_task_cas(user_id, task._id, task.revision, {
            base_checkpoint_id = base_cp_id,
        })
        if not ok_set then return false end
        task = WStore.get_task(user_id, task._id)
        if not task or task.status ~= "running" then return false end
        wf:publish_task(task._id)
    end

    local binding = Pipeline.resolve_role_binding(wf.app, proj, "developer")
    local prov_ok, prov_err = refresh_native_provider_if_needed(wf.app, binding.kernel_type)
    if not prov_ok then
        log.failure("agent.workflow", "implement_provider task=" .. task._id, prov_err)
        WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "needs_human",
            blocked_reason = "provider_unavailable",
        })
        wf:publish_task(task._id)
        return false
    end

    local stage_session, sess_err = ensure_stage_session(wf, proj, task, "implement", "developer", binding)
    if not stage_session then
        log.failure("agent.workflow", "implement_session task=" .. task._id, sess_err)
        WStore.update_task_cas(user_id, task._id, task.revision, {
            status = "needs_human",
            blocked_reason = "stage_session_failed",
        })
        wf:publish_task(task._id)
        return false
    end

    -- 4. 原子预写 `workflow_runs` + `implement_dispatched = true` + `current_run_id` + `active_exec(starting)`！
    local run_id = WStore.make_run_id()
    local expected_round = task.round or 1
    local expected_plan_version = task.plan_version or 1
    local exec_id = "wexec-" .. WStore.make_op_id()
    local lease_key = "workflow:" .. proj._id .. ":" .. task._id
    local template_name
    if binding.kernel_type == "agy" then
        template_name = "agy-rw"
    elseif binding.kernel_type == "codex" then
        template_name = "codex-rw"
    else
        template_name = (config.tools and config.tools.sandbox_template) or "workspace"
    end

    WStore.insert_run({
        _id = run_id,
        user_id = user_id,
        project_id = proj._id,
        task_id = task._id,
        stage = "implement",
        round = task.round or 1,
        plan_version = task.plan_version or 1,
        role = "developer",
        kernel_type = binding.kernel_type,
        model_id = binding.model_id,
        session_id = stage_session.id,
        agent_run_id = "",
        status = "running",
        verdict = "",
        summary = "",
        blocking_issues = {},
        result_committed = false,
        checkpoint_id = task.base_checkpoint_id,
    })

    local active_exec = {
        exec_id = exec_id,
        state = "starting",
        template_name = template_name,
        lease_key = lease_key,
        lease_hash = "",
        started_at = WStore.now_ms(),
    }
    local prewrote = WStore.set_task_active_exec_if_absent(user_id, task._id, active_exec, {
        implement_dispatched = true,
        current_run_id = run_id,
    })
    if not prewrote then
        WStore.update_run_fields(user_id, run_id, { status = "failed", finished_at = WStore.now_ms() })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh then
            WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = "active_exec_conflict",
            })
            wf:publish_task(fresh._id)
        end
        return false
    end
    wf:publish_task(task._id)

    local plan_section = ""
    if task.flow_mode == "standard" and type(task.plan_content) == "string" and task.plan_content ~= "" then
        plan_section = "## 已批准执行方案（唯一权威真源）\n" .. task.plan_content
    else
        plan_section = "## 快速通道开发指令\n请直接依据上述项目背景、任务目标、验收标准与变更意见在工作区中完成编码和验证。"
    end
    local dev_prompt = format_task_context(proj, task, plan_section)
    local dev_instruction = "你是严格按已批准方案实施代码的工程师。请在 /workspace 目录内完成代码改动与自测验证，禁止推送远端仓库或发布应用，最后输出简洁的改动与验证摘要。"

    local sandbox_coords_persisted = false
    local outcome, agent_run_id = stage_session:run_orchestrated_turn({
        text = dev_prompt,
        mode = "workspace_write",
        is_orchestrated = true,
        disable_ask_user = true,
        strict_tool_whitelist = binding.kernel_type == KernelRegistry.DEFAULT
            and Pipeline.implement_tool_whitelist(wf.app.tool_registry) or nil,
        role_instruction = dev_instruction,
        exclusive_lease_key = lease_key,
        require_destroy_on_exit = true,
        exec_id = exec_id,
    }, {
        base_checkpoint_id = task.base_checkpoint_id,
        on_run_started = function(agent_run)
            wf.active_runs[task._id] = agent_run
            if wf.draining or wf.app.closed or wf.cancel_reasons[task._id] ~= nil then
                pcall(agent_run.cancel, agent_run)
            end
        end,
        on_instance_meta = function(meta)
            if type(meta) ~= "table"
                or type(meta.pod_name) ~= "string" or meta.pod_name == ""
                or type(meta.pod_uid) ~= "string" or meta.pod_uid == "" then
                return false, "独占可写沙盒缺少 pod_name 或 pod_uid"
            end
            local ok_u, matched = pcall(WStore.update_task_active_exec_if, user_id, task._id, exec_id, {
                state = "running",
                pod_name = meta.pod_name,
                pod_uid = meta.pod_uid,
                lease_hash = type(meta.lease_hash) == "string" and meta.lease_hash or "",
            })
            if not ok_u or matched ~= true then
                return false, "持久化任务独占沙盒坐标未确认"
            end
            sandbox_coords_persisted = true
            return true
        end,
    })
    wf.active_runs[task._id] = nil
    if type(agent_run_id) == "string" and agent_run_id ~= "" then
        pcall(WStore.update_run_fields, user_id, run_id, { agent_run_id = agent_run_id })
    end

    local now = WStore.now_ms()
    local err_kind = outcome.error_kind or "cli_failed"
    local cancel_reason = wf.cancel_reasons[task._id]

    -- 5. 分支 A：明确执行前拒绝（载荷未发出，dispatched_to_remote == false 且 termination_state == "not_started"）
    --    按 exec_id 条件回退 implement_dispatched = false 并经 $unset 删除 active_exec！
    if outcome.dispatched_to_remote == false and outcome.termination_state == "not_started" then
        WStore.clear_task_active_exec_if(user_id, task._id, exec_id, {
            implement_dispatched = false,
        })
        if wf.draining or wf.app.closed then
            WStore.update_run_fields(user_id, run_id, {
                status = "shutdown_interrupted",
                finished_at = now,
            })
            return false
        end
        if cancel_reason ~= nil or err_kind == "cancelled" then
            WStore.update_run_fields(user_id, run_id, {
                status = "cancelled",
                finished_at = now,
            })
            return false
        end
        if err_kind == "sandbox_capacity_full" then
            WStore.update_run_fields(user_id, run_id, {
                status = "cancelled",
                summary = "沙盒容量已满，等待容量释放后派发编码",
                finished_at = now,
            })
            local ready = wf.cooldown:wait_sandbox_capacity(task._id)
            return ready and not wf.draining and not wf.app.closed and wf.cancel_reasons[task._id] == nil
        end
        if err_kind == "cli_auth_expired" then
            WStore.update_run_fields(user_id, run_id, {
                status = "failed",
                summary = "编码内核凭据已过期",
                finished_at = now,
            })
            local fresh = WStore.get_task(user_id, task._id)
            if fresh and fresh.status == "running"
                and Pipeline.matches_run_context(fresh, run_id, "implement", expected_round, expected_plan_version) then
                if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                        status = "needs_human",
                        blocked_reason = "cli_auth_expired",
                    }) then
                    wf:publish_task(fresh._id)
                end
            end
            return false
        end
        WStore.update_run_fields(user_id, run_id, {
            status = "failed",
            summary = tostring(outcome.error and outcome.error.message or err_kind),
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh and fresh.status == "running"
            and Pipeline.matches_run_context(fresh, run_id, "implement", expected_round, expected_plan_version) then
            if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                    status = "needs_human",
                    blocked_reason = err_kind,
                }) then
                wf:publish_task(fresh._id)
            end
        end
        return false
    end

    -- 6. 分支 B：已派发执行（dispatched_to_remote == true）——强制核验独占可写沙盒销毁确认！
    local destroyed_cleanly = false
    if outcome.termination_state == "confirmed_destroyed" then
        destroyed_cleanly = true
    elseif outcome.termination_state == "confirmed_exited"
        and binding.kernel_type == KernelRegistry.DEFAULT
        and not sandbox_coords_persisted then
        -- native 编码轮次全程未打开任何沙盒进程（active_exec 仍处于 starting），确认无残留 Pod。
        destroyed_cleanly = true
    end

    if not destroyed_cleanly then
        -- 绝不清除 active_exec！标记 state = "unconfirmed" 并转 needs_human，阻断回滚/续跑/删项目！
        pcall(WStore.update_task_active_exec_if, user_id, task._id, exec_id, { state = "unconfirmed" })
        WStore.update_run_fields(user_id, run_id, {
            status = "failed",
            summary = "独占可写沙盒销毁未确认，已保留现场交人工核实",
            result_committed = false,
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh then
            WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = "remote_stop_unconfirmed",
            })
            wf:publish_task(fresh._id)
        end
        return false
    end

    -- 独占可写沙盒已确认彻底销毁：按 exec_id 条件 $unset 清除 active_exec！
    local cleared_exec = WStore.clear_task_active_exec_if(user_id, task._id, exec_id)
    if not cleared_exec then
        log.failure("agent.workflow", "clear_active_exec task=" .. task._id .. " exec=" .. exec_id, "not_matched")
    end
    wf.cooldown:notify_sandbox_freed()

    -- 7. 双前提严格门禁：仅当 ① 模型业务成功 且 ② 独占可写沙盒已确认销毁 且非停服/取消，才写 result_committed = true！
    if outcome.ok == true and not wf.draining and not wf.app.closed and cancel_reason == nil then
        wf.cooldown:record_success(binding.kernel_type)
        local summary = type(outcome.text) == "string" and outcome.text or "编码执行完成"
        WStore.update_run_fields(user_id, run_id, {
            status = "completed",
            summary = summary,
            result_committed = true,
            checkpoint_id = task.base_checkpoint_id,
            finished_at = now,
        })
        local fresh = WStore.get_task(user_id, task._id)
        if fresh and fresh.status == "running"
            and Pipeline.matches_run_context(fresh, run_id, "implement", expected_round, expected_plan_version) then
            if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                    stage = "awaiting_acceptance",
                    status = "awaiting_acceptance",
                    blocked_reason = "",
                    step_auto_resume_count = 0,
                }) then
                wf:publish_task(fresh._id)
            end
        end
        return false
    end

    -- 8. 已派发编码期发生任何中断、停服、限流、临时错误或模型失败：
    --    绝不写 result_committed = true，绝不自动重跑，一律保持 implement_dispatched = true 交人工！
    local run_status = "failed"
    if wf.draining or wf.app.closed then
        run_status = "shutdown_interrupted"
    elseif cancel_reason ~= nil or err_kind == "cancelled" then
        run_status = "cancelled"
    elseif err_kind == "cli_rate_limited" then
        run_status = "rate_limited"
    elseif err_kind == "cli_transient" then
        run_status = "crash_interrupted"
    end
    WStore.update_run_fields(user_id, run_id, {
        status = run_status,
        summary = tostring(outcome.error and outcome.error.message or outcome.message or run_status),
        result_committed = false,
        finished_at = now,
    })

    if cancel_reason == "pause" then
        -- 暂停分支保留 base_checkpoint_id 与 implement_dispatched = true（仍占用项目），由 pause_task 落 paused。
        return false
    end
    local blocked_reason = "implement_interrupted"
    if cancel_reason == "change_requested" then
        blocked_reason = "change_requested"
    elseif err_kind == "cli_auth_expired" then
        blocked_reason = "cli_auth_expired"
    end
    local fresh = WStore.get_task(user_id, task._id)
    if fresh and fresh.status == "running"
        and Pipeline.matches_run_context(fresh, run_id, "implement", expected_round, expected_plan_version) then
        if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                status = "needs_human",
                blocked_reason = blocked_reason,
            }) then
            wf:publish_task(fresh._id)
        end
    end
    return false
end

---运行任务固定流程主循环（运行于独立协程，绝不持有用户锁等待 LLM/沙盒/冷却）。
---@param wf agent.Workflow
---@param task_id string
function Pipeline.run_task_loop(wf, task_id)
    if wf.draining or wf.app.closed then return end
    if wf.running_tasks[task_id] then return end
    wf.running_tasks[task_id] = true

    skynet.fork(function()
        local co = coroutine.running()
        wf.active_coros[co] = true
        local _guard <close> = setmetatable({}, {
            __close = function()
                wf.running_tasks[task_id] = nil
                wf.active_runs[task_id] = nil
                wf.cancel_reasons[task_id] = nil
                wf.active_coros[co] = nil
            end,
        })
        local _ = _guard

        local user_id = wf.app.identity.user_id
        local max_rounds = workflow_limits()

        while not wf.draining and not wf.app.closed do
            local task = WStore.get_task(user_id, task_id)
            if not task then break end

            -- 1. 冷却恢复路径：冷却到期后切回 running 再继续
            if task.status == "cooling_down" then
                local binding = Pipeline.resolve_role_binding(wf.app, WStore.get_project(user_id, task.project_id) or {},
                    task.stage == "review_loop" and "reviewer"
                    or (task.stage == "final_review" and "final_reviewer" or "drafter"))
                local ready = wf.cooldown:wait_cooldown(binding.kernel_type, task.cooldown_until or 0, task._id)
                if not ready or wf.draining or wf.app.closed or wf.cancel_reasons[task._id] ~= nil then
                    break
                end
                local after = WStore.get_task(user_id, task._id)
                if not after or after.status ~= "cooling_down" then break end
                WStore.clear_task_fields(user_id, after._id, { cooldown_until = "" }, {
                    status = "running",
                    revision = (after.revision or 1) + 1,
                })
                wf:publish_task(after._id)
                task = WStore.get_task(user_id, task_id)
                if not task then break end
            end

            if task.status ~= "running" or type(task.pending_op) == "table" then
                break
            end
            local proj = WStore.get_project(user_id, task.project_id)
            if not proj or proj.status ~= "active" or type(proj.pending_op) == "table" then
                break
            end

            -- 2. 先校验当前 `current_run_id` 是否已有满足 4 项绑定的已提交结果（防重复重跑，且互审达上限时严禁突破轮次）
            local committed = Pipeline.find_committed_current_run(user_id, task)
            local can_revise_from_committed = committed ~= nil
                and task.stage == "review_loop"
                and committed.role == "reviewer"
                and committed.verdict == "revise"
                and (task.round or 1) < max_rounds
            if committed and not can_revise_from_committed then
                local cont = advance_from_committed_run(wf, proj, task, committed)
                if not cont then break end
                -- 进入下一阶段重新加载 task
                goto continue_loop
            end

            -- 3. 分阶段固定编排执行
            local expected_stage = task.stage
            local expected_round = task.round or 1
            local expected_plan_version = task.plan_version or 1
            if task.stage == "draft_plan" then
                local prompt = format_task_context(proj, task,
                    "请只读分析 /workspace 现有代码结构与约束，给出完整、可落地、含验收步骤的实施方案 Markdown（切勿尝试修改任何文件）。")
                local outcome, run_id, binding = execute_readonly_step(
                    wf, proj, task, "draft_plan", "drafter", prompt,
                    "你是只读架构与方案起草专家。请只读分析代码并输出清晰、可执行的方案 Markdown，绝不修改文件。",
                    nil
                )
                if not outcome or not run_id then break end
                if outcome.ok and type(outcome.text) == "string" and outcome.text:match("%S") then
                    wf.cooldown:record_success(binding.kernel_type)
                    WStore.update_run_fields(user_id, run_id, {
                        status = "completed",
                        summary = "已完成方案初稿",
                        output_text = outcome.text,
                        result_committed = true,
                        finished_at = WStore.now_ms(),
                    })
                    local fresh = WStore.get_task(user_id, task._id)
                    if not fresh or fresh.status ~= "running"
                        or not Pipeline.matches_run_context(
                            fresh, run_id, expected_stage, expected_round, expected_plan_version) then
                        break
                    end
                    if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                            plan_content = outcome.text,
                            stage = "review_loop",
                            round = fresh.round or 1,
                            step_auto_resume_count = 0,
                            blocked_reason = "",
                        }) then
                        break
                    end
                    wf:publish_task(fresh._id)
                else
                    if not handle_readonly_failure(wf, task, run_id, binding.kernel_type, outcome) then
                        break
                    end
                end
            elseif task.stage == "review_loop" then
                local need_revise_from = can_revise_from_committed and committed or nil
                if not need_revise_from then
                    local prompt = format_task_context(proj, task,
                        "## 待审实施方案（第 " .. tostring(task.round or 1) .. " 轮互审）\n"
                        .. tostring(task.plan_content or "")
                        .. "\n\n请只读对照 /workspace 代码严格审查方案的可行性、边界风险与验收覆盖，严格输出指定 JSON 结构。")
                    local outcome, run_id, binding = execute_readonly_step(
                        wf, proj, task, "review_loop", "reviewer", prompt,
                        "你是严格的只读方案审稿专家。请对照代码逐条核验方案，并仅输出符合 JSON Schema 的审稿结论。",
                        REVIEW_OUTPUT_SCHEMA
                    )
                    if not outcome or not run_id then break end
                    local sr = outcome.ok and validate_review_result(outcome.structured_result) or nil
                    if sr then
                        wf.cooldown:record_success(binding.kernel_type)
                        WStore.update_run_fields(user_id, run_id, {
                            status = "completed",
                            verdict = sr.verdict,
                            summary = sr.summary,
                            blocking_issues = sr.blocking_issues,
                            result_committed = true,
                            finished_at = WStore.now_ms(),
                        })
                        local fresh = WStore.get_task(user_id, task._id)
                        if not fresh or fresh.status ~= "running"
                            or not Pipeline.matches_run_context(
                                fresh, run_id, expected_stage, expected_round, expected_plan_version) then
                            break
                        end
                        if sr.verdict == "approve" then
                            if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                                    stage = "self_review",
                                    step_auto_resume_count = 0,
                                    blocked_reason = "",
                                }) then
                                break
                            end
                            wf:publish_task(fresh._id)
                            goto continue_loop
                        elseif sr.verdict == "reject" or (fresh.round or 1) >= max_rounds then
                            if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                                    status = "needs_human",
                                    blocked_reason = sr.verdict == "reject" and "review_rejected" or "review_max_rounds",
                                    step_auto_resume_count = 0,
                                }) then
                                wf:publish_task(fresh._id)
                            end
                            break
                        else
                            need_revise_from = {
                                summary = sr.summary,
                                blocking_issues = sr.blocking_issues,
                            }
                            task = fresh
                        end
                    else
                        local fail_outcome = outcome.ok and {
                            ok = false,
                            error_kind = "cli_failed",
                            message = "审稿输出未满足 JSON Schema 契约",
                        } or outcome
                        if not handle_readonly_failure(wf, task, run_id, binding.kernel_type, fail_outcome) then
                            break
                        end
                        goto continue_loop
                    end
                end

                -- 互审要求修订：由 drafter 只读修订方案并推进轮次（先回读最新项目配置）
                proj = WStore.get_project(user_id, task.project_id)
                if not proj or proj.status ~= "active" or type(proj.pending_op) == "table" then break end
                local issues_lines = {}
                for i, issue in ipairs(need_revise_from.blocking_issues or {}) do
                    issues_lines[#issues_lines + 1] = string.format("%d. %s", i, tostring(issue))
                end
                local revise_prompt = format_task_context(proj, task,
                    "## 当前方案正文\n" .. tostring(task.plan_content or "")
                    .. "\n\n## 第 " .. tostring(task.round or 1) .. " 轮审稿意见\n"
                    .. "摘要：" .. tostring(need_revise_from.summary or "") .. "\n"
                    .. (#issues_lines > 0 and ("阻断问题：\n" .. table.concat(issues_lines, "\n") .. "\n") or "")
                    .. "\n请针对全部阻断问题修订并输出完整的最新版实施方案 Markdown（只读，绝不修改文件）。")
                local rev_outcome, rev_run_id, rev_binding = execute_readonly_step(
                    wf, proj, task, "draft_plan", "drafter", revise_prompt,
                    "你是只读方案起草专家。请根据审稿阻断项完整修订实施方案 Markdown，绝不修改代码文件。",
                    nil
                )
                if not rev_outcome or not rev_run_id then break end
                if rev_outcome.ok and type(rev_outcome.text) == "string" and rev_outcome.text:match("%S") then
                    wf.cooldown:record_success(rev_binding.kernel_type)
                    WStore.update_run_fields(user_id, rev_run_id, {
                        status = "completed",
                        summary = "已按审稿意见修订方案",
                        output_text = rev_outcome.text,
                        result_committed = true,
                        finished_at = WStore.now_ms(),
                    })
                    local fresh = WStore.get_task(user_id, task._id)
                    if not fresh or fresh.status ~= "running"
                        or not Pipeline.matches_run_context(
                            fresh, rev_run_id, expected_stage, expected_round, expected_plan_version) then
                        break
                    end
                    if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                            plan_content = rev_outcome.text,
                            round = (fresh.round or 1) + 1,
                            step_auto_resume_count = 0,
                            blocked_reason = "",
                        }) then
                        break
                    end
                    wf:publish_task(fresh._id)
                else
                    if not handle_readonly_failure(wf, task, rev_run_id, rev_binding.kernel_type, rev_outcome) then
                        break
                    end
                end
            elseif task.stage == "self_review" then
                local prompt = format_task_context(proj, task,
                    "## 已通过互审的实施方案\n" .. tostring(task.plan_content or "")
                    .. "\n\n请对该方案做一轮整体只读自查：核对全局一致性、异常时序、接口契约与遗漏项，输出简洁清晰的自查结论与关键保障清单。")
                local outcome, run_id, binding = execute_readonly_step(
                    wf, proj, task, "self_review", "drafter", prompt,
                    "你是只读方案自查专家。请整体复核最终方案并给出可交给终审核验的自查结论，绝不修改文件。",
                    nil
                )
                if not outcome or not run_id then break end
                if outcome.ok and type(outcome.text) == "string" and outcome.text:match("%S") then
                    wf.cooldown:record_success(binding.kernel_type)
                    WStore.update_run_fields(user_id, run_id, {
                        status = "completed",
                        summary = outcome.text,
                        result_committed = true,
                        finished_at = WStore.now_ms(),
                    })
                    local fresh = WStore.get_task(user_id, task._id)
                    if not fresh or fresh.status ~= "running"
                        or not Pipeline.matches_run_context(
                            fresh, run_id, expected_stage, expected_round, expected_plan_version) then
                        break
                    end
                    if not WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                            review_summary = outcome.text,
                            stage = "final_review",
                            step_auto_resume_count = 0,
                            blocked_reason = "",
                        }) then
                        break
                    end
                    wf:publish_task(fresh._id)
                else
                    if not handle_readonly_failure(wf, task, run_id, binding.kernel_type, outcome) then
                        break
                    end
                end
            elseif task.stage == "final_review" then
                local prompt = format_task_context(proj, task,
                    "## 最终实施方案\n" .. tostring(task.plan_content or "")
                    .. "\n\n## 自查结论\n" .. tostring(task.review_summary or "")
                    .. "\n\n请对照代码完成最终放行审查（最多 1 轮），严格输出 JSON 结论。若有任何阻断缺陷请勿 approve。")
                local outcome, run_id, binding = execute_readonly_step(
                    wf, proj, task, "final_review", "final_reviewer", prompt,
                    "你是终审把关专家。请只读核查最终方案与自查结论，仅输出符合 JSON Schema 的放行结论。",
                    REVIEW_OUTPUT_SCHEMA
                )
                if not outcome or not run_id then break end
                local sr = outcome.ok and validate_review_result(outcome.structured_result) or nil
                if sr then
                    wf.cooldown:record_success(binding.kernel_type)
                    WStore.update_run_fields(user_id, run_id, {
                        status = "completed",
                        verdict = sr.verdict,
                        summary = sr.summary,
                        blocking_issues = sr.blocking_issues,
                        result_committed = true,
                        finished_at = WStore.now_ms(),
                    })
                    local fresh = WStore.get_task(user_id, task._id)
                    if not fresh or fresh.status ~= "running"
                        or not Pipeline.matches_run_context(
                            fresh, run_id, expected_stage, expected_round, expected_plan_version) then
                        break
                    end
                    if sr.verdict == "approve" then
                        local next_status = Pipeline.enter_implement_or_pending_start(wf, proj, fresh)
                        if next_status ~= "running" then break end
                    else
                        -- 终审不通过严禁进入 implement！
                        if WStore.update_task_cas(user_id, fresh._id, fresh.revision, {
                                status = "needs_human",
                                blocked_reason = "final_review_rejected",
                                step_auto_resume_count = 0,
                            }) then
                            wf:publish_task(fresh._id)
                        end
                        break
                    end
                else
                    local fail_outcome = outcome.ok and {
                        ok = false,
                        error_kind = "cli_failed",
                        message = "终审输出未满足 JSON Schema 契约",
                    } or outcome
                    if not handle_readonly_failure(wf, task, run_id, binding.kernel_type, fail_outcome) then
                        break
                    end
                end
            elseif task.stage == "implement" then
                local cont = execute_implement_stage(wf, proj, task)
                if not cont then break end
            else
                break
            end

            ::continue_loop::
        end
    end)
end

return Pipeline
