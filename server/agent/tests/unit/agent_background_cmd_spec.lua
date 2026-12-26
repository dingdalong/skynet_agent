local luassert = require("luassert")
local cjson = require("cjson")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local Workspace = require("agent.workspace")
local Scope = require("testkit.modules")

local KIND_STDOUT = 1
local KIND_EXIT = 3

local function remove_tree(path)
    if not path then return end
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                remove_tree(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function pack_frame(kind, body)
    return string.pack(">BI4", kind, #body) .. body
end

local function decode_stdin_task(packet)
    local hs_len = string.unpack(">I4", packet, 1)
    local pos = 4 + hs_len + 1
    local frame_kind, frame_len = string.unpack(">BI4", packet, pos)
    assert(frame_kind == 4)
    local inner = packet:sub(pos + 5, pos + 5 + frame_len - 1)
    local json_len = string.unpack(">I4", inner, 1)
    return cjson.decode(inner:sub(5, 4 + json_len))
end

local function create_mock_env(project_root)
    local now_ticks = 0
    local ready_queue = {}
    local timers = {}
    local next_sid = 100
    local sockets = {}
    local spawned_tasks = {}

    local function enqueue(co)
        ready_queue[#ready_queue + 1] = co
    end

    local function pump()
        local guard = 0
        while #ready_queue > 0 do
            guard = guard + 1
            assert(guard < 5000, "协程调度死循环")
            local co = table.remove(ready_queue, 1)
            if coroutine.status(co) == "suspended" then
                local ok, err = coroutine.resume(co)
                assert(ok, tostring(err))
            end
        end
    end

    local function advance_ticks(delta)
        now_ticks = now_ticks + delta
        local fired = {}
        local keep = {}
        for _, item in ipairs(timers) do
            if item.at <= now_ticks then
                fired[#fired + 1] = item.fn
            else
                keep[#keep + 1] = item
            end
        end
        timers = keep
        for _, fn in ipairs(fired) do
            local co = coroutine.create(fn)
            local ok, err = coroutine.resume(co)
            assert(ok, tostring(err))
        end
        pump()
    end

    local skynet_mock = {
        now = function() return now_ticks end,
        fork = function(fn, ...)
            local args = { ... }
            local co = coroutine.create(function() fn(table.unpack(args)) end)
            enqueue(co)
            return co
        end,
        wait = function()
            coroutine.yield()
        end,
        wakeup = function(co)
            if co and coroutine.status(co) == "suspended" then
                enqueue(co)
            end
        end,
        sleep = function(ticks)
            local co = coroutine.running()
            if (ticks or 1) <= 1 then
                enqueue(co)
            else
                timers[#timers + 1] = {
                    at = now_ticks + ticks,
                    fn = function()
                        if coroutine.status(co) == "suspended" then
                            enqueue(co)
                        end
                    end,
                }
            end
            coroutine.yield()
        end,
        timeout = function(ticks, fn)
            timers[#timers + 1] = { at = now_ticks + math.max(1, ticks or 1), fn = fn }
        end,
    }

    local socket_mock = {
        open = function()
            next_sid = next_sid + 1
            local sid = next_sid
            sockets[sid] = {
                sid = sid,
                buffer = "",
                closed = false,
                shutdown = false,
                reader_co = nil,
                task = nil,
            }
            return sid
        end,
        write = function(sid, packet)
            local s = sockets[sid]
            if not s or s.closed then return false end
            local task = decode_stdin_task(packet)
            s.task = task
            spawned_tasks[#spawned_tasks + 1] = { sid = sid, task = task }
            if task.kind == "cwd" then
                local body = cjson.encode({ cwd = "/workspace" })
                s.buffer = pack_frame(KIND_STDOUT, body) .. pack_frame(KIND_EXIT, string.char(0))
            elseif task.log_path and project_root then
                -- 模拟容器内 task.lua 创建日志文件（O_NOFOLLOW 安全建目录）
                local sid_dir = task.log_path:match("^%.skynet%-tasks/([^/]+)/")
                if sid_dir then
                    filesystem.mkdir_in_root(project_root, "", ".skynet-tasks", { exist_ok = true })
                    filesystem.mkdir_in_root(project_root, ".skynet-tasks", sid_dir, { exist_ok = true })
                    local f = assert(io.open(project_root .. "/" .. task.log_path, "wb"))
                    f:close()
                end
            end
            return true
        end,
        read = function(sid, n)
            local s = sockets[sid]
            if not s then return nil end
            while #s.buffer < n do
                if s.closed or s.shutdown then
                    return nil
                end
                s.reader_co = coroutine.running()
                coroutine.yield()
            end
            local out = s.buffer:sub(1, n)
            s.buffer = s.buffer:sub(n + 1)
            return out
        end,
        shutdown = function(sid)
            local s = sockets[sid]
            if not s then return end
            s.shutdown = true
            if s.reader_co then
                local co = s.reader_co
                s.reader_co = nil
                enqueue(co)
            end
        end,
        close = function(sid)
            local s = sockets[sid]
            if not s then return end
            s.closed = true
            if s.reader_co then
                local co = s.reader_co
                s.reader_co = nil
                enqueue(co)
            end
        end,
    }

    local function push_stdout(sid, chunk)
        local s = sockets[sid]
        assert(s, "socket 不存在")
        if s.task and s.task.log_path and project_root then
            local f = io.open(project_root .. "/" .. s.task.log_path, "ab")
            if f then
                f:write(chunk)
                f:close()
            end
        end
        s.buffer = s.buffer .. pack_frame(KIND_STDOUT, chunk)
        if s.reader_co then
            local co = s.reader_co
            s.reader_co = nil
            enqueue(co)
        end
        pump()
    end

    local function finish_socket(sid, exit_code)
        local s = sockets[sid]
        assert(s, "socket 不存在")
        s.buffer = s.buffer .. pack_frame(KIND_EXIT, string.char(exit_code or 0))
        if s.reader_co then
            local co = s.reader_co
            s.reader_co = nil
            enqueue(co)
        end
        pump()
    end

    local scope = Scope.new({
        skynet = skynet_mock,
        ["skynet.socket"] = socket_mock,
        ["helper.dns"] = { resolve = function() return "127.0.0.1" end },
        ["skynet.crypt"] = {
            randomkey = function() return "\1\2\3\4\5\6\7\8" end,
            hexencode = function()
                return
                "a1b2c3d4"
            end
        },
        log = { info = function() end, failure = function() end },
        ["agent.tools.runtime"] = false,
        ["agent.tools"] = false,
        ["agent.tools.buildin.exec_command"] = false,
        ["agent.scheduler"] = false,
        ["agent.run"] = false,
        ["agent.agent"] = false,
        ["agent.llm.base"] = false,
        ["agent.permission.llm_judge"] = false,
    })

    return {
        scope = scope,
        sockets = sockets,
        spawned_tasks = spawned_tasks,
        pump = pump,
        advance_ticks = advance_ticks,
        push_stdout = push_stdout,
        finish_socket = finish_socket,
        run_in_co = function(fn)
            local res, err_val
            local done = false
            local co = coroutine.create(function()
                res, err_val = fn()
                done = true
            end)
            enqueue(co)
            pump()
            return res, err_val, function() return done end
        end,
    }
end

describe("阶段 5：exec_command 单参数 wait_ms 异步化与进程移交", function()
    local root, project_root, env

    before_each(function()
        root = os.tmpname()
        assert(os.remove(root))
        Workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
        project_root = root .. "/project"
        Workspace.mkdir(project_root)
        env = create_mock_env(project_root)
    end)

    after_each(function()
        if env then env.scope:restore() end
        remove_tree(root)
    end)

    local function build_tools(judge_decision, max_background_commands)
        local Tools = require("agent.tools")
        local Runtime = require("agent.tools.runtime")
        local Run = require("agent.run")
        local Scheduler = require("agent.scheduler")

        local tool_updates = {}
        local task_updates = {}
        local owner = {
            id = "sess-bg",
            _on_tool_update = function(_self, _mid, rec)
                tool_updates[#tool_updates + 1] = table.deep_copy(rec)
            end,
            on_task_update = function(_self, _run, snap)
                task_updates[#task_updates + 1] = table.deep_copy(snap)
            end,
            set_waiting_summary = function() end,
        }

        local registry = Tools.discover()
        local runtime = Runtime:new({
            workspace = "/workspace",
            project_root = project_root,
            session_id = "sess-bg",
            owner = owner,
            project = { directory = "u/p", project_id = "p1", project_name = "demo" },
            tools = {
                sandbox_addr = "127.0.0.1:18091",
                timeout_ms = 300000,
                background_timeout_ms = 1800000,
                max_processes = 8,
                max_output_bytes = 1048576,
            },
        })
        local tools = Tools:new({
            workspace = "/workspace",
            project_root = project_root,
            session_id = "sess-bg",
            owner = owner,
            tool_registry = registry,
            runtime = runtime,
            shared_runtime = true,
            tools = runtime.config,
            permission = { timeout_ticks = 3000 },
            prompt_templates = {},
        }, { model = "main" })
        tools.judge = {
            decide = function()
                if judge_decision == false then
                    return false, "禁止运行危险命令"
                end
                return true, "允许执行"
            end,
        }

        local run = Run:new()
        run.id = "run-bg"
        run.session_id = "sess-bg"
        run.owner = owner
        run.scheduler = Scheduler:new(run, {
            max_active_tasks = 5,
            max_background_commands = max_background_commands or 3,
        })

        return tools, runtime, run, tool_updates, task_updates
    end

    it("wait_ms=0 权限允许后立即转后台、校验默认 5 分钟与后台 30 分钟上限，权限拒绝时不建后台任务", function()
        local Arguments = require("agent.tools.arguments")
        local Bash = require("agent.tools.buildin.exec_command")

        -- 前台上限 5 分钟（300000），传 600000 拒绝
        luassert.has_error(function()
            Arguments.prepare(Bash, { cmd = "echo hi", timeout_ms = 600000 }, "/workspace", {
                timeout_ms = 300000,
                background_timeout_ms = 1800000,
            })
        end)
        -- 后台 wait_ms 存在时默认仍为 5 分钟，但显式允许最高 30 分钟（1800000）
        local bg_default = Arguments.prepare(Bash, { cmd = "make build", wait_ms = 0 }, "/workspace", {
            timeout_ms = 300000,
            background_timeout_ms = 1800000,
        })
        luassert.are.equal(300000, bg_default.timeout)
        local bg_long = Arguments.prepare(Bash, { cmd = "make build", wait_ms = 0, timeout_ms = 1800000 }, "/workspace",
            {
                timeout_ms = 300000,
                background_timeout_ms = 1800000,
            })
        luassert.are.equal(1800000, bg_long.timeout)

        -- 权限拒绝：不创建后台任务也不起 shell 进程
        local denied_tools, _, denied_run = build_tools(false)
        local denied_rec = { id = "c-deny", name = "exec_command", status = "pending", output = "" }
        local denied_res = env.run_in_co(function()
            return denied_tools:execute({
                call_id = "c-deny",
                name = "exec_command",
                arguments = cjson.encode({ cmd = "rm -rf /", wait_ms = 0 }),
            }, { user_input = "测试" }, denied_run, denied_rec)
        end)
        luassert.is_false(denied_res.ok)
        luassert.are.equal("denied", denied_rec.status)
        luassert.are.equal(0, #denied_run.scheduler.task_order)

        -- 权限允许：wait_ms=0 立即返回 task_id 与 .skynet-tasks/<sid>/<tid>.log
        local tools, _, run = build_tools(true)
        local rec = { id = "c-bg0", name = "exec_command", status = "pending", output = "" }
        local res = env.run_in_co(function()
            return tools:execute({
                call_id = "c-bg0",
                name = "exec_command",
                arguments = cjson.encode({ cmd = "make test", wait_ms = 0, reason = "运行完整测试" }),
            }, { user_input = "跑测试" }, run, rec)
        end)
        luassert.is_true(res.ok)
        luassert.is_true(res.background)
        luassert.are.equal("running", res.status)
        luassert.are.equal("completed", rec.status)
        luassert.matches("^%.skynet%-tasks/sess%-bg/cmd%-.*%.log$", res.output_path)

        local last_spawn = env.spawned_tasks[#env.spawned_tasks]
        luassert.is_true(last_spawn.task.background)
        luassert.are.equal(res.output_path, last_spawn.task.log_path)

        -- 结束命令后收件箱投递完成事件
        env.push_stdout(last_spawn.sid, "all 42 tests passed\n")
        env.finish_socket(last_spawn.sid, 0)
        luassert.are.equal("completed", run.scheduler.tasks[res.task_id].status)
        luassert.are.equal(0, run.scheduler.tasks[res.task_id].exit_code)
        luassert.is_true(run.scheduler:has_pending_inbox())
        local events = run.scheduler:drain_inbox()
        luassert.are.equal(1, #events)
        luassert.is_truthy(events[1].content:find("all 42 tests passed", 1, true))
    end)

    it("wait_ms=2000 快速命令按原同步返回并自动清理临时日志", function()
        local tools, _, run = build_tools(true)
        local rec = { id = "c-fast", name = "exec_command", status = "pending", output = "" }
        local res, is_done
        env.run_in_co(function()
            res = tools:execute({
                call_id = "c-fast",
                name = "exec_command",
                arguments = cjson.encode({ cmd = "echo quick", wait_ms = 2000 }),
            }, { user_input = "快速命令" }, run, rec)
            is_done = true
        end)

        local shell_spawn = env.spawned_tasks[#env.spawned_tasks]
        luassert.are.equal("shell", shell_spawn.task.kind)
        local temp_log_abs = project_root .. "/" .. shell_spawn.task.log_path
        luassert.is_not_nil(lfs.attributes(temp_log_abs, "mode"))

        -- 在 500ms（< 2000ms）内同步退出
        env.push_stdout(shell_spawn.sid, "quick ok\n")
        env.finish_socket(shell_spawn.sid, 0)
        luassert.is_true(is_done)
        luassert.are.equal(0, res.exit_code)
        luassert.is_nil(res.background)
        luassert.is_truthy(res.output:find("quick ok", 1, true))
        luassert.are.equal(0, #run.scheduler.task_order)
        -- 未转后台的临时日志已清理
        luassert.is_nil(lfs.attributes(temp_log_abs, "mode"))
    end)

    it("wait_ms=2000 慢速命令超时无缝移交子 Run：不覆写原卡片、支持精准单停且超 1 MiB 完整日志留存", function()
        local tools, _, run, tool_updates = build_tools(true)

        -- 场景 1：慢命令超时转后台，运行中读实时日志，超 1 MiB 输出后正常退出并唤醒主 Agent
        local rec1 = { id = "c-slow1", name = "exec_command", status = "pending", output = "" }
        local res1
        env.run_in_co(function()
            res1 = tools:execute({
                call_id = "c-slow1",
                name = "exec_command",
                arguments = cjson.encode({ cmd = "long_build.sh", wait_ms = 2000, reason = "长构建" }),
            }, { user_input = "长构建" }, run, rec1)
        end)
        local spawn1 = env.spawned_tasks[#env.spawned_tasks]
        env.push_stdout(spawn1.sid, "step 1 compiling...\n")
        luassert.is_nil(res1)

        -- 推进 200 ticks（2000ms），触发自动移交后台
        env.advance_ticks(200)
        luassert.is_table(res1)
        luassert.is_true(res1.ok)
        luassert.is_true(res1.background)
        luassert.are.equal("completed", rec1.status)
        local frozen_output = rec1.output
        local updates_at_handoff = #tool_updates

        -- 验证进程已从主 Run 移交至子 Run
        local task1 = run.scheduler.tasks[res1.task_id]
        luassert.is_nil(next(run.executions))
        luassert.is_not_nil(next(task1.child_run.executions))

        -- 后续写入 1.2 MiB 日志：原工具卡片严禁被覆写、不再发工具更新，磁盘实时可读且完整留存 > 1 MiB
        local big_chunk = string.rep("A", 64 * 1024)
        for _ = 1, 19 do
            env.push_stdout(spawn1.sid, big_chunk)
        end
        env.push_stdout(spawn1.sid, "\nFINAL_TAIL_MARKER_OK\n")

        luassert.are.equal(frozen_output, rec1.output)
        luassert.are.equal(updates_at_handoff, #tool_updates)

        local live_log = filesystem.read_file(project_root .. "/" .. res1.output_path, 2 * 1024 * 1024)
        luassert.is_true(#live_log > 1024 * 1024)
        luassert.is_truthy(live_log:find("FINAL_TAIL_MARKER_OK", 1, true))

        env.finish_socket(spawn1.sid, 0)
        luassert.are.equal("completed", task1.status)
        local events = run.scheduler:drain_inbox()
        luassert.are.equal(1, #events)
        luassert.is_truthy(events[1].summary:find("FINAL_TAIL_MARKER_OK", 1, true))
        luassert.is_true(#events[1].summary <= 1536)

        -- 场景 2：单停精准杀后台进程且绝不取消主 Run
        local rec2 = { id = "c-slow2", name = "exec_command", status = "pending", output = "" }
        local res2
        env.run_in_co(function()
            res2 = tools:execute({
                call_id = "c-slow2",
                name = "exec_command",
                arguments = cjson.encode({ cmd = "sleep 999", wait_ms = 500 }),
            }, { user_input = "测试单停" }, run, rec2)
        end)
        local spawn2 = env.spawned_tasks[#env.spawned_tasks]
        env.advance_ticks(60)
        luassert.is_true(res2.ok and res2.background)

        local ok_cancel = run.scheduler:cancel_task(res2.task_id)
        luassert.is_true(ok_cancel)
        env.pump()
        luassert.is_true(env.sockets[spawn2.sid].shutdown)
        luassert.are.equal("cancelled", run.scheduler.tasks[res2.task_id].status)
        luassert.is_false(run.cancelled)
    end)

    it("单会话最多运行 3 个后台命令，第 4 个直接拒绝不挤占主 Agent 与只读工具槽位", function()
        local tools, runtime, run = build_tools(true, 3)
        local launched_ids = {}
        for i = 1, 3 do
            local rec = { id = "c-cap-" .. i, name = "exec_command", status = "pending", output = "" }
            local res = env.run_in_co(function()
                return tools:execute({
                    call_id = rec.id,
                    name = "exec_command",
                    arguments = cjson.encode({ cmd = "worker " .. i, wait_ms = 0 }),
                }, { user_input = "批量后台" }, run, rec)
            end)
            luassert.is_true(res.ok)
            launched_ids[#launched_ids + 1] = res.task_id
        end

        local rec4 = { id = "c-cap-4", name = "exec_command", status = "pending", output = "" }
        local res4 = env.run_in_co(function()
            return tools:execute({
                call_id = rec4.id,
                name = "exec_command",
                arguments = cjson.encode({ cmd = "worker 4", wait_ms = 0 }),
            }, { user_input = "第4个后台" }, run, rec4)
        end)
        luassert.is_false(res4.ok)
        luassert.are.equal("failed", rec4.status)
        luassert.matches("上限", res4.error)
        luassert.are.equal(3, runtime.active_slots)

        run.scheduler:cancel_all()
        env.pump()
        luassert.are.equal(0, runtime.active_slots)
    end)

    it("主 Agent 调用 exec_command(wait_ms=0) 时照常创建首写检查点并在后台退出后自动唤醒汇总", function()
        local Agent = require("agent.agent")
        local Prompts = require("agent.prompts")
        local Scheduler = require("agent.scheduler")
        local tools, runtime, run = build_tools(true)
        local checkpoints = 0
        local recorded = {}
        run.owner.ensure_turn_checkpoint = function(_self, _r)
            checkpoints = checkpoints + 1
            return true
        end
        run.owner.record = function(_self, kind, data)
            recorded[#recorded + 1] = { kind = kind, data = data }
        end
        run.owner.commit_task_notification = function() end
        run.owner.commit_task_interruption = function() end
        run.owner.mark_partial_output = function() end

        local agent = Agent:new({
            api_mode = "responses",
            base_url = "https://example.com",
            api_key = "k",
            model = "main",
            context_window = 128000,
        }, Prompts.load_templates(), {
            workspace = "/workspace",
            project = runtime.binding,
            project_root = project_root,
            session_id = "sess-bg",
            owner = run.owner,
            tool_registry = tools.registry,
            runtime = runtime,
            shared_runtime = true,
            tools = runtime.config,
            permission = { timeout_ticks = 3000 },
            permission_llm = { model = "main" },
        })
        agent.tools = tools

        local llm_calls = 0
        agent.llm.stream = function(_self, input)
            llm_calls = llm_calls + 1
            if llm_calls == 1 then
                local call = {
                    type = "function_call",
                    call_id = "bg-chk-1",
                    name = "exec_command",
                    arguments = cjson.encode({ cmd = "build.sh", wait_ms = 0, reason = "后台编译" }),
                }
                return "", nil, { output = { call }, calls = { call } }
            elseif llm_calls == 2 then
                return "已启动后台编译，等待结果。", nil, {
                    output = { { role = "assistant", content = "已启动后台编译，等待结果。" } },
                    calls = {},
                }
            end
            -- 第 3 次被后台完成事件唤醒
            local saw_event = false
            for _, item in ipairs(input) do
                if item.source == "task_event" and type(item.content) == "string"
                    and item.content:find("BUILD_OK_99", 1, true) then
                    saw_event = true
                end
            end
            luassert.is_true(saw_event)
            return "后台编译已成功完成。", nil, {
                output = { { role = "assistant", content = "后台编译已成功完成。" } },
                calls = {},
            }
        end

        local final_reply, chat_err
        env.run_in_co(function()
            final_reply, chat_err = agent:chat("帮我后台编译", function() end, run)
        end)
        luassert.are.equal(1, checkpoints)
        luassert.are.equal(2, llm_calls)

        local last_spawn = env.spawned_tasks[#env.spawned_tasks]
        env.push_stdout(last_spawn.sid, "BUILD_OK_99\n")
        env.finish_socket(last_spawn.sid, 0)

        luassert.is_nil(chat_err)
        luassert.are.equal(3, llm_calls)
        luassert.is_truthy(final_reply:find("后台编译已成功完成", 1, true))
        luassert.are.equal(0, #Scheduler.unnotified_interruption_tasks(run.scheduler))
    end)
end)
