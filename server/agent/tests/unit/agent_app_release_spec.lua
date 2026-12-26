local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")

describe("Agent 独立应用发布内置工具", function()
    local work_root, project_dir, scope, Tools, judge_calls, judge_allow

    before_each(function()
        work_root = os.tmpname()
        os.remove(work_root)
        assert(lfs.mkdir(work_root))
        project_dir = work_root .. "/proj"
        assert(lfs.mkdir(project_dir))
        judge_calls = {}
        judge_allow = true
        scope = Scope.new({
            ["agent.tools"] = false,
            ["agent.tools.buildin.deploy_test_app"] = false,
            ["agent.tools.buildin.get_test_logs"] = false,
            ["agent.tools.buildin.submit_release"] = false,
            ["agent.permission.llm_judge"] = {
                new = function()
                    return {
                        decide = function(_, action)
                            judge_calls[#judge_calls + 1] = action
                            if not judge_allow then
                                return false, "权限裁判拦截"
                            end
                            return true, "允许"
                        end,
                        set_llm = function() end,
                    }
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        Tools = require("agent.tools")
    end)

    after_each(function()
        if scope then scope:restore() end
        local function remove_dir(path)
            local attr = lfs.symlinkattributes(path)
            if not attr then return end
            if attr.mode == "directory" then
                for item in lfs.dir(path) do
                    if item ~= "." and item ~= ".." then remove_dir(path .. "/" .. item) end
                end
                lfs.rmdir(path)
            else
                os.remove(path)
            end
        end
        if project_dir then remove_dir(project_dir) end
        if work_root then remove_dir(work_root) end
    end)

    local function make_runtime(release_mock, pack_handler)
        return {
            config = {
                workspace_root = work_root,
                app_builder_addr = "app-builder.skynet-agent-core.svc:18095",
                timeout_ms = 30000,
            },
            binding = { directory = "proj", project_id = "p1", project_name = "demo" },
            release_client = function() return release_mock end,
            actor = function() return { user_id = "u-1", username = "dev" } end,
            project_result = function(_, task)
                assert.are.equal("cwd", task.kind)
                return { ok = true, cwd = "/workspace" }
            end,
            run_argv = function(_, argv)
                if pack_handler then return pack_handler(argv) end
                local out_name = argv[4]
                local parent = (project_dir .. "/" .. out_name):match("^(.*)/[^/]+$")
                if parent then lfs.mkdir(parent) end
                local f <close> = assert(io.open(project_dir .. "/" .. out_name, "wb"))
                assert(f:write("fake-tar-gz"))
                return { exit_code = 0, output = '{"ok":true}' }
            end,
            prepare = function(self, tool, action, run, record)
                tool.prepare(action, self, run, record)
                return action
            end,
            execute = function(self, tool, action, run, record)
                return tool.execute(action, self, run, record)
            end,
            close = function() end,
        }
    end

    it("deploy_test_app 未立项返回 pending_create；已立项后打包上传并清理临时归档", function()
        local calls = {}
        local release_mock = {
            issue_build_ticket = function(actor, args)
                calls[#calls + 1] = { "ticket", actor.user_id, args.app_id, args.reset, args.as_admin }
                if #calls == 1 then
                    return { ok = true, status = "pending_create", request_id = "req-1", name = "Notes" }
                end
                return {
                    ok = true,
                    status = "ticket_issued",
                    build_ticket = string.rep("t", 64),
                    build_id = string.rep("b", 32),
                }
            end,
            upload_to_builder = function(addr, ticket, app_id, archive_path)
                calls[#calls + 1] = { "upload", addr, ticket, app_id, lfs.attributes(archive_path, "mode"), archive_path }
                return {
                    ok = true,
                    status = "running",
                    build_id = string.rep("b", 32),
                    app_id = app_id,
                    name = "Notes",
                    version = "0.1.0",
                    image = "registry.local/notes:build-1",
                    image_id = "registry.local/notes@sha256:" .. string.rep("a", 64),
                    test_url = "http://skynet-test-0123456789ab-18788.localhost:18788/#test-ticket=xyz",
                    as_admin = false,
                }
            end,
        }
        local registry = Tools.discover({
            "agent.tools.buildin.deploy_test_app",
            "agent.tools.buildin.get_test_logs",
            "agent.tools.buildin.submit_release",
        })
        local tools = Tools:new({
            tool_registry = registry,
            workspace = "/workspace",
            tools = {},
            permission = {},
            runtime = make_runtime(release_mock),
        }, {})

        local rec1 = { id = "c1", name = "deploy_test_app" }
        local res1 = tools:execute({
            id = "c1",
            name = "deploy_test_app",
            arguments = cjson.encode({ app_id = "notes", name = "Notes" }),
        }, {}, {}, rec1)
        assert.is_true(res1.ok)
        assert.are.equal("pending_create", res1.status)
        assert.are.equal("req-1", res1.request_id)

        local rec2 = { id = "c2", name = "deploy_test_app" }
        local res2 = tools:execute({
            id = "c2",
            name = "deploy_test_app",
            arguments = cjson.encode({ app_id = "notes", name = "Notes", reset = true, as_admin = false }),
        }, {}, {}, rec2)
        assert.is_true(res2.ok)
        assert.are.equal("running", res2.status)
        assert.is_false(res2.as_admin)
        assert.is_truthy(res2.test_url:find("skynet%-test%-"))
        assert.are.equal("file", calls[3][5])
        -- 临时打包文件应写入硬排除目录 .skynet-tasks/ 并在上传完成后自动删除，不污染工作区快照
        assert.is_nil(lfs.attributes(project_dir .. "/.skynet-pack-" .. string.rep("b", 32) .. ".tar.gz"))
        assert.is_nil(lfs.attributes(project_dir .. "/.skynet-tasks/.skynet-pack-" .. string.rep("b", 32) .. ".tar.gz"))
        assert.is_truthy(calls[3][4])
        assert.is_truthy(calls[3][6]:find("/%.skynet%-tasks/%.skynet%-pack%-"))
        -- deploy_test_app 必须经过独立权限裁判审查
        assert.are.equal(2, #judge_calls)
        assert.are.equal("deploy_test_app", judge_calls[1].name)
        assert.are.equal("deploy_test_app", judge_calls[2].name)
    end)

    it("deploy_test_app 与 submit_release 受权限裁判拦截保护，并透传 pending_test_quota", function()
        local called_backend = false
        local release_mock = {
            issue_build_ticket = function()
                called_backend = true
                return {
                    ok = true,
                    status = "ticket_issued",
                    build_ticket = string.rep("q", 64),
                    build_id = string.rep("d", 32),
                }
            end,
            upload_to_builder = function()
                return {
                    ok = true,
                    status = "pending_test_quota",
                    request_id = "quota-1",
                    message = "超出测试槽资源基线",
                    requested = { max_memory_mib = 1024, allow_egress = true, allow_volume = false },
                }
            end,
            submit_release = function()
                called_backend = true
                return { ok = true, request_id = "rel-blocked" }
            end,
        }
        local registry = Tools.discover({
            "agent.tools.buildin.deploy_test_app",
            "agent.tools.buildin.submit_release",
        })
        local tools = Tools:new({
            tool_registry = registry,
            workspace = "/workspace",
            tools = {},
            permission = {},
            runtime = make_runtime(release_mock),
        }, {})

        judge_allow = false
        local denied_deploy = tools:execute({
            id = "d1",
            name = "deploy_test_app",
            arguments = cjson.encode({ app_id = "notes", name = "Notes", reset = true }),
        }, {}, {}, { id = "d1", name = "deploy_test_app" })
        assert.is_false(denied_deploy.ok)
        assert.is_false(called_backend)
        assert.are.equal(1, #judge_calls)

        local denied_release = tools:execute({
            id = "d2",
            name = "submit_release",
            arguments = cjson.encode({ app_id = "notes" }),
        }, {}, {}, { id = "d2", name = "submit_release" })
        assert.is_false(denied_release.ok)
        assert.is_false(called_backend)
        assert.are.equal(2, #judge_calls)

        judge_allow = true
        local quota_res = tools:execute({
            id = "d3",
            name = "deploy_test_app",
            arguments = cjson.encode({ app_id = "notes", name = "Notes" }),
        }, {}, {}, { id = "d3", name = "deploy_test_app" })
        assert.is_true(quota_res.ok)
        assert.are.equal("pending_test_quota", quota_res.status)
        assert.are.equal("quota-1", quota_res.request_id)

        release_mock.upload_to_builder = function()
            return {
                ok = true,
                status = "needs_test_settings",
                missing_keys = { "API_KEY" },
                message = "测试槽缺少必填参数",
            }
        end
        local settings_res = tools:execute({
            id = "d4",
            name = "deploy_test_app",
            arguments = cjson.encode({ app_id = "notes", name = "Notes" }),
        }, {}, {}, { id = "d4", name = "deploy_test_app" })
        assert.is_true(settings_res.ok)
        assert.are.equal("needs_test_settings", settings_res.status)
        assert.same({ "API_KEY" }, settings_res.missing_keys)
    end)

    it("get_test_logs 与 submit_release 正常调用且 get_test_logs 免审支持并发", function()
        local release_mock = {
            get_test_logs = function(actor, args)
                assert.are.equal("u-1", actor.user_id)
                assert.are.equal("notes", args.app_id)
                assert.are.equal(50, args.tail_lines)
                return { ok = true, found = true, pod = "app-test-0123456789ab-xyz", logs = "started ok\n" }
            end,
            submit_release = function(actor, args)
                assert.are.equal("u-1", actor.user_id)
                assert.are.equal("notes", args.app_id)
                return { ok = true, request_id = "rel-123" }
            end,
        }
        local registry = Tools.discover({
            "agent.tools.buildin.get_test_logs",
            "agent.tools.buildin.submit_release",
        })
        local tools = Tools:new({
            tool_registry = registry,
            workspace = "/workspace",
            tools = {},
            permission = {},
            runtime = make_runtime(release_mock),
        }, {})
        assert.is_true(tools:supports_parallel("get_test_logs"))
        assert.is_false(tools:supports_parallel("submit_release"))

        local log_rec = { id = "c3", name = "get_test_logs" }
        local log_res = tools:execute({
            id = "c3",
            name = "get_test_logs",
            arguments = cjson.encode({ app_id = "notes", tail_lines = 50 }),
        }, {}, {}, log_rec)
        assert.is_true(log_res.ok)
        assert.are.equal("started ok\n", log_res.logs)
        assert.are.equal(0, #judge_calls)

        local rel_rec = { id = "c4", name = "submit_release" }
        local rel_res = tools:execute({
            id = "c4",
            name = "submit_release",
            arguments = cjson.encode({ app_id = "notes" }),
        }, {}, {}, rel_rec)
        assert.is_true(rel_res.ok)
        assert.are.equal("rel-123", rel_res.request_id)
        assert.are.equal(1, #judge_calls)
        assert.are.equal("submit_release", judge_calls[1].name)
    end)

    it("ai_review_release 免审且拒绝 force，支持缓存直返、skipped 不调模型直落 failed、透传 reviewed_name 与并发回显库版", function()
        local pinned = "registry.local/notes@sha256:" .. string.rep("c", 64)
        local llm_calls, saved_payloads = 0, {}
        local prep_response, save_response
        local release_mock = {
            prepare_ai_review = function(actor, args)
                assert.are.equal("u-1", actor.user_id)
                assert.are.equal("notes", args.app_id)
                return prep_response
            end,
            save_ai_review = function(actor, args)
                assert.are.equal("u-1", actor.user_id)
                saved_payloads[#saved_payloads + 1] = args
                return save_response
            end,
            submit_release = function(_, args)
                return { ok = true, request_id = "rel-note", echoed_note = args.exception_note }
            end,
        }
        local rt = make_runtime(release_mock)
        rt.review_release = function(_, prepared)
            if (prepared.skipped_file_count or 0) > 0 then
                return {
                    status = "failed",
                    error = "审查覆盖不完整",
                    image_id = prepared.image_id,
                    skipped_file_count = prepared.skipped_file_count,
                    skipped_files = prepared.skipped_files,
                }, nil
            end
            llm_calls = llm_calls + 1
            return {
                status = "completed",
                verdict = "pass",
                summary = "本地审查通过",
                image_id = prepared.image_id,
                reviewer_model = "default-m",
            }, nil
        end

        local registry = Tools.discover({
            "agent.tools.buildin.ai_review_release",
            "agent.tools.buildin.submit_release",
        })
        local tools = Tools:new({
            tool_registry = registry,
            workspace = "/workspace",
            tools = {},
            permission = {},
            runtime = rt,
        }, {})

        -- 1. 拒绝多余的 force 参数
        local bad_force = tools:execute({
            id = "r0",
            name = "ai_review_release",
            arguments = cjson.encode({ app_id = "notes", force = true }),
        }, {}, {}, { id = "r0", name = "ai_review_release" })
        assert.is_false(bad_force.ok)
        assert.are.equal(0, #judge_calls)

        -- 2. 命中服务端缓存时直接返回，不调模型也不调 save
        prep_response = {
            ok = true,
            app_id = "notes",
            image_id = pinned,
            reviewed_name = "便签",
            cached = true,
            ai_review = { status = "completed", verdict = "warn", summary = "缓存警示", image_id = pinned },
        }
        local cached_res = tools:execute({
            id = "r1",
            name = "ai_review_release",
            arguments = cjson.encode({ app_id = "notes" }),
        }, {}, {}, { id = "r1", name = "ai_review_release" })
        assert.is_true(cached_res.ok)
        assert.is_true(cached_res.cached)
        assert.are.equal("warn", cached_res.ai_review.verdict)
        assert.are.equal(0, llm_calls)
        assert.are.equal(0, #saved_payloads)
        assert.are.equal(0, #judge_calls)

        -- 3. skipped_file_count > 0 不调模型，直接落盘 failed 并透传 reviewed_name
        prep_response = {
            ok = true,
            app_id = "notes",
            image_id = pinned,
            reviewed_name = "便签",
            cached = false,
            files = {},
            skipped_file_count = 1,
            skipped_files = { "src/lualib/huge.lua" },
        }
        save_response = {
            ok = true,
            saved = true,
            ai_review = {
                status = "failed",
                error = "审查覆盖不完整",
                image_id = pinned,
                skipped_file_count = 1,
                skipped_files = { "src/lualib/huge.lua" },
            },
        }
        local skip_res = tools:execute({
            id = "r2",
            name = "ai_review_release",
            arguments = cjson.encode({ app_id = "notes" }),
        }, {}, {}, { id = "r2", name = "ai_review_release" })
        assert.is_true(skip_res.ok)
        assert.are.equal(0, llm_calls)
        assert.are.equal("便签", saved_payloads[1].reviewed_name)
        assert.are.equal("failed", skip_res.ai_review.status)

        -- 4. 并发写回冲突（saved=false）：工具必须展示服务端返回的库中权威报告（block），而非本地 pass
        prep_response = {
            ok = true,
            app_id = "notes",
            image_id = pinned,
            reviewed_name = "便签",
            cached = false,
            files = { { path = "deploy.json", line_count = 1, content = "L1: {}" } },
            skipped_file_count = 0,
            skipped_files = {},
        }
        save_response = {
            ok = true,
            saved = false,
            ai_review = { status = "completed", verdict = "block", summary = "库中既有高风险", image_id = pinned },
        }
        local conflict_res = tools:execute({
            id = "r3",
            name = "ai_review_release",
            arguments = cjson.encode({ app_id = "notes" }),
        }, {}, {}, { id = "r3", name = "ai_review_release" })
        assert.is_true(conflict_res.ok)
        assert.are.equal(1, llm_calls)
        assert.is_true(conflict_res.cached)
        assert.are.equal("block", conflict_res.ai_review.verdict)

        -- 5. submit_release 校验 exception_note 长度与控制字符并透传
        local bad_note = tools:execute({
            id = "r4",
            name = "submit_release",
            arguments = cjson.encode({ app_id = "notes", exception_note = "含换行\n非法" }),
        }, {}, {}, { id = "r4", name = "submit_release" })
        assert.is_false(bad_note.ok)

        local ok_note = tools:execute({
            id = "r5",
            name = "submit_release",
            arguments = cjson.encode({
                app_id = "notes",
                exception_note = "已核实公开只读数据",
                reason = "测试通过后提交正式审核",
            }),
        }, {}, {}, { id = "r5", name = "submit_release" })
        assert.is_true(ok_note.ok)
    end)

    it("app_release_client 从 config.application.key 读取应用注册凭据并调用 App Center", function()
        local captured = {}
        local client_scope = Scope.new({
            ["agent.tools.app_release_client"] = false,
            skynet = { now = function() return 0 end, sleep = function() end, timeout = function() end },
            ["skynet.socket"] = {},
            ["skynet.cluster"] = {
                proxy = function(peer, name)
                    captured.peer = peer
                    captured.proxy_name = name
                    return "center_proxy"
                end,
            },
            rpc = {
                call_timeout = function(ticks, target, command, caller_app_id, caller_key, args)
                    captured.ticks = ticks
                    captured.target = target
                    captured.command = command
                    captured.caller_app_id = caller_app_id
                    captured.caller_key = caller_key
                    captured.args = args
                    return 0, { ok = true, status = "pending_create", request_id = "req-99" }
                end,
            },
            error_code = { succ = 0 },
            ["helper.dns"] = {},
            ["platform.nodes"] = {},
            ["platform.builder_wire"] = { MAX_ARCHIVE_BYTES = 64 * 1024 * 1024 },
            ["etc.cfg"] = {
                application = {
                    id = "agent",
                    key = string.rep("a", 64),
                },
            },
        })
        local ok, err = pcall(function()
            local Client = require("agent.tools.app_release_client")
            local res = Client.issue_build_ticket(
                { user_id = "u-1", username = "dev" },
                { app_id = "memo", name = "云端便签", description = "测试" }
            )
            assert.is_true(res.ok)
            assert.are.equal("pending_create", res.status)
            assert.are.equal("center", captured.peer)
            assert.are.equal("@center", captured.proxy_name)
            assert.are.equal("platform_issue_build_ticket", captured.command)
            assert.are.equal("agent", captured.caller_app_id)
            assert.are.equal(string.rep("a", 64), captured.caller_key)
            assert.are.equal("memo", captured.args.app_id)

            Client.prepare_ai_review({ user_id = "u-1", username = "dev" }, { app_id = "memo" })
            assert.are.equal("platform_prepare_ai_review", captured.command)
            assert.are.equal(7500, captured.ticks)

            Client.save_ai_review({ user_id = "u-1", username = "dev" }, {
                app_id = "memo",
                image_id = "img@sha256:" .. string.rep("1", 64),
                reviewed_name = "云端便签",
                ai_review = { status = "completed", verdict = "pass" },
            })
            assert.are.equal("platform_save_ai_review", captured.command)
            assert.are.equal(3000, captured.ticks)
            assert.are.equal("云端便签", captured.args.reviewed_name)

            Client.submit_release({ user_id = "u-1", username = "dev" }, {
                app_id = "memo",
                exception_note = "合理例外说明",
            })
            assert.are.equal("platform_submit_release", captured.command)
            assert.are.equal("合理例外说明", captured.args.exception_note)
        end)
        client_scope:restore()
        assert.is_true(ok, tostring(err))
    end)

    it("deploy_test_app 使用 agent_filesystem 防护符号链接目录与符号链接归档", function()
        local outside = os.tmpname()
        os.remove(outside)
        assert(lfs.mkdir(outside))
        local secret = outside .. "/secret.txt"
        do
            local f <close> = assert(io.open(secret, "wb"))
            assert(f:write("outside-secret"))
        end

        local ok, err = pcall(function()
            local registry = Tools.discover({ "agent.tools.buildin.deploy_test_app" })
            local upload_called = false
            local release_mock = {
                issue_build_ticket = function()
                    return {
                        ok = true,
                        status = "ticket_issued",
                        build_ticket = string.rep("s", 64),
                        build_id = string.rep("e", 32),
                    }
                end,
                upload_to_builder = function()
                    upload_called = true
                    return { ok = true, status = "running" }
                end,
            }

            -- 1. .skynet-tasks 被掉包为指向工作区外的软链接：mkdir_in_root (O_NOFOLLOW) 必须直接拒绝
            assert(lfs.link(outside, project_dir .. "/.skynet-tasks", true))
            local tools1 = Tools:new({
                tool_registry = registry,
                workspace = "/workspace",
                tools = {},
                permission = {},
                runtime = make_runtime(release_mock),
            }, {})
            local res1 = tools1:execute({
                id = "sym1",
                name = "deploy_test_app",
                arguments = cjson.encode({ app_id = "notes", name = "Notes" }),
            }, {}, {}, { id = "sym1", name = "deploy_test_app" })
            assert.is_false(res1.ok)
            assert.is_false(upload_called)
            assert(os.remove(project_dir .. "/.skynet-tasks"))

            -- 2. 打包产物被替换为指向外部文件的软链接：open_read (O_NOFOLLOW) 必须拒绝，不调用上传
            local tools2 = Tools:new({
                tool_registry = registry,
                workspace = "/workspace",
                tools = {},
                permission = {},
                runtime = make_runtime(release_mock, function(argv)
                    local out_name = argv[4]
                    assert(lfs.link(secret, project_dir .. "/" .. out_name, true))
                    return { exit_code = 0, output = '{"ok":true}' }
                end),
            }, {})
            local res2 = tools2:execute({
                id = "sym2",
                name = "deploy_test_app",
                arguments = cjson.encode({ app_id = "notes", name = "Notes" }),
            }, {}, {}, { id = "sym2", name = "deploy_test_app" })
            assert.is_false(res2.ok)
            assert.is_false(upload_called)
            assert.are.equal("file", lfs.symlinkattributes(secret, "mode"))
        end)

        pcall(os.remove, secret)
        pcall(lfs.rmdir, outside)
        assert.is_true(ok, tostring(err))
    end)
end)
