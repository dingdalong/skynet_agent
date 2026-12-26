local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local process_runner = require("helper.process_runner")
local filesystem = require("agent_filesystem")
local AppGitSync = require("agent.app_git_sync")
local ReviewGitSource = require("agent.review_git_source")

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
        os.remove(path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            remove_tree(path .. "/" .. item)
        end
    end
    lfs.rmdir(path)
end

local function write_file(path, content)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then ensure_dir(parent) end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:flush())
end

local function git(cwd, args)
    local ok, out, err = process_runner.exec_binary("/usr/bin/git", args, {
        cwd = cwd,
        env = {
            GIT_AUTHOR_NAME = "Dev",
            GIT_AUTHOR_EMAIL = "dev@skynet.local",
            GIT_COMMITTER_NAME = "Dev",
            GIT_COMMITTER_EMAIL = "dev@skynet.local",
            GIT_CONFIG_NOSYSTEM = "1",
            GIT_CONFIG_GLOBAL = "/dev/null",
        },
        timeout_ms = 30000,
    })
    assert(ok, "git " .. table.concat(args, " ") .. " failed: " .. tostring(err) .. " " .. tostring(out))
    return (out:gsub("%s+$", ""))
end

describe("Agent 裸仓 git bundle 同步与直读 Gitea 源码（app_git_sync & review_git_source）", function()
    local root
    before_each(function()
        root = assert(mkdtemp("/tmp/agent-git-sync-spec-XXXXXX"))
    end)
    after_each(function()
        remove_tree(root)
    end)

    it("push_bundle_from_workspace 拦截软链 bundle、超限 bundle 与非 main 引用，且正常 bundle 经真实 git-sandbox 解包验证", function()
        local proj = root .. "/proj"
        local outside = root .. "/outside"
        ensure_dir(proj .. "/.skynet-tasks")
        ensure_dir(outside)
        local target_secret = outside .. "/victim.txt"
        write_file(target_secret, "DO_NOT_OVERWRITE")

        -- 1. 预置指向外部文件的软链接 bundle -> agent_filesystem.open_read (O_NOFOLLOW) 直接拦截
        assert(lfs.link(target_secret, proj .. "/.skynet-tasks/evil.bundle", true))
        assert.error_matches(function()
            AppGitSync.push_bundle_from_workspace(proj, ".skynet-tasks/evil.bundle", {
                repo_url = "http://127.0.0.1:1/skynet-apps/demo.git",
                git_username = "bot",
                git_token = "tok",
            })
        end, "读取工作区 git bundle 失败")
        assert.are.equal("DO_NOT_OVERWRITE", assert(io.open(target_secret, "rb")):read("a"))
        os.remove(proj .. "/.skynet-tasks/evil.bundle")

        -- 2. 超出 max_bundle_bytes 上限直接拒绝
        write_file(proj .. "/.skynet-tasks/big.bundle", string.rep("x", 2048))
        assert.error_matches(function()
            AppGitSync.push_bundle_from_workspace(proj, ".skynet-tasks/big.bundle", {
                repo_url = "http://127.0.0.1:1/skynet-apps/demo.git",
                git_username = "bot",
                git_token = "tok",
            }, { max_bundle_bytes = 512 })
        end, "超过 512 MiB")

        -- 3. 含非 main 分支引用的 bundle 在 git-sandbox 解包后被强拒（绝不推送其他分支）
        local work = root .. "/work-feature"
        ensure_dir(work)
        git(work, { "init", "-b", "feature" })
        write_file(work .. "/README.md", "hi\n")
        git(work, { "add", "." })
        git(work, { "commit", "-m", "feat" })
        git(work, { "bundle", "create", proj .. "/.skynet-tasks/feat.bundle", "refs/heads/feature" })

        assert.error_matches(function()
            AppGitSync.push_bundle_from_workspace(proj, ".skynet-tasks/feat.bundle", {
                repo_url = "http://127.0.0.1:1/skynet-apps/demo.git",
                git_username = "bot",
                git_token = "tok",
            })
        end, "仅允许推送受保护主分支 main")

        -- 4. 合法 main bundle 在 protocol.file.allow=never 下经真实 git-sandbox verify + unbundle 通过，并推进到 push 阶段
        local main_work = root .. "/work-main"
        ensure_dir(main_work)
        git(main_work, { "init", "-b", "main" })
        write_file(main_work .. "/README.md", "main commit\n")
        git(main_work, { "add", "." })
        git(main_work, { "commit", "-m", "init" })
        git(main_work, { "bundle", "create", proj .. "/.skynet-tasks/main.bundle", "refs/heads/main" })
        -- 指向本机不可达端口验证：说明已越过 verify + unbundle + update-ref 阶段到达远端 push 阶段
        assert.error_matches(function()
            AppGitSync.push_bundle_from_workspace(proj, ".skynet-tasks/main.bundle", {
                repo_url = "http://127.0.0.1:1/skynet-apps/demo.git",
                git_username = "bot",
                git_token = "tok",
            })
        end, "推送 main 分支到 Gitea 失败")

        -- 5. commit_file (O_NOFOLLOW + create_only) 阻止向预先埋设的软链接目标写入（clone 软链攻击防护）
        assert(lfs.link(target_secret, proj .. "/.skynet-tasks/planted.bundle", true))
        local stage_file = root .. "/stage.bundle"
        write_file(stage_file, "NEW_BUNDLE_BYTES")
        local ok_commit = filesystem.commit_file(stage_file, proj, ".skynet-tasks", "planted.bundle",
            { create_only = true })
        assert.is_falsy(ok_commit)
        assert.are.equal("DO_NOT_OVERWRITE", assert(io.open(target_secret, "rb")):read("a"))
    end)

    it("review_git_source.read_commit_from_bare_repo 经真实 git-sandbox 按共享白名单读原始 blob（忽略 tsconfig/protocol.json/tests/图片）",
        function()
            local work = root .. "/review-work"
            ensure_dir(work)
            git(work, { "init", "-b", "main" })
            write_file(work .. "/server/deploy.json", '{"schemaVersion":1,"main":{"schema":"demo/schema.proto"}}\n')
            write_file(work .. "/server/VERSION", "0.1.0\n")
            write_file(work .. "/server/proto/demo/schema.proto", 'syntax = "proto3";\n')
            write_file(work .. "/server/src/service/demo/init.lua", "local x = 1\nreturn x\n")
            write_file(work .. "/server/tests/unit/demo_spec.lua", "return true\n")
            write_file(work .. "/client/manifest.json", '{"id":"demo"}\n')
            write_file(work .. "/client/index.html", "<html></html>\n")
            write_file(work .. "/client/src/runtime.ts", "export default {}\n")
            write_file(work .. "/client/src/view.tsx", "export const A = 1\n")
            write_file(work .. "/client/tsconfig.json", '{"ignored":true}\n')
            write_file(work .. "/client/src/protocol.json", '{"ignored":true}\n')
            write_file(work .. "/client/store/icon.png", "\137PNG\r\n\26\nfake")
            git(work, { "add", "." })
            git(work, { "commit", "-m", "fullstack" })
            local sha = git(work, { "rev-parse", "HEAD" })

            local res = ReviewGitSource.read_commit_from_bare_repo(work .. "/.git", sha)
            assert.are.equal(0, res.skipped_file_count)
            local paths = {}
            for _, f in ipairs(res.files) do
                paths[#paths + 1] = f.path
            end
            assert.same({
                "server/deploy.json",
                "server/VERSION",
                "client/manifest.json",
                "server/proto/demo/schema.proto",
                "server/src/service/demo/init.lua",
                "client/index.html",
                "client/src/runtime.ts",
                "client/src/view.tsx",
            }, paths)
            assert.are.equal("L1: local x = 1\nL2: return x", res.files[5].content)

            -- ls_tree_max_bytes 经 max_bytes=limit+1 生效：超限直接拒绝，绝不静默截断文件树
            assert.error_matches(function()
                ReviewGitSource.read_commit_from_bare_repo(work .. "/.git", sha, {
                    ls_tree_max_bytes = 32,
                })
            end, "文件树输出超出大小上限")

            -- 增量 diff --name-status 超出 name_status_max_bytes 时安全回退全量审查（绝不漏检文件）
            write_file(work .. "/server/src/service/demo/init.lua", "local x = 2\nreturn x\n")
            git(work, { "add", "." })
            git(work, { "commit", "-m", "v2" })
            local sha2 = git(work, { "rev-parse", "HEAD" })
            local fallback_res = ReviewGitSource.read_commit_from_bare_repo(work .. "/.git", sha2, {
                base_commit_sha = sha,
                name_status_max_bytes = 8,
            })
            assert.are.equal("full", fallback_res.review_mode)
            assert.are.equal(8, #fallback_res.files)

            -- Gitea 不可达时 collect 抛出可重试错误，绝不静默返回空文件或 pass
            assert.error_matches(function()
                ReviewGitSource.collect({
                    repo_url = "http://127.0.0.1:1/skynet-apps/demo.git",
                    git_username = "bot",
                    git_token = "tok",
                    commit_sha = sha,
                })
            end, "从 Gitea 拉取待审源码失败")
        end)

    it("app_repo(pull) 在写入 .skynet-tasks bundle 前校验工作区干净，未配置 .gitignore 的仓库仍可正常拉取", function()
        local Scope = require("testkit.modules")
        local proj = root .. "/no-gitignore-pull"
        ensure_dir(proj)
        git(proj, { "init", "-b", "main" })
        write_file(proj .. "/README.md", "v1\n")
        git(proj, { "add", "README.md" })
        git(proj, { "commit", "-m", "v1" })
        local sha1 = git(proj, { "rev-parse", "HEAD" })

        local upstream = root .. "/upstream-pull.git"
        git(root, { "clone", "--bare", proj, upstream })
        local work2 = root .. "/work2-pull"
        git(root, { "clone", upstream, work2 })
        write_file(work2 .. "/README.md", "v2\n")
        git(work2, { "add", "README.md" })
        git(work2, { "commit", "-m", "v2" })
        git(work2, { "push", "origin", "main" })
        local sha2 = git(work2, { "rev-parse", "HEAD" })

        local scope = Scope.new({
            ["agent.tools.app_release_client"] = {
                get_app_repo = function()
                    return {
                        ok = true,
                        repo_url = upstream,
                        git_username = "bot",
                        git_token = "tok",
                    }
                end,
            },
            ["agent.tools.buildin.app_repo"] = false,
        })
        finally(function() scope:restore() end)

        local AppRepo = require("agent.tools.buildin.app_repo")
        local fetch_calls = 0
        local fake_git_sync = {
            fetch_bundle_to_workspace = function(_, project_root, tasks_rel_dir, bundle_filename)
                fetch_calls = fetch_calls + 1
                local stage_bundle = root .. "/fetched-" .. tostring(fetch_calls) .. ".bundle"
                git(upstream, { "bundle", "create", stage_bundle, "refs/heads/main" })
                assert(filesystem.commit_file(stage_bundle, project_root, tasks_rel_dir, bundle_filename,
                    { create_only = true }))
                return { empty = false, commit_sha = sha2 }
            end,
        }
        local runtime = {
            config = { workspace_root = root, timeout_ms = 30000 },
            binding = { directory = "no-gitignore-pull" },
            skynet_override = false,
            git_sync = fake_git_sync,
            actor = function() return { user_id = "u1", username = "alice" } end,
            release_client = function()
                return {
                    get_app_repo = function()
                        return {
                            ok = true,
                            repo_url = "http://gitea.local:3000/skynet-apps/demo.git",
                            git_username = "bot",
                            git_token = "tok",
                        }
                    end,
                }
            end,
            project_result = function() return { cwd = proj } end,
            run_argv = function(_, argv, cwd)
                local runner = require("helper.process_runner")
                local bin = argv[1]
                if bin == "git" then
                    bin = "/usr/bin/git"
                elseif bin == "sh" then
                    bin = "/bin/sh"
                end
                local ok, out, err = runner.exec_binary(bin, { table.unpack(argv, 2) }, {
                    cwd = cwd,
                    env = {
                        PATH = "/usr/local/bin:/usr/bin:/bin",
                        GIT_CONFIG_NOSYSTEM = "1",
                        GIT_CONFIG_GLOBAL = "/dev/null",
                    },
                    skynet = false,
                    timeout_ms = 15000,
                })
                return { exit_code = ok and 0 or 1, output = out or "", error = err or "" }
            end,
        }
        local record = {}
        local res = AppRepo.execute(
            { args = { action = "pull", app_id = "demo" }, app_dir = "." },
            runtime,
            {},
            record
        )
        assert.is_true(res.ok, tostring(res.error))
        assert.are.equal(1, fetch_calls)
        assert.are.equal(sha2, res.commit_sha)
        assert.are.not_equal(sha1, sha2)
        assert.are.equal("v2\n", assert(io.open(proj .. "/README.md", "rb")):read("a"))

        -- 存在真实未提交文件时必须在拉取 bundle 前直接拦截
        write_file(proj .. "/dirty.txt", "dirty\n")
        local dirty_record = {}
        local dirty_res = AppRepo.execute(
            { args = { action = "pull", app_id = "demo" }, app_dir = "." },
            runtime,
            {},
            dirty_record
        )
        assert.is_false(dirty_res.ok)
        assert.matches("存在未提交改动", tostring(dirty_res.error))
        assert.are.equal(1, fetch_calls)
    end)
end)
