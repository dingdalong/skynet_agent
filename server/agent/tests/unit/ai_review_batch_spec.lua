local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")
local cjson = require("cjson")
local Scope = require("testkit.modules")
local process_runner = require("helper.process_runner")

local function ensure_dir(path)
    local cur = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        cur = (cur == "" or cur == "/") and (cur .. part) or (cur .. "/" .. part)
        if not lfs.symlinkattributes(cur, "mode") then
            assert(lfs.mkdir(cur))
        end
    end
end

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode ~= "directory" then
        pcall(os.remove, path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            remove_tree(path .. "/" .. item)
        end
    end
    pcall(lfs.rmdir, path)
end

local function write_file(path, content)
    local parent = path:match("^(.*)/[^/]+$")
    if parent then ensure_dir(parent) end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
end

local function run_git(cwd, args)
    local ok, out, err = process_runner.exec_binary("/usr/bin/git", args, {
        cwd = cwd,
        env = {
            PATH = "/usr/local/bin:/usr/bin:/bin",
            HOME = cwd,
            GIT_AUTHOR_NAME = "tester",
            GIT_AUTHOR_EMAIL = "tester@local",
            GIT_COMMITTER_NAME = "tester",
            GIT_COMMITTER_EMAIL = "tester@local",
        },
        timeout_ms = 15000,
    })
    assert(ok, "git failed: " .. tostring(err ~= "" and err or out))
    return out:gsub("%s+$", "")
end

describe("阶段4：全栈分批/增量 AI 审查与专属 @ai_reviewer 服务", function()
    local fake_provider = {
        revision = "rev-batch",
        schema_version = 2,
        default_model_id = "fake-p/review-m",
        permission_model_id = "",
        providers = {
            {
                id = "fake-p",
                name = "Fake",
                api_mode = "openai_responses",
                base_url = "https://fake.invalid/v1",
                api_key = "sk-fake",
                reasoning_efforts = {},
                models = {
                    {
                        id = "review-m",
                        name = "Review",
                        image_input = false,
                        context_window = 128000,
                    },
                },
            },
        },
    }

    it("300 KiB 全栈源码自动拆 3 批并纯代码确定性合并；任一批失败整体判 failed；超 8 批直接 fail-closed", function()
        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                getenv = function(key)
                    if key == "common_root" then return "../../common/" end
                    return nil
                end,
                error = function() end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            ["etc.cfg"] = { agent = { llm = {} } },
            ["agent.ai_review"] = false,
        })
        finally(function() scope:restore() end)

        local AiReview = require("agent.ai_review")
        local Prompts = require("agent.prompts")
        local templates = Prompts.load_templates()

        local big_line = "L1: " .. string.rep("x", 90 * 1024)
        local three_files = {
            { path = "client/src/view.tsx",               line_count = 1, content = big_line },
            { path = "server/deploy.json",                line_count = 1, content = big_line },
            { path = "server/src/service/notes/init.lua", line_count = 1, content = big_line },
        }
        local prepared = {
            app_id = "notes",
            commit_sha = string.rep("a", 40),
            image_id = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("1", 64),
            reviewed_name = "云笔记",
            review_mode = "full",
            app_meta = { app_id = "notes", name = "云笔记" },
            files = three_files,
        }

        local calls = 0
        local report = AiReview.run(prepared, {
            templates = templates,
            provider = fake_provider,
            llm_factory = function()
                return {
                    stream = function(_, messages)
                        calls = calls + 1
                        local body = messages[2].content
                        if body:find("client/src/view.tsx", 1, true) then
                            return cjson.encode({
                                verdict = "block",
                                summary = "前端存在越权外传风险",
                                findings = {
                                    {
                                        rule_id = "R3",
                                        severity = "block",
                                        file = "client/src/view.tsx",
                                        line = 1,
                                        title = "前端直接调用未授权外链",
                                        detail = "发现绕过宿主的外部数据外传",
                                        suggestion = "改用网关受控通道",
                                    },
                                },
                            })
                        elseif body:find("server/src/service/notes/init.lua", 1, true) then
                            return cjson.encode({
                                verdict = "warn",
                                summary = "服务端查询缺少上限",
                                findings = {
                                    {
                                        rule_id = "R4",
                                        severity = "warn",
                                        file = "server/src/service/notes/init.lua",
                                        line = 1,
                                        title = "缺少分页上限",
                                        detail = "列表查询未设置 limit",
                                        suggestion = "增加默认上限",
                                    },
                                },
                            })
                        end
                        return '{"verdict":"pass","summary":"配置清单元数据无异常","findings":[]}'
                    end,
                }
            end,
        })
        assert.are.equal(3, calls)
        assert.are.equal("completed", report.status)
        assert.are.equal("block", report.verdict)
        assert.are.equal("full", report.review_mode)
        assert.are.equal(string.rep("a", 40), report.commit_sha)
        assert.are.equal(2, #report.findings)
        assert.are.equal("block", report.findings[1].severity)
        assert.are.equal("client/src/view.tsx", report.findings[1].file)
        assert.are.equal("warn", report.findings[2].severity)

        -- 任一批模型输出无效（引用不在本批中的文件路径）→ 整份立即判 failed
        local batch_calls = 0
        local partial_fail = AiReview.run(prepared, {
            templates = templates,
            provider = fake_provider,
            llm_factory = function()
                return {
                    stream = function()
                        batch_calls = batch_calls + 1
                        if batch_calls == 2 then
                            return cjson.encode({
                                verdict = "block",
                                summary = "引用了不在本批的文件",
                                findings = {
                                    {
                                        rule_id = "R1",
                                        severity = "block",
                                        file = "client/src/view.tsx",
                                        line = 1,
                                        title = "跨批虚构引用",
                                        detail = "不应通过本批行号校验",
                                        suggestion = "",
                                    },
                                },
                            })
                        end
                        return '{"verdict":"pass","summary":"本批通过","findings":[]}'
                    end,
                }
            end,
        })
        assert.are.equal(2, batch_calls)
        assert.are.equal("failed", partial_fail.status)
        assert.are.equal(AiReview.ERR_INVALID_OUTPUT, partial_fail.error)

        -- 超过 8 批直接 fail-closed，零模型调用
        local nine_files = {}
        for i = 1, 9 do
            nine_files[i] = {
                path = string.format("client/src/f%02d.ts", i),
                line_count = 1,
                content = big_line,
            }
        end
        local over_calls = 0
        local over_report = AiReview.run({
            app_id = "notes",
            commit_sha = string.rep("b", 40),
            image_id = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("2", 64),
            reviewed_name = "云笔记",
            app_meta = { app_id = "notes", name = "云笔记" },
            files = nine_files,
        }, {
            templates = templates,
            provider = fake_provider,
            llm_factory = function()
                return {
                    stream = function()
                        over_calls = over_calls + 1
                        return '{"verdict":"pass","summary":"ok","findings":[]}'
                    end,
                }
            end,
        })
        assert.are.equal(0, over_calls)
        assert.are.equal("failed", over_report.status)
        assert.are.equal(AiReview.ERR_BATCH_LIMIT, over_report.error)
    end)

    it("ReviewGitSource 裸仓现场计算安全增量 diff，遇到无效/非祖先基准自动回退全量", function()
        local ReviewGitSource = require("agent.review_git_source")
        local root = assert(mkdtemp("/tmp/skynet-inc-git-XXXXXX"))
        finally(function() remove_tree(root) end)

        local work = root .. "/work"
        local bare = root .. "/bare.git"
        ensure_dir(work)
        ensure_dir(bare)
        run_git(bare, { "init", "--bare", bare })
        run_git(work, { "init", "-b", "main" })

        write_file(work .. "/server/VERSION", "1.0.0\n")
        write_file(work .. "/server/deploy.json", '{"schemaVersion":1,"main":{"schema":"notes.proto"}}\n')
        write_file(work .. "/server/proto/notes.proto", 'syntax = "proto3";\npackage skynet.agent.v1;\n')
        write_file(work .. "/server/src/service/notes/init.lua", "return {}\n")
        write_file(work .. "/client/manifest.json", '{"id":"notes","name":"Notes","version":"1.0.0"}\n')
        write_file(work .. "/client/src/view.tsx", "export function App() { return null; }\n")
        run_git(work, { "add", "-A" })
        run_git(work, { "commit", "-m", "v1" })
        local sha1 = run_git(work, { "rev-parse", "HEAD" })

        -- 仅修改前端 client/src/view.tsx 一行代码
        write_file(work .. "/client/src/view.tsx",
            "export function App() {\n  // changed line\n  return null;\n}\n")
        run_git(work, { "add", "-A" })
        run_git(work, { "commit", "-m", "v2" })
        local sha2 = run_git(work, { "rev-parse", "HEAD" })
        run_git(work, { "push", bare, "refs/heads/main:refs/heads/main" })

        -- 有效祖先基准 → 走增量模式，只读取改动的 client/src/view.tsx 并生成 unified diff 与 diff_summary
        local inc = ReviewGitSource.read_commit_from_bare_repo(bare, sha2, {
            base_commit_sha = sha1,
        })
        assert.are.equal("incremental", inc.review_mode)
        assert.are.equal(sha1, inc.base_commit_sha)
        assert.matches("变更 1 个文件", inc.diff_summary, 1, true)
        assert.matches("changed line", inc.diff_text, 1, true)
        assert.are.equal(1, #inc.files)
        assert.are.equal("client/src/view.tsx", inc.files[1].path)

        -- 无效/不存在的基准 SHA → 自动安全回退全量模式
        local fallback = ReviewGitSource.read_commit_from_bare_repo(bare, sha2, {
            base_commit_sha = string.rep("f", 40),
        })
        assert.are.equal("full", fallback.review_mode)
        assert.is_nil(fallback.base_commit_sha)
        assert.are.equal(6, #fallback.files)
    end)

    it("专属 @ai_reviewer 仅在 Agent 配置暴露、强校验 reg_key、防并发重入，Gitea 故障返回可重试错误", function()
        local reg_key = string.rep("9", 64)
        local registered = {}
        local scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "common_root" then return "../../common/" end
                    return nil
                end,
                error = function() end,
            },
            ["skynet.cluster"] = {
                register = function(name) registered[name] = true end,
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            ["etc.cfg"] = {
                application = { key = reg_key },
            },
            log = { info = function() end, failure = function() end },
            ["ai_reviewer"] = false,
            ["agent.ai_review"] = false,
        })
        finally(function() scope:restore() end)

        local platform_cfg = require("platform.config")
        assert.is_nil(platform_cfg.app_cluster().exposed[".ai_reviewer"])

        local agent_defaults = dofile("etc/cfg/common.lua")
        assert.is_true(agent_defaults.cluster.exposed[".ai_reviewer"].commands.run_ai_review)

        local AiReviewer = require("ai_reviewer")
        assert.is_true(AiReviewer.commands.run_ai_review)

        local fail_git = true
        local svc = AiReviewer:new({
            expected_key = reg_key,
            templates = {},
            collect_fn = function()
                if fail_git then
                    error("从 Gitea 拉取待审源码失败（请稍后重试）", 0)
                end
                return {
                    review_mode = "incremental",
                    base_commit_sha = string.rep("1", 40),
                    diff_summary = "增量对比 11111111..22222222：变更 1 个文件（+0 / ~1 / -0）",
                    diff_text = "@@ -1 +1 @@\n-a\n+b",
                    files = { { path = "client/src/view.tsx", line_count = 1, content = "L1: b" } },
                    skipped_file_count = 0,
                    skipped_files = {},
                }
            end,
            review_fn = function(eff)
                return {
                    status = "completed",
                    verdict = "pass",
                    summary = "增量自检通过",
                    reviewer_model = "fake-m",
                    image_id = eff.image_id,
                    commit_sha = eff.commit_sha,
                    review_mode = eff.review_mode,
                    base_commit_sha = eff.base_commit_sha,
                    diff_summary = eff.diff_summary,
                }, nil
            end,
        })
        svc:init()
        assert.is_true(registered.ai_reviewer)

        -- 伪造 reg_key 被拒
        local bad_auth = svc:run_ai_review({}, string.rep("0", 64), { app_id = "notes" })
        assert.is_false(bad_auth.ok)
        assert.matches("凭据", bad_auth.error)

        -- Gitea 临时不可用 → 返回可重试错误，绝不产出 pass 报告，且清理 running 状态
        local gitea_down = svc:run_ai_review({}, reg_key, {
            app_id = "notes",
            commit_sha = string.rep("2", 40),
            image_id = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("3", 64),
        })
        assert.is_false(gitea_down.ok)
        assert.is_true(gitea_down.retryable)
        assert.is_nil(gitea_down.report)
        assert.is_nil(svc.running.notes)

        -- 同应用重入拦截
        svc.running.notes = true
        local busy_res = svc:run_ai_review({}, reg_key, { app_id = "notes" })
        assert.is_false(busy_res.ok)
        assert.is_true(busy_res.busy)
        svc.running.notes = nil

        -- Gitea 恢复后可重试通过
        fail_git = false
        local ok_res = svc:run_ai_review({}, reg_key, {
            app_id = "notes",
            commit_sha = string.rep("2", 40),
            image_id = "gitea.local:3000/skynet-apps/notes@sha256:" .. string.rep("3", 64),
        })
        assert.is_true(ok_res.ok)
        assert.are.equal("pass", ok_res.report.verdict)
        assert.are.equal("incremental", ok_res.report.review_mode)
    end)
end)
