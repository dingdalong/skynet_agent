local error_code = require("error_code")
local log = require("log")
local Provider = require("agent.model_provider")
local REQUEST = {}

function REQUEST:AgentSnapshotReq(args)
    local cursor = args and args.cursor or ""
    if cursor == "" then
        -- A timed-out first write may have created no session. Confirm it before listing it again.
        for _, session in pairs(self.sessions) do
            if session.storage_failed and not session.run then require("agent.persistence").reload(self, session) end
        end
    end
    local snapshot, err = self:snapshot(cursor)
    if not snapshot then
        return { ret = error_code.invalid_param, error = { message = err } }
    end
    return { ret = error_code.succ, snapshot = snapshot }
end

function REQUEST:AgentSessionHistoryReq(args)
    local session = self.sessions[args.session_id]
    if not session then return { ret = error_code.fail, error = { message = "会话不存在" } } end
    return session:history(args.before or 0)
end

function REQUEST:AgentChatReq(args)
    return self:chat(args)
end

function REQUEST:AgentMessageCancelReq(args)
    return self:cancel_message(args)
end

function REQUEST:AgentTaskCancelReq(args)
    return self:cancel_task(args)
end

function REQUEST:AgentQuestionAnswerReq(args)
    return self:answer_question(args)
end

function REQUEST:AgentSessionModelSetReq(args)
    return self:set_session_model(args)
end

function REQUEST:AgentPreferenceSetReq(args)
    local store = require("agent.persistence")
    local current_model_id = self:default_model_id()
    local target_model_id = (type(args.model_id) == "string" and args.model_id ~= "")
        and args.model_id or current_model_id
    if not Provider.contains(self.model_provider, target_model_id) then
        return { ret = error_code.invalid_param, error = { message = "模型不可用" } }
    end
    local requested_effort = type(args.reasoning_effort) == "string" and args.reasoning_effort or ""
    if requested_effort ~= "" and not Provider.is_valid_reasoning_effort(requested_effort) then
        return { ret = error_code.invalid_param, error = { message = "无效的思考深度" } }
    end
    if requested_effort ~= "" and target_model_id == current_model_id
        and not Provider.supports_reasoning_effort(self.model_provider, target_model_id, requested_effort) then
        return { ret = error_code.invalid_param, error = { message = "当前模型不支持该思考深度" } }
    end
    local target_effort = Provider.resolve_reasoning_effort(
        self.model_provider,
        target_model_id,
        requested_effort ~= "" and requested_effort or self.default_reasoning_effort
    )
    store.settings(self, "model", { model_id = target_model_id, reasoning_effort = target_effort })
    self.default_model = target_model_id
    self.default_reasoning_effort = target_effort
    return { ret = error_code.succ, model_id = target_model_id, reasoning_effort = target_effort }
end

function REQUEST:AgentModelProviderGetReq(_, administrator)
    return { ret = error_code.succ, model_provider = administrator and Provider.admin_view(self.model_provider) or nil }
end

-- 日志只记录账号、版本和清单规模，不记录地址与密钥。
function REQUEST:AgentModelProviderSetReq(args, administrator)
    local user = self.identity.user_id
    if not administrator then return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } } end
    local base = args.revision or ""
    local conflict = { ret = error_code.fail, error = { message = "模型服务配置已被修改，请重新加载" } }
    if base ~= (self.model_provider and self.model_provider.revision or "") then
        log.info("agent.model_provider", "set", "版本冲突 user=%s base=%s", user, base)
        return conflict
    end
    local doc, err = Provider.validate(args, self.model_provider)
    if not doc then
        log.info("agent.model_provider", "set", "配置无效 user=%s reason=%s", user, err)
        return { ret = error_code.invalid_param, error = { message = err } }
    end
    if not require("agent.persistence").save_model_provider(base, doc) then
        log.info("agent.model_provider", "set", "写入时版本冲突 user=%s base=%s", user, base)
        return conflict
    end
    self.model_provider = doc
    require("agent.llm.limiter").set_limit(Provider.effective_max_concurrent_requests(doc))
    log.info("agent.model_provider", "set", "已更新 user=%s revision=%s providers=%d models=%d max_concurrent=%d",
        user, doc.revision, #doc.providers, Provider.total_models(doc),
        Provider.effective_max_concurrent_requests(doc))
    return { ret = error_code.succ }
end

-- 只读探测远端供应商模型列表，日志只记录账号、模式与数量，绝不记录地址与密钥。
function REQUEST:AgentModelProviderFetchModelsReq(args, administrator)
    local user = self.identity.user_id
    if not administrator then return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } } end
    local models, err, invalid_param = Provider.fetch_models(args, self.model_provider)
    if not models then
        log.info("agent.model_provider", "fetch_models", "获取失败 user=%s api_mode=%s reason=%s",
            user, tostring(args and args.api_mode or ""), tostring(err))
        return {
            ret = invalid_param and error_code.invalid_param or error_code.call_fail,
            error = { message = err, retryable = not invalid_param },
        }
    end
    log.info("agent.model_provider", "fetch_models", "已获取 user=%s api_mode=%s models=%d",
        user, tostring(args.api_mode or ""), #models)
    return { ret = error_code.succ, models = models }
end

local function attempt(method, owner, args)
    local ok, result = pcall(method, owner, args)
    if ok then return result end
    log.failure("execution", "request", result)
    return { ret = error_code.invalid_param, error = { message = tostring(result):match("[^\n]+$"), retryable = false } }
end

function REQUEST:AgentCloudProjectCreateReq(args)
    local workspace = require("agent.workspace")
    if not workspace.valid_name(args.name) then
        return { ret = error_code.invalid_param, error = { message = "请输入有效的单个项目名称" } }
    end
    local ok, created, project = pcall(require("agent.projects").create_cloud, self, args.name)
    if not ok then
        log.failure("agent.workspace", "create", created)
        return { ret = error_code.call_fail, error = { message = "无法确认云端存储用量或创建项目目录，请重试" } }
    end
    if not created then
        return { ret = error_code.fail, error = { message = "已达到个人云端存储上限，无法新建云端项目" } }
    end
    self:publish("AgentCloudProjectCreatedNtf", { name = args.name, project = project })
    return { ret = error_code.succ, name = args.name, project = project }
end

function REQUEST:AgentProjectUpdateReq(args)
    return attempt(require("agent.projects").update, self, args)
end

function REQUEST:AgentStorageUsageReq()
    local ok, usage = pcall(require("agent.projects").storage_usage, self)
    if ok then return usage end
    log.failure("agent.storage", "usage", usage)
    return { ret = error_code.call_fail, error = { message = "云端项目用量统计未完成，请重试", retryable = true } }
end

function REQUEST:AgentStoragePolicyGetReq(_, administrator)
    if not administrator then return { ret = error_code.succ } end
    return { ret = error_code.succ, storage_limit = require("agent.storage").policy() }
end

function REQUEST:AgentStoragePolicySetReq(args, administrator)
    if not administrator then
        return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } }
    end
    if not require("agent.storage").set_policy(args) then
        return { ret = error_code.invalid_param, error = { message = "请输入有效的个人云端存储上限" } }
    end
    return { ret = error_code.succ }
end

function REQUEST:AgentProjectDeleteReq(args)
    return attempt(require("agent.projects").delete, self, args)
end

function REQUEST:AgentSessionDeleteReq(args)
    return attempt(require("agent.projects").delete_session, self, args)
end

function REQUEST:AgentSessionUpdateReq(args)
    return self:update_session(args)
end

function REQUEST:AgentSessionForkReq(args)
    return self:fork_session(args)
end

function REQUEST:AgentSessionRewindReq(args)
    return self:rewind_session(args)
end

function REQUEST:AgentWorkspaceRollbackReq(args)
    return self:rollback_workspace(args)
end

function REQUEST:AgentSteerCancelReq(args)
    return self:cancel_steer(args)
end

function REQUEST:AgentSteerEditReq(args)
    return self:edit_steer(args)
end

local function clone_user_skills_for_proto(list)
    local out = {}
    for _, item in ipairs(list or {}) do
        out[#out + 1] = {
            name = item.name,
            description = item.description,
            content = item.content,
            updated_at = item.updated_at or 0,
        }
    end
    return out
end

function REQUEST:AgentCustomSkillsListReq()
    local Skills = require("agent.skills")
    return {
        ret = error_code.succ,
        skills = clone_user_skills_for_proto(self.custom_skills),
        builtin_skills = Skills.builtin_summaries(self.skill_registry),
    }
end

function REQUEST:AgentCustomSkillSaveReq(args)
    local Skills = require("agent.skills")
    local entry, err = Skills.validate_entry(args and args.name, args and args.description, args and args.content)
    if not entry then
        return { ret = error_code.invalid_param, error = { message = err } }
    end
    local builtin_map = type(self.skill_registry) == "table" and self.skill_registry.by_name or {}
    if builtin_map[entry.name] then
        return {
            ret = error_code.invalid_param,
            error = { message = "技能名称与平台内置保留技能冲突，请更换名称" },
        }
    end
    local original_name = type(args and args.original_name) == "string" and args.original_name or ""
    local next_list = {}
    local replaced = false
    local renamed_conflict = false
    for _, existing in ipairs(self.custom_skills or {}) do
        if original_name ~= "" and original_name ~= entry.name and existing.name == entry.name then
            renamed_conflict = true
            break
        end
        if existing.name == entry.name or (original_name ~= "" and existing.name == original_name) then
            replaced = true
        else
            next_list[#next_list + 1] = existing
        end
    end
    if renamed_conflict then
        return { ret = error_code.invalid_param, error = { message = "已存在同名个人技能，请先删除或更换名称" } }
    end
    if not replaced and #next_list >= Skills.MAX_USER_SKILLS then
        return {
            ret = error_code.invalid_param,
            error = { message = string.format("个人自定义技能数量已达上限（最多 %d 条）", Skills.MAX_USER_SKILLS) },
        }
    end
    next_list[#next_list + 1] = {
        name = entry.name,
        description = entry.description,
        content = entry.content,
        source = "user",
        updated_at = os.time() * 1000,
    }
    table.sort(next_list, function(a, b) return a.name < b.name end)
    local ok_save, save_err = pcall(require("agent.persistence").settings, self, "custom_skills", {
        skills = require("cjson").encode(clone_user_skills_for_proto(next_list)),
    })
    if not ok_save then
        log.failure("agent.skills", "save user=" .. tostring(self.identity.user_id), save_err)
        return { ret = error_code.call_fail, error = { message = "保存技能未确认，请重试", retryable = true } }
    end
    self.custom_skills = next_list
    return {
        ret = error_code.succ,
        skills = clone_user_skills_for_proto(next_list),
    }
end

function REQUEST:AgentCustomSkillDeleteReq(args)
    local name = type(args and args.name) == "string" and args.name or ""
    if name == "" then
        return { ret = error_code.invalid_param, error = { message = "请指定要删除的技能名称" } }
    end
    local next_list, removed = {}, false
    for _, existing in ipairs(self.custom_skills or {}) do
        if existing.name == name then
            removed = true
        else
            next_list[#next_list + 1] = existing
        end
    end
    if not removed then
        return { ret = error_code.fail, error = { message = "目标个人技能不存在" } }
    end
    local ok_save, save_err = pcall(require("agent.persistence").settings, self, "custom_skills", {
        skills = require("cjson").encode(clone_user_skills_for_proto(next_list)),
    })
    if not ok_save then
        log.failure("agent.skills", "delete user=" .. tostring(self.identity.user_id), save_err)
        return { ret = error_code.call_fail, error = { message = "删除技能未确认，请重试", retryable = true } }
    end
    self.custom_skills = next_list
    return {
        ret = error_code.succ,
        skills = clone_user_skills_for_proto(next_list),
    }
end

function REQUEST:AgentCliAuthStatusReq()
    return require("agent.cli_auth").status(self)
end

function REQUEST:AgentCliAuthStartReq(args)
    return require("agent.cli_auth").start(self, args)
end

function REQUEST:AgentCliAuthSubmitCodeReq(args)
    return require("agent.cli_auth").submit_code(self, args)
end

function REQUEST:AgentCliAuthCancelReq(args)
    return require("agent.cli_auth").cancel(self, args)
end

function REQUEST:AgentCliAuthRefreshReq(args)
    return require("agent.cli_auth").refresh(self, args)
end

function REQUEST:AgentCliAuthLogoutReq(args)
    return require("agent.cli_auth").logout(self, args)
end

function REQUEST:AgentCliAuthRecoverLockReq(args)
    return require("agent.cli_auth").recover_lock(self, args)
end

local function role_bindings_from_proto(list)
    if type(list) ~= "table" then return {} end
    local out = {}
    for _, item in ipairs(list) do
        if type(item) == "table" and type(item.role) == "string" and item.role ~= "" then
            out[item.role] = {
                kernel_type = item.kernel_type or "",
                model_id = item.model_id or "",
                reasoning_effort = item.reasoning_effort or "",
                fast_mode = item.fast_mode == true,
            }
        end
    end
    return out
end

local function project_res(res)
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, project = res.proto_project or res.project }
end

local function milestone_res(res)
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, milestone = res.proto_milestone or res.milestone }
end

local function task_res(res)
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, task = res.proto_task or res.task }
end

function REQUEST:AgentWorkflowProjectListReq()
    return self.workflow:list_projects()
end

function REQUEST:AgentWorkflowProjectDetailReq(args)
    return self.workflow:get_project_detail(args)
end

function REQUEST:AgentWorkflowProjectCreateReq(args)
    return project_res(self.workflow:create_project({
        name = args.name,
        proposal_doc = args.proposal_doc,
        role_bindings = role_bindings_from_proto(args.role_bindings),
        confirm_before_implement = args.confirm_before_implement == true,
    }))
end

function REQUEST:AgentWorkflowProjectUpdateReq(args)
    local patch = { project_id = args.project_id }
    if args.proposal_doc ~= nil then patch.proposal_doc = args.proposal_doc end
    if args.update_role_bindings == true then
        patch.role_bindings = role_bindings_from_proto(args.role_bindings)
    end
    if args.confirm_before_implement ~= nil then
        patch.confirm_before_implement = args.confirm_before_implement == true
    end
    return project_res(self.workflow:update_project(patch))
end

function REQUEST:AgentWorkflowProjectApproveProposalReq(args)
    return project_res(self.workflow:approve_proposal_doc({
        project_id = args.project_id,
        proposal_doc = args.proposal_doc,
    }))
end

function REQUEST:AgentWorkflowProjectArchiveReq(args)
    return project_res(self.workflow:archive_project(args))
end

function REQUEST:AgentWorkflowProjectDeleteReq(args)
    return self.workflow:delete_project(args)
end

function REQUEST:AgentWorkflowPlannerOpenReq(args)
    return self.workflow:open_planner_session(args)
end

function REQUEST:AgentWorkflowMilestoneCreateReq(args)
    return milestone_res(self.workflow:create_milestone({
        project_id = args.project_id,
        title = args.title,
        goal = args.goal,
        order = (args.order and args.order > 0) and args.order or nil,
    }))
end

function REQUEST:AgentWorkflowMilestoneUpdateReq(args)
    return milestone_res(self.workflow:update_milestone(args))
end

function REQUEST:AgentWorkflowTaskCreateReq(args)
    return task_res(self.workflow:create_task({
        project_id = args.project_id,
        milestone_id = args.milestone_id,
        title = args.title,
        description = args.description,
        acceptance_criteria = args.acceptance_criteria,
        flow_mode = args.flow_mode,
        order = (args.order and args.order > 0) and args.order or nil,
    }))
end

function REQUEST:AgentWorkflowTaskUpdateReq(args)
    return task_res(self.workflow:update_task(args))
end

function REQUEST:AgentWorkflowTaskApproveReq(args)
    return task_res(self.workflow:approve_task(args))
end

function REQUEST:AgentWorkflowTaskPauseReq(args)
    return task_res(self.workflow:pause_task(args))
end

function REQUEST:AgentWorkflowTaskResumeReq(args)
    return task_res(self.workflow:resume_task(args))
end

function REQUEST:AgentWorkflowTaskConfirmStartReq(args)
    return task_res(self.workflow:confirm_start_implement(args))
end

function REQUEST:AgentWorkflowTaskAcceptReq(args)
    return task_res(self.workflow:accept_task(args))
end

function REQUEST:AgentWorkflowTaskRejectAcceptanceReq(args)
    return task_res(self.workflow:reject_acceptance(args))
end

function REQUEST:AgentWorkflowTaskRequestChangeReq(args)
    return task_res(self.workflow:request_task_change(args))
end

function REQUEST:AgentWorkflowTaskRecoverNeedsHumanReq(args)
    return task_res(self.workflow:recover_needs_human(args))
end

function REQUEST:AgentWorkflowTaskRetryDestroyReq(args)
    local res = self.workflow:retry_destroy_active_exec(args)
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, state = res.state or "cleared", task = res.proto_task or res.task }
end

function REQUEST:AgentWorkflowTaskSplitReq(args)
    local res = self.workflow:split_task({
        task_id = args.task_id,
        sub_tasks = args.sub_tasks,
        workspace_action = args.workspace_action,
        expected_tree_id = args.expected_tree_id,
        expected_revision = args.expected_revision,
    })
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, task = res.proto_task or res.task, sub_task_ids = res.sub_task_ids or {} }
end

function REQUEST:AgentWorkflowTaskDropReq(args)
    return task_res(self.workflow:drop_task(args))
end

function REQUEST:AgentWorkflowProposalApproveReq(args)
    local res = self.workflow:approve_proposal(args)
    if res.ret ~= error_code.succ then return res end
    return {
        ret = res.ret,
        proposal = res.proto_proposal,
        task = res.proto_task,
        sub_task_ids = res.sub_task_ids or {},
    }
end

function REQUEST:AgentWorkflowProposalRejectReq(args)
    local res = self.workflow:reject_proposal(args)
    if res.ret ~= error_code.succ then return res end
    return { ret = res.ret, proposal = res.proto_proposal or res.proposal }
end

return { REQUEST = REQUEST }
