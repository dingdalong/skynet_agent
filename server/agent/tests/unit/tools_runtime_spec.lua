local cjson = require("cjson")
local lfs = require("lfs")
local unistd = require("posix.unistd")
local Scope = require("testkit.modules")

local KIND_STDOUT = 1
local KIND_STDERR = 2
local KIND_EXIT = 3
local KIND_STDIN = 4
local KIND_META = 5
local KIND_ERROR = 6

local function pack_frame(kind, body)
    body = body or ""
    return string.pack(">BI4", kind, #body) .. body
end

local function create_stream_env()
    local ready_queue = {}
    local sockets = {}
    local next_sid = 200
    local logs = { info = {}, failure = {} }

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

    local on_write = nil

    local socket_mock = {
        open = function()
            next_sid = next_sid + 1
            local sid = next_sid
            sockets[sid] = {
                sid = sid,
                buffer = "",
                writes = {},
                closed = false,
                shutdown = false,
                reader_co = nil,
            }
            return sid
        end,
        write = function(sid, data)
            local s = sockets[sid]
            if not s or s.closed then return false end
            s.writes[#s.writes + 1] = data
            if on_write then on_write(s, data) end
            return true
        end,
        read = function(sid, n)
            local s = sockets[sid]
            if not s then return nil end
            while #s.buffer < n do
                if s.closed or s.shutdown then return nil end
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

    local function push(sid, bytes)
        local s = sockets[sid]
        s.buffer = s.buffer .. bytes
        if s.reader_co then
            local co = s.reader_co
            s.reader_co = nil
            enqueue(co)
        end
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
        timeout = function() end,
    }

    local scope = Scope.new({
        skynet = skynet_mock,
        ["skynet.socket"] = socket_mock,
        ["helper.dns"] = { resolve = function() return "127.0.0.1" end },
        log = {
            info = function(tag, action, fmt, ...)
                logs.info[#logs.info + 1] = string.format("%s:%s:" .. tostring(fmt or ""), tag, action, ...)
            end,
            failure = function(tag, action, err)
                logs.failure[#logs.failure + 1] = tostring(tag) .. ":" .. tostring(action) .. ":" .. tostring(err)
            end,
        },
        ["agent.tools.runtime"] = false,
    })

    return {
        scope = scope,
        sockets = sockets,
        logs = logs,
        pump = pump,
        push = push,
        set_on_write = function(fn) on_write = fn end,
        Runtime = require("agent.tools.runtime"),
    }
end

describe("agent.tools.runtime 两步屏障、退出确认、精确销毁与日志脱敏", function()
    local env

    before_each(function()
        env = create_stream_env()
    end)

    after_each(function()
        env.scope:restore()
    end)

    it("两步屏障：on_instance_meta 失败时绝不发送 KIND_STDIN 载荷并返 not_started；容量满直接识别", function()
        -- 1. on_instance_meta 持久化失败 -> 仅发了 1 次握手，绝无第 2 次载荷写包
        local seen_writes = nil
        env.set_on_write(function(s, _data)
            seen_writes = s.writes
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-1",
                    pod_name = "sb-agent-lh1-aaa",
                    pod_uid = "uid-1",
                })))
            end
        end)

        local h1, err1
        local co1 = coroutine.create(function()
            h1, err1 = env.Runtime.open_stream({
                sandbox_addr = "127.0.0.1:18091",
                sandbox_token = "tok",
            }, {
                template = "codex-rw",
                channel = "kernel",
                lease_key = "workflow:p1:t1",
                mount_subpaths = {
                    workspace = "aa/projects-by-id/1111",
                    ["cli-state"] = "aa/cli-state/codex",
                    ["proj-state"] = "aa/project-cli-state/1111/codex",
                },
                task = { kind = "external_kernel", argv = { "/usr/local/bin/codex" } },
                on_instance_meta = function()
                    return false, "db write failed"
                end,
            })
        end)
        assert(coroutine.resume(co1))
        env.pump()
        assert.is_nil(h1)
        assert.are.equal("not_started", err1.termination_state)
        assert.is_false(err1.dispatched_to_remote)
        assert.are.equal("meta_persist_failed", err1.error_kind)
        assert.are.equal(1, #seen_writes)

        -- 2. 握手前收到 sandbox_capacity_full -> 识别 capacity_full 且返 not_started
        env.set_on_write(function(s)
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_ERROR, "sandbox_capacity_full: 沙盒并发数量已达上限"))
            end
        end)
        local h2, err2
        local co2 = coroutine.create(function()
            h2, err2 = env.Runtime.open_stream({
                sandbox_addr = "127.0.0.1:18091",
                sandbox_token = "tok",
            }, {
                template = "cli-auth",
                channel = "auth",
                lease_key = "cli-auth:u1:codex",
                mount_subpaths = { ["cli-state"] = "aa/cli-state/codex" },
                task = { kind = "cli_auth", argv = { "/usr/local/bin/codex" } },
            })
        end)
        assert(coroutine.resume(co2))
        env.pump()
        assert.is_nil(h2)
        assert.is_true(err2.capacity_full)
        assert.are.equal("sandbox_capacity_full", err2.error_kind)
        assert.are.equal("not_started", err2.termination_state)
        assert.is_false(err2.dispatched_to_remote)
    end)

    it("仅匹配 exec_nonce 结束帧与 KIND_EXIT(0) 判 confirmed_exited（含业务非零退出），且抑制原始凭据 stderr 日志", function()
        local out_chunks, err_chunks = {}, {}
        local nonce = "nonce_1234567890"
        local captured_sid = nil
        env.set_on_write(function(s)
            captured_sid = s.sid
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-2",
                    pod_name = "sb-agent-lh2-bbb",
                    pod_uid = "uid-2",
                })))
            elseif #s.writes == 2 then
                -- 分片发送含敏感词 stderr 与匹配 nonce 的结束帧（CLI 业务退出码=2，但通道退出码=0）
                local sentinel = 'SKYNET_EXEC_TERMINATED:{"event":"skynet_exec_terminated","nonce":"'
                    .. nonce .. '","cli_exit_code":2}\n'
                env.push(s.sid, pack_frame(KIND_STDOUT, "hello-out\n"))
                env.push(s.sid, pack_frame(KIND_STDERR, "warn FAKE_SECRET_TOKEN line\n" .. sentinel:sub(1, 20)))
                env.push(s.sid, pack_frame(KIND_STDERR, sentinel:sub(21)))
                env.push(s.sid, pack_frame(KIND_EXIT, string.char(0)))
            end
        end)

        local h, err
        local co = coroutine.create(function()
            h, err = env.Runtime.open_stream({
                sandbox_addr = "127.0.0.1:18091",
                sandbox_token = "tok",
            }, {
                template = "agy-ro",
                channel = "kernel",
                lease_key = "u1:p1",
                exec_nonce = nonce,
                mount_subpaths = { workspace = "u1/p1", ["cli-state"] = "u1/cli-state/agy" },
                task = { kind = "external_kernel", argv = { "/usr/local/bin/agy" } },
                on_stdout = function(c) out_chunks[#out_chunks + 1] = c end,
                on_stderr = function(c) err_chunks[#err_chunks + 1] = c end,
            })
            if h then h:wait(5000) end
        end)
        assert(coroutine.resume(co))
        env.pump()
        assert.is_nil(err)
        assert.is_true(h:is_confirmed_exited())
        assert.are.equal(2, h.cli_exit_code)
        assert.are.equal("hello-out\n", table.concat(out_chunks))
        assert.are.equal("warn FAKE_SECRET_TOKEN line\n", table.concat(err_chunks))
        assert.is_truthy(captured_sid)

        -- 断言敏感词未泄露进任何日志
        for _, line in ipairs(env.logs.info) do
            assert.is_nil(line:find("FAKE_SECRET_TOKEN", 1, true))
        end
        for _, line in ipairs(env.logs.failure) do
            assert.is_nil(line:find("FAKE_SECRET_TOKEN", 1, true))
        end

        -- 非零 KIND_EXIT 或缺失匹配结束帧均不得判 confirmed_exited，且 KIND_ERROR 也不泄露原始密钥
        env.set_on_write(function(s)
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-3",
                    pod_name = "sb-agent-lh3-ccc",
                    pod_uid = "uid-3",
                })))
            elseif #s.writes == 2 then
                env.push(s.sid, pack_frame(KIND_ERROR, "auth failed with FAKE_SECRET_TOKEN"))
            end
        end)
        local h_bad
        local co_bad = coroutine.create(function()
            h_bad = env.Runtime.open_stream({
                sandbox_addr = "127.0.0.1:18091",
                sandbox_token = "tok",
            }, {
                template = "cli-auth",
                channel = "auth",
                lease_key = "cli-auth:u1:agy",
                mount_subpaths = { ["cli-state"] = "u1/cli-state/agy" },
                task = { kind = "cli_auth", argv = { "/usr/local/bin/agy" } },
            })
            if h_bad then h_bad:wait(5000) end
        end)
        assert(coroutine.resume(co_bad))
        env.pump()
        assert.is_false(h_bad:is_confirmed_exited())
        for _, line in ipairs(env.logs.info) do
            assert.is_nil(line:find("FAKE_SECRET_TOKEN", 1, true))
        end
        for _, line in ipairs(env.logs.failure) do
            assert.is_nil(line:find("FAKE_SECRET_TOKEN", 1, true))
        end
    end)

    it("release_all 释放全部 5 套项目模板，release_and_confirm 严格按 KIND_META 判定 confirmed_destroyed/unconfirmed", function()
        local released_templates = {}
        env.set_on_write(function(s, data)
            local hs_len = string.unpack(">I4", data, 1)
            local hs = cjson.decode(data:sub(5, 4 + hs_len))
            if hs.op == "release" then
                released_templates[#released_templates + 1] = hs.template
                env.push(s.sid, pack_frame(KIND_EXIT, string.char(0)))
            elseif hs.op == "release_confirm" then
                if hs.pod_uid == "uid-ok" then
                    env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                        state = "confirmed_destroyed",
                        pod_name = hs.pod_name,
                        pod_uid = hs.pod_uid,
                    })) .. pack_frame(KIND_EXIT, string.char(0)))
                else
                    env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                        state = "unconfirmed",
                        error = "still terminating",
                    })) .. pack_frame(KIND_EXIT, string.char(1)))
                end
            end
        end)

        local st_ok, st_fail
        local co = coroutine.create(function()
            env.Runtime.release_all({
                directory = "aa/projects-by-id/1111",
                project_id = "project/1111",
                project_name = "demo",
            }, { sandbox_addr = "127.0.0.1:18091", sandbox_token = "tok" })

            st_ok = env.Runtime.release_and_confirm({
                template = "codex-rw",
                lease_key = "workflow:p1:t1",
                pod_name = "sb-agent-1111-aa",
                pod_uid = "uid-ok",
            }, { sandbox_addr = "127.0.0.1:18091", sandbox_token = "tok" })

            st_fail = env.Runtime.release_and_confirm({
                template = "codex-rw",
                lease_key = "workflow:p1:t1",
                pod_name = "sb-agent-1111-aa",
                pod_uid = "uid-stuck",
            }, { sandbox_addr = "127.0.0.1:18091", sandbox_token = "tok" })
        end)
        assert(coroutine.resume(co))
        env.pump()

        assert.same({ "workspace", "agy-rw", "agy-ro", "codex-rw", "codex-ro" }, released_templates)
        assert.are.equal("confirmed_destroyed", st_ok)
        assert.are.equal("unconfirmed", st_fail)
    end)

    it("Runtime:start 两步屏障：持久化失败绝不发 KIND_STDIN 载荷；正常两步先落坐标再发载荷；断连无 KIND_EXIT 标未确认", function()
        local runtime = env.Runtime:new({
            workspace = "/workspace",
            project_root = "/tmp/p1",
            session_id = "s-native-1",
            project = {
                directory = "u1/projects-by-id/p1",
                project_id = "p1",
                project_name = "demo",
            },
            tools = {
                sandbox_addr = "127.0.0.1:18091",
                sandbox_token = "tok",
                app_id = "agent",
                max_processes = 4,
                timeout_ms = 5000,
            },
        })

        -- 1. 独占租约 + on_instance_meta 拒绝 -> 仅发出 1 帧握手，绝不发 KIND_STDIN，抛出 meta_persist_failed 且释放槽位
        runtime.lease_key_override = "workflow:p1:t1"
        runtime.two_step_barrier = true
        local meta_called_before_payload = false
        local dispatched_called = false
        local first_writes = nil
        env.set_on_write(function(s)
            first_writes = s.writes
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-native",
                    pod_name = "sb-native-1",
                    pod_uid = "uid-native-1",
                })))
            end
        end)

        runtime.on_instance_meta = function(meta)
            assert.are.equal("sb-native-1", meta.pod_name)
            meta_called_before_payload = (#first_writes == 1)
            return false, "db write failed"
        end
        runtime.on_sandbox_dispatched = function()
            dispatched_called = true
        end

        local ok_start, start_err
        local co1 = coroutine.create(function()
            ok_start, start_err = pcall(function()
                runtime:start({ kind = "shell", cmd = "touch touched.txt" }, 5000, { cancelled = false }, { output = "" })
            end)
        end)
        assert(coroutine.resume(co1))
        env.pump()

        assert.is_false(ok_start)
        assert.is_true(meta_called_before_payload)
        assert.is_false(dispatched_called)
        assert.are.equal(1, #first_writes) -- 绝无第 2 次写（KIND_STDIN）
        assert.are.equal("meta_persist_failed", start_err.code)
        assert.are.equal(0, runtime.active_slots)

        -- 1b. 契约收紧：on_instance_meta 返回 nil, err（未显式返回 true）同样必须拦截，绝不发 KIND_STDIN
        local nil_writes = nil
        env.set_on_write(function(s)
            nil_writes = s.writes
            if #s.writes == 1 then
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-native",
                    pod_name = "sb-native-nil",
                    pod_uid = "uid-native-nil",
                })))
            end
        end)
        runtime.on_instance_meta = function()
            return nil, "db timeout"
        end
        local ok_nil, err_nil
        local co_nil = coroutine.create(function()
            ok_nil, err_nil = pcall(function()
                runtime:start({ kind = "shell", cmd = "touch never.txt" }, 5000, { cancelled = false }, { output = "" })
            end)
        end)
        assert(coroutine.resume(co_nil))
        env.pump()
        assert.is_false(ok_nil)
        assert.are.equal(1, #nil_writes)
        assert.are.equal("meta_persist_failed", err_nil.code)
        assert.are.equal(0, runtime.active_slots)

        -- 2. 接受持久化 -> 先收 KIND_META 并回调，再写第 2 帧 KIND_STDIN，且 EOF 无 KIND_EXIT 时 exit_frame_received == false
        local order = {}
        local exit_proc = nil
        env.set_on_write(function(s, data)
            if #s.writes == 1 then
                order[#order + 1] = "handshake"
                env.push(s.sid, pack_frame(KIND_META, cjson.encode({
                    lease_hash = "lh-native",
                    pod_name = "sb-native-2",
                    pod_uid = "uid-native-2",
                })))
            elseif #s.writes == 2 then
                local kind = string.unpack(">B", data, 1)
                assert.are.equal(KIND_STDIN, kind)
                order[#order + 1] = "stdin_payload"
                -- 模拟连接直接断连 EOF（未发 KIND_EXIT 帧）
                s.closed = true
                if s.reader_co then
                    local rco = s.reader_co
                    s.reader_co = nil
                    env.Runtime._test_noop = rco
                end
                env.push(s.sid, "")
            end
        end)
        runtime.on_instance_meta = function(meta)
            order[#order + 1] = "meta:" .. meta.pod_uid
            return true
        end
        runtime.on_sandbox_dispatched = function()
            order[#order + 1] = "dispatched"
        end
        runtime.on_process_exit = function(proc)
            exit_proc = proc
        end

        local proc2
        local co2 = coroutine.create(function()
            proc2 = runtime:start({ kind = "shell", cmd = "echo hi" }, 5000, { cancelled = false }, { output = "" })
            runtime:wait_process(proc2)
        end)
        assert(coroutine.resume(co2))
        env.pump()

        assert.same({ "handshake", "meta:uid-native-2", "dispatched", "stdin_payload" }, order)
        assert.is_truthy(exit_proc)
        assert.is_false(exit_proc.exit_frame_received)
        assert.are.equal(125, exit_proc.exit_code)
    end)
end)

describe("deploy.project.kernel_exec 沙盒内双向透传与管道 EOF 结束帧门禁", function()
    local kernel_exec = require("deploy.project.kernel_exec")
    local launcher = "/opt/skynet/server/platform_sdk/bin/process_launcher"
    local has_launcher = lfs.attributes(launcher, "mode") == "file"

    local function run_with_pipes(task, stdin_payload)
        local in_r, in_w = assert(unistd.pipe())
        local out_r, out_w = assert(unistd.pipe())
        local err_r, err_w = assert(unistd.pipe())
        if stdin_payload and #stdin_payload > 0 then
            assert(unistd.write(in_w, stdin_payload))
        end
        unistd.close(in_w)
        local code = kernel_exec.run(task, {
            launcher = launcher,
            stdin_fd = in_r,
            stdout_fd = out_w,
            stderr_fd = err_w,
        })
        unistd.close(in_r)
        unistd.close(out_w)
        unistd.close(err_w)
        local function drain(fd)
            local chunks = {}
            while true do
                local c = unistd.read(fd, 8192)
                if not c or c == "" then break end
                chunks[#chunks + 1] = c
            end
            unistd.close(fd)
            return table.concat(chunks)
        end
        return code, drain(out_r), drain(err_r)
    end

    it("拒绝相对路径可执行文件（防 execv 失败）", function()
        assert.error_matches(function()
            kernel_exec.run({
                kind = "external_kernel",
                exec_nonce = "nonce_abs_check",
                argv = { "python3", "-c", "print(1)" },
                cwd = "/tmp",
                wrap_sandbox = false,
            })
        end, "绝对路径")
    end)

    it("子进程干净退出且管道达 EOF 时输出匹配 nonce 结束帧并返 0；孙进程占住管道未 EOF 时拒发结束帧并返 125", function()
        if not has_launcher then return end
        local code1, out1, err1 = run_with_pipes({
            kind = "external_kernel",
            exec_nonce = "nonce_clean_001",
            argv = { "/bin/sh", "-c", "cat; exit 3" },
            cwd = "/tmp",
            wrap_sandbox = false,
            env = { "PATH=/usr/local/bin:/usr/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp" },
        }, "ping-pong\n")
        assert.are.equal(0, code1)
        assert.are.equal("ping-pong\n", out1)
        assert.is_truthy(err1:find('SKYNET_EXEC_TERMINATED:', 1, true))
        assert.is_truthy(err1:find('"nonce":"nonce_clean_001"', 1, true))
        assert.is_truthy(err1:find('"cli_exit_code":3', 1, true))

        -- 脱离进程组的后台子进程继续占住 stdout 管道超过 pipe_eof_timeout_ms -> 拒发结束帧并返 125
        local code2, _, err2 = run_with_pipes({
            kind = "external_kernel",
            exec_nonce = "nonce_stuck_002",
            argv = { "/bin/sh", "-c", "(setsid /bin/sleep 2 </dev/null &) ; exit 0" },
            cwd = "/tmp",
            wrap_sandbox = false,
            pipe_eof_timeout_ms = 200,
            env = { "PATH=/usr/local/bin:/usr/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp" },
        }, "")
        assert.are.equal(125, code2)
        assert.is_nil(err2:find("SKYNET_EXEC_TERMINATED:", 1, true))
    end)
end)
