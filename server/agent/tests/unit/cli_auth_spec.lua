local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local error_code = require("error_code")

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_copy(val)
    end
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
        if type(cond) == "table" and cond["$exists"] ~= nil then
            local exists = (val ~= nil)
            if exists ~= cond["$exists"] then return false end
        else
            if val ~= cond then return false end
        end
    end
    return true
end

local function create_mock_db()
    local collections = { settings = {}, sessions = {}, history = {} }
    local recorded_ops = {}

    local function col_of(name)
        collections[name] = collections[name] or {}
        return collections[name]
    end

    local db = {
        collections = collections,
        recorded_ops = recorded_ops,
    }

    function db:handle(command, collection, ...)
        recorded_ops[#recorded_ops + 1] = { command = command, collection = collection }
        local col = col_of(collection)
        if command == "find" then
            local filter = select(1, ...)
            local rows = {}
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    rows[#rows + 1] = deep_copy(doc)
                end
            end
            return error_code.succ, rows
        elseif command == "find_one" then
            local filter = select(1, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    return error_code.succ, deep_copy(doc)
                end
            end
            return error_code.succ, nil
        elseif command == "store_fields" then
            local key, fields = select(1, ...), select(2, ...)
            local found = nil
            for _, doc in pairs(col) do
                if matches_filter(doc, key) then
                    found = doc
                    break
                end
            end
            if not found then
                found = deep_copy(key)
                col[found._id or tostring(#col + 1)] = found
            end
            for fk, fv in pairs(fields or {}) do
                set_dot(found, fk, fv)
            end
            return error_code.succ, 1
        elseif command == "update_fields" then
            local filter, fields = select(1, ...), select(2, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for fk, fv in pairs(fields or {}) do
                        set_dot(doc, fk, fv)
                    end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        elseif command == "clear_field_if" then
            local filter, unset_fields, set_fields = select(1, ...), select(2, ...), select(3, ...)
            for _, doc in pairs(col) do
                if matches_filter(doc, filter) then
                    for uk, uv in pairs(unset_fields or {}) do
                        local field = type(uk) == "number" and uv or uk
                        unset_dot(doc, field)
                    end
                    for sk, sv in pairs(set_fields or {}) do
                        set_dot(doc, sk, sv)
                    end
                    return error_code.succ, 1
                end
            end
            return error_code.succ, 0
        end
        error("unsupported mock db command: " .. tostring(command))
    end

    return db
end

local function create_env(tmp_root)
    local ready_queue = {}
    local timers = {}
    local db = create_mock_db()
    local logs = { info = {}, failure = {} }
    local open_stream_calls = {}
    local release_confirm_calls = {}
    local open_stream_handler = nil
    local release_confirm_handler = nil
    local next_rand = 0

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

    local function fire_timers()
        local pending = timers
        timers = {}
        for _, fn in ipairs(pending) do
            fn()
        end
        pump()
    end

    local skynet_mock = {
        now = function() return 100 end,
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
        timeout = function(_ticks, fn)
            timers[#timers + 1] = fn
        end,
    }

    local runtime_mock = {
        open_stream = function(cfg, opts)
            open_stream_calls[#open_stream_calls + 1] = { cfg = cfg, opts = opts }
            if open_stream_handler then
                return open_stream_handler(cfg, opts)
            end
            return nil, {
                error_kind = "runtime_unavailable",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "no mock handler",
            }
        end,
        release_and_confirm = function(params, cfg)
            release_confirm_calls[#release_confirm_calls + 1] = { params = params, cfg = cfg }
            if release_confirm_handler then
                return release_confirm_handler(params, cfg)
            end
            return "unconfirmed", "no mock handler"
        end,
    }

    local scope = Scope.new({
        skynet = skynet_mock,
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
        rpc = {
            call_timeout = function(_ticks, target, command, collection, ...)
                assert(target == ".database")
                return db:handle(command, collection, ...)
            end,
        },
        log = {
            info = function(tag, action, fmt, ...)
                logs.info[#logs.info + 1] = string.format("%s:%s:" .. tostring(fmt or ""), tag, action, ...)
            end,
            failure = function(tag, action, err)
                logs.failure[#logs.failure + 1] = tostring(tag) .. ":" .. tostring(action) .. ":" .. tostring(err)
            end,
        },
        ["etc.cfg"] = {
            agent = {
                tools = {
                    sandbox_addr = "127.0.0.1:18091",
                    workspace_root = tmp_root,
                    app_id = "agent",
                    timeout_ms = 60000,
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
        ["agent.tools.runtime"] = runtime_mock,
        ["agent.cli_auth"] = false,
        ["agent.persistence"] = false,
    })

    local CliAuth = require("agent.cli_auth")
    local Store = require("agent.persistence")

    local function make_app(user_id)
        local published = {}
        local app = {
            identity = { user_id = user_id, username = user_id .. "_name" },
            sessions = {},
            session_order = {},
            project_catalog = { records = {} },
            custom_skills = {},
            cli_auth_status = CliAuth.default_status(),
            cli_auth_state = CliAuth.new_runtime_state(),
            closed = false,
            published = published,
            publish = function(_self, name, payload)
                published[#published + 1] = { name = name, payload = deep_copy(payload) }
            end,
        }
        Store.restore(app)
        return app
    end

    local function make_fake_handle(spec)
        spec = spec or {}
        local waiters = {}
        local handle = {
            instance_meta = spec.instance_meta or {
                lease_hash = "lh-auth",
                pod_name = "sb-agent-auth-1",
                pod_uid = "uid-auth-1",
            },
            dispatched_to_remote = true,
            done = spec.done == true,
            cli_exit_code = spec.cli_exit_code or 0,
            exit_code = spec.exit_code or 0,
            exec_terminated_ok = spec.exec_terminated_ok ~= false,
            timed_out = false,
            sandbox_error = nil,
            stdin_written = {},
            stdin_closed = false,
            terminated = false,
        }
        function handle:write_stdin(data)
            self.stdin_written[#self.stdin_written + 1] = data
            if spec.on_write_stdin then spec.on_write_stdin(self, data) end
            return true
        end

        function handle:close_stdin()
            self.stdin_closed = true
            if spec.on_close_stdin then spec.on_close_stdin(self) end
        end

        function handle:terminate()
            self.terminated = true
            self:finish(125, false)
        end

        function handle:finish(cli_code, confirmed)
            if self.done then return end
            self.cli_exit_code = cli_code
            self.exec_terminated_ok = (confirmed ~= false)
            self.exit_code = (confirmed ~= false) and 0 or 125
            self.done = true
            local list = waiters
            waiters = {}
            for _, co in ipairs(list) do
                skynet_mock.wakeup(co)
            end
        end

        function handle:wait()
            while not self.done do
                waiters[#waiters + 1] = coroutine.running()
                skynet_mock.wait()
            end
            return true
        end

        function handle:is_confirmed_exited()
            return self.done and self.exec_terminated_ok and self.exit_code == 0 and not self.timed_out
        end

        return handle
    end

    return {
        scope = scope,
        db = db,
        logs = logs,
        CliAuth = CliAuth,
        Store = Store,
        make_app = make_app,
        make_fake_handle = make_fake_handle,
        open_stream_calls = open_stream_calls,
        release_confirm_calls = release_confirm_calls,
        set_open_stream = function(fn) open_stream_handler = fn end,
        set_release_confirm = function(fn) release_confirm_handler = fn end,
        pump = pump,
        fire_timers = fire_timers,
        skynet = skynet_mock,
    }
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

describe("agent.database clear_field_if 与 agent.cli_auth 授权及 Codex 锁管理", function()
    local tmp_root
    local env

    before_each(function()
        tmp_root = "/tmp/skynet-cli-auth-spec-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(tmp_root))
        env = create_env(tmp_root)
    end)

    after_each(function()
        env.scope:restore()
        remove_dir_recursive(tmp_root)
    end)

    it("Database:clear_field_if 使用条件 $unset 且 upsert=false/multi=false，拒绝非法参数", function()
        local captured = nil
        local db_scope = Scope.new({
            bson = {
                encode = function(v) return v end,
                encode_order = function(...) return { ... } end,
            },
            log = { info = function() end, failure = function() end },
            ["database.base"] = {
                commands = {},
                write = function(_self, cmd, col, field, entry)
                    captured = { cmd = cmd, col = col, field = field, entry = entry }
                    return 1, 1
                end,
            },
            database = false,
        })
        local ok_test, test_err = pcall(function()
            local Database = require("database")
            assert.is_true(Database.commands.clear_field_if)
            local matched, modified = Database:clear_field_if(nil, "settings",
                { _id = "u1/cli_auth_status", ["codex.active_exec.exec_id"] = "exec-1" },
                { ["codex.active_exec"] = "" },
                { ["codex.updated_at"] = 12345 })
            assert.are.equal(1, matched)
            assert.are.equal(1, modified)
            assert.are.equal("update", captured.cmd)
            assert.are.equal("settings", captured.col)
            assert.is_false(captured.entry.upsert)
            assert.is_false(captured.entry.multi)
            assert.are.equal("", captured.entry.u["$unset"]["codex.active_exec"])
            assert.are.equal(12345, captured.entry.u["$set"]["codex.updated_at"])

            assert.has_error(function()
                Database:clear_field_if(nil, "settings", {}, { ["codex.active_exec"] = "" })
            end)
            assert.has_error(function()
                Database:clear_field_if(nil, "settings", { _id = "x" }, {})
            end)
        end)
        db_scope:restore()
        assert(ok_test, test_err)
    end)

    it("快照与状态查询零沙盒调用；条件 $unset 彻底删字段且拒绝不匹配 exec_id", function()
        local app = env.make_app("user-1")
        local res = env.CliAuth.status(app)
        assert.are.equal(error_code.succ, res.ret)
        assert.are.equal(2, #res.kernels)
        assert.are.equal(0, #env.open_stream_calls)
        assert.are.equal(0, #env.release_confirm_calls)

        -- 写入 active_exec
        assert.is_true(env.Store.set_codex_active_exec_if_absent(app, {
            exec_id = "exec-A",
            state = "starting",
            template_name = "codex-rw",
            lease_key = "proj-1",
            lease_hash = "",
            started_at = 1000,
        }))
        -- 不匹配 exec_id 拒绝清除
        assert.is_false(env.Store.clear_codex_active_exec_if(app, "exec-B"))
        local doc_before = env.Store.get_cli_auth_doc(app)
        assert.are.equal("exec-A", doc_before.codex.active_exec.exec_id)

        -- 匹配 exec_id 条件 $unset 彻底删除
        assert.is_true(env.Store.clear_codex_active_exec_if(app, "exec-A"))
        local doc_after = env.Store.get_cli_auth_doc(app)
        assert.is_nil(doc_after.codex.active_exec)

        -- 模拟 Agent 重启回读确认字段彻底消失
        local restarted = env.make_app("user-1")
        assert.is_nil(restarted.cli_auth_status.codex.active_exec)
        assert.are.equal(0, #env.open_stream_calls)
    end)

    it("A 持有时 B 排队主动取消返 not_started 且绝不清 A 锁；设置页刷新/登出立刻报忙", function()
        local app = env.make_app("user-2")

        local slot_a, err_a = env.CliAuth.acquire_codex_single_slot(app, { kind = "turn", blocking = true })
        assert.is_nil(err_a)
        assert.is_true(slot_a:prewrite_starting({ template_name = "codex-rw", lease_key = "k-proj" }))
        assert.is_true(slot_a:mark_running({
            lease_hash = "lh-a",
            pod_name = "sb-codex-a",
            pod_uid = "uid-a",
        }))

        -- 设置页刷新与登出立刻返回 server_busy，不排队、不启沙盒
        local ref_res = env.CliAuth.refresh(app, { kernel_type = "codex" })
        assert.are.equal(error_code.server_busy, ref_res.ret)
        local out_res = env.CliAuth.logout(app, { kernel_type = "codex" })
        assert.are.equal(error_code.server_busy, out_res.ret)
        assert.are.equal(0, #env.open_stream_calls)

        -- 协程 B 排队等待，随后主动取消
        local run_b = { cancelled = false, executions = {} }
        local slot_b, err_b
        env.skynet.fork(function()
            slot_b, err_b = env.CliAuth.acquire_codex_single_slot(app, {
                kind = "turn",
                blocking = true,
                run = run_b,
            })
        end)
        env.pump()
        assert.is_nil(slot_b)
        assert.is_nil(err_b)

        -- 取消 B：通过 run_b.executions 唤醒并退出等待
        run_b.cancelled = true
        for id, adapter in pairs(run_b.executions) do
            adapter:terminate(id)
        end
        env.pump()

        assert.is_nil(slot_b)
        assert.are.equal("cancelled", err_b.error_kind)
        assert.are.equal("not_started", err_b.termination_state)
        assert.is_false(err_b.dispatched_to_remote)

        -- A 的内存锁与 DB 锁均丝毫未损！
        assert.are.equal(slot_a.exec_id, app.cli_auth_state.codex_owner.exec_id)
        local db_doc = env.Store.get_cli_auth_doc(app)
        assert.are.equal(slot_a.exec_id, db_doc.codex.active_exec.exec_id)
        assert.are.equal("running", db_doc.codex.active_exec.state)

        -- A 正常释放后彻底清零
        assert.is_true(slot_a:release_clean())
        local db_after = env.Store.get_cli_auth_doc(app)
        assert.is_nil(db_after.codex.active_exec)
    end)

    it("崩溃重启区分 starting 与 running：starting 安全清零，running 持续拦截直至确认销毁解锁", function()
        -- 1. starting 状态崩溃重启 -> 安全清零并放行
        local app1 = env.make_app("user-crash")
        local s1 = env.CliAuth.acquire_codex_single_slot(app1, { kind = "turn", blocking = true })
        assert.is_true(s1:prewrite_starting({ template_name = "codex-rw", lease_key = "k-1" }))

        -- 模拟 Agent 崩溃重启（全新 App 实例，内存 codex_owner 为 nil）
        local app_after_starting = env.make_app("user-crash")
        assert.are.equal("starting", app_after_starting.cli_auth_status.codex.active_exec.state)
        local s2, err2 = env.CliAuth.acquire_codex_single_slot(app_after_starting, { kind = "turn", blocking = false })
        assert.is_nil(err2)
        assert.is_truthy(s2)
        assert.are.equal(0, #env.release_confirm_calls)
        assert.is_true(s2:release_clean())

        -- 2. running 状态（含精确 pod_name/pod_uid）崩溃重启 -> fail-closed 拦截全部入口
        local s3 = env.CliAuth.acquire_codex_single_slot(app_after_starting, { kind = "turn", blocking = true })
        assert.is_true(s3:prewrite_starting({ template_name = "codex-rw", lease_key = "k-2" }))
        assert.is_true(s3:mark_running({
            lease_hash = "lh-2",
            pod_name = "sb-agent-codex-2",
            pod_uid = "uid-codex-2",
        }))

        -- 模拟 Agent 重启与 Sandbox Manager 重启
        local app_restarted = env.make_app("user-crash")
        local view = env.CliAuth.view_kernel(app_restarted, "codex")
        assert.are.equal("locked_unconfirmed", view.status)
        assert.are.equal("sb-agent-codex-2", view.active_exec.pod_name)

        -- 聊天/编排、登录、刷新、登出全部被拦截
        local _, turn_err = env.CliAuth.acquire_codex_single_slot(app_restarted, { kind = "turn", blocking = true })
        assert.are.equal("codex_locked_unconfirmed", turn_err.error_kind)
        assert.are.equal(error_code.fail,
            env.CliAuth.start(app_restarted, { kernel_type = "codex", auth_mode = "oauth" }).ret)
        assert.are.equal(error_code.fail, env.CliAuth.refresh(app_restarted, { kernel_type = "codex" }).ret)
        assert.are.equal(error_code.fail, env.CliAuth.logout(app_restarted, { kernel_type = "codex" }).ret)

        -- 首次核查仍返回 unconfirmed -> 严禁强制解锁，保持 unconfirmed 继续阻断
        env.set_release_confirm(function(params)
            assert.are.equal("codex-rw", params.template)
            assert.are.equal("k-2", params.lease_key)
            assert.are.equal("sb-agent-codex-2", params.pod_name)
            assert.are.equal("uid-codex-2", params.pod_uid)
            return "unconfirmed", "still terminating"
        end)
        local rec1 = env.CliAuth.recover_lock(app_restarted, { kernel_type = "codex" })
        assert.are.equal(error_code.call_fail, rec1.ret)
        assert.are.equal("unconfirmed", rec1.state)
        local doc_still_locked = env.Store.get_cli_auth_doc(app_restarted)
        assert.are.equal("unconfirmed", doc_still_locked.codex.active_exec.state)
        local _, still_err = env.CliAuth.acquire_codex_single_slot(app_restarted, { kind = "turn", blocking = false })
        assert.are.equal("codex_locked_unconfirmed", still_err.error_kind)

        -- 再次核查返回 confirmed_destroyed -> 按 exec_id 条件 $unset 解锁
        env.set_release_confirm(function()
            return "confirmed_destroyed", nil
        end)
        local rec2 = env.CliAuth.recover_lock(app_restarted, { kernel_type = "codex" })
        assert.are.equal(error_code.succ, rec2.ret)
        assert.are.equal("confirmed_destroyed", rec2.state)
        assert.is_nil(env.Store.get_cli_auth_doc(app_restarted).codex.active_exec)

        -- 重启后确认彻底解锁并可重新获取槽位
        local app_final = env.make_app("user-crash")
        local s4, err4 = env.CliAuth.acquire_codex_single_slot(app_final, { kind = "turn", blocking = false })
        assert.is_nil(err4)
        assert.is_truthy(s4)
        assert.is_true(s4:release_clean())
    end)

    it("运行期 mark_expired 直接落库标未授权且零沙盒调用", function()
        local app = env.make_app("user-exp")
        env.Store.save_cli_auth_kernel(app, "codex", {
            authorized = true,
            auth_mode = "oauth",
            account_label = "ChatGPT",
            status = "authorized",
            message = "",
            updated_at = 100,
            models = { { id = "gpt-5", name = "GPT-5" } },
            default_model_id = "gpt-5",
            quota_summary = "",
        })
        env.Store.restore(app)
        assert.is_true(app.cli_auth_status.codex.authorized)

        env.CliAuth.mark_expired(app, "codex", "登录凭据已失效")
        assert.are.equal(0, #env.open_stream_calls)
        assert.is_false(app.cli_auth_status.codex.authorized)
        assert.are.equal("expired", app.cli_auth_status.codex.status)
        local db_doc = env.Store.get_cli_auth_doc(app)
        assert.is_false(db_doc.codex.authorized)
        assert.are.equal("expired", db_doc.codex.status)
        assert.are.equal("AgentCliAuthUpdatedNtf", app.published[#app.published].name)
    end)

    it("模拟密钥 FAKE_SECRET_TOKEN 注入授权流程，断言日志、推送、返回与数据库零泄露", function()
        local secret = "FAKE_SECRET_TOKEN"
        local app = env.make_app("user-sec")
        local responses = {}

        -- 1. Codex API Key 授权（沙盒 stderr 混入 secret，登录成功 + 探测成功）
        local call_idx = 0
        env.set_open_stream(function(_cfg, opts)
            assert.is_true(opts.suppress_raw_stderr_log)
            call_idx = call_idx + 1
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-sec",
                    pod_name = "sb-sec-" .. call_idx,
                    pod_uid = "uid-sec-" .. call_idx,
                }))
            end
            if opts.on_stderr then
                opts.on_stderr("debug leak: " .. secret .. "\n")
            end
            if call_idx == 1 then
                -- codex login --with-api-key
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            else
                -- codex app-server probe（验证严格等待 initialize 响应后才发送 method="initialized" 与 account/read）
                local seen_methods = {}
                local h = env.make_fake_handle({
                    done = false,
                    cli_exit_code = 0,
                    on_write_stdin = function(self, data)
                        for line in data:gmatch("[^\n]+") do
                            local msg = cjson.decode(line)
                            seen_methods[#seen_methods + 1] = msg.method
                            if msg.method == "account/read" then
                                env.skynet.fork(function()
                                    opts.on_stdout(cjson.encode({
                                        jsonrpc = "2.0",
                                        id = 2,
                                        result = { account = { type = "apiKey" } },
                                    }) .. "\n")
                                end)
                            elseif msg.method == "model/list" then
                                env.skynet.fork(function()
                                    opts.on_stdout(cjson.encode({
                                        jsonrpc = "2.0",
                                        id = 3,
                                        result = {
                                            data = {
                                                {
                                                    id = "gpt-5.4",
                                                    displayName = "GPT-5.4",
                                                    supportedReasoningEfforts = { "low", "medium", "high" },
                                                    inputModalities = { "text", "image" },
                                                    contextWindow = 272000,
                                                },
                                            },
                                        },
                                    }) .. "\n")
                                    opts.on_stdout(cjson.encode({
                                        jsonrpc = "2.0",
                                        id = 4,
                                        result = { rateLimits = { planType = "api" } },
                                    }) .. "\n")
                                    self:finish(0, true)
                                end)
                            end
                        end
                    end,
                })
                -- initial_stdin 只应发送 initialize，绝不提前发 notifications/initialized 或 account/read
                local init_lines = {}
                for line in opts.task.initial_stdin:gmatch("[^\n]+") do
                    init_lines[#init_lines + 1] = cjson.decode(line).method
                end
                assert.are.same({ "initialize" }, init_lines)
                env.skynet.fork(function()
                    opts.on_stdout(cjson.encode({
                        jsonrpc = "2.0",
                        id = 1,
                        result = { userAgent = "codex/0.180.0" },
                    }) .. "\n")
                end)
                h.seen_methods = seen_methods
                return h, nil
            end
        end)

        local r1
        env.skynet.fork(function()
            r1 = env.CliAuth.start(app, {
                kernel_type = "codex",
                auth_mode = "api_key",
                api_key = "sk-" .. secret,
            })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r1.ret)
        assert.is_true(r1.status.authorized)
        assert.are.equal("api_key", r1.status.auth_mode)
        assert.are.equal("gpt-5.4", r1.status.default_model_id)
        responses[#responses + 1] = r1

        -- 2. API Key 模式下与授权变更统一走 single_wal 单并发互斥（活跃轮次期间 logout/refresh/start 立即报 server_busy）
        local k1, e1 = env.CliAuth.acquire_kernel_slot(app, "codex", { kind = "turn", blocking = false })
        assert.is_nil(e1)
        assert.are.equal("single_wal", k1.mode)
        local k2, e2 = env.CliAuth.acquire_kernel_slot(app, "codex", { kind = "turn", blocking = false })
        assert.is_nil(k2)
        assert.are.equal("codex_busy", e2.error_kind)
        assert.are.equal(error_code.server_busy, env.CliAuth.logout(app, { kernel_type = "codex" }).ret)
        assert.are.equal(error_code.server_busy, env.CliAuth.refresh(app, { kernel_type = "codex" }).ret)
        assert.are.equal(error_code.server_busy,
            env.CliAuth.start(app, { kernel_type = "codex", auth_mode = "oauth" }).ret)
        k1:release_clean()

        -- 3. Agy ADC 失败场景（adc_json 与 stderr 均含 secret）
        env.set_open_stream(function(_cfg, opts)
            assert.is_true(opts.suppress_raw_stderr_log)
            if opts.on_stderr then opts.on_stderr("adcAuth failed: " .. secret .. "\n") end
            return env.make_fake_handle({ done = true, cli_exit_code = 1 }), nil
        end)
        local r2
        env.skynet.fork(function()
            r2 = env.CliAuth.start(app, {
                kernel_type = "agy",
                auth_mode = "adc",
                adc_json = cjson.encode({ type = "authorized_user", client_secret = secret }),
            })
        end)
        env.pump()
        assert.are.equal(error_code.fail, r2.ret)
        responses[#responses + 1] = r2

        -- 4. Agy OAuth 交互流（stderr 含 secret，submit_code 含 secret）
        local agy_login_handle = nil
        local agy_step = 0
        env.set_open_stream(function(_cfg, opts)
            assert.is_true(opts.suppress_raw_stderr_log)
            agy_step = agy_step + 1
            if agy_step == 1 then
                agy_login_handle = env.make_fake_handle({
                    done = false,
                    on_write_stdin = function(self)
                        self:finish(0, true)
                    end,
                })
                env.skynet.fork(function()
                    opts.on_stderr("Open https://accounts.google.com/o/oauth2/auth?client=1 " .. secret .. "\n")
                end)
                return agy_login_handle, nil
            elseif agy_step == 2 then
                -- agy login --status
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            elseif agy_step == 3 then
                -- agy models
                env.skynet.fork(function()
                    opts.on_stdout("gemini-3.1-pro  Gemini 3.1 Pro\n")
                end)
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            else
                -- agy usage --json
                env.skynet.fork(function()
                    opts.on_stdout('{"gemini-5h":{"remainingPercent":98}}')
                end)
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            end
        end)

        local r3, r4
        env.skynet.fork(function()
            r3 = env.CliAuth.start(app, { kernel_type = "agy", auth_mode = "oauth" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r3.ret)
        assert.are.equal("https://accounts.google.com/o/oauth2/auth?client=1", r3.verification_url)
        assert.is_true(r3.needs_callback_code)
        responses[#responses + 1] = r3

        env.skynet.fork(function()
            r4 = env.CliAuth.submit_code(app, {
                kernel_type = "agy",
                flow_id = r3.flow_id,
                code = "4/" .. secret,
            })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r4.ret)
        assert.is_false(agy_login_handle.stdin_closed, "submit_code 不应提前关闭 stdin 触发 3 秒孤儿强杀")
        assert.is_true(r4.status.authorized)
        assert.are.equal("oauth", r4.status.auth_mode)
        responses[#responses + 1] = r4

        -- 全面扫描日志、推送、返回值、MongoDB 集合：secret 零出现！
        local serialized = table.concat({
            cjson.encode(env.logs),
            cjson.encode(app.published),
            cjson.encode(responses),
            cjson.encode(env.db.collections),
        }, "\n")
        assert.is_nil(serialized:find(secret, 1, true), "敏感密钥不应出现在日志、推送、返回值或数据库中")
    end)

    it("跨用户完全隔离：用户 A 锁定绝不影响用户 B，用户 B 无法读取或清除用户 A 锁", function()
        local app_a = env.make_app("user-A")
        local app_b = env.make_app("user-B")

        local slot_a = env.CliAuth.acquire_codex_single_slot(app_a, { kind = "turn", blocking = false })
        assert.is_true(slot_a:prewrite_starting({ template_name = "codex-rw", lease_key = "k-a" }))
        assert.is_true(slot_a:mark_running({
            lease_hash = "lh-a",
            pod_name = "sb-a",
            pod_uid = "uid-a",
        }))

        -- 模拟 A 崩溃重启进入锁定
        local app_a_restarted = env.make_app("user-A")
        assert.are.equal("locked_unconfirmed", env.CliAuth.view_kernel(app_a_restarted, "codex").status)

        -- 用户 B 状态正常，可独立获取和释放锁，且 recover_lock 不会碰用户 A
        assert.are.equal("unauthorized", env.CliAuth.view_kernel(app_b, "codex").status)
        local rec_b = env.CliAuth.recover_lock(app_b, { kernel_type = "codex" })
        assert.are.equal("cleared", rec_b.state)
        assert.are.equal(0, #env.release_confirm_calls)

        local slot_b, err_b = env.CliAuth.acquire_codex_single_slot(app_b, { kind = "turn", blocking = false })
        assert.is_nil(err_b)
        assert.is_truthy(slot_b)
        assert.is_true(slot_b:release_clean())

        -- 用户 A 仍处于锁定
        assert.are.equal("running", env.Store.get_cli_auth_doc(app_a_restarted).codex.active_exec.state)
    end)

    it("cli-auth 通道名与挂载声明与 deploy.json 100% 一致", function()
        local f = io.open("deploy/deploy.json", "rb")
        assert.is_truthy(f)
        local raw = f:read("*a")
        f:close()
        assert.is_string(raw)
        local deploy_doc = cjson.decode(raw)
        local tpl_def = deploy_doc.sandboxes.templates["cli-auth"]
        assert.is_table(tpl_def)

        local app = env.make_app("u-auth-channel")
        env.set_open_stream(function(_cfg, opts)
            assert.are.equal("cli-auth", opts.template)
            assert.is_table(tpl_def.channels[opts.channel],
                "cli-auth 模板未声明通道: " .. tostring(opts.channel))
            assert.is_string(opts.mount_subpaths["cli-state"])
            return nil, { error_kind = "runtime_unavailable", message = "stop" }
        end)

        env.skynet.fork(function()
            env.CliAuth.start(app, { kernel_type = "agy", auth_mode = "oauth" })
        end)
        env.pump()
        env.skynet.fork(function()
            env.CliAuth.refresh(app, { kernel_type = "agy" })
        end)
        env.pump()
        assert.are.equal(2, #env.open_stream_calls)
    end)

    it("P1-5 OAuth URL 完整行缓冲解析：保留百分号编码、跨分片不截断、严检官方主机名并拒绝任意 HTTPS 兜底", function()
        -- 1. Agy: 首个分片混入任意钓鱼 HTTPS（含查询串伪装）与半截 Google URL，完整换行后精准提取完整 %3A%2F%2F URL
        local app_a = env.make_app("u-oauth-url-agy")
        local agy_h = nil
        env.set_open_stream(function(_cfg, opts)
            agy_h = env.make_fake_handle({ done = false })
            env.skynet.fork(function()
                opts.on_stderr("Ignore https://evil.example.com/auth?next=accounts.google.com\n")
                opts.on_stderr("Visit: https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https%3A%2F%2F")
                opts.on_stderr("localhost%3A8085%2Fcallback&scope=openid%20email.\n")
            end)
            return agy_h, nil
        end)
        local r_a
        env.skynet.fork(function()
            r_a = env.CliAuth.start(app_a, { kernel_type = "agy", auth_mode = "oauth" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r_a.ret)
        assert.are.equal(
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https%3A%2F%2Flocalhost%3A8085%2Fcallback&scope=openid%20email",
            r_a.verification_url
        )
        agy_h:finish(1, true)
        env.pump()

        -- 2. Codex: 仅存在非官方 HTTPS 地址时严禁兜底返回该地址
        local app_c = env.make_app("u-oauth-url-codex")
        local codex_h = nil
        env.set_open_stream(function(_cfg, opts)
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-url",
                    pod_name = "sb-url-1",
                    pod_uid = "uid-url-1",
                }))
            end
            codex_h = env.make_fake_handle({ done = false })
            env.skynet.fork(function()
                opts.on_stderr("See docs at https://evil.example.com/device?host=auth.openai.com\n")
                opts.on_stderr("Code: ABCD-1234\n")
                env.fire_timers()
            end)
            return codex_h, nil
        end)
        local r_c
        env.skynet.fork(function()
            r_c = env.CliAuth.start(app_c, { kernel_type = "codex", auth_mode = "oauth" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r_c.ret)
        assert.are.equal("", r_c.verification_url)
        assert.are.equal("ABCD-1234", r_c.user_code)
        codex_h:finish(1, true)
        env.pump()
    end)

    it("P1-6 凭据变更原子性与诚实结果：ADC 验证失败保留旧 adc.json；OAuth 探测失败绝不标已授权；Agy/Codex 登出失败或满容绝不伪报成功", function()
        local Workspace = require("agent.workspace")
        local app = env.make_app("u-cred-atomic")

        -- 1. 预置有效的旧 adc.json 与已授权状态
        local cli_dir = Workspace.ensure_cli_state(tmp_root, "u-cred-atomic", "agy")
        local adc_path = cli_dir.path .. "/adc.json"
        local old_adc = cjson.encode({ type = "authorized_user", tag = "old-good" })
        do
            local f = assert(io.open(adc_path, "wb"))
            f:write(old_adc)
            f:close()
        end
        env.Store.save_cli_auth_kernel(app, "agy", {
            authorized = true,
            auth_mode = "adc",
            account_label = "GCP ADC",
            status = "authorized",
            message = "",
            updated_at = 1000,
            models = { { id = "gemini-2.5-pro", name = "Gemini 2.5 Pro" } },
            default_model_id = "gemini-2.5-pro",
        })
        env.Store.restore(app)

        -- 提交无效新 ADC -> 必须经临时路径校验，失败后清理临时文件且旧 adc.json 完好无损！
        local probed_env = nil
        env.set_open_stream(function(_cfg, opts)
            probed_env = opts.task.env
            return env.make_fake_handle({ done = true, cli_exit_code = 1 }), nil
        end)
        local bad_adc
        env.skynet.fork(function()
            bad_adc = env.CliAuth.start(app, {
                kernel_type = "agy",
                auth_mode = "adc",
                adc_json = cjson.encode({ type = "authorized_user", tag = "new-bad" }),
            })
        end)
        env.pump()
        assert.are.equal(error_code.fail, bad_adc.ret)
        local found_pending_env = false
        for _, item in ipairs(probed_env or {}) do
            if item:find("GOOGLE_APPLICATION_CREDENTIALS=/cli-state/adc.json.pending.", 1, true) then
                found_pending_env = true
            end
        end
        assert.is_true(found_pending_env)
        local f_after = assert(io.open(adc_path, "rb"))
        local content_after = f_after:read("*a")
        f_after:close()
        assert.are.equal(old_adc, content_after)
        assert.is_true(app.cli_auth_status.agy.authorized)
        for name in lfs.dir(cli_dir.path) do
            assert.is_nil(name:find("pending", 1, true))
        end

        -- 2. OAuth 登录退出码 0 但后续探测失败（满容/未授权）-> 绝不标 authorized=true，推送 flow_state="failed"
        local app_o = env.make_app("u-oauth-probe-fail")
        local step = 0
        env.set_open_stream(function(_cfg, opts)
            step = step + 1
            if step == 1 then
                local h = env.make_fake_handle({
                    done = false,
                    on_write_stdin = function(self) self:finish(0, true) end,
                })
                env.skynet.fork(function()
                    opts.on_stderr("Open https://accounts.google.com/o/oauth2/auth?client=1\n")
                end)
                return h, nil
            end
            return nil, {
                error_kind = "sandbox_capacity_full",
                capacity_full = true,
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "sandbox_capacity_full",
            }
        end)
        local r_start, r_sub
        env.skynet.fork(function()
            r_start = env.CliAuth.start(app_o, { kernel_type = "agy", auth_mode = "oauth" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r_start.ret)
        env.skynet.fork(function()
            r_sub = env.CliAuth.submit_code(app_o, {
                kernel_type = "agy",
                flow_id = r_start.flow_id,
                code = "4/fake-code",
            })
        end)
        env.pump()
        assert.are.equal(error_code.fail, r_sub.ret)
        assert.is_false(app_o.cli_auth_status.agy.authorized)
        assert.are.equal("failed", app_o.published[#app_o.published].payload.flow_state)

        -- 3. Agy & Codex OAuth 登出遇满容/非零失败 -> 严禁伪报成功，严禁误删凭据或清空已授权状态
        local app_out = env.make_app("u-logout-fail")
        env.Store.save_cli_auth_kernel(app_out, "agy", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
        })
        env.Store.save_cli_auth_kernel(app_out, "codex", {
            authorized = true,
            auth_mode = "oauth",
            status = "authorized",
        })
        env.Store.restore(app_out)
        local codex_dir = Workspace.ensure_cli_state(tmp_root, "u-logout-fail", "codex")
        local codex_auth_path = codex_dir.path .. "/auth.json"
        do
            local f = assert(io.open(codex_auth_path, "wb"))
            f:write('{"tokens":{}}')
            f:close()
        end

        -- 3a. 满容拒收 -> 返回 server_busy，保留状态与 auth.json
        env.set_open_stream(function()
            return nil, {
                error_kind = "sandbox_capacity_full",
                capacity_full = true,
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "sandbox_capacity_full",
            }
        end)
        assert.are.equal(error_code.server_busy, env.CliAuth.logout(app_out, { kernel_type = "agy" }).ret)
        assert.is_true(app_out.cli_auth_status.agy.authorized)
        assert.are.equal(error_code.server_busy, env.CliAuth.logout(app_out, { kernel_type = "codex" }).ret)
        assert.is_true(app_out.cli_auth_status.codex.authorized)
        assert.are.equal("file", lfs.attributes(codex_auth_path, "mode"))

        -- 3b. 命令退出非零 -> 返回 call_fail，保留状态与 auth.json
        env.set_open_stream(function(_cfg, opts)
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-out",
                    pod_name = "sb-out-1",
                    pod_uid = "uid-out-1",
                }))
            end
            return env.make_fake_handle({ done = true, cli_exit_code = 1 }), nil
        end)
        assert.are.equal(error_code.call_fail, env.CliAuth.logout(app_out, { kernel_type = "agy" }).ret)
        assert.is_true(app_out.cli_auth_status.agy.authorized)
        assert.are.equal(error_code.call_fail, env.CliAuth.logout(app_out, { kernel_type = "codex" }).ret)
        assert.is_true(app_out.cli_auth_status.codex.authorized)
        assert.are.equal("file", lfs.attributes(codex_auth_path, "mode"))
    end)

    it("二轮复审回归 P1-1 & P1-2：Codex 单槽在目录创建/配置写入/预写异常时自动释放且故障恢复后无需重启即可复用；派发后异常保留 unconfirmed；OAuth 落库失败绝不发 completed",
        function()
            local Workspace = require("agent.workspace")
            local filesystem = require("agent_filesystem")

            -- 1a. P1-1：refresh 准备阶段 Workspace.ensure_cli_state 抛异常 -> <close> 自动释放内存槽，后续可直接再次调用
            local app = env.make_app("u-r2-slot-guard")
            local orig_ensure = Workspace.ensure_cli_state
            Workspace.ensure_cli_state = function()
                error("mock mkdir failed", 0)
            end
            local ok_ref, ref_err = pcall(env.CliAuth.refresh, app, { kernel_type = "codex" })
            Workspace.ensure_cli_state = orig_ensure
            assert.is_false(ok_ref)
            assert.matches("mock mkdir failed", tostring(ref_err))
            assert.is_nil(app.cli_auth_state.codex_owner)
            assert.is_nil(env.Store.get_cli_auth_doc(app))

            -- 1b. P1-1：start(oauth) 写 config.toml 抛异常 -> <close> 自动释放内存槽，不占死
            local orig_atomic_write = filesystem.atomic_write
            filesystem.atomic_write = function()
                error("mock config write failed", 0)
            end
            local ok_cfg, cfg_err = pcall(env.CliAuth.start, app, { kernel_type = "codex", auth_mode = "oauth" })
            filesystem.atomic_write = orig_atomic_write
            assert.is_false(ok_cfg)
            assert.matches("mock config write failed", tostring(cfg_err))
            assert.is_nil(app.cli_auth_state.codex_owner)

            -- 1c. P1-1：预写期间抛异常（或 open_stream 抛异常）-> <close> 清理 starting WAL 与内存槽
            env.set_open_stream(function()
                error("mock open_stream crash", 0)
            end)
            local ok_open, open_err = pcall(env.CliAuth.logout, app, { kernel_type = "codex" })
            assert.is_false(ok_open)
            assert.matches("mock open_stream crash", tostring(open_err))
            assert.is_nil(app.cli_auth_state.codex_owner)
            local doc_after_pre = env.Store.get_cli_auth_doc(app)
            assert.is_nil(doc_after_pre and doc_after_pre.codex and doc_after_pre.codex.active_exec)

            -- 故障消失后无需重启即可正常获取单槽并完成授权操作
            local s_retry, err_retry = env.CliAuth.acquire_codex_single_slot(app, { kind = "refresh", blocking = false })
            assert.is_nil(err_retry)
            assert.is_truthy(s_retry)
            assert.is_true(s_retry:release_clean())

            -- 1d. P1-1：派发后（已 mark_running）在 handle:wait() 抛异常 -> <close> 升级为 unconfirmed 并释放内存持有者以允许 recover_lock
            env.set_open_stream(function(_cfg, opts)
                if opts.on_instance_meta then
                    assert.is_true(opts.on_instance_meta({
                        lease_hash = "lh-post-err",
                        pod_name = "sb-post-err-1",
                        pod_uid = "uid-post-err-1",
                    }))
                end
                local h = env.make_fake_handle({ done = false })
                h.wait = function() error("mock wait crash", 0) end
                return h, nil
            end)
            local ok_post = pcall(env.CliAuth.refresh, app, { kernel_type = "codex" })
            assert.is_false(ok_post)
            assert.is_nil(app.cli_auth_state.codex_owner)
            local doc_post = env.Store.get_cli_auth_doc(app)
            assert.are.equal("unconfirmed", doc_post.codex.active_exec.state)
            assert.are.equal("sb-post-err-1", doc_post.codex.active_exec.pod_name)
            env.set_release_confirm(function() return "confirmed_destroyed", nil end)
            local rec_post = env.CliAuth.recover_lock(app, { kernel_type = "codex" })
            assert.are.equal(error_code.succ, rec_post.ret)

            -- 2. P1-2：OAuth 探测成功但数据库保存失败 -> 绝不发 completed 通知，authorized 仍为 false，submit_code 返失败且保留磁盘凭据
            local app_db = env.make_app("u-r2-oauth-db-fail")
            local step_db = 0
            env.set_open_stream(function(_cfg, opts)
                step_db = step_db + 1
                if step_db == 1 then
                    local h = env.make_fake_handle({
                        done = false,
                        on_write_stdin = function(self) self:finish(0, true) end,
                    })
                    env.skynet.fork(function()
                        opts.on_stderr("Open https://accounts.google.com/o/oauth2/auth?client=1\n")
                    end)
                    return h, nil
                elseif step_db == 2 then
                    return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
                elseif step_db == 3 then
                    env.skynet.fork(function() opts.on_stdout("gemini-3.1-pro  Gemini 3.1 Pro\n") end)
                    return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
                else
                    env.skynet.fork(function() opts.on_stdout('{"gemini-5h":{"remainingPercent":99}}') end)
                    return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
                end
            end)

            local r_db_start, r_db_sub
            env.skynet.fork(function()
                r_db_start = env.CliAuth.start(app_db, { kernel_type = "agy", auth_mode = "oauth" })
            end)
            env.pump()
            assert.are.equal(error_code.succ, r_db_start.ret)

            -- 注入数据库保存失败（仅影响 save_cli_auth_kernel）
            local orig_save = env.Store.save_cli_auth_kernel
            env.Store.save_cli_auth_kernel = function()
                error("mock db write failed", 0)
            end
            env.skynet.fork(function()
                r_db_sub = env.CliAuth.submit_code(app_db, {
                    kernel_type = "agy",
                    flow_id = r_db_start.flow_id,
                    code = "4/fake-code",
                })
            end)
            env.pump()
            env.Store.save_cli_auth_kernel = orig_save

            assert.are.equal(error_code.fail, r_db_sub.ret)
            assert.is_false(r_db_sub.status.authorized)
            assert.is_false(app_db.cli_auth_status.agy.authorized)
            local last_ntf = app_db.published[#app_db.published]
            assert.are.equal("AgentCliAuthUpdatedNtf", last_ntf.name)
            assert.are.equal("failed", last_ntf.payload.flow_state)
            assert.is_false(last_ntf.payload.status.authorized)
            assert.matches("数据库未确认", last_ntf.payload.message)
        end)

    it("Codex OAuth 首屏前立即失败且清锁 RPC 让出协程时，start 绝不永久挂起并立即释放单槽供后续刷新", function()
        local app = env.make_app("u-oauth-early-fail-yield")
        local auth_h = nil
        local resume_clear_db = nil
        local orig_clear = env.Store.clear_codex_active_exec_if
        env.Store.clear_codex_active_exec_if = function(a, exec_id)
            -- 模拟真实 MongoDB RPC 让出协程：在 flow.done 置位前把调度权还给 start() 协程
            local co = coroutine.running()
            resume_clear_db = function()
                env.skynet.wakeup(co)
            end
            env.skynet.wait(co)
            return orig_clear(a, exec_id)
        end

        env.set_open_stream(function(_cfg, opts)
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-early-fail",
                    pod_name = "sb-early-fail-1",
                    pod_uid = "uid-early-fail-1",
                }))
            end
            auth_h = env.make_fake_handle({ done = false })
            return auth_h, nil
        end)

        local start_res = nil
        env.skynet.fork(function()
            start_res = env.CliAuth.start(app, { kernel_type = "codex", auth_mode = "oauth" })
        end)
        env.pump()
        assert.is_nil(start_res)
        assert.is_truthy(auth_h)

        -- 进程无 URL/设备码直接退出失败 -> 后台协程进入 clear_codex_active_exec_if 并让出
        auth_h:finish(1, true)
        env.pump()
        assert.is_truthy(resume_clear_db)

        -- MongoDB 清锁返回 -> 后台协程完成收尾、置 flow.done = true 并唤醒 start()，无需等超时也不死锁！
        resume_clear_db()
        env.pump()
        env.Store.clear_codex_active_exec_if = orig_clear

        assert.is_truthy(start_res, "CliAuth.start 不得在早期失败 + RPC 让出时永久死锁")
        assert.are.equal(error_code.call_fail, start_res.ret)
        assert.matches("Codex 设备码授权未完成", start_res.error.message)
        assert.is_nil(app.cli_auth_state.codex_owner)
        assert.is_nil(env.Store.get_cli_auth_doc(app).codex.active_exec)

        -- 紧接着发起 refresh，必须能立即拿到单槽并正常返回，绝不卡死
        env.set_open_stream(function(_cfg, opts)
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-after-fail",
                    pod_name = "sb-after-fail-1",
                    pod_uid = "uid-after-fail-1",
                }))
            end
            local h = env.make_fake_handle({
                done = false,
                on_write_stdin = function(self, data)
                    for line in data:gmatch("[^\r\n]+") do
                        local ok_d, msg = pcall(cjson.decode, line)
                        if ok_d and type(msg) == "table" and msg.id == 2 then
                            opts.on_stdout('{"id":2,"result":{"account":null}}\n')
                        end
                    end
                end,
                on_close_stdin = function(self) self:finish(0, true) end,
            })
            env.skynet.fork(function()
                opts.on_stdout('{"id":1,"result":{"userAgent":"codex/0.180.0"}}\n')
            end)
            return h, nil
        end)
        local refresh_res = nil
        env.skynet.fork(function()
            refresh_res = env.CliAuth.refresh(app, { kernel_type = "codex" })
        end)
        env.pump()
        assert.is_truthy(refresh_res)
        assert.are.equal(error_code.succ, refresh_res.ret)
        assert.is_false(refresh_res.status.authorized)
    end)

    it("Agy submit_code 绝不关闭 stdin，且后台换票超过同步等待窗口时返回 succ 等待通知推送终态", function()
        local app = env.make_app("u-agy-submit-slow")
        local login_h = nil
        local step = 0
        env.set_open_stream(function(_cfg, opts)
            step = step + 1
            if step == 1 then
                login_h = env.make_fake_handle({ done = false })
                env.skynet.fork(function()
                    opts.on_stderr("Open https://accounts.google.com/o/oauth2/auth?client=1\n")
                end)
                return login_h, nil
            elseif step == 2 then
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            elseif step == 3 then
                env.skynet.fork(function() opts.on_stdout("gemini-3.1-pro  Gemini 3.1 Pro\n") end)
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            else
                env.skynet.fork(function() opts.on_stdout('{"gemini-5h":{"remainingPercent":99}}') end)
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            end
        end)

        local r_start, r_sub
        env.skynet.fork(function()
            r_start = env.CliAuth.start(app, { kernel_type = "agy", auth_mode = "oauth" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, r_start.ret)

        env.skynet.fork(function()
            r_sub = env.CliAuth.submit_code(app, {
                kernel_type = "agy",
                flow_id = r_start.flow_id,
                code = "4/slow-code",
            })
        end)
        env.pump()
        assert.is_false(login_h.stdin_closed)
        assert.are.equal("4/slow-code\n", login_h.stdin_written[1])

        -- 同步等待 12s 超时但 agy 仍在换票 -> submit_code 返回 succ，绝不误报失败
        env.fire_timers()
        env.pump()
        assert.is_truthy(r_sub)
        assert.are.equal(error_code.succ, r_sub.ret)
        assert.is_false(r_sub.status.authorized)

        -- 稍后 agy 正常完成换票 -> 后台探测并推送 completed
        login_h:finish(0, true)
        env.pump()
        assert.is_true(app.cli_auth_status.agy.authorized)
        local last_ntf = app.published[#app.published]
        assert.are.equal("AgentCliAuthUpdatedNtf", last_ntf.name)
        assert.are.equal("completed", last_ntf.payload.flow_state)
        assert.is_true(last_ntf.payload.status.authorized)
    end)

    it("模型探测归并 Agy 基础模型与思考深度，并完整保留 Codex 七档深度、隐藏过滤、默认模型与快速模式", function()
        -- 1. Agy：23 行原始模型表按基础模型归并，精准保留各模型真实档位（Orchestrator 零档位）
        local app_a = env.make_app("u-parse-agy-models")
        local step_a = 0
        env.set_open_stream(function(_cfg, opts)
            step_a = step_a + 1
            if step_a == 1 then
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            elseif step_a == 2 then
                local h = env.make_fake_handle({ done = false })
                env.skynet.fork(function()
                    opts.on_stdout(table.concat({
                        "gemini-4-neon-high\tGemini Neon (High)",
                        "gemini-4-neon-xhigh\tGemini Neon (XHigh)",
                        "gemini-4-neon-medium\tGemini Neon (Medium)",
                        "gemini-4-neon-low\tGemini Neon (Low)",
                        "gemini-4-carbon-medium\tGemini Carbon (Medium)",
                        "gemini-4-carbon-high\tGemini Carbon (High)",
                        "gemini-4-carbon-low\tGemini Carbon (Low)",
                        "gemini-pro-orchestrator-neon\tOrchestrator (Neon)",
                        "claude-opus-5-5-low\tClaude Opus 5.5 (Low)",
                        "claude-opus-5-5-high\tClaude Opus 5.5 (High)",
                    }, "\n") .. "\n")
                    h:finish(0, true)
                end)
                return h, nil
            else
                return env.make_fake_handle({ done = true, cli_exit_code = 0 }), nil
            end
        end)
        local ra
        env.skynet.fork(function()
            ra = env.CliAuth.refresh(app_a, { kernel_type = "agy" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, ra.ret)
        assert.are.equal(4, #ra.status.models)
        assert.are.equal("gemini-4-neon", ra.status.models[1].id)
        assert.are.equal("Gemini Neon", ra.status.models[1].name)
        assert.are.same({ "low", "medium", "high", "xhigh" }, ra.status.models[1].reasoning_efforts)
        assert.are.equal("gemini-4-carbon", ra.status.models[2].id)
        assert.are.same({ "low", "medium", "high" }, ra.status.models[2].reasoning_efforts)
        assert.are.equal("gemini-pro-orchestrator-neon", ra.status.models[3].id)
        assert.are.same({}, ra.status.models[3].reasoning_efforts)
        assert.are.equal("claude-opus-5-5", ra.status.models[4].id)
        assert.are.same({ "low", "high" }, ra.status.models[4].reasoning_efforts)

        -- 2. Codex：跳过 hidden、选 isDefault、保留 low..persistent 七档并识别 serviceTiers 快速模式
        local app_c = env.make_app("u-parse-codex-models")
        env.set_open_stream(function(_cfg, opts)
            if opts.on_instance_meta then
                assert.is_true(opts.on_instance_meta({
                    lease_hash = "lh-cm",
                    pod_name = "sb-cm-1",
                    pod_uid = "uid-cm-1",
                }))
            end
            local h = env.make_fake_handle({
                done = false,
                on_write_stdin = function(_self, data)
                    for line in data:gmatch("[^\r\n]+") do
                        local ok_d, msg = pcall(cjson.decode, line)
                        if ok_d and type(msg) == "table" then
                            if msg.id == 2 then
                                opts.on_stdout('{"id":2,"result":{"account":{"type":"chatgpt"}}}\n')
                            elseif msg.id == 3 then
                                opts.on_stdout(cjson.encode({
                                    id = 3,
                                    result = {
                                        data = {
                                            {
                                                id = "hidden-legacy",
                                                displayName = "Hidden Legacy",
                                                hidden = true,
                                                isDefault = false,
                                                supportedReasoningEfforts = { { reasoningEffort = "low" } },
                                            },
                                            {
                                                id = "gpt-6.2-sol",
                                                displayName = "GPT-6.2-Sol",
                                                hidden = false,
                                                isDefault = false,
                                                supportedReasoningEfforts = {
                                                    { reasoningEffort = "low" },
                                                    { reasoningEffort = "medium" },
                                                },
                                                serviceTiers = {},
                                            },
                                            {
                                                id = "gpt-6.3-astra",
                                                displayName = "GPT-6.3-Astra",
                                                hidden = false,
                                                isDefault = true,
                                                supportedReasoningEfforts = {
                                                    { reasoningEffort = "low" },
                                                    { reasoningEffort = "medium" },
                                                    { reasoningEffort = "high" },
                                                    { reasoningEffort = "xhigh" },
                                                    { reasoningEffort = "max" },
                                                    { reasoningEffort = "ultra" },
                                                    { reasoningEffort = "persistent" },
                                                },
                                                serviceTiers = {
                                                    { id = "priority", name = "Fast", description = "2x speed" },
                                                },
                                            },
                                        },
                                    },
                                }) .. "\n")
                            elseif msg.id == 4 then
                                opts.on_stdout('{"id":4,"result":{"rateLimits":{"planType":"plus"}}}\n')
                            end
                        end
                    end
                end,
                on_close_stdin = function(self) self:finish(0, true) end,
            })
            env.skynet.fork(function()
                opts.on_stdout('{"id":1,"result":{"userAgent":"codex/0.180.0"}}\n')
            end)
            return h, nil
        end)
        local rc
        env.skynet.fork(function()
            rc = env.CliAuth.refresh(app_c, { kernel_type = "codex" })
        end)
        env.pump()
        assert.are.equal(error_code.succ, rc.ret)
        assert.are.equal(2, #rc.status.models)
        assert.are.equal("gpt-6.3-astra", rc.status.default_model_id)
        assert.is_false(rc.status.models[1].fast_mode_supported)
        assert.is_true(rc.status.models[2].fast_mode_supported)
        assert.are.same(
            { "low", "medium", "high", "xhigh", "max", "ultra", "persistent" },
            rc.status.models[2].reasoning_efforts
        )
    end)
end)
