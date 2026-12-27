local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local error_code = require("error_code")
local enum = require("enum")
local protobuf = require("helper.protobuf")

protobuf.load("../../common/proto", "agent/schema.proto")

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

local function matches_filter(doc, filter)
    for k, cond in pairs(filter or {}) do
        local val = get_dot(doc, k)
        if type(cond) == "table" then
            if cond["$exists"] ~= nil then
                if (val ~= nil) ~= cond["$exists"] then return false end
            end
            if cond["$gt"] ~= nil and not (type(val) == "number" and val > cond["$gt"]) then return false end
            if cond["$gte"] ~= nil and not (type(val) == "number" and val >= cond["$gte"]) then return false end
            if cond["$lte"] ~= nil and not (type(val) == "number" and val <= cond["$lte"]) then return false end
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

local function create_harness(tmp_root)
    local ready_queue = {}
    local next_id = 0
    local next_rand = 0
    local collections = { settings = {}, sessions = {}, history = {}, app_settings = {} }
    local release_all_calls = {}
    local checkpoint_calls = {}
    local kernel_turn_handler = nil
    local kernel_steer_handler = nil
    local created_kernels = {}

    local function enqueue(co)
        ready_queue[#ready_queue + 1] = co
    end

    local function pump()
        local guard = 0
        while #ready_queue > 0 do
            guard = guard + 1
            assert(guard < 5000, "协程死循环")
            local co = table.remove(ready_queue, 1)
            if coroutine.status(co) == "suspended" then
                local ok, err = coroutine.resume(co)
                assert(ok, tostring(err))
            end
        end
    end

    local skynet_mock = {
        now = function() return 100 end,
        genid = function()
            next_id = next_id + 1
            return next_id
        end,
        fork = function(fn, ...)
            local args = { ... }
            local co = coroutine.create(function() fn(table.unpack(args)) end)
            enqueue(co)
            return co
        end,
        wait = function() coroutine.yield() end,
        wakeup = function(co)
            if co and coroutine.status(co) == "suspended" then enqueue(co) end
        end,
        sleep = function()
            enqueue(coroutine.running())
            coroutine.yield()
        end,
        timeout = function() end,
    }

    local function db_handle(command, collection, ...)
        local col = collections[collection]
        if command == "find" then
            local filter, opts = select(1, ...), select(2, ...)
            local rows = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then rows[#rows + 1] = deep_copy(doc) end
            end
            if type(opts) == "table" and type(opts.sort) == "table" and opts.sort.seq then
                table.sort(rows, function(a, b)
                    if opts.sort.seq < 0 then return (a.seq or 0) > (b.seq or 0) end
                    return (a.seq or 0) < (b.seq or 0)
                end)
            end
            if type(opts) == "table" and type(opts.limit) == "number" and #rows > opts.limit then
                local sliced = {}
                for i = 1, opts.limit do sliced[i] = rows[i] end
                rows = sliced
            end
            return error_code.succ, rows
        elseif command == "find_page" then
            local filter = select(1, ...)
            local rows = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then rows[#rows + 1] = deep_copy(doc) end
            end
            table.sort(rows, function(a, b) return tostring(a._id) < tostring(b._id) end)
            return error_code.succ, { rows = rows, after = nil }
        elseif command == "find_one" then
            local filter = select(1, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then return error_code.succ, deep_copy(doc) end
            end
            return error_code.succ, nil
        elseif command == "append_once" then
            local doc = select(1, ...)
            assert(type(doc._id) == "string")
            col[doc._id] = deep_copy(doc)
            return error_code.succ, 1
        elseif command == "store_fields" then
            local key, fields = select(1, ...), select(2, ...)
            local found = col[key._id]
            if not found then
                found = deep_copy(key)
                col[found._id] = found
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
        elseif command == "delete_session" then
            local user, sid = select(1, ...), select(2, ...)
            for id, doc in pairs(collections.history) do
                if doc.user_id == user and doc.session_id == sid then
                    collections.history[id] = nil
                end
            end
            collections.sessions[user .. "/" .. sid] = nil
            return error_code.succ, 1
        elseif command == "clone_history" then
            local user, src_sid, dst_sid, from_seq, to_seq = collection, select(1, ...), select(2, ...), select(3, ...),
                select(4, ...)
            local copied = 0
            for seq = from_seq, to_seq do
                local src = collections.history[user .. "/" .. src_sid .. "/" .. seq]
                assert(src, "missing source seq " .. tostring(seq))
                local copy = deep_copy(src)
                copy._id = user .. "/" .. dst_sid .. "/" .. seq
                copy.session_id = dst_sid
                collections.history[copy._id] = copy
                copied = copied + 1
            end
            return error_code.succ, copied
        end
        error("unsupported db cmd: " .. tostring(command))
    end

    local function make_fake_external_kernel_mod(ktype)
        local K = {}
        K.__index = K
        function K:new(opts)
            local inst = setmetatable({
                type = ktype,
                app = opts.app,
                session = opts.session,
                binding = opts.binding,
                model_id = opts.model_id or "",
                reasoning_effort = opts.reasoning_effort or "",
                external_session_id = opts.external_session_id,
                steers_received = {},
                closed = false,
            }, K)
            created_kernels[#created_kernels + 1] = inst
            return inst
        end

        function K:capabilities()
            return require("agent.kernel.registry").capabilities(self.type)
        end

        function K:set_model(m, e)
            self.model_id = m
            self.reasoning_effort = e or ""
        end

        function K:run_turn(req, run, cb)
            assert(kernel_turn_handler, "kernel_turn_handler not configured")
            return kernel_turn_handler(self, req, run, cb)
        end

        function K:steer(run, text)
            if not self:capabilities().supports_steer then
                return false, "unsupported"
            end
            self.steers_received[#self.steers_received + 1] = text
            if kernel_steer_handler then
                return kernel_steer_handler(self, run, text)
            end
            return true
        end

        function K:cancel(run)
            run:cancel()
        end

        function K:close()
            self.closed = true
        end

        return K
    end

    local scope = Scope.new({
        skynet = skynet_mock,
        ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
        ["skynet.crypt"] = {
            randomkey = function()
                next_rand = next_rand + 1
                return string.format("rk%06d", next_rand)
            end,
            hexencode = function(s)
                return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
            end,
        },
        ["helper.crypto"] = {
            random_hex = function(n)
                next_rand = next_rand + 1
                return string.format("%0" .. tostring(n * 2) .. "x", next_rand):sub(1, n * 2)
            end,
        },
        ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
        rpc = {
            call_timeout = function(_ticks, target, command, collection, ...)
                assert(target == ".database")
                return db_handle(command, collection, ...)
            end,
            send = function() return error_code.succ end,
        },
        log = { info = function() end, failure = function() end },
        ["etc.cfg"] = {
            agent = {
                storage_limit_mib = 1024,
                max_message_length = 20000,
                session_title_length = 24,
                project_instructions_max_bytes = 32768,
                tools = {
                    sandbox_addr = "127.0.0.1:18091",
                    workspace_root = tmp_root,
                    app_id = "agent",
                    timeout_ms = 60000,
                },
                llm = {
                    default_context_window = 128000,
                },
                cli = {
                    turn_timeout_ms = 600000,
                    auth_timeout_ms = 900000,
                    agy_max_concurrent = 4,
                    codex_oauth_max_concurrent = 1,
                    codex_apikey_max_concurrent = 2,
                },
            },
        },
        ["agent.storage"] = {
            limit = function() return 1024 end,
            measure = function() return 0 end,
        },
        ["agent.git_checkpoint"] = {
            create = function(project_root, repo_dir)
                checkpoint_calls[#checkpoint_calls + 1] = { project_root = project_root, repo_dir = repo_dir }
                return { checkpoint_id = "cp-ext-" .. #checkpoint_calls }
            end,
            remove_repo = function() end,
        },
        ["agent.tools.runtime"] = {
            release = function() error("projects.lua 必须调用 release_all 而非单模板 release") end,
            release_all = function(binding, tools_cfg)
                release_all_calls[#release_all_calls + 1] = { binding = binding, tools_cfg = tools_cfg }
            end,
        },
        ["agent.kernel.agy"] = make_fake_external_kernel_mod("agy"),
        ["agent.kernel.codex"] = make_fake_external_kernel_mod("codex"),
        ["agent.cli_auth"] = false,
        ["agent.persistence"] = false,
        ["agent.session"] = false,
        ["agent.app"] = false,
        ["agent.projects"] = false,
        ["agent.workspace"] = false,
    })

    local App = require("agent.app")
    local Store = require("agent.persistence")
    local Projects = require("agent.projects")
    local Workspace = require("agent.workspace")

    local function make_app(user_id)
        local app = App:new({ user_id = user_id, username = user_id .. "_name" }, 9001, {}, { specs = {}, by_name = {} },
            nil)
        app.model_provider = nil -- 显式无管理员 API 配置！
        Store.restore(app)
        return app
    end

    return {
        scope = scope,
        collections = collections,
        release_all_calls = release_all_calls,
        checkpoint_calls = checkpoint_calls,
        created_kernels = created_kernels,
        set_turn_handler = function(fn) kernel_turn_handler = fn end,
        set_steer_handler = function(fn) kernel_steer_handler = fn end,
        App = App,
        Store = Store,
        Projects = Projects,
        Workspace = Workspace,
        make_app = make_app,
        pump = pump,
        skynet = skynet_mock,
    }
end

describe("任务 1.5：外部内核会话适配、并发外部工具四边界回放、分叉扫描、pending_steers 与删项目全清理", function()
    local tmp_root
    local h

    before_each(function()
        tmp_root = "/tmp/skynet-kernel-sess-spec-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
        h = create_harness(tmp_root)
    end)

    after_each(function()
        h.scope:restore()
        remove_dir_recursive(tmp_root)
    end)

    it("无管理员 API 配置新建外部会话成功；写前拍快照；并发外部工具乱序完成（A始→B始→B完→A完）回放与分叉 100% 正确", function()
        local app = h.make_app("u-ext-1")
        -- 仅授权 agy，app.model_provider 保持 nil！
        h.Store.save_cli_auth_kernel(app, "agy", {
            authorized = true,
            auth_mode = "oauth",
            account_label = "Google OAuth",
            status = "authorized",
            message = "",
            updated_at = 1000,
            models = {
                { id = "gemini-3.1-pro",   name = "Gemini 3.1 Pro",   reasoning_efforts = { "low", "high" }, image_input = true, context_window = 1000000 },
                { id = "gemini-3.1-flash", name = "Gemini 3.1 Flash", reasoning_efforts = { "low", "high" }, image_input = true, context_window = 500000 },
            },
            default_model_id = "gemini-3.1-pro",
            quota_summary = "5h: 95%",
        })
        h.Store.restore(app)

        -- 1. 快照携带 kernels 清单（零沙盒调用）
        local snap = app:snapshot("")
        assert.are.equal(3, #snap.kernels)
        assert.are.equal("native", snap.kernels[1].type)
        assert.is_false(snap.kernels[1].authorized)
        assert.are.equal("agy", snap.kernels[2].type)
        assert.is_true(snap.kernels[2].authorized)

        local ok_create = h.Projects.create_cloud(app, "demo")
        assert.is_true(ok_create)

        -- 2. 执行并发乱序工具：A始 -> B始 -> B完 -> A完
        local turn_saw_checkpoint = false
        h.set_turn_handler(function(_k, _req, run, cb)
            turn_saw_checkpoint = (run.user_message and run.user_message.checkpoint_id == "cp-ext-1")
            cb.on_external_session("acp-sess-99")
            cb.on_tool_start("tc-A", { id = "tc-A", name = "read_a", arguments = '{"p":"a"}', status = "running" })
            cb.on_tool_start("tc-B", { id = "tc-B", name = "read_b", arguments = '{"p":"b"}', status = "running" })
            cb.on_tool_complete("tc-B", { id = "tc-B", name = "read_b", status = "completed", output = "out-B" },
                { ok = true, output = "out-B" })
            cb.on_tool_complete("tc-A", { id = "tc-A", name = "read_a", status = "completed", output = "out-A" },
                { ok = true, output = "out-A" })
            cb.on_text("reply", "并发工具全部完成", "streaming")
            cb.on_usage({ input_tokens = 300, cached_tokens = 50, output_tokens = 60, requests = 1 })
            run:mark_terminated("confirmed_exited")
            return { ok = true, text = "并发工具全部完成", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        local res = app:chat({
            kernel_type = "agy",
            cloud_project = "demo",
            text = "读两个文件",
        })
        assert.are.equal(error_code.succ, res.ret)
        h.pump()

        assert.is_true(turn_saw_checkpoint)
        assert.are.equal(1, #h.checkpoint_calls)

        local sid = res.chat_session.session.id
        local sess = app.sessions[sid]
        assert.are.equal("agy", sess.kernel_type)
        assert.are.equal("acp-sess-99", sess.external_session_id)

        -- 3. 无管理员 API 配置下切换外部模型成功
        local mod_res = sess:set_model("gemini-3.1-flash", "high")
        assert.are.equal(error_code.succ, mod_res.ret)
        assert.are.equal("gemini-3.1-flash", sess.model_id)

        -- 4. 重启回放：两个并发工具均为 completed（绝不误标 interrupted），且会话保持可写
        local restarted = h.make_app("u-ext-1")
        local reloaded = restarted.sessions[sid]
        h.Store.reload(restarted, reloaded)
        reloaded = restarted.sessions[sid]
        assert.is_false(reloaded.read_only)
        assert.are.equal("agy", reloaded.kernel_type)
        assert.are.equal("acp-sess-99", reloaded.external_session_id)
        local assistant_msg = reloaded.messages[2]
        assert.are.equal(enum.message_status.completed, assistant_msg.status)
        assert.are.equal(2, #assistant_msg.tool_calls)
        assert.are.equal("tc-A", assistant_msg.tool_calls[1].id)
        assert.are.equal("completed", assistant_msg.tool_calls[1].status)
        assert.are.equal("out-A", assistant_msg.tool_calls[1].output)
        assert.are.equal("tc-B", assistant_msg.tool_calls[2].id)
        assert.are.equal("completed", assistant_msg.tool_calls[2].status)
        assert.are.equal("out-B", assistant_msg.tool_calls[2].output)

        -- 5. 外部会话同时禁止 rewind 与 fork（避免丢失外部线程上下文或重启接回父线程）
        local rw_res = reloaded:rewind_and_resend({ anchor_message_id = assistant_msg.id, mode = "regenerate" })
        assert.are.equal(error_code.invalid_param, rw_res.ret)

        local fork_res = restarted:fork_session({
            session_id = sid,
            anchor_message_id = assistant_msg.id,
            mode = "after",
        })
        assert.are.equal(error_code.invalid_param, fork_res.ret)
        assert.are.equal(1, #restarted.session_order)

        -- 仍验证底层分叉边界扫描器能正确识别已完成并发外部工具的截止点
        local cutoff_ok, cutoff_err = h.Store.locate_fork_cutoff("u-ext-1", sid, assistant_msg.id, "after")
        assert.is_nil(cutoff_err)
        assert.is_number(cutoff_ok)
    end)

    it("四边界结算：取消/失败 finish 无终态 response、部分完成后崩溃与紧接新 ask 均保留已完成卡片且会话永不变只读", function()
        local app = h.make_app("u-ext-bound")
        h.Store.save_cli_auth_kernel(app, "codex", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
            models = { { id = "gpt-5.4", name = "GPT-5.4", reasoning_efforts = { "high" } } },
            default_model_id = "gpt-5.4",
        })
        h.Store.restore(app)
        assert.is_true(h.Projects.create_cloud(app, "demo"))

        -- 第 1 轮：tc-1 完成、tc-2 启动后轮次失败（产生 finish 但无终态 response）
        h.set_turn_handler(function(_k, _req, run, cb)
            cb.on_tool_start("tc-1", { id = "tc-1", name = "step1", arguments = "{}", status = "running" })
            cb.on_tool_complete("tc-1", { id = "tc-1", name = "step1", status = "completed", output = "step1-ok" },
                { ok = true, output = "step1-ok" })
            cb.on_tool_start("tc-2", { id = "tc-2", name = "step2", arguments = "{}", status = "running" })
            run:mark_terminated("confirmed_exited")
            return {
                ok = false,
                error_kind = "cli_transient",
                message = "网络抖动",
                dispatched_to_remote = true,
                termination_state =
                "confirmed_exited"
            }
        end)

        local r1 = app:chat({ kernel_type = "codex", cloud_project = "demo", text = "第1轮" })
        assert.are.equal(error_code.succ, r1.ret)
        h.pump()
        local sid = r1.chat_session.session.id

        -- 回放验证：边界 #2（无终态 response 的 finish）精准结算 tc-2 为 interrupted，tc-1 完整保留，read_only=false
        local app2 = h.make_app("u-ext-bound")
        h.Store.reload(app2, app2.sessions[sid])
        local s2 = app2.sessions[sid]
        assert.is_false(s2.read_only)
        assert.are.equal("completed", s2.messages[2].tool_calls[1].status)
        assert.are.equal("step1-ok", s2.messages[2].tool_calls[1].output)
        assert.are.equal("interrupted", s2.messages[2].tool_calls[2].status)

        -- 分叉扫描器直接校验：第 1 轮有未结算工具，locate_fork_cutoff 拒绝从第 1 轮之后分叉；App 层对外部会话同样拒绝
        local cutoff_bad = h.Store.locate_fork_cutoff("u-ext-bound", sid, s2.messages[2].id, "after")
        assert.is_nil(cutoff_bad)
        local fork_bad = app2:fork_session({
            session_id = sid,
            anchor_message_id = s2.messages[2].id,
            mode = "after",
        })
        assert.are.equal(error_code.invalid_param, fork_bad.ret)

        -- 紧接发起第 2 轮（边界 #3 新 ask）且正常完成
        h.set_turn_handler(function(_k, _req, run, cb)
            cb.on_text("reply", "恢复完成", "streaming")
            run:mark_terminated("confirmed_exited")
            return { ok = true, text = "恢复完成", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)
        local r2 = app2:chat({ session_id = sid, text = "继续第2轮" })
        assert.are.equal(error_code.succ, r2.ret)
        h.pump()

        -- 模拟崩溃在途（直接写入第 3 轮 ask + tc-3 完成 + tc-4 未完成，无 finish/无 response，验证边界 #4 历史末尾）
        local s_live = app2.sessions[sid]
        s_live:record("ask", {
            run = "run-crash-3",
            message = "msg-a-3",
            user_message = "msg-u-3",
            text = "崩溃轮",
            time = 3000,
            kernel_type = "codex",
            model_id = "gpt-5.4",
            cloud_project = "demo",
            project_id = s_live.project_id,
        })
        s_live:record("external_tool_start",
            { run = "run-crash-3", id = "tc-3", tool = { id = "tc-3", name = "done_before_crash", arguments = "{}" }, time = 3001 })
        s_live:record("external_tool_result",
            { run = "run-crash-3", id = "tc-3", tool = { id = "tc-3", name = "done_before_crash", status = "completed", output = "saved!" }, result = { ok = true, output = "saved!" }, time = 3002 })
        s_live:record("external_tool_start",
            { run = "run-crash-3", id = "tc-4", tool = { id = "tc-4", name = "mid_crash", arguments = "{}" }, time = 3003 })

        local app3 = h.make_app("u-ext-bound")
        h.Store.reload(app3, app3.sessions[sid])
        local s3 = app3.sessions[sid]
        assert.is_false(s3.read_only)
        local crashed_msg = s3.messages[6]
        assert.are.equal("completed", crashed_msg.tool_calls[1].status)
        assert.are.equal("saved!", crashed_msg.tool_calls[1].output)
        assert.are.equal("interrupted", crashed_msg.tool_calls[2].status)
    end)

    it("pending_steers 复用：Codex 运行中原生直发 steer；Agy 运行中排队并在轮末自动续发", function()
        local app = h.make_app("u-ext-steer")
        h.Store.save_cli_auth_kernel(app, "codex", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
            models = { { id = "gpt-5.4", name = "GPT-5.4" } },
            default_model_id = "gpt-5.4",
        })
        h.Store.save_cli_auth_kernel(app, "agy", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
            models = { { id = "gemini-3.1-pro", name = "Gemini" } },
            default_model_id = "gemini-3.1-pro",
        })
        h.Store.restore(app)
        assert.is_true(h.Projects.create_cloud(app, "demo"))

        -- 1. Codex 原生插话：区分 accepted（提交历史）、rejected（不提交历史，回退 pending_steers 续发）与 unconfirmed（报错且不提交不重发）
        local codex_prompts = {}
        local resume_codex = nil
        h.set_turn_handler(function(_k, req, run, cb)
            codex_prompts[#codex_prompts + 1] = req.text
            if #codex_prompts == 1 then
                local co = coroutine.running()
                resume_codex = function() h.skynet.wakeup(co) end
                h.skynet.wait(co)
            end
            cb.on_text("reply", "done:" .. req.text, "streaming")
            run:mark_terminated("confirmed_exited")
            return {
                ok = true,
                text = "done:" .. req.text,
                dispatched_to_remote = true,
                termination_state =
                "confirmed_exited"
            }
        end)
        local rc = app:chat({ kernel_type = "codex", cloud_project = "demo", text = "开始" })
        assert.are.equal(error_code.succ, rc.ret)
        h.pump()
        local c_sid = rc.chat_session.session.id
        local c_sess = app.sessions[c_sid]

        -- 1a. accepted -> 立即提交插话历史且不入 pending_steers
        h.set_steer_handler(function() return true, nil, "accepted" end)
        local st_ok = app:chat({ session_id = c_sid, text = "顺便补注释" })
        assert.are.equal(error_code.succ, st_ok.ret)
        assert.are.equal(0, #c_sess.run.pending_steers)
        assert.are.equal(1, #(c_sess.run.assistant.steers or {}))
        assert.are.equal("顺便补注释", c_sess.run.assistant.steers[1].text)

        -- 1b. unconfirmed -> 报错且既不提交历史，也不入 pending_steers（防重复执行）
        h.set_steer_handler(function() return false, "等待插话确认超时", "unconfirmed" end)
        local st_unc = app:chat({ session_id = c_sid, text = "不确定插话" })
        assert.are.equal(error_code.call_fail, st_unc.ret)
        assert.are.equal(0, #c_sess.run.pending_steers)
        assert.are.equal(1, #(c_sess.run.assistant.steers or {}))

        -- 1c. rejected -> 不提交当前轮历史，回退 pending_steers 在本轮结束后自动续发
        h.set_steer_handler(function() return false, "turn no longer active", "rejected" end)
        local st_rej = app:chat({ session_id = c_sid, text = "被拒后排队续发" })
        assert.are.equal(error_code.succ, st_rej.ret)
        assert.are.equal(1, #c_sess.run.pending_steers)
        assert.are.equal(1, #(c_sess.run.assistant.steers or {}))

        resume_codex()
        h.pump()
        assert.are.same({ "开始", "被拒后排队续发" }, codex_prompts)
        h.set_steer_handler(nil)

        -- 2. Agy 排队 pending_steers 并在轮末自动续发下一轮
        local agy_prompts = {}
        local resume_agy_first = nil
        h.set_turn_handler(function(_k, req, run, cb)
            agy_prompts[#agy_prompts + 1] = req.text
            if #agy_prompts == 1 then
                local co = coroutine.running()
                resume_agy_first = function() h.skynet.wakeup(co) end
                h.skynet.wait(co)
            end
            cb.on_text("reply", "ok:" .. req.text, "streaming")
            run:mark_terminated("confirmed_exited")
            return {
                ok = true,
                text = "ok:" .. req.text,
                dispatched_to_remote = true,
                termination_state =
                "confirmed_exited"
            }
        end)
        local ra = app:chat({ kernel_type = "agy", cloud_project = "demo", text = "第一句" })
        assert.are.equal(error_code.succ, ra.ret)
        h.pump()
        local a_sid = ra.chat_session.session.id
        -- 运行中发送插话 -> 进入 pending_steers
        local q_res = app:chat({ session_id = a_sid, text = "第二句排队" })
        assert.are.equal(error_code.succ, q_res.ret)
        assert.are.equal(1, #app.sessions[a_sid].run.pending_steers)
        -- 放行第一轮 -> 完成后自动拉起第二轮执行 "第二句排队"
        resume_agy_first()
        h.pump()
        assert.are.same({ "第一句", "第二句排队" }, agy_prompts)
    end)

    it("删项目调用 Runtime.release_all 释放全模板，并彻底清理独立 <user>/project-cli-state/<storage_key> 且源码目录零污染", function()
        local app = h.make_app("u-ext-del")
        local ok_c, proj = h.Projects.create_cloud(app, "cleanup-demo")
        assert.is_true(ok_c)
        local proj_root, item = h.Projects.cloud(app, "cleanup-demo", proj.id)

        -- 模拟 Codex 在独立 project-cli-state 写入 SQLite 与日志
        local proj_cli = h.Workspace.ensure_project_cli_state(tmp_root, "u-ext-del", item.storage_key, "codex")
        local sqlite_dir = proj_cli.path .. "/sqlite"
        assert(lfs.mkdir(sqlite_dir))
        local f = assert(io.open(sqlite_dir .. "/state_5.sqlite", "wb"))
        f:write("sqlite-data")
        f:close()

        -- 确认项目源码目录 /workspace 零 SQLite 污染
        assert.is_nil(lfs.attributes(proj_root .. "/.codex"))
        assert.is_nil(lfs.attributes(proj_root .. "/sqlite"))

        -- 删除项目
        local del_res = h.Projects.delete(app, { project_id = proj.id, session_count = 0 })
        assert.are.equal(error_code.succ, del_res.ret)

        -- 1. 确认调用了 Runtime.release_all（全模板释放）
        assert.are.equal(1, #h.release_all_calls)
        assert.are.equal(proj.id, h.release_all_calls[1].binding.project_id)

        -- 2. 确认项目源码目录与独立 project-cli-state/<storage_key> 均彻底清理干净
        assert.is_nil(lfs.attributes(proj_root))
        assert.is_nil(lfs.attributes(h.Workspace.project_cli_state_root(tmp_root, "u-ext-del", item.storage_key)))
    end)

    it("外部内核可操作错误保留精准提示并区分 retryable（过期与锁定不可盲目重试，满容量可重试）", function()
        local Run = require("agent.run")
        local app = h.make_app("u-ext-err")
        assert.is_true(h.Projects.create_cloud(app, "err-demo"))
        h.Store.save_cli_auth_kernel(app, "codex", {
            authorized = true,
            auth_mode = "oauth",
            account_label = "ChatGPT OAuth",
            status = "authorized",
            message = "",
            updated_at = 1000,
            models = { { id = "gpt-5.4", name = "GPT-5.4" } },
            default_model_id = "gpt-5.4",
            quota_summary = "",
        })
        h.Store.restore(app)

        -- 1. cli_auth_expired -> 保留提示且 retryable = false
        h.set_turn_handler(function(_k, _req, run)
            run:mark_terminated("confirmed_exited")
            return {
                ok = false,
                error = Run.error("cli_auth_expired", "授权已过期，请重新登录"),
                error_kind = "cli_auth_expired",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)
        local r1 = app:chat({ kernel_type = "codex", cloud_project = "err-demo", text = "测试过期" })
        assert.are.equal(error_code.succ, r1.ret)
        h.pump()
        local s1 = app.sessions[r1.chat_session.session.id]
        assert.are.equal(enum.message_status.failed, s1.messages[2].status)
        assert.matches("授权已过期", s1.messages[2].error.message)
        assert.is_false(s1.messages[2].error.retryable)

        -- 2. sandbox_capacity_full -> 保留满容量提示且 retryable = true
        h.set_turn_handler(function(_k, _req, run)
            run:mark_terminated("not_started")
            return {
                ok = false,
                error = Run.error("sandbox_capacity_full", "sandbox_capacity_full"),
                error_kind = "sandbox_capacity_full",
                dispatched_to_remote = false,
                termination_state = "not_started",
            }
        end)
        local r2 = app:chat({ session_id = s1.id, text = "测试满容量" })
        assert.are.equal(error_code.succ, r2.ret)
        h.pump()
        assert.matches("沙盒容量已满", s1.messages[4].error.message)
        assert.is_true(s1.messages[4].error.retryable)
    end)

    it("三轮复审 P1：外部内核排队插话合并字节校验（恰好达上限允许、新增超限拒收、编辑超限保留原队列、自动续发失败显式提示）", function()
        local app = h.make_app("u-ext-steer-cap")
        h.Store.save_cli_auth_kernel(app, "agy", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
            models = { { id = "gemini-3.1-pro", name = "Gemini" } },
            default_model_id = "gemini-3.1-pro",
        })
        h.Store.restore(app)
        assert.is_true(h.Projects.create_cloud(app, "demo"))

        local prompts_seen = {}
        local resume_first = nil
        h.set_turn_handler(function(_k, req, run, cb)
            prompts_seen[#prompts_seen + 1] = req.text
            if #prompts_seen == 1 then
                local co = coroutine.running()
                resume_first = function() h.skynet.wakeup(co) end
                h.skynet.wait(co)
            end
            cb.on_text("reply", "ok", "streaming")
            run:mark_terminated("confirmed_exited")
            return { ok = true, text = "ok", dispatched_to_remote = true, termination_state = "confirmed_exited" }
        end)

        local ra = app:chat({ kernel_type = "agy", cloud_project = "demo", text = "轮1" })
        assert.are.equal(error_code.succ, ra.ret)
        h.pump()
        local sid = ra.chat_session.session.id
        local sess = app.sessions[sid]

        -- 1. 新增第 1 条 10,000 字节插话成功
        local s10k = string.rep("a", 10000)
        local q1 = app:chat({ session_id = sid, text = s10k })
        assert.are.equal(error_code.succ, q1.ret)
        assert.are.equal(1, #sess.run.pending_steers)

        -- 2. 新增第 2 条 10,000 字节插话（加 "\n\n" 合并 20,002 > 20,000）-> 直接拒收，保留原队列！
        local q_over = app:chat({ session_id = sid, text = s10k })
        assert.are.equal(error_code.invalid_param, q_over.ret)
        assert.matches("长度上限", q_over.error.message)
        assert.are.equal(1, #sess.run.pending_steers)

        -- 3. 恰好达到 20,000 字节上限（10,000 + 2 + 9,998 = 20,000）-> 允许入队！
        local s9998 = string.rep("b", 9998)
        local q_exact = app:chat({ session_id = sid, text = s9998 })
        assert.are.equal(error_code.succ, q_exact.ret)
        assert.are.equal(2, #sess.run.pending_steers)
        local second_id = sess.run.pending_steers[2].id

        -- 4. 编辑第 2 条使其超限（9,999 字节 -> 合并 20,001 > 20,000）-> 拒收且保留原 9,998 字节内容！
        local ed_over = sess:edit_steer({
            run_id = sess.run.id,
            steer_id = second_id,
            text = string.rep("c", 9999),
        })
        assert.are.equal(error_code.invalid_param, ed_over.ret)
        assert.matches("超过上限", ed_over.error.message)
        assert.are.equal(s9998, sess.run.pending_steers[2].text)

        -- 放行轮 1 -> 恰好 20,000 字节合并续发成功执行
        resume_first()
        h.pump()
        assert.are.equal(2, #prompts_seen)
        assert.are.equal(20000, #prompts_seen[2])
        assert.is_nil(sess:snapshot().recovery_notice)

        -- 5. 自动续发失败场景（本轮 finish 正常落库，随后自动续发 send_message 返回失败）-> 不静默丢弃，明确设置 recovery_notice 提示用户！
        local resume_fail_turn = nil
        h.set_turn_handler(function(_k, _req, run, cb)
            local co = coroutine.running()
            resume_fail_turn = function() h.skynet.wakeup(co) end
            h.skynet.wait(co)
            cb.on_text("reply", "ok-before-fail", "streaming")
            run:mark_terminated("confirmed_exited")
            return {
                ok = true,
                text = "ok-before-fail",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)
        local rf = app:chat({ session_id = sid, text = "准备失败续发" })
        assert.are.equal(error_code.succ, rf.ret)
        h.pump()
        local qf = app:chat({ session_id = sid, text = "会被挡下的续发" })
        assert.are.equal(error_code.succ, qf.ret)
        -- 模拟本轮正常落库完成后，自动续发调用 send_message -> _prepare_turn 失败
        local orig_prepare = sess._prepare_turn
        sess._prepare_turn = function()
            return nil, { ret = error_code.fail, error = { message = "项目存储空间不足" } }
        end
        resume_fail_turn()
        h.pump()
        sess._prepare_turn = orig_prepare
        local snap_after = sess:snapshot()
        assert.is_truthy(snap_after.recovery_notice)
        assert.matches("排队插话自动续发失败", snap_after.recovery_notice)
        assert.matches("项目存储空间不足", snap_after.recovery_notice)
    end)

    it("外部内核代码回滚后在下一轮自动透传环境提醒（支持跨重启且成功后自动消费，不污染用户展示文本）", function()
        local app = h.make_app("u-ext-rb-note")
        h.Store.save_cli_auth_kernel(app, "codex", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
            models = { { id = "gpt-6.3-astra", name = "GPT-6.3-Astra" } },
            default_model_id = "gpt-6.3-astra",
        })
        h.Store.restore(app)
        assert.is_true(h.Projects.create_cloud(app, "demo"))

        local seen_prompts = {}
        local should_fail_next = false
        h.set_turn_handler(function(_k, req, run, cb)
            seen_prompts[#seen_prompts + 1] = req.text
            if should_fail_next then
                should_fail_next = false
                run:mark_terminated("confirmed_exited")
                return {
                    ok = false,
                    error = h.Run.error("cli_transient", "模拟临时失败"),
                    dispatched_to_remote = true,
                    termination_state = "confirmed_exited",
                }
            end
            cb.on_text("reply", "ok", "streaming")
            run:mark_terminated("confirmed_exited")
            return {
                ok = true,
                text = "ok",
                dispatched_to_remote = true,
                termination_state = "confirmed_exited",
            }
        end)

        -- 1. 正常第 1 轮
        local r1 = app:chat({ kernel_type = "codex", cloud_project = "demo", text = "首轮开发" })
        assert.are.equal(error_code.succ, r1.ret)
        h.pump()
        local sid = r1.chat_session.session.id
        assert.are.equal("首轮开发", seen_prompts[1])

        -- 2. 记录一次工作区代码回滚事件并模拟 Agent 重启恢复
        local sess = app.sessions[sid]
        sess:record("rollback", {
            checkpoint_id = "cp-1700000000000-abcdef12",
            backup_checkpoint_id = "cp-1700000001000-12345678",
            restored_count = 2,
            deleted_count = 1,
            time = 4000,
        })
        local app2 = h.make_app("u-ext-rb-note")
        h.Store.reload(app2, app2.sessions[sid])

        -- 3. 重启后第 2 轮故意失败 -> 收到带提醒的 prompt，但因未成功消费，下一轮仍会补发
        should_fail_next = true
        local r2 = app2:chat({ session_id = sid, text = "先检查一下" })
        assert.are.equal(error_code.succ, r2.ret)
        h.pump()
        assert.matches("%[系统环境提醒%]", seen_prompts[2])
        assert.matches("cp%-1700000000000%-abcdef12", seen_prompts[2])
        assert.matches("先检查一下$", seen_prompts[2])
        -- UI 中用户气泡原文不受污染
        local user_msg_2 = app2.sessions[sid].messages[3]
        assert.are.equal("先检查一下", user_msg_2.content)

        -- 4. 第 3 轮成功 -> 再次收到回滚提醒并消费
        local r3 = app2:chat({ session_id = sid, text = "继续修复" })
        assert.are.equal(error_code.succ, r3.ret)
        h.pump()
        assert.matches("%[系统环境提醒%]", seen_prompts[3])
        assert.matches("cp%-1700000000000%-abcdef12", seen_prompts[3])
        assert.matches("继续修复$", seen_prompts[3])

        -- 5. 第 4 轮正常发消息 -> 提醒已消费，不再重复注入
        local r4 = app2:chat({ session_id = sid, text = "最后确认" })
        assert.are.equal(error_code.succ, r4.ret)
        h.pump()
        assert.are.equal("最后确认", seen_prompts[4])
    end)
end)
