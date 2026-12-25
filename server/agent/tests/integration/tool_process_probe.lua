local filesystem = require("agent_filesystem")
local workspace = require("agent.workspace")
local lfs = require("lfs")
local skynet = require("skynet")
local socket = require("skynet.socket")
local Runtime = require("agent.tools.runtime")
local Run = require("agent.run")
local Bash = require("agent.tools.buildin.exec_command")
local Patch = require("agent.tools.buildin.apply_patch")
local ReadFile = require("agent.tools.buildin.read_file")
local FindFiles = require("agent.tools.buildin.find_files")
local GrepSearch = require("agent.tools.buildin.grep_search")

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then remove_tree(path .. "/" .. name) end
        end
        assert(lfs.rmdir(path))
    else
        assert(os.remove(path))
    end
end

local function spawn_fake_manager(cwd, root, lua_bin, launcher, sandbox, token, ports)
    local port_file = root .. "/sm-" .. tostring(ports):gsub("[^%w]", "_") .. ".port"
    os.remove(port_file)
    local proc = require("agent_process").spawn(launcher, cwd, {
        lua_bin,
        cwd .. "/tests/integration/fake_broker.lua",
        cwd,
        port_file,
        root,
        lua_bin,
        launcher,
        sandbox,
        token,
        ports,
    }, { "PATH=/usr/local/bin:/usr/bin:/bin" })
    local ready_deadline = skynet.now() + 300
    while not lfs.symlinkattributes(port_file) and skynet.now() < ready_deadline do
        skynet.sleep(2)
    end
    assert(lfs.symlinkattributes(port_file), "本地假 Sandbox Manager 未就绪")
    local port = assert(tonumber(filesystem.read_file(port_file, 32)))
    return proc, "127.0.0.1:" .. tostring(port)
end

skynet.start(function()
    local ok, failure = xpcall(function()
        if os.getenv("SKYNET_TEST_PROJECT_CONTAINER") then
            local dir = assert(os.getenv("SKYNET_TEST_PROJECT_DIR"))
            local project_id = assert(os.getenv("SKYNET_TEST_PROJECT_ID"))
            local sandbox_addr = assert(os.getenv("SANDBOX_MANAGER_ADDR"))
            local sandbox_token = assert(os.getenv("APP_SANDBOX_TOKEN"))
            local config = {
                sandbox_addr = sandbox_addr,
                sandbox_token = sandbox_token,
                sandbox_template = "workspace",
                app_id = "agent",
                max_processes = 8,
                timeout_ms = 10000,
                max_output_bytes = 1048576,
            }
            local runtime = Runtime:new({
                workspace = "/workspace",
                tools = config,
                session_id = "cloud-probe",
                project = { directory = dir, project_id = project_id, project_name = "测试呀" },
            })
            local run = Run:new()
            local action = {
                name = "exec_command",
                args = { cmd = "pwd && cat marker" },
                timeout = 10000,
                max_tokens = 2000,
            }
            local record = { output = "" }
            runtime:prepare(Bash, action, run, record)
            assert(action.cwd == "/workspace", "期望 /workspace 实际=" .. tostring(action.cwd))
            local result = runtime:execute(Bash, action, run, record)
            assert(result.exit_code == 0 and result.output == "/workspace\naa\n", result.output)

            -- 取消正在执行的命令，确认 stdin EOF 立即终止容器内进程且不创建 late 文件。
            local cancel_run = Run:new()
            local cancel_action = {
                name = "exec_command",
                cwd = "/workspace",
                args = { cmd = "echo ready; sleep 4; touch late" },
                timeout = 10000,
                max_tokens = 1024,
            }
            local cancel_record = { output = "" }
            local finished = false
            skynet.fork(function()
                runtime:execute(Bash, cancel_action, cancel_run, cancel_record)
                finished = true
            end)
            skynet.sleep(40)
            cancel_run:cancel()
            local wait_deadline = skynet.now() + 200
            while not finished and skynet.now() < wait_deadline do skynet.sleep(1) end
            assert(finished and cancel_record.status == "cancelled", "取消未终止容器内命令")
            runtime:close()
            skynet.sleep(420)
            return
        end

        local root = filesystem.temporary_file("")
        os.remove(root)
        workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
        local storage_key = string.rep("a", 32)
        local project_dir = workspace.create(root, "probe", storage_key)
        local binding = workspace.binding(root, "probe", {
            id = "project/" .. storage_key,
            cloud_project = "probe",
            storage_key = storage_key,
        })
        local cwd = assert(filesystem.realpath("."))
        local lua_bin = assert(filesystem.realpath("../skynet_base/bin/lua"))
        local launcher = assert(filesystem.realpath("../platform_sdk/bin/process_launcher"))
        local sandbox = "/usr/local/libexec/workspace-sandbox"
        local token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

        local listener_id, _, listen_port = socket.listen("127.0.0.1", 0)
        socket.start(listener_id, function(client_id)
            socket.start(client_id)
            socket.close(client_id)
        end)

        local default_mgr, default_addr = spawn_fake_manager(cwd, root, lua_bin, launcher, sandbox, token, "53,80,443")
        local custom_mgr, custom_addr = spawn_fake_manager(
            cwd, root, lua_bin, launcher, sandbox, token, "53,80,443," .. tostring(listen_port)
        )

        local config = {
            sandbox_addr = default_addr,
            sandbox_token = token,
            sandbox_template = "workspace",
            app_id = "agent",
            max_processes = 8,
            timeout_ms = 300000,
            max_output_bytes = 1048576,
        }
        local runtime = Runtime:new({
            workspace = "/workspace",
            tools = config,
            session_id = "probe",
            project = binding,
        })

        local function run_cmd(cmd, timeout, addr_override)
            local prev_addr = config.sandbox_addr
            if addr_override ~= nil then config.sandbox_addr = addr_override end
            local req = Run:new()
            req.message_id = "probe-message"
            local record = { output = "" }
            local action = {
                name = "exec_command",
                args = { cmd = cmd },
                timeout = timeout or 5000,
                max_tokens = 4000,
            }
            runtime:prepare(Bash, action, req, record)
            local res = runtime:execute(Bash, action, req, record)
            config.sandbox_addr = prev_addr
            return res, record
        end

        local ok_all, test_err = xpcall(function()
            -- 1. 常规命令执行
            local res = run_cmd("printf sandbox-ok > result; cat result")
            assert(res.exit_code == 0 and res.output == "sandbox-ok", "正常执行失败: " .. tostring(res.output))

            -- 2. apply_patch 正常写入与越界拒绝
            local patch_run = Run:new()
            local patch_action = {
                name = "apply_patch",
                args = { patch = "*** Begin Patch\n*** Add File: patched\n+patch-ok\n*** End Patch" },
            }
            local patch_record = { output = "" }
            runtime:prepare(Patch, patch_action, patch_run, patch_record)
            local patch_res = runtime:execute(Patch, patch_action, patch_run, patch_record)
            assert(patch_res.ok == true, "补丁执行失败")
            assert(filesystem.read_file(project_dir .. "/patched", 64) == "patch-ok\n")
            assert(not pcall(runtime.prepare, runtime, Patch, {
                name = "apply_patch",
                args = { patch = "*** Begin Patch\n*** Add File: ../outside\n+nope\n*** End Patch" },
            }, patch_run, { output = "" }), "补丁未拒绝越界路径")

            -- 2b. 只读专用工具（read_file / find_files / grep_search）在无网络 Landlock 沙盒中并发执行
            filesystem.atomic_write(project_dir .. "/.gitignore", "ignored.tmp\n", false)
            filesystem.atomic_write(project_dir .. "/ignored.tmp", "rg-needle-ignored\n", false)
            filesystem.atomic_write(project_dir .. "/note.txt", "line-one\nrg-needle-hit\n", false)
            filesystem.atomic_write(project_dir .. "/bin.dat", "ab\0cd", false)
            assert(lfs.link(project_dir .. "/note.txt", project_dir .. "/sym.txt", true))

            local ro_run = Run:new()
            local ro_results = {}
            local ro_done = 0
            local ro_specs = {
                { ReadFile,   { name = "read_file", args = { path = "note.txt", start_line = 2, end_line = 2 } } },
                { FindFiles,  { name = "find_files", args = { glob = "*.txt" } } },
                { GrepSearch, { name = "grep_search", args = { pattern = "rg-needle" } } },
            }
            for idx, item in ipairs(ro_specs) do
                skynet.fork(function()
                    local tool_mod, tool_action = item[1], item[2]
                    tool_action.workspace = "/workspace"
                    local rec = { output = "" }
                    runtime:prepare(tool_mod, tool_action, ro_run, rec)
                    ro_results[idx] = runtime:execute(tool_mod, tool_action, ro_run, rec)
                    ro_done = ro_done + 1
                end)
            end
            local ro_deadline = skynet.now() + 500
            while ro_done < #ro_specs and skynet.now() < ro_deadline do skynet.sleep(1) end
            assert(ro_done == #ro_specs, "并发只读工具未在期限内完成")
            assert(ro_results[1].ok and ro_results[1].content == "2: rg-needle-hit", "read_file 返回异常")
            assert(ro_results[2].ok and ro_results[2].count == 1 and ro_results[2].files[1] == "note.txt",
                "find_files 返回异常")
            assert(ro_results[3].ok and ro_results[3].count == 1
                and ro_results[3].matches[1] == "note.txt:2:rg-needle-hit", "grep_search 返回异常")
            local bin_action = { name = "read_file", args = { path = "bin.dat" }, workspace = "/workspace" }
            runtime:prepare(ReadFile, bin_action, ro_run, { output = "" })
            assert(runtime:execute(ReadFile, bin_action, ro_run, { output = "" }).ok == false, "未拒绝二进制文件")
            local sym_action = { name = "read_file", args = { path = "sym.txt" }, workspace = "/workspace" }
            runtime:prepare(ReadFile, sym_action, ro_run, { output = "" })
            assert(runtime:execute(ReadFile, sym_action, ro_run, { output = "" }).ok == false, "未拒绝符号链接读取")

            -- 3. Landlock TCP 出口白名单由 SKYNET_SANDBOX_TCP_PORTS 单一真源控制
            local blocked = run_cmd("exec 3<>/dev/tcp/127.0.0.1/" .. listen_port)
            assert(blocked.exit_code ~= 0, "Landlock 未拦截非白名单 TCP 端口 " .. tostring(listen_port))
            local allowed = run_cmd("exec 3<>/dev/tcp/127.0.0.1/" .. listen_port, 5000, custom_addr)
            assert(allowed.exit_code == 0, "Landlock 未放行白名单 TCP 端口: " .. tostring(allowed.output))

            -- 4. 伪造令牌被拒绝并返回 error 帧
            local prev_tok = config.sandbox_token
            config.sandbox_token = "forged-token"
            local bad_ok = pcall(run_cmd, "echo nope")
            config.sandbox_token = prev_tok
            assert(not bad_ok, "伪造令牌未被拒绝")

            -- 5. 超时终止前台进程组
            local timed_res, timed_record = run_cmd("sleep 10", 150)
            assert(timed_res.exit_code ~= 0 and timed_record.error == "命令执行超时", "执行超时未终止进程")

            -- 6. max_processes 数量上限（后台即时拒收、短操作排队）与取消终止
            config.max_processes = 1
            local cancel_run = Run:new()
            cancel_run.message_id = "cancel-message"
            local cancel_record = { output = "" }
            local cancel_done = false
            local cancel_res
            skynet.fork(function()
                cancel_res = runtime:run_shell({
                    args = { cmd = "sleep 10" },
                    cwd = project_dir,
                    timeout = 5000,
                    max_tokens = 4000,
                }, cancel_run, cancel_record)
                cancel_done = true
            end)
            skynet.sleep(10)
            -- 后台任务满槽直接报 process_limit_reached
            assert(not pcall(runtime.start, runtime, {
                kind = "shell",
                background = true,
                argv = { "/bin/bash", "-c", "printf never" },
                cwd = project_dir,
            }, 5000, cancel_run, { output = "" }), "后台运行进程数量限制失效")
            -- 短操作满槽自动排队，待前序任务被取消释放槽位后立即继续执行
            local queued_run = Run:new()
            queued_run.message_id = "queued-message"
            local queued_done, queued_res = false, nil
            skynet.fork(function()
                queued_res = runtime:run_shell({
                    args = { cmd = "printf queued_ok" },
                    cwd = project_dir,
                    timeout = 5000,
                    max_tokens = 4000,
                }, queued_run, { output = "" })
                queued_done = true
            end)
            skynet.sleep(5)
            assert(not queued_done, "满槽短操作应挂起排队而非并发突破上限")
            cancel_run:cancel()
            local cancel_deadline = skynet.now() + 200
            while (not cancel_done or not queued_done) and skynet.now() < cancel_deadline do skynet.sleep(1) end
            assert(cancel_done and cancel_res.exit_code ~= 0 and cancel_record.status == "cancelled", "取消未终止进程")
            assert(queued_done and queued_res.exit_code == 0 and queued_res.output == "queued_ok", "排队短操作未在释放后放行")
            config.max_processes = 8

            -- 7. 输出截断
            config.max_output_bytes = 4096
            local big_res = run_cmd("printf '%8192s' x")
            assert(big_res.truncated and #big_res.output <= 4096, "输出缓冲未按上限截断")
            config.max_output_bytes = 1048576

            -- 8. setsid nohup 后台进程在命令结束后继续存活
            local bg_res = run_cmd("setsid nohup sleep 30 </dev/null >/dev/null 2>&1 & echo $!")
            assert(bg_res.exit_code == 0, "后台进程启动失败: " .. tostring(bg_res.output))
            local bg_pid = tonumber(bg_res.output:match("(%d+)"))
            assert(bg_pid and bg_pid > 1, "未获取到后台进程 PID")
            local alive = require("posix.signal").kill(bg_pid, 0)
            assert(alive == 0, "setsid nohup 后台进程被误杀")
            pcall(require("posix.signal").kill, bg_pid, require("posix.signal").SIGKILL)

            -- 9. release 直连 TCP Sandbox Manager
            Runtime.release(binding, config)
            runtime:close()
        end, debug.traceback)

        socket.close(listener_id)
        default_mgr:terminate()
        default_mgr:close()
        custom_mgr:terminate()
        custom_mgr:close()
        remove_tree(root)
        assert(ok_all, test_err)
        print("工具执行验证通过: TCP 自有帧直连 / SKYNET_SANDBOX_TCP_PORTS Landlock / 伪造令牌拦截 / 超时取消 / 截断 / setsid 后台进程 / apply_patch")
    end, debug.traceback)
    if not ok then io.stderr:write(tostring(failure), "\n") end
    os.exit(ok and 0 or 1)
end)
