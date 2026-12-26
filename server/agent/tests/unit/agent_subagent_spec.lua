local lfs = require("lfs")
local cjson = require("cjson")
local filesystem = require("agent_filesystem")
local Scope = require("testkit.modules")
local Workspace = require("agent.workspace")
local error_code = require("error_code")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

local PNG_1X1 = "\137PNG\r\n\026\n\0\0\0\13IHDR\0\0\0\1\0\0\0\1\8\2\0\0\0\144wS\222"
    .. "\0\0\0\12IDATx\156c\248\207\192\0\0\3\1\1\0\24\221\141\176\0\0\0\0IEND\174B`\130"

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

describe("阶段 4：复用 Agent 类的无状态只读子智能体与按轮不可变追问", function()
    local scope, root, project_root, storage_key

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        Workspace.mkdir(root)
        root = assert(filesystem.realpath(root))
        storage_key = string.rep("f", 32)
        project_root = Workspace.create(root, "u1", storage_key)
    end)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
        if root then
            rm_rf(root)
            root = nil
        end
    end)

    local function setup_harness(opts)
        opts = opts or {}
        local waiting = {}
        local wakeup_queue = {}
        local forked = {}
        local usage_records = {}
        local llm_handler = assert(opts.llm_handler)
        local captured_requests = {}
        local seq = 0

        local function pump()
            while #forked > 0 or #wakeup_queue > 0 do
                while #forked > 0 do
                    local co = table.remove(forked, 1)
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end
                while #wakeup_queue > 0 do
                    local co = table.remove(wakeup_queue, 1)
                    if waiting[co] then
                        waiting[co] = nil
                        local ok, err = coroutine.resume(co)
                        assert(ok, tostring(err))
                    end
                end
            end
        end

        local FakeAdapter = {
            new_client = function(cfg) return { config = table.deep_copy(cfg) } end,
            stream = function(client, input, _on_text, req, req_opts)
                local entry = {
                    client = client,
                    input = input,
                    options = req_opts,
                    req = req,
                }
                captured_requests[#captured_requests + 1] = entry
                return llm_handler(entry, #captured_requests)
            end,
        }

        scope = Scope.new({
            ["agent.agent"] = false,
            ["agent.subagent"] = false,
            ["agent.scheduler"] = false,
            ["agent.run"] = false,
            ["agent.tools"] = false,
            ["agent.tools.buildin.spawn_subagent"] = false,
            ["agent.tools.buildin.message_subagent"] = false,
            ["agent.tools.buildin.read_file"] = false,
            ["agent.tools.buildin.read_skill"] = false,
            ["agent.llm.base"] = false,
            ["agent.usage"] = false,
            ["agent.task_files"] = false,
            ["agent.prompts"] = false,
            ["agent.skills"] = false,
            ["agent.llm.limiter"] = {
                acquire = function()
                    return setmetatable({}, {
                        __index = { release = function() end },
                        __close = function() end,
                    }), nil
                end,
            },
            ["agent.llm.registry"] = {
                DEFAULT_API_MODE = "openai_responses",
                get_adapter = function() return FakeAdapter end,
            },
            ["etc.cfg"] = {
                agent = {
                    llm = { request_timeout_ticks = 100, default_context_window = opts.context_window or 128000 },
                    tasks = {
                        max_active_tasks = 5,
                        max_background_commands = 3,
                        subagent_max_steps = opts.max_steps ~= nil and opts.max_steps or 100,
                    },
                    tools = {
                        workspace_root = root,
                        timeout_ms = 300000,
                        background_timeout_ms = 1800000,
                        max_processes = 8,
                        max_output_bytes = 65536,
                    },
                    permission = { timeout_ticks = 100 },
                    max_message_length = 20000,
                    session_title_length = 24,
                },
            },
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                timeout = function() end,
                fork = function(fn) forked[#forked + 1] = coroutine.create(fn) end,
                wait = function(co)
                    co = co or coroutine.running()
                    waiting[co] = true
                    coroutine.yield("wait")
                end,
                wakeup = function(co)
                    if waiting[co] then wakeup_queue[#wakeup_queue + 1] = co end
                end,
            },
            ["skynet.crypt"] = {
                randomkey = function()
                    seq = seq + 1
                    return string.format("%08x", seq)
                end,
                hexencode = function(v) return v end,
            },
            rpc = {
                call_timeout = function(_, _, cmd, entry)
                    if cmd == "inc_usage" then
                        usage_records[#usage_records + 1] = table.deep_copy(entry)
                    end
                    return error_code.succ, 1
                end,
            },
            log = { info = function() end, failure = function() end, warn = function() end },
        })

        local Prompts = require("agent.prompts")
        local Tools = require("agent.tools")
        local Skills = require("agent.skills")
        local Run = require("agent.run")
        local Scheduler = require("agent.scheduler")
        local Subagent = require("agent.subagent")
        local TaskFiles = require("agent.task_files")

        local templates = Prompts.load_templates()
        local full_registry = Tools.discover()
        local custom_skills = {
            {
                name = "team-audit",
                description = "团队只读审计规范",
                content = "# 审计清单\n必须核对鉴权与边界。\n",
                source = "user",
            },
        }
        local skill_registry = Skills.merge(Skills.load(), custom_skills, {})

        local provider = {
            revision = "rev-sub",
            default_model_id = "p1/main-m",
            permission_model_id = "",
            subagent_model_id = opts.subagent_model_id or "p1/sub-m",
            max_concurrent_requests = 10,
            providers = {
                {
                    id = "p1",
                    name = "P1",
                    api_mode = "openai_responses",
                    base_url = "https://api.example.com/v1",
                    api_key = "k1",
                    reasoning_efforts = { "low", "medium", "high" },
                    models = {
                        {
                            id = "main-m",
                            name = "Main",
                            image_input = true,
                            web_search = false,
                            context_window = opts.context_window or 128000,
                        },
                        {
                            id = "sub-m",
                            name = "Sub",
                            image_input = true,
                            web_search = opts.web_search ~= false,
                            context_window = opts.context_window or 128000,
                        },
                    },
                },
            },
        }

        local runtime_closed = false
        local runtime = {
            root = "/workspace",
            project_root = project_root,
            config = {
                workspace_root = root,
                timeout_ms = 300000,
                max_processes = 8,
                max_output_bytes = 65536,
            },
            skill_registry = skill_registry,
            prompt_templates = templates,
            binding = { directory = "u1", project_id = "project/" .. storage_key, project_name = "demo" },
            prepare = function(self, tool, action, run, rec)
                tool.prepare(action, self, run, rec)
                return action
            end,
            execute = function(self, tool, action, run, rec)
                return tool.execute(action, self, run, rec)
            end,
            read_only_tool = function(_self, task)
                if task.kind == "read_file" then
                    return require("deploy.project.readonly").read_file(project_root, task)
                end
                return { ok = true }
            end,
            close = function() runtime_closed = true end,
        }

        local session
        local app = {
            identity = { user_id = "u1", username = "alice" },
            model_provider = provider,
            tool_registry = full_registry,
            prompt_templates = templates,
        }
        session = {
            id = "sess-sub",
            owner = app,
            model_id = "p1/main-m",
            reasoning_effort = "medium",
            messages = {},
            run = nil,
            subagent_model_id = function(self, model_id)
                local id = self.owner.model_provider and self.owner.model_provider.subagent_model_id
                if id and id ~= "" then return id end
                return model_id
            end,
            find_task_state = function(self, tid)
                if self.run and self.run.scheduler and self.run.scheduler.tasks[tid] then
                    return self.run.scheduler:snapshot_task(self.run.scheduler.tasks[tid])
                end
                for i = #self.messages, 1, -1 do
                    for j = #(self.messages[i].tasks or {}), 1, -1 do
                        local card = self.messages[i].tasks[j]
                        if card.id == tid then return card end
                    end
                end
                return nil
            end,
            on_task_update = function(self, run, card)
                run.assistant.tasks = run.assistant.tasks or {}
                for i, c in ipairs(run.assistant.tasks) do
                    if c.id == card.id then
                        run.assistant.tasks[i] = card
                        return
                    end
                end
                run.assistant.tasks[#run.assistant.tasks + 1] = card
            end,
        }
        runtime.owner = session

        local parent_run = Run:new()
        parent_run.id = "run-parent-1"
        parent_run.session_id = session.id
        parent_run.owner = session
        parent_run.identity = app.identity
        parent_run.scheduler = Scheduler:new(parent_run)
        session.run = parent_run

        return {
            Subagent = Subagent,
            TaskFiles = TaskFiles,
            Run = Run,
            Scheduler = Scheduler,
            session = session,
            parent_run = parent_run,
            runtime = runtime,
            is_runtime_closed = function() return runtime_closed end,
            usage_records = usage_records,
            captured_requests = captured_requests,
            pump = pump,
            wait_co = function()
                local co = coroutine.running()
                waiting[co] = true
                coroutine.yield("gate")
            end,
            release_co = function(co)
                if waiting[co] then wakeup_queue[#wakeup_queue + 1] = co end
            end,
        }
    end

    it("并发 3 个只读子智能体共用 Runtime 独立可单停，结束绝不关 Runtime，用量记 subagent 并汇总主 run.usage", function()
        local gates = {}
        local h_ref
        local h = setup_harness({
            llm_handler = function(entry)
                local prompt = entry.input[#entry.input].content
                gates[prompt] = coroutine.running()
                entry.req.stream = {
                    close = function()
                        local g = gates[prompt]
                        if g then
                            gates[prompt] = nil
                            h_ref.release_co(g)
                        end
                    end,
                }
                h_ref.wait_co()
                if entry.req.cancelled then
                    return nil, h_ref.Run.error("llm_cancelled", "cancelled")
                end
                return "# 结论\n" .. prompt, nil, {
                    output = { { role = "assistant", content = "# 结论\n" .. prompt } },
                    calls = {},
                    model = "sub-m",
                    usage = {
                        input_tokens = 400,
                        input_tokens_details = { cached_tokens = 100 },
                        output_tokens = 80,
                    },
                }
            end,
        })
        h_ref = h

        local r1 = h.Subagent.dispatch("spawn", { title = "调研A", prompt = "分析模块A" }, h.runtime, h.parent_run)
        local r2 = h.Subagent.dispatch("spawn", { title = "调研B", prompt = "分析模块B" }, h.runtime, h.parent_run)
        local r3 = h.Subagent.dispatch("spawn", { title = "调研C", prompt = "分析模块C" }, h.runtime, h.parent_run)
        luassert.is_true(r1.ok and r2.ok and r3.ok)
        h.pump()

        -- 运行中的子智能体禁止并发追问重入
        local reentry = h.Subagent.dispatch("message", { task_id = r1.task_id, prompt = "重入" }, h.runtime, h.parent_run)
        luassert.is_false(reentry.ok)
        luassert.matches("仍在运行中", reentry.error)

        -- 精准单停 r2，仅 r2 取消，r1 与 r3 正常完成
        luassert.is_true((h.parent_run.scheduler:cancel_task(r2.task_id)))
        h.pump()
        luassert.are.equal("cancelled", h.parent_run.scheduler.tasks[r2.task_id].status)
        luassert.are.equal("running", h.parent_run.scheduler.tasks[r1.task_id].status)
        luassert.are.equal("running", h.parent_run.scheduler.tasks[r3.task_id].status)

        h.release_co(gates["分析模块A"])
        h.release_co(gates["分析模块C"])
        h.pump()

        luassert.are.equal("completed", h.parent_run.scheduler.tasks[r1.task_id].status)
        luassert.are.equal("completed", h.parent_run.scheduler.tasks[r3.task_id].status)
        -- 共享 Runtime 绝不被子智能体关闭
        luassert.is_false(h.is_runtime_closed())

        -- 2 个成功子智能体均以 purpose="subagent" 上报 usage_daily（沿用远端模型 ID 不分裂 by_model），并汇总进主 parent_run.usage
        luassert.are.equal(2, #h.usage_records)
        luassert.are.equal("subagent", h.usage_records[1].purpose)
        luassert.are.equal("sub-m", h.usage_records[1].model)
        luassert.are.equal(2, h.parent_run.usage.requests)
        luassert.are.equal(800, h.parent_run.usage.input_tokens)
        luassert.are.equal(200, h.parent_run.usage.cached_tokens)
        luassert.are.equal(160, h.parent_run.usage.output_tokens)
        h_ref = nil
    end)

    it("白名单只含 5 个只读工具、默认跟模型开 web_search、支持读图零 Base64 落盘与水合、读自定义 Skill、超 max_steps 平滑收尾", function()
        filesystem.atomic_write(project_root .. "/design.png", PNG_1X1, false)
        local step = 0
        local h = setup_harness({
            max_steps = 2,
            web_search = true,
            llm_handler = function(entry)
                step = step + 1
                if step == 1 then
                    -- 第 1 步同时验证白名单工具列表与 web_search=true，并调 read_file 读图 + read_skill 读自定义技能
                    local c1 = {
                        type = "function_call",
                        call_id = "img1",
                        name = "read_file",
                        arguments =
                        '{"path":"design.png"}'
                    }
                    local c2 = {
                        type = "function_call",
                        call_id = "sk1",
                        name = "read_skill",
                        arguments =
                        '{"name":"team-audit"}'
                    }
                    return "", nil, { output = { c1, c2 }, calls = { c1, c2 } }
                elseif step == 2 then
                    -- 第 2 步故意再调一次 read_file，触发 max_steps=2 后的禁工具收尾步
                    local c3 = {
                        type = "function_call",
                        call_id = "img2",
                        name = "read_file",
                        arguments =
                        '{"path":"design.png"}'
                    }
                    return "", nil, { output = { c3 }, calls = { c3 } }
                end
                -- 第 3 步（wrap_up_mode）：tools 被禁用，平滑返回最终总结
                return "# 最终调研结论\n已看图并核对 team-audit 规范。", nil, {
                    output = { { role = "assistant", content = "# 最终调研结论\n已看图并核对 team-audit 规范。" } },
                    calls = {},
                }
            end,
        })

        local res = h.Subagent.dispatch("spawn", { title = "视觉与规范调研", prompt = "检查设计稿与规范" }, h.runtime, h.parent_run)
        luassert.is_true(res.ok)
        h.pump()

        local task = h.parent_run.scheduler.tasks[res.task_id]
        luassert.are.equal("completed", task.status)
        luassert.is_true(task.resumable)
        luassert.are.equal(3, #h.captured_requests)

        -- 验证白名单严格排除写工具/web_fetch/inspect_video/嵌套派发，且默认跟随模型开 web_search=true
        local tool_names = {}
        for _, spec in ipairs(h.captured_requests[1].options.tools) do
            tool_names[#tool_names + 1] = spec.name
        end
        luassert.are.same({ "find_files", "get_test_logs", "grep_search", "read_file", "read_skill" }, tool_names)
        luassert.is_true(h.captured_requests[1].options.web_search)

        -- 验证第 2 步模型输入里 read_file 图片已水合为 input_image，且 read_skill 命中了自定义纯文本技能
        local saw_image, saw_skill = false, false
        for _, item in ipairs(h.captured_requests[2].input) do
            if item.type == "function_call_output" and item.call_id == "img1" and type(item.output) == "table" then
                for _, part in ipairs(item.output) do
                    if part.type == "input_image" then saw_image = true end
                end
            end
            if item.type == "function_call_output" and item.call_id == "sk1"
                and type(item.output) == "string" and item.output:find("必须核对鉴权与边界", 1, true) then
                saw_skill = true
            end
        end
        luassert.is_true(saw_image)
        luassert.is_true(saw_skill)

        -- 验证第 3 步（超 max_steps 收尾）已禁用 tools 与 web_search
        luassert.is_nil(h.captured_requests[3].options and h.captured_requests[3].options.tools)
        luassert.is_nil(h.captured_requests[3].options and h.captured_requests[3].options.web_search)

        -- 验证磁盘 -t1.json 彻底零 Base64，仅保存 .skynet-attachments/ 不可变副本路径
        local ctx_path = h.TaskFiles.context_path(root, "u1", "sess-sub", res.task_id, 1)
        local raw_json = filesystem.read_file(ctx_path, 1024 * 1024)
        luassert.is_nil(raw_json:find("base64,", 1, true))
        luassert.is_truthy(raw_json:find(".skynet-attachments", 1, true))
        local loaded_ctx = h.TaskFiles.load_context(root, "u1", "sess-sub", res.task_id, 1)
        local saved_has_img_path = false
        for _, item in ipairs(loaded_ctx or {}) do
            if item.type == "function_call_output" and item.call_id == "img1"
                and type(item.image_paths) == "table" and item.image_paths[1]:match("^%.skynet%-attachments/") then
                saved_has_img_path = true
            end
        end
        luassert.is_true(saved_has_img_path)

        -- 第 2 轮追问自动将磁盘副本重新水合为 input_image 送给模型
        local follow_res = h.Subagent.dispatch("message", { task_id = res.task_id, prompt = "图中颜色是什么？" }, h.runtime,
            h.parent_run)
        luassert.is_true(follow_res.ok)
        luassert.are.equal(2, follow_res.turn_count)
        h.pump()

        local hydrated_on_turn2 = false
        for _, item in ipairs(h.captured_requests[4].input) do
            if item.type == "function_call_output" and item.call_id == "img1" and type(item.output) == "table" then
                for _, part in ipairs(item.output) do
                    if part.type == "input_image" and part.image_url:find("data:image/png;base64,", 1, true) then
                        hydrated_on_turn2 = true
                    end
                end
            end
        end
        luassert.is_true(hydrated_on_turn2)
    end)

    it("按轮不可变快照保住 reasoning.summary=[] 与不重复 AGENTS.md，模拟回退至第 1 轮后追问绝不串入第 2 轮记忆", function()
        filesystem.atomic_write(project_root .. "/AGENTS.md", "# 项目规范\n保持简洁。\n", false)
        local strict = cjson.new()
        strict.decode_array_with_array_mt(true)

        local call_no = 0
        local h = setup_harness({
            llm_handler = function()
                call_no = call_no + 1
                local reasoning = {
                    type = "reasoning",
                    id = "rs_" .. call_no,
                    summary = setmetatable({}, strict.array_mt),
                    encrypted_content = "enc_" .. call_no,
                }
                local text = "第 " .. call_no .. " 次回复" .. (call_no == 2 and "（旧第2轮秘密）" or "")
                return text, nil, {
                    output = {
                        reasoning,
                        { role = "assistant", content = text },
                    },
                    calls = {},
                }
            end,
        })

        -- 1. 首轮派发：加载 AGENTS.md，写出 -t1.md 与 -t1.json（含 reasoning.summary=[]）
        local r1 = h.Subagent.dispatch("spawn", { title = "代码审计", prompt = "第一轮问题" }, h.runtime, h.parent_run)
        luassert.is_true(r1.ok)
        h.pump()
        local tid = r1.task_id
        local t1_card = table.deep_copy(h.parent_run.assistant.tasks[1])
        luassert.are.equal(1, t1_card.turn_count)
        luassert.are.equal("第 1 次回复", h.TaskFiles.read_report(project_root, "sess-sub", tid, 1))

        -- 2. 第 2 轮追问：读 -t1.json 写 -t2.{md,json}；送给模型保留 summary:[] 且 AGENTS.md 不重复追加
        local r2 = h.Subagent.dispatch("message", { task_id = tid, prompt = "第二轮追问" }, h.runtime, h.parent_run)
        luassert.is_true(r2.ok)
        luassert.are.equal(2, r2.turn_count)
        h.pump()

        local turn2_input = h.captured_requests[2].input
        local project_msg_count = 0
        local reasoning_ok = false
        for _, item in ipairs(turn2_input) do
            if item.source == "project" then project_msg_count = project_msg_count + 1 end
            if item.type == "reasoning" and item.id == "rs_1" then
                local encoded = strict.encode(item)
                if encoded:find('"summary":[]', 1, true) then
                    reasoning_ok = true
                end
            end
        end
        luassert.are.equal(1, project_msg_count)
        luassert.is_true(reasoning_ok)
        -- -t1.md 未被篡改，-t2.md 独立落盘
        luassert.are.equal("第 1 次回复", h.TaskFiles.read_report(project_root, "sess-sub", tid, 1))
        luassert.are.equal("第 2 次回复（旧第2轮秘密）", h.TaskFiles.read_report(project_root, "sess-sub", tid, 2))

        -- 3. 模拟会话回退到第 1 轮（仅保留 t1_card），新 Run 上再次追问同一 task_id：应读取 -t1.json 而绝不串入旧第 2 轮记忆！
        h.session.messages = { { role = 2, tasks = { t1_card } } }
        local new_run = h.Run:new()
        new_run.id = "run-after-rewind"
        new_run.session_id = h.session.id
        new_run.owner = h.session
        new_run.identity = h.session.owner.identity
        new_run.scheduler = h.Scheduler:new(new_run)
        h.session.run = new_run

        local r3 = h.Subagent.dispatch("message", { task_id = tid, prompt = "回退后新追问" }, h.runtime, new_run)
        luassert.is_true(r3.ok)
        luassert.are.equal(2, r3.turn_count)
        h.pump()

        local rewind_input_json = strict.encode(h.captured_requests[3].input)
        luassert.is_truthy(rewind_input_json:find("第 1 次回复", 1, true))
        luassert.is_nil(rewind_input_json:find("旧第2轮秘密", 1, true))
    end)

    it("长追问自动触发压缩正常续跑；上下文超 4 MiB 不可压缩时仍判 completed 产报告但标 resumable=false", function()
        -- 1. 设极小 context_window=2000，让追问自动触发 Compaction.run 并成功完成
        local compact_calls = 0
        local h = setup_harness({
            context_window = 2000,
            llm_handler = function(entry)
                local last = entry.input[#entry.input]
                if type(last.content) == "string" and last.content:find("压缩", 1, true) then
                    compact_calls = compact_calls + 1
                    return "## 用户目标与要求\n分析架构\n## 已完成进度\n已读文件\n## 下一步\n输出结论", nil, {
                        output = { { role = "assistant", content = "## 用户目标与要求\n分析架构\n## 已完成进度\n已读文件\n## 下一步\n输出结论" } },
                        calls = {},
                    }
                end
                return "简明结论：" .. string.rep("细节", 800), nil, {
                    output = { { role = "assistant", content = "简明结论：" .. string.rep("细节", 800) } },
                    calls = {},
                }
            end,
        })

        local r1 = h.Subagent.dispatch("spawn", { title = "长上下文调研", prompt = "第一轮：" .. string.rep("背景", 400) }, h
            .runtime, h.parent_run)
        luassert.is_true(r1.ok)
        h.pump()
        luassert.are.equal("completed", h.parent_run.scheduler.tasks[r1.task_id].status)

        local r2 = h.Subagent.dispatch("message", { task_id = r1.task_id, prompt = "第二轮深挖：" .. string.rep("补充", 400) },
            h.runtime, h.parent_run)
        luassert.is_true(r2.ok)
        h.pump()
        luassert.are.equal("completed", h.parent_run.scheduler.tasks[r1.task_id].status)
        luassert.is_true(compact_calls >= 1)

        -- 2. 单条最终回复超 4 MiB（无法靠压缩历史缩小）：任务仍为 completed、报告正常落盘，仅 resumable=false，后续追问被拒并提示新派
        scope:restore()
        scope = nil
        local h_big = setup_harness({
            llm_handler = function()
                local huge_reply = string.rep("A", 4200 * 1024)
                return huge_reply, nil, {
                    output = { { role = "assistant", content = huge_reply } },
                    calls = {},
                }
            end,
        })
        local rb = h_big.Subagent.dispatch("spawn", { title = "超大输出", prompt = "生成大报告" }, h_big.runtime, h_big
            .parent_run)
        luassert.is_true(rb.ok)
        h_big.pump()

        local big_task = h_big.parent_run.scheduler.tasks[rb.task_id]
        luassert.are.equal("completed", big_task.status)
        luassert.is_false(big_task.resumable)
        local report = assert(h_big.TaskFiles.read_report(project_root, "sess-sub", rb.task_id, 1))
        luassert.is_true(#report <= h_big.TaskFiles.MAX_REPORT_BYTES)

        local denied_follow = h_big.Subagent.dispatch("message", { task_id = rb.task_id, prompt = "再问一下" }, h_big
            .runtime, h_big.parent_run)
        luassert.is_false(denied_follow.ok)
        luassert.matches("新派", denied_follow.error)

        -- 3. 子智能体失败或取消时，任务卡片 output_path 保持为空（不指向未落盘文件），且不设置复合 cfg.id 分裂 by_model
        scope:restore()
        scope = nil
        local seen_cfg_id = "unset"
        local h_fail = setup_harness({
            llm_handler = function(entry)
                seen_cfg_id = entry.config and entry.config.id or nil
                return nil, { code = "llm_request_failed", message = "上游错误" }, nil
            end,
        })
        local rf = h_fail.Subagent.dispatch("spawn", { title = "失败子智能体", prompt = "触发失败" }, h_fail.runtime,
            h_fail.parent_run)
        luassert.is_true(rf.ok)
        -- 刚派发未落盘前任务卡片 output_path 应为空
        luassert.are.equal("", h_fail.parent_run.scheduler.tasks[rf.task_id].output_path)
        h_fail.pump()

        local failed_task = h_fail.parent_run.scheduler.tasks[rf.task_id]
        luassert.are.equal("failed", failed_task.status)
        luassert.are.equal("", failed_task.output_path)
        luassert.is_false(failed_task.resumable)
        luassert.is_nil(seen_cfg_id)
    end)

    it("步末轻快照断点续跑：第 1/2 步完成、第 3 步取消或模拟重启仍保 resumable=true，续跑逐字节保前缀且零悬空调用", function()
        filesystem.atomic_write(project_root .. "/AGENTS.md", "# 项目规范\n保持简洁。\n", false)
        filesystem.atomic_write(project_root .. "/a.txt", "文件A内容", false)
        filesystem.atomic_write(project_root .. "/b.txt", "文件B内容", false)
        local strict = cjson.new()
        strict.decode_array_with_array_mt(true)

        local publish_history = {}
        local step = 0
        local h_ref
        local h = setup_harness({
            llm_handler = function(entry)
                step = step + 1
                if step == 1 then
                    local rs = { type = "reasoning", id = "rs_cp1", summary = setmetatable({}, strict.array_mt) }
                    local c1 = {
                        type = "function_call",
                        call_id = "cp_c1",
                        name = "read_file",
                        arguments =
                        '{"path":"a.txt"}'
                    }
                    return "", nil, { output = { rs, c1 }, calls = { c1 } }
                elseif step == 2 then
                    local c2 = {
                        type = "function_call",
                        call_id = "cp_c2",
                        name = "read_file",
                        arguments =
                        '{"path":"b.txt"}'
                    }
                    return "", nil, { output = { c2 }, calls = { c2 } }
                elseif step == 3 then
                    -- 第 3 步挂起等待被单任务取消
                    local gate = coroutine.running()
                    entry.req.stream = { close = function() h_ref.release_co(gate) end }
                    h_ref.wait_co()
                    return nil, h_ref.Run.error("llm_cancelled", "cancelled")
                end
                -- 断点续跑第 2 轮直接产出最终结论
                return "# 断点续跑完成\n综合文件A与文件B结论。", nil, {
                    output = { { role = "assistant", content = "# 断点续跑完成\n综合文件A与文件B结论。" } },
                    calls = {},
                }
            end,
        })
        h_ref = h
        local orig_on_task_update = h.session.on_task_update
        h.session.on_task_update = function(self, run, card)
            publish_history[#publish_history + 1] = {
                status = card.status,
                turn = card.turn_count,
                resumable = card.resumable,
            }
            return orig_on_task_update(self, run, card)
        end

        local r1 = h.Subagent.dispatch("spawn", { title = "多步调研", prompt = "先读 a.txt 再读 b.txt" }, h.runtime, h
            .parent_run)
        luassert.is_true(r1.ok)
        h.pump()

        -- 运行至第 3 步被挂起：第 1 步落盘后仅发布过 1 次 running+resumable=true，第 2 步不重复发库
        local running_resumable_publishes = 0
        for _, p in ipairs(publish_history) do
            if p.status == "running" and p.resumable == true then
                running_resumable_publishes = running_resumable_publishes + 1
            end
        end
        luassert.are.equal(1, running_resumable_publishes)

        -- 取消第 3 步 -> 终态 cancelled，但因第 1/2 步已存档，仍保留 resumable=true 且通知带断点续跑提示
        luassert.is_true((h.parent_run.scheduler:cancel_task(r1.task_id)))
        h.pump()
        local cancelled_task = h.parent_run.scheduler.tasks[r1.task_id]
        luassert.are.equal("cancelled", cancelled_task.status)
        luassert.is_true(cancelled_task.resumable)
        luassert.are.equal("", cancelled_task.output_path)
        local inbox = h.parent_run.scheduler:drain_inbox()
        luassert.are.equal(1, #inbox)
        luassert.is_truthy(inbox[1].content:find("断点续跑：可用", 1, true))

        -- 校验磁盘 -t1.json 零悬空 function_call，且包含前 2 步完整调用与输出
        local saved_t1 = assert(h.TaskFiles.load_context(root, "u1", "sess-sub", r1.task_id, 1))
        local call_ids, out_ids = {}, {}
        for _, item in ipairs(saved_t1) do
            if item.type == "function_call" then call_ids[item.call_id] = true end
            if item.type == "function_call_output" then out_ids[item.call_id] = true end
        end
        luassert.is_true(call_ids["cp_c1"] and out_ids["cp_c1"])
        luassert.is_true(call_ids["cp_c2"] and out_ids["cp_c2"])

        -- 调用 message_subagent 断点续跑：发往模型的线级前缀逐字节一致（保 Prompt Cache），不重复注入 AGENTS.md
        local function wire_item(item)
            local copy = table.copy(item)
            for k in pairs(copy) do
                if type(k) == "string" and k:sub(1, 1) == "_" then copy[k] = nil end
            end
            copy.source = nil
            return copy
        end
        local step3_input_before_cancel = h.captured_requests[3].input
        local r2 = h.Subagent.dispatch("message", { task_id = r1.task_id, prompt = "请从断点继续汇总" }, h.runtime, h.parent_run)
        luassert.is_true(r2.ok)
        luassert.are.equal(2, r2.turn_count)
        h.pump()

        local resumed_task = h.parent_run.scheduler.tasks[r1.task_id]
        luassert.are.equal("completed", resumed_task.status)
        luassert.is_true(resumed_task.resumable)
        local resumed_input = h.captured_requests[4].input
        luassert.are.equal(#step3_input_before_cancel + 1, #resumed_input)
        local project_count = 0
        local saw_reasoning_empty_arr = false
        for idx = 1, #step3_input_before_cancel do
            luassert.are.same(wire_item(step3_input_before_cancel[idx]), wire_item(resumed_input[idx]))
            if resumed_input[idx].source == "project" then project_count = project_count + 1 end
            if resumed_input[idx].type == "reasoning" and resumed_input[idx].id == "rs_cp1" then
                luassert.is_truthy(strict.encode(resumed_input[idx]):find('"summary":[]', 1, true))
                saw_reasoning_empty_arr = true
            end
        end
        luassert.are.equal(1, project_count)
        luassert.is_true(saw_reasoning_empty_arr)
        luassert.are.equal("请从断点继续汇总", resumed_input[#resumed_input].content)

        -- 中断提醒同样透出 resumable=true
        local reminder = h.Scheduler.build_interruption_reminder({
            { id = r1.task_id, kind = "subagent", status = "interrupted", output_path = "", resumable = true },
        })
        luassert.is_truthy(reminder:find("resumable=true", 1, true))
        h_ref = nil
    end)

    it("多步子智能体轮末超 4 MiB 自动触发存前 Compaction 并保 resumable=true；默认支持 >20 步且 0 关闭上限", function()
        -- 1. 构造 3 步工具调用总计 > 4 MiB、最终回复精简的子智能体，验证轮末 save_context 超限时先自动压缩并保存成功
        local big_blob = string.rep("X", 1500 * 1024)
        local step = 0
        local compact_called = 0
        local h = setup_harness({
            context_window = 4000000, -- 模拟大窗口模型：运行中未触发 80% 阈值，但落盘超 4 MiB
            llm_handler = function(entry)
                local last = entry.input[#entry.input]
                if type(last.content) == "string" and last.content:find("压缩", 1, true) then
                    compact_called = compact_called + 1
                    local summary = "## 用户目标与要求\n调研大文件\n## 已完成进度\n已读 3 个大文件\n## 下一步\n保持结论"
                    return summary, nil, { output = { { role = "assistant", content = summary } }, calls = {} }
                end
                step = step + 1
                if step <= 3 then
                    local call = {
                        type = "function_call",
                        call_id = "big_" .. step,
                        name = "read_file",
                        arguments = '{"path":"big.txt"}',
                    }
                    return "", nil, { output = { call }, calls = { call } }
                end
                return "简明最终报告：已完成 3 个大文件分析。", nil, {
                    output = { { role = "assistant", content = "简明最终报告：已完成 3 个大文件分析。" } },
                    calls = {},
                }
            end,
        })
        h.runtime.read_only_tool = function()
            return { ok = true, content = big_blob }
        end

        local rb = h.Subagent.dispatch("spawn", { title = "大上下文压缩存档", prompt = "分析 3 个大文件" }, h.runtime, h.parent_run)
        luassert.is_true(rb.ok)
        h.pump()

        local big_task = h.parent_run.scheduler.tasks[rb.task_id]
        luassert.are.equal("completed", big_task.status)
        luassert.are.equal(1, compact_called)
        luassert.is_true(big_task.resumable)
        local loaded = assert(h.TaskFiles.load_context(root, "u1", "sess-sub", rb.task_id, 1))
        luassert.is_true(#loaded >= 2)

        -- 2. 默认 100 步允许超过 20 步（实测 25 步）完整跑完不触发收尾；max_steps = 0 关闭步数上限
        scope:restore()
        scope = nil
        local deep_step = 0
        local h_deep = setup_harness({
            llm_handler = function()
                deep_step = deep_step + 1
                if deep_step <= 25 then
                    local call = {
                        type = "function_call",
                        call_id = "deep_" .. deep_step,
                        name = "read_file",
                        arguments = '{"path":"a.txt"}',
                    }
                    return "", nil, { output = { call }, calls = { call } }
                end
                return "25 步深度调研完成", nil, {
                    output = { { role = "assistant", content = "25 步深度调研完成" } },
                    calls = {},
                }
            end,
        })
        h_deep.runtime.read_only_tool = function() return { ok = true, content = "ok" } end
        local rd = h_deep.Subagent.dispatch("spawn", { title = "25步深度调研", prompt = "深度分析" }, h_deep.runtime,
            h_deep.parent_run)
        luassert.is_true(rd.ok)
        h_deep.pump()
        luassert.are.equal("completed", h_deep.parent_run.scheduler.tasks[rd.task_id].status)
        luassert.are.equal(26, deep_step)
        luassert.is_truthy(h_deep.captured_requests[26].options and h_deep.captured_requests[26].options.tools)

        scope:restore()
        scope = nil
        local unlim_step = 0
        local h_unlim = setup_harness({
            max_steps = 0,
            llm_handler = function()
                unlim_step = unlim_step + 1
                if unlim_step <= 3 then
                    local call = {
                        type = "function_call",
                        call_id = "u_" .. unlim_step,
                        name = "read_file",
                        arguments = '{"path":"a.txt"}',
                    }
                    return "", nil, { output = { call }, calls = { call } }
                end
                return "关闭步数上限完成", nil, {
                    output = { { role = "assistant", content = "关闭步数上限完成" } },
                    calls = {},
                }
            end,
        })
        h_unlim.runtime.read_only_tool = function() return { ok = true, content = "ok" } end
        local ru = h_unlim.Subagent.dispatch("spawn", { title = "无上限", prompt = "测试" }, h_unlim.runtime, h_unlim
            .parent_run)
        luassert.is_true(ru.ok)
        h_unlim.pump()
        luassert.are.equal("completed", h_unlim.parent_run.scheduler.tasks[ru.task_id].status)
        luassert.are.equal(4, unlim_step)
    end)
end)
