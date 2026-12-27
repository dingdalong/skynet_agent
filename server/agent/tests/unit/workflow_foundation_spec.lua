local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local error_code = require("error_code")

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do out[k] = deep_copy(val) end
    return out
end

local function get_dot(doc, path)
    local cur = doc
    for seg in path:gmatch("[^.]+") do
        if type(cur) ~= "table" then return nil end
        cur = cur[seg]
    end
    return cur
end

local function set_dot(doc, path, val)
    local parts = {}
    for seg in path:gmatch("[^.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        local k = parts[i]
        if type(cur[k]) ~= "table" then cur[k] = {} end
        cur = cur[k]
    end
    cur[parts[#parts]] = deep_copy(val)
end

local function unset_dot(doc, path)
    local parts = {}
    for seg in path:gmatch("[^.]+") do parts[#parts + 1] = seg end
    local cur = doc
    for i = 1, #parts - 1 do
        local k = parts[i]
        if type(cur[k]) ~= "table" then return end
        cur = cur[k]
    end
    cur[parts[#parts]] = nil
end

local function matches_filter(doc, filter)
    for k, cond in pairs(filter or {}) do
        local val = get_dot(doc, k)
        if type(cond) == "table" then
            if cond["$exists"] ~= nil then
                if (val ~= nil) ~= cond["$exists"] then return false end
            elseif type(cond["$in"]) == "table" then
                local hit = false
                for _, item in ipairs(cond["$in"]) do
                    if val == item then
                        hit = true; break
                    end
                end
                if not hit then return false end
            elseif cond["$gt"] ~= nil then
                if not (type(val) == type(cond["$gt"]) and val > cond["$gt"]) then return false end
            elseif cond["$gte"] ~= nil or cond["$lte"] ~= nil then
                if type(val) ~= "number" then return false end
                if cond["$gte"] ~= nil and val < cond["$gte"] then return false end
                if cond["$lte"] ~= nil and val > cond["$lte"] then return false end
            else
                if val ~= cond then return false end
            end
        else
            if val ~= cond then return false end
        end
    end
    return true
end

local function remove_dir_recursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_dir_recursive(path .. "/" .. name)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
end

local function make_cursor(rows)
    local list = {}
    for i, r in ipairs(rows) do list[i] = deep_copy(r) end
    local idx = 0
    local cur = {}
    function cur:sort(spec)
        if type(spec) == "table" then
            local field = spec[1]
            local dir = spec[2] or 1
            if type(field) == "string" then
                table.sort(list, function(a, b)
                    local av, bv = a[field], b[field]
                    if av == bv then return tostring(a._id or "") < tostring(b._id or "") end
                    if dir < 0 then return (av or 0) > (bv or 0) end
                    return tostring(av or "") < tostring(bv or "")
                end)
            end
        end
        return self
    end

    function cur:limit(n)
        while #list > n do table.remove(list) end
        return self
    end

    function cur:hasNext()
        return idx < #list
    end

    function cur:next()
        idx = idx + 1
        return list[idx]
    end

    function cur:close() end

    return cur
end

local function create_harness(tmp_root)
    local collections = {
        settings = {},
        sessions = {},
        history = {},
        app_settings = {},
        workflow_projects = {},
        workflow_milestones = {},
        workflow_tasks = {},
        workflow_proposals = {},
        workflow_runs = {},
    }
    local released_bindings = {}
    local git_mock = {
        trees = {},
        current_tree = "1111111111111111111111111111111111111111",
        rollback_handler = nil,
        deleted_checkpoints = {},
        removed_repos = {},
    }
    local next_rand = 0
    local next_genid = 0

    local function db_col(name)
        collections[name] = collections[name] or {}
        return collections[name]
    end

    local function db_handle(command, collection, ...)
        local col = db_col(collection)
        if command == "find" then
            local filter, opts = select(1, ...), select(2, ...)
            local out = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    out[#out + 1] = deep_copy(doc)
                end
            end
            if type(opts) == "table" and type(opts.sort) == "table" then
                local field, dir = next(opts.sort)
                table.sort(out, function(a, b)
                    local av, bv = a[field], b[field]
                    if av == bv then return tostring(a._id or "") < tostring(b._id or "") end
                    if dir == -1 then return (av or 0) > (bv or 0) end
                    return (av or 0) < (bv or 0)
                end)
            end
            return error_code.succ, out
        elseif command == "find_one" then
            local filter = select(1, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then return error_code.succ, deep_copy(doc) end
            end
            return error_code.succ, nil
        elseif command == "find_page" then
            local filter = select(1, ...)
            local out = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then out[#out + 1] = deep_copy(doc) end
            end
            table.sort(out, function(a, b) return (a.seq or 0) < (b.seq or 0) end)
            return error_code.succ, { rows = out, after = nil }
        elseif command == "insert" then
            local doc = deep_copy(select(1, ...))
            assert(doc._id and not col[doc._id], "duplicate _id: " .. tostring(doc._id))
            col[doc._id] = doc
            return error_code.succ, 1
        elseif command == "append_once" then
            local doc = deep_copy(select(1, ...))
            col[doc._id] = doc
            return error_code.succ, 1
        elseif command == "store_fields" then
            local key, fields = select(1, ...), select(2, ...)
            local found = nil
            for _, doc in pairs(col) do
                if matches_filter(doc, key) then
                    found = doc; break
                end
            end
            if not found then
                found = deep_copy(key)
                col[found._id or tostring(next_genid + 1)] = found
            end
            for fk, fv in pairs(fields or {}) do set_dot(found, fk, fv) end
            return error_code.succ, 1
        elseif command == "update_fields" then
            local filter, fields = select(1, ...), select(2, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for fk, fv in pairs(fields or {}) do set_dot(doc, fk, fv) end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        elseif command == "clear_field_if" then
            local filter, unset_fields, set_fields = select(1, ...), select(2, ...), select(3, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for uk, uv in pairs(unset_fields or {}) do
                        unset_dot(doc, type(uk) == "number" and uv or uk)
                    end
                    for fk, fv in pairs(set_fields or {}) do set_dot(doc, fk, fv) end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        elseif command == "delete_many" or command == "delete_one" then
            local filter = select(1, ...)
            local count = 0
            for id, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    col[id] = nil
                    count = count + 1
                    if command == "delete_one" then break end
                end
            end
            return error_code.succ, count
        elseif command == "delete_session" then
            local user, sid = select(1, ...), select(2, ...)
            for id, doc in pairs(db_col("history")) do
                if doc.user_id == user and doc.session_id == sid then db_col("history")[id] = nil end
            end
            db_col("sessions")[user .. "/" .. sid] = nil
            return error_code.succ, 1
        end
        error("unsupported db cmd: " .. tostring(command))
    end

    local skynet_mock = {
        now = function() return 100 end,
        genid = function()
            next_genid = next_genid + 1
            return next_genid
        end,
        localname = function(name) return name == ".app_endpoint" and 99 or nil end,
        fork = function(fn, ...) fn(...) end,
        sleep = function() end,
        timeout = function() end,
    }

    local scope = Scope.new({
        skynet = skynet_mock,
        ["skynet.queue"] = function()
            return function(fn, ...) return fn(...) end
        end,
        ["skynet.crypt"] = {
            randomkey = function()
                next_rand = next_rand + 1
                return string.format("rk%06d", next_rand)
            end,
            hexencode = function(s)
                return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
            end,
        },
        rpc = {
            call_timeout = function(_ticks, target, command, collection, ...)
                assert(target == ".database")
                return db_handle(command, collection, ...)
            end,
            send = function() end,
        },
        log = {
            info = function() end,
            failure = function() end,
        },
        ["helper.protobuf"] = {
            attach = function() end,
            encode = function(_t, v) return cjson.encode(v) end,
        },
        ["etc.cfg"] = {
            agent = {
                storage_limit_mib = 1024,
                max_message_length = 20000,
                session_title_length = 24,
                tools = {
                    sandbox_addr = "127.0.0.1:18091",
                    workspace_root = tmp_root,
                    app_id = "agent",
                    timeout_ms = 60000,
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
        ["agent.tools.runtime"] = {
            release_all = function(binding)
                released_bindings[#released_bindings + 1] = deep_copy(binding)
            end,
        },
        ["agent.storage"] = {
            limit = function() return 1024 end,
            measure = function() return 0 end,
        },
        ["agent.git_checkpoint"] = {
            valid_id = function(id) return type(id) == "string" and id ~= "" and #id <= 64 end,
            remove_repo = function(repo_dir) git_mock.removed_repos[#git_mock.removed_repos + 1] = repo_dir end,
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
        ["agent.app"] = false,
        ["agent.projects"] = false,
        ["agent.persistence"] = false,
        ["agent.session"] = false,
        ["agent.files_http"] = false,
        ["agent.workflow"] = false,
        ["agent.workflow.store"] = false,
        ["agent.workflow.pipeline"] = false,
        ["agent.workflow.cooldown"] = false,
        ["agent.handler"] = false,
        ["agent.cli_auth"] = false,
    })

    local App = require("agent.app")
    local Projects = require("agent.projects")
    local Store = require("agent.persistence")
    local Session = require("agent.session")
    local FilesHttp = require("agent.files_http")
    local WStore = require("agent.workflow.store")
    local Workflow = require("agent.workflow")

    local function make_app(user_id, username)
        local app = App:new(
            { user_id = user_id, username = username or (user_id .. "_name") },
            99,
            {},
            { specs = {} },
            nil
        )
        app.model_provider = {
            revision = "rev-1",
            default_model_id = "p1/m1",
            providers = {
                {
                    id = "p1",
                    name = "Test",
                    models = { { id = "m1", name = "M1", reasoning_efforts = {} } },
                },
            },
        }
        Store.restore(app)
        return app
    end

    return {
        scope = scope,
        collections = collections,
        released_bindings = released_bindings,
        git_mock = git_mock,
        App = App,
        Projects = Projects,
        Store = Store,
        Session = Session,
        FilesHttp = FilesHttp,
        WStore = WStore,
        Workflow = Workflow,
        make_app = make_app,
    }
end

describe("任务 2.1：全链路 project_id+scope 隔离、全入口写删/搜索守卫、单权威 pending_op 与 wf-*-base 保护", function()
    local tmp_root
    local h

    before_each(function()
        tmp_root = "/tmp/skynet_wf21_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
        h = create_harness(tmp_root)
    end)

    after_each(function()
        if h and h.scope then h.scope:restore() end
        if tmp_root then remove_dir_recursive(tmp_root) end
    end)

    it("同名双 scope 完全隔离（records 按 project_id 建键、删一侧另一侧无损、前置索引搜索不被工作台挤占）", function()
        local app = h.make_app("u-iso", "alice")

        -- 1. 同名创建 chat 与 workbench 项目「游戏开发」
        local ok_chat, chat_proj = h.Projects.create_cloud(app, "游戏开发", { scope = "chat" })
        assert.is_true(ok_chat)
        local wb_res = app.workflow:create_project({ name = "游戏开发", proposal_doc = "做一款像素 RPG" })
        assert.are.equal(error_code.succ, wb_res.ret)
        local wb_proj = wb_res.project

        -- 不同 project_id、不同 storage_key，且 project_catalog.records 以不可变 project_id 为键互不覆盖
        assert.are_not.equal(chat_proj.id, wb_proj.cloud_project_id)
        assert.are_not.equal(chat_proj.storage_key, wb_proj.storage_key)
        assert.is_not_nil(app.project_catalog.records[chat_proj.id])
        assert.is_not_nil(app.project_catalog.records[wb_proj.cloud_project_id])
        assert.are.equal(2, #h.Projects.storage_projects(app))

        -- 工作台同 scope 再建同名项目直接报错
        local dup_wb = app.workflow:create_project({ name = "游戏开发" })
        assert.are.equal(error_code.invalid_param, dup_wb.ret)

        -- 2. 分别挂上同名项目的 chat 会话与 workbench 会话，删掉 chat 侧后 workbench 侧 needs_workspace 仍为 false
        local chat_sess = h.Session:new(app, "p1/m1", "s-chat-1", "游戏开发", "", "native", false, {
            project_id = chat_proj.id,
            scope = "chat",
        })
        local wb_sess = h.Session:new(app, "p1/m1", "s-wb-1", "游戏开发", "", "native", false, {
            project_id = wb_proj.cloud_project_id,
            scope = "workbench",
            workflow_role = "planner",
            workflow_project_id = wb_proj._id,
        })
        app.sessions[chat_sess.id] = chat_sess
        app.sessions[wb_sess.id] = wb_sess
        app.session_order = { chat_sess.id, wb_sess.id }

        local del_chat = h.Projects.delete(app, { project_id = chat_proj.id, session_count = 1 })
        assert.are.equal(error_code.succ, del_chat.ret)
        assert.is_nil(app.sessions[chat_sess.id])
        assert.is_not_nil(app.sessions[wb_sess.id])

        local snap = app:snapshot("")
        assert.are.equal(1, #snap.projects)
        assert.are.equal(wb_proj.cloud_project_id, snap.projects[1].id)
        assert.is_false(app.sessions[wb_sess.id].needs_workspace)

        -- 3. 前置索引 scope 搜索专项 + 4 来源分批恢复扫描（直接测真实 Database 模块）
        local db_scope = Scope.new({
            database = false,
            log = { info = function() end, failure = function() end },
            ["database.base"] = {
                ctor = function() end,
                commands = {},
                get_collection = function(db, name) return db[name] end,
                collect = function(cursor)
                    local out = {}
                    while cursor:hasNext() do out[#out + 1] = cursor:next() end
                    return out
                end,
            },
            bson = { encode_order = function(...) return { ... } end },
        })
        local ok_db, err_db = pcall(function()
            local Database = require("database")
            local db_obj = Database:new()
            local history_docs = {
                {
                    _id = "u-iso/s-wb-9/1",
                    user_id = "u-iso",
                    session_id = "s-wb-9",
                    seq = 1,
                    scope = "workbench",
                    created_at = 9000,
                    search_text = "像素RPG 核心机制",
                },
                {
                    _id = "u-iso/s-wb-8/1",
                    user_id = "u-iso",
                    session_id = "s-wb-8",
                    seq = 1,
                    scope = "workbench",
                    created_at = 8000,
                    search_text = "像素RPG 数值表",
                },
                {
                    _id = "u-iso/s-chat-old/1",
                    user_id = "u-iso",
                    session_id = "s-chat-old",
                    seq = 1,
                    scope = "chat",
                    created_at = 1000,
                    search_text = "像素RPG 早期灵感",
                },
            }
            local session_docs = {
                {
                    _id = "u-iso/s-wb-9",
                    user_id = "u-iso",
                    session_id = "s-wb-9",
                    title = "WB 9",
                    cloud_project = "游戏开发",
                    project_id = "project/wb",
                    scope = "workbench",
                },
                {
                    _id = "u-iso/s-chat-old",
                    user_id = "u-iso",
                    session_id = "s-chat-old",
                    title = "旧对话",
                    cloud_project = "游戏开发",
                    project_id = "project/chat",
                    scope = "chat",
                },
            }
            local captured_filter = nil
            local function make_col(rows)
                return {
                    find = function(_, filter)
                        if rows == history_docs and filter.search_text then captured_filter = filter end
                        local matched = {}
                        for _, r in ipairs(rows) do
                            local ok_m = true
                            for k, cond in pairs(filter or {}) do
                                if k == "search_text" then
                                    if type(r.search_text) ~= "string" then ok_m = false end
                                elseif type(cond) == "table" and cond["$exists"] ~= nil then
                                    if (r[k] ~= nil) ~= cond["$exists"] then ok_m = false end
                                elseif type(cond) == "table" and cond["$in"] ~= nil then
                                    local found = false
                                    for _, v in ipairs(cond["$in"]) do if r[k] == v then found = true end end
                                    if not found then ok_m = false end
                                elseif type(cond) == "table" and cond["$gt"] ~= nil then
                                    if not (tostring(r[k] or "") > tostring(cond["$gt"])) then ok_m = false end
                                else
                                    if r[k] ~= cond then ok_m = false end
                                end
                            end
                            if ok_m then matched[#matched + 1] = r end
                        end
                        return make_cursor(matched)
                    end,
                }
            end
            db_obj.db = {
                history = make_col(history_docs),
                sessions = make_col(session_docs),
                workflow_tasks = make_col({
                    { _id = "t-1", user_id = "u1", username = "n1", status = "running" },
                    { _id = "t-2", user_id = "u2", username = "n2", status = "paused", pending_op = { kind = "split" } },
                }),
                workflow_projects = make_col({
                    { _id = "wp-1", user_id = "u3", username = "n3", pending_op = { kind = "create_workspace" } },
                }),
                workflow_proposals = make_col({
                    { _id = "wprop-1", user_id = "u4", username = "n4", pending_op = { kind = "apply_proposal" } },
                    { _id = "wprop-2", user_id = "u1", username = "n1", pending_op = { kind = "apply_proposal" } },
                }),
            }

            -- 较新的 workbench 记录不挤占 chat 限额：limit=1 必须精准命中较旧的 chat 记录！
            local chat_hits = db_obj:search_history(nil, "u-iso", "像素RPG", 1, "chat")
            assert.are.equal("chat", captured_filter.scope)
            assert.are.equal(1, #chat_hits)
            assert.are.equal("s-chat-old", chat_hits[1].session_id)
            assert.are.equal("project/chat", chat_hits[1].project_id)

            -- 4 来源分批扫描覆盖全部 4 种恢复来源且去重
            local batch = db_obj:scan_workflow_recovery_batch(nil, nil, 10)
            assert.are.equal(4, #batch.users)
            local uids = {}
            for _, u in ipairs(batch.users) do uids[u.user_id] = u.username end
            assert.are.same({ u1 = "n1", u2 = "n2", u3 = "n3", u4 = "n4" }, uids)
        end)
        db_scope:restore()
        assert.is_true(ok_db, tostring(err_db))
    end)

    it("全入口写/删权限矩阵防绕过：普通聊天、步骤会话、普通删改项目、删占用会话及 HTTP upload/mkdir/delete 全部拦住", function()
        local app = h.make_app("u-guard", "bob")
        local wb_res = app.workflow:create_project({ name = "核心后端" })
        assert.are.equal(error_code.succ, wb_res.ret)
        local wb_proj = wb_res.project

        -- 挂入一条占用任务（paused + base_checkpoint_id）与一条已终结任务（done）
        local active_task = h.WStore.upsert_task_once({
            _id = "t-0000000000000001",
            user_id = "u-guard",
            username = "bob",
            project_id = wb_proj._id,
            title = "实现核心模块",
            status = "paused",
            stage = "implement",
            base_checkpoint_id = "wf-t-0000000000000001-base",
            stage_sessions = { implement = "s-stage-active" },
        })
        h.WStore.upsert_task_once({
            _id = "t-0000000000000002",
            user_id = "u-guard",
            username = "bob",
            project_id = wb_proj._id,
            title = "历史已完成任务",
            status = "done",
            stage = "awaiting_acceptance",
            stage_sessions = { draft_plan = "s-stage-done" },
        })
        h.WStore.insert_run({
            _id = "wrun-done-1",
            user_id = "u-guard",
            project_id = wb_proj._id,
            task_id = "t-0000000000000002",
            stage = "draft_plan",
            status = "completed",
            session_id = "s-stage-done",
        })

        local s_active = h.Session:new(app, "p1/m1", "s-stage-active", "核心后端", "", "native", false, {
            project_id = wb_proj.cloud_project_id,
            scope = "workbench",
            workflow_role = "stage",
            workflow_project_id = wb_proj._id,
            workflow_task_id = active_task._id,
        })
        local s_done = h.Session:new(app, "p1/m1", "s-stage-done", "核心后端", "", "native", false, {
            project_id = wb_proj.cloud_project_id,
            scope = "workbench",
            workflow_role = "stage",
            workflow_project_id = wb_proj._id,
            workflow_task_id = "t-0000000000000002",
        })
        app.sessions[s_active.id] = s_active
        app.sessions[s_done.id] = s_done
        app.session_order = { s_active.id, s_done.id }

        -- 1. 禁止在工作台项目新建普通对话
        local chat_new = app:chat({ project_id = wb_proj.cloud_project_id, cloud_project = "核心后端", text = "绕过" })
        assert.are.equal(error_code.invalid_param, chat_new.ret)

        -- 2. 自动步骤会话禁止手动发消息/插话、换模型、分叉、回退重发、普通回滚、取消
        assert.are.equal(error_code.invalid_param, app:chat({ session_id = s_active.id, text = "插话" }).ret)
        assert.are.equal(error_code.invalid_param,
            app:set_session_model({ session_id = s_active.id, model_id = "p1/m1" }).ret)
        assert.are.equal(error_code.invalid_param,
            app:fork_session({ session_id = s_active.id, anchor_message_id = "m1" }).ret)
        assert.are.equal(error_code.invalid_param,
            app:rewind_session({ session_id = s_active.id, anchor_message_id = "m1", mode = "edit", text = "改" }).ret)
        assert.are.equal(error_code.invalid_param,
            app:rollback_workspace({ session_id = s_active.id, checkpoint_id = "cp-1" }).ret)
        assert.are.equal(error_code.invalid_param, app:cancel_message({ session_id = s_active.id }).ret)

        -- 3. 禁止普通项目更新/删除接口操作工作台项目
        assert.is_false(pcall(h.Projects.update, app, { project_id = wb_proj.cloud_project_id, display_name = "改名" }))
        assert.is_false(pcall(h.Projects.delete, app, { project_id = wb_proj.cloud_project_id, session_count = 2 }))

        -- 4. 禁止删除占用态任务关联会话；允许删除已终结任务历史会话且保留 workflow_runs
        assert.is_false(pcall(h.Projects.delete_session, app, { session_id = s_active.id }))
        assert.are.equal(error_code.succ, h.Projects.delete_session(app, { session_id = s_done.id }).ret)
        assert.is_not_nil(h.WStore.get_run("u-guard", "wrun-done-1"))

        -- 5. HTTP 全部写/删接口拦截（upload open/finish、mkdir open/finish、DELETE /files）
        local fake_service = {
            available = true,
            http_streams = {},
            _run_locked = function(_, _uid, fn, ...) return fn(...) end,
            _ensure_app = function() return app end,
        }
        local ctx = { source = 99 }
        local ident = { user_id = "u-guard", username = "bob" }

        -- 占用态下 open upload / open mkdir / DELETE 全部返回 409
        local r_up_blocked = h.FilesHttp.open(fake_service, ctx, ident, "st-1", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. wb_proj.cloud_project_id .. "&scope=project&filename=a.txt",
            content_length = 4,
        })
        assert.are.equal(409, r_up_blocked.status)

        local r_mk_blocked = h.FilesHttp.open(fake_service, ctx, ident, "st-2", {
            method = "POST",
            path = "/files/mkdir",
            query = "project_id=" .. wb_proj.cloud_project_id,
            content_length = 20,
        })
        assert.are.equal(409, r_mk_blocked.status)

        local r_del_blocked = h.FilesHttp.open(fake_service, ctx, ident, "st-3", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. wb_proj.cloud_project_id .. "&path=a.txt",
        })
        assert.are.equal(409, r_del_blocked.status)

        -- 中途切态竞态：先清除占用让 upload 与 mkdir 打开流，再切回 running，finish 复验必须双双返回 409！
        h.WStore.clear_task_fields("u-guard", active_task._id, { base_checkpoint_id = "" }, { status = "done" })
        local r_up_open = h.FilesHttp.open(fake_service, ctx, ident, "st-up-mid", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. wb_proj.cloud_project_id .. "&scope=project&filename=mid.txt",
            content_length = 4,
        })
        assert.are.equal("upload", r_up_open.mode)
        h.FilesHttp.write(fake_service, "st-up-mid", "test")

        local r_mk_open = h.FilesHttp.open(fake_service, ctx, ident, "st-mk-mid", {
            method = "POST",
            path = "/files/mkdir",
            query = "project_id=" .. wb_proj.cloud_project_id,
            content_length = 24,
        })
        assert.are.equal("upload", r_mk_open.mode)
        h.FilesHttp.write(fake_service, "st-mk-mid", '{"dir":"","name":"sub"}')

        -- 上传中途任务切为 running -> finish 必须拦住！
        h.WStore.update_task_fields("u-guard", active_task._id, { status = "running" })
        local r_up_fin = h.FilesHttp.finish(fake_service, "st-up-mid")
        assert.are.equal(409, r_up_fin.status)
        local r_mk_fin = h.FilesHttp.finish(fake_service, "st-mk-mid")
        assert.are.equal(409, r_mk_fin.status)
    end)

    it("单权威多表崩溃注入专项：新建项目、拆分任务（含双树回滚后崩溃）、采纳提案与删除项目全部幂等恢复", function()
        local app = h.make_app("u-crash", "carol")

        -- 1. 模拟新建项目落 pending_op 后崩溃（目录未创建）-> 重启 ensure_recovered 幂等补建
        local sk = h.WStore.make_storage_key()
        local cloud_id = "project/" .. sk
        h.WStore.insert_project({
            _id = "wp-crash-1",
            user_id = "u-crash",
            username = "carol",
            status = "proposal",
            name = "崩溃恢复项目",
            proposal_doc = "初稿",
            cloud_project_id = cloud_id,
            storage_key = sk,
            pending_op = { op_id = "op-c1", kind = "create_workspace", storage_key = sk, cloud_project_id = cloud_id },
            revision = 1,
        })
        app.workflow:ensure_recovered()
        local p_after = h.WStore.get_project("u-crash", "wp-crash-1")
        assert.is_nil(p_after.pending_op)
        assert.is_true(pcall(h.Projects.by_id, app, cloud_id))

        -- 2. 模拟拆分已开工任务（3 个子任务 + 源自 split_task 提案）在双树回滚已落地且仅写入第 1 个子任务后崩溃！
        local base_cp = "wf-t-1111222233334444-base"
        local base_tree = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        local orig_tree = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        h.git_mock.trees[base_cp] = base_tree
        -- 崩溃前 Git 回滚已落地：当前树 == base_tree（绝不可再误判 stale！）
        h.git_mock.current_tree = base_tree
        local rollback_called = 0
        h.git_mock.rollback_handler = function()
            rollback_called = rollback_called + 1
            return { ok = false, stale = true, error = "不应重复调用回滚" }
        end

        h.WStore.insert_proposal({
            _id = "wprop-split-1",
            user_id = "u-crash",
            username = "carol",
            project_id = "wp-crash-1",
            source_task_id = "t-1111222233334444",
            target_task_revision = 2,
            kind = "split_task",
            rationale = "任务过大需拆 3 段",
            payload = {},
            status = "pending",
        })
        h.WStore.upsert_task_once({
            _id = "t-1111222233334444",
            user_id = "u-crash",
            username = "carol",
            project_id = "wp-crash-1",
            title = "原大任务",
            status = "paused",
            stage = "implement",
            base_checkpoint_id = base_cp,
            revision = 2,
            pending_op = {
                op_id = "op-split-1",
                kind = "split",
                workspace_action = "rollback",
                expected_tree_id = orig_tree,
                target_base_tree_id = base_tree,
                source_proposal_id = "wprop-split-1",
                sub_tasks = {
                    { id = "t-aaaa000000000001", title = "子任务一", description = "正文1", acceptance_criteria = "验收1", flow_mode = "standard", order = 1 },
                    { id = "t-aaaa000000000002", title = "子任务二", description = "正文2", acceptance_criteria = "验收2", flow_mode = "fast_track", order = 2 },
                    { id = "t-aaaa000000000003", title = "子任务三", description = "正文3", acceptance_criteria = "验收3", flow_mode = "standard", order = 3 },
                },
            },
        })
        -- 崩溃前已写入第 1 个子任务
        h.WStore.upsert_task_once({
            _id = "t-aaaa000000000001",
            user_id = "u-crash",
            username = "carol",
            project_id = "wp-crash-1",
            title = "子任务一",
            description = "正文1",
            acceptance_criteria = "验收1",
            status = "pending_approval",
            stage = "pending_approval",
            order = 1,
        })

        -- 重启恢复：跳过重复回滚（rollback_called == 0），幂等补齐全部 3 条子任务正文、原任务置 split、提案回标 approved、清理 wf-*-base
        local app2 = h.make_app("u-crash", "carol")
        app2.workflow:ensure_recovered()
        assert.are.equal(0, rollback_called)
        local t_orig = h.WStore.get_task("u-crash", "t-1111222233334444")
        assert.are.equal("split", t_orig.status)
        assert.is_nil(t_orig.pending_op)
        assert.is_nil(t_orig.base_checkpoint_id)
        assert.are.same({ "t-aaaa000000000001", "t-aaaa000000000002", "t-aaaa000000000003" }, t_orig.split_into_task_ids)
        assert.are.equal("正文2", h.WStore.get_task("u-crash", "t-aaaa000000000002").description)
        assert.are.equal("正文3", h.WStore.get_task("u-crash", "t-aaaa000000000003").description)
        assert.are.equal("approved", h.WStore.get_proposal("u-crash", "wprop-split-1").status)
        assert.are.equal(base_cp, h.git_mock.deleted_checkpoints[1])

        -- 3. 提案过期 revision 拒绝 + 提案采纳崩溃恢复
        local sub1 = h.WStore.get_task("u-crash", "t-aaaa000000000001")
        h.WStore.insert_proposal({
            _id = "wprop-stale-upd",
            user_id = "u-crash",
            username = "carol",
            project_id = "wp-crash-1",
            source_task_id = sub1._id,
            target_task_revision = sub1.revision + 99,
            kind = "update_task",
            rationale = "过期修改",
            payload = { title = "改名" },
            status = "pending",
        })
        local stale_res = app2.workflow:approve_proposal({ proposal_id = "wprop-stale-upd" })
        assert.are.equal(error_code.invalid_param, stale_res.ret)

        h.WStore.insert_proposal({
            _id = "wprop-add-ms",
            user_id = "u-crash",
            username = "carol",
            project_id = "wp-crash-1",
            kind = "add_milestone",
            rationale = "补里程碑",
            payload = { title = "M1", goal = "核心闭环", order = 1 },
            status = "pending",
            pending_op = {
                op_id = "op-ms-1",
                kind = "apply_proposal",
                proposal_kind = "add_milestone",
                target_id = "wm-fixed001",
                payload = { title = "M1", goal = "核心闭环", order = 1 },
            },
        })
        local app3 = h.make_app("u-crash", "carol")
        app3.workflow:ensure_recovered()
        assert.are.equal("approved", h.WStore.get_proposal("u-crash", "wprop-add-ms").status)
        assert.are.equal("M1", h.WStore.get_milestone("u-crash", "wm-fixed001").title)

        -- 4. 删工作台项目：仅走 workflow_projects.pending_op，绝不写 app.project_catalog.pending
        local del_res = app3.workflow:delete_project({ project_id = "wp-crash-1" })
        assert.are.equal(error_code.succ, del_res.ret)
        assert.is_nil(app3.project_catalog.pending)
        assert.is_nil(h.WStore.get_project("u-crash", "wp-crash-1"))
        assert.are.equal(0, #h.WStore.list_tasks("u-crash", "wp-crash-1"))
        assert.are.equal(0, #h.WStore.list_milestones("u-crash", "wp-crash-1"))
        assert.is_nil(app3.project_catalog.records[cloud_id])
        assert.is_true(#h.released_bindings >= 1)
    end)

    it("GitCheckpoint.prune_old_checkpoints 剔除 wf-*-base 后再算 excess，且显式删除与读取树 ID 正常", function()
        local real_root = tmp_root .. "/real_git_proj"
        local real_repo = tmp_root .. "/real_git_repo"
        assert(lfs.mkdir(real_root))
        local f = assert(io.open(real_root .. "/a.txt", "wb"))
        f:write("v1\n")
        f:close()

        -- 直接加载真实 git_checkpoint 模块执行真实 git 仓库验证
        local real_scope = Scope.new({
            ["agent.git_checkpoint"] = false,
            log = { info = function() end, failure = function() end },
        })
        local ok_gc, err_gc = pcall(function()
            local GC = require("agent.git_checkpoint")
            -- 创建 2 个受保护的 wf-*-base 与 3 个普通检查点，设置 max_checkpoints=2
            local wf1 = GC.create(real_root, real_repo, "wf-t-0000000000000001-base", { max_checkpoints = 2 })
            local wf2 = GC.create(real_root, real_repo, "wf-t-0000000000000002-base", { max_checkpoints = 2 })
            local c1 = GC.create(real_root, real_repo, "cp-1000-0001", { max_checkpoints = 2 })
            local c2 = GC.create(real_root, real_repo, "cp-2000-0002", { max_checkpoints = 2 })
            local c3 = GC.create(real_root, real_repo, "cp-3000-0003", { max_checkpoints = 2 })

            assert.is_truthy(wf1.tree)
            assert.are.equal(wf1.tree, GC.read_tree_id(real_root, real_repo, "wf-t-0000000000000001-base"))
            assert.are.equal(wf2.tree, GC.read_tree_id(real_root, real_repo, "wf-t-0000000000000002-base"))
            -- c1 被修剪，c2/c3 保留，且 2 个 wf-*-base 均完好无损！
            assert.is_nil(GC.read_tree_id(real_root, real_repo, c1.checkpoint_id))
            assert.is_truthy(GC.read_tree_id(real_root, real_repo, c2.checkpoint_id))
            assert.is_truthy(GC.read_tree_id(real_root, real_repo, c3.checkpoint_id))

            local ins = GC.inspect_trees(real_root, real_repo, "wf-t-0000000000000001-base")
            assert.is_true(ins.ok)
            assert.are.equal(wf1.tree, ins.current_tree_id)
            assert.are.equal(wf1.tree, ins.target_tree_id)

            assert.is_true(GC.delete_checkpoint(real_root, real_repo, "wf-t-0000000000000001-base"))
            assert.is_nil(GC.read_tree_id(real_root, real_repo, "wf-t-0000000000000001-base"))
            -- 重复删除幂等返回 true
            assert.is_true(GC.delete_checkpoint(real_root, real_repo, "wf-t-0000000000000001-base"))
        end)
        real_scope:restore()
        assert.is_true(ok_gc, tostring(err_gc))
    end)
end)
