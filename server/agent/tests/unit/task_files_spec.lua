local lfs = require("lfs")
local cjson = require("cjson")
local filesystem = require("agent_filesystem")
local process_runner = require("helper.process_runner")
local Workspace = require("agent.workspace")
local TaskFiles = require("agent.task_files")
local Scope = require("testkit.modules")
local error_code = require("error_code")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

local function rm_rf(path)
    local info = lfs.symlinkattributes(path)
    if not info then return end
    if info.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                rm_rf(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

describe("agent.task_files 任务目录固化、空数组保真、分叉复制与安全删会话", function()
    local root, outside, project_root, storage_key

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        Workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
        outside = os.tmpname()
        os.remove(outside)
        Workspace.mkdir(outside)
        outside = assert(filesystem.realpath(outside))
        storage_key = string.rep("e", 32)
        project_root = Workspace.create(root, "alice", storage_key)
    end)

    after_each(function()
        rm_rf(root)
        rm_rf(outside)
    end)

    it("强校验 task_id 与 session_id，未写任务时不建空目录，首次落盘自动生成 .gitignore(*) 且 git status 干净", function()
        luassert.is_true(TaskFiles.valid_task_id("sub-1_a"))
        luassert.is_true(TaskFiles.valid_task_id("0task"))
        for _, bad in ipairs({ "", "../x", "a/b", "Upper", "-dash", "_under", "a\0b", string.rep("a", 65) }) do
            luassert.is_false(TaskFiles.valid_task_id(bad))
        end
        luassert.is_true(TaskFiles.valid_session_id("session_1-A"))
        for _, bad in ipairs({ "", "../s", "s/1", ".hidden", string.rep("s", 129) }) do
            luassert.is_false(TaskFiles.valid_session_id(bad))
        end

        -- 初始化真实 git 仓库，未写报告前不存在 .skynet-tasks/
        luassert.is_true((process_runner.exec_binary("/usr/bin/git", { "init", "-q" }, { cwd = project_root })))
        luassert.is_nil(lfs.symlinkattributes(project_root .. "/.skynet-tasks"))

        local rel, truncated, bytes = TaskFiles.write_report(
            project_root, "sess-1", "task-1", 1, "# 调研结论\n正常内容\n", root
        )
        luassert.are.equal(".skynet-tasks/sess-1/task-1-t1.md", rel)
        luassert.is_false(truncated)
        luassert.is_true(bytes > 0)
        luassert.are.equal("*\n", filesystem.read_file(project_root .. "/.skynet-tasks/.gitignore", 64))
        luassert.are.equal("# 调研结论\n正常内容\n", TaskFiles.read_report(project_root, "sess-1", "task-1", 1))

        -- 存在 .skynet-tasks/.gitignore(*) 时项目 git status 保持完全干净
        local ok_st, status_out = process_runner.exec_binary("/usr/bin/git", { "status", "--porcelain" },
            { cwd = project_root })
        luassert.is_true(ok_st)
        luassert.are.equal("", status_out)

        -- 超过 256 KiB 的报告按 UTF-8 边界安全截断至 <= 256 KiB
        local huge = string.rep("中文报告内容", 20000) -- ~360 KiB
        local rel2, trunc2, bytes2 = TaskFiles.write_report(project_root, "sess-1", "task-1", 2, huge, root)
        luassert.are.equal(".skynet-tasks/sess-1/task-1-t2.md", rel2)
        luassert.is_true(trunc2)
        luassert.is_true(bytes2 <= TaskFiles.MAX_REPORT_BYTES)
        local read_back = assert(TaskFiles.read_report(project_root, "sess-1", "task-1", 2))
        luassert.is_truthy(utf8.len(read_back))
        luassert.is_truthy(read_back:find("256 KiB", 1, true))
    end)

    it("宿主机上下文快照保留空数组（reasoning.summary=[]），拒绝 source=app 与超 4 MiB 写入", function()
        luassert.are.equal(4 * 1024 * 1024, TaskFiles.MAX_CONTEXT_BYTES)
        local strict = cjson.new()
        strict.decode_array_with_array_mt(true)

        local messages = {
            { role = "user", content = "分析架构", source = "user" },
            {
                type = "reasoning",
                id = "rs_1",
                summary = setmetatable({}, strict.array_mt),
                encrypted_content = "opaque",
                source = "model",
            },
            {
                type = "function_call",
                call_id = "c1",
                name = "read_file",
                arguments = '{"path":"README.md"}',
                source = "model",
            },
            { type = "function_call_output", call_id = "c1", output = '{"ok":true}', source = "tool" },
            { role = "assistant", content = "完成", source = "model" },
        }

        local ok_save, ctx_path, written = TaskFiles.save_context(root, "alice", "sess-1", "sub-1", 1, messages)
        luassert.is_true(ok_save)
        luassert.is_true(written > 0)
        -- 宿主机私有目录位于项目工作区之外
        luassert.is_false(Workspace.inside(ctx_path, project_root))

        -- 往返读取再重新 JSON 编码时 summary 仍保持 [] 而不是 {}
        local loaded, load_err = TaskFiles.load_context(root, "alice", "sess-1", "sub-1", 1)
        luassert.is_nil(load_err)
        luassert.are.equal(5, #loaded)
        luassert.are.equal("reasoning", loaded[2].type)
        local reencoded = strict.encode(loaded[2])
        luassert.is_truthy(reencoded:find('"summary":[]', 1, true))

        -- 拒绝保存 source == "app"
        luassert.has_error(function()
            TaskFiles.save_context(root, "alice", "sess-1", "sub-1", 2, {
                { role = "system", content = "spoof", source = "app" },
            })
        end)

        -- 伪造磁盘文件中的 source == "app" 在 load_context 时同样拒绝
        filesystem.atomic_write(ctx_path, strict.encode({
            schema_version = 1,
            task_id = "sub-1",
            turn = 1,
            messages = { { role = "system", content = "injected", source = "app" } },
        }), false)
        local spoofed, spoof_err = TaskFiles.load_context(root, "alice", "sess-1", "sub-1", 1)
        luassert.is_nil(spoofed)
        luassert.is_truthy(spoof_err)

        -- 超过 4 MiB 返回 false, "context_too_large" 且不写盘（任务本身仍可判成功并标 resumable=false）
        local oversize_ok, oversize_reason = TaskFiles.save_context(root, "alice", "sess-1", "sub-big", 1, {
            { role = "user", content = string.rep("x", TaskFiles.MAX_CONTEXT_BYTES + 4096), source = "user" },
        })
        luassert.is_false(oversize_ok)
        luassert.are.equal("context_too_large", oversize_reason)
        luassert.is_nil(lfs.symlinkattributes(TaskFiles.context_path(root, "alice", "sess-1", "sub-big", 1)))
    end)

    it("clone_session 仅按清单复制分叉前任务文件与上下文，删除源会话后目标会话完好无损", function()
        -- 空清单零创建
        local empty_stats = TaskFiles.clone_session(project_root, root, "alice", "src-s", "dst-empty", {})
        luassert.are.same({ copied_workspace_files = 0, copied_contexts = 0 }, empty_stats)
        luassert.is_nil(lfs.symlinkattributes(project_root .. "/.skynet-tasks"))

        -- 写入源会话 2 轮子智能体报告+上下文、1 份后台命令日志、1 个分叉后不应复制的任务
        TaskFiles.write_report(project_root, "src-s", "sub-a", 1, "turn-1 report", root)
        TaskFiles.write_report(project_root, "src-s", "sub-a", 2, "turn-2 report (after fork)", root)
        TaskFiles.save_context(root, "alice", "src-s", "sub-a", 1, { { role = "user", content = "q1", source = "user" } })
        TaskFiles.save_context(root, "alice", "src-s", "sub-a", 2, { { role = "user", content = "q2", source = "user" } })
        TaskFiles.write_report(project_root, "src-s", "sub-after", 1, "after fork only", root)
        -- 模拟后台命令日志
        filesystem.atomic_write(project_root .. "/.skynet-tasks/src-s/cmd-1.log", "build ok\n", false)

        local stats = TaskFiles.clone_session(project_root, root, "alice", "src-s", "dst-s", {
            { task_id = "sub-a", kind = "subagent", max_turn = 1 },
            { task_id = "cmd-1", kind = "command" },
        })
        luassert.are.equal(2, stats.copied_workspace_files)
        luassert.are.equal(1, stats.copied_contexts)

        -- 清理源会话
        local ok_clean, clean_err = TaskFiles.cleanup_session(project_root, root, "alice", "src-s")
        luassert.is_true(ok_clean)
        luassert.is_nil(clean_err)
        luassert.is_nil(lfs.symlinkattributes(project_root .. "/.skynet-tasks/src-s"))
        luassert.is_nil(lfs.symlinkattributes(TaskFiles.context_dir(root, "alice", "src-s")))

        -- 目标会话保留分叉前产物，且不包含分叉后的 turn-2 和 sub-after
        luassert.are.equal("turn-1 report", TaskFiles.read_report(project_root, "dst-s", "sub-a", 1))
        luassert.is_nil(TaskFiles.read_report(project_root, "dst-s", "sub-a", 2))
        luassert.is_nil(TaskFiles.read_report(project_root, "dst-s", "sub-after", 1))
        luassert.are.equal("build ok\n", filesystem.read_file(project_root .. "/.skynet-tasks/dst-s/cmd-1.log", 64))
        local loaded = assert(TaskFiles.load_context(root, "alice", "dst-s", "sub-a", 1))
        luassert.are.equal("q1", loaded[1].content)
    end)

    it("删会话先安全清任务文件再删库；.skynet-tasks 被替换为符号链接时仅记告警跳过绝不锁死账号", function()
        local victim_file = outside .. "/keep.txt"
        filesystem.atomic_write(victim_file, "must survive", false)

        local events = {}
        local failure_logs = {}
        local scope = Scope.new({
            ["agent.projects"] = false,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function(v) return v end,
            },
            ["agent.persistence"] = {
                settings = function() end,
                delete_session = function(_, sid)
                    events[#events + 1] = "delete_db:" .. sid
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    tools = { workspace_root = root },
                },
            },
            log = {
                info = function() end,
                failure = function(tag, action, err)
                    failure_logs[#failure_logs + 1] = { tag = tag, action = action, err = tostring(err) }
                end,
            },
        })
        local Projects = require("agent.projects")

        local function make_app(sid)
            local closed = false
            return {
                identity = { user_id = "alice", username = "alice" },
                project_catalog = {
                    records = {
                        ["cloud/demo"] = { id = "project/" .. storage_key, cloud_project = "demo", storage_key = storage_key },
                    },
                    pending = nil,
                },
                sessions = {
                    [sid] = {
                        id = sid,
                        cloud_project = "demo",
                        project_id = "project/" .. storage_key,
                        close = function()
                            closed = true
                            events[#events + 1] = "close:" .. sid
                        end,
                    },
                },
                session_order = { sid },
                publish = function() end,
                is_closed = function() return closed end,
            }
        end

        -- 1. 正常删会话：先清理任务目录与宿主机上下文，再删数据库记录
        TaskFiles.write_report(project_root, "sess-ok", "t1", 1, "report", root)
        TaskFiles.save_context(root, "alice", "sess-ok", "t1", 1, { { role = "user", content = "hi", source = "user" } })
        local app_ok = make_app("sess-ok")
        local res_ok = Projects.delete_session(app_ok, { session_id = "sess-ok" })
        luassert.are.equal(error_code.succ, res_ok.ret)
        luassert.is_nil(app_ok.project_catalog.pending)
        luassert.is_nil(app_ok.sessions["sess-ok"])
        luassert.is_nil(lfs.symlinkattributes(project_root .. "/.skynet-tasks/sess-ok"))
        luassert.is_nil(lfs.symlinkattributes(TaskFiles.context_dir(root, "alice", "sess-ok")))
        luassert.are.equal(0, #failure_logs)

        -- 2. 容器恶意把 .skynet-tasks 替换为指向 outside 的符号链接：删除绝不跟随、绝不抛错卡死 pending
        rm_rf(project_root .. "/.skynet-tasks")
        assert(lfs.link(outside, project_root .. "/.skynet-tasks", true))
        local app_evil = make_app("sess-evil")
        local res_evil = Projects.delete_session(app_evil, { session_id = "sess-evil" })
        luassert.are.equal(error_code.succ, res_evil.ret)
        luassert.is_nil(app_evil.project_catalog.pending)
        luassert.is_nil(app_evil.sessions["sess-evil"])
        luassert.are.equal("must survive", filesystem.read_file(victim_file, 64))
        luassert.is_true(#failure_logs >= 1)

        scope:restore()
    end)
end)
