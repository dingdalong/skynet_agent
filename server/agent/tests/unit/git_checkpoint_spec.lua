local luassert = require("luassert")
local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local process_runner = require("helper.process_runner")
local Workspace = require("agent.workspace")
local Scope = require("testkit.modules")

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
        local diff = GitCheckpoint.file_diff(proj, repo, "app.lua", "", opts)
        luassert.is_true(diff.ok)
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
        local http_scope = Scope.new({
            skynet = { now = function() return 100 end },
            log = { info = function() end, failure = function() end },
            ["etc.cfg"] = { agent = { tools = { workspace_root = tmp_root } } },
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
                query = "project_id=proj-1&path=alpha.js",
            })
            luassert.are.equal(200, res_diff.status)
            local body_diff = cjson.decode(res_diff.body)
            luassert.are.equal("alpha.js", body_diff.path)
            luassert.is_truthy(body_diff.unified_diff:find("+export const v = 2;", 1, true))
        end)
        http_scope:restore()
        assert(ok_test, err)
    end)
end)
