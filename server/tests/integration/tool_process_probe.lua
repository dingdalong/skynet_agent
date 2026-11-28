local filesystem = require("agent_filesystem")
local sandbox = require("agent.sandbox")
local workspace = require("agent.workspace")
local cjson = require("cjson")
local lfs = require("lfs")
local skynet = require("skynet")
local Runtime = require("agent.tools.runtime")
local Run = require("agent.run")

skynet.start(function()
    local ok, failure = xpcall(function()
        if os.getenv("SKYNET_TEST_PROJECT_CONTAINER") then
            local bash = require("agent.tools.buildin.exec_command")
            local config = { project_containers = true, max_processes = 8, timeout_ms = 10000, max_output_bytes = 1048576 }
            local processes = Runtime.new({
                workspace = "/workspace",
                tools = config,
                session_id = "cloud-probe",
                container_project = { directory = "aa/projects/测试呀", project_id = "cloud/测试呀", project_name = "测试呀" }
            })
            for _, mode in ipairs({ "use_default", "require_escalated" }) do
                local run = Run:new()
                local action = {
                    name = "exec_command",
                    mode = mode,
                    args = { cmd = "pwd && cat marker" },
                    timeout = 10000,
                    wait_ms = 10000,
                    max_tokens = 2000
                }
                local record = { output = "" }
                processes:prepare(bash, action, run)
                assert(action.cwd == "/workspace")
                local result = processes:execute(bash, action, run, record)
                assert(result.exit_code == 0 and result.output == "/workspace\naa\n", result.output)
            end
            local function terminal(script)
                return processes:start({ "/bin/bash", "-c", script }, "/workspace", true, "use_default", 10000,
                    Run:new(), { output = "" })
            end
            local echo = terminal("read line; echo got-$line")
            local reply = processes:collect(echo, 10000, 1024, "hello\n")
            assert(reply.exit_code == 0 and reply.output:find("got-hello", 1, true), reply.output)
            local cancel = terminal("echo ready; sleep 4; touch late")
            local started = processes:collect(cancel, 1500, 1024)
            assert(started.session_id and started.output:find("ready"), started.output)
            processes:terminate(cancel.id)
            processes:close()
            skynet.sleep(420)
            return
        end
        local root = filesystem.temporary_file("")
        os.remove(root)
        workspace.mkdir(root)
        local directory = workspace.create(root, "probe", "session-probe")
        local server = assert(filesystem.realpath("."))

        local config = {
            max_processes = 8,
            timeout_ms = 300000,
            max_output_bytes = 1048576
        }
        local processes = Runtime.new({ workspace = directory, tools = config, session_id = "probe" })
        local function run(argv, mode, tty, input, dependencies, extra_env)
            local request = Run:new()
            request.message_id = "probe-message"
            local record = { output = "" }
            local process = processes:start(argv, directory, tty, mode, 5000, request, record, dependencies, extra_env)
            local result, output = processes:collect(process, 100, 16384, input), ""
            while true do
                output = output .. result.output
                if not result.session_id then break end
                result = processes:collect(process, 100, 16384)
            end
            return result.exit_code, output
        end

        local code, text = run({ "/bin/bash", "-c", "printf sandbox-ok > result; cat result" })
        assert(code == 0 and text == "sandbox-ok", "沙盒正常执行失败: " .. text)
        code, text = run({ "/bin/bash", "-c", "printf forbidden > ../outside" })
        assert(code ~= 0 and not lfs.attributes(directory .. "/../outside"), "沙盒未阻止越界写入")
        code, text = run({ "/bin/bash", "-c", "printf outside-ok > ../outside; cat ../outside" }, "require_escalated")
        assert(code == 0 and text == "outside-ok", "沙盒外执行失败: " .. text)
        code, text = run({ "/bin/bash", "-c", "cat ../outside" })
        assert(code ~= 0 and not text:find("outside%-ok"), "沙盒未隔离其他目录读取")
        code, text = run({ "/bin/bash", "-c", 'read -r value; printf "got:%s\n" "$value"' }, nil, true, "pty-input\n")
        assert(code == 0 and text:find("got:pty%-input"), "PTY 输入失败: " .. text)
        local request = filesystem.temporary_file("*** Begin Patch\n*** Add File: patched\n+patch-ok\n*** End Patch")
        local worker = assert(filesystem.realpath("bin/agent_worker"))
        code, text = run({ worker, "patch", directory, request }, nil, false, nil, { worker, request })
        assert(code == 0 and cjson.decode(text).ok, "沙盒补丁执行失败: " .. text)
        os.remove(request)
        local timed_run = Run:new()
        timed_run.message_id = "timeout-message"
        local record = { output = "" }
        local timed_process = processes:start({ "/bin/bash", "-c", "sleep 10" }, directory,
            false, "use_default", 50, timed_run, record)
        local result
        repeat result = processes:collect(timed_process, 100, 4000) until not result.session_id
        assert(result.exit_code ~= 0 and record.error == "命令执行超时", "执行超时未终止进程")
        processes.config.max_processes = 1
        local limit_process = processes:start({ "/bin/bash", "-c", "sleep 10" }, directory,
            false, "use_default", 5000, timed_run, { output = "" })
        assert(not pcall(processes.start, processes, { "/bin/bash", "-c", "printf never" }, directory,
            false, "use_default", 5000, timed_run, { output = "" }), "运行进程数量限制失效")
        local other = Runtime.new({
            workspace = directory,
            tools = config,
            session_id = "other"
        })
        assert(not pcall(other.get, other, limit_process.id), "其他会话能访问本会话的进程")
        other:close()
        timed_run:cancel()
        repeat result = processes:collect(limit_process, 100, 4000) until not result.session_id
        assert(result.exit_code ~= 0 and limit_process.record.status == "cancelled", "取消未终止进程")
        processes.config.max_output_bytes = 4096
        local output_process = processes:start({ "/bin/bash", "-c", "printf '%8192s' x" }, directory,
            false, "use_default", 5000, timed_run, { output = "" })
        repeat result = processes:collect(output_process, 100, 4000) until not result.session_id
        assert(result.truncated and #result.output <= 4096, "输出缓冲未按上限截断")
        local function remove(path)
            if lfs.symlinkattributes(path, "mode") == "directory" then
                for name in lfs.dir(path) do if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end end
                assert(lfs.rmdir(path))
            else
                assert(os.remove(path))
            end
        end
        processes:close()
        remove(root)
        print("工具进程验证通过: " .. sandbox.platform() .. " / 沙盒 / 越界阻止 / 沙盒外 / PTY / apply_patch")
    end, debug.traceback)
    if not ok then io.stderr:write(tostring(failure), "\n") end
    os.exit(ok and 0 or 1)
end)
