local enum = require("enum")
local Agent = require("agent.agent")
local Compaction = require("agent.compaction")
local MediaImage = require("agent.media_image")
local Monitor = require("agent.monitor")
local Provider = require("agent.model_provider")
local Run = require("agent.run")
local TaskFiles = require("agent.task_files")
local Tools = require("agent.tools")
local Usage = require("agent.usage")

local DEFAULT_MAX_STEPS = 100
local MAX_PROMPT_BYTES = 20000
local MAX_TITLE_BYTES = 128
local MAX_SUMMARY_BYTES = 1536

local Subagent = {
    DEFAULT_MAX_STEPS = DEFAULT_MAX_STEPS,
    MAX_PROMPT_BYTES = MAX_PROMPT_BYTES,
    MAX_TITLE_BYTES = MAX_TITLE_BYTES,
}

---@return integer
local function resolve_max_steps()
    local ok, cfg = pcall(require, "etc.cfg")
    local steps = ok and type(cfg) == "table"
        and type(cfg.agent) == "table"
        and type(cfg.agent.tasks) == "table"
        and cfg.agent.tasks.subagent_max_steps or nil
    if math.type(steps) == "integer" and steps >= 0 and steps <= 500 then
        return steps
    end
    return DEFAULT_MAX_STEPS
end

---@param value any
---@param max_bytes integer
---@param label string
---@return string
local function require_utf8_text(value, max_bytes, label)
    assert(type(value) == "string" and utf8.len(value) and not value:find("%z"), label .. " 必须是有效 UTF-8 文本")
    local trimmed = value:match("^%s*(.-)%s*$") or ""
    assert(trimmed ~= "" and #trimmed <= max_bytes, label .. " 不能为空且不能超过 " .. max_bytes .. " 字节")
    return trimmed
end

---@param parent_session agent.session.AgentSession
---@return llm.Config? cfg
---@return string? err_message
local function resolve_subagent_llm(parent_session)
    local owner = parent_session and parent_session.owner
    local provider = owner and owner.model_provider
    if not provider then
        return nil, "Agent 管理员尚未配置模型服务"
    end
    local model_id = parent_session:subagent_model_id(parent_session.model_id)
    if not Provider.contains(provider, model_id) then
        return nil, "子智能体模型不可用，请检查模型配置"
    end
    local effort = Provider.resolve_reasoning_effort(provider, model_id, parent_session.reasoning_effort)
    local cfg = Provider.resolve(provider, model_id, effort)
    return cfg, nil
end

---@param runtime agent.tools.Runtime
---@return agent.ToolRegistry
local function build_readonly_registry(runtime)
    local base_registry = runtime
        and runtime.owner
        and runtime.owner.owner
        and runtime.owner.owner.tool_registry
        or nil
    if not base_registry then
        base_registry = Tools.discover()
    end
    return Tools.subset(base_registry, Tools.READONLY_SUBAGENT_TOOLS)
end

---@param raw_reply string
---@return string
local function summarize_report(raw_reply)
    local trimmed = (type(raw_reply) == "string" and raw_reply:match("^%s*(.-)%s*$")) or ""
    if trimmed == "" then
        return "（子智能体未返回正文）"
    end
    local clipped = Tools.truncate_utf8(trimmed, MAX_SUMMARY_BYTES, "\n…（完整内容请读取报告文件）")
    return clipped
end

---无状态装配并异步派发只读子智能体（首次派发与跨轮/跨重启追问共用同一入口）。
---@param mode "spawn"|"message"
---@param params { task_id?: string, title?: string, prompt: string }
---@param runtime agent.tools.Runtime
---@param parent_run agent.Run
---@return table
function Subagent.dispatch(mode, params, runtime, parent_run)
    local scheduler = parent_run and parent_run.scheduler
    if not scheduler then
        return { ok = false, error = "当前会话未启用异步任务调度器" }
    end
    if parent_run.cancelled then
        return { ok = false, error = "当前任务已停止" }
    end
    local parent_session = parent_run.owner or (runtime and runtime.owner)
    if not parent_session then
        return { ok = false, error = "缺少所属会话上下文" }
    end
    local project_root = runtime and runtime.project_root or nil
    if type(project_root) ~= "string" or project_root == "" then
        return { ok = false, error = "当前项目工作区目录不可用" }
    end
    local workspace_root = runtime and runtime.config and runtime.config.workspace_root or nil
    local user_id = (parent_run.identity and parent_run.identity.user_id)
        or (parent_session.owner and parent_session.owner.identity and parent_session.owner.identity.user_id)
    if type(workspace_root) ~= "string" or workspace_root == ""
        or type(user_id) ~= "string" or user_id == "" then
        return { ok = false, error = "缺少工作区或用户身份配置" }
    end
    local session_id = parent_session.id or parent_run.session_id
    if not TaskFiles.valid_session_id(session_id) then
        return { ok = false, error = "无效的会话标识" }
    end

    local ok_prompt, prompt_text = pcall(require_utf8_text, params.prompt, MAX_PROMPT_BYTES, "prompt")
    if not ok_prompt then
        return { ok = false, error = tostring(prompt_text) }
    end

    local ok_cap, cap_err = scheduler:can_launch(enum.task_kind.subagent)
    if not ok_cap then
        return { ok = false, error = cap_err }
    end

    local llm_cfg, llm_err = resolve_subagent_llm(parent_session)
    if not llm_cfg then
        return { ok = false, error = llm_err }
    end

    local task_id, title, next_turn, initial_history
    if mode == "spawn" then
        local ok_title, clean_title = pcall(require_utf8_text, params.title, MAX_TITLE_BYTES, "title")
        if not ok_title then
            return { ok = false, error = tostring(clean_title) }
        end
        task_id = scheduler:next_task_id("sub")
        title = clean_title
        next_turn = 1
        initial_history = nil
    else
        task_id = params.task_id
        if not TaskFiles.valid_task_id(task_id) then
            return { ok = false, error = "无效的任务标识" }
        end
        if scheduler:is_running(task_id) then
            return { ok = false, error = "该子智能体仍在运行中，请等待本轮完成后再追问" }
        end
        local prior = type(parent_session.find_task_state) == "function"
            and parent_session:find_task_state(task_id) or nil
        if not prior then
            return { ok = false, error = "未找到对应的子智能体任务记录（可能已被回退或不存在）" }
        end
        if prior.kind ~= enum.task_kind.subagent then
            return { ok = false, error = "目标任务不是只读子智能体，不支持追问" }
        end
        if prior.resumable ~= true then
            return {
                ok = false,
                error = "该子智能体上下文不可继续追问（可能已超限或未完成），请基于已有报告新派一个子智能体继续",
            }
        end
        local prev_turn = math.tointeger(prior.turn_count) or 1
        local raw_history, load_err = TaskFiles.load_context(workspace_root, user_id, session_id, task_id, prev_turn)
        if not raw_history then
            return {
                ok = false,
                error = "无法读取子智能体上轮上下文快照（" .. tostring(load_err)
                    .. "），请基于已有报告新派一个子智能体继续",
            }
        end
        -- 统一经 MediaImage 水合上轮 read_file 不可变图片副本，并保留空数组元表。
        initial_history = {}
        for _, item in ipairs(raw_history) do
            initial_history[#initial_history + 1] = MediaImage.hydrate_context_item(project_root, item)
        end
        if type(params.title) == "string" and params.title:match("%S") then
            local ok_title, clean_title = pcall(require_utf8_text, params.title, MAX_TITLE_BYTES, "title")
            if not ok_title then
                return { ok = false, error = tostring(clean_title) }
            end
            title = clean_title
        else
            title = prior.title or task_id
        end
        next_turn = prev_turn + 1
    end

    local planned_output_path = TaskFiles.report_rel_path(session_id, task_id, next_turn)
    local templates = (runtime and runtime.prompt_templates)
        or (parent_session.owner and parent_session.owner.prompt_templates)
    if not templates then
        return { ok = false, error = "缺少提示词模板" }
    end
    local readonly_registry = build_readonly_registry(runtime)
    local max_steps = resolve_max_steps()

    -- 子智能体报告仅在完成后原子落盘，运行期卡片 output_path 置空避免未完成前 404 或中断提醒误导。
    local task, launch_err = scheduler:launch({
        id = task_id,
        kind = enum.task_kind.subagent,
        title = title,
        turn_count = next_turn,
        output_path = "",
        resumable = false,
    }, function(scheduled_task, child_run)
        local has_checkpoint = false
        local checkpoint_published = false
        local _sub_monitor <close> = Monitor.attach({
            kind = "subagent",
            task_id = task_id,
            title = title,
            run = child_run,
            parent_run = parent_run,
            scheduler = scheduler,
            session = parent_session,
            templates = templates,
            identity = child_run.identity,
        })
        local sub_options = {
            workspace = runtime.root or "/workspace",
            session_id = session_id,
            tool_registry = readonly_registry,
            skill_registry = runtime.skill_registry,
            tools = runtime.config,
            permission = { timeout_ticks = 3000 },
            permission_llm = llm_cfg,
            owner = nil,
            project = runtime.binding,
            project_root = project_root,
            project_instructions_max_bytes = (parent_session.agent and parent_session.agent.options
                and parent_session.agent.options.project_instructions_max_bytes) or 32768,
            runtime = runtime,
            shared_runtime = true,
            llm_purpose = "subagent",
            prompt_mode = "subagent",
            max_steps = max_steps,
            initial_history = initial_history,
            on_step_complete = function(step_messages, _step_count, step_summary)
                if _sub_monitor and step_summary then
                    pcall(_sub_monitor.on_step, _sub_monitor, step_summary)
                end
                if child_run.cancelled then return end
                local ok_save = TaskFiles.save_context(
                    workspace_root, user_id, session_id, task_id, next_turn,
                    Compaction.saved_context(step_messages)
                )
                if ok_save then
                    has_checkpoint = true
                    if not checkpoint_published then
                        checkpoint_published = true
                        scheduled_task.resumable = true
                        scheduler:_publish_task(scheduled_task)
                    end
                end
            end,
            refresh_llm_for_retry = type(parent_session.refresh_llm_for_retry) == "function"
                and function(target_agent)
                    return parent_session:refresh_llm_for_retry(target_agent, "subagent")
                end or nil,
        }
        local sub_agent = Agent:new(llm_cfg, templates, sub_options)
        local _shell_guard <close> = setmetatable({ agent = sub_agent }, {
            __close = function(g)
                if g.agent then
                    pcall(g.agent.close, g.agent)
                    g.agent = nil
                end
            end,
        })
        local _ = _shell_guard

        local reply, chat_err = sub_agent:chat(prompt_text, function() end, child_run)

        if child_run.cancelled then
            if type(child_run.usage) == "table" then
                parent_run.usage = Usage.add(parent_run.usage, child_run.usage)
            end
            return {
                status = parent_run.cancelled and enum.task_status.interrupted or enum.task_status.cancelled,
                output_path = "",
                resumable = has_checkpoint,
            }
        end
        if reply == nil then
            if type(child_run.usage) == "table" then
                parent_run.usage = Usage.add(parent_run.usage, child_run.usage)
            end
            return {
                status = enum.task_status.failed,
                output_path = "",
                error = Run.reason(chat_err),
                resumable = has_checkpoint,
            }
        end

        -- 写入按轮不可变报告（上限 256 KiB）
        local written_rel = TaskFiles.write_report(project_root, session_id, task_id, next_turn, reply, workspace_root)

        -- 原样保存完整上下文（零 Base64、保留 reasoning 空数组与 project 规则）；
        -- 超 4 MiB 时先触发自带 Compaction 压缩一次再尝试落盘，仍超限则标 resumable=false（任务仍判 completed）。
        local saved_items = Compaction.saved_context(sub_agent.messages)
        local ctx_ok, ctx_err = TaskFiles.save_context(
            workspace_root, user_id, session_id, task_id, next_turn, saved_items
        )
        if not ctx_ok and ctx_err == "context_too_large" and not child_run.cancelled then
            local compact_outcome = Compaction.run(sub_agent, sub_agent.messages, {
                run = child_run,
                at_turn_start = true,
                mode = "proactive",
                tools_specs = readonly_registry.specs,
                request_options = { tools = readonly_registry.specs, parallel_tool_calls = true },
                current_run_id = child_run.id,
            })
            if compact_outcome.status == "completed" and type(compact_outcome.messages) == "table" then
                sub_agent.messages = compact_outcome.messages
                ctx_ok = TaskFiles.save_context(
                    workspace_root, user_id, session_id, task_id, next_turn,
                    Compaction.saved_context(sub_agent.messages)
                )
            end
        end

        -- 汇总子智能体全轮（含存前压缩）Token 消耗进主任务 run.usage。
        if type(child_run.usage) == "table" then
            parent_run.usage = Usage.add(parent_run.usage, child_run.usage)
        end

        return {
            status = enum.task_status.completed,
            output_path = written_rel,
            summary = summarize_report(reply),
            resumable = ctx_ok == true,
        }
    end)

    if not task then
        return { ok = false, error = launch_err or "派发子智能体失败" }
    end

    return {
        ok = true,
        task_id = task.id,
        kind = enum.task_kind.subagent,
        status = enum.task_status.running,
        turn_count = next_turn,
        output_path = planned_output_path,
    }
end

return Subagent
