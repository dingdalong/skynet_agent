local Scope = require("testkit.modules")
local lfs = require("lfs")
local cjson = require("cjson")
local error_code = require("error_code")

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do out[k] = deep_copy(val) end
    return out
end

local function remove_dir_recursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                remove_dir_recursive(path .. "/" .. entry)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
end

local function get_nested(doc, path)
    local cur = doc
    for seg in path:gmatch("[^%.]+") do
        if type(cur) ~= "table" then return nil end
        cur = cur[seg]
    end
    return cur
end

local function set_nested(doc, path, value)
    local parts = {}
    for seg in path:gmatch("[^%.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        local key = parts[i]
        if type(cur[key]) ~= "table" then cur[key] = {} end
        cur = cur[key]
    end
    cur[parts[#parts]] = deep_copy(value)
end

local function unset_nested(doc, path)
    local parts = {}
    for seg in path:gmatch("[^%.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        if type(cur) ~= "table" then return end
        cur = cur[parts[i]]
    end
    if type(cur) == "table" then cur[parts[#parts]] = nil end
end

local function match_filter(doc, filter)
    if type(filter) ~= "table" then return true end
    for k, cond in pairs(filter) do
        local val = k:find(".", 1, true) and get_nested(doc, k) or doc[k]
        if type(cond) == "table" then
            if cond["$exists"] ~= nil then
                if cond["$exists"] == true and val == nil then return false end
                if cond["$exists"] == false and val ~= nil then return false end
            elseif cond["$in"] ~= nil then
                local hit = false
                for _, item in ipairs(cond["$in"]) do
                    if val == item then
                        hit = true
                        break
                    end
                end
                if not hit then return false end
            else
                if val ~= cond then return false end
            end
        else
            if val ~= cond then return false end
        end
    end
    return true
end

describe("任务 2.4：严格白名单 native 规划指挥官工具与提示词防越权", function()
    local tmp_root
    local scope

    before_each(function()
        tmp_root = "/tmp/skynet_wf24_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
    end)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
        if tmp_root then remove_dir_recursive(tmp_root) end
    end)

    it("指挥官仅暴露只读+ask_user+两把工作台工具，拒绝写/发布工具；普通对话与编排轮次均禁调工作台工具；强检 revision 与禁 workspace_action", function()
        local collections = {
            app_settings = {},
            settings = {},
            sessions = {},
            history = {},
            workflow_projects = {},
            workflow_milestones = {},
            workflow_tasks = {},
            workflow_proposals = {},
            workflow_runs = {},
        }
        local rand_seq = 0
        local function db_dispatch(cmd, col_name, a1, a2, a3)
            collections[col_name] = collections[col_name] or {}
            local list = collections[col_name]
            if cmd == "find_one" then
                for _, doc in ipairs(list) do
                    if match_filter(doc, a1) then return deep_copy(doc) end
                end
                return nil
            elseif cmd == "find" then
                local out = {}
                for _, doc in ipairs(list) do
                    if match_filter(doc, a1) then out[#out + 1] = deep_copy(doc) end
                end
                return out
            elseif cmd == "insert" or cmd == "append_once" then
                list[#list + 1] = deep_copy(a1)
                return 1
            elseif cmd == "store_fields" then
                local filter = type(a1) == "table" and a1 or { _id = a1 }
                for _, doc in ipairs(list) do
                    if match_filter(doc, filter) then
                        for k, v in pairs(a2 or {}) do
                            if k:find(".", 1, true) then set_nested(doc, k, v) else doc[k] = deep_copy(v) end
                        end
                        return 1
                    end
                end
                local next_doc = deep_copy(filter)
                for k, v in pairs(a2 or {}) do
                    if k:find(".", 1, true) then set_nested(next_doc, k, v) else next_doc[k] = deep_copy(v) end
                end
                list[#list + 1] = next_doc
                return 1
            elseif cmd == "update_fields" then
                for _, doc in ipairs(list) do
                    if match_filter(doc, a1) then
                        for k, v in pairs(a2 or {}) do
                            if k:find(".", 1, true) then set_nested(doc, k, v) else doc[k] = deep_copy(v) end
                        end
                        return 1
                    end
                end
                return 0
            elseif cmd == "clear_field_if" then
                for _, doc in ipairs(list) do
                    if match_filter(doc, a1) then
                        for k in pairs(a2 or {}) do unset_nested(doc, k) end
                        for k, v in pairs(a3 or {}) do
                            if k:find(".", 1, true) then set_nested(doc, k, v) else doc[k] = deep_copy(v) end
                        end
                        return 1
                    end
                end
                return 0
            elseif cmd == "delete_many" then
                local n = 0
                for i = #list, 1, -1 do
                    if match_filter(list[i], a1) then
                        table.remove(list, i)
                        n = n + 1
                    end
                end
                return n
            end
            return nil
        end

        scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                genid = function()
                    rand_seq = rand_seq + 1
                    return rand_seq
                end,
                fork = function(fn) fn() end,
                timeout = function() end,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            ["skynet.crypt"] = {
                randomkey = function()
                    rand_seq = rand_seq + 1
                    return string.format("%08x", rand_seq)
                end,
                hexencode = function(s)
                    return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
                end,
            },
            rpc = {
                call_timeout = function(_t, _addr, cmd, ...) return error_code.succ, db_dispatch(cmd, ...) end,
                send = function() end,
            },
            log = { info = function() end, failure = function() end },
            ["helper.protobuf"] = { attach = function() end, encode = function() return "1234" end },
            ["etc.cfg"] = {
                agent = {
                    max_message_length = 20000,
                    session_title_length = 24,
                    project_instructions_max_bytes = 32768,
                    permission = { timeout_ticks = 300 },
                    tools = {
                        workspace_root = tmp_root,
                        sandbox_template = "workspace",
                        timeout_ms = 60000,
                        max_processes = 4,
                        max_output_bytes = 65536,
                    },
                    llm = { default_context_window = 128000 },
                    cli = {
                        turn_timeout_ms = 600000,
                        auth_timeout_ms = 900000,
                        agy_max_concurrent = 4,
                        codex_oauth_max_concurrent = 1,
                        codex_apikey_max_concurrent = 4,
                    },
                    workflow = {
                        review_max_rounds = 3,
                        cooldown_min_seconds = 60,
                        cooldown_max_seconds = 1800,
                        step_auto_resume_max = 3,
                        recovery_batch_size = 100,
                    },
                },
            },
            ["agent.storage"] = { limit = function() return 1024 end, measure = function() return 0 end },
            ["agent.tools.runtime"] = {
                new = function()
                    return {
                        close = function() end,
                        prepare = function(self_rt, t, a, r, rec)
                            t.prepare(a, self_rt, r, rec)
                            return a
                        end,
                        execute = function(self_rt, t, a, r, rec)
                            return t.execute(a, self_rt, r, rec)
                        end,
                    }
                end,
                release_all = function() end,
            },
            ["agent.app"] = false,
            ["agent.session"] = false,
            ["agent.projects"] = false,
            ["agent.persistence"] = false,
            ["agent.prompts"] = false,
            ["agent.tools"] = false,
            ["agent.workflow"] = false,
            ["agent.workflow.store"] = false,
            ["agent.workflow.pipeline"] = false,
            ["agent.workflow.cooldown"] = false,
        })

        local Prompts = require("agent.prompts")
        local templates = Prompts.load_templates()
        assert.is_string(templates.workflow_commander)
        assert.is_truthy(templates.workflow_commander:find("workflow_propose_changes", 1, true))

        local Tools = require("agent.tools")
        local full_registry = Tools.discover()
        assert.is_table(full_registry.by_name.workflow_get_state)
        assert.is_table(full_registry.by_name.workflow_propose_changes)

        local App = require("agent.app")
        local app = App:new({ user_id = "u-cmd", username = "alice" }, 99, templates, full_registry, nil)
        app.model_provider = {
            revision = "r1",
            schema_version = 2,
            default_model_id = "p1/m1",
            permission_model_id = "",
            providers = {
                {
                    id = "p1",
                    name = "P1",
                    api_mode = "openai_responses",
                    base_url = "http://localhost",
                    api_key = "k",
                    models = { { id = "m1", name = "M1", reasoning_efforts = {} } },
                },
            },
        }
        app.model_provider_loaded = true

        local proj = app.workflow:create_project({ name = "策略游戏", proposal_doc = "初版立项书" }).project
        local task = app.workflow:create_task({
            project_id = proj._id,
            title = "地图编辑器",
            description = "支持导出 JSON",
        }).task
        local open_res = app.workflow:open_planner_session({ project_id = proj._id })
        assert.are.equal(error_code.succ, open_res.ret)
        local planner_sess = app.sessions[open_res.session_id]
        planner_sess:open_agent()

        -- 1. 指挥官工具注册表严格白名单校验：零写入/命令/发布工具
        local cmd_by_name = planner_sess.agent.options.tool_registry.by_name
        assert.is_truthy(cmd_by_name.read_file)
        assert.is_truthy(cmd_by_name.find_files)
        assert.is_truthy(cmd_by_name.grep_search)
        assert.is_truthy(cmd_by_name.ask_user)
        assert.is_truthy(cmd_by_name.workflow_get_state)
        assert.is_truthy(cmd_by_name.workflow_propose_changes)
        assert.is_nil(cmd_by_name.exec_command)
        assert.is_nil(cmd_by_name.apply_patch)
        assert.is_nil(cmd_by_name.deploy_test_app)
        assert.is_nil(cmd_by_name.submit_release)
        assert.is_nil(cmd_by_name.app_repo)
        assert.is_nil(cmd_by_name.browser)
        assert.is_truthy(planner_sess.agent.messages[1].content:find("规划指挥官", 1, true))

        -- 2. 尝试通过 Tools:execute 调用被禁止的写/发布工具一律报错拒绝
        local cmd_tools = Tools:new(planner_sess.agent.options, app.model_provider.providers[1])
        local cmd_run = { id = "r-cmd", owner = planner_sess, cancelled = false }
        for _, forbidden in ipairs({ "exec_command", "apply_patch", "deploy_test_app", "submit_release" }) do
            local rec = { name = forbidden, arguments = "{}" }
            local res = cmd_tools:execute({ id = "c1", name = forbidden, arguments = "{}" }, {}, cmd_run, rec)
            assert.is_false(res.ok)
            assert.is_truthy(res.error:find("未知工具", 1, true))
        end

        -- 3. 普通对话会话工具表自动剔除 workflow_*，且直接调用工具也 fail-closed 拒绝
        local ok_chat, chat_proj = require("agent.projects").create_cloud(app, "普通聊项目", { scope = "chat" })
        assert.is_true(ok_chat)
        local Session = require("agent.session")
        local chat_sess = Session:new(app, "p1/m1", nil, chat_proj.cloud_project, "", "native", false, {
            project_id = chat_proj.id,
            scope = "chat",
        })
        chat_sess:open_agent()
        assert.is_nil(chat_sess.agent.options.tool_registry.by_name.workflow_get_state)
        assert.is_nil(chat_sess.agent.options.tool_registry.by_name.workflow_propose_changes)

        local gs_tool = require("agent.tools.buildin.workflow_get_state")
        local prop_tool = require("agent.tools.buildin.workflow_propose_changes")
        local bad_chat_res = gs_tool.execute({ args = {} }, nil, { owner = chat_sess }, {})
        assert.is_false(bad_chat_res.ok)
        local bad_orch_res = prop_tool.execute({
            args = { kind = "add_milestone", rationale = "测试", payload = { title = "M1" } },
        }, nil, { owner = planner_sess, is_orchestrated = true }, {})
        assert.is_false(bad_orch_res.ok)

        -- 4. 指挥官合法调用 workflow_get_state 拿到最新 revision
        local gs_rec = {}
        local gs_res = cmd_tools:execute(
            { id = "c-gs", name = "workflow_get_state", arguments = "{}" },
            {},
            cmd_run,
            gs_rec
        )
        assert.is_true(gs_res.ok)
        assert.are.equal("completed", gs_rec.status)
        assert.are.equal(1, #gs_res.tasks)
        assert.are.equal(task._id, gs_res.tasks[1].id)
        assert.are.equal(task.revision, gs_res.tasks[1].revision)

        -- 5. 提案携带 workspace_action 必须被拒；过期 target_task_revision 必须被拒
        local ws_rec = {}
        local ws_res = cmd_tools:execute({
            id = "c-ws",
            name = "workflow_propose_changes",
            arguments = cjson.encode({
                kind = "split_task",
                rationale = "拆大任务",
                source_task_id = task._id,
                target_task_revision = task.revision,
                payload = {
                    workspace_action = "rollback",
                    sub_tasks = { { title = "A" }, { title = "B" } },
                },
            }),
        }, {}, cmd_run, ws_rec)
        assert.is_false(ws_res.ok)
        assert.is_truthy(ws_res.error:find("workspace_action", 1, true))

        local stale_rec = {}
        local stale_res = cmd_tools:execute({
            id = "c-stale",
            name = "workflow_propose_changes",
            arguments = cjson.encode({
                kind = "update_task",
                rationale = "过期版本修改",
                source_task_id = task._id,
                target_task_revision = task.revision + 99,
                payload = { title = "新标题" },
            }),
        }, {}, cmd_run, stale_rec)
        assert.is_false(stale_res.ok)
        assert.is_truthy(stale_res.error:find("target_task_revision", 1, true))

        -- 6. 合法提议拆任务成功进入待审批列表，不直接修改原任务；若批准前任务发生变更，批准同样被过期校验拒绝
        local ok_prop_rec = {}
        local ok_prop_res = cmd_tools:execute({
            id = "c-ok",
            name = "workflow_propose_changes",
            arguments = cjson.encode({
                kind = "split_task",
                rationale = "拆成前端和导出模块",
                source_task_id = task._id,
                target_task_revision = task.revision,
                payload = {
                    sub_tasks = {
                        { title = "地图画布编辑", description = "实现绘制" },
                        { title = "JSON 导入导出", description = "实现序列化" },
                    },
                },
            }),
        }, {}, cmd_run, ok_prop_rec)
        assert.is_true(ok_prop_res.ok)
        assert.are.equal("pending", ok_prop_res.status)
        assert.are.equal("pending_approval", require("agent.workflow.store").get_task("u-cmd", task._id).status)

        -- 模拟任务在审批前被手工编辑（revision 递增）-> 批准旧提案被拒
        app.workflow:update_task({ task_id = task._id, description = "补充了新约束" })
        local approve_stale = app.workflow:approve_proposal({ proposal_id = ok_prop_res.proposal_id })
        assert.are.equal(error_code.invalid_param, approve_stale.ret)
    end)
end)
