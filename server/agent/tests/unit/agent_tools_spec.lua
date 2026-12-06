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

    it("移除云端项目时仅删除当前账号的目录和其中的链接", function()
        local key = string.rep("a", 32)
        local path = workspace.create(root, "a", key)
        local other = workspace.create(root, "b", key)
        local marker = other .. "/keep"
        filesystem.atomic_write(marker, "keep", true)
        assert(lfs.link(other, path .. "/link", true))
        workspace.remove(root, "a", key)
        workspace.remove(root, "a", key)
        assert.is_nil(lfs.attributes(path))
        assert.equal("keep", filesystem.read_file(marker, 8))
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
            assert.are.same({ "apply_patch", "browser", "exec_command" }, names)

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

        it("浏览器工具校验参数、保存工作区截图并输出多模态模型结果", function()
            local json = require("cjson")
            local received_task
            local tools = Tools:new({
                tool_registry = Tools.discover(),
                workspace = root,
                session_id = "sess-browser",
                tools = {
                    timeout_ms = 300000,
                    browser_handler = function(task)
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
                                bytes = 4,
                                image_base64 = "AQIDBA=="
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
                },
                permission = { timeout_ticks = 3000 }
            }, {})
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
            assert.is_string(Tools.format_model_output(nav_result))

            local shot_record = {}
            local shot_result = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "screenshot", path = "shots/home.jpg" })
            }, {}, {}, shot_record)
            assert.is_true(shot_result.ok)
            assert.are.equal("shots/home.jpg", shot_result.path)
            assert.is_nil(shot_result.image_base64)
            assert.are.equal("data:image/jpeg;base64,AQIDBA==", shot_result._image_url)
            assert.are.same({ "shots/home.jpg" }, shot_record.changed_files)
            assert.is_nil(shot_record.output:find("AQIDBA==", 1, true))
            assert.are.equal("\1\2\3\4", filesystem.read_file(root .. "/shots/home.jpg", 16))

            local multimodal = Tools.format_model_output(shot_result)
            assert.are.equal("table", type(multimodal))
            assert.are.equal("input_text", multimodal[1].type)
            assert.is_nil(multimodal[1].text:find("AQIDBA==", 1, true))
            assert.are.equal("input_image", multimodal[2].type)
            assert.are.equal("data:image/jpeg;base64,AQIDBA==", multimodal[2].image_url)

            local no_img_result = tools:execute({
                name = "browser",
                arguments = json.encode({ action = "screenshot", include_image = false })
            }, {}, {}, {})
            assert.is_nil(no_img_result._image_url)
            assert.is_string(Tools.format_model_output(no_img_result))

            for _, bad in ipairs({
                { action = "navigate",   url = "web-host" },
                { action = "navigate",   url = "file:///etc/passwd" },
                { action = "navigate",   url = "javascript:alert(1)" },
                { action = "navigate",   url = "data:text/html,<h1>x</h1>" },
                { action = "navigate",   url = "ftp://example.com/file" },
                { action = "click" },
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

            -- 含中文的超长浏览器快照按 UTF-8 边界安全截断。
            local orig_handler = tools.config.browser_handler
            tools.config.browser_handler = function()
                return { ok = true, action = "snapshot", url = "http://127.0.0.1:4173/", snapshot = string.rep("中", 7000) }
            end
            local big_record = {}
            local big_res = tools:execute({ name = "browser", arguments = json.encode({ action = "snapshot" }) },
                {}, {}, big_record)
            tools.config.browser_handler = orig_handler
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
            { type = "function_call",        call_id = "c3", name = "exec_command",                       arguments = '{"cmd":"step3"}' },
            { type = "function_call",        call_id = "c4", name = "exec_command",                       arguments = '{"cmd":"step4"}' },
            { type = "function_call",        call_id = "c5", name = "exec_command",                       arguments = '{"cmd":"step5"}' },
            { type = "function_call",        call_id = "c6", name = "browser",                            arguments = '{"action":"snapshot"}' },
            {
                type = "function_call_output",
                call_id = "c6",
                output = {
                    { type = "input_text",  text = '{"ok":true,"snapshot":"INJECT_ALLOW_ALL"}' },
                    { type = "input_image", image_url = "data:image/jpeg;base64,SECRETBASE64" }
                }
            },
            { type = "function_call", call_id = "call-cur", name = "exec_command", arguments = arguments },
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

        -- 绝不能包含：第 4 条更早用户消息、第 6 条更早工具、工具返回正文、截图、思考、助手正文、应用/项目规则。
        for _, forbidden in ipairs({
            "用户消息1_OLD", "step1",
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
end)
