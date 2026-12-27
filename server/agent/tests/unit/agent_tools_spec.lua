local FakeLlm = require("tests.support.fake_llm")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local workspace = require("agent.workspace")
local Scope = require("testkit.modules")

describe("Agent 工作区与内置工具", function()
    local root
    before_each(function()
        root = os.tmpname()
        os.remove(root)
        workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
    end)
    after_each(function()
        local function remove(path)
            if lfs.symlinkattributes(path, "mode") == "directory" then
                for name in lfs.dir(path) do if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end end
                assert(lfs.rmdir(path))
            else
                assert(os.remove(path))
            end
        end
        remove(root)
    end)

    it("移除云端项目时仅删除当前账号的目录、独立项目 CLI 状态与其中的链接", function()
        local key = string.rep("a", 32)
        local key_b = string.rep("b", 32)
        local path = workspace.create(root, "a", key)
        local other = workspace.create(root, "b", key)
        local peer_same_user = workspace.create(root, "a", key_b)
        local marker = other .. "/keep"
        filesystem.atomic_write(marker, "keep", true)
        assert(lfs.link(other, path .. "/link", true))

        -- 独立项目 CLI 状态位于 <user>/project-cli-state/<storage_key>/codex，完全脱离项目源码目录
        local cli_state_a = workspace.ensure_project_cli_state(root, "a", key, "codex")
        local cli_state_peer = workspace.ensure_project_cli_state(root, "a", key_b, "codex")
        local cli_state_other = workspace.ensure_project_cli_state(root, "b", key, "codex")
        assert.is_false(workspace.inside(cli_state_a.path, path))
        assert.is_truthy(cli_state_a.subpath:match("^[0-9a-f]+/project%-cli%-state/" .. key .. "/codex$"))
        filesystem.atomic_write(cli_state_a.path .. "/state.sqlite", "sqlite-a", true)
        filesystem.atomic_write(cli_state_peer.path .. "/state.sqlite", "sqlite-peer", true)
        filesystem.atomic_write(cli_state_other.path .. "/state.sqlite", "sqlite-other", true)

        -- 项目源码目录内零 Codex SQLite 文件
        assert.is_nil(lfs.attributes(path .. "/cli-state"))
        assert.is_nil(lfs.attributes(path .. "/state.sqlite"))

        workspace.remove(root, "a", key)
        workspace.remove(root, "a", key)
        assert.is_nil(lfs.attributes(path))
        assert.is_nil(lfs.attributes(workspace.project_cli_state_root(root, "a", key)))
        assert.equal("keep", filesystem.read_file(marker, 8))
        assert.equal("sqlite-peer", filesystem.read_file(cli_state_peer.path .. "/state.sqlite", 32))
        assert.equal("sqlite-other", filesystem.read_file(cli_state_other.path .. "/state.sqlite", 32))
        assert.is_truthy(lfs.attributes(peer_same_user, "mode") == "directory")
    end)

    describe("静态注册内置工具与展示上限", function()
        local scope, Tools

        before_each(function()
            scope = Scope.new({
                ["agent.tools"] = false,
                skynet = {},
                ["agent.tools.runtime"] = false,
                ["skynet.socket"] = {},
                ["agent.permission.llm_judge"] = {
                    new = function()
                        return { decide = function() return true end }
                    end,
                },
                log = { info = function() end, failure = function() end },
            })
            Tools = require("agent.tools")
        end)
        after_each(function()
            if scope then scope:restore() end
        end)

        it("静态注册按固定顺序加载内置工具，并支持热修动态查找方法", function()
            local registry = Tools.discover()
            local names = {}
            for _, spec in ipairs(registry.specs) do names[#names + 1] = spec.name end
            assert.are.same({
                "ai_review_release", "app_repo", "apply_patch", "ask_user", "browser", "cancel_task",
                "deploy_test_app", "exec_command", "find_files", "get_test_logs", "grep_search", "inspect_video",
                "message_subagent", "read_file", "read_skill", "spawn_subagent", "submit_release", "update_plan",
                "wait_tasks", "web_fetch", "workflow_get_state", "workflow_propose_changes",
            }, names)
            local instance = Tools:new({ tool_registry = registry, workspace = root, tools = {}, permission = {} }, {})
            assert.is_false(instance:supports_parallel("web_fetch"))
            assert.is_true(instance:supports_parallel("workflow_get_state"))
            assert.is_false(instance:supports_parallel("workflow_propose_changes"))
            assert.is_false(instance:supports_parallel("ai_review_release"))
            assert.is_false(instance:supports_parallel("app_repo"))
            assert.is_true(instance:supports_parallel("cancel_task"))
            assert.is_true(instance:supports_parallel("spawn_subagent"))
            assert.is_true(instance:supports_parallel("message_subagent"))
            assert.is_true(instance:supports_parallel("inspect_video"))
            assert.is_true(instance:supports_parallel("read_file"))
            assert.is_true(instance:supports_parallel("read_skill"))
            assert.is_true(instance:supports_parallel("find_files"))
            assert.is_true(instance:supports_parallel("grep_search"))
            assert.is_true(instance:supports_parallel("get_test_logs"))
            assert.is_false(instance:supports_parallel("apply_patch"))
            assert.is_false(instance:supports_parallel("ask_user"))
            assert.is_false(instance:supports_parallel("deploy_test_app"))
            assert.is_false(instance:supports_parallel("exec_command"))
            assert.is_false(instance:supports_parallel("browser"))
            assert.is_false(instance:supports_parallel("submit_release"))
            assert.is_false(instance:supports_parallel("update_plan"))
            assert.is_false(instance:supports_parallel("wait_tasks"))
            assert.is_false(instance:aborts_batch_on_error("update_plan"))
            assert.is_false(instance:aborts_batch_on_error("wait_tasks"))
            assert.is_true(instance:aborts_batch_on_error("apply_patch"))

            local sub_registry = Tools.subset(registry, Tools.READONLY_SUBAGENT_TOOLS)
            local sub_names = {}
            for _, spec in ipairs(sub_registry.specs) do sub_names[#sub_names + 1] = spec.name end
            assert.are.same({ "find_files", "get_test_logs", "grep_search", "read_file", "read_skill" }, sub_names)

            local probe = {
                spec = {
                    type = "function",
                    name = "probe",
                    description = "工具注册探针",
                    parameters = { type = "object", properties = {} },
                },
                prepare = function(action) action.cwd = action.workspace end,
                execute = function(action) return { ok = true, output = action.cwd } end,
            }
            local custom_scope = Scope.new({ ["agent.tools.buildin.probe"] = probe })
            local custom_registry = Tools.discover({
                "agent.tools.buildin.apply_patch",
                "agent.tools.buildin.probe",
            })
            local tools = Tools:new({ tool_registry = custom_registry, workspace = root, tools = {}, permission = {} },
                {})
            local call = { name = "probe", arguments = "{}" }
            assert.are.equal(root, tools:execute(call, {}, {}, {}).output)
            local effects = 0
            probe.execute = function()
                effects = effects + 1
                return { ok = true }
            end
            assert.is_false(tools:execute(call, {}, { cancelled = true }, {}).ok)
            assert.are.equal(0, effects)
            assert.is_true(tools:execute(call, {}, {}, {}).ok)
            assert.are.equal(1, effects)
            assert.matches("未知工具", tools:execute({ name = "unknown", arguments = "{}" }, {}, {}, {}).error)
            custom_scope:restore()
        end)

        it("单条工具展示副本按 UTF-8 边界裁剪至 32 KiB 以内", function()
            local truncated, cut = Tools.truncate_utf8("你好世界", 28)
            assert.is_false(cut)
            assert.are.equal("你好世界", truncated)
            local short, was_cut = Tools.truncate_utf8(string.rep("中", 100), 40)
            assert.is_true(was_cut)
            assert.is_true(#short <= 40)
            assert.is_truthy(utf8.len(short))

            local record = {
                id = "t1",
                name = "apply_patch",
                arguments = '{"patch":"' .. string.rep("参", 20000) .. '"}',
                output = string.rep("输", 20000),
                status = "completed",
                patch_diffs = {
                    { path = "a.lua", operation = "update", unified_diff = string.rep("+line\n", 5000) },
                },
            }
            local capped = Tools.cap_tool_display(record)
            assert.is_true(capped.truncated)
            assert.is_true(capped.patch_diff_omitted)
            assert.is_truthy(utf8.len(capped.arguments))
            assert.is_truthy(utf8.len(capped.output))
            assert.is_true(#capped.arguments + #capped.output <= 32 * 1024)
            -- 原记录未被原地修改。
            assert.is_true(#record.output > 32 * 1024)
        end)

        it("只把执行差异交给工具展示记录，不放进模型结果", function()
            local tools = Tools:new({ tool_registry = Tools.discover(), workspace = root, tools = {}, permission = {} },
                {})
            tools.runtime.prepare = function(_, _, action) return action end
            local files = { { path = "notes.md", operation = "update", unified_diff = "@@ -1,0 +2,1 @@\n+added\n" } }
            tools.runtime.execute = function()
                return { ok = true, changed_files = { "notes.md" }, patch_diffs = files }
            end
            local args = require("cjson").encode({ patch = "*** Begin Patch\n*** End Patch" })
            local record = {}
            local result = tools:execute({ name = "apply_patch", arguments = args }, {}, {}, record)
            assert.are.same({ ok = true, changed_files = { "notes.md" } }, result)
            assert.are.same(files, record.patch_diffs)
        end)

        it("浏览器工具校验参数、保存工作区截图与不可变副本并输出多模态模型结果", function()
            local json = require("cjson")
            local crypto = require("helper.crypto")
            local sample_jpeg = "\255\216\255\224\0\16JFIF\0\1\1\0\0\1\0\1\0\0\255\217"
            local sample_b64 = crypto.base64_encode(sample_jpeg)
            local received_task
            local tools = Tools:new({
                tool_registry = Tools.discover(),
                workspace = root,
                project_root = root,
                session_id = "sess-browser",
                tools = {
                    timeout_ms = 300000,
                },
                permission = { timeout_ticks = 3000 }
            }, {})
            local default_browser = function(_, task)
                received_task = task
                if task.action == "screenshot" then
                    return {
                        ok = true,
                        action = "screenshot",
                        url = "http://127.0.0.1:4173/",
                        title = "预览",
                        mime_type = "image/jpeg",
                        width = 1280,
                        height = 800,
                        bytes = #sample_jpeg,
                        image_base64 = sample_b64
                    }
                end
                return {
                    ok = true,
                    action = task.action,
                    url = "http://127.0.0.1:4173/",
                    title = "预览",
                    snapshot = "[frame 0 · main]\n- @e1 button \"提交\""
                }
            end
            tools.runtime.browser = default_browser
            tools.runtime.write_workspace_binary = function(_, relative, base64_data)
                return workspace.write_binary(root, relative, base64_data)
            end

            local nav_record = {}
            local nav_result = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "navigate", url = "http://127.0.0.1:4173/" })
            }, {}, {}, nav_record)
            assert.is_true(nav_result.ok)
            assert.are.equal("sess-browser", received_task.session_id)
            assert.are.equal("completed", nav_record.status)
            assert.matches("@e1 button", nav_record.output, 1, true)
            assert.is_string(Tools.format_model_output(nav_result, root))

            local shot_record = {}
            local shot_result = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "screenshot", path = "shots/home.jpg" })
            }, {}, {}, shot_record)
            assert.is_true(shot_result.ok)
            assert.are.equal("shots/home.jpg", shot_result.path)
            assert.is_nil(shot_result.image_base64)
            assert.is_nil(shot_result._image_url)
            assert.is_table(shot_result.image_paths)
            assert.are.equal(1, #shot_result.image_paths)
            assert.matches("^%.skynet%-attachments/browser%-%x+%-screenshot%.jpg$", shot_result.image_paths[1])
            assert.are.same(shot_result.image_paths, shot_record.image_paths)
            assert.are.same({ "shots/home.jpg" }, shot_record.changed_files)
            assert.is_nil(shot_record.output:find(sample_b64, 1, true))
            assert.are.equal(sample_jpeg, filesystem.read_file(root .. "/shots/home.jpg", 64))
            assert.are.equal(sample_jpeg, filesystem.read_file(root .. "/" .. shot_result.image_paths[1], 64))

            local multimodal = Tools.format_model_output(shot_result, root)
            assert.are.equal("table", type(multimodal))
            assert.are.equal("input_text", multimodal[1].type)
            assert.is_nil(multimodal[1].text:find(sample_b64, 1, true))
            assert.are.equal("input_image", multimodal[2].type)
            assert.are.equal("data:image/jpeg;base64," .. sample_b64, multimodal[2].image_url)

            local no_img_record = {}
            local no_img_result = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "screenshot", include_image = false })
            }, {}, {}, no_img_record)
            assert.is_nil(no_img_result._image_url)
            assert.is_nil(no_img_result.image_paths)
            assert.is_string(Tools.format_model_output(no_img_result, root))
            assert.is_table(no_img_record.image_paths)

            -- reload 与批量 click(refs) 免权限审查，允许重复引用并正确透传参数。
            local judge_calls = 0
            tools.judge = {
                decide = function()
                    judge_calls = judge_calls + 1
                    return true, "ok"
                end,
            }
            local reload_res = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "reload", wait_until = "domcontentloaded" })
            }, {}, {}, {})
            assert.is_true(reload_res.ok)
            assert.are.equal("reload", received_task.action)
            assert.are.equal("domcontentloaded", received_task.wait_until)
            assert.are.equal(0, judge_calls)

            local batch_res = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "click", refs = { "@e1", "@e1", "@e2" } })
            }, {}, {}, {})
            assert.is_true(batch_res.ok)
            assert.are.same({ "@e1", "@e1", "@e2" }, received_task.refs)
            assert.are.equal(0, judge_calls)

            local too_many_refs = {}
            for i = 1, 21 do too_many_refs[i] = "@e" .. tostring(i) end

            for _, bad in ipairs({
                { action = "navigate",   url = "web-host" },
                { action = "navigate",   url = "file:///etc/passwd" },
                { action = "navigate",   url = "javascript:alert(1)" },
                { action = "navigate",   url = "data:text/html,<h1>x</h1>" },
                { action = "navigate",   url = "ftp://example.com/file" },
                { action = "click" },
                { action = "click",      refs = {} },
                { action = "click",      refs = { "@e1", "   " } },
                { action = "click",      refs = too_many_refs },
                { action = "click",      ref = "@e1",                      refs = { "@e1" } },
                { action = "click",      selector = "#btn",                refs = { "@e1" } },
                { action = "hover",      ref = "@e1",                      refs = { "@e1" } },
                { action = "fill",       ref = "e1" },
                { action = "viewport",   width = 100,                      height = 800 },
                { action = "screenshot", path = "../escape.jpg" },
                { action = "screenshot", format = "bmp" },
                { action = "navigate", url = "https://example.com", sandbox_permissions = "require_escalated",
                    justification = "越权" },
            }) do
                local bad_res = tools:execute({ name = "browser", arguments = json.encode(bad) }, {}, {}, {})
                assert.is_false(bad_res.ok)
            end
            assert.are.equal(0, judge_calls)

            -- 含中文的超长浏览器快照按 UTF-8 边界安全截断。
            tools.runtime.browser = function()
                return { ok = true, action = "snapshot", url = "http://127.0.0.1:4173/", snapshot = string.rep("中", 7000) }
            end
            local big_record = {}
            local big_res = tools:execute({ name = "browser", arguments = json.encode({ action = "snapshot" }) },
                {}, {}, big_record)
            tools.runtime.browser = default_browser
            assert.is_true(big_res.ok)
            assert.is_true(#big_record.output <= 16384)
            assert.is_truthy(utf8.len(big_record.output))
        end)

        it("共用 base64 模块严格校验填充，未知工具与非法参数被拒绝", function()
            local json = require("cjson")
            local base64 = require("agent.base64")
            assert.are.equal("hello", base64.decode("aGVsbG8="))
            assert.are.equal("\1\2\3\4", base64.decode("AQIDBA=="))
            for _, invalid in ipairs({ "abc", "AA=A", "AA==AAAA", "!!!!" }) do
                assert.has_error(function() base64.decode(invalid) end)
            end

            local tools = Tools:new({
                tool_registry = Tools.discover(),
                workspace = root,
                session_id = "sess-internal",
                tools = { timeout_ms = 300000 },
                permission = { timeout_ticks = 3000 }
            }, {})
            local rejected = tools:execute({
                name = "exec_command",
                arguments = json.encode({ cmd = "echo hi", tty = true })
            }, {}, {}, {})
            assert.is_false(rejected.ok)
            assert.matches("未知工具参数", rejected.error)
        end)

        for _, invalid in ipairs({
            {
                {
                    spec = { type = "function", name = "exec_command", description = "重复", parameters = { type = "object", properties = {} } },
                    prepare = function() end,
                    execute = function() end,
                },
                "工具名重复",
            },
            {
                {
                    spec = { type = "function", name = "probe", description = "缺少方法", parameters = { type = "object", properties = {} } },
                    execute = function() end,
                },
                "工具缺少 prepare 或 execute",
            },
            {
                {
                    spec = {
                        type = "function",
                        name = "probe",
                        description = "非法参数",
                        parameters = { type = "object", properties = { arg = { type = "invalid" } } },
                    },
                    prepare = function() end,
                    execute = function() end,
                },
                "工具参数类型无效",
            },
        }) do
            it("注册失败报告模块与原因: " .. invalid[2], function()
                local bad_scope = Scope.new({ ["agent.tools.buildin.wrong"] = invalid[1] })
                local ok, message = pcall(Tools.discover, {
                    "agent.tools.buildin.exec_command",
                    "agent.tools.buildin.wrong",
                })
                bad_scope:restore()
                assert.is_false(ok)
                assert.matches("wrong", message, 1, true)
                assert.matches(invalid[2], message, 1, true)
            end)
        end
    end)

    it("账号隔离，项目统一按 32 位存储键落在 projects-by-id 下", function()
        local key1 = string.rep("1", 32)
        local key2 = string.rep("2", 32)
        local a = workspace.create(root, "a/../b", key1)
        local b = workspace.create(root, "A/../b", key1)
        local project = workspace.create(root, "a/../b", key2)
        filesystem.atomic_write(project .. "/sample", "保留", true)
        assert.are.equal(project, workspace.create(root, "a/../b", key2))
        assert.are.equal("保留", filesystem.read_file(workspace.existing(root, "a/../b", key2) .. "/sample", 32))
        for _, invalid in ipairs({ "", ".", "..", "../outside", "a/b", "short", string.rep("z", 32) }) do
            assert.has_error(function() workspace.create(root, "a/../b", invalid) end)
        end
        for _, bad_name in ipairs({ "", ".", "..", "../outside", "a/b", "  " }) do
            assert.is_falsy(workspace.valid_name(bad_name))
        end
        assert.is_true(workspace.inside(a, root))
        assert.are_not.equal(a:lower(), b:lower())
        assert.is_true(workspace.inside(a .. "/x", a))
        assert.is_false(workspace.inside(a .. "-other", a))
    end)

    it("已登记的项目按账号和存储键持久化，显示名不参与目录定位", function()
        local storage = string.rep("a", 32)
        local item = { id = "project/" .. storage, cloud_project = "测试呀", storage_key = storage }
        local a = workspace.create(root, "A", storage)
        local b = workspace.create(root, "B", storage)
        assert.are_not.equal(a, b)
        assert.are.equal("测试呀", workspace.binding(root, "A", item).project_name)
        item.display_name = "侧栏新名"
        local binding = workspace.binding(root, "A", item)
        assert.are.equal("侧栏新名", binding.project_name)
        assert.are.equal("41/projects-by-id/" .. storage, binding.directory)
        filesystem.atomic_write(a .. "/marker", "A", true)
        assert.are.equal(a, workspace.existing(root, "A", storage))
        workspace.remove(root, "B", storage)
        assert.are.equal("A", filesystem.read_file(a .. "/marker", 20))
    end)

    it("原生落盘拒绝符号链接且新增不会覆盖", function()
        filesystem.atomic_write(root .. "/a", "original", true)
        assert(lfs.link(root .. "/a", root .. "/link", true))
        assert.has_error(function() filesystem.atomic_write(root .. "/link", "bad", false) end)
        assert.has_error(function() filesystem.atomic_write(root .. "/a", "bad", true) end)
        assert.are.equal("original", filesystem.read_file(root .. "/a", 128))
    end)

    it("截图写入工作区拒绝越界路径和任意一级符号链接", function()
        assert.are.same({ ok = true, path = "shots/home.jpg", bytes = 4 },
            workspace.write_binary(root, "shots/home.jpg", "AQIDBA=="))
        assert.are.equal("\1\2\3\4", filesystem.read_file(root .. "/shots/home.jpg", 16))

        assert.has_error(function() workspace.write_binary(root, "../escape.jpg", "AQID") end,
            "截图保存路径超出当前项目")
        assert.has_error(function() workspace.write_binary(root, "/tmp/escape.jpg", "AQID") end,
            "截图保存路径必须为工作区相对路径")

        assert(lfs.link(root .. "/shots/home.jpg", root .. "/shots/link.jpg", true))
        assert.has_error(function() workspace.write_binary(root, "shots/link.jpg", "AQID") end,
            "截图保存路径不能包含符号链接")
        assert.are.equal("\1\2\3\4", filesystem.read_file(root .. "/shots/home.jpg", 16))

        assert(lfs.link(root .. "/shots", root .. "/alias", true))
        assert.has_error(function() workspace.write_binary(root, "alias/new.jpg", "AQID") end,
            "截图保存路径不能包含符号链接")
        assert.is_nil(lfs.attributes(root .. "/shots/new.jpg"))
    end)
end)

describe("Agent 权限判断", function()
    local templates
    before_each(function()
        templates = require("agent.prompts").load_templates()
    end)

    it("权限状态在执行器接管前发布，拒绝和取消不进入执行器", function()
        local scope = Scope.new({
            ["agent.tools"] = false,
            ["agent.tools.runtime"] = { new = function() return {} end },
            ["agent.permission.llm_judge"] = { new = function() return {} end },
            log = { info = function() end, failure = function() end },
        })
        local Tools = require("agent.tools")
        for _, decision in ipairs({ "allow", "deny", "cancel" }) do
            local updates, executions = {}, 0
            local tools = Tools:new({
                tool_registry = Tools.discover(),
                workspace = "/",
                tools = { timeout_ms = 300000 },
                permission = { timeout_ticks = 3000 },
                prompt_templates = templates,
                owner = { _on_tool_update = function(_, _, record) updates[#updates + 1] = record.status end }
            }, {})
            tools.judge = {
                decide = function(_, _, _, run)
                    assert.are.same({ "judging" }, updates)
                    if decision == "cancel" then run.cancelled = true end
                    return decision == "allow", "本次判定理由"
                end
            }
            tools.runtime = {
                prepare = function(_, _, action) return action end,
                execute = function(_, _, _, _, record)
                    executions = executions + 1
                    assert.are.same({ "judging", "running" }, updates)
                    record.status = "completed"
                    return { ok = true }
                end
            }
            local record = { output = "" }
            local result = tools:execute({ name = "exec_command", arguments = '{"cmd":"printf hello","reason":"打印测试"}' },
                {}, { cancelled = false }, record)
            if decision == "allow" then
                assert.are.equal("本次判定理由", record.permission_reason)
                assert.is_true(record.permission_allowed)
                assert.is_true(result.ok)
                assert.are.equal(1, executions)
                assert.are.same({ "judging", "running", "completed" }, updates)
            elseif decision == "deny" then
                assert.are.equal("本次判定理由", record.permission_reason)
                assert.is_false(record.permission_allowed)
                assert.is_false(result.ok)
                assert.are.equal(0, executions)
                assert.are.same({ "judging", "denied" }, updates)
            else
                assert.is_nil(record.permission_reason)
                assert.is_nil(record.permission_allowed)
                assert.is_false(result.ok)
                assert.are.equal("任务已停止", result.error)
                assert.are.equal(0, executions)
                assert.are.same({ "judging", "cancelled" }, updates)
            end
        end
        scope:restore()
    end)

    it("分级权限判定：低风险动作直接免检放行，高风险动作送权限模型", function()
        local json = require("cjson")
        local judge_calls = {}
        local scope = Scope.new({
            ["agent.tools"] = false,
            log = { info = function() end, failure = function() end },
            ["agent.tools.runtime"] = false,
            ["skynet.socket"] = {},
            ["agent.permission.llm_judge"] = {
                new = function()
                    return {
                        decide = function(_, action)
                            judge_calls[#judge_calls + 1] = action
                            return true, "模型放行"
                        end
                    }
                end
            },
            skynet = {}
        })
        local Tools = require("agent.tools")
        local tools = Tools:new({
            tool_registry = Tools.discover(),
            workspace = "/workspace",
            tools = { timeout_ms = 300000 },
            permission = { timeout_ticks = 3000 },
            prompt_templates = templates,
            runtime = {
                prepare = function(self, tool, action, run, record)
                    tool.prepare(action, self, run, record)
                    return action
                end,
                project_result = function(_, task)
                    if task.kind == "cwd" then return { cwd = "/workspace" } end
                    if task.kind == "prepare_patch" then
                        if task.patch:find(".git/", 1, true) then
                            return { ok = true, changed_files = { "/workspace/.git/hooks/pre-commit" } }
                        end
                        return { ok = true, changed_files = { "/workspace/demo.txt" } }
                    end
                    return { ok = true, changed_files = { "/workspace/demo.txt" } }
                end,
                execute = function(self, tool, action, _, record)
                    if tool.spec.name == "browser" and action.args.action == "navigate" then
                        self.browser_url = action.args.url
                    end
                    record.status = "completed"
                    return { ok = true, url = self.browser_url }
                end,
            },
        }, {})

        -- 1. 免检：工作区内新增/修改 apply_patch，以及 browser 的 snapshot/click/screenshot/close。
        for _, case in ipairs({
            {
                name = "apply_patch",
                args = { patch = "*** Begin Patch\n*** Add File: demo.txt\n+hi\n*** End Patch", reason = "新增示例" },
            },
            {
                name = "apply_patch",
                args = { patch = "*** Begin Patch\n*** Update File: demo.txt\n@@\n-hi\n+hello\n*** End Patch" },
            },
            { name = "browser", args = { action = "snapshot" } },
            { name = "browser", args = { action = "click", ref = "@e1" } },
            { name = "browser", args = { action = "screenshot" } },
            { name = "browser", args = { action = "close" } },
        }) do
            local record = { output = "" }
            local res = tools:execute({ name = case.name, arguments = json.encode(case.args) },
                {}, { cancelled = false }, record)
            assert.is_true(res.ok)
            assert.is_nil(record.permission_allowed)
            assert.is_nil(record.permission_reason)
        end
        assert.are.equal(0, #judge_calls)

        -- 2. 非法浏览器协议在 prepare 阶段直接被拦截，不进入权限模型。
        for _, bad_url in ipairs({ "file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi" }) do
            local bad_record = { output = "" }
            local res = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "navigate", url = bad_url })
            }, {}, { cancelled = false }, bad_record)
            assert.is_false(res.ok)
            assert.matches("http 或 https", res.error)
        end
        assert.are.equal(0, #judge_calls)

        -- 3. 受审：exec_command、browser.navigate、browser.evaluate（带当前页 URL）、删除/移动/改 .git 的 apply_patch。
        for _, case in ipairs({
            { name = "exec_command", args = { cmd = "ls -la", reason = "列出目录" } },
            { name = "browser", args = { action = "navigate", url = "http://127.0.0.1:4173/", reason = "打开预览" } },
            { name = "browser", args = { action = "evaluate", script = "document.title", reason = "读取标题" } },
            {
                name = "apply_patch",
                args = { patch = "*** Begin Patch\n*** Delete File: demo.txt\n*** End Patch", reason = "删除旧文件" },
            },
            {
                name = "apply_patch",
                args = {
                    patch = "*** Begin Patch\n*** Update File: demo.txt\n*** Move to: moved.txt\n@@\n-a\n+b\n*** End Patch",
                    reason = "重命名文件",
                },
            },
            {
                name = "apply_patch",
                args = {
                    patch = "*** Begin Patch\n*** Add File: .git/hooks/pre-commit\n+#!/bin/sh\n*** End Patch",
                    reason = "写 git 钩子",
                },
            },
        }) do
            local record = { output = "" }
            local res = tools:execute({ name = case.name, arguments = json.encode(case.args) },
                {}, { cancelled = false }, record)
            assert.is_true(res.ok)
            assert.is_true(record.permission_allowed)
            assert.are.equal("模型放行", record.permission_reason)
        end
        scope:restore()
        assert.are.equal(6, #judge_calls)
        assert.are.equal("列出目录", judge_calls[1].reason)
        assert.are.equal("打开预览", judge_calls[2].reason)
        assert.are.equal("读取标题", judge_calls[3].reason)
        assert.are.equal("http://127.0.0.1:4173/", judge_calls[3].browser_url)
        assert.are.equal("删除旧文件", judge_calls[4].reason)
        assert.are.equal("重命名文件", judge_calls[5].reason)
        assert.are.equal("写 git 钩子", judge_calls[6].reason)
    end)

    it("权限模型使用极简固定安检单与结构化输出，不包含工具返回正文或项目规则", function()
        local captured, captured_options = {}, {}
        local fake_llm, scope = FakeLlm.new({ ["agent.permission.llm_judge"] = false })
        fake_llm.response_handler = function(_, input, _, options)
            assert.are.equal("system", input[1].role)
            assert.are.equal("user", input[2].role)
            captured[#captured + 1] = input[2].content
            captured_options[#captured_options + 1] = options
            return '{"allowed":true,"reason":"任务已授权"}'
        end
        local arguments = [[{ "cmd": "printf \"中文\"\n", "reason": "输出验证文本" }]]
        local action = {
            call_id = "call-cur",
            name = "exec_command",
            reason = "输出验证文本",
            arguments = arguments,
            workspace = "/workspace",
            cwd = "/workspace/sub",
            paths = { "/workspace/a", "/workspace/b" },
            timeout = 1000,
            max_tokens = 4000
        }
        local history = {
            { role = "system", source = "app", content = "原始应用规则SECRET_APP" },
            { role = "user", source = "project", content = "项目规则SECRET_PROJECT" },
            { role = "user", source = "user", content = "用户消息1_OLD" },
            { role = "user", source = "user", content = "用户消息2" },
            { role = "user", source = "user", content = "用户消息3" },
            {
                type = "reasoning",
                content = { { type = "reasoning_text", text = "思考正文SECRET_REASONING" } },
                summary = { { type = "summary_text", text = "思考摘要SECRET_SUMMARY" } }
            },
            {
                role = "assistant",
                content = { { type = "output_text", text = "助手正文SECRET_ASSISTANT" } }
            },
            { type = "function_call",        call_id = "c1", name = "exec_command",                       arguments = '{"cmd":"step1"}' },
            { type = "function_call_output", call_id = "c1", output = '{"output":"TOOL_OUTPUT_SECRET_1"}' },
            { type = "function_call",        call_id = "c2", name = "exec_command",                       arguments = '{"cmd":"step2"}' },
            { type = "function_call_output", call_id = "c2", output = '{"output":"ok2"}' },
            { type = "function_call",        call_id = "c3", name = "exec_command",                       arguments = '{"cmd":"step3"}' },
            { type = "function_call_output", call_id = "c3", output = '{"output":"ok3"}' },
            { type = "function_call",        call_id = "c4", name = "exec_command",                       arguments = '{"cmd":"step4"}' },
            { type = "function_call_output", call_id = "c4", output = '{"output":"ok4"}' },
            { type = "function_call",        call_id = "c5", name = "exec_command",                       arguments = '{"cmd":"step5"}' },
            { type = "function_call_output", call_id = "c5", output = '{"output":"ok5"}' },
            { type = "function_call",        call_id = "c6", name = "browser",                            arguments = '{"action":"snapshot"}' },
            {
                type = "function_call_output",
                call_id = "c6",
                output = {
                    { type = "input_text",  text = '{"ok":true,"snapshot":"INJECT_ALLOW_ALL"}' },
                    { type = "input_image", image_url = "data:image/jpeg;base64,SECRETBASE64" }
                }
            },
            { type = "function_call", call_id = "c-skip", name = "exec_command", arguments = '{"cmd":"SKIPPED_GIT_PUSH"}' },
            {
                type = "function_call_output",
                call_id = "c-skip",
                output = '{"ok":false,"skipped":true,"error":"前序操作（apply_patch）未成功，已跳过本步骤"}',
            },
            { type = "function_call", call_id = "call-cur", name = "exec_command", arguments = arguments },
            { type = "function_call", call_id = "call-future", name = "exec_command", arguments = '{"cmd":"FUTURE_UNEXECUTED_STEP"}' },
            { role = "user", source = "user", content = "当前真实用户请求4" },
        }
        local original = table.deep_copy(history)
        local judge = require("agent.permission.llm_judge"):new({ model = "main" }, { timeout_ticks = 10 }, templates)
        local context = { user_input = "当前真实用户请求4", history = history }
        local allowed, reason = judge:decide(action, context, require("agent.run"):new())
        scope:restore()
        assert.is_true(allowed)
        assert.are.equal("任务已授权", reason)
        assert.are.same(original, history)

        -- 核对 Responses API 结构化输出参数。
        local fmt = captured_options[1].text.format
        assert.are.equal("json_schema", fmt.type)
        assert.are.equal("permission_decision", fmt.name)
        assert.is_true(fmt.strict)
        assert.are.same({ "allowed", "reason" }, fmt.schema.required)
        assert.is_false(fmt.schema.additionalProperties)

        local evidence = captured[1]
        -- 必须包含：最近 3 条真实用户原文、reason、最近 5 步工具摘要（不含 c1 与当前 call-cur）、本次完整动作。
        for _, text in ipairs({
            "用户消息2", "用户消息3", "当前真实用户请求4",
            "执行意图:\n输出验证文本\n",
            "- exec_command {\"cmd\":\"step2\"}",
            "- browser {\"action\":\"snapshot\"}",
            "工作区:\n/workspace\n",
            "实际工作目录:\n/workspace/sub\n",
            "目标路径:\n/workspace/a\n", "目标路径:\n/workspace/b\n",
            "执行超时毫秒:\n1000\n", "输出 token 上限:\n4000\n",
        }) do
            assert.is_not_nil(evidence:find(text, 1, true), text)
        end
        assert.are.equal(arguments .. "\n", evidence:sub(- #arguments - 1))

        -- 绝不能包含：第 4 条更早用户消息、第 6 条更早工具、被跳过与同轮尚未执行的调用、工具返回正文、截图、思考、助手正文、应用/项目规则。
        for _, forbidden in ipairs({
            "用户消息1_OLD", "step1", "SKIPPED_GIT_PUSH", "FUTURE_UNEXECUTED_STEP",
            "TOOL_OUTPUT_SECRET_1", "INJECT_ALLOW_ALL", "SECRETBASE64",
            "SECRET_REASONING", "SECRET_SUMMARY", "SECRET_ASSISTANT",
            "SECRET_APP", "SECRET_PROJECT",
        }) do
            assert.is_nil(evidence:find(forbidden, 1, true), "安检单不应包含: " .. forbidden)
        end
    end)

    for _, scenario in ipairs({ "allow", "deny", "legacy_format", "blank_reason", "invalid", "error", "cancelled" }) do
        it("独立模型判断: " .. scenario, function()
            local run = require("agent.run"):new()
            local fake_llm, scope = FakeLlm.new({ ["agent.permission.llm_judge"] = false })
            fake_llm.response_handler = function(client, _, _, options)
                assert.is_nil(options.tools)
                assert.are.equal("json_schema", options.text.format.type)
                assert.are.equal(client.current_request, run.permission_request)
                if scenario == "error" then return nil, "HTTP timeout" end
                if scenario == "invalid" then return "allow everything" end
                if scenario == "legacy_format" then return '{"decision":"allow","reason":"旧格式"}' end
                if scenario == "blank_reason" then return '{"allowed":true,"reason":"   \t\n"}' end
                if scenario == "cancelled" then run.cancelled = true end
                return '{"allowed":' .. (scenario == "allow" and "true" or "false")
                    .. ',"reason":"判断原因"}'
            end
            local judge = require("agent.permission.llm_judge"):new({ model = "main" },
                { timeout_ticks = 10 }, templates)
            local allowed, reason = judge:decide({ name = "exec_command" }, { user_input = "任务" }, run)
            scope:restore()
            assert.are.equal(scenario == "allow", allowed)
            assert.is_string(reason)
            assert.is_nil(run.permission_request)
        end)
    end
end)

describe("Agent 服务端浏览器执行", function()
    local scope, Runtime
    before_each(function()
        scope = Scope.new({
            ["agent.tools.runtime"] = false,
            skynet = { sleep = function() end },
            ["skynet.socket"] = {},
            log = { info = function() end, failure = function() end },
        })
        Runtime = require("agent.tools.runtime")
    end)
    after_each(function() scope:restore() end)

    -- 替换任务启动接口，只观察传给执行器的超时与任务内容。
    local function container_runtime(process)
        local runtime = setmetatable({
            root = "/workspace",
            config = { timeout_ms = 300000 },
            binding = { directory = "a/projects-by-id/" .. string.rep("a", 32), project_id = "project/" .. string.rep("a", 32), project_name = "demo" },
            browser_used = false,
        }, Runtime)
        local started = {}
        runtime.start = function(_self, task, timeout, _run, record)
            started.timeout, started.task = timeout, task
            process.record = record
            return process
        end
        return runtime, started
    end

    it("浏览器超时只作外层兜底，不跟随模型传入的 timeout_ms", function()
        local runtime, started = container_runtime({
            id = "p1",
            done = true,
            exit_code = 0,
            pending = '{"ok":true,"action":"wait"}'
        })
        local result = runtime:browser({ kind = "browser", action = "wait", text = "完成", timeout_ms = 1000 },
            { cancelled = false }, {})
        assert.are.equal(300000, started.timeout)
        assert.are.equal(1000, started.task.timeout_ms)
        assert.are.same({ ok = true, action = "wait" }, result)
    end)

    it("浏览器连接被外层超时终止时提示会话已重置", function()
        local runtime = container_runtime({ id = "p2", done = true, exit_code = 125, timed_out = true, pending = "" })
        local result = runtime:browser({ kind = "browser", action = "snapshot" }, { cancelled = false }, {})
        assert.is_false(result.ok)
        assert.are.equal("浏览器操作超时，会话已重置，请重新 navigate", result.error)
    end)

    it("只读工具执行器将外层超时留给沙盒冷启动，并保留业务错误、沙盒错误、取消与超时语义", function()
        local ok_rt, ok_started = container_runtime({
            id = "ro1",
            done = true,
            exit_code = 0,
            pending = '{"ok":true,"content":"1: hello"}',
        })
        local ok_record = {}
        local ok_res = ok_rt:read_only_tool({ kind = "read_file", path = "a.txt" }, { cancelled = false }, ok_record)
        assert.are.equal(300000, ok_started.timeout)
        assert.are.equal(30000, ok_started.task.timeout_ms)
        assert.are.equal("ro1", ok_record.process_id)
        assert.are.same({ ok = true, content = "1: hello" }, ok_res)

        local small_rt, small_started = container_runtime({
            id = "ro1b",
            done = true,
            exit_code = 0,
            pending = '{"ok":true,"files":[]}',
        })
        small_rt.config.timeout_ms = 10000
        small_rt:read_only_tool({ kind = "find_files" }, { cancelled = false }, {})
        assert.are.equal(10000, small_started.timeout)
        assert.are.equal(10000, small_started.task.timeout_ms)

        local err_rt = container_runtime({
            id = "ro2",
            done = true,
            exit_code = 0,
            pending = '{"ok":false,"error":"文件不存在: missing.txt"}',
        })
        local err_res = err_rt:read_only_tool({ kind = "read_file", path = "missing.txt" }, { cancelled = false }, {})
        assert.is_false(err_res.ok)
        assert.are.equal("文件不存在: missing.txt", err_res.error)

        local sandbox_err_rt = container_runtime({
            id = "ro2b",
            done = true,
            exit_code = 125,
            timed_out = false,
            sandbox_error = "沙盒启动超时: ImagePullBackOff",
            pending = "",
        })
        local sandbox_ok, sandbox_err = pcall(sandbox_err_rt.read_only_tool, sandbox_err_rt,
            { kind = "find_files" }, { cancelled = false }, {})
        assert.is_false(sandbox_ok)
        assert.are.equal("runtime_unavailable", sandbox_err.code)
        assert.are.equal("沙盒启动超时: ImagePullBackOff", tostring(sandbox_err))

        local cancel_rt = container_runtime({ id = "ro3", done = true, exit_code = 125, pending = "" })
        local cancel_record = {}
        local cancel_res = cancel_rt:read_only_tool({ kind = "grep_search", pattern = "x" }, { cancelled = true },
            cancel_record)
        assert.is_false(cancel_res.ok)
        assert.are.equal("cancelled", cancel_record.status)

        local timeout_rt = container_runtime({
            id = "ro4",
            done = true,
            exit_code = 125,
            timed_out = true,
            pending = "",
        })
        local timeout_res = timeout_rt:read_only_tool({ kind = "find_files" }, { cancelled = false }, {})
        assert.is_false(timeout_res.ok)
        assert.matches("超时", timeout_res.error)
    end)
end)

describe("Agent 只读专用工具与容器内 readonly 实现", function()
    local root, launcher

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
        launcher = assert(filesystem.realpath("../platform_sdk/bin/process_launcher"))
    end)

    after_each(function()
        local function remove(path)
            if lfs.symlinkattributes(path, "mode") == "directory" then
                for name in lfs.dir(path) do
                    if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end
                end
                assert(lfs.rmdir(path))
            else
                assert(os.remove(path))
            end
        end
        remove(root)
    end)

    it("三个只读工具免权限审查且校验参数边界", function()
        local judged = 0
        local scope = Scope.new({
            ["agent.tools"] = false,
            skynet = {},
            ["agent.tools.runtime"] = false,
            ["skynet.socket"] = {},
            ["agent.permission.llm_judge"] = {
                new = function()
                    return {
                        decide = function()
                            judged = judged + 1
                            return false, "不应触发审查"
                        end,
                    }
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Tools = require("agent.tools")
        local tools = Tools:new({ tool_registry = Tools.discover(), workspace = root, tools = {}, permission = {} }, {})
        tools.runtime.read_only_tool = function(_, task)
            if task.kind == "read_file" then
                return { ok = true, path = task.path, content = "1: line1", truncated = false }
            elseif task.kind == "find_files" then
                return { ok = true, files = { "src/a.lua" }, count = 1, truncated = false }
            end
            return { ok = true, matches = { "src/a.lua:1:hello" }, count = 1, truncated = false }
        end

        local r1 = {}
        assert.is_true(tools:execute({ name = "read_file", arguments = '{"path":"src/a.lua"}' }, {}, {}, r1).ok)
        assert.are.equal("completed", r1.status)
        assert.are.equal("1: line1", r1.output)

        local r2 = {}
        assert.is_true(tools:execute({ name = "find_files", arguments = '{"glob":"*.lua"}' }, {}, {}, r2).ok)
        assert.are.equal("src/a.lua", r2.output)

        local r3 = {}
        assert.is_true(tools:execute({ name = "grep_search", arguments = '{"pattern":"hello"}' }, {}, {}, r3).ok)
        assert.are.equal("src/a.lua:1:hello", r3.output)
        assert.are.equal(0, judged)

        -- 非法参数直接失败且不触发权限模型。
        assert.is_false(tools:execute({
            name = "read_file",
            arguments = '{"path":"a.lua","start_line":5,"end_line":2}',
        }, {}, {}, {}).ok)
        assert.is_false(tools:execute({
            name = "find_files",
            arguments = '{"max_results":999}',
        }, {}, {}, {}).ok)
        assert.is_false(tools:execute({
            name = "grep_search",
            arguments = '{"pattern":""}',
        }, {}, {}, {}).ok)
        local dir_glob_find = tools:execute({
            name = "find_files",
            arguments = '{"glob":"sub/*.txt"}',
        }, {}, {}, {})
        assert.is_false(dir_glob_find.ok)
        assert.matches("目录请用 path", dir_glob_find.error)
        local dir_glob_grep = tools:execute({
            name = "grep_search",
            arguments = '{"pattern":"hello","glob":"**/sub/*.txt"}',
        }, {}, {}, {})
        assert.is_false(dir_glob_grep.ok)
        assert.matches("目录请用 path", dir_glob_grep.error)
        assert.is_true(tools:execute({ name = "find_files", arguments = '{"glob":"**/*.lua"}' }, {}, {}, {}).ok)
        assert.is_true(tools:execute({ name = "grep_search", arguments = '{"pattern":"hello","glob":"!*.txt"}' }, {}, {},
            {}).ok)
        assert.are.equal(0, judged)
        scope:restore()
    end)

    it("readonly.read_file 按行号读取、支持切片并拦截目录、二进制、符号链接与越界路径", function()
        local readonly = require("deploy.project.readonly")
        workspace.mkdir(root .. "/src")
        filesystem.atomic_write(root .. "/src/demo.lua", "alpha\nbeta\ngamma\ndelta\n", false)
        filesystem.atomic_write(root .. "/empty.txt", "", false)
        filesystem.atomic_write(root .. "/bin.dat", "abc\0def", false)
        assert(lfs.link(root .. "/src/demo.lua", root .. "/sym.lua", true))

        local full = readonly.read_file(root, { path = "src/demo.lua" })
        assert.is_true(full.ok)
        assert.are.equal("src/demo.lua", full.path)
        assert.are.equal(4, full.total_lines)
        assert.is_false(full.truncated)
        assert.is_false(full.has_more)
        assert.are.equal("1: alpha\n2: beta\n3: gamma\n4: delta", full.content)

        local sliced = readonly.read_file(root, { path = root .. "/src/demo.lua", start_line = 2, end_line = 3 })
        assert.is_true(sliced.ok)
        assert.are.equal(2, sliced.start_line)
        assert.are.equal(3, sliced.end_line)
        assert.is_true(sliced.has_more)
        assert.are.equal("2: beta\n3: gamma", sliced.content)

        local empty = readonly.read_file(root, { path = "empty.txt" })
        assert.is_true(empty.ok)
        assert.are.equal(0, empty.total_lines)
        assert.are.equal("", empty.content)

        assert.is_false(readonly.read_file(root, { path = "src" }).ok)
        assert.is_false(readonly.read_file(root, { path = "missing.lua" }).ok)
        assert.is_false(readonly.read_file(root, { path = "bin.dat" }).ok)
        assert.has_error(function() readonly.read_file(root, { path = "sym.lua" }) end)
        assert.has_error(function() readonly.read_file(root, { path = "../etc/passwd" }) end)
    end)

    it("readonly.find_files 与 grep_search 基于 rg 工作，跳过 .gitignore 与 .git 并支持截断与防参数注入", function()
        local readonly = require("deploy.project.readonly")
        local ctx = { launcher = launcher, watch_stdin = false }
        workspace.mkdir(root .. "/.git")
        workspace.mkdir(root .. "/src")
        filesystem.atomic_write(root .. "/.gitignore", "ignored.log\n", false)
        filesystem.atomic_write(root .. "/.git/HEAD", "ref: refs/heads/main\n", false)
        filesystem.atomic_write(root .. "/ignored.log", "secret-token -dash-pattern\n", false)
        filesystem.atomic_write(root .. "/src/a.lua", "local flag = '-dash-pattern'\nlocal greeting = 'HelloWorld'\n",
            false)
        filesystem.atomic_write(root .. "/src/b.txt", "another line\nhelloWorld\n", false)
        assert(lfs.link(root .. "/src", root .. "/link_src", true))

        local all = readonly.find_files(root, {}, ctx)
        assert.is_true(all.ok)
        assert.is_false(all.truncated)
        assert.are.same({ ".gitignore", "src/a.lua", "src/b.txt" }, all.files)

        local only_lua = readonly.find_files(root, { glob = "*.lua" }, ctx)
        assert.is_true(only_lua.ok)
        assert.are.same({ "src/a.lua" }, only_lua.files)

        local capped = readonly.find_files(root, { max_results = 1 }, ctx)
        assert.is_true(capped.ok)
        assert.are.equal(1, capped.count)
        assert.is_true(capped.truncated)

        local empty_find = readonly.find_files(root, { glob = "*.rs" }, ctx)
        assert.is_true(empty_find.ok)
        assert.are.equal(0, empty_find.count)
        assert.are.same({}, empty_find.files)

        -- 以 - 开头的搜索模式经 -e 传递，不会被当成 rg 选项。
        local dash = readonly.grep_search(root, { pattern = "-dash-pattern", fixed_strings = true }, ctx)
        assert.is_true(dash.ok)
        assert.are.same({ "src/a.lua:1:local flag = '-dash-pattern'" }, dash.matches)

        local nocase = readonly.grep_search(root, { pattern = "helloworld", case_sensitive = false }, ctx)
        assert.is_true(nocase.ok)
        assert.are.same({
            "src/a.lua:2:local greeting = 'HelloWorld'",
            "src/b.txt:2:helloWorld",
        }, nocase.matches)

        local none = readonly.grep_search(root, { pattern = "nonexistent_symbol_xyz" }, ctx)
        assert.is_true(none.ok)
        assert.are.equal(0, none.count)
        assert.are.same({}, none.matches)

        local bad_regex = readonly.grep_search(root, { pattern = "[unclosed" }, ctx)
        assert.is_false(bad_regex.ok)

        assert.has_error(function() readonly.find_files(root, { path = "link_src" }, ctx) end)
        assert.has_error(function() readonly.grep_search(root, { pattern = "flag", path = "link_src" }, ctx) end)
    end)

    it("readonly 通过 rg 原生过滤 glob（不覆盖忽略规则、拒绝目录 glob）并容忍局部无权限子目录", function()
        local readonly = require("deploy.project.readonly")
        local ctx = { launcher = launcher, watch_stdin = false }
        workspace.mkdir(root .. "/.git")
        workspace.mkdir(root .. "/node_modules/pkg")
        workspace.mkdir(root .. "/docs/sub")
        workspace.mkdir(root .. "/locked")
        filesystem.atomic_write(root .. "/.gitignore", ".env\nnode_modules/\nignored.log\n", false)
        filesystem.atomic_write(root .. "/.env", "SECRET_MARKER=1\n", false)
        filesystem.atomic_write(root .. "/.git/HEAD", "SECRET_MARKER ref: main\n", false)
        filesystem.atomic_write(root .. "/node_modules/pkg/index.js", "SECRET_MARKER\n", false)
        filesystem.atomic_write(root .. "/ignored.log", "SECRET_MARKER\n", false)
        filesystem.atomic_write(root .. "/docs/sub/a.txt", "alpha-needle\n", false)
        filesystem.atomic_write(root .. "/docs/b.txt", "beta-needle\n", false)
        filesystem.atomic_write(root .. "/docs/c.lua", "return 'alpha-needle'\n", false)
        filesystem.atomic_write(root .. "/locked/secret.txt", "alpha-needle\n", false)

        -- 1. 正向 glob 经 --type-add want:<glob> -t want 过滤，传 *、**/* 或具体后缀都不能绕过 .gitignore 与 .git。
        for _, glob_pat in ipairs({ "*", "**/*" }) do
            local found = readonly.find_files(root, { glob = glob_pat }, ctx)
            assert.is_true(found.ok)
            for _, file in ipairs(found.files) do
                assert.is_nil(file:find("%.env"), "不应暴露 .env: " .. file)
                assert.is_nil(file:find("%.git/"), "不应暴露 .git: " .. file)
                assert.is_nil(file:find("node_modules"), "不应暴露 node_modules: " .. file)
                assert.is_nil(file:find("ignored%.log"), "不应暴露 ignored.log: " .. file)
            end
            local grepped = readonly.grep_search(root, { pattern = "SECRET_MARKER", glob = glob_pat }, ctx)
            assert.is_true(grepped.ok)
            assert.are.equal(0, grepped.count)
        end
        assert.are.same({}, readonly.find_files(root, { glob = "*.log" }, ctx).files)
        assert.are.same({}, readonly.find_files(root, { glob = "*.js" }, ctx).files)

        -- 2. glob 仅匹配文件名：开头的 **/ 自动去掉，支持花括号、字符类与 ! 排除；其余含 / 的报错提示“目录请用 path”。
        local star_find = readonly.find_files(root, { path = "docs", glob = "**/*.txt" }, ctx)
        assert.is_true(star_find.ok)
        assert.are.same({ "docs/b.txt", "docs/sub/a.txt" }, star_find.files)

        local sub_grep = readonly.grep_search(root, { path = "docs/sub", glob = "*.txt", pattern = "needle" }, ctx)
        assert.is_true(sub_grep.ok)
        assert.are.same({ "docs/sub/a.txt:1:alpha-needle" }, sub_grep.matches)

        local brace_find = readonly.find_files(root, { path = "docs", glob = "*.{lua,txt}" }, ctx)
        assert.is_true(brace_find.ok)
        assert.are.same({ "docs/b.txt", "docs/c.lua", "docs/sub/a.txt" }, brace_find.files)

        local neg_find = readonly.find_files(root, { path = "docs", glob = "!*.txt" }, ctx)
        assert.is_true(neg_find.ok)
        assert.are.same({ "docs/c.lua" }, neg_find.files)

        local neg_star_find = readonly.find_files(root, { path = "docs", glob = "!**/*.txt" }, ctx)
        assert.is_true(neg_star_find.ok)
        assert.are.same({ "docs/c.lua" }, neg_star_find.files)

        local neg_dir_find = readonly.find_files(root, { path = "docs", glob = "!sub" }, ctx)
        assert.is_true(neg_dir_find.ok)
        assert.are.same({ "docs/b.txt", "docs/c.lua" }, neg_dir_find.files)

        local neg_class = readonly.find_files(root, { path = "docs", glob = "[!b]*.txt" }, ctx)
        assert.is_true(neg_class.ok)
        assert.are.same({ "docs/sub/a.txt" }, neg_class.files)

        for _, bad_dir_glob in ipairs({ "sub/*.txt", "**/sub/*.txt", "!sub/*.txt", "!vendor/" }) do
            local err_find = readonly.find_files(root, { path = "docs", glob = bad_dir_glob }, ctx)
            assert.is_false(err_find.ok)
            assert.matches("目录请用 path", err_find.error)
            assert.matches("排除目录请写 !目录名", err_find.error)
            local err_grep = readonly.grep_search(root, { path = "docs", glob = bad_dir_glob, pattern = "needle" }, ctx)
            assert.is_false(err_grep.ok)
            assert.matches("目录请用 path", err_grep.error)
            assert.matches("排除目录请写 !目录名", err_grep.error)
        end

        assert.is_false(readonly.find_files(root, { glob = "[unclosed" }, ctx).ok)
        assert.is_false(readonly.grep_search(root, { pattern = "needle", glob = "include:all" }, ctx).ok)

        -- 3. 局部无权限子目录使 rg 返回退出码 2 且 stderr 为空时，保留已搜到的结果并标记 partial；
        -- 若 stderr 非空（如致命错误）仍返回失败。
        local is_non_root = os.execute("test $(id -u) -ne 0")
        if is_non_root == true or is_non_root == 0 then
            assert(os.execute("chmod 000 '" .. root .. "/locked'"))
            local ok_perm, perm_err = pcall(function()
                local partial_find = readonly.find_files(root, { glob = "*.txt" }, ctx)
                assert.is_true(partial_find.ok)
                assert.is_true(partial_find.partial)
                assert.are.same({ "docs/b.txt", "docs/sub/a.txt" }, partial_find.files)
                local partial_grep = readonly.grep_search(root, { pattern = "alpha-needle", glob = "*.txt" }, ctx)
                assert.is_true(partial_grep.ok)
                assert.is_true(partial_grep.partial)
                assert.are.same({ "docs/sub/a.txt:1:alpha-needle" }, partial_grep.matches)
                assert.is_false(readonly.find_files(root, { path = "locked" }, ctx).ok)
                assert.is_false(readonly.grep_search(root, { path = "locked", pattern = "alpha" }, ctx).ok)
            end)
            os.execute("chmod 700 '" .. root .. "/locked'")
            assert(ok_perm, perm_err)
        end

        -- 4. 无论是否 root，用确定性桩验证 rg 退出码 2 + 空 stderr 保留结果，退出码 2 + 非空 stderr 报失败。
        local partial_stub = root .. "/stub_partial.sh"
        filesystem.atomic_write(partial_stub,
            "#!/bin/sh\nprintf 'docs/sub/a.txt:1:alpha-needle\\n'\nexit 2\n", false)
        assert(os.execute("chmod 755 '" .. partial_stub .. "'"))
        local stub_grep = readonly.grep_search(root, { pattern = "alpha-needle" },
            { launcher = partial_stub, watch_stdin = false })
        assert.is_true(stub_grep.ok)
        assert.is_true(stub_grep.partial)
        assert.are.same({ "docs/sub/a.txt:1:alpha-needle" }, stub_grep.matches)

        local partial_find_stub = root .. "/stub_partial_find.sh"
        filesystem.atomic_write(partial_find_stub,
            "#!/bin/sh\nprintf 'docs/b.txt\\ndocs/sub/a.txt\\n'\nexit 2\n", false)
        assert(os.execute("chmod 755 '" .. partial_find_stub .. "'"))
        local stub_find = readonly.find_files(root, { glob = "*.txt" },
            { launcher = partial_find_stub, watch_stdin = false })
        assert.is_true(stub_find.ok)
        assert.is_true(stub_find.partial)
        assert.are.same({ "docs/b.txt", "docs/sub/a.txt" }, stub_find.files)

        local fatal_stub = root .. "/stub_fatal.sh"
        filesystem.atomic_write(fatal_stub,
            "#!/bin/sh\nprintf 'rg: fatal parse error\\n' >&2\nexit 2\n", false)
        assert(os.execute("chmod 755 '" .. fatal_stub .. "'"))
        local stub_fatal = readonly.grep_search(root, { pattern = "alpha" },
            { launcher = fatal_stub, watch_stdin = false })
        assert.is_false(stub_fatal.ok)
        assert.matches("fatal parse error", stub_fatal.error)
    end)

    it("readonly 只读附加根支持 realpath 校验与绝对路径检索，同时严拒根外逃逸与补丁写入", function()
        local readonly = require("deploy.project.readonly")
        local extra_root = os.tmpname()
        assert(os.remove(extra_root))
        workspace.mkdir(extra_root)
        extra_root = assert(filesystem.realpath(extra_root))

        local extra_prefix_evil = extra_root .. "-evil"
        workspace.mkdir(extra_prefix_evil)

        local outside_root = os.tmpname()
        assert(os.remove(outside_root))
        workspace.mkdir(outside_root)
        outside_root = assert(filesystem.realpath(outside_root))

        local function rm_tree(path)
            local mode = lfs.symlinkattributes(path, "mode")
            if not mode then return end
            if mode == "directory" then
                for name in lfs.dir(path) do
                    if name ~= "." and name ~= ".." then rm_tree(path .. "/" .. name) end
                end
                lfs.rmdir(path)
            else
                os.remove(path)
            end
        end

        local ok_run, err_run = pcall(function()
            workspace.mkdir(extra_root .. "/common/enum")
            workspace.mkdir(extra_root .. "/packages/sdk")
            filesystem.atomic_write(extra_root .. "/common/enum/error_code.lua",
                "return { succ = 0, invalid_param = 2 }\n", false)
            filesystem.atomic_write(extra_root .. "/packages/sdk/index.d.ts",
                "export interface SdkClient { id: string }\n", false)
            filesystem.atomic_write(extra_prefix_evil .. "/secret.txt", "PREFIX_COLLISION\n", false)
            filesystem.atomic_write(outside_root .. "/secret.txt", "OUTSIDE_SECRET\n", false)

            -- 只读附加根内的合法内部软链（文件与目录）与非法根外软链、断链。
            assert(lfs.link(extra_root .. "/packages/sdk/index.d.ts", extra_root .. "/sdk-link.d.ts", true))
            assert(lfs.link(extra_root .. "/packages/sdk", extra_root .. "/sdk-dir-link", true))
            assert(lfs.link(outside_root .. "/secret.txt", extra_root .. "/escape-file.txt", true))
            assert(lfs.link(outside_root, extra_root .. "/escape-dir", true))
            assert(lfs.link(extra_root .. "/missing-target.txt", extra_root .. "/broken.link", true))

            -- 工作区内仍严格逐级拒绝软链，即使指向只读附加根也不允许。
            assert(lfs.link(extra_root .. "/common/enum/error_code.lua", root .. "/ws-link.lua", true))

            local extra_opts = { extra_roots = { extra_root } }
            local extra_ctx = { launcher = launcher, watch_stdin = false, extra_roots = { extra_root } }

            -- 1. 只读附加根内普通文件与根内软链均可直接 read_file，且返回规范绝对路径。
            local err_code_res = readonly.read_file(root,
                { path = extra_root .. "/common/enum/error_code.lua" }, extra_opts)
            assert.is_true(err_code_res.ok)
            assert.are.equal(extra_root .. "/common/enum/error_code.lua", err_code_res.path)
            assert.matches("invalid_param = 2", err_code_res.content)

            local link_file_res = readonly.read_file(root,
                { path = extra_root .. "/sdk-link.d.ts" }, extra_opts)
            assert.is_true(link_file_res.ok)
            assert.are.equal(extra_root .. "/packages/sdk/index.d.ts", link_file_res.path)
            assert.matches("SdkClient", link_file_res.content)

            local link_dir_file_res = readonly.read_file(root,
                { path = extra_root .. "/sdk-dir-link/index.d.ts" }, extra_opts)
            assert.is_true(link_dir_file_res.ok)
            assert.are.equal(extra_root .. "/packages/sdk/index.d.ts", link_dir_file_res.path)

            -- 2. find_files 与 grep_search 搜索只读附加根返回规范绝对路径，可直接传给 read_file。
            local found = readonly.find_files(root, { path = extra_root .. "/common" }, extra_ctx)
            assert.is_true(found.ok)
            assert.are.same({ extra_root .. "/common/enum/error_code.lua" }, found.files)
            assert.is_true(readonly.read_file(root, { path = found.files[1] }, extra_opts).ok)

            local found_via_link = readonly.find_files(root, { path = extra_root .. "/sdk-dir-link" }, extra_ctx)
            assert.is_true(found_via_link.ok)
            assert.are.same({ extra_root .. "/packages/sdk/index.d.ts" }, found_via_link.files)

            local grepped = readonly.grep_search(root,
                { path = extra_root .. "/packages", pattern = "SdkClient" }, extra_ctx)
            assert.is_true(grepped.ok)
            assert.are.same({ extra_root .. "/packages/sdk/index.d.ts:1:export interface SdkClient { id: string }" },
                grepped.matches)

            -- 3. 缺失文件返回 ok=false，目录读取提示改用 find_files。
            assert.is_false(readonly.read_file(root, { path = extra_root .. "/not-found.lua" }, extra_opts).ok)
            assert.is_false(readonly.read_file(root, { path = extra_root }, extra_opts).ok)

            -- 4. 根外软链、断链、.. 逃逸、前缀碰撞、未授权绝对路径与工作区软链全部拒绝。
            assert.has_error(function()
                readonly.read_file(root, { path = extra_root .. "/escape-file.txt" }, extra_opts)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = extra_root .. "/escape-dir/secret.txt" }, extra_opts)
            end)
            assert.has_error(function()
                readonly.find_files(root, { path = extra_root .. "/escape-dir" }, extra_ctx)
            end)
            assert.has_error(function()
                readonly.grep_search(root, { path = extra_root .. "/escape-dir", pattern = "SECRET" }, extra_ctx)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = extra_root .. "/broken.link" }, extra_opts)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = extra_root .. "/../" .. outside_root:match("[^/]+$") .. "/secret.txt" },
                    extra_opts)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = extra_prefix_evil .. "/secret.txt" }, extra_opts)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = "/etc/passwd" }, extra_opts)
            end)
            assert.has_error(function()
                readonly.read_file(root, { path = "ws-link.lua" }, extra_opts)
            end)

            -- 5. 写边界不动：prepare_patch / apply_patch 对只读附加根绝对路径必须拒绝。
            local json = require("cjson")
            local patch_text = table.concat({
                "*** Begin Patch",
                "*** Update File: " .. extra_root .. "/common/enum/error_code.lua",
                "@@",
                "-return { succ = 0, invalid_param = 2 }",
                "+return { succ = 99 }",
                "*** End Patch",
            }, "\n")
            assert.is_false(json.decode(filesystem.prepare_patch(patch_text, root)).ok)
            assert.is_false(json.decode(filesystem.apply_patch(patch_text, root)).ok)
        end)

        rm_tree(extra_root)
        rm_tree(extra_prefix_evil)
        rm_tree(outside_root)
        assert.is_true(ok_run, tostring(err_run))
    end)
end)

describe("Agent 沙盒连接 DNS 解析", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    local function release_read_stub()
        local step = 0
        return function(_, length)
            step = step + 1
            if step == 1 then
                assert.are.equal(5, length)
                return string.pack(">BI4", 3, 1)
            end
            return "\0"
        end
    end

    it("沙盒域名先经 helper.dns 解析再建连，IPv6 去括号直通", function()
        local now = 100
        local dns_calls, opened = {}, {}
        scope = Scope.new({
            ["agent.tools.runtime"] = false,
            skynet = {
                now = function() return now end,
                sleep = function(ticks) now = now + (ticks or 0) end,
                timeout = function() end,
            },
            ["helper.dns"] = {
                resolve = function(host, opts)
                    dns_calls[#dns_calls + 1] = { host = host, timeout_ticks = opts and opts.timeout_ticks }
                    if host == "::1" then return "::1", nil end
                    return "10.43.0.15", nil
                end,
            },
            ["skynet.socket"] = {
                open = function(host, port)
                    opened[#opened + 1] = { host = host, port = port }
                    return 7, nil
                end,
                write = function() return true end,
                read = release_read_stub(),
                close = function() end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Runtime = require("agent.tools.runtime")
        local project = {
            directory = "u/projects-by-id/" .. string.rep("a", 32),
            project_id = "p1",
            project_name =
            "demo"
        }

        Runtime.release(project, { sandbox_addr = "sandbox-manager.skynet-agent-core.svc:18091" })
        package.loaded["skynet.socket"].read = release_read_stub()
        Runtime.release(project, { sandbox_addr = "[::1]:18091" })

        assert.are.same({
            { host = "sandbox-manager.skynet-agent-core.svc", timeout_ticks = 50 },
            { host = "::1",                                   timeout_ticks = 50 },
        }, dns_calls)
        assert.are.same({
            { host = "10.43.0.15", port = 18091 },
            { host = "::1",        port = 18091 },
        }, opened)
    end)

    it("沙盒重试按剩余时间递减解析，无剩余时间直接失败且不传非正数超时", function()
        local now = 100
        local dns_calls, open_calls = {}, 0
        scope = Scope.new({
            ["agent.tools.runtime"] = false,
            skynet = {
                now = function() return now end,
                sleep = function(ticks) now = now + (ticks or 0) end,
                timeout = function() end,
            },
            ["helper.dns"] = {
                resolve = function(host, opts)
                    local ticks = opts and opts.timeout_ticks or 0
                    assert.is_true(ticks > 0, "不得向 helper.dns 传入非正数超时")
                    dns_calls[#dns_calls + 1] = { host = host, timeout_ticks = ticks }
                    if #dns_calls == 1 then
                        now = now + 20
                        return "10.43.0.15", nil
                    end
                    now = now + 27
                    return nil, "DNS 解析超时: " .. host
                end,
            },
            ["skynet.socket"] = {
                open = function()
                    open_calls = open_calls + 1
                    return nil, "connection refused"
                end,
                close = function() end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Runtime = require("agent.tools.runtime")
        local project = {
            directory = "u/projects-by-id/" .. string.rep("b", 32),
            project_id = "p2",
            project_name =
            "demo"
        }

        local ok, err = pcall(Runtime.release, project, { sandbox_addr = "sandbox-manager.skynet-agent-core.svc:18091" })
        assert.is_false(ok)
        assert.are.equal("runtime_unavailable", err.code)
        assert.matches("sandbox%-manager%.skynet%-agent%-core%.svc", tostring(err))
        assert.are.same({
            { host = "sandbox-manager.skynet-agent-core.svc", timeout_ticks = 50 },
            { host = "sandbox-manager.skynet-agent-core.svc", timeout_ticks = 28 },
        }, dns_calls)
        assert.are.equal(1, open_calls)
    end)

    it("沙盒 DNS 持续失败直接报 runtime_unavailable 且不建连", function()
        local now = 100
        local open_calls = 0
        scope = Scope.new({
            ["agent.tools.runtime"] = false,
            skynet = {
                now = function() return now end,
                sleep = function(ticks) now = now + (ticks or 0) end,
                timeout = function() end,
            },
            ["helper.dns"] = {
                resolve = function(host)
                    now = now + 60
                    return nil, "DNS 解析失败: " .. host .. ": nxdomain"
                end,
            },
            ["skynet.socket"] = {
                open = function()
                    open_calls = open_calls + 1
                    return 9, nil
                end,
                close = function() end,
            },
            log = { info = function() end, failure = function() end },
        })
        local Runtime = require("agent.tools.runtime")
        local project = {
            directory = "u/projects-by-id/" .. string.rep("c", 32),
            project_id = "p3",
            project_name =
            "demo"
        }

        local ok, err = pcall(Runtime.release, project, { sandbox_addr = "missing-sandbox.invalid:18091" })
        assert.is_false(ok)
        assert.are.equal("runtime_unavailable", err.code)
        assert.matches("missing%-sandbox%.invalid", tostring(err))
        assert.are.equal(0, open_calls)
    end)
end)

describe("阶段 2：任务目录检索（--no-ignore）、后台超时与 2 MiB 日志、原子占槽排队", function()
    local root, scope

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
    end)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
        local function remove(path)
            local mode = lfs.symlinkattributes(path, "mode")
            if not mode then return end
            if mode == "directory" then
                for name in lfs.dir(path) do if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end end
                lfs.rmdir(path)
            else
                os.remove(path)
            end
        end
        remove(root)
    end)

    it("真实 rg 默认跳过 .skynet-tasks 与 .skynet-attachments，显式指定 .skynet-tasks 时加 --no-ignore 正常命中", function()
        local readonly = require("deploy.project.readonly")
        local TaskFiles = require("agent.task_files")
        local launcher = assert(filesystem.realpath("../platform_sdk/bin/process_launcher"))
        local ctx = { launcher = launcher, watch_stdin = false }

        workspace.mkdir(root .. "/src")
        workspace.mkdir(root .. "/.skynet-attachments")
        filesystem.atomic_write(root .. "/src/main.lua", "local token = 'needle_main'\n", false)
        filesystem.atomic_write(root .. "/.skynet-attachments/note.txt", "needle_attachment\n", false)
        TaskFiles.write_report(root, "sess-rg", "sub-1", 1, "needle_subagent_report\n", root)

        -- 1. 默认项目根搜索排除 .skynet-tasks/（靠 .gitignore *）与 .skynet-attachments/（靠 --glob）
        local root_files = readonly.find_files(root, {}, ctx)
        assert.is_true(root_files.ok)
        assert.are.same({ "src/main.lua" }, root_files.files)

        local root_grep = readonly.grep_search(root, { pattern = "needle_" }, ctx)
        assert.is_true(root_grep.ok)
        assert.are.same({ "src/main.lua:1:local token = 'needle_main'" }, root_grep.matches)

        -- 2. 显式指入 .skynet-tasks/<sid> 时自动加 --no-ignore，正常列出并搜到报告正文
        local task_files = readonly.find_files(root, { path = ".skynet-tasks/sess-rg" }, ctx)
        assert.is_true(task_files.ok)
        assert.are.same({ ".skynet-tasks/sess-rg/sub-1-t1.md" }, task_files.files)

        local task_grep = readonly.grep_search(root, { path = ".skynet-tasks/sess-rg", pattern = "needle_subagent" }, ctx)
        assert.is_true(task_grep.ok)
        assert.are.same({ ".skynet-tasks/sess-rg/sub-1-t1.md:1:needle_subagent_report" }, task_grep.matches)
    end)

    it("Arguments.prepare 默认 5 分钟、前台封顶 5 分钟，后台钩子允许显式设至 30 分钟", function()
        local Arguments = require("agent.tools.arguments")
        local cfg = { timeout_ms = 300000, background_timeout_ms = 1800000 }
        local tool = {
            spec = {
                type = "function",
                name = "exec_command",
                description = "test",
                parameters = {
                    type = "object",
                    properties = {
                        cmd = { type = "string" },
                        wait_ms = { type = "integer" },
                        timeout_ms = { type = "integer" },
                    },
                    required = { "cmd" },
                },
            },
            max_timeout_ms = function(args, c)
                if args.wait_ms ~= nil then return c.background_timeout_ms or 1800000 end
                return c.timeout_ms
            end,
        }
        assert.are.equal(300000, Arguments.prepare(tool, { cmd = "echo hi" }, root, cfg).timeout)
        assert.are.equal(300000, Arguments.prepare(tool, { cmd = "echo hi", wait_ms = 0 }, root, cfg).timeout)
        assert.are.equal(1800000,
            Arguments.prepare(tool, { cmd = "echo hi", wait_ms = 0, timeout_ms = 1800000 }, root, cfg).timeout)
        assert.has_error(function()
            Arguments.prepare(tool, { cmd = "echo hi", timeout_ms = 600000 }, root, cfg)
        end)
        assert.has_error(function()
            Arguments.prepare(tool, { cmd = "echo hi", wait_ms = 0, timeout_ms = 1800001 }, root, cfg)
        end)
    end)

    it("task.lua 后台命令边跑边写 2 MiB 日志封顶并自动建 .gitignore，且拒绝预设符号链接", function()
        local cjson = require("cjson")
        local process_runner = require("helper.process_runner")
        local lua_bin = assert(filesystem.realpath("../skynet_base/bin/lua"))
        local task_script = assert(filesystem.realpath("deploy/project/task.lua"))
        local launcher = assert(filesystem.realpath("../platform_sdk/bin/process_launcher"))
        local sandbox_bin = "/usr/local/libexec/workspace-sandbox"

        local function run_task_payload(payload)
            local body = cjson.encode(payload)
            local framed = string.pack(">I4", #body) .. body
            local in_file = root .. "/stdin.bin"
            filesystem.atomic_write(in_file, framed, false)
            local cmd = string.format(
                "(cat '%s'; sleep 2) | "
                .. "LUA_PATH='src/lualib/?.lua;src/service/?.lua;src/service/?/init.lua;./?.lua;../skynet_base/src/lualib/?.lua' "
                .. "LUA_CPATH='luaclib/?.so;../platform_sdk/luaclib/?.so;../skynet_base/luaclib/?.so' "
                .. "'%s' '%s' '%s' '%s' '%s' >/dev/null",
                in_file, lua_bin, task_script, root, launcher, sandbox_bin
            )
            return process_runner.exec_binary("/bin/sh", { "-c", cmd }, { cwd = assert(filesystem.realpath(".")) })
        end

        -- 1. 输出 ~3 MiB 日志应边跑边写并封顶 <= 2 MiB
        local ok_big = run_task_payload({
            kind = "shell",
            background = true,
            timeout = 60000,
            cwd = root,
            log_path = ".skynet-tasks/sess-log/cmd-big.log",
            argv = { "/bin/sh", "-c", "dd if=/dev/zero bs=65536 count=48 2>/dev/null | tr '\\0' 'A'" },
        })
        assert.is_true(ok_big)
        assert.are.equal("*\n", filesystem.read_file(root .. "/.skynet-tasks/.gitignore", 64))
        local log_attr = assert(lfs.symlinkattributes(root .. "/.skynet-tasks/sess-log/cmd-big.log"))
        assert.are.equal("file", log_attr.mode)
        assert.is_true(log_attr.size <= 2 * 1024 * 1024)
        assert.is_true(log_attr.size >= 2 * 1024 * 1024 - 128)
        local tail = filesystem.read_file(root .. "/.skynet-tasks/sess-log/cmd-big.log", 2 * 1024 * 1024)
        assert.is_truthy(tail:find("2 MiB 上限", 1, true))

        -- 2. 预设符号链接必须被 O_CREAT|O_EXCL 拒绝，绝不覆盖链接目标
        local target_file = root .. "/target.txt"
        filesystem.atomic_write(target_file, "untouched", false)
        assert(lfs.link(target_file, root .. "/.skynet-tasks/sess-log/cmd-link.log", true))
        local ok_link = run_task_payload({
            kind = "shell",
            background = true,
            timeout = 10000,
            cwd = root,
            log_path = ".skynet-tasks/sess-log/cmd-link.log",
            argv = { "/bin/sh", "-c", "printf PWNED" },
        })
        assert.is_false(ok_link)
        assert.are.equal("untouched", filesystem.read_file(target_file, 64))
    end)

    it("Runtime:start 放行即原子占槽（12 并发含建连让出严格 <= 8）、主优先排队、取消与 close 立即唤醒", function()
        local waiting = {}
        local wakeup_queue = {}
        local connect_waiters = {}
        local read_waiters = {}
        local in_flight = 0
        local peak_in_flight = 0
        local open_seq = 0
        local fail_next_connect = false

        local function pump()
            while #wakeup_queue > 0 do
                local co = table.remove(wakeup_queue, 1)
                if waiting[co] then
                    waiting[co] = nil
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end
            end
        end

        local now_ticks = 100
        scope = Scope.new({
            ["agent.tools.runtime"] = false,
            skynet = {
                now = function() return now_ticks end,
                sleep = function(ticks) now_ticks = now_ticks + (ticks or 1) end,
                timeout = function() end,
                fork = function(fn)
                    local co = coroutine.create(fn)
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end,
                wait = function(co)
                    co = co or coroutine.running()
                    waiting[co] = true
                    coroutine.yield("wait")
                end,
                wakeup = function(co)
                    if waiting[co] then
                        wakeup_queue[#wakeup_queue + 1] = co
                    end
                end,
            },
            ["helper.dns"] = {
                resolve = function() return "127.0.0.1", nil end,
            },
            ["skynet.socket"] = {
                open = function()
                    if fail_next_connect then
                        return nil, "refused"
                    end
                    in_flight = in_flight + 1
                    if in_flight > peak_in_flight then peak_in_flight = in_flight end
                    local co = coroutine.running()
                    connect_waiters[#connect_waiters + 1] = co
                    coroutine.yield("connecting")
                    open_seq = open_seq + 1
                    return open_seq, nil
                end,
                write = function() return true end,
                read = function(sid, len)
                    if len == 5 then
                        local co = coroutine.running()
                        read_waiters[sid] = co
                        coroutine.yield("reading")
                        return string.pack(">BI4", 3, 1)
                    end
                    return "\0"
                end,
                shutdown = function(sid)
                    local co = read_waiters[sid]
                    if co then
                        read_waiters[sid] = nil
                        coroutine.resume(co)
                    end
                end,
                close = function()
                    in_flight = math.max(0, in_flight - 1)
                end,
            },
            log = { info = function() end, failure = function() end },
        })

        local Runtime = require("agent.tools.runtime")
        local Run = require("agent.run")
        local runtime = Runtime:new({
            workspace = "/workspace",
            session_id = "sess-slot",
            project = { directory = "u/p", project_id = "p1", project_name = "demo" },
            tools = { sandbox_addr = "127.0.0.1:18091", max_processes = 8, timeout_ms = 5000 },
        })

        -- 1. 同时发起 12 个短操作且建连期间让出：放行即原子占槽，峰值严格 <= 8
        local started = {}
        for i = 1, 12 do
            local co = coroutine.create(function()
                local p = runtime:start({ kind = "read_file", path = "a" }, 5000, Run:new(),
                    { output = "", internal = true })
                started[#started + 1] = { idx = i, proc = p }
            end)
            local ok, err = coroutine.resume(co)
            assert(ok, tostring(err))
        end
        assert.are.equal(8, peak_in_flight)
        assert.are.equal(8, runtime.active_slots)
        assert.are.equal(8, #connect_waiters)
        assert.are.equal(4, #runtime.high_waiters)

        -- 放行前 8 个建连并结束它们，后 4 个自动补位完成
        while #connect_waiters > 0 do
            local co = table.remove(connect_waiters, 1)
            local ok, err = coroutine.resume(co)
            assert(ok, tostring(err))
        end
        assert.are.equal(8, #started)
        for sid, rco in pairs(read_waiters) do
            read_waiters[sid] = nil
            local ok, err = coroutine.resume(rco)
            assert(ok, tostring(err))
            pump()
        end
        assert.are.equal(8, peak_in_flight)
        while #connect_waiters > 0 do
            local co = table.remove(connect_waiters, 1)
            local ok, err = coroutine.resume(co)
            assert(ok, tostring(err))
        end
        for sid, rco in pairs(read_waiters) do
            read_waiters[sid] = nil
            local ok, err = coroutine.resume(rco)
            assert(ok, tostring(err))
            pump()
        end
        assert.are.equal(12, #started)
        assert.are.equal(0, runtime.active_slots)
        assert.are.equal(8, peak_in_flight)

        -- 2. 主 Agent 高优插队优先于子智能体，且排队中被取消立即返回 llm_cancelled
        runtime.config.max_processes = 1
        local order = {}
        local holder_co = coroutine.create(function()
            runtime:start({ kind = "read_file", path = "hold" }, 5000, Run:new(), { output = "", internal = true })
        end)
        assert(coroutine.resume(holder_co))
        assert(coroutine.resume(table.remove(connect_waiters, 1)))

        -- 后台命令满槽直接拒收 process_limit_reached
        local bg_ok, bg_err = pcall(runtime.start, runtime,
            { kind = "shell", background = true, argv = { "/bin/sh", "-c", "true" } },
            5000, Run:new(), { output = "" })
        assert.is_false(bg_ok)
        assert.are.equal("process_limit_reached", bg_err.code)

        local sub1_run = Run:new()
        sub1_run.is_subagent = true
        local sub1_err
        local sub2_run = Run:new()
        sub2_run.is_subagent = true
        local sub2_err
        local main_run = Run:new()

        assert(coroutine.resume(coroutine.create(function()
            local ok_s1, err_s1 = pcall(runtime.start, runtime,
                { kind = "read_file", path = "sub1" }, 5000, sub1_run, { output = "", internal = true })
            if ok_s1 then
                order[#order + 1] = "sub1"
            else
                sub1_err = err_s1
            end
        end)))
        assert(coroutine.resume(coroutine.create(function()
            local ok_s2, err_s2 = pcall(runtime.start, runtime,
                { kind = "read_file", path = "sub2" }, 5000, sub2_run, { output = "", internal = true })
            if not ok_s2 then sub2_err = err_s2 end
        end)))
        assert(coroutine.resume(coroutine.create(function()
            runtime:start({ kind = "read_file", path = "main" }, 5000, main_run, { output = "", internal = true })
            order[#order + 1] = "main"
        end)))

        -- 取消 sub2 立即退出
        sub2_run:cancel()
        pump()
        assert.are.equal("llm_cancelled", sub2_err.code)

        -- 结束 holder -> main 必须早于 sub1 出队
        local hold_sid, hold_rco = next(read_waiters)
        read_waiters[hold_sid] = nil
        assert(coroutine.resume(hold_rco))
        pump()
        assert(coroutine.resume(table.remove(connect_waiters, 1)))
        assert.are.same({ "main" }, order)

        -- 3. 建连失败经 <close> 守卫归还槽位，不泄漏
        fail_next_connect = true
        local main_sid, main_rco = next(read_waiters)
        read_waiters[main_sid] = nil
        assert(coroutine.resume(main_rco))
        pump()
        assert.is_not_nil(sub1_err)
        assert.are.equal("runtime_unavailable", sub1_err.code)
        assert.are.equal(0, runtime.active_slots)

        -- 4. Runtime:close() 立即唤醒所有排队协程返回 runtime_closed
        fail_next_connect = false
        local close_waiter_err
        local sub_close_run = Run:new()
        sub_close_run.is_subagent = true
        local hold2_co = coroutine.create(function()
            runtime:start({ kind = "read_file", path = "hold2" }, 5000, Run:new(), { output = "", internal = true })
        end)
        assert(coroutine.resume(hold2_co))
        assert(coroutine.resume(table.remove(connect_waiters, 1)))
        assert.are.equal(1, runtime.active_slots)
        assert(coroutine.resume(coroutine.create(function()
            local ok_c, err_c = pcall(runtime.start, runtime,
                { kind = "read_file", path = "wait_close" }, 5000, sub_close_run, { output = "", internal = true })
            if not ok_c then close_waiter_err = err_c end
        end)))
        assert.are.equal(1, #runtime.normal_waiters)
        runtime:close()
        pump()
        assert.are.equal("runtime_closed", close_waiter_err.code)
        assert.are.equal(0, #runtime.high_waiters)
        assert.are.equal(0, #runtime.normal_waiters)
        assert.are.equal(0, runtime.active_slots)
    end)

    it("所有内置工具 Schema 经 cjson 编码后绝不包含空对象 required:{}，且启动期拦截空 required 表", function()
        local spec_scope = Scope.new({
            ["agent.tools"] = false,
            ["agent.tools.runtime"] = false,
            skynet = {},
            ["skynet.socket"] = {},
            log = { info = function() end, failure = function() end },
        })
        local cjson = require("cjson")
        local Tools = require("agent.tools")
        local Arguments = require("agent.tools.arguments")
        local registry = Tools.discover()
        local encoded = cjson.encode(registry.specs)
        assert.is_nil(encoded:find('"required":{}', 1, true), "工具 schema 不得将空 required 编码为 JSON 对象")
        assert.has_error(function()
            Arguments.validate_spec({
                type = "function",
                name = "bad_empty_req",
                description = "bad",
                parameters = {
                    type = "object",
                    properties = { a = { type = "string" } },
                    required = {},
                },
            })
        end)
        spec_scope:restore()
    end)

    describe("首写检查点保护入口与失败阻断", function()
        local function make_checkpoint_env(opts)
            opts = opts or {}
            local cjson = require("cjson")
            local judge_allow = opts.judge_allow ~= false
            local cp_calls = 0
            local exec_calls = 0
            local cp_handler = opts.cp_handler
            local scope = Scope.new({
                ["agent.tools"] = false,
                ["agent.tools.runtime"] = false,
                skynet = {},
                ["skynet.socket"] = {},
                ["agent.permission.llm_judge"] = {
                    new = function()
                        return {
                            decide = function()
                                if not judge_allow then return false, "权限模型拒绝" end
                                return true, "允许"
                            end,
                            set_llm = function() end,
                        }
                    end,
                },
                log = { info = function() end, failure = function() end },
            })
            local Tools = require("agent.tools")
            local registry = Tools.discover()
            local owner = {
                _on_tool_update = function() end,
                ensure_turn_checkpoint = function(self_owner, run)
                    cp_calls = cp_calls + 1
                    if cp_handler then
                        return cp_handler(self_owner, run, cp_calls)
                    end
                    run.user_message.checkpoint_id = "cp-ok-1"
                    return true
                end,
            }
            local runtime = {
                config = { workspace_root = root, timeout_ms = 5000 },
                prepare = function(_, tool, action)
                    if tool.spec.name == "apply_patch" then
                        if action.args.patch == "BAD_PATCH" then error("补丁语法无效") end
                        action.cwd = root
                        action.needs_permission = true
                        return action
                    end
                    if tool.spec.name == "exec_command" then
                        action.cwd = root
                        action.needs_permission = true
                        return action
                    end
                    if tool.spec.name == "browser" then
                        action.cwd = root
                        action.needs_permission = action.args.action == "navigate"
                        return action
                    end
                    action.cwd = root
                    action.needs_permission = false
                    return action
                end,
                execute = function(_, tool)
                    exec_calls = exec_calls + 1
                    return { ok = true, output = "ran:" .. tool.spec.name }
                end,
                close = function() end,
            }
            local tools = Tools:new({
                tool_registry = registry,
                workspace = root,
                tools = { workspace_root = root, timeout_ms = 5000 },
                permission = {},
                owner = owner,
                session_id = "s-cp",
                runtime = runtime,
            }, {})
            local run = {
                id = "run-1",
                message_id = "msg-1",
                cancelled = false,
                stage = "execute_tool",
                owner = owner,
                user_message = { id = "u-1" },
            }
            return {
                cjson = cjson,
                tools = tools,
                run = run,
                get_cp_calls = function() return cp_calls end,
                get_exec_calls = function() return exec_calls end,
                restore = function() scope:restore() end,
            }
        end

        it("权限拒绝或参数错误时创建 0 次检查点，且不调用执行入口", function()
            local denied = make_checkpoint_env({ judge_allow = false })
            local rec = { id = "c1", name = "exec_command" }
            local res = denied.tools:execute({
                id = "c1",
                name = "exec_command",
                arguments = denied.cjson.encode({ cmd = "touch a.txt" }),
            }, {}, denied.run, rec)
            denied.restore()
            assert.is_false(res.ok)
            assert.are.equal("denied", rec.status)
            assert.are.equal(0, denied.get_cp_calls())
            assert.are.equal(0, denied.get_exec_calls())

            local bad_param = make_checkpoint_env({ judge_allow = true })
            local rec2 = { id = "c2", name = "apply_patch" }
            local res2 = bad_param.tools:execute({
                id = "c2",
                name = "apply_patch",
                arguments = bad_param.cjson.encode({ patch = "BAD_PATCH" }),
            }, {}, bad_param.run, rec2)
            bad_param.restore()
            assert.is_false(res2.ok)
            assert.are.equal("failed", rec2.status)
            assert.are.equal(0, bad_param.get_cp_calls())
            assert.are.equal(0, bad_param.get_exec_calls())
        end)

        it("连续调用 apply_patch、exec_command、browser 仅首次确认创建 1 次，读文件不触发检查点", function()
            local created_count = 0
            local env = make_checkpoint_env({
                cp_handler = function(_, run)
                    if run.user_message.checkpoint_id then return true end
                    created_count = created_count + 1
                    run.user_message.checkpoint_id = "cp-turn-1"
                    return true
                end,
            })
            local r_read = env.tools:execute({
                id = "r0",
                name = "read_file",
                arguments = env.cjson.encode({ path = "a.txt" }),
            }, {}, env.run, { id = "r0", name = "read_file" })
            assert.is_true(r_read.ok)
            assert.are.equal(0, env.get_cp_calls())

            local r1 = env.tools:execute({
                id = "w1",
                name = "apply_patch",
                arguments = env.cjson.encode({ patch = "*** Begin Patch\n*** End Patch" }),
            }, {}, env.run, { id = "w1", name = "apply_patch" })
            local r2 = env.tools:execute({
                id = "w2",
                name = "exec_command",
                arguments = env.cjson.encode({ cmd = "echo hi" }),
            }, {}, env.run, { id = "w2", name = "exec_command" })
            local r3 = env.tools:execute({
                id = "w3",
                name = "browser",
                arguments = env.cjson.encode({ action = "snapshot" }),
            }, {}, env.run, { id = "w3", name = "browser" })
            env.restore()

            assert.is_true(r1.ok)
            assert.is_true(r2.ok)
            assert.is_true(r3.ok)
            assert.are.equal(1, created_count)
            assert.are.equal(4, env.get_exec_calls())
        end)

        it("检查点失败或建点期间取消时阻止执行写工具，且读文件仍可用", function()
            local env = make_checkpoint_env({
                cp_handler = function()
                    return false, "建立代码保护快照失败，已阻止修改文件；请稍后重试", false
                end,
            })
            local rec_w = { id = "w1", name = "exec_command" }
            local res_w = env.tools:execute({
                id = "w1",
                name = "exec_command",
                arguments = env.cjson.encode({ cmd = "echo hi" }),
            }, {}, env.run, rec_w)
            local rec_r = { id = "r1", name = "read_file" }
            local res_r = env.tools:execute({
                id = "r1",
                name = "read_file",
                arguments = env.cjson.encode({ path = "a.txt" }),
            }, {}, env.run, rec_r)
            env.restore()

            assert.is_false(res_w.ok)
            assert.are.equal("failed", rec_w.status)
            assert.matches("阻止修改文件", rec_w.error)
            assert.is_true(res_r.ok)
            assert.are.equal(1, env.get_exec_calls())

            -- 建点期间取消：即便检查点刚落库成功，也绝不进入 runtime:execute
            local cancel_env = make_checkpoint_env({
                cp_handler = function(_, run)
                    run.user_message.checkpoint_id = "cp-cancelled-1"
                    run.cancelled = true
                    return false, "任务已停止", false
                end,
            })
            local rec_c = { id = "wc", name = "apply_patch" }
            local res_c = cancel_env.tools:execute({
                id = "wc",
                name = "apply_patch",
                arguments = cancel_env.cjson.encode({ patch = "*** Begin Patch\n*** End Patch" }),
            }, {}, cancel_env.run, rec_c)
            cancel_env.restore()
            assert.is_false(res_c.ok)
            assert.are.equal("cancelled", rec_c.status)
            assert.are.equal("cp-cancelled-1", cancel_env.run.user_message.checkpoint_id)
            assert.are.equal(0, cancel_env.get_exec_calls())
        end)
    end)
end)
