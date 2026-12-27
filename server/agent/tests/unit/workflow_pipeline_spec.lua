local Scope = require("testkit.modules")
local lfs = require("lfs")
local error_code = require("error_code")
local Run = require("agent.run")

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_copy(val)
    end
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
    if type(cur) == "table" then
        cur[parts[#parts]] = nil
    end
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

---构建带可控协程调度器、确定性假内核与共享内存数据库的完整工作台流水线测试夹具。
local function create_harness(tmp_root, shared_collections)
    local collections = shared_collections or {
        settings = {},
        sessions = {},
        history = {},
        usage_daily = {},
        workflow_projects = {},
        workflow_milestones = {},
        workflow_tasks = {},
        workflow_proposals = {},
        workflow_runs = {},
    }

    local now_ticks = 1000
    local now_ms = 1700000000000
    local timers = {}
    local ready_queue = {}
    local waiting_cos = {}
    local published_events = {}
    local release_confirm_calls = {}
    local release_confirm_result = "confirmed_destroyed"
    local usage_records = {}
    local kernel_calls = {}
    local kernel_handler = nil
    local db_hook = nil
    local git_mock = {
        current_tree = string.rep("1", 40),
        trees = {},
        created_checkpoints = {},
        deleted_checkpoints = {},
        rollback_handler = nil,
    }
    local provider_doc = {
        _id = "model_provider",
        revision = "prov-rev-1",
        schema_version = 2,
        default_model_id = "p1/m1",
        permission_model_id = "",
        providers = {
            {
                id = "p1",
                name = "Test",
                api_mode = "openai_responses",
                base_url = "http://localhost",
                api_key = "k",
                models = { { id = "m1", name = "M1", reasoning_efforts = {} } },
            },
        },
    }
    collections.app_settings = collections.app_settings or { deep_copy(provider_doc) }
    local seq_counter = 0

    local function resume_co(co)
        local ok, err = coroutine.resume(co)
        if not ok then
            error(debug.traceback(co, err), 0)
        end
    end

    local function pump(max_steps)
        local steps = 0
        while steps < (max_steps or 500) do
            if #ready_queue > 0 then
                steps = steps + 1
                local fn_or_co = table.remove(ready_queue, 1)
                if type(fn_or_co) == "function" then
                    local co = coroutine.create(fn_or_co)
                    resume_co(co)
                elseif type(fn_or_co) == "thread" and coroutine.status(fn_or_co) == "suspended" then
                    resume_co(fn_or_co)
                end
            elseif #timers > 0 then
                steps = steps + 1
                table.sort(timers, function(a, b)
                    if a.at == b.at then return a.seq < b.seq end
                    return a.at < b.at
                end)
                local t = table.remove(timers, 1)
                if t.at > now_ticks then
                    now_ms = now_ms + (t.at - now_ticks) * 10
                    now_ticks = t.at
                end
                local co = coroutine.create(t.fn)
                resume_co(co)
            else
                break
            end
        end
    end

    local function step_ready(max_steps)
        local steps = 0
        while #ready_queue > 0 and steps < (max_steps or 200) do
            steps = steps + 1
            local fn_or_co = table.remove(ready_queue, 1)
            if type(fn_or_co) == "function" then
                local co = coroutine.create(fn_or_co)
                resume_co(co)
            elseif type(fn_or_co) == "thread" and coroutine.status(fn_or_co) == "suspended" then
                resume_co(fn_or_co)
            end
        end
    end

    local fake_endpoint_addr = 777
    local fake_skynet = {
        now = function() return now_ticks end,
        genid = function()
            seq_counter = seq_counter + 1
            return seq_counter
        end,
        localname = function(name)
            if name == ".app_endpoint" then return fake_endpoint_addr end
            return nil
        end,
        fork = function(fn, ...)
            local args = { ... }
            ready_queue[#ready_queue + 1] = function() fn(table.unpack(args)) end
        end,
        timeout = function(ticks, fn)
            seq_counter = seq_counter + 1
            timers[#timers + 1] = { at = now_ticks + math.max(0, ticks or 0), seq = seq_counter, fn = fn }
        end,
        sleep = function(ticks)
            local co = coroutine.running()
            seq_counter = seq_counter + 1
            timers[#timers + 1] = {
                at = now_ticks + math.max(1, ticks or 1),
                seq = seq_counter,
                fn = function()
                    if coroutine.status(co) == "suspended" then
                        ready_queue[#ready_queue + 1] = co
                    end
                end,
            }
            coroutine.yield()
        end,
        wait = function(co)
            co = co or coroutine.running()
            waiting_cos[co] = true
            coroutine.yield()
        end,
        wakeup = function(co)
            if co and waiting_cos[co] then
                waiting_cos[co] = nil
                ready_queue[#ready_queue + 1] = co
            end
        end,
    }

    local function make_queue()
        local busy = false
        local waiters = {}
        return function(fn, ...)
            if busy then
                local co = coroutine.running()
                waiters[#waiters + 1] = co
                fake_skynet.wait(co)
            end
            busy = true
            local results = table.pack(pcall(fn, ...))
            busy = false
            local next_co = table.remove(waiters, 1)
            if next_co then fake_skynet.wakeup(next_co) end
            if not results[1] then error(results[2], 0) end
            return table.unpack(results, 2, results.n)
        end
    end

    local function db_dispatch(cmd, col_name, a1, a2, a3)
        if cmd == "model_provider" then return provider_doc end
        local list = collections[col_name]
        if not list then
            list = {}
            collections[col_name] = list
        end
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
            if type(a2) == "table" and type(a2.sort) == "table" then
                local field, dir = next(a2.sort)
                table.sort(out, function(x, y)
                    local vx, vy = x[field] or 0, y[field] or 0
                    if dir < 0 then return vx > vy end
                    return vx < vy
                end)
            end
            return out
        elseif cmd == "find_page" then
            local out = {}
            for _, doc in ipairs(list) do
                if match_filter(doc, a1) then out[#out + 1] = deep_copy(doc) end
            end
            table.sort(out, function(x, y) return (x.seq or 0) < (y.seq or 0) end)
            return { rows = out, after = nil }
        elseif cmd == "insert" or cmd == "append_once" then
            for i, doc in ipairs(list) do
                if a1._id ~= nil and doc._id == a1._id then
                    list[i] = deep_copy(a1)
                    return 1
                end
            end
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
            local matched = 0
            for _, doc in ipairs(list) do
                if match_filter(doc, a1) then
                    matched = matched + 1
                    for k, v in pairs(a2 or {}) do
                        if k:find(".", 1, true) then set_nested(doc, k, v) else doc[k] = deep_copy(v) end
                    end
                    break
                end
            end
            return matched
        elseif cmd == "clear_field_if" then
            local matched = 0
            for _, doc in ipairs(list) do
                if match_filter(doc, a1) then
                    matched = matched + 1
                    for k in pairs(a2 or {}) do unset_nested(doc, k) end
                    for k, v in pairs(a3 or {}) do
                        if k:find(".", 1, true) then set_nested(doc, k, v) else doc[k] = deep_copy(v) end
                    end
                    break
                end
            end
            return matched
        elseif cmd == "delete_one" then
            for i, doc in ipairs(list) do
                if match_filter(doc, a1) then
                    table.remove(list, i)
                    return 1
                end
            end
            return 0
        elseif cmd == "delete_many" then
            local removed = 0
            for i = #list, 1, -1 do
                if match_filter(list[i], a1) then
                    table.remove(list, i)
                    removed = removed + 1
                end
            end
            return removed
        end
        return nil
    end

    local fake_rpc = {
        call_timeout = function(_ticks, addr, cmd, ...)
            if addr == ".database" then
                if type(db_hook) == "function" then
                    local hook_code, hook_res = db_hook(cmd, ...)
                    if hook_code ~= nil then
                        return hook_code, hook_res
                    end
                end
                if cmd == "scan_workflow_recovery_batch" then
                    -- 复用真实 4 来源去重逻辑模拟
                    local seen = {}
                    local users = {}
                    local function add(uid, uname)
                        if type(uid) == "string" and uid ~= "" and not seen[uid] then
                            seen[uid] = true
                            users[#users + 1] = { user_id = uid, username = uname }
                        end
                    end
                    for _, t in ipairs(collections.workflow_tasks) do
                        if t.status == "running" or t.status == "cooling_down" or t.status == "queued"
                            or type(t.pending_op) == "table" then
                            add(t.user_id, t.username)
                        end
                    end
                    for _, p in ipairs(collections.workflow_projects) do
                        if type(p.pending_op) == "table" then add(p.user_id, p.username) end
                    end
                    for _, pr in ipairs(collections.workflow_proposals) do
                        if type(pr.pending_op) == "table" then add(pr.user_id, pr.username) end
                    end
                    return error_code.succ, { users = users, next_cursor = "" }
                end
                return error_code.succ, db_dispatch(cmd, ...)
            end
            return error_code.succ, nil
        end,
        send = function(_router, _cmd, username, name, args)
            published_events[#published_events + 1] = { username = username, name = name, args = deep_copy(args) }
        end,
    }

    local rand_seq = 0
    local fake_crypt = {
        randomkey = function()
            rand_seq = rand_seq + 1
            return string.format("%08x", rand_seq)
        end,
        hexencode = function(s)
            return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
        end,
    }

    -- 构造可控的假 KernelRegistry，保留真实能力表，拦截 create() 注入确定性假内核。
    local RealRegistry = require("agent.kernel.registry")
    local fake_registry = {
        DEFAULT = RealRegistry.DEFAULT,
        is_valid = RealRegistry.is_valid,
        normalize = RealRegistry.normalize,
        capabilities = RealRegistry.capabilities,
        display_name = RealRegistry.display_name,
        list = RealRegistry.list,
        create = function(kernel_type, opts)
            return {
                type = kernel_type,
                opts = opts,
                set_model = function() end,
                close = function() end,
                run_turn = function(self_k, req, run, cb)
                    local call_rec = {
                        kernel_type = kernel_type,
                        req = deep_copy(req),
                        run = run,
                        cb = cb,
                    }
                    kernel_calls[#kernel_calls + 1] = call_rec
                    local llm_purpose = req.is_orchestrated == true and "workflow" or "main"
                    -- 核验 .llm_limiter 队列优先级与用量统计记账
                    local Limiter = require("agent.llm.limiter")
                    call_rec.limiter_priority = Limiter.priority_for_purpose(llm_purpose)
                    local res
                    if type(kernel_handler) == "function" then
                        res = kernel_handler(call_rec, {
                            skynet = fake_skynet,
                            usage_records = usage_records,
                        })
                    else
                        res = {
                            ok = true,
                            text = "default ok",
                            dispatched_to_remote = true,
                            termination_state = req.require_destroy_on_exit and "confirmed_destroyed" or
                                "confirmed_exited",
                        }
                    end
                    if res and res.ok then
                        usage_records[#usage_records + 1] = {
                            purpose = llm_purpose,
                            kernel_type = kernel_type,
                            model_id = opts and opts.model_id or kernel_type,
                        }
                    end
                    return res
                end,
            }
        end,
    }

    local scope = Scope.new({
        skynet = fake_skynet,
        ["skynet.queue"] = make_queue,
        ["skynet.crypt"] = fake_crypt,
        rpc = fake_rpc,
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
                    cooldown_min_seconds = 1,
                    cooldown_max_seconds = 5,
                    step_auto_resume_max = 3,
                    recovery_batch_size = 100,
                },
            },
        },
        ["agent.kernel.registry"] = fake_registry,
        ["agent.tools.runtime"] = {
            release_all = function() end,
            release_and_confirm = function(req)
                release_confirm_calls[#release_confirm_calls + 1] = deep_copy(req)
                if type(release_confirm_result) == "function" then
                    return release_confirm_result(req)
                end
                return release_confirm_result, nil
            end,
        },
        ["agent.storage"] = {
            limit = function() return 1024 end,
            measure = function() return 0 end,
        },
        ["agent.git_checkpoint"] = {
            valid_id = function(id) return type(id) == "string" and id ~= "" and #id <= 64 end,
            create = function(_root, _repo, cp_id)
                git_mock.created_checkpoints[#git_mock.created_checkpoints + 1] = cp_id
                git_mock.trees[cp_id] = git_mock.current_tree
                return { checkpoint_id = cp_id, tree = git_mock.current_tree }
            end,
            remove_repo = function() end,
            delete_checkpoint = function(_root, _repo, cp_id)
                git_mock.deleted_checkpoints[#git_mock.deleted_checkpoints + 1] = cp_id
                git_mock.trees[cp_id] = nil
                return true
            end,
            read_tree_id = function(_root, _repo, cp_id)
                if git_mock.trees[cp_id] then return git_mock.trees[cp_id], nil end
                return nil, "基准不存在"
            end,
            inspect_trees = function(_root, _repo, cp_id)
                if not git_mock.trees[cp_id] then
                    return { ok = false, error = "基准不存在" }
                end
                return {
                    ok = true,
                    current_tree_id = git_mock.current_tree,
                    target_tree_id = git_mock.trees[cp_id],
                }
            end,
            rollback = function(root, repo, cp_id, opts)
                if git_mock.rollback_handler then
                    return git_mock.rollback_handler(root, repo, cp_id, opts)
                end
                git_mock.current_tree = git_mock.trees[cp_id]
                return { ok = true, restored_count = 1, deleted_count = 0, backup_checkpoint_id = "bak-1" }
            end,
        },
        ["agent.agent"] = {
            new = function(_, _llm, _tpl, opts)
                return {
                    options = opts,
                    messages = {},
                    estimate_context_tokens = function() return 0 end,
                    set_llm = function() end,
                    close = function() end,
                }
            end,
        },
        ["agent.app"] = false,
        ["agent.init"] = false,
        ["agent.projects"] = false,
        ["agent.persistence"] = false,
        ["agent.session"] = false,
        ["agent.workflow"] = false,
        ["agent.workflow.store"] = false,
        ["agent.workflow.pipeline"] = false,
        ["agent.workflow.cooldown"] = false,
        ["agent.handler"] = false,
        ["agent.cli_auth"] = false,
        ["agent.llm.limiter"] = false,
    })

    local App = require("agent.app")
    local Store = require("agent.persistence")
    local WStore = require("agent.workflow.store")
    local Workflow = require("agent.workflow")
    local Cooldown = require("agent.workflow.cooldown")

    local function make_app(user_id, username)
        local app = App:new(
            { user_id = user_id, username = username or (user_id .. "_name") },
            fake_endpoint_addr,
            {},
            {
                specs = {
                    { name = "read_file" },
                    { name = "apply_patch" },
                    { name = "exec_command" },
                    { name = "ask_user" },
                    { name = "app_repo" },
                    { name = "deploy_test_app" },
                    { name = "ai_review_release" },
                    { name = "submit_release" },
                },
                by_name = {},
            },
            nil
        )
        app.model_provider = provider_doc
        app.model_provider_loaded = true
        app.cli_auth_status.agy.authorized = true
        app.cli_auth_status.agy.models = { { id = "gemini-neon", name = "Gemini Neon", reasoning_efforts = {} } }
        app.cli_auth_status.agy.default_model_id = "gemini-neon"
        app.cli_auth_status.codex.authorized = true
        app.cli_auth_status.codex.models = { { id = "gpt-5.4", name = "GPT-5.4", reasoning_efforts = {} } }
        app.cli_auth_status.codex.default_model_id = "gpt-5.4"
        app.workflow.cooldown = Cooldown:new({
            now_ms = function() return now_ms end,
            sandbox_base_ticks = 2,
            sandbox_max_ticks = 4,
        })
        Store.restore(app)
        return app
    end

    return {
        scope = scope,
        collections = collections,
        git_mock = git_mock,
        kernel_calls = kernel_calls,
        usage_records = usage_records,
        published_events = published_events,
        release_confirm_calls = release_confirm_calls,
        fake_endpoint_addr = fake_endpoint_addr,
        set_kernel_handler = function(fn) kernel_handler = fn end,
        set_db_hook = function(fn) db_hook = fn end,
        db_dispatch = db_dispatch,
        set_release_confirm_result = function(v) release_confirm_result = v end,
        advance_ms = function(ms) now_ms = now_ms + ms end,
        pump = pump,
        step_ready = step_ready,
        run_co = function(fn)
            local done, ok_r, res_r = false, nil, nil
            fake_skynet.fork(function()
                ok_r, res_r = pcall(fn)
                done = true
            end)
            pump()
            assert(done, "协程操作未在预期步数内结束")
            if not ok_r then error(res_r, 0) end
            return res_r
        end,
        App = App,
        Store = Store,
        WStore = WStore,
        Workflow = Workflow,
        make_app = make_app,
    }
end

describe("任务 2.2：固定编排流水线、独占沙盒销毁屏障、暂停一致性、防重复副作用与 4 来源开机恢复", function()
    local tmp_root
    local h

    before_each(function()
        tmp_root = "/tmp/skynet_wf22_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
        h = create_harness(tmp_root)
    end)

    after_each(function()
        if h and h.scope then h.scope:restore() end
        if tmp_root then remove_dir_recursive(tmp_root) end
    end)

    it("标准流水线只读互审收敛 + fast_track 统一二次确认 + workflow 优先级与用量记账", function()
        local app = h.make_app("u-std", "alice")
        local p = app.workflow:create_project({
            name = "像素游戏",
            proposal_doc = "做一个 2D 像素 RPG",
            confirm_before_implement = true,
            role_bindings = {
                drafter = { kernel_type = "agy", model_id = "gemini-neon" },
                reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                final_reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                developer = { kernel_type = "native", model_id = "p1/m1" },
            },
        })
        assert.are.equal(error_code.succ, p.ret)
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = p.project._id }).ret)

        local t1 = app.workflow:create_task({
            project_id = p.project._id,
            title = "核心战斗循环",
            description = "实现回合制战斗",
            acceptance_criteria = "单测全绿",
            flow_mode = "standard",
        }).task
        local t2 = app.workflow:create_task({
            project_id = p.project._id,
            title = "快速修图标",
            description = "替换按钮文案",
            flow_mode = "fast_track",
        }).task

        local review_attempt = 0
        h.set_kernel_handler(function(call)
            if call.req.mode == "read_only" and call.req.output_schema then
                review_attempt = review_attempt + 1
                if review_attempt == 1 then
                    return {
                        ok = true,
                        text = "{}",
                        structured_result = {
                            verdict = "revise",
                            summary = "缺边界说明",
                            blocking_issues = { "补齐异常边界" },
                            suggestions = {},
                        },
                        dispatched_to_remote = true,
                        termination_state = "confirmed_exited",
                    }
                end
                return {
                    ok = true,
                    text = "{}",
                    structured_result = {
                        verdict = "approve",
                        summary = "审查通过",
                        blocking_issues = {},
                        suggestions = {},
                    },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            elseif call.req.mode == "read_only" then
                return {
                    ok = true,
                    text = "## 详细方案\n步骤 1 补齐异常边界",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            else
                -- implement 阶段：验证高危发布工具与 ask_user 均被白名单移除，且两步屏障先写坐标再返回 confirmed_destroyed
                assert.is_true(call.req.require_destroy_on_exit)
                assert.is_truthy(call.req.exclusive_lease_key:find("workflow:", 1, true))
                if call.kernel_type == "native" then
                    local wl = {}
                    for _, n in ipairs(call.req.strict_tool_whitelist or {}) do wl[n] = true end
                    assert.is_nil(wl.ask_user)
                    assert.is_nil(wl.app_repo)
                    assert.is_nil(wl.deploy_test_app)
                    assert.is_nil(wl.submit_release)
                    assert.is_true(wl.apply_patch)
                end
                assert.is_true(call.cb.on_instance_meta({
                    pod_name = "pod-dev-1",
                    pod_uid = "uid-dev-1",
                    lease_hash = "lh-1",
                }))
                return {
                    ok = true,
                    text = "编码与测试已完成",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_destroyed",
                }
            end
        end)

        -- 批准 t1 与 t2，t1 进入标准全只读方案流水线，t2 排队
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t1._id }).ret)
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t2._id }).ret)
        h.pump()

        -- 1. 因 confirm_before_implement=true，t1 终审通过后必须停在 pending_start，且尚未拍 wf-*-base
        local t1_mid = h.WStore.get_task("u-std", t1._id)
        assert.are.equal("pending_start", t1_mid.status)
        assert.are.equal("pending_start", t1_mid.stage)
        assert.is_nil(t1_mid.base_checkpoint_id)
        assert.are.equal("queued", h.WStore.get_task("u-std", t2._id).status)

        -- 2. 所有只读与编码步骤均走 workflow -> normal 队列并正确记入 usage_records
        for _, call in ipairs(h.kernel_calls) do
            assert.are.equal("normal", call.limiter_priority)
            assert.is_true(call.req.is_orchestrated)
            assert.is_true(call.req.disable_ask_user)
        end
        assert.is_true(#h.usage_records >= 5)
        for _, u in ipairs(h.usage_records) do
            assert.are.equal("workflow", u.purpose)
        end

        -- 3. 老板点确认开工 -> implement -> 确认销毁 -> awaiting_acceptance -> 验收通过删基准并自动拉起 t2
        assert.are.equal(error_code.succ, app.workflow:confirm_start_implement({ task_id = t1._id }).ret)
        h.pump()
        local t1_acc = h.WStore.get_task("u-std", t1._id)
        assert.are.equal("awaiting_acceptance", t1_acc.status)
        assert.are.equal("wf-" .. t1._id .. "-base", t1_acc.base_checkpoint_id)
        assert.is_nil(t1_acc.active_exec)

        assert.are.equal(error_code.succ, app.workflow:accept_task({ task_id = t1._id }).ret)
        h.pump()
        local t1_done = h.WStore.get_task("u-std", t1._id)
        assert.are.equal("done", t1_done.status)
        assert.are.equal("wf-" .. t1._id .. "-base", h.git_mock.deleted_checkpoints[1])

        -- 4. fast_track 专项：开启 confirm_before_implement 后，t2 出队必须同样先停在 pending_start！
        local t2_after = h.WStore.get_task("u-std", t2._id)
        assert.are.equal("pending_start", t2_after.status)
        assert.are.equal("pending_start", t2_after.stage)
    end)

    it("暂停一致性专项：已开工暂停禁止拉 B（重启后仍禁止），作废回滚 A0 后才拉 B；未开工暂停允许立刻拉 B", function()
        local app = h.make_app("u-pause", "bob")
        local p = app.workflow:create_project({
            name = "引擎",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        app.workflow:approve_proposal_doc({ project_id = p._id })

        local tA = app.workflow:create_task({ project_id = p._id, title = "任务A", flow_mode = "fast_track" }).task
        local tB = app.workflow:create_task({ project_id = p._id, title = "任务B", flow_mode = "fast_track" }).task
        local tC = app.workflow:create_task({ project_id = p._id, title = "任务C", flow_mode = "standard" }).task

        local tree_a0 = string.rep("a", 40)
        local tree_a_dirty = string.rep("b", 40)
        h.git_mock.current_tree = tree_a0

        local pause_waiter = nil
        h.set_kernel_handler(function(call)
            if call.req.mode == "workspace_write" then
                assert.is_true(call.cb.on_instance_meta({
                    pod_name = "pod-a",
                    pod_uid = "uid-a",
                    lease_hash = "lh-a",
                }))
                -- 模拟编码已修改工作区文件，等待外部 pause 取消
                h.git_mock.current_tree = tree_a_dirty
                pause_waiter = coroutine.running()
                call.run:set_kernel_canceller(function()
                    if pause_waiter then
                        local w = pause_waiter
                        pause_waiter = nil
                        require("skynet").wakeup(w)
                    end
                end)
                if not call.run.cancelled then
                    require("skynet").wait(pause_waiter)
                end
                return {
                    ok = false,
                    error = Run.error("llm_cancelled", "用户暂停"),
                    error_kind = "cancelled",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_destroyed",
                }
            end
            return {
                ok = true,
                text = "plan ok",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)

        app.workflow:approve_task({ task_id = tA._id })
        app.workflow:approve_task({ task_id = tB._id })
        h.step_ready()

        -- A 已开工拍下 A0 且写脏工作区；用户暂停 A
        local pause_res = h.run_co(function()
            return app.workflow:pause_task({ task_id = tA._id })
        end)
        assert.are.equal(error_code.succ, pause_res.ret)

        local a_paused = h.WStore.get_task("u-pause", tA._id)
        assert.are.equal("paused", a_paused.status)
        assert.are.equal("wf-" .. tA._id .. "-base", a_paused.base_checkpoint_id)
        -- 关键断言：B 绝不能开工！
        assert.are.equal("queued", h.WStore.get_task("u-pause", tB._id).status)

        -- 模拟 Agent 重启恢复：B 依然绝不能开工！
        local h2 = create_harness(tmp_root, h.collections)
        h2.git_mock.current_tree = tree_a_dirty
        h2.git_mock.trees["wf-" .. tA._id .. "-base"] = tree_a0
        local app2 = h2.make_app("u-pause", "bob")
        app2.workflow:ensure_recovered()
        h2.pump()
        assert.are.equal("queued", h2.WStore.get_task("u-pause", tB._id).status)

        -- 老板作废 A 并选回滚至 A0 -> 回滚成功、删 A0 基准 -> 自动拉起 B！
        local b_started = false
        h2.set_kernel_handler(function(call)
            b_started = true
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-b", pod_uid = "uid-b" }))
            return {
                ok = true,
                text = "B done",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        local drop_res = app2.workflow:drop_task({
            task_id = tA._id,
            workspace_action = "rollback",
            expected_tree_id = tree_a_dirty,
        })
        assert.are.equal(error_code.succ, drop_res.ret)
        h2.pump()
        assert.are.equal(tree_a0, h2.git_mock.current_tree)
        assert.are.equal("dropped", h2.WStore.get_task("u-pause", tA._id).status)
        assert.is_true(b_started)
        assert.are.equal("awaiting_acceptance", h2.WStore.get_task("u-pause", tB._id).status)

        -- 验证未开工暂停允许立刻拉起下一条：先把 B 验收完成，批准 C（未开工）和 D，暂停 C 立即拉 D
        app2.workflow:accept_task({ task_id = tB._id })
        local tD = app2.workflow:create_task({ project_id = p._id, title = "任务D", flow_mode = "fast_track" }).task
        local c_waiter = nil
        local d_started = false
        h2.set_kernel_handler(function(call)
            if call.req.mode == "read_only" then
                c_waiter = coroutine.running()
                call.run:set_kernel_canceller(function()
                    if c_waiter then
                        local w = c_waiter
                        c_waiter = nil
                        require("skynet").wakeup(w)
                    end
                end)
                if not call.run.cancelled then require("skynet").wait(c_waiter) end
                return {
                    ok = false,
                    error = Run.error("llm_cancelled", "暂停"),
                    error_kind = "cancelled",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            d_started = true
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-d", pod_uid = "uid-d" }))
            return { ok = true, text = "D done", dispatched_to_remote = true, termination_state = "confirmed_destroyed" }
        end)
        app2.workflow:approve_task({ task_id = tC._id })
        app2.workflow:approve_task({ task_id = tD._id })
        h2.step_ready()
        local pause_c = h2.run_co(function()
            return app2.workflow:pause_task({ task_id = tC._id })
        end)
        assert.are.equal(error_code.succ, pause_c.ret)
        assert.is_true(d_started)
        assert.are.equal("awaiting_acceptance", h2.WStore.get_task("u-pause", tD._id).status)
        h2.scope:restore()
    end)

    it("独占可写沙盒销毁与崩溃遗留 active_exec 屏障：正常退出未销毁拦住 + starting/running 崩溃分流恢复", function()
        local app = h.make_app("u-bar", "carol")
        local p = app.workflow:create_project({
            name = "沙盒屏障",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        app.workflow:approve_proposal_doc({ project_id = p._id })
        local t1 = app.workflow:create_task({ project_id = p._id, title = "写文件", flow_mode = "fast_track" }).task

        -- 1. 即使模型返回 ok=true，若 termination_state 为 unconfirmed（未确认销毁），绝不进 awaiting_acceptance 且保留 active_exec！
        h.set_kernel_handler(function(call)
            assert.is_true(call.cb.on_instance_meta({
                pod_name = "pod-unc-1",
                pod_uid = "uid-unc-1",
                lease_hash = "lh-unc",
            }))
            return {
                ok = true,
                text = "写完了但销毁超时",
                dispatched_to_remote = true,
                termination_state = "unconfirmed",
            }
        end)
        app.workflow:approve_task({ task_id = t1._id })
        h.pump()

        local after_unc = h.WStore.get_task("u-bar", t1._id)
        assert.are.equal("needs_human", after_unc.status)
        assert.are.equal("remote_stop_unconfirmed", after_unc.blocked_reason)
        assert.is_table(after_unc.active_exec)
        assert.are.equal("unconfirmed", after_unc.active_exec.state)
        assert.are.equal("pod-unc-1", after_unc.active_exec.pod_name)
        -- 存在未确认销毁的 active_exec：禁止回滚作废、禁止恢复、禁止删项目！
        assert.are_not.equal(error_code.succ,
            app.workflow:drop_task({ task_id = t1._id, workspace_action = "keep" }).ret)
        assert.are_not.equal(error_code.succ,
            app.workflow:recover_needs_human({ task_id = t1._id, action = "continue_implement" }).ret)
        assert.are_not.equal(error_code.succ, app.workflow:delete_project({ project_id = p._id }).ret)

        -- 核查仍 unconfirmed 时继续锁死
        h.set_release_confirm_result("unconfirmed")
        assert.are_not.equal(error_code.succ, app.workflow:retry_destroy_active_exec({ task_id = t1._id }).ret)
        assert.is_table(h.WStore.get_task("u-bar", t1._id).active_exec)

        -- 精确实例确认 confirmed_destroyed 后放行清锁！
        h.set_release_confirm_result("confirmed_destroyed")
        local rec_res = app.workflow:retry_destroy_active_exec({ task_id = t1._id })
        assert.are.equal(error_code.succ, rec_res.ret)
        assert.are.equal("cleared", rec_res.state)
        assert.is_nil(h.WStore.get_task("u-bar", t1._id).active_exec)
        assert.are.equal("uid-unc-1", h.release_confirm_calls[#h.release_confirm_calls].pod_uid)

        -- 2. 模拟崩溃现场 A：active_exec.state == "starting"（发载荷前崩溃）-> 重启自动按 exec_id 清零并安全续跑！
        local t_start = app.workflow:create_task({ project_id = p._id, title = "启动前崩溃", flow_mode = "fast_track" })
            .task
        -- 先把 t1 结束腾出项目槽
        app.workflow:drop_task({ task_id = t1._id, workspace_action = "keep" })
        h.WStore.update_task_fields("u-bar", t_start._id, {
            stage = "implement",
            status = "running",
            implement_dispatched = true,
            active_exec = {
                exec_id = "wexec-start-1",
                state = "starting",
                template_name = "codex-rw",
                lease_key = "workflow:" .. p._id .. ":" .. t_start._id,
            },
        })
        local h_boot1 = create_harness(tmp_root, h.collections)
        local resumed_starting = false
        h_boot1.set_kernel_handler(function(call)
            resumed_starting = true
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-s2", pod_uid = "uid-s2" }))
            return {
                ok = true,
                text = "starting 恢复后完成",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        local app_b1 = h_boot1.make_app("u-bar", "carol")
        app_b1.workflow:ensure_recovered()
        h_boot1.pump()
        assert.is_true(resumed_starting)
        assert.are.equal("awaiting_acceptance", h_boot1.WStore.get_task("u-bar", t_start._id).status)
        h_boot1.scope:restore()

        -- 3. 模拟崩溃现场 B：active_exec.state == "running"（发载荷后崩溃）-> 重启进 needs_human 且保留 active_exec，绝不自动重跑！
        local t_run = app.workflow:create_task({ project_id = p._id, title = "运行中崩溃", flow_mode = "fast_track" })
            .task
        h.WStore.update_task_fields("u-bar", t_start._id, { status = "done" })
        h.WStore.update_task_fields("u-bar", t_run._id, {
            stage = "implement",
            status = "running",
            implement_dispatched = true,
            active_exec = {
                exec_id = "wexec-run-1",
                state = "running",
                template_name = "codex-rw",
                lease_key = "workflow:" .. p._id .. ":" .. t_run._id,
                pod_name = "pod-crash-9",
                pod_uid = "uid-crash-9",
            },
        })
        local h_boot2 = create_harness(tmp_root, h.collections)
        local illegal_rerun = false
        h_boot2.set_kernel_handler(function()
            illegal_rerun = true
            return {
                ok = true,
                text = "should not run",
                dispatched_to_remote = true,
                termination_state =
                "confirmed_destroyed"
            }
        end)
        local app_b2 = h_boot2.make_app("u-bar", "carol")
        app_b2.workflow:ensure_recovered()
        h_boot2.pump()
        assert.is_false(illegal_rerun)
        local crashed = h_boot2.WStore.get_task("u-bar", t_run._id)
        assert.are.equal("needs_human", crashed.status)
        assert.are.equal("remote_stop_unconfirmed", crashed.blocked_reason)
        assert.are.equal("unconfirmed", crashed.active_exec.state)
        assert.are.equal("uid-crash-9", crashed.active_exec.pod_uid)
        h_boot2.scope:restore()
    end)

    it("编码防重复副作用、执行前拒绝回退与「首次完成→打回→二次崩溃」current_run_id 4 项绑定专项", function()
        local app = h.make_app("u-side", "dave")
        local p = app.workflow:create_project({
            name = "副作用防线",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        app.workflow:approve_proposal_doc({ project_id = p._id })
        local t = app.workflow:create_task({ project_id = p._id, title = "数据库迁移", flow_mode = "fast_track" }).task

        -- 1. 执行前明确拒收 sandbox_capacity_full -> 回退 implement_dispatched=false 且清 active_exec -> 排队后成功完成！
        local attempt = 0
        h.set_kernel_handler(function(call)
            attempt = attempt + 1
            if attempt == 1 then
                return {
                    ok = false,
                    error = Run.error("sandbox_capacity_full", "沙盒满"),
                    error_kind = "sandbox_capacity_full",
                    dispatched_to_remote = false,
                    termination_state = "not_started",
                }
            end
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-ok-1", pod_uid = "uid-ok-1" }))
            return {
                ok = true,
                text = "首次编码完成",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        app.workflow:approve_task({ task_id = t._id })
        h.pump()
        assert.are.equal(2, attempt)
        local after_first = h.WStore.get_task("u-side", t._id)
        assert.are.equal("awaiting_acceptance", after_first.status)
        local orig_base = after_first.base_checkpoint_id
        assert.are.equal("wf-" .. t._id .. "-base", orig_base)
        assert.are.equal(1, #h.git_mock.created_checkpoints)
        local first_run = h.WStore.get_run("u-side", after_first.current_run_id)
        assert.is_true(first_run.result_committed)

        -- 2. 老板验收打回（断言绝不覆盖原 wf-*-base！）→ 二次编码中途遇到 cli_transient 失败
        h.set_kernel_handler(function(call)
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-rework-2", pod_uid = "uid-rework-2" }))
            return {
                ok = false,
                error = Run.error("cli_transient", "网络抖动中断"),
                error_kind = "cli_transient",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        local rej = app.workflow:reject_acceptance({ task_id = t._id, note = "把索引补上" })
        assert.are.equal(error_code.succ, rej.ret)
        h.pump()

        -- 绝不重拍覆盖原基准快照，绝不自动重跑，绝不写 result_committed=true！
        assert.are.equal(1, #h.git_mock.created_checkpoints)
        local after_rework_fail = h.WStore.get_task("u-side", t._id)
        assert.are.equal(orig_base, after_rework_fail.base_checkpoint_id)
        assert.are.equal("needs_human", after_rework_fail.status)
        assert.are.equal("implement_interrupted", after_rework_fail.blocked_reason)
        assert.is_true(after_rework_fail.implement_dispatched)
        local second_run = h.WStore.get_run("u-side", after_rework_fail.current_run_id)
        assert.are_not.equal(first_run._id, second_run._id)
        assert.is_false(second_run.result_committed)

        -- 3. 模拟二次编码崩溃在 running（已发包、尚未写 needs_human）时重启：
        --    虽然历史里存在首次已提交的 first_run，但 current_run_id 绑定的是 second_run（未提交），重启绝不可误用 first_run 直接进验收！
        h.WStore.update_task_fields("u-side", t._id, { status = "running", blocked_reason = "" })
        h.WStore.update_run_fields("u-side", second_run._id, { status = "running", result_committed = false })
        local h_boot = create_harness(tmp_root, h.collections)
        local app_boot = h_boot.make_app("u-side", "dave")
        app_boot.workflow:ensure_recovered()
        h_boot.pump()
        local boot_task = h_boot.WStore.get_task("u-side", t._id)
        assert.are.equal("needs_human", boot_task.status)
        assert.are.equal("implement_interrupted", boot_task.blocked_reason)
        assert.are.equal("crash_interrupted", h_boot.WStore.get_run("u-side", second_run._id).status)
        h_boot.scope:restore()
    end)

    it("异常业务状态转换、只读冷却/重跑上限、双树回滚重做与 4 来源开机恢复零竞态专项", function()
        local app = h.make_app("u-trans", "eve")
        local p = app.workflow:create_project({
            name = "状态转换验证",
            confirm_before_implement = true,
            role_bindings = {
                drafter = { kernel_type = "agy", model_id = "gemini-neon" },
                reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                final_reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                developer = { kernel_type = "codex", model_id = "gpt-5.4" },
            },
        }).project
        app.workflow:approve_proposal_doc({ project_id = p._id })
        local t = app.workflow:create_task({ project_id = p._id, title = "终审与变更", flow_mode = "standard" }).task

        -- 1. final_review 拒批 -> 严禁进 implement，转 needs_human(final_review_rejected)
        local stage_seq = 0
        h.set_kernel_handler(function(call)
            stage_seq = stage_seq + 1
            if call.req.output_schema then
                local is_final = call.req.text:find("最终放行审查", 1, true) ~= nil
                return {
                    ok = true,
                    text = "{}",
                    structured_result = {
                        verdict = is_final and "reject" or "approve",
                        summary = is_final and "终审发现 P0 缺陷" or "互审通过",
                        blocking_issues = is_final and { "P0 风险" } or {},
                        suggestions = {},
                    },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            return {
                ok = true,
                text = "方案正文 v1",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)
        app.workflow:approve_task({ task_id = t._id })
        h.pump()

        local after_fr = h.WStore.get_task("u-trans", t._id)
        assert.are.equal("needs_human", after_fr.status)
        assert.are.equal("final_review_rejected", after_fr.blocked_reason)
        assert.is_nil(after_fr.base_checkpoint_id)

        -- 2. needs_human 严格按 blocked_reason 校验去向：终审拒批不允许直接 continue_implement，允许 approve_plan（经统一二次确认停 pending_start）
        assert.are_not.equal(error_code.succ,
            app.workflow:recover_needs_human({ task_id = t._id, action = "continue_implement" }).ret)
        assert.are.equal(error_code.succ,
            app.workflow:recover_needs_human({ task_id = t._id, action = "approve_plan", note = "老板拍板放行" }).ret)
        local after_ap = h.WStore.get_task("u-trans", t._id)
        assert.are.equal("pending_start", after_ap.status)

        -- 3. 方案实质修改递增 plan_version 使旧审稿失效
        local upd = app.workflow:update_task({ task_id = t._id, description = "新增需求变更" })
        assert.are.equal(error_code.succ, upd.ret)
        assert.are.equal(2, upd.task.plan_version)
        assert.are.equal("needs_human", upd.task.status)
        assert.are.equal("plan_updated", upd.task.blocked_reason)

        -- 4. 编码期间提交在途需求变更（request_task_change）：优雅取消确认销毁 -> needs_human(change_requested) -> 双树回滚重做
        app.workflow:recover_needs_human({ task_id = t._id, action = "approve_plan" })
        local base_tree = string.rep("c", 40)
        local dirty_tree = string.rep("d", 40)
        h.git_mock.current_tree = base_tree
        local dev_waiter = nil
        local dev_calls = 0
        local redo_ran = false
        h.set_kernel_handler(function(call)
            dev_calls = dev_calls + 1
            if dev_calls == 1 then
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-chg-1", pod_uid = "uid-chg-1" }))
                h.git_mock.current_tree = dirty_tree
                dev_waiter = coroutine.running()
                call.run:set_kernel_canceller(function()
                    if dev_waiter then
                        local w = dev_waiter
                        dev_waiter = nil
                        require("skynet").wakeup(w)
                    end
                end)
                if not call.run.cancelled then require("skynet").wait(dev_waiter) end
                return {
                    ok = false,
                    error = Run.error("llm_cancelled", "在途变更取消"),
                    error_kind = "cancelled",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_destroyed",
                }
            end
            redo_ran = true
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-chg-2", pod_uid = "uid-chg-2" }))
            return {
                ok = true,
                text = "回滚重做完成",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        app.workflow:confirm_start_implement({ task_id = t._id })
        h.step_ready()
        local chg_res = h.run_co(function()
            return app.workflow:request_task_change({ task_id = t._id, note = "改用增量算法" })
        end)
        assert.are.equal(error_code.succ, chg_res.ret)
        local after_chg = h.WStore.get_task("u-trans", t._id)
        assert.are.equal("needs_human", after_chg.status)
        assert.are.equal("change_requested", after_chg.blocked_reason)
        assert.is_nil(after_chg.active_exec)

        -- 选 rollback_and_redo：先双树回滚至 base_tree 再继续编码并保留原 base_checkpoint_id
        local redo_res = app.workflow:recover_needs_human({
            task_id = t._id,
            action = "rollback_and_redo",
            expected_tree_id = dirty_tree,
        })
        assert.are.equal(error_code.succ, redo_res.ret)
        h.pump()
        assert.is_true(redo_ran)
        assert.are.equal(base_tree, h.git_mock.current_tree)
        assert.are.equal("awaiting_acceptance", h.WStore.get_task("u-trans", t._id).status)

        -- 5. AgentService:recover_workflows 校验 .app_endpoint 地址 + 抢先请求撞上开机恢复零竞态
        local Service = require("agent.init")
        local svc = Service:new()
        svc:init()
        -- 传入错误 endpoint 地址必须断言失败！
        local ok_bad = pcall(svc.recover_workflows, svc, {}, 99999, { { user_id = "u-trans", username = "eve" } })
        assert.is_false(ok_bad)

        -- 正常 endpoint + 并发抢先请求同时到达：只恢复一次，无重入无竞态！
        local res_rec = svc:recover_workflows({}, h.fake_endpoint_addr, { { user_id = "u-trans", username = "eve" } })
        assert.are.equal(1, res_rec.recovered)
        assert.are.equal(0, res_rec.failed)
        assert.is_true(svc.users.eve.workflow.recovered)
        -- 停服排空先 begin_drain 再取消 pending_runs 并 await_drained
        assert.is_true(svc:close())
        assert.is_true(svc.users.eve.workflow.draining)
    end)

    it("只读限流冷却与 1..3 次重跑熔断、AgentService:close() 停服排空顺序与 4 来源并发恢复零漏零重入", function()
        -- 1. 只读阶段限流 cooling_down 自动续跑 + 异常崩溃 1..3 次自动重跑第 4 次转 needs_human
        local app = h.make_app("u-ro", "frank")
        local p = app.workflow:create_project({
            name = "只读容错",
            confirm_before_implement = false,
            role_bindings = { drafter = { kernel_type = "agy", model_id = "gemini-neon" } },
        }).project
        app.workflow:approve_proposal_doc({ project_id = p._id })
        local t = app.workflow:create_task({ project_id = p._id, title = "容错测试", flow_mode = "standard" }).task

        local calls = 0
        h.set_kernel_handler(function()
            calls = calls + 1
            if calls == 1 then
                return {
                    ok = false,
                    error = Run.error("cli_rate_limited", "429"),
                    error_kind = "cli_rate_limited",
                    retry_after_seconds = 1,
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            return {
                ok = false,
                error = Run.error("cli_transient", "502"),
                error_kind = "cli_transient",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)
        app.workflow:approve_task({ task_id = t._id })
        h.pump()

        -- 第 1 次 429 冷却唤醒后，再经历第 1/2/3 次自动重试 + 第 4 次熔断（共 1 + 4 = 5 次调用）
        assert.are.equal(5, calls)
        local after_ro = h.WStore.get_task("u-ro", t._id)
        assert.are.equal("needs_human", after_ro.status)
        assert.are.equal("step_failed_max_retries", after_ro.blocked_reason)
        assert.are.equal(4, after_ro.step_auto_resume_count)

        -- 2. AgentService:close() 停服排空顺序验证：在途编码任务收到 shutdown_interrupted 绝不自动重跑，转 needs_human(implement_interrupted)
        local Service = require("agent.init")
        local svc = Service:new()
        svc:init()
        local svc_app = svc:_ensure_app({ source = h.fake_endpoint_addr }, { user_id = "u-drain", username = "grace" })
        svc_app.cli_auth_status.codex.authorized = true
        svc_app.cli_auth_status.codex.default_model_id = "gpt-5.4"
        local dp = svc_app.workflow:create_project({
            name = "排空验证",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        svc_app.workflow:approve_proposal_doc({ project_id = dp._id })
        local dt = svc_app.workflow:create_task({ project_id = dp._id, title = "在途编码排空", flow_mode = "fast_track" })
            .task

        local drain_waiter = nil
        h.set_kernel_handler(function(call)
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-dr-1", pod_uid = "uid-dr-1" }))
            drain_waiter = coroutine.running()
            call.run:set_kernel_canceller(function()
                if drain_waiter then
                    local w = drain_waiter
                    drain_waiter = nil
                    require("skynet").wakeup(w)
                end
            end)
            if not call.run.cancelled then require("skynet").wait(drain_waiter) end
            return {
                ok = false,
                error = Run.error("llm_cancelled", "停服排空"),
                error_kind = "cancelled",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        svc_app.workflow:approve_task({ task_id = dt._id })
        h.step_ready()
        -- 触发 AgentService:close() 在协程内等待排空完成
        local close_done = false
        local close_ok = nil
        require("skynet").fork(function()
            close_ok = svc:close()
            close_done = true
        end)
        h.pump()
        assert.is_true(close_done)
        assert.is_true(close_ok)
        local after_dr = h.WStore.get_task("u-drain", dt._id)
        assert.are.equal("needs_human", after_dr.status)
        assert.are.equal("implement_interrupted", after_dr.blocked_reason)
        assert.is_nil(after_dr.active_exec)
        assert.are.equal("shutdown_interrupted", h.WStore.get_run("u-drain", after_dr.current_run_id).status)

        -- 3. 4 来源开机恢复（刚建项目无任务 / 待完提案 / 拆分 awaiting_acceptance 无排队任务 / 删已归档项目）+ 抢先请求零竞态
        local h4 = create_harness(tmp_root)
        -- 来源 A：u-s1 刚建项目挂起 create_workspace（无任何任务）
        h4.WStore.insert_project({
            _id = "wp-s1",
            user_id = "u-s1",
            username = "s1",
            status = "proposal",
            name = "新立项无任务",
            proposal_doc = "",
            cloud_project_id = "project/" .. string.rep("1", 32),
            storage_key = string.rep("1", 32),
            role_bindings = {},
            confirm_before_implement = false,
            planner_session_id = "",
            pending_op = {
                op_id = "op-s1",
                kind = "create_workspace",
                storage_key = string.rep("1", 32),
                cloud_project_id = "project/" .. string.rep("1", 32),
            },
        })
        -- 来源 B：u-s2 待完提案（add_milestone）
        h4.WStore.insert_project({
            _id = "wp-s2",
            user_id = "u-s2",
            username = "s2",
            status = "active",
            name = "提案项目",
            proposal_doc = "",
            cloud_project_id = "project/" .. string.rep("2", 32),
            storage_key = string.rep("2", 32),
            role_bindings = {},
            confirm_before_implement = false,
            planner_session_id = "",
        })
        h4.WStore.insert_proposal({
            _id = "wprop-s2",
            user_id = "u-s2",
            username = "s2",
            project_id = "wp-s2",
            kind = "add_milestone",
            payload = { title = "M1", goal = "首版" },
            status = "pending",
            pending_op = {
                op_id = "op-s2",
                kind = "apply_proposal",
                proposal_kind = "add_milestone",
                target_id = "wm-s2-1",
                payload = { title = "M1", goal = "首版" },
            },
        })
        -- 来源 C：u-s3 拆分 awaiting_acceptance 无排队任务
        h4.WStore.insert_project({
            _id = "wp-s3",
            user_id = "u-s3",
            username = "s3",
            status = "active",
            name = "拆分项目",
            proposal_doc = "",
            cloud_project_id = "project/" .. string.rep("3", 32),
            storage_key = string.rep("3", 32),
            role_bindings = {},
            confirm_before_implement = false,
            planner_session_id = "",
        })
        h4.WStore.upsert_task_once({
            _id = "t-3333333333333333",
            user_id = "u-s3",
            username = "s3",
            project_id = "wp-s3",
            title = "待验收拆分",
            stage = "awaiting_acceptance",
            status = "awaiting_acceptance",
            pending_op = {
                op_id = "op-s3",
                kind = "split",
                workspace_action = "keep",
                sub_tasks = {
                    { id = "t-3333333333333334", title = "子1", flow_mode = "standard", order = 2 },
                    { id = "t-3333333333333335", title = "子2", flow_mode = "standard", order = 3 },
                },
            },
        })
        -- 来源 D：u-s4 删已归档项目
        h4.WStore.insert_project({
            _id = "wp-s4",
            user_id = "u-s4",
            username = "s4",
            status = "archived",
            name = "待删归档项目",
            proposal_doc = "",
            cloud_project_id = "project/" .. string.rep("4", 32),
            storage_key = string.rep("4", 32),
            role_bindings = {},
            confirm_before_implement = false,
            planner_session_id = "",
            pending_op = {
                op_id = "op-s4",
                kind = "delete_project",
                cloud_project_id = "project/" .. string.rep("4", 32),
                storage_key = string.rep("4", 32),
            },
        })

        local code, batch = require("rpc").call_timeout(100, ".database", "scan_workflow_recovery_batch", nil, 100)
        assert.are.equal(error_code.succ, code)
        assert.are.equal(4, #batch.users)

        local Svc4 = require("agent.init")
        local svc4 = Svc4:new()
        svc4:init()
        -- 抢先请求先访问 u-s2（模拟用户在开机分批恢复扫到前打开应用），随后 recover_workflows 扫全量 4 用户！
        local preempt_app = svc4:_run_locked("u-s2", function()
            return svc4:_ensure_app({ source = h4.fake_endpoint_addr }, { user_id = "u-s2", username = "s2" })
        end)
        assert.is_truthy(preempt_app)
        assert.is_true(preempt_app.workflow.recovered)
        local rec4 = svc4:recover_workflows({}, h4.fake_endpoint_addr, batch.users)
        assert.are.equal(4, rec4.recovered)
        assert.are.equal(0, rec4.failed)

        assert.is_nil(h4.WStore.get_project("u-s1", "wp-s1").pending_op)
        assert.are.equal("approved", h4.WStore.get_proposal("u-s2", "wprop-s2").status)
        assert.are.equal(1, #h4.WStore.list_milestones("u-s2", "wp-s2"))
        assert.are.equal("split", h4.WStore.get_task("u-s3", "t-3333333333333333").status)
        assert.is_truthy(h4.WStore.get_task("u-s3", "t-3333333333333334"))
        assert.is_truthy(h4.WStore.get_task("u-s3", "t-3333333333333335"))
        assert.is_nil(h4.WStore.get_project("u-s4", "wp-s4"))
        h4.scope:restore()
    end)

    it("独立审查回归：Persistence.reload 替换对象后规划与步骤会话返回最新重载实例，避免 seq 冲突", function()
        local app = h.make_app("u1", "alice")
        local proj = app.workflow:create_project({ name = "重载测试项目" }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 1. 规划指挥官首次打开并写消息，重建 app 后处于 unloaded，再次打开应返回重载后的最新会话对象而非旧句柄
        local first_open = app.workflow:open_planner_session({ project_id = proj._id })
        assert.are.equal(error_code.succ, first_open.ret)
        local planner = app.sessions[first_open.session_id]
        planner:record("ask", {
            run = "r-plan-1",
            message = "m-a1",
            user_message = "m-u1",
            text = "规划需求",
            time = 1000,
            kernel_type = "native",
            model_id = "gpt-test",
            cloud_project = proj.name,
            project_id = proj.cloud_project_id,
            scope = "workbench",
        })
        planner:record("response", { run = "r-plan-1", text = "收到", calls = {}, items = {} })
        planner:record("finish", { run = "r-plan-1", status = 2, time = 1001, content = "收到" })

        local app2 = h.make_app("u1", "alice")
        assert.is_true(app2.sessions[first_open.session_id].unloaded)
        local reopened = app2.workflow:open_planner_session({ project_id = proj._id })
        assert.are.equal(error_code.succ, reopened.ret)
        assert.are.equal(first_open.session_id, reopened.session_id)
        assert.is_truthy(reopened.chat_session)
        assert.is_true(#(reopened.chat_session.session.messages or {}) >= 2)
        assert.is_falsy(app2.sessions[first_open.session_id].unloaded)

        -- 2. 步骤会话重启后处于 unloaded，打回返工复用 implement 会话应命中重载对象并续接 seq（绝不报 db_write_unconfirmed）
        local t = app2.workflow:create_task({ project_id = proj._id, title = "续跑步骤会话" }).task
        local step_calls = 0
        h.set_kernel_handler(function(call)
            local req = call.req
            local cb = call.cb
            step_calls = step_calls + 1
            if req.output_schema then
                if step_calls == 2 then
                    return {
                        ok = true,
                        text = '{"verdict":"revise","summary":"再补细节","blocking_issues":["缺边界"],"suggestions":[]}',
                        structured_result = {
                            verdict = "revise",
                            summary = "再补细节",
                            blocking_issues = { "缺边界" },
                            suggestions = {},
                        },
                        dispatched_to_remote = true,
                        termination_state = "confirmed_exited",
                    }
                end
                return {
                    ok = true,
                    text = '{"verdict":"approve","summary":"通过","blocking_issues":[],"suggestions":[]}',
                    structured_result = {
                        verdict = "approve",
                        summary = "通过",
                        blocking_issues = {},
                        suggestions = {},
                    },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            if req.mode == "workspace_write" then
                if type(cb.on_instance_meta) == "function" then
                    cb.on_instance_meta({ pod_name = "pod-init", pod_uid = "uid-init" })
                end
                return {
                    ok = true,
                    text = "编码完成",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_destroyed",
                }
            end
            return {
                ok = true,
                text = "方案内容 #" .. tostring(step_calls),
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)

        app2.workflow:approve_task({ project_id = proj._id, task_id = t._id, flow_mode = "standard" })
        h.pump(300)
        local after_t = h.WStore.get_task("u1", t._id)
        assert.is_string(after_t.stage_sessions.draft_plan)
        assert.are.equal("awaiting_acceptance", after_t.status)

        -- 重建 app3（所有历史会话重新 unloaded），模拟打回返工复用 implement 会话
        local app3 = h.make_app("u1", "alice")
        local impl_sess_id = h.WStore.get_task("u1", t._id).stage_sessions.implement
        assert.is_true(app3.sessions[impl_sess_id].unloaded)
        h.set_kernel_handler(function(call)
            if type(call.cb.on_instance_meta) == "function" then
                call.cb.on_instance_meta({ pod_name = "pod-reload", pod_uid = "uid-reload" })
            end
            return {
                ok = true,
                text = "返工完成",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        local rej = app3.workflow:reject_acceptance({ task_id = t._id, note = "补充错误处理" })
        assert.are.equal(error_code.succ, rej.ret)
        h.pump(200)
        local after_rework = h.WStore.get_task("u1", t._id)
        assert.are.equal("awaiting_acceptance", after_rework.status)
        assert.is_falsy(app3.sessions[impl_sess_id].unloaded)
        assert.is_falsy(app3.sessions[impl_sess_id].storage_failed)
    end)

    it("独立审查回归：draft_plan / revise / self_review 在 result_committed 后崩溃可无损推进不卡死", function()
        local app = h.make_app("u1", "alice")
        local proj = app.workflow:create_project({
            name = "只读提交崩溃恢复",
            confirm_before_implement = true,
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 模拟 draft_plan 已提交 run(output_text, result_committed=true)，但尚未落盘 task.plan_content / stage 即崩溃
        local t1 = app.workflow:create_task({ project_id = proj._id, title = "起草后崩溃" }).task
        h.WStore.insert_run({
            _id = "wrun-draft-committed",
            user_id = "u1",
            project_id = proj._id,
            task_id = t1._id,
            stage = "draft_plan",
            round = 1,
            plan_version = 1,
            role = "drafter",
            kernel_type = "native",
            model_id = "gpt-test",
            status = "completed",
            summary = "已完成方案初稿",
            output_text = "# 权威初稿正文",
            result_committed = true,
        })
        h.WStore.update_task_fields("u1", t1._id, {
            stage = "draft_plan",
            status = "running",
            current_run_id = "wrun-draft-committed",
            plan_content = "",
        })

        local called_stages = {}
        h.set_kernel_handler(function(call)
            if call.req.output_schema then
                called_stages[#called_stages + 1] = "review_schema"
                return {
                    ok = true,
                    text = '{"verdict":"approve","summary":"通过","blocking_issues":[],"suggestions":[]}',
                    structured_result = {
                        verdict = "approve",
                        summary = "通过",
                        blocking_issues = {},
                        suggestions = {},
                    },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            called_stages[#called_stages + 1] = "text_stage"
            return {
                ok = true,
                text = "自查结论正文",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)

        local app2 = h.make_app("u1", "alice")
        app2.workflow:ensure_recovered()
        h.pump(300)

        local recovered = h.WStore.get_task("u1", t1._id)
        assert.are.equal("pending_start", recovered.status)
        assert.are.equal("# 权威初稿正文", recovered.plan_content)
        assert.are.equal("自查结论正文", recovered.review_summary)
        -- 绝不重跑 draft_plan：只跑了 review_loop + self_review + final_review 共 3 步
        assert.are.equal(3, #called_stages)
    end)

    it("独立审查回归：批准 split_task 提案直接返回 proto_proposal 且标记 approved", function()
        local app = h.make_app("u1", "alice")
        local proj = app.workflow:create_project({ name = "拆分提案回执" }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)
        local task = app.workflow:create_task({ project_id = proj._id, title = "待拆分任务" }).task

        local prop_res = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = task._id,
            target_task_revision = task.revision,
            kind = "split_task",
            rationale = "粒度过大需拆为两步",
            payload = {
                sub_tasks = {
                    { title = "子任务 A" },
                    { title = "子任务 B" },
                },
            },
        })
        assert.are.equal(error_code.succ, prop_res.ret)

        local approve_res = app.workflow:approve_proposal({ proposal_id = prop_res.proposal._id })
        assert.are.equal(error_code.succ, approve_res.ret)
        assert.is_truthy(approve_res.proto_proposal)
        assert.are.equal(prop_res.proposal._id, approve_res.proto_proposal.id)
        assert.are.equal("approved", approve_res.proto_proposal.status)
        assert.are.equal(2, #(approve_res.sub_task_ids or {}))
    end)

    it("终审回归 P0-1：暂停任务提交变更保持未开工原态，无法借 change_requested 绕过串行施工槽、立项审批或二次确认", function()
        local app = h.make_app("u-p01", "alice")
        local proj = app.workflow:create_project({
            name = "串行施工护栏",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        local tA = app.workflow:create_task({ project_id = proj._id, title = "任务A", flow_mode = "fast_track" }).task
        local tB = app.workflow:create_task({ project_id = proj._id, title = "任务B", flow_mode = "standard" }).task

        local write_tasks = {}
        h.set_kernel_handler(function(call)
            if call.req.mode == "workspace_write" then
                write_tasks[#write_tasks + 1] = call.req.exclusive_lease_key
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-a1", pod_uid = "uid-a1" }))
                return {
                    ok = true,
                    text = "A 编码完成",
                    dispatched_to_remote = true,
                    termination_state =
                    "confirmed_destroyed"
                }
            end
            return { ok = true, text = "plan", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        -- 1. 批准 A 和 B，立刻在 B 尚未开工前将其暂停；A 进入编码并停在 awaiting_acceptance 占用项目施工槽
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tA._id }).ret)
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tB._id }).ret)
        assert.are.equal(error_code.succ, app.workflow:pause_task({ task_id = tB._id }).ret)
        h.pump(200)
        assert.are.equal("awaiting_acceptance", h.WStore.get_task("u-p01", tA._id).status)
        assert.are.equal("paused", h.WStore.get_task("u-p01", tB._id).status)

        -- 2. 正常恢复 B 被项目串行槽拦截
        assert.are.equal(error_code.server_busy, app.workflow:resume_task({ task_id = tB._id }).ret)

        -- 3. 对未开工暂停的 B 提交变更：追加意见但保持 paused，绝不转为 needs_human(change_requested)
        local chg_b = app.workflow:request_task_change({ task_id = tB._id, note = "补充字段校验" })
        assert.are.equal(error_code.succ, chg_b.ret)
        assert.are.equal("paused", chg_b.task.status)
        assert.are.equal(1, #(chg_b.task.change_notes or {}))
        assert.are.equal(error_code.invalid_param,
            app.workflow:recover_needs_human({ task_id = tB._id, action = "continue_implement" }).ret)

        -- 4. 即便存在处于 needs_human 的未开工任务 C，A 占用施工槽期间任何恢复动作均必须返回 server_busy
        local tC = app.workflow:create_task({ project_id = proj._id, title = "任务C", flow_mode = "standard" }).task
        h.WStore.update_task_fields("u-p01", tC._id, {
            stage = "review_loop",
            status = "needs_human",
            blocked_reason = "change_requested",
            plan_content = "# 方案 C",
        })
        assert.are.equal(error_code.server_busy,
            app.workflow:recover_needs_human({ task_id = tC._id, action = "continue_implement" }).ret)
        assert.are.equal(error_code.server_busy,
            app.workflow:recover_needs_human({ task_id = tC._id, action = "redraft" }).ret)
        assert.are.equal(error_code.server_busy,
            app.workflow:recover_needs_human({ task_id = tC._id, action = "approve_plan" }).ret)

        -- 5. 验收 A 释放施工槽后，未进入编码阶段的 C 仍严禁 continue_implement；人工拍板则严格遵守二次确认门禁
        assert.are.equal(error_code.succ, app.workflow:accept_task({ task_id = tA._id }).ret)
        assert.are.equal(error_code.succ,
            app.workflow:update_project({ project_id = proj._id, confirm_before_implement = true }).ret)
        assert.are.equal(error_code.invalid_param,
            app.workflow:recover_needs_human({ task_id = tC._id, action = "continue_implement" }).ret)
        assert.are.equal(error_code.succ,
            app.workflow:recover_needs_human({ task_id = tC._id, action = "approve_plan" }).ret)
        assert.are.equal("pending_start", h.WStore.get_task("u-p01", tC._id).status)
        -- 全程只有 A 派发过 workspace_write，B 与 C 均未越权写工作区
        assert.are.equal(1, #write_tasks)
        assert.is_truthy(write_tasks[1]:find(tA._id, 1, true))

        -- 6. 未批准立项的项目同样拦截 recover_needs_human
        local p_prop = app.workflow:create_project({ name = "未立项项目" }).project
        local tP = app.workflow:create_task({ project_id = p_prop._id, title = "未立项任务" }).task
        h.WStore.update_task_fields("u-p01", tP._id, {
            stage = "draft_plan",
            status = "needs_human",
            blocked_reason = "plan_updated",
        })
        assert.are.equal(error_code.invalid_param,
            app.workflow:recover_needs_human({ task_id = tP._id, action = "redraft" }).ret)
    end)

    it("终审回归 P0-2：终审期间拒绝批准 update_task 提案，且任务版本漂移后旧终审结果绝不放行新需求", function()
        local app = h.make_app("u-p02", "bob")
        local proj = app.workflow:create_project({
            name = "审稿闭环一致",
            confirm_before_implement = false,
            role_bindings = {
                drafter = { kernel_type = "agy", model_id = "gemini-neon" },
                reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                final_reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                developer = { kernel_type = "codex", model_id = "gpt-5.4" },
            },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)
        local t = app.workflow:create_task({
            project_id = proj._id,
            title = "核心功能",
            description = "需求 v1",
            flow_mode = "standard",
        }).task

        local final_waiter = nil
        local write_dispatched = false
        h.set_kernel_handler(function(call)
            if call.req.mode == "workspace_write" then
                write_dispatched = true
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-x", pod_uid = "uid-x" }))
                return {
                    ok = true,
                    text = "written",
                    dispatched_to_remote = true,
                    termination_state =
                    "confirmed_destroyed"
                }
            end
            if call.req.output_schema then
                if call.req.text:find("最终放行审查", 1, true) then
                    final_waiter = coroutine.running()
                    require("skynet").wait(final_waiter)
                end
                return {
                    ok = true,
                    text = "{}",
                    structured_result = {
                        verdict = "approve",
                        summary = "v1 审查通过",
                        blocking_issues = {},
                        suggestions = {},
                    },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            return { ok = true, text = "方案正文 v1", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t._id }).ret)
        h.step_ready(100)
        assert.is_not_nil(final_waiter)

        local running_t = h.WStore.get_task("u-p02", t._id)
        assert.are.equal("final_review", running_t.stage)
        assert.are.equal("running", running_t.status)
        assert.are.equal(1, running_t.plan_version)

        -- 1. 入口防护：运行中批准 update_task 提案必须被拒绝（复用正式编辑状态限制）
        local prop_res = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = t._id,
            target_task_revision = running_t.revision,
            kind = "update_task",
            rationale = "终审期间修改需求",
            payload = { description = "新需求 v2" },
        })
        assert.are.equal(error_code.succ, prop_res.ret)
        local app_prop = app.workflow:approve_proposal({ proposal_id = prop_res.proposal._id })
        assert.are.equal(error_code.server_busy, app_prop.ret)
        assert.are.equal("pending", h.WStore.get_proposal("u-p02", prop_res.proposal._id).status)

        -- 2. 出口防护：即使底层任务在终审返回前已被并发推进到 draft_plan v2，旧终审 approve 仅留痕绝不放行编码！
        local old_run_id = running_t.current_run_id
        h.WStore.update_task_fields("u-p02", t._id, {
            description = "新需求 v2",
            stage = "draft_plan",
            plan_version = 2,
            round = 1,
            current_run_id = "",
        })
        require("skynet").wakeup(final_waiter)
        h.pump(100)

        assert.is_false(write_dispatched)
        local after_t = h.WStore.get_task("u-p02", t._id)
        assert.are.equal("draft_plan", after_t.stage)
        assert.are.equal(2, after_t.plan_version)
        -- 旧终审执行记录仍保留供审计
        local old_run = h.WStore.get_run("u-p02", old_run_id)
        assert.are.equal("completed", old_run.status)
        assert.are.equal("approve", old_run.verdict)
    end)

    it("终审回归 P0-3：终审等待期间开启或关闭 confirm_before_implement，放行时按最新项目配置生效", function()
        local app = h.make_app("u-p03", "carol")
        local proj = app.workflow:create_project({
            name = "动态门禁项目",
            confirm_before_implement = false,
            role_bindings = {
                drafter = { kernel_type = "agy", model_id = "gemini-neon" },
                reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                final_reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                developer = { kernel_type = "codex", model_id = "gpt-5.4" },
            },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 场景 A：初始关闭二次确认，终审期间开启 -> 终审通过后必须停在 pending_start，绝不自动编码
        local t1 = app.workflow:create_task({ project_id = proj._id, title = "中途开门禁", flow_mode = "standard" }).task
        local final_waiter = nil
        local writes = 0
        h.set_kernel_handler(function(call)
            if call.req.mode == "workspace_write" then
                writes = writes + 1
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-p03", pod_uid = "uid-p03" }))
                return {
                    ok = true,
                    text = "coded",
                    dispatched_to_remote = true,
                    termination_state =
                    "confirmed_destroyed"
                }
            end
            if call.req.output_schema then
                if call.req.text:find("最终放行审查", 1, true) then
                    final_waiter = coroutine.running()
                    require("skynet").wait(final_waiter)
                end
                return {
                    ok = true,
                    text = "{}",
                    structured_result = { verdict = "approve", summary = "ok", blocking_issues = {}, suggestions = {} },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            return { ok = true, text = "plan", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t1._id }).ret)
        h.step_ready(100)
        assert.is_not_nil(final_waiter)
        assert.are.equal(error_code.succ,
            app.workflow:update_project({ project_id = proj._id, confirm_before_implement = true }).ret)
        require("skynet").wakeup(final_waiter)
        final_waiter = nil
        h.pump(200)

        assert.are.equal("pending_start", h.WStore.get_task("u-p03", t1._id).status)
        assert.are.equal(0, writes)

        -- 先作废 t1 腾出施工槽，测场景 B：初始开启二次确认，终审期间关闭 -> 终审通过后直接自动编码进 awaiting_acceptance
        assert.are.equal(error_code.succ, app.workflow:drop_task({ task_id = t1._id, workspace_action = "keep" }).ret)
        local t2 = app.workflow:create_task({ project_id = proj._id, title = "中途关门禁", flow_mode = "standard" }).task
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t2._id }).ret)
        h.step_ready(100)
        assert.is_not_nil(final_waiter)
        assert.are.equal(error_code.succ,
            app.workflow:update_project({ project_id = proj._id, confirm_before_implement = false }).ret)
        require("skynet").wakeup(final_waiter)
        h.pump(200)

        assert.are.equal("awaiting_acceptance", h.WStore.get_task("u-p03", t2._id).status)
        assert.are.equal(1, writes)
    end)

    it("终审回归 P1-1：正常编码运行中禁止通过 retry_destroy_active_exec 误毁活跃沙盒", function()
        local app = h.make_app("u-p11", "dave")
        local proj = app.workflow:create_project({
            name = "活跃沙盒保护",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)
        local t = app.workflow:create_task({ project_id = proj._id, title = "运行中任务", flow_mode = "fast_track" }).task

        local dev_waiter = nil
        h.set_kernel_handler(function(call)
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-live-1", pod_uid = "uid-live-1" }))
            dev_waiter = coroutine.running()
            require("skynet").wait(dev_waiter)
            return { ok = true, text = "正常完成", dispatched_to_remote = true, termination_state = "confirmed_destroyed" }
        end)

        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t._id }).ret)
        h.step_ready(100)
        assert.is_not_nil(dev_waiter)

        local live_t = h.WStore.get_task("u-p11", t._id)
        assert.are.equal("running", live_t.status)
        assert.are.equal("running", live_t.active_exec.state)
        assert.is_true(app.workflow.running_tasks[t._id])

        -- 正常执行期间调用核查销毁必须直接返回 server_busy，绝不调用 release_and_confirm 且保留 active_exec
        local destroy_res = app.workflow:retry_destroy_active_exec({ task_id = t._id })
        assert.are.equal(error_code.server_busy, destroy_res.ret)
        assert.are.equal(0, #h.release_confirm_calls)
        assert.are.equal("running", h.WStore.get_task("u-p11", t._id).active_exec.state)

        -- 正常执行结束后平滑进入 awaiting_acceptance
        require("skynet").wakeup(dev_waiter)
        h.pump(100)
        local done_t = h.WStore.get_task("u-p11", t._id)
        assert.are.equal("awaiting_acceptance", done_t.status)
        assert.is_nil(done_t.active_exec)
    end)

    it("终审回归 P1-2：提案审批/拆分/作废中途数据库超时后原地重试幂等收敛，不重复创建记录且中途禁拒绝", function()
        local app = h.make_app("u-p12", "eve")
        local proj = app.workflow:create_project({ name = "原地重试幂等" }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 1. add_task 提案：任务已落库，但清除 proposal.pending_op 时 DB 超时 -> 禁拒绝 -> 原地重试只产生 1 条任务！
        local p_task = app.workflow:create_proposal({
            project_id = proj._id,
            kind = "add_task",
            rationale = "新增一个任务",
            payload = { title = "唯一新增任务", description = "幂等验证" },
        }).proposal

        h.set_db_hook(function(cmd, col)
            if cmd == "clear_field_if" and col == "workflow_proposals" then
                return error_code.call_fail, nil
            end
        end)
        local ok1 = pcall(app.workflow.approve_proposal, app.workflow, { proposal_id = p_task._id })
        assert.is_false(ok1)
        h.set_db_hook(nil)

        local mid_prop = h.WStore.get_proposal("u-p12", p_task._id)
        assert.are.equal("pending", mid_prop.status)
        assert.is_table(mid_prop.pending_op)
        local orig_tid = mid_prop.pending_op.target_id
        assert.is_not_nil(h.WStore.get_task("u-p12", orig_tid))

        -- 存在未完成 pending_op 时禁止拒绝提案
        assert.are.equal(error_code.server_busy, app.workflow:reject_proposal({ proposal_id = p_task._id }).ret)

        -- 不重启直接原地重试批准：复用原 target_id，绝不重复创建第二条任务
        local retry1 = app.workflow:approve_proposal({ proposal_id = p_task._id })
        assert.are.equal(error_code.succ, retry1.ret)
        assert.are.equal("approved", retry1.proposal.status)
        assert.is_nil(h.WStore.get_proposal("u-p12", p_task._id).pending_op)
        local all_tasks = h.WStore.list_tasks("u-p12", proj._id)
        assert.are.equal(1, #all_tasks)
        assert.are.equal(orig_tid, all_tasks[1]._id)

        -- 2. add_milestone 提案：同样原地重试幂等只产生 1 个里程碑
        local p_ms = app.workflow:create_proposal({
            project_id = proj._id,
            kind = "add_milestone",
            rationale = "新增里程碑",
            payload = { title = "M1", goal = "交付首版" },
        }).proposal
        h.set_db_hook(function(cmd, col)
            if cmd == "clear_field_if" and col == "workflow_proposals" then
                return error_code.call_fail, nil
            end
        end)
        local ok_ms = pcall(app.workflow.approve_proposal, app.workflow, { proposal_id = p_ms._id })
        assert.is_false(ok_ms)
        h.set_db_hook(nil)
        assert.are.equal(error_code.succ, app.workflow:approve_proposal({ proposal_id = p_ms._id }).ret)
        assert.are.equal(1, #h.WStore.list_milestones("u-p12", proj._id))

        -- 3. split_task 提案：子任务已落库但清除 task.pending_op 超时 -> 禁拒绝 -> 原地重试不报 revision 过期且只产生 2 条子任务
        local parent_t = all_tasks[1]
        local p_split = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = parent_t._id,
            target_task_revision = parent_t.revision,
            kind = "split_task",
            rationale = "一拆二",
            payload = { sub_tasks = { { title = "子1" }, { title = "子2" } } },
        }).proposal
        h.set_db_hook(function(cmd, col)
            if cmd == "clear_field_if" and col == "workflow_tasks" then
                return error_code.call_fail, nil
            end
        end)
        local ok_sp = pcall(app.workflow.approve_proposal, app.workflow, { proposal_id = p_split._id })
        assert.is_false(ok_sp)
        h.set_db_hook(nil)

        assert.are.equal(error_code.server_busy, app.workflow:reject_proposal({ proposal_id = p_split._id }).ret)
        assert.are.equal(error_code.server_busy,
            app.workflow:drop_task({ task_id = parent_t._id, workspace_action = "keep" }).ret)

        local retry_sp = app.workflow:approve_proposal({ proposal_id = p_split._id })
        assert.are.equal(error_code.succ, retry_sp.ret)
        assert.are.equal("split", retry_sp.task.status)
        assert.are.equal("approved", retry_sp.proposal.status)
        assert.are.equal(2, #(retry_sp.sub_task_ids or {}))
        -- 项目中只有 1 条已拆分父任务 + 2 条子任务 = 3 条，无任何重复子任务
        assert.are.equal(3, #h.WStore.list_tasks("u-p12", proj._id))

        -- 4. drop_task 中途超时：原地重试恢复完成，且中途不允许改调 split_task 覆写 pending_op
        local sub1_id = retry_sp.sub_task_ids[1]
        h.set_db_hook(function(cmd, col)
            if cmd == "clear_field_if" and col == "workflow_tasks" then
                return error_code.call_fail, nil
            end
        end)
        local ok_dr = pcall(app.workflow.drop_task, app.workflow, { task_id = sub1_id, workspace_action = "keep" })
        assert.is_false(ok_dr)
        h.set_db_hook(nil)

        assert.are.equal(error_code.server_busy, app.workflow:split_task({
            task_id = sub1_id,
            sub_tasks = { { title = "x1" }, { title = "x2" } },
        }).ret)
        local retry_dr = app.workflow:drop_task({ task_id = sub1_id, workspace_action = "keep" })
        assert.are.equal(error_code.succ, retry_dr.ret)
        assert.are.equal("dropped", retry_dr.task.status)
        assert.is_nil(h.WStore.get_task("u-p12", sub1_id).pending_op)
    end)

    it("终审回归 P1-3：互审第 3 轮（达上限）已提交 revise 后崩溃重启，直接转 needs_human(review_max_rounds) 绝不跑第 4 轮", function()
        local app = h.make_app("u-p13", "frank")
        local proj = app.workflow:create_project({ name = "互审上限恢复" }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)
        local t = app.workflow:create_task({ project_id = proj._id, title = "互审卡上限" }).task

        h.WStore.insert_run({
            _id = "wrun-r3-revise",
            user_id = "u-p13",
            project_id = proj._id,
            task_id = t._id,
            stage = "review_loop",
            round = 3,
            plan_version = 1,
            role = "reviewer",
            kernel_type = "codex",
            model_id = "gpt-5.4",
            status = "completed",
            verdict = "revise",
            summary = "第 3 轮仍有阻断项",
            blocking_issues = { "缺少异常处理" },
            result_committed = true,
        })
        h.WStore.update_task_fields("u-p13", t._id, {
            stage = "review_loop",
            round = 3,
            plan_version = 1,
            status = "running",
            plan_content = "# 方案正文",
            current_run_id = "wrun-r3-revise",
        })

        local extra_calls = 0
        h.set_kernel_handler(function()
            extra_calls = extra_calls + 1
            return {
                ok = true,
                text = "should not run",
                dispatched_to_remote = true,
                termination_state =
                "confirmed_exited"
            }
        end)

        local app2 = h.make_app("u-p13", "frank")
        app2.workflow:ensure_recovered()
        h.pump(200)

        assert.are.equal(0, extra_calls)
        local recovered = h.WStore.get_task("u-p13", t._id)
        assert.are.equal("needs_human", recovered.status)
        assert.are.equal("review_max_rounds", recovered.blocked_reason)
        assert.are.equal(3, recovered.round)
    end)

    it("终审二轮回归 P0-1：作废与拆分 pending_op 原地重试严格核对策略、预期快照、提案来源与子任务内容", function()
        local app = h.make_app("u-r2-p01", "alice")
        local proj = app.workflow:create_project({
            name = "重试意图核对",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        local tree_base = string.rep("1", 40)
        local tree_dirty = string.rep("2", 40)
        local tree_other = string.rep("3", 40)
        h.git_mock.current_tree = tree_base

        local rollback_count = 0
        h.git_mock.rollback_handler = function(_project_root, _repo_dir, _cp_id, opts)
            if opts.expected_tree_id ~= h.git_mock.current_tree then
                return { ok = false, stale = true, error = "stale" }
            end
            rollback_count = rollback_count + 1
            h.git_mock.current_tree = tree_base
            return { ok = true }
        end

        -- 1. drop_task：rollback 写 pending_op 成功但回执/回读均超时 -> 改选 keep 或换快照必须拒绝且零回滚 -> 按原 rollback 重试才回滚
        local tA = app.workflow:create_task({ project_id = proj._id, title = "作废意图校验", flow_mode = "fast_track" }).task
        local pause_waiter = nil
        h.set_kernel_handler(function(call)
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-r2-a", pod_uid = "uid-r2-a" }))
            h.git_mock.current_tree = tree_dirty
            pause_waiter = coroutine.running()
            call.run:set_kernel_canceller(function()
                if pause_waiter then
                    local w = pause_waiter
                    pause_waiter = nil
                    require("skynet").wakeup(w)
                end
            end)
            if not call.run.cancelled then require("skynet").wait(pause_waiter) end
            return {
                ok = false,
                error = Run.error("llm_cancelled", "暂停"),
                error_kind = "cancelled",
                dispatched_to_remote = true,
                termination_state = "confirmed_destroyed",
            }
        end)
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tA._id }).ret)
        h.step_ready(100)
        assert.are.equal(error_code.succ, h.run_co(function()
            return app.workflow:pause_task({ task_id = tA._id })
        end).ret)

        -- 模拟首次 rollback 成功将 pending_op 写入 DB，但 RPC 回执与随后的回读全部超时，客户端收到失败
        local committed_drop_op = false
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields" and type(a2) == "table" and type(a2.pending_op) == "table" then
                if not committed_drop_op then
                    committed_drop_op = true
                    h.db_dispatch(cmd, col, a1, a2, a3)
                end
                return error_code.call_fail, nil
            end
            if committed_drop_op and col == "workflow_tasks" and cmd == "find_one" then
                return error_code.call_fail, nil
            end
        end)
        local ok_first_drop = pcall(app.workflow.drop_task, app.workflow, {
            task_id = tA._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
        })
        assert.is_false(ok_first_drop)
        h.set_db_hook(nil)
        assert.are.equal(0, rollback_count)
        assert.are.equal("rollback", h.WStore.get_task("u-r2-p01", tA._id).pending_op.workspace_action)

        -- 用户重新打开确认框改选 keep：必须拒绝，绝不能执行旧回滚！
        local keep_res = app.workflow:drop_task({
            task_id = tA._id,
            workspace_action = "keep",
        })
        assert.are.equal(error_code.server_busy, keep_res.ret)
        assert.are.equal(0, rollback_count)
        assert.are.equal(tree_dirty, h.git_mock.current_tree)
        assert.are.equal("paused", h.WStore.get_task("u-r2-p01", tA._id).status)

        -- 换一个不同的 expected_tree_id 同样必须拒绝！
        local bad_tree_res = app.workflow:drop_task({
            task_id = tA._id,
            workspace_action = "rollback",
            expected_tree_id = tree_other,
        })
        assert.are.equal(error_code.server_busy, bad_tree_res.ret)
        assert.are.equal(0, rollback_count)

        -- 按原 rollback + 原 expected_tree_id 重试：幂等恢复成功
        local exact_drop = app.workflow:drop_task({
            task_id = tA._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
        })
        assert.are.equal(error_code.succ, exact_drop.ret)
        assert.are.equal(1, rollback_count)
        assert.are.equal(tree_base, h.git_mock.current_tree)
        assert.are.equal("dropped", exact_drop.task.status)

        -- 2. split_task：旧拆分内容写 pending_op 后超时 -> 改选 keep / 改子任务内容 / 换入口均拒绝 -> 原内容重试成功
        local tB = app.workflow:create_task({ project_id = proj._id, title = "拆分意图校验", flow_mode = "fast_track" }).task
        h.git_mock.current_tree = tree_base
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tB._id }).ret)
        h.step_ready(100)
        assert.are.equal(error_code.succ, h.run_co(function()
            return app.workflow:pause_task({ task_id = tB._id })
        end).ret)

        local tb_paused = h.WStore.get_task("u-r2-p01", tB._id)
        local prop_split = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = tB._id,
            target_task_revision = tb_paused.revision,
            kind = "split_task",
            rationale = "按模块拆分",
            payload = { sub_tasks = { { title = "旧子任务1" }, { title = "旧子任务2" } } },
        }).proposal

        local committed_split_op = false
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields" and type(a2) == "table" and type(a2.pending_op) == "table" then
                if not committed_split_op then
                    committed_split_op = true
                    h.db_dispatch(cmd, col, a1, a2, a3)
                end
                return error_code.call_fail, nil
            end
            if committed_split_op and col == "workflow_tasks" and cmd == "find_one" then
                return error_code.call_fail, nil
            end
        end)
        local ok_first_split = pcall(app.workflow.approve_proposal, app.workflow, {
            proposal_id = prop_split._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
        })
        assert.is_false(ok_first_split)
        h.set_db_hook(nil)
        assert.are.equal(1, rollback_count)

        -- 改选 keep 拒绝
        assert.are.equal(error_code.server_busy, app.workflow:approve_proposal({
            proposal_id = prop_split._id,
            workspace_action = "keep",
        }).ret)
        -- 改为手工拆分（缺少原 source_proposal_id）拒绝
        assert.are.equal(error_code.server_busy, app.workflow:split_task({
            task_id = tB._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
            sub_tasks = { { title = "旧子任务1" }, { title = "旧子任务2" } },
        }).ret)
        -- 改用新子任务内容（即便传入相同 source_proposal_id 与 rollback）拒绝
        assert.are.equal(error_code.server_busy, app.workflow:split_task({
            task_id = tB._id,
            source_proposal_id = prop_split._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
            sub_tasks = { { title = "新子任务1" }, { title = "新子任务2" } },
        }).ret)
        assert.are.equal(1, rollback_count)

        -- 按原提案 + 原 rollback + 原快照重试：恢复成功并生成原确定性子任务
        local exact_split = app.workflow:approve_proposal({
            proposal_id = prop_split._id,
            workspace_action = "rollback",
            expected_tree_id = tree_dirty,
        })
        assert.are.equal(error_code.succ, exact_split.ret)
        assert.are.equal(2, rollback_count)
        assert.are.equal("split", exact_split.task.status)
        assert.are.equal("approved", exact_split.proposal.status)
        assert.are.equal(2, #(exact_split.sub_task_ids or {}))
        assert.are.equal("旧子任务1", h.WStore.get_task("u-r2-p01", exact_split.sub_task_ids[1]).title)
        assert.are.equal("旧子任务2", h.WStore.get_task("u-r2-p01", exact_split.sub_task_ids[2]).title)
    end)

    it("终审二轮回归 P1-1：编辑未开工暂停任务（手工与提案）保持 paused 不抢占施工槽，避免同项目双任务互锁", function()
        local app = h.make_app("u-r2-p11", "bob")
        local proj = app.workflow:create_project({
            name = "防互锁项目",
            confirm_before_implement = true,
            role_bindings = {
                drafter = { kernel_type = "agy", model_id = "gemini-neon" },
                reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                final_reviewer = { kernel_type = "codex", model_id = "gpt-5.4" },
                developer = { kernel_type = "codex", model_id = "gpt-5.4" },
            },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        local tB = app.workflow:create_task({ project_id = proj._id, title = "任务B", flow_mode = "standard" }).task
        local tA = app.workflow:create_task({ project_id = proj._id, title = "任务A", flow_mode = "fast_track" }).task

        h.set_kernel_handler(function(call)
            if call.req.mode == "workspace_write" then
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-r2-p11", pod_uid = "uid-r2-p11" }))
                return {
                    ok = true,
                    text = "coded",
                    dispatched_to_remote = true,
                    termination_state =
                    "confirmed_destroyed"
                }
            end
            if call.req.output_schema then
                return {
                    ok = true,
                    text = "{}",
                    structured_result = { verdict = "approve", summary = "ok", blocking_issues = {}, suggestions = {} },
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            return { ok = true, text = "初版方案", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        -- 1. B 跑到 pending_start（未开工、无 base_checkpoint_id），A 排队；暂停 B 后 A 自动推到 pending_start
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tB._id }).ret)
        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = tA._id }).ret)
        h.pump(200)
        assert.are.equal("pending_start", h.WStore.get_task("u-r2-p11", tB._id).status)

        assert.are.equal(error_code.succ, app.workflow:pause_task({ task_id = tB._id }).ret)
        h.pump(200)
        assert.are.equal("paused", h.WStore.get_task("u-r2-p11", tB._id).status)
        assert.are.equal("pending_start", h.WStore.get_task("u-r2-p11", tA._id).status)

        -- 2. 手工编辑未开工暂停的 B 的方案：保持 paused 不抢占施工槽，方案升版并回退至 review_loop
        local upd_b = app.workflow:update_task({ task_id = tB._id, plan_content = "# 修订后的方案 v2" })
        assert.are.equal(error_code.succ, upd_b.ret)
        assert.are.equal("paused", upd_b.task.status)
        assert.are.equal("review_loop", upd_b.task.stage)
        assert.are.equal(2, upd_b.task.plan_version)

        -- 3. 审批 update_task 提案修改 B 的需求：同样保持 paused 不抢占施工槽，回退至 draft_plan v3
        local prop_upd = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = tB._id,
            target_task_revision = upd_b.task.revision,
            kind = "update_task",
            rationale = "同步补充需求",
            payload = { description = "新需求说明 v3" },
        }).proposal
        assert.are.equal(error_code.succ, app.workflow:approve_proposal({ proposal_id = prop_upd._id }).ret)
        local b_after_prop = h.WStore.get_task("u-r2-p11", tB._id)
        assert.are.equal("paused", b_after_prop.status)
        assert.are.equal("draft_plan", b_after_prop.stage)
        assert.are.equal(3, b_after_prop.plan_version)

        -- 4. A 确认开工与验收完全不被 B 互锁阻断！
        assert.are.equal(error_code.succ, app.workflow:confirm_start_implement({ task_id = tA._id }).ret)
        h.pump(200)
        assert.are.equal("awaiting_acceptance", h.WStore.get_task("u-r2-p11", tA._id).status)
        assert.are.equal(error_code.succ, app.workflow:accept_task({ task_id = tA._id }).ret)
        assert.are.equal("done", h.WStore.get_task("u-r2-p11", tA._id).status)

        -- 5. A 释放施工槽后，恢复 B 正常重跑新方案流程直至 pending_start
        assert.are.equal(error_code.succ, app.workflow:resume_task({ task_id = tB._id }).ret)
        h.pump(200)
        local b_resumed = h.WStore.get_task("u-r2-p11", tB._id)
        assert.are.equal("pending_start", b_resumed.status)
        assert.are.equal(3, b_resumed.plan_version)
    end)

    it("终审二轮回归 P1-2：开机恢复期间 pending_op 暂缓自动拉单，新启动任务绝不被恢复扫描误判为崩溃遗留", function()
        local app = h.make_app("u-r2-p12", "carol")
        local proj = app.workflow:create_project({
            name = "恢复时序护栏",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        local tOld = app.workflow:create_task({ project_id = proj._id, title = "待恢复作废任务", flow_mode = "fast_track" })
            .task
        local tNew = app.workflow:create_task({ project_id = proj._id, title = "紧随其后的新任务", flow_mode = "fast_track" })
            .task

        -- 构造重启前现场：tOld 带未完成的 drop pending_op，tNew 处于 queued
        h.WStore.update_task_fields("u-r2-p12", tOld._id, {
            status = "paused",
            pending_op = {
                op_id = "op-boot-drop-1",
                kind = "drop",
                workspace_action = "keep",
            },
        })
        h.WStore.update_task_fields("u-r2-p12", tNew._id, {
            status = "queued",
        })

        local write_waiter = nil
        local write_dispatched = 0
        h.set_kernel_handler(function(call)
            write_dispatched = write_dispatched + 1
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-new-boot", pod_uid = "uid-new-boot" }))
            write_waiter = coroutine.running()
            require("skynet").wait(write_waiter)
            return { ok = true, text = "新任务正常完成", dispatched_to_remote = true, termination_state = "confirmed_destroyed" }
        end)

        -- 模拟重启后的新 app 实例执行 ensure_recovered；在步骤 2 扫描前主动推进就绪队列，验证即使发生协程交错也不会把新任务误判为崩溃遗留！
        local app2 = h.make_app("u-r2-p12", "carol")
        local stepped_before_scan = false
        h.set_db_hook(function(cmd, col, filter)
            if not stepped_before_scan and cmd == "find" and col == "workflow_tasks"
                and type(filter) == "table" and type(filter.active_exec) == "table" then
                stepped_before_scan = true
                h.step_ready(50)
            end
        end)
        app2.workflow:ensure_recovered()
        h.set_db_hook(nil)
        h.step_ready(100)

        -- tOld 已恢复为 dropped，tNew 已在恢复扫描完成后才被拉起且保持正常 running（绝非 remote_stop_unconfirmed！）
        assert.is_true(stepped_before_scan)
        assert.are.equal("dropped", h.WStore.get_task("u-r2-p12", tOld._id).status)
        assert.are.equal(1, write_dispatched)
        assert.is_not_nil(write_waiter)
        local live_new = h.WStore.get_task("u-r2-p12", tNew._id)
        assert.are.equal("running", live_new.status)
        assert.are.equal("", live_new.blocked_reason)
        assert.are.equal("running", live_new.active_exec.state)
        assert.is_true(app2.workflow.running_tasks[tNew._id])
        -- 二层防线：即便再次针对当前进程已持有的活跃任务触发 _recover_task_state，也必须直接跳过！
        app2.workflow:_recover_task_state(live_new)
        assert.are.equal("running", h.WStore.get_task("u-r2-p12", tNew._id).status)

        -- 放行编码完成后，新任务正常进入 awaiting_acceptance
        require("skynet").wakeup(write_waiter)
        h.pump(100)
        local done_new = h.WStore.get_task("u-r2-p12", tNew._id)
        assert.are.equal("awaiting_acceptance", done_new.status)
        assert.is_nil(done_new.active_exec)
    end)

    it("终审二轮回归 P1-3：CAS 首次写入成功但回执丢失时回读确认继续推进不卡死，且明确冲突与已派发编码严禁误放行", function()
        local app = h.make_app("u-r2-p13", "dave")
        local proj = app.workflow:create_project({
            name = "CAS回执容错",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 1. 首次 CAS 写入成功落盘（stage=implement, status=running）但 RPC 回执超时：回读确认后必须继续启动编码协程，绝不永久停在 running！
        local t1 = app.workflow:create_task({ project_id = proj._id, title = "回执丢失续推", flow_mode = "fast_track" }).task
        local write_count = 0
        h.set_kernel_handler(function(call)
            write_count = write_count + 1
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-cas-1", pod_uid = "uid-cas-1" }))
            return { ok = true, text = "编码落地", dispatched_to_remote = true, termination_state = "confirmed_destroyed" }
        end)

        local lost_once = false
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if not lost_once and col == "workflow_tasks" and cmd == "update_fields"
                and type(a2) == "table" and a2.stage == "implement" and a2.status == "running" then
                lost_once = true
                -- 真实提交到内存库，但模拟回执超时丢失！
                h.db_dispatch(cmd, col, a1, a2, a3)
                return error_code.call_fail, nil
            end
        end)

        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t1._id }).ret)
        h.pump(200)
        h.set_db_hook(nil)

        assert.is_true(lost_once)
        assert.are.equal(1, write_count)
        local t1_done = h.WStore.get_task("u-r2-p13", t1._id)
        assert.are.equal("awaiting_acceptance", t1_done.status)

        -- 2. 回执丢失期间被并发改写为其他状态（如 paused）：回读必须明确识别为 conflict，绝不误确认！
        local t2 = app.workflow:create_task({ project_id = proj._id, title = "并发冲突拒绝", flow_mode = "fast_track" }).task
        local t2_rev = t2.revision
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields" and a1 and a1._id == t2._id then
                -- 模拟另一请求先提交了 paused 且递增了 revision
                h.db_dispatch("update_fields", "workflow_tasks", { _id = t2._id, user_id = "u-r2-p13" }, {
                    status = "paused",
                    revision = t2_rev + 1,
                })
                return error_code.call_fail, nil
            end
        end)
        local ok_conflict, _, conflict_reason = h.WStore.update_task_cas("u-r2-p13", t2._id, t2_rev, {
            stage = "implement",
            status = "running",
            implement_dispatched = false,
            current_run_id = "",
        })
        h.set_db_hook(nil)
        assert.is_false(ok_conflict)
        assert.are.equal("conflict", conflict_reason)

        -- 3. 已派发编码的任务（implement_dispatched=true）在回执丢失时严禁误确认为新开工！
        local t3 = app.workflow:create_task({ project_id = proj._id, title = "已派发禁重跑", flow_mode = "fast_track" }).task
        local t3_rev = t3.revision
        h.set_db_hook(function(cmd, col, a1)
            if col == "workflow_tasks" and cmd == "update_fields" and a1 and a1._id == t3._id then
                h.db_dispatch("update_fields", "workflow_tasks", { _id = t3._id, user_id = "u-r2-p13" }, {
                    stage = "implement",
                    status = "running",
                    implement_dispatched = true,
                    current_run_id = "wrun-already-dispatched",
                    revision = t3_rev + 1,
                })
                return error_code.call_fail, nil
            end
        end)
        local ok_dispatched, _, disp_reason = h.WStore.update_task_cas("u-r2-p13", t3._id, t3_rev, {
            stage = "implement",
            status = "running",
            implement_dispatched = false,
            current_run_id = "",
        })
        h.set_db_hook(nil)
        assert.is_false(ok_dispatched)
        assert.are.equal("conflict", disp_reason)
    end)

    it("终审三轮回归 P1：Git 回滚落地后 DB 终态超时，重开预览凭目标基准树收尾零重复回滚，且未回滚前严禁凭基准树重触发回滚", function()
        local app = h.make_app("u-r3-p1", "alice")
        local proj = app.workflow:create_project({
            name = "双树终态收尾",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        local tree_a = string.rep("a", 40)
        local tree_b = string.rep("b", 40)
        local tree_c = string.rep("c", 40)
        local rollback_calls = 0
        h.git_mock.rollback_handler = function(_project_root, _repo_dir, _cp_id, opts)
            if opts.expected_tree_id ~= h.git_mock.current_tree then
                return { ok = false, stale = true, error = "stale" }
            end
            rollback_calls = rollback_calls + 1
            h.git_mock.current_tree = tree_a
            return { ok = true }
        end

        local function make_paused_dirty_task(title)
            h.git_mock.current_tree = tree_a
            local task = app.workflow:create_task({
                project_id = proj._id,
                title = title,
                flow_mode = "fast_track",
            }).task
            local waiter = nil
            h.set_kernel_handler(function(call)
                assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-" .. task._id, pod_uid = "uid-" .. task._id }))
                h.git_mock.current_tree = tree_b
                waiter = coroutine.running()
                call.run:set_kernel_canceller(function()
                    if waiter then
                        local w = waiter
                        waiter = nil
                        require("skynet").wakeup(w)
                    end
                end)
                if not call.run.cancelled then require("skynet").wait(waiter) end
                return {
                    ok = false,
                    error = Run.error("llm_cancelled", "暂停"),
                    error_kind = "cancelled",
                    dispatched_to_remote = true,
                    termination_state = "confirmed_destroyed",
                }
            end)
            assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = task._id }).ret)
            h.step_ready(100)
            assert.are.equal(error_code.succ, h.run_co(function()
                return app.workflow:pause_task({ task_id = task._id })
            end).ret)
            return task
        end

        -- 1. drop_task：Git 回滚成功将工作区变回 A，但 DB 终态写入（clear_field_if）超时
        local tDrop = make_paused_dirty_task("作废双树收尾")
        h.set_db_hook(function(cmd, col)
            if col == "workflow_tasks" and cmd == "clear_field_if" then
                return error_code.call_fail, nil
            end
        end)
        local ok_d1 = pcall(app.workflow.drop_task, app.workflow, {
            task_id = tDrop._id,
            workspace_action = "rollback",
            expected_tree_id = tree_b,
        })
        assert.is_false(ok_d1)
        h.set_db_hook(nil)
        assert.are.equal(1, rollback_calls)
        assert.are.equal(tree_a, h.git_mock.current_tree)
        assert.is_table(h.WStore.get_task("u-r3-p1", tDrop._id).pending_op)

        -- 改选 keep 或传入无关树 C 均继续严格拒绝
        assert.are.equal(error_code.server_busy, app.workflow:drop_task({
            task_id = tDrop._id,
            workspace_action = "keep",
        }).ret)
        assert.are.equal(error_code.server_busy, app.workflow:drop_task({
            task_id = tDrop._id,
            workspace_action = "rollback",
            expected_tree_id = tree_c,
        }).ret)

        -- 重开确认框重新预览得到当前树 A，提交 rollback + expected_tree_id=A：仅完成 DB 收尾，绝不重复触发 Git 回滚！
        local fin_drop = app.workflow:drop_task({
            task_id = tDrop._id,
            workspace_action = "rollback",
            expected_tree_id = tree_a,
        })
        assert.are.equal(error_code.succ, fin_drop.ret)
        assert.are.equal(1, rollback_calls)
        assert.are.equal("dropped", fin_drop.task.status)
        assert.is_nil(h.WStore.get_task("u-r3-p1", tDrop._id).pending_op)

        -- 2. split_task 提案：同样 Git 回滚变回 A 后 DB 终态超时 -> 凭预览树 A 完成收尾且无重复回滚、无重复子任务
        local tSplit = make_paused_dirty_task("拆分双树收尾")
        local ts_paused = h.WStore.get_task("u-r3-p1", tSplit._id)
        local prop_sp = app.workflow:create_proposal({
            project_id = proj._id,
            source_task_id = tSplit._id,
            target_task_revision = ts_paused.revision,
            kind = "split_task",
            rationale = "拆分收尾验证",
            payload = { sub_tasks = { { title = "收尾子1" }, { title = "收尾子2" } } },
        }).proposal

        h.set_db_hook(function(cmd, col)
            if col == "workflow_tasks" and cmd == "clear_field_if" then
                return error_code.call_fail, nil
            end
        end)
        local ok_s1 = pcall(app.workflow.approve_proposal, app.workflow, {
            proposal_id = prop_sp._id,
            workspace_action = "rollback",
            expected_tree_id = tree_b,
        })
        assert.is_false(ok_s1)
        h.set_db_hook(nil)
        assert.are.equal(2, rollback_calls)
        assert.are.equal(tree_a, h.git_mock.current_tree)

        local fin_split = app.workflow:approve_proposal({
            proposal_id = prop_sp._id,
            workspace_action = "rollback",
            expected_tree_id = tree_a,
        })
        assert.are.equal(error_code.succ, fin_split.ret)
        assert.are.equal(2, rollback_calls)
        assert.are.equal("split", fin_split.task.status)
        assert.are.equal("approved", fin_split.proposal.status)
        assert.are.equal(2, #(fin_split.sub_task_ids or {}))

        -- 3. 严禁重新授权回滚防线：pending_op 已保存 (B -> A) 但磁盘仍为 B（尚未回滚），传入 expected_tree_id=A 必须拒绝且零回滚！
        local tGuard = make_paused_dirty_task("禁止基准树重授权回滚")
        local committed_only = false
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields" and type(a2) == "table" and type(a2.pending_op) == "table" then
                if not committed_only then
                    committed_only = true
                    h.db_dispatch(cmd, col, a1, a2, a3)
                end
                return error_code.call_fail, nil
            end
            if committed_only and col == "workflow_tasks" and cmd == "find_one" then
                return error_code.call_fail, nil
            end
        end)
        local ok_g1 = pcall(app.workflow.drop_task, app.workflow, {
            task_id = tGuard._id,
            workspace_action = "rollback",
            expected_tree_id = tree_b,
        })
        assert.is_false(ok_g1)
        h.set_db_hook(nil)
        assert.are.equal(2, rollback_calls)
        assert.are.equal(tree_b, h.git_mock.current_tree)

        -- 磁盘还是 B 时传基准树 A 绝不能触发回滚，且保留 pending_op 以便刷新后用 B 恢复
        local bad_fin = app.workflow:drop_task({
            task_id = tGuard._id,
            workspace_action = "rollback",
            expected_tree_id = tree_a,
        })
        assert.are_not.equal(error_code.succ, bad_fin.ret)
        assert.are.equal(2, rollback_calls)
        assert.are.equal(tree_b, h.git_mock.current_tree)
        assert.is_table(h.WStore.get_task("u-r3-p1", tGuard._id).pending_op)
    end)

    it("终审三轮回归（CAS 延迟落盘边界）：首次写超时且回读仍见旧版，随后延迟落盘致补发返回 matched=0 时仍能回读确认并续推", function()
        local app = h.make_app("u-r3-cas", "bob")
        local proj = app.workflow:create_project({
            name = "CAS延迟落盘",
            confirm_before_implement = false,
            role_bindings = { developer = { kernel_type = "codex", model_id = "gpt-5.4" } },
        }).project
        assert.are.equal(error_code.succ, app.workflow:approve_proposal_doc({ project_id = proj._id }).ret)

        -- 1. update_task_cas：首次超时(未落盘) -> 首次回读见旧 rev -> 首次延迟落盘 -> 补发匹配 0 -> 二次回读确认 -> 正常启动编码！
        local t1 = app.workflow:create_task({ project_id = proj._id, title = "延迟落盘续推", flow_mode = "fast_track" }).task
        local write_count = 0
        h.set_kernel_handler(function(call)
            write_count = write_count + 1
            assert.is_true(call.cb.on_instance_meta({ pod_name = "pod-delay-1", pod_uid = "uid-delay-1" }))
            return { ok = true, text = "ok", dispatched_to_remote = true, termination_state = "confirmed_destroyed" }
        end)

        local delayed_write = nil
        local attempts = 0
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields"
                and type(a2) == "table" and a2.stage == "implement" and a2.status == "running" then
                attempts = attempts + 1
                if attempts == 1 then
                    -- 首次超时且暂未落盘，保存延迟写闭包
                    delayed_write = function() h.db_dispatch(cmd, col, a1, a2, a3) end
                    return error_code.call_fail, nil
                elseif attempts == 2 and delayed_write then
                    -- 在补发到达前，首次写入完成延迟落盘 -> 补发执行后匹配 0
                    local fn = delayed_write
                    delayed_write = nil
                    fn()
                    return error_code.succ, h.db_dispatch(cmd, col, a1, a2, a3)
                end
            end
        end)

        assert.are.equal(error_code.succ, app.workflow:approve_task({ task_id = t1._id }).ret)
        h.pump(200)
        h.set_db_hook(nil)

        assert.are.equal(2, attempts)
        assert.are.equal(1, write_count)
        assert.are.equal("awaiting_acceptance", h.WStore.get_task("u-r3-cas", t1._id).status)

        -- 2. set_task_active_exec_if_absent：同样延迟落盘致补发返回 matched=0 时仍正确返回 true
        local t2 = app.workflow:create_task({ project_id = proj._id, title = "执行锁延迟落盘", flow_mode = "fast_track" }).task
        local exec_delayed = nil
        local exec_attempts = 0
        h.set_db_hook(function(cmd, col, a1, a2, a3)
            if col == "workflow_tasks" and cmd == "update_fields" and a1 and a1._id == t2._id
                and type(a2) == "table" and type(a2.active_exec) == "table" then
                exec_attempts = exec_attempts + 1
                if exec_attempts == 1 then
                    exec_delayed = function() h.db_dispatch(cmd, col, a1, a2, a3) end
                    return error_code.call_fail, nil
                elseif exec_attempts == 2 and exec_delayed then
                    local fn = exec_delayed
                    exec_delayed = nil
                    fn()
                    return error_code.succ, h.db_dispatch(cmd, col, a1, a2, a3)
                end
            end
        end)
        local ok_exec = h.WStore.set_task_active_exec_if_absent("u-r3-cas", t2._id, {
            exec_id = "wexec-delay-1",
            state = "starting",
            template_name = "codex-rw",
            lease_key = "workflow:" .. proj._id .. ":" .. t2._id,
        }, { implement_dispatched = true })
        h.set_db_hook(nil)
        assert.are.equal(2, exec_attempts)
        assert.is_true(ok_exec)
        assert.are.equal("wexec-delay-1", h.WStore.get_task("u-r3-cas", t2._id).active_exec.exec_id)
    end)
end)
