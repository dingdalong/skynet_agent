local luassert = require("luassert")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local process_runner = require("helper.process_runner")
local Workspace = require("agent.workspace")
local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")

local function rm_rf(path)
    local info = lfs.symlinkattributes(path)
    if not info then return end
    if info.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                rm_rf(path .. "/" .. name)
            end
        end
        assert(lfs.rmdir(path))
    else
        assert(os.remove(path))
    end
end

local function write_text(path, content)
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then Workspace.mkdir(parent) end
    filesystem.atomic_write(path, content, false)
end

local function read_text(path)
    return filesystem.read_file(path, 1024 * 1024)
end

describe("任务 3.2：Landlock 影子 Git 检查点、Diff 汇总与一键回滚", function()
    local scope
    local GitCheckpoint
    local tmp_root
    local opts

    before_each(function()
        scope = Scope.new({
            log = { info = function() end, failure = function() end, warn = function() end, error = function() end },
            ["skynet.queue"] = TestConfig.queue(),
            ["skynet.crypt"] = TestConfig.crypt("gc"),
            ["agent.git_checkpoint"] = false,
        })
        GitCheckpoint = require("agent.git_checkpoint")
        tmp_root = os.tmpname()
        os.remove(tmp_root)
        Workspace.mkdir(tmp_root)
        tmp_root = assert(filesystem.realpath(tmp_root))
        opts = { skynet = false }
    end)

    after_each(function()
        if tmp_root then
            rm_rf(tmp_root)
            tmp_root = nil
        end
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    it("非 Git 与已有 Git 项目均正常生成快照、规范 Diff 与一键回滚，且零污染用户自身 .git", function()
        local key = string.rep("a", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        -- 在项目内初始化用户自己的真实 .git 仓库并提交一笔记录
        local ok_init = process_runner.exec_binary("/usr/bin/git", { "init", "-q" }, { cwd = proj })
        luassert.is_true(ok_init)
        write_text(proj .. "/app.lua", "local x = 1\nreturn x\n")
        write_text(proj .. "/old.txt", "keep me\n")
        local git_env = {
            GIT_AUTHOR_NAME = "User",
            GIT_AUTHOR_EMAIL = "u@example.com",
            GIT_COMMITTER_NAME = "User",
            GIT_COMMITTER_EMAIL = "u@example.com",
        }
        luassert.is_true((process_runner.exec_binary("/usr/bin/git", { "add", "app.lua", "old.txt" },
            { cwd = proj, env = git_env })))
        luassert.is_true((process_runner.exec_binary("/usr/bin/git", { "commit", "-q", "-m", "user init" },
            { cwd = proj, env = git_env })))
        local _, user_head_before = process_runner.exec_binary("/usr/bin/git", { "rev-parse", "HEAD" }, { cwd = proj })

        -- 拍摄检查点 1（自动成为 baseline）
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-aaaa1111", opts)
        luassert.are.equal("cp-1000000000001-aaaa1111", cp1.checkpoint_id)

        -- 模拟 Agent 修改、新增、删除文件
        write_text(proj .. "/app.lua", "local x = 2\nlocal y = 3\nreturn x + y\n")
        write_text(proj .. "/added.lua", "return true\n")
        assert(os.remove(proj .. "/old.txt"))

        -- 核对改动汇总
        local changes = GitCheckpoint.list_changes(proj, repo, "", opts)
        luassert.is_true(changes.has_baseline)
        luassert.are.equal(3, #changes.files)
        luassert.is_true(changes.total_additions > 0)
        luassert.is_true(changes.total_deletions > 0)

        -- 核对单文件 Unified Diff 格式（严格 @@ -a,b +c,d @@ 无文件头，便于 PatchDiff.tsx 直接渲染）
        local diff = GitCheckpoint.file_diff(proj, repo, "app.lua", "", { skynet = false, tree_id = changes.tree_id })
        luassert.is_true(diff.ok)
        luassert.are.equal("baseline", diff.base_checkpoint_id)
        luassert.are.equal(changes.tree_id, diff.tree_id)
        luassert.are.equal("update", diff.operation)
        luassert.is_false(diff.binary)
        luassert.is_truthy(diff.unified_diff:match("^@@ %-%d+,%d+ %+%d+,%d+ @@"))
        luassert.is_truthy(diff.unified_diff:find("-local x = 1", 1, true))
        luassert.is_truthy(diff.unified_diff:find("+local x = 2", 1, true))

        -- 一键回滚到 cp1
        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb.ok)
        luassert.are.equal(2, rb.restored_count)
        luassert.are.equal(1, rb.deleted_count)
        luassert.is_truthy(rb.backup_checkpoint_id and rb.backup_checkpoint_id ~= "")
        luassert.are.equal("local x = 1\nreturn x\n", read_text(proj .. "/app.lua"))
        luassert.are.equal("keep me\n", read_text(proj .. "/old.txt"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/added.lua"))

        -- 用户自身 .git 提交历史与状态零污染
        local _, user_head_after = process_runner.exec_binary("/usr/bin/git", { "rev-parse", "HEAD" }, { cwd = proj })
        luassert.are.equal(user_head_before, user_head_after)
        local _, status_out = process_runner.exec_binary("/usr/bin/git", { "status", "--porcelain" }, { cwd = proj })
        luassert.are.equal("", status_out)

        -- 利用自动生成的回滚前备份快照实现二次撤回（恢复到回滚前状态）
        local undo = GitCheckpoint.rollback(proj, repo, rb.backup_checkpoint_id, opts)
        luassert.is_true(undo.ok)
        luassert.are.equal("local x = 2\nlocal y = 3\nreturn x + y\n", read_text(proj .. "/app.lua"))
        luassert.are.equal("return true\n", read_text(proj .. "/added.lua"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/old.txt"))

        -- 删除项目后外部影子仓库同步清理无残留
        Workspace.remove(tmp_root, "alice", key)
        luassert.is_nil(lfs.symlinkattributes(proj))
        luassert.is_nil(lfs.symlinkattributes(repo))
    end)

    it("Landlock 隔离专项：直读写他人目录必报 EACCES，且子目录被掉包为跨用户软链接后回滚绝不改他人文件", function()
        local key_a = string.rep("1", 32)
        local key_b = string.rep("2", 32)
        local proj_a = Workspace.create(tmp_root, "alice", key_a)
        local repo_a = Workspace.checkpoint_repo(tmp_root, "alice", key_a)
        local proj_b = Workspace.create(tmp_root, "bob", key_b)

        write_text(proj_b .. "/secret.txt", "bob-original-secret\n")
        write_text(proj_a .. "/sub/file.txt", "alice-v1\n")

        local cp1 = GitCheckpoint.create(proj_a, repo_a, "cp-1000000000010-1111aaaa", opts)

        -- 1. 在 git-sandbox 内直接读取其他用户的文件必须被内核拒绝（EACCES）
        local ok_read, _, err_read = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj_a, "--repo=" .. repo_a, "--", "cat", proj_b .. "/secret.txt" },
            { cwd = proj_a }
        )
        luassert.is_false(ok_read)
        luassert.is_truthy(err_read:lower():find("permission denied", 1, true))

        -- 1b. 在 git-sandbox 内直接写入其他用户的目录也必须被内核拒绝（EACCES）
        local ok_write, _, err_write = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj_a, "--repo=" .. repo_a, "--", "touch", proj_b .. "/pwned.txt" },
            { cwd = proj_a }
        )
        luassert.is_false(ok_write)
        luassert.is_truthy(err_write:lower():find("permission denied", 1, true))
        luassert.is_nil(lfs.symlinkattributes(proj_b .. "/pwned.txt"))

        -- 2. 模拟沙盒后台进程将 proj_a/sub 掉包成指向 bob 目录的软链接，随后执行回滚
        rm_rf(proj_a .. "/sub")
        assert(lfs.link(proj_b, proj_a .. "/sub", true))
        local rb = GitCheckpoint.rollback(proj_a, repo_a, cp1.checkpoint_id, opts)
        luassert.is_true(rb.ok)
        -- bob 的文件完全未受任何修改或删除
        luassert.are.equal("bob-original-secret\n", read_text(proj_b .. "/secret.txt"))
        luassert.is_nil(lfs.symlinkattributes(proj_b .. "/file.txt"))
        -- alice 自己的文件已正常恢复
        luassert.are.equal("alice-v1\n", read_text(proj_a .. "/sub/file.txt"))
    end)

    it("持久引用在 git gc --prune=now 后不丢失；超过保留上限自动清理最旧引用", function()
        local key = string.rep("b", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/main.lua", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-0001aaaa", opts)

        write_text(proj .. "/main.lua", "v2\n")
        -- 主动执行最激进的 git gc --prune=now，验证 refs/checkpoints/<id> 保护的树与对象完好无损
        local ok_gc = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "gc", "--prune=now", "--quiet" },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_gc)

        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb.ok)
        luassert.are.equal("v1\n", read_text(proj .. "/main.lua"))

        -- 连续创建超过 max_checkpoints 的检查点，最旧引用被淘汰
        local prune_opts = { skynet = false, max_checkpoints = 3, force_gc = true }
        for i = 2, 6 do
            write_text(proj .. "/main.lua", "v" .. i .. "\n")
            GitCheckpoint.create(proj, repo, string.format("cp-100000000000%d-000%daaaa", i, i), prune_opts)
        end
        local old_rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, prune_opts)
        luassert.is_false(old_rb.ok)
        luassert.is_truthy(old_rb.error:find("不存在或已过期", 1, true))
        write_text(proj .. "/main.lua", "v6-dirty\n")
        local latest_rb = GitCheckpoint.rollback(proj, repo, "cp-1000000000006-0006aaaa", prune_opts)
        luassert.is_true(latest_rb.ok)
    end)

    it("忽略文件、node_modules、附件目录、超限大文件与嵌套子仓库不进快照且回滚时绝不被误删", function()
        local key = string.rep("c", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        local small_limit_opts = { skynet = false, max_file_bytes = 512 }

        write_text(proj .. "/.gitignore", ".env\n*.cache\n")
        write_text(proj .. "/src.lua", "return 1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-cccc1111", small_limit_opts)

        -- 检查点之后修改受控文件，并新增五类明确排除的内容
        write_text(proj .. "/src.lua", "return 2\n")
        write_text(proj .. "/new-tracked.lua", "temp\n")
        write_text(proj .. "/.env", "SECRET=1\n")
        write_text(proj .. "/node_modules/pkg/index.js", "module.exports = 1;\n")
        write_text(proj .. "/.skynet-attachments/img-1.png", "pngbytes")
        write_text(proj .. "/.skynet-tasks/sess-1/sub-1-t1.md", "subagent report")
        write_text(proj .. "/big.bin", string.rep("X", 2048))
        Workspace.mkdir(proj .. "/nested/.git")
        write_text(proj .. "/nested/inside.lua", "nested-change\n")

        -- 改动汇总中只出现受控文件 src.lua 与 new-tracked.lua
        local changes = GitCheckpoint.list_changes(proj, repo, "", small_limit_opts)
        local seen = {}
        for _, f in ipairs(changes.files) do seen[f.path] = f.status end
        luassert.are.equal("modified", seen["src.lua"])
        luassert.are.equal("added", seen["new-tracked.lua"])
        luassert.is_nil(seen[".env"])
        luassert.is_nil(seen["node_modules/pkg/index.js"])
        luassert.is_nil(seen[".skynet-attachments/img-1.png"])
        luassert.is_nil(seen[".skynet-tasks/sess-1/sub-1-t1.md"])
        luassert.is_nil(seen["big.bin"])
        luassert.is_nil(seen["nested/inside.lua"])

        -- 回滚后受控文件恢复/移除，但排除内容（含 .skynet-tasks/）完好保留
        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, small_limit_opts)
        luassert.is_true(rb.ok)
        luassert.are.equal("return 1\n", read_text(proj .. "/src.lua"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/new-tracked.lua"))
        luassert.are.equal("SECRET=1\n", read_text(proj .. "/.env"))
        luassert.are.equal("module.exports = 1;\n", read_text(proj .. "/node_modules/pkg/index.js"))
        luassert.are.equal("pngbytes", read_text(proj .. "/.skynet-attachments/img-1.png"))
        luassert.are.equal("subagent report", read_text(proj .. "/.skynet-tasks/sess-1/sub-1-t1.md"))
        luassert.are.equal(2048, #read_text(proj .. "/big.bin"))
        luassert.are.equal("nested-change\n", read_text(proj .. "/nested/inside.lua"))
    end)

    it("FilesHttp GET /files/changes 与 /files/change-diff 正常读取配置并返回改动列表与单文件 Diff", function()
        local key = string.rep("c", 32)
        local proj = Workspace.create(tmp_root, "u1", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "u1", key)
        write_text(proj .. "/alpha.js", "export const v = 1;\n")
        GitCheckpoint.create(proj, repo, "cp-1700000000001-aaaa1111", { skynet = false })
        write_text(proj .. "/alpha.js", "export const v = 2;\n")

        local cjson = require("cjson")
        local posix_time = require("posix.time")
        local now_ticks = 100
        local http_scope = Scope.new({
            skynet = {
                now = function() return now_ticks end,
                sleep = function(ticks)
                    local n = ticks or 1
                    posix_time.nanosleep({ tv_sec = 0, tv_nsec = n * 10 * 1000000 })
                    now_ticks = now_ticks + n
                end,
            },
            log = { info = function() end, failure = function() end },
            ["etc.cfg"] = TestConfig.build({ agent = { tools = { workspace_root = tmp_root } } }),
            ["agent.files_http"] = false,
            ["agent.projects"] = {
                by_id = function(_, pid)
                    luassert.are.equal("proj-1", pid)
                    return proj, { id = "proj-1", storage_key = key }
                end,
            },
        })
        local ok_test, err = pcall(function()
            local FilesHttp = require("agent.files_http")
            local fake_service = {
                available = true,
                _run_locked = function(_, _, fn) return fn() end,
                _ensure_app = function() return { closed = false } end,
            }
            local identity = { user_id = "u1", username = "alice" }
            local res_list = FilesHttp.open(fake_service, {}, identity, "s1", {
                method = "GET",
                path = "/files/changes",
                query = "project_id=proj-1",
            })
            luassert.are.equal(200, res_list.status)
            local body_list = cjson.decode(res_list.body)
            luassert.is_true(body_list.has_baseline)
            luassert.are.equal(1, #body_list.files)
            luassert.are.equal("alpha.js", body_list.files[1].path)

            local res_diff = FilesHttp.open(fake_service, {}, identity, "s2", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js&tree_id=" .. body_list.tree_id,
            })
            luassert.are.equal(200, res_diff.status)
            local body_diff = cjson.decode(res_diff.body)
            luassert.are.equal("alpha.js", body_diff.path)
            luassert.are.equal("baseline", body_diff.base_checkpoint_id)
            luassert.are.equal(body_list.tree_id, body_diff.tree_id)
            luassert.is_truthy(body_diff.unified_diff:find("+export const v = 2;", 1, true))

            -- 缺 tree_id 或传非法 Git 修订表达式返回 400
            local bad_missing = FilesHttp.open(fake_service, {}, identity, "s3", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js",
            })
            luassert.are.equal(400, bad_missing.status)
            local bad_expr = FilesHttp.open(fake_service, {}, identity, "s4", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js&tree_id=HEAD",
            })
            luassert.are.equal(400, bad_expr.status)

            -- 有效 40 位 hex 但仓库中不存在的 tree_id 返回 409；不存在的 base 返回 404（优先于 409）
            local missing_base = FilesHttp.open(fake_service, {}, identity, "s5", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js&base=cp-1700000000099-deadbeef&tree_id="
                    .. string.rep("0", 40),
            })
            luassert.are.equal(404, missing_base.status)
            local missing_tree = FilesHttp.open(fake_service, {}, identity, "s6", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js&tree_id=" .. string.rep("f", 40),
            })
            luassert.are.equal(409, missing_tree.status)

            -- 跨用户隔离：另一用户按相同 project_id 访问必须返回 404（且不泄露 u1 的 tree_id）
            local other_identity = { user_id = "u2", username = "bob" }
            local orig_by_id = require("agent.projects").by_id
            require("agent.projects").by_id = function(app_arg, pid)
                if app_arg.user_id ~= "u1" then error("项目不存在") end
                return orig_by_id(app_arg, pid)
            end
            local iso_service = {
                available = true,
                _run_locked = function(_, _, fn) return fn() end,
                _ensure_app = function(_, _, ident) return { closed = false, user_id = ident.user_id } end,
            }
            local other_res = FilesHttp.open(iso_service, {}, other_identity, "s7", {
                method = "GET",
                path = "/files/change-diff",
                query = "project_id=proj-1&path=alpha.js&tree_id=" .. body_list.tree_id,
            })
            luassert.are.equal(404, other_res.status)
        end)
        http_scope:restore()
        assert(ok_test, err)
    end)

    it("强杀遗留 index.lock/HEAD.lock/packed-refs.lock 时建点仍成功，且淘汰旧检查点与 gc 恢复正常", function()
        local key = string.rep("d", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        local prune_opts = { skynet = false, max_checkpoints = 2, force_gc = true }

        write_text(proj .. "/a.txt", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-lock0001", prune_opts)
        write_text(proj .. "/a.txt", "v2\n")
        GitCheckpoint.create(proj, repo, "cp-1000000000002-lock0002", prune_opts)

        -- 模拟强杀在影子库遗留三类共享锁、baseline.lock 以及 tmp/ 下的旧文件与导出子目录
        pcall(os.remove, repo .. "/refs/checkpoints/baseline")
        write_text(repo .. "/index.lock", "stale-index-lock")
        write_text(repo .. "/HEAD.lock", "stale-head-lock")
        write_text(repo .. "/packed-refs.lock", "stale-packed-refs-lock")
        write_text(repo .. "/refs/checkpoints/baseline.lock", "stale-baseline-lock")
        write_text(repo .. "/tmp/snap.index.stale1", "stale-tmp-file")
        write_text(repo .. "/tmp/gi.stale1/sub/.gitignore", "*.log\n")

        write_text(proj .. "/a.txt", "v3\n")
        local cp3 = GitCheckpoint.create(proj, repo, "cp-1000000000003-lock0003", prune_opts)
        luassert.are.equal("cp-1000000000003-lock0003", cp3.checkpoint_id)
        luassert.is_nil(lfs.symlinkattributes(repo .. "/index.lock"))
        luassert.is_nil(lfs.symlinkattributes(repo .. "/HEAD.lock"))
        luassert.is_nil(lfs.symlinkattributes(repo .. "/packed-refs.lock"))
        luassert.is_nil(lfs.symlinkattributes(repo .. "/refs/checkpoints/baseline.lock"))
        luassert.is_nil(lfs.symlinkattributes(repo .. "/tmp/snap.index.stale1"))
        luassert.is_nil(lfs.symlinkattributes(repo .. "/tmp/gi.stale1"))
        -- 清理 baseline.lock 后，缺失的默认基线已成功补建（gc 后会被打包进 packed-refs，用默认基线 list_changes 验证）
        local base_diff = GitCheckpoint.list_changes(proj, repo, "", prune_opts)
        luassert.is_true(base_diff.has_baseline)
        -- 不再写入共享主索引文件
        luassert.is_nil(lfs.symlinkattributes(repo .. "/index"))
        -- 最旧检查点已被正常淘汰（说明 packed-refs.lock 未阻塞 prune 与 gc）
        local old_rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, prune_opts)
        luassert.is_false(old_rb.ok)
    end)

    it("存在不可读文件、不可读目录与有名管道 FIFO 时建点不阻塞且安全跳过", function()
        local unistd = require("posix.unistd")
        local stat = require("posix.sys.stat")
        local key = string.rep("e", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/ok.txt", "readable\n")
        write_text(proj .. "/secret_noperm.txt", "unreadable\n")
        Workspace.mkdir(proj .. "/noperm_dir")
        write_text(proj .. "/noperm_dir/inside.txt", "hidden\n")
        assert(stat.mkfifo(proj .. "/pipe.fifo", tonumber("600", 8)))
        assert(stat.chmod(proj .. "/secret_noperm.txt", 0))
        assert(stat.chmod(proj .. "/noperm_dir", 0))

        local ok_cp, cp = pcall(GitCheckpoint.create, proj, repo, "cp-1000000000001-perm0001", opts)
        -- 无论断言是否通过都必须恢复权限以便清理
        pcall(stat.chmod, proj .. "/secret_noperm.txt", tonumber("644", 8))
        pcall(stat.chmod, proj .. "/noperm_dir", tonumber("755", 8))

        luassert.is_true(ok_cp, tostring(cp))
        luassert.are.equal("cp-1000000000001-perm0001", cp.checkpoint_id)

        local ok_ls, listed = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "ls-tree", "-r", "--name-only",
                cp.tree },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_ls)
        luassert.is_truthy(listed:find("ok.txt", 1, true))
        luassert.is_nil(listed:find("pipe.fifo", 1, true))
        if unistd.getuid() ~= 0 then
            luassert.is_nil(listed:find("secret_noperm.txt", 1, true))
            luassert.is_nil(listed:find("noperm_dir/inside.txt", 1, true))
        end
    end)

    it("项目 .gitignore 含白名单取反时硬排除目录仍绝不被收录", function()
        local key = string.rep("f", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/.gitignore",
            "*\n!*/\n!node_modules/**\n!sub/node_modules/**\n!.skynet-attachments/**\n!.skynet-tasks/**\n!keep.txt\n")
        write_text(proj .. "/keep.txt", "keep\n")
        write_text(proj .. "/node_modules/pkg/a.js", "nm1\n")
        write_text(proj .. "/sub/node_modules/pkg/b.js", "nm2\n")
        write_text(proj .. "/.skynet-attachments/img.png", "png")
        write_text(proj .. "/.skynet-tasks/s1/r.md", "task")

        local cp = GitCheckpoint.create(proj, repo, "cp-1000000000001-hard0001", opts)
        local ok_ls, listed = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "ls-tree", "-r", "--name-only",
                cp.tree },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_ls)
        luassert.is_truthy(listed:find("keep.txt", 1, true))
        luassert.is_nil(listed:find("node_modules", 1, true))
        luassert.is_nil(listed:find(".skynet-attachments", 1, true))
        luassert.is_nil(listed:find(".skynet-tasks", 1, true))
    end)

    it("baseline 写失败仅记日志不阻断建点，后续优先用最早现存 cp-* 原子补建且不覆写已有 baseline", function()
        local key = string.rep("9", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        -- 1. 创建首次检查点 cp1 后，手工删除 baseline 模拟首次 baseline 写失败
        write_text(proj .. "/a.txt", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-base0001", opts)
        local ok_del = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "update-ref", "-d",
                "refs/checkpoints/baseline" },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_del)

        -- 2. 修改文件后建 cp2，应优先用最早现存的 cp1 补建 baseline，而不是用 cp2
        write_text(proj .. "/a.txt", "v2\n")
        local cp2 = GitCheckpoint.create(proj, repo, "cp-1000000000002-base0002", opts)
        luassert.are.not_equal(cp1.commit, cp2.commit)

        local ok_rev, base_hash = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "rev-parse",
                "refs/checkpoints/baseline" },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_rev)
        luassert.are.equal(cp1.commit, base_hash:match("^%s*([0-9a-f]+)%s*$"))

        -- 3. 再次建 cp3，已有 baseline 不被覆写
        write_text(proj .. "/a.txt", "v3\n")
        GitCheckpoint.create(proj, repo, "cp-1000000000003-base0003", opts)
        local ok_rev2, base_hash2 = process_runner.exec_binary(
            GitCheckpoint.GIT_SANDBOX_PATH,
            { "--project=" .. proj, "--repo=" .. repo, "--", "git", "--git-dir=" .. repo, "rev-parse",
                "refs/checkpoints/baseline" },
            { cwd = proj, env = { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", TMPDIR = repo .. "/tmp" } }
        )
        luassert.is_true(ok_rev2)
        luassert.are.equal(cp1.commit, base_hash2:match("^%s*([0-9a-f]+)%s*$"))
    end)

    it("快照超时返回 checkpoint_timeout 结构化错误，扫描清单达上限显式拒绝", function()
        local Run = require("agent.run")
        local key = string.rep("8", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        write_text(proj .. "/alpha_long_filename_1234567890.txt", "hello\n")

        -- 1. 扫描清单触顶 max_list_bytes 必须显式失败，返回 checkpoint_list_too_large 并给出准确目录提示
        write_text(proj .. "/.venv/lib/a.py", "a\n")
        write_text(proj .. "/.venv/lib/b.py", "b\n")
        write_text(proj .. "/.venv/lib/c.py", "c\n")
        local ok_trunc, err_trunc = pcall(GitCheckpoint.create, proj, repo, "cp-1000000000001-trun0001", {
            skynet = false,
            max_list_bytes = 32,
        })
        luassert.is_false(ok_trunc)
        luassert.is_true(Run.is_error(err_trunc))
        luassert.are.equal("checkpoint_list_too_large", err_trunc.code)
        luassert.is_truthy(tostring(err_trunc):find("截断", 1, true))
        luassert.is_truthy(tostring(err_trunc):find(".venv/", 1, true))
        luassert.is_truthy(tostring(err_trunc):find("将 .venv/ 加入 .gitignore", 1, true))

        -- 1a2. 嵌套依赖目录（server/.venv/）必须提示完整子路径 server/.venv/，绝不能误导用户忽略整个 server/ 源码目录
        local key_nested = string.rep("8", 31) .. "a"
        local proj_nested = Workspace.create(tmp_root, "alice", key_nested)
        local repo_nested = Workspace.checkpoint_repo(tmp_root, "alice", key_nested)
        write_text(proj_nested .. "/server/app.lua", "return 1\n")
        write_text(proj_nested .. "/server/.venv/lib/p1.py", "1\n")
        write_text(proj_nested .. "/server/.venv/lib/p2.py", "2\n")
        write_text(proj_nested .. "/server/.venv/lib/p3.py", "3\n")
        local ok_nt, err_nt = pcall(GitCheckpoint.create, proj_nested, repo_nested, "cp-1000000000001-ntrn0001", {
            skynet = false,
            max_list_bytes = 64,
        })
        luassert.is_false(ok_nt)
        luassert.is_true(Run.is_error(err_nt))
        luassert.are.equal("checkpoint_list_too_large", err_nt.code)
        luassert.is_truthy(tostring(err_nt):find("将 server/.venv/ 加入 .gitignore", 1, true))
        luassert.is_nil(tostring(err_nt):find("将 server 加入 .gitignore", 1, true))

        -- 1a3. 未知普通目录（server/custom_dump/）仅说明文件集中位置，绝不建议直接将其加入 .gitignore
        local key_unk = string.rep("8", 31) .. "b"
        local proj_unk = Workspace.create(tmp_root, "alice", key_unk)
        local repo_unk = Workspace.checkpoint_repo(tmp_root, "alice", key_unk)
        write_text(proj_unk .. "/server/custom_dump/f1.dat", "1\n")
        write_text(proj_unk .. "/server/custom_dump/f2.dat", "2\n")
        write_text(proj_unk .. "/server/custom_dump/f3.dat", "3\n")
        local ok_uk, err_uk = pcall(GitCheckpoint.create, proj_unk, repo_unk, "cp-1000000000001-ukrn0001", {
            skynet = false,
            max_list_bytes = 64,
        })
        luassert.is_false(ok_uk)
        luassert.is_true(Run.is_error(err_uk))
        luassert.are.equal("checkpoint_list_too_large", err_uk.code)
        luassert.is_truthy(tostring(err_uk):find("server/custom_dump/", 1, true))
        luassert.is_nil(tostring(err_uk):find("将 server/custom_dump/ 加入 .gitignore", 1, true))
        luassert.is_nil(tostring(err_uk):find("将 server 加入 .gitignore", 1, true))

        -- 1b. 磁盘空间不足返回 checkpoint_no_space 结构化错误与清理指引
        local nospace_scope = Scope.new({
            ["helper.process_runner"] = {
                exec_binary = function(_, argv)
                    for _, arg in ipairs(argv) do
                        if arg == "add" then
                            return false, "", "fatal: unable to write new index file: No space left on device", 128, false
                        end
                    end
                    return process_runner.exec_binary(GitCheckpoint.GIT_SANDBOX_PATH, argv, {
                        cwd = proj,
                        env = {
                            GIT_DIR = repo,
                            GIT_WORK_TREE = proj,
                            GIT_CONFIG_NOSYSTEM = "1",
                            GIT_CONFIG_GLOBAL = "/dev/null",
                            TMPDIR = repo .. "/tmp",
                            HOME = repo .. "/tmp",
                        },
                    })
                end,
            },
            ["agent.git_checkpoint"] = false,
            log = { info = function() end, failure = function() end },
        })
        local ok_ns, err_ns = pcall(function()
            local GC = require("agent.git_checkpoint")
            return GC.create(proj, repo, "cp-1000000000001-nosp0001", { skynet = false })
        end)
        nospace_scope:restore()
        luassert.is_false(ok_ns)
        luassert.is_true(Run.is_error(err_ns))
        luassert.are.equal("checkpoint_no_space", err_ns.code)
        luassert.is_truthy(tostring(err_ns):find("存储空间不足", 1, true))

        -- 2. 超时必须返回 checkpoint_timeout 结构化错误
        local timeout_scope = Scope.new({
            ["helper.process_runner"] = {
                exec_binary = function(_, argv)
                    for _, arg in ipairs(argv) do
                        if arg == "add" then
                            return false, "", "command timeout (30000ms): ", 124, true
                        end
                    end
                    return process_runner.exec_binary(GitCheckpoint.GIT_SANDBOX_PATH, argv, {
                        cwd = proj,
                        env = {
                            GIT_DIR = repo,
                            GIT_WORK_TREE = proj,
                            GIT_CONFIG_NOSYSTEM = "1",
                            GIT_CONFIG_GLOBAL = "/dev/null",
                            TMPDIR = repo .. "/tmp",
                            HOME = repo .. "/tmp",
                        },
                    })
                end,
            },
            ["agent.git_checkpoint"] = false,
            log = { info = function() end, failure = function() end },
        })
        local ok_to, err_to = pcall(function()
            local GC = require("agent.git_checkpoint")
            return GC.create(proj, repo, "cp-1000000000002-time0001", { skynet = false })
        end)
        timeout_scope:restore()
        luassert.is_false(ok_to)
        luassert.is_true(Run.is_error(err_to))
        luassert.are.equal("checkpoint_timeout", err_to.code)
        luassert.is_truthy(err_to.message:find("快照未完成，已保存部分进度，可直接重试", 1, true))
    end)

    it("根目录与多级子目录 .gitignore（含 app/[id]、BOM、尾斜杠 dist/ 与父子取反）在连续回滚与撤回中完整保护 .env", function()
        local key = string.rep("1", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/main.txt", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-ign00001", opts)

        -- 检查点之后新增根目录（带 UTF-8 BOM）和多级子目录 .gitignore（含 Next.js 方括号目录、尾斜杠 dist/、父子取反）
        write_text(proj .. "/.gitignore", "\239\187\191.env\r\n*.secret\r\n")
        write_text(proj .. "/.env", "ROOT_ENV=1\n")
        write_text(proj .. "/root.secret", "ROOT_SECRET=1\n")
        write_text(proj .. "/backend/.gitignore", "dist/\n.env\n!keep.secret\n")
        write_text(proj .. "/backend/.env", "BACKEND_ENV=2\n")
        write_text(proj .. "/backend/dist/bundle.js", "DIST_BUILD\n")
        write_text(proj .. "/backend/deep/dist/chunk.js", "DEEP_DIST\n")
        write_text(proj .. "/backend/keep.secret", "KEEP_TRACKED=1\n")
        write_text(proj .. "/app/[id]/.gitignore", ".env\n*.tmp\n")
        write_text(proj .. "/app/[id]/.env", "ROUTE_ENV=3\n")
        write_text(proj .. "/app/[id]/cache.tmp", "ROUTE_TMP=4\n")
        write_text(proj .. "/app/[id]/page.tsx", "export default 1;\n")
        write_text(proj .. "/main.txt", "v2\n")

        -- 1. 回滚到 cp1：.gitignore 文件被移除，但所有被忽略的 .env 与 dist 保留在磁盘上
        local rb1 = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb1.ok, tostring(rb1.error))
        luassert.are.equal("v1\n", read_text(proj .. "/main.txt"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/.gitignore"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/backend/.gitignore"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/app/[id]/.gitignore"))
        luassert.are.equal("ROOT_ENV=1\n", read_text(proj .. "/.env"))
        luassert.are.equal("ROOT_SECRET=1\n", read_text(proj .. "/root.secret"))
        luassert.are.equal("BACKEND_ENV=2\n", read_text(proj .. "/backend/.env"))
        luassert.are.equal("DIST_BUILD\n", read_text(proj .. "/backend/dist/bundle.js"))
        luassert.are.equal("DEEP_DIST\n", read_text(proj .. "/backend/deep/dist/chunk.js"))
        luassert.are.equal("ROUTE_ENV=3\n", read_text(proj .. "/app/[id]/.env"))
        luassert.are.equal("ROUTE_TMP=4\n", read_text(proj .. "/app/[id]/cache.tmp"))
        -- 被父子取反放行的 keep.secret 属受控新增，已随回滚清理
        luassert.is_nil(lfs.symlinkattributes(proj .. "/backend/keep.secret"))

        -- 2. 撤回回滚（回滚到 bak1）：目标树多级 .gitignore 经 checkout-index + --exclude-from 独立判定生效，.env 等绝不被误删
        local undo = GitCheckpoint.rollback(proj, repo, rb1.backup_checkpoint_id, opts)
        luassert.is_true(undo.ok, tostring(undo.error))
        luassert.are.equal("v2\n", read_text(proj .. "/main.txt"))
        luassert.are.equal("KEEP_TRACKED=1\n", read_text(proj .. "/backend/keep.secret"))
        luassert.are.equal("ROOT_ENV=1\n", read_text(proj .. "/.env"))
        luassert.are.equal("ROOT_SECRET=1\n", read_text(proj .. "/root.secret"))
        luassert.are.equal("BACKEND_ENV=2\n", read_text(proj .. "/backend/.env"))
        luassert.are.equal("DIST_BUILD\n", read_text(proj .. "/backend/dist/bundle.js"))
        luassert.are.equal("DEEP_DIST\n", read_text(proj .. "/backend/deep/dist/chunk.js"))
        luassert.are.equal("ROUTE_ENV=3\n", read_text(proj .. "/app/[id]/.env"))
        luassert.are.equal("ROUTE_TMP=4\n", read_text(proj .. "/app/[id]/cache.tmp"))

        -- 3. 再次回滚到 cp1：同样安全且所有忽略文件完好
        local rb2 = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb2.ok, tostring(rb2.error))
        luassert.are.equal("v1\n", read_text(proj .. "/main.txt"))
        luassert.are.equal("ROUTE_ENV=3\n", read_text(proj .. "/app/[id]/.env"))
        luassert.are.equal("BACKEND_ENV=2\n", read_text(proj .. "/backend/.env"))
    end)

    it(".gitattributes 写 * text=auto 时 CRLF 在快照、备份与回滚中逐字节不变", function()
        local key = string.rep("2", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/.gitattributes", "* text=auto\n*.txt eol=lf\n")
        write_text(proj .. "/win.txt", "line1\r\nline2\r\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-crlf0001", opts)

        write_text(proj .. "/win.txt", "changed1\r\nchanged2\r\n")
        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb.ok, tostring(rb.error))
        luassert.are.equal("line1\r\nline2\r\n", read_text(proj .. "/win.txt"))

        local undo = GitCheckpoint.rollback(proj, repo, rb.backup_checkpoint_id, opts)
        luassert.is_true(undo.ok, tostring(undo.error))
        luassert.are.equal("changed1\r\nchanged2\r\n", read_text(proj .. "/win.txt"))
    end)

    it("文件先受控后被加进 .gitignore：改动页不误报删除，回滚与撤回完整保留新旧内容", function()
        local key = string.rep("3", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/cfg.local", "v1-tracked\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-lign0001", opts)

        write_text(proj .. "/.gitignore", "cfg.local\n")
        write_text(proj .. "/cfg.local", "v2-later-ignored\n")

        local changes = GitCheckpoint.list_changes(proj, repo, cp1.checkpoint_id, opts)
        local status_by_path = {}
        for _, f in ipairs(changes.files) do status_by_path[f.path] = f.status end
        luassert.are.equal("modified", status_by_path["cfg.local"])

        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(rb.ok, tostring(rb.error))
        luassert.are.equal("v1-tracked\n", read_text(proj .. "/cfg.local"))

        local undo = GitCheckpoint.rollback(proj, repo, rb.backup_checkpoint_id, opts)
        luassert.is_true(undo.ok, tostring(undo.error))
        luassert.are.equal("v2-later-ignored\n", read_text(proj .. "/cfg.local"))
    end)

    it("目标已有大文件/超200文件嵌套仓库/嵌套新文件/FIFO/不可读目录均原样保留并列入 skipped_paths", function()
        local unistd = require("posix.unistd")
        local stat = require("posix.sys.stat")
        local key = string.rep("4", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        local small_opts = { skynet = false, max_file_bytes = 512 }

        -- 目标检查点状态：普通文件与普通目录（含 210 个文件用于验证分批 assume-unchanged）
        write_text(proj .. "/normal.txt", "normal-v1\n")
        write_text(proj .. "/data/db", "small-v1")
        write_text(proj .. "/pipe_target", "was-file-v1\n")
        write_text(proj .. "/locked_dir/inside.txt", "locked-v1\n")
        for i = 1, 210 do
            write_text(string.format("%s/subrepo/f_%03d.txt", proj, i), "orig-" .. i .. "\n")
        end
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-skip0001", small_opts)

        -- 演进为多种极端边界：
        -- 1. data/ 被忽略且 data/db 长大超过上限
        write_text(proj .. "/.gitignore", "data/\nsubrepo/\n")
        write_text(proj .. "/data/db", string.rep("B", 1024))
        -- 2. subrepo/ 变成嵌套子仓库且新建未跟踪文件（同时 subrepo/ 也被忽略）
        Workspace.mkdir(proj .. "/subrepo/.git")
        write_text(proj .. "/subrepo/f_001.txt", "subrepo-modified\n")
        write_text(proj .. "/subrepo/brand_new.txt", "subrepo-new-file\n")
        -- 3. pipe_target 被替换成有名管道 FIFO
        assert(os.remove(proj .. "/pipe_target"))
        assert(stat.mkfifo(proj .. "/pipe_target", tonumber("600", 8)))
        -- 4. locked_dir 设为 chmod 000（UID 65532 下不可读目录）
        assert(stat.chmod(proj .. "/locked_dir", 0))
        -- 5. 普通受控文件改动
        write_text(proj .. "/normal.txt", "normal-v2\n")

        local ok_prev, prev = pcall(GitCheckpoint.list_changes, proj, repo, cp1.checkpoint_id, small_opts)
        local ok_rb, rb = pcall(GitCheckpoint.rollback, proj, repo, cp1.checkpoint_id, small_opts)
        pcall(stat.chmod, proj .. "/locked_dir", tonumber("755", 8))

        luassert.is_true(ok_prev, tostring(prev))
        luassert.is_true(ok_rb, tostring(rb))
        luassert.is_true(rb.ok, tostring(rb.error))

        -- 普通文件已还原
        luassert.are.equal("normal-v1\n", read_text(proj .. "/normal.txt"))
        -- 大文件、嵌套仓库旧文件与新文件、FIFO、不可读目录内文件均原样保留
        luassert.are.equal(1024, #read_text(proj .. "/data/db"))
        luassert.are.equal("subrepo-modified\n", read_text(proj .. "/subrepo/f_001.txt"))
        luassert.are.equal("subrepo-new-file\n", read_text(proj .. "/subrepo/brand_new.txt"))
        luassert.are.equal("named pipe", lfs.symlinkattributes(proj .. "/pipe_target", "mode"))
        luassert.are.equal("locked-v1\n", read_text(proj .. "/locked_dir/inside.txt"))

        -- skipped_paths 合并嵌套仓库为根目录 1 条，并包含大文件与 FIFO（非 root 下另含 locked_dir/）
        local skipped_map = {}
        local subrepo_entries = 0
        for _, entry in ipairs(prev.skipped_paths or {}) do
            skipped_map[entry.path] = entry.reason
            if entry.path:find("subrepo", 1, true) then
                subrepo_entries = subrepo_entries + 1
            end
        end
        luassert.are.equal(1, subrepo_entries)
        luassert.are.equal("nested_repo", skipped_map["subrepo/"])
        luassert.are.equal("too_large", skipped_map["data/db"])
        luassert.are.equal("special_file", skipped_map["pipe_target"])
        if unistd.getuid() ~= 0 then
            luassert.are.equal("unreadable", skipped_map["locked_dir/"])
        end
    end)

    it("文件目录互换含未受控内容与被忽略软链父目录均拒绝，逐字节不变且不新增垃圾备份引用", function()
        local key = string.rep("5", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local other = Workspace.create(tmp_root, "bob", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/target_file", "orig-file\n")
        write_text(proj .. "/sub/a.txt", "orig-sub\n")
        write_text(other .. "/outside.txt", "bob-data\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-conf0001", opts)

        -- 1. 文件换为目录且内含忽略文件 -> 拒绝
        assert(os.remove(proj .. "/target_file"))
        write_text(proj .. "/target_file/secret.env", "KEEP_ME\n")
        write_text(proj .. "/.gitignore", "*.env\n")
        local rb1 = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_false(rb1.ok)
        luassert.are.equal("KEEP_ME\n", read_text(proj .. "/target_file/secret.env"))

        -- 2. 目录换为被忽略的软链接 -> 拒绝且外部目录不受影响
        rm_rf(proj .. "/target_file")
        write_text(proj .. "/target_file", "orig-file\n")
        rm_rf(proj .. "/sub")
        assert(lfs.link(other, proj .. "/sub", true))
        write_text(proj .. "/.gitignore", "sub\n")
        local rb2 = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_false(rb2.ok)
        luassert.are.equal("link", lfs.symlinkattributes(proj .. "/sub", "mode"))
        luassert.are.equal("bob-data\n", read_text(other .. "/outside.txt"))
        luassert.is_nil(lfs.symlinkattributes(other .. "/a.txt"))
    end)

    it("501 个新增文件与重命名、空格/换行路径统计精确，且 expected_tree_id 不匹配时不产生垃圾备份", function()
        local key = string.rep("6", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/old_name.txt", "same-content-for-rename-detection\nline2\nline3\n")
        write_text(proj .. "/keep.txt", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, "cp-1000000000001-stat0001", opts)

        -- 新增 501 个文件（含空格、尾随空格、换行）+ 重命名 1 个文件
        for i = 1, 498 do
            write_text(string.format("%s/add_%03d.txt", proj, i), "x\n")
        end
        write_text(proj .. "/space name.txt", "sp\n")
        write_text(proj .. "/trailing .txt", "tr\n")
        write_text(proj .. "/new\nline.txt", "nl\n")
        assert(os.rename(proj .. "/old_name.txt", proj .. "/new_name.txt"))

        local prev = GitCheckpoint.list_changes(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_true(prev.truncated)
        luassert.are.equal(500, #prev.files)
        -- 501 个新增 + 1 个重命名（计 1 还原 + 1 移除） => restored=1, deleted=502
        luassert.are.equal(1, prev.restored_count)
        luassert.are.equal(502, prev.deleted_count)
        luassert.is_truthy(prev.tree_id and prev.tree_id:match("^[0-9a-f]+$") and #prev.tree_id == 40)

        -- expected_tree_id 不匹配必须拒绝且不新增 bak-* 引用
        local stale_rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, {
            skynet = false,
            expected_tree_id = string.rep("0", 40),
        })
        luassert.is_false(stale_rb.ok)
        luassert.is_true(stale_rb.stale)
        local after_stale = GitCheckpoint.list_changes(proj, repo, cp1.checkpoint_id, opts)
        luassert.are.equal(1, #after_stale.checkpoints)

        -- 携带正确 expected_tree_id 回滚成功，计数与预览一致
        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, {
            skynet = false,
            expected_tree_id = prev.tree_id,
        })
        luassert.is_true(rb.ok, tostring(rb.error))
        luassert.are.equal(1, rb.restored_count)
        luassert.are.equal(502, rb.deleted_count)
        luassert.are.equal("same-content-for-rename-detection\nline2\nline3\n", read_text(proj .. "/old_name.txt"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/new_name.txt"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/new\nline.txt"))

        -- 无改动再次回滚直接拒绝且不新增多余备份
        local no_chg = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, opts)
        luassert.is_false(no_chg.ok)
        luassert.is_true(no_chg.no_changes)
    end)

    it("GitCheckpoint.remove_repo 持锁安全删除影子库，后续查询返回不存在且绝不复活僵尸目录", function()
        local key = string.rep("7", 31) .. "a"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        write_text(proj .. "/a.txt", "v1\n")
        GitCheckpoint.create(proj, repo, "cp-1000000000001-rm000001", opts)
        luassert.are.equal("directory", lfs.symlinkattributes(repo, "mode"))

        GitCheckpoint.remove_repo(repo)
        luassert.is_nil(lfs.symlinkattributes(repo))

        -- 查询已删除的影子库不得重建目录
        local list_res = GitCheckpoint.list_changes(proj, repo, "", opts)
        luassert.is_false(list_res.has_baseline)
        luassert.is_nil(lfs.symlinkattributes(repo))

        local diff_res = GitCheckpoint.file_diff(proj, repo, "a.txt", "", {
            skynet = false,
            tree_id = string.rep("a", 40),
        })
        luassert.is_false(diff_res.ok)
        luassert.is_true(diff_res.not_found)
        luassert.is_nil(lfs.symlinkattributes(repo))
    end)

    it("任务 4.2：汇总后展开 10 文件仅建树 1 次，支持双端并存不互顶、GC 后 409、字面特殊路径、重命名、二进制与超 128 KiB 截断", function()
        local key = string.rep("9", 31) .. "c"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        for i = 1, 10 do
            write_text(proj .. string.format("/f%02d.lua", i), string.format("return %d\n", i))
        end
        write_text(proj .. "/old_mod.lua",
            "local a = 1\nlocal b = 2\nlocal c = 3\nlocal d = 4\nlocal e = 5\nreturn a+b+c+d+e\n")
        write_text(proj .. "/literal*.txt", "star-v1\n")
        write_text(proj .. "/:!a.txt", "bang-v1\n")
        write_text(proj .. "/other.txt", "other-v1\n")
        write_text(proj .. "/img.bin", "\0\1\2\3old")
        write_text(proj .. "/big.txt", "header\n")

        GitCheckpoint.create(proj, repo, "cp-1700000000001-t4200001", opts)

        for i = 1, 10 do
            write_text(proj .. string.format("/f%02d.lua", i), string.format("return %d\n", i + 100))
        end
        assert(os.remove(proj .. "/old_mod.lua"))
        write_text(proj .. "/new_mod.lua",
            "local a = 1\nlocal b = 2\nlocal c = 30\nlocal d = 4\nlocal e = 5\nreturn a+b+c+d+e\n")
        write_text(proj .. "/literal*.txt", "star-v2\n")
        write_text(proj .. "/:!a.txt", "bang-v2\n")
        write_text(proj .. "/other.txt", "other-v2\n")
        write_text(proj .. "/img.bin", "\0\4\5\6new")
        local big_lines = { "header" }
        for i = 1, 5000 do
            big_lines[#big_lines + 1] = string.format("line-%05d-%s", i, string.rep("x", 32))
        end
        write_text(proj .. "/big.txt", table.concat(big_lines, "\n") .. "\n")

        -- 统计 1 次汇总 + 10 次展开的 write-tree 次数：严格等于 1
        local write_tree_count = 0
        local orig_exec = process_runner.exec_binary
        process_runner.exec_binary = function(bin, argv, exec_opts)
            if type(argv) == "table" then
                for _, arg in ipairs(argv) do
                    if arg == "write-tree" then
                        write_tree_count = write_tree_count + 1
                        break
                    end
                end
            end
            return orig_exec(bin, argv, exec_opts)
        end
        local ok_cnt, err_cnt = pcall(function()
            local view1 = GitCheckpoint.list_changes(proj, repo, "", opts)
            luassert.is_true(view1.has_baseline)
            luassert.is_truthy(view1.tree_id and #view1.tree_id == 40)
            for i = 1, 10 do
                local d = GitCheckpoint.file_diff(proj, repo, string.format("f%02d.lua", i), "", {
                    skynet = false,
                    tree_id = view1.tree_id,
                })
                luassert.is_true(d.ok)
                luassert.are.equal(view1.tree_id, d.tree_id)
                luassert.is_truthy(d.unified_diff:find(string.format("+return %d", i + 100), 1, true))
            end
            luassert.are.equal(1, write_tree_count)

            -- 修改磁盘文件并模拟设备 B 刷新汇总得到 view2：设备 A 的 view1.tree_id 仍保持旧内容不被顶掉，view2 返回最新内容
            write_text(proj .. "/f01.lua", "return 999\n")
            local view2 = GitCheckpoint.list_changes(proj, repo, "", opts)
            luassert.are_not.equal(view1.tree_id, view2.tree_id)
            local d_view1 = GitCheckpoint.file_diff(proj, repo, "f01.lua", "",
                { skynet = false, tree_id = view1.tree_id })
            local d_view2 = GitCheckpoint.file_diff(proj, repo, "f01.lua", "",
                { skynet = false, tree_id = view2.tree_id })
            luassert.is_true(d_view1.ok)
            luassert.is_truthy(d_view1.unified_diff:find("+return 101", 1, true))
            luassert.is_nil(d_view1.unified_diff:find("+return 999", 1, true))
            luassert.is_true(d_view2.ok)
            luassert.is_truthy(d_view2.unified_diff:find("+return 999", 1, true))

            -- 重命名文件带 old_path：按 -M 生成精准行级变更（不失真为全文件新增）
            local d_ren = GitCheckpoint.file_diff(proj, repo, "new_mod.lua", "", {
                skynet = false,
                tree_id = view1.tree_id,
                old_path = "old_mod.lua",
            })
            luassert.is_true(d_ren.ok)
            luassert.are.equal("update", d_ren.operation)
            luassert.are.equal(1, d_ren.additions)
            luassert.are.equal(1, d_ren.deletions)
            luassert.is_truthy(d_ren.unified_diff:find("-local c = 3", 1, true))
            luassert.is_truthy(d_ren.unified_diff:find("+local c = 30", 1, true))

            -- 含通配符 * 与 pathspec 魔法前缀 :!a 的字面路径严格隔离，不匹配 other.txt
            local d_star = GitCheckpoint.file_diff(proj, repo, "literal*.txt", "", {
                skynet = false,
                tree_id = view1.tree_id,
            })
            luassert.is_true(d_star.ok)
            luassert.is_truthy(d_star.unified_diff:find("+star-v2", 1, true))
            luassert.is_nil(d_star.unified_diff:find("other-v2", 1, true))

            local d_bang = GitCheckpoint.file_diff(proj, repo, ":!a.txt", "", {
                skynet = false,
                tree_id = view1.tree_id,
            })
            luassert.is_true(d_bang.ok)
            luassert.is_truthy(d_bang.unified_diff:find("+bang-v2", 1, true))
            luassert.is_nil(d_bang.unified_diff:find("other-v2", 1, true))

            -- 二进制文件与超 128 KiB 大 diff 截断
            local d_bin = GitCheckpoint.file_diff(proj, repo, "img.bin", "", {
                skynet = false,
                tree_id = view1.tree_id,
            })
            luassert.is_true(d_bin.ok)
            luassert.is_true(d_bin.binary)

            local d_big = GitCheckpoint.file_diff(proj, repo, "big.txt", "", {
                skynet = false,
                tree_id = view1.tree_id,
            })
            luassert.is_true(d_big.ok)
            luassert.is_true(d_big.truncated)

            -- 主动执行 git gc --prune=now 回收悬空树后，旧 tree_id 返回 conflict (409)
            local ok_gc = orig_exec("/usr/bin/git", { "--git-dir=" .. repo, "gc", "--prune=now", "--quiet" },
                { cwd = proj })
            luassert.is_true(ok_gc)
            local after_gc = GitCheckpoint.file_diff(proj, repo, "f01.lua", "", {
                skynet = false,
                tree_id = view1.tree_id,
            })
            luassert.is_false(after_gc.ok)
            luassert.is_true(after_gc.conflict)
        end)
        process_runner.exec_binary = orig_exec
        assert(ok_cnt, err_cnt)
    end)

    it("任务 3.1：缺少 skynet.queue、skynet.crypt 或默认路径缺少有效 skynet 时显式失败", function()
        local key = string.rep("8", 31) .. "b"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        write_text(proj .. "/a.txt", "v1\n")

        -- 1. 缺少 skynet.queue 时不得无锁继续
        local no_q_scope = Scope.new({
            ["skynet.queue"] = {},
            ["skynet.crypt"] = TestConfig.crypt("nq"),
            ["agent.git_checkpoint"] = false,
        })
        local ok1, err1 = pcall(function()
            local GC = require("agent.git_checkpoint")
            luassert.has_error(function()
                GC.create(proj, repo, "cp-1000000000001-noq00001", opts)
            end)
        end)
        no_q_scope:restore()
        assert(ok1, err1)

        -- 2. 未显式传 opts.skynet = false 且缺少有效 skynet.now/sleep 时不得静默退化
        local no_sky_scope = Scope.new({
            skynet = {},
            ["skynet.queue"] = TestConfig.queue(),
            ["skynet.crypt"] = TestConfig.crypt("ns"),
            ["agent.git_checkpoint"] = false,
        })
        local ok2, err2 = pcall(function()
            local GC = require("agent.git_checkpoint")
            luassert.has_error(function()
                GC.create(proj, repo, "cp-1000000000001-nosky001")
            end)
        end)
        no_sky_scope:restore()
        assert(ok2, err2)

        -- 3. 缺少 skynet.crypt 时 generate_id 显式失败
        local no_crypt_scope = Scope.new({
            ["skynet.queue"] = TestConfig.queue(),
            ["skynet.crypt"] = {},
            ["agent.git_checkpoint"] = false,
        })
        local ok3, err3 = pcall(function()
            local GC = require("agent.git_checkpoint")
            luassert.has_error(function()
                GC.generate_id("cp")
            end)
        end)
        no_crypt_scope:restore()
        assert(ok3, err3)
    end)

    it("使用独立状态模块保存 repo_locks 与 GC 计数，对 agent.git_checkpoint 执行真实 hotfix.reload 不拆锁", function()
        local key = string.rep("e", 32)
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        write_text(proj .. "/a.txt", "v1\n")

        local held_locks = {}
        local lock_calls = 0
        local hf_scope = Scope.new({
            skynet = {
                error = function() end,
                pack = table.pack,
                ret = function() end,
            },
            ["skynet.debug"] = {
                reg_debugcmd = function() end,
            },
            ["skynet.queue"] = function()
                local lock = function(fn, ...)
                    lock_calls = lock_calls + 1
                    return fn(...)
                end
                held_locks[#held_locks + 1] = lock
                return lock
            end,
            ["skynet.crypt"] = TestConfig.crypt("hf"),
            hotfix = false,
            ["agent.git_checkpoint"] = false,
            ["agent.git_checkpoint_state"] = false,
        })
        local ok, err = pcall(function()
            local GC = require("agent.git_checkpoint")
            local state = require("agent.git_checkpoint_state")
            GC.create(proj, repo, "cp-1000000000001-hf000001", opts)
            luassert.are.equal(1, #held_locks)
            local lock_before = held_locks[1]
            luassert.are.equal(lock_before, state.repo_locks[repo])
            local create_before = GC.create

            local hotfix = require("hotfix")
            local reloaded, rerr, report = hotfix.reload({ "agent.git_checkpoint" }, { skip_cache_clear = true })
            luassert.is_true(reloaded, tostring(rerr))
            luassert.are.same({ "agent.git_checkpoint" }, report.updated)
            luassert.are.equal(lock_before, state.repo_locks[repo])
            luassert.are_not.equal(create_before, GC.create)

            -- 热修后继续创建检查点沿用同一把仓库锁，不发生拆锁
            local cp2 = GC.create(proj, repo, "cp-1000000000002-hf000002", opts)
            luassert.are.equal("cp-1000000000002-hf000002", cp2.checkpoint_id)
            luassert.are.equal(1, #held_locks)
            luassert.are.equal(2, lock_calls)
            luassert.are.equal(lock_before, state.repo_locks[repo])
        end)
        hf_scope:restore()
        assert(ok, err)
    end)

    it("根目录 ! 取反规则与目标子目录 .gitignore 冲突时，回滚与撤回回滚均保留 .env 不误删", function()
        local key = string.rep("f", 31) .. "1"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)

        write_text(proj .. "/.gitignore", "*.env\n!backend/.env\n")
        write_text(proj .. "/backend/app.lua", "return 'v1'\n")
        local cp_a = GitCheckpoint.create(proj, repo, "cp-1000000000001-neg00001", opts)

        -- 检查点 A 之后新增 backend/.gitignore 忽略 .env，并创建 backend/.env
        write_text(proj .. "/backend/.gitignore", ".env\n")
        write_text(proj .. "/backend/.env", "DB_PASS=topsecret\n")
        write_text(proj .. "/backend/app.lua", "return 'v2'\n")

        -- 1. 回滚到检查点 A：backend/.gitignore 被移除，backend/.env 完整保留
        local rb_a = GitCheckpoint.rollback(proj, repo, cp_a.checkpoint_id, opts)
        luassert.is_true(rb_a.ok)
        luassert.are.equal("return 'v1'\n", read_text(proj .. "/backend/app.lua"))
        luassert.is_nil(lfs.symlinkattributes(proj .. "/backend/.gitignore"))
        luassert.are.equal("DB_PASS=topsecret\n", read_text(proj .. "/backend/.env"))

        -- 2. 撤回回滚（回滚到备份 B）：目标 B 里的 backend/.gitignore 不得被工作区 !backend/.env 覆盖，.env 绝不误删
        local rb_b = GitCheckpoint.rollback(proj, repo, rb_a.backup_checkpoint_id, opts)
        luassert.is_true(rb_b.ok)
        luassert.are.equal(0, rb_b.deleted_count)
        luassert.are.equal("return 'v2'\n", read_text(proj .. "/backend/app.lua"))
        luassert.are.equal(".env\n", read_text(proj .. "/backend/.gitignore"))
        luassert.are.equal("DB_PASS=topsecret\n", read_text(proj .. "/backend/.env"))
    end)

    it("同秒达到检查点数量上限时，回滚刚生成的 bak-* 备份不会被字典序提前淘汰", function()
        local key = string.rep("f", 31) .. "2"
        local proj = Workspace.create(tmp_root, "alice", key)
        local repo = Workspace.checkpoint_repo(tmp_root, "alice", key)
        local same_sec_ms = os.time() * 1000
        local prune_opts = { skynet = false, max_checkpoints = 3 }

        write_text(proj .. "/x.txt", "v1\n")
        local cp1 = GitCheckpoint.create(proj, repo, string.format("cp-%d-00000001", same_sec_ms), prune_opts)
        write_text(proj .. "/x.txt", "v2\n")
        GitCheckpoint.create(proj, repo, string.format("cp-%d-00000002", same_sec_ms), prune_opts)
        write_text(proj .. "/x.txt", "v3\n")
        GitCheckpoint.create(proj, repo, string.format("cp-%d-00000003", same_sec_ms), prune_opts)
        write_text(proj .. "/x.txt", "v4\n")

        -- 此时同秒已满 3 个 cp-*；回滚到 cp1 会生成同秒 bak-*（字典序排在 cp-* 之前），不得被本次淘汰误删
        local rb = GitCheckpoint.rollback(proj, repo, cp1.checkpoint_id, prune_opts)
        luassert.is_true(rb.ok)
        luassert.are.equal("v1\n", read_text(proj .. "/x.txt"))

        -- 用刚返回的 backup_checkpoint_id 撤回回滚必须成功恢复到 v4
        local undo = GitCheckpoint.rollback(proj, repo, rb.backup_checkpoint_id, prune_opts)
        luassert.is_true(undo.ok)
        luassert.are.equal("v4\n", read_text(proj .. "/x.txt"))
    end)
end)
