local lfs = require("lfs")
local unistd = require("posix.unistd")
local filesystem = require("agent_filesystem")
local process_runner = require("helper.process_runner")
local Workspace = require("agent.workspace")
local Run = require("agent.run")
local log = require("log")

local GitCheckpoint = {
    MAX_CHECKPOINTS = 50,
    MAX_TRACKED_FILE_BYTES = 10 * 1024 * 1024,
    MAX_DIFF_BYTES = 128 * 1024,
    MAX_LIST_BYTES = 16 * 1024 * 1024,
    MAX_CHANGED_FILES = 500,
    DEFAULT_TIMEOUT_MS = 30000,
    GIT_SANDBOX_PATH = "/usr/local/libexec/git-sandbox",
}

local ZERO_OID = string.rep("0", 40)

local HARD_EXCLUDE_PATHSPECS = {
    ":(exclude,glob).git",
    ":(exclude,glob).git/**",
    ":(exclude,glob)**/.git",
    ":(exclude,glob)**/.git/**",
    ":(exclude,glob).skynet-attachments",
    ":(exclude,glob).skynet-attachments/**",
    ":(exclude,glob)**/.skynet-attachments",
    ":(exclude,glob)**/.skynet-attachments/**",
    ":(exclude,glob).skynet-tasks",
    ":(exclude,glob).skynet-tasks/**",
    ":(exclude,glob)**/.skynet-tasks",
    ":(exclude,glob)**/.skynet-tasks/**",
    ":(exclude,glob)node_modules",
    ":(exclude,glob)node_modules/**",
    ":(exclude,glob)**/node_modules",
    ":(exclude,glob)**/node_modules/**",
}

local HARD_EXCLUDE_CHECK_PATHSPECS = {
    ":(glob).git",
    ":(glob).git/**",
    ":(glob)**/.git",
    ":(glob)**/.git/**",
    ":(glob).skynet-attachments",
    ":(glob).skynet-attachments/**",
    ":(glob)**/.skynet-attachments",
    ":(glob)**/.skynet-attachments/**",
    ":(glob).skynet-tasks",
    ":(glob).skynet-tasks/**",
    ":(glob)**/.skynet-tasks",
    ":(glob)**/.skynet-tasks/**",
    ":(glob)node_modules",
    ":(glob)node_modules/**",
    ":(glob)**/node_modules",
    ":(glob)**/node_modules/**",
}

local FILE_GUARD_MT = {
    __close = function(guard)
        local path = guard.path
        if type(path) == "string" and path ~= "" then
            pcall(os.remove, path)
            if guard.remove_lock then
                pcall(os.remove, path .. ".lock")
            end
        end
    end,
}

---@param path string
---@param remove_lock boolean?
---@return table
local function file_guard(path, remove_lock)
    return setmetatable({ path = path, remove_lock = remove_lock == true }, FILE_GUARD_MT)
end

---清理强杀遗留在影子库中的共享锁文件（须在 repo_lock 内调用）。
---@param repo_dir string
local function cleanup_stale_locks(repo_dir)
    pcall(os.remove, repo_dir .. "/index.lock")
    pcall(os.remove, repo_dir .. "/HEAD.lock")
    pcall(os.remove, repo_dir .. "/packed-refs.lock")
end

---@param abs_path string
---@return boolean
local function is_readable_file(abs_path)
    return unistd.access(abs_path, "r") == 0
end

---@param abs_path string
---@return boolean
local function is_accessible_dir(abs_path)
    return unistd.access(abs_path, "rx") == 0
end

local repo_locks = setmetatable({}, { __mode = "v" })
local prune_gc_counters = {}
local id_sequence = 0

---@param repo_dir string
---@param fn fun(): ...
---@return ...
local function with_repo_lock(repo_dir, fn)
    local ok_q, queue_mod = pcall(require, "skynet.queue")
    if ok_q and type(queue_mod) == "function" then
        local lock = repo_locks[repo_dir]
        if not lock then
            lock = queue_mod()
            repo_locks[repo_dir] = lock
        end
        return lock(fn)
    end
    return fn()
end

---@return table?
local function resolve_skynet(opts)
    if type(opts) == "table" and opts.skynet ~= nil then
        return opts.skynet or nil
    end
    local ok, mod = pcall(require, "skynet")
    if ok and type(mod) == "table" and type(mod.now) == "function" and type(mod.sleep) == "function" then
        return mod
    end
    return nil
end

---@param checkpoint_id any
---@return boolean
function GitCheckpoint.valid_id(checkpoint_id)
    return type(checkpoint_id) == "string"
        and #checkpoint_id >= 1
        and #checkpoint_id <= 64
        and checkpoint_id:match("^[%w_-]+$") ~= nil
end

---@param prefix string?
---@return string
function GitCheckpoint.generate_id(prefix)
    id_sequence = id_sequence + 1
    local suffix
    local ok_crypt, crypt = pcall(require, "skynet.crypt")
    if ok_crypt and type(crypt) == "table" and type(crypt.randomkey) == "function" then
        suffix = crypt.hexencode(crypt.randomkey()):sub(1, 8)
    else
        suffix = string.format("%04x%04x", math.random(0, 65535), id_sequence % 65536)
    end
    local tag = type(prefix) == "string" and prefix ~= "" and prefix or "cp"
    return string.format("%s-%013d-%s", tag, os.time() * 1000, suffix)
end

---@param project_root string
---@param rel_path string
---@param dir_cache table<string, boolean>
---@return boolean
local function has_excluded_ancestor(project_root, rel_path, dir_cache)
    local parent = rel_path:match("^(.*)/[^/]+$")
    if not parent or parent == "" then
        return false
    end
    local cached = dir_cache[parent]
    if cached ~= nil then
        return cached
    end
    if has_excluded_ancestor(project_root, parent, dir_cache) then
        dir_cache[parent] = true
        return true
    end
    local abs_dir = project_root .. "/" .. parent
    local attr = lfs.symlinkattributes(abs_dir)
    if not attr or attr.mode ~= "directory" or not is_accessible_dir(abs_dir)
        or lfs.symlinkattributes(abs_dir .. "/.git") ~= nil then
        dir_cache[parent] = true
        return true
    end
    dir_cache[parent] = false
    return false
end

---@param raw string
---@return string[]
local function split_nul_paths(raw)
    if raw == "" then return {} end
    assert(raw:sub(-1) == "\0", "Git NUL 路径输出不完整，已拒绝")
    local items = {}
    local pos, len = 1, #raw
    while pos <= len do
        local nul = raw:find("\0", pos, true)
        assert(nul, "Git NUL 路径输出不完整，已拒绝")
        local entry = raw:sub(pos, nul - 1)
        if entry ~= "" then
            items[#items + 1] = entry
        end
        pos = nul + 1
    end
    return items
end

---@param ok boolean
---@param timed_out boolean?
---@param context string
---@param detail string?
local function check_git_ok(ok, timed_out, context, detail)
    if ok then return end
    if timed_out then
        error(Run.error("checkpoint_timeout", "快照未完成，已保存部分进度，可直接重试"), 0)
    end
    error(context .. ": " .. tostring(detail or ""), 0)
end

---@param project_root string
---@param repo_dir string
---@param git_args string[]
---@param opts table?
---@return boolean, string, string, integer
local function run_git(project_root, repo_dir, git_args, opts)
    opts = opts or {}
    local sandbox_bin = opts.git_sandbox or GitCheckpoint.GIT_SANDBOX_PATH
    assert(lfs.attributes(sandbox_bin, "mode") == "file", "缺少 git-sandbox 隔离执行器: " .. tostring(sandbox_bin))

    local tmp_dir = repo_dir .. "/tmp"
    Workspace.mkdir(tmp_dir)

    local argv = {
        "--project=" .. project_root,
        "--repo=" .. repo_dir,
        "--",
        "git",
        "-c", "core.autocrlf=false",
        "-c", "core.quotepath=false",
        "-c", "core.safecrlf=false",
        "-c", "gc.auto=0",
    }
    if opts.with_work_tree ~= false then
        argv[#argv + 1] = "-c"
        argv[#argv + 1] = "core.bare=false"
    end
    for i = 1, #git_args do
        argv[#argv + 1] = git_args[i]
    end

    local env = {
        GIT_DIR = repo_dir,
        GIT_WORK_TREE = opts.with_work_tree ~= false and project_root or false,
        GIT_INDEX_FILE = opts.index_file or false,
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
        TMPDIR = tmp_dir,
        HOME = tmp_dir,
        GIT_AUTHOR_NAME = "Skynet Checkpoint",
        GIT_AUTHOR_EMAIL = "checkpoint@skynet.local",
        GIT_AUTHOR_DATE = "1700000000 +0000",
        GIT_COMMITTER_NAME = "Skynet Checkpoint",
        GIT_COMMITTER_EMAIL = "checkpoint@skynet.local",
        GIT_COMMITTER_DATE = "1700000000 +0000",
        LC_ALL = "C.UTF-8",
        LANG = "C.UTF-8",
    }

    local max_bytes = opts.max_bytes or (2 * 1024 * 1024)
    local ok, stdout, stderr, code, timed_out = process_runner.exec_binary(sandbox_bin, argv, {
        cwd = project_root,
        env = env,
        timeout_ms = opts.timeout_ms or GitCheckpoint.DEFAULT_TIMEOUT_MS,
        max_bytes = max_bytes,
        skynet = resolve_skynet(opts),
        launcher = opts.launcher,
    })
    stdout = stdout or ""
    stderr = stderr or ""
    if ok and opts.check_truncation and #stdout >= max_bytes then
        return false, stdout, "Git 输出超过上限，已截断", code or -1, false
    end
    return ok, stdout, stderr, code or -1, timed_out == true
end

---@param project_root string
---@param repo_dir string
---@param opts table?
local function ensure_repo(project_root, repo_dir, opts)
    local attr = lfs.symlinkattributes(repo_dir)
    if attr then
        assert(attr.mode == "directory", "影子检查点路径不是目录")
    else
        Workspace.mkdir(repo_dir)
    end
    Workspace.mkdir(repo_dir .. "/tmp")
    if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
        local ok, _, stderr = run_git(project_root, repo_dir, { "init", "--bare", "--quiet" }, {
            with_work_tree = false,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
        assert(ok, "初始化影子 Git 仓库失败: " .. stderr)
    end
end

---@param project_root string
---@param repo_dir string
---@param ref string
---@param opts table?
---@return string?
local function resolve_ref(project_root, repo_dir, ref, opts)
    if not lfs.symlinkattributes(repo_dir .. "/HEAD") then return nil end
    local ok, stdout = run_git(project_root, repo_dir, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }, {
        with_work_tree = false,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    })
    if not ok then return nil end
    local hash = stdout:match("^%s*([0-9a-f]+)%s*$")
    return hash
end

---@param project_root string
---@param repo_dir string
---@param opts table?
---@return { id: string, commit: string, created_at: integer }[]
local function list_checkpoint_refs(project_root, repo_dir, opts)
    if not lfs.symlinkattributes(repo_dir .. "/HEAD") then return {} end
    local ok, stdout = run_git(
        project_root,
        repo_dir,
        { "for-each-ref", "--format=%(refname:short)\t%(objectname)", "refs/checkpoints/" },
        {
            with_work_tree = false,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        }
    )
    if not ok then return {} end
    local items = {}
    for line in stdout:gmatch("[^\n]+") do
        local short_ref, commit = line:match("^([^\t]+)\t([0-9a-f]+)$")
        if short_ref and commit then
            local id = short_ref:match("^checkpoints/(.+)$")
            if id and id ~= "baseline" then
                local ts = tonumber(id:match("^[^%-]+%-(%d+)%-")) or 0
                items[#items + 1] = { id = id, commit = commit, created_at = ts }
            end
        end
    end
    table.sort(items, function(a, b)
        if a.created_at ~= b.created_at then return a.created_at < b.created_at end
        return a.id < b.id
    end)
    return items
end

---@param project_root string
---@param repo_dir string
---@param index_file string?
---@param opts table?
---@return string[]
local function collect_untracked_excludes(project_root, repo_dir, index_file, opts)
    local max_file_bytes = (type(opts) == "table" and tonumber(opts.max_file_bytes))
        or GitCheckpoint.MAX_TRACKED_FILE_BYTES
    local max_list_bytes = (type(opts) == "table" and tonumber(opts.max_list_bytes))
        or GitCheckpoint.MAX_LIST_BYTES

    local ls_args = { "ls-files", "--others", "--exclude-standard", "-z", "--", "." }
    for i = 1, #HARD_EXCLUDE_PATHSPECS do
        ls_args[#ls_args + 1] = HARD_EXCLUDE_PATHSPECS[i]
    end
    local ok_ls, ls_out, ls_err, _, ls_timeout = run_git(project_root, repo_dir, ls_args, {
        index_file = index_file,
        max_bytes = max_list_bytes,
        check_truncation = true,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    })
    check_git_ok(ok_ls, ls_timeout, "扫描项目文件清单失败", ls_err)

    local excludes = {}
    local dir_cache = {}
    for _, rel in ipairs(split_nul_paths(ls_out)) do
        if has_excluded_ancestor(project_root, rel, dir_cache) then
            excludes[#excludes + 1] = rel
        else
            local abs_path = project_root .. "/" .. rel
            local attr = lfs.symlinkattributes(abs_path)
            if not attr then
                excludes[#excludes + 1] = rel
            elseif attr.mode == "file" then
                if (attr.size or 0) > max_file_bytes or not is_readable_file(abs_path) then
                    excludes[#excludes + 1] = rel
                end
            elseif attr.mode ~= "link" then
                -- FIFO、socket、设备节点等特殊文件类型按不受保护跳过，防止 git add 失败或阻塞。
                excludes[#excludes + 1] = rel
            end
        end
    end
    return excludes
end

---@param project_root string
---@param repo_dir string
---@param index_file string?
---@param opts table?
---@return string tree_hash
local function snapshot_worktree_to_tree(project_root, repo_dir, index_file, opts)
    local run_opts = {
        index_file = index_file,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    }
    if index_file then
        pcall(os.remove, index_file)
        pcall(os.remove, index_file .. ".lock")
    end
    local ok_empty, _, err_empty, _, to_empty = run_git(project_root, repo_dir, { "read-tree", "--empty" }, run_opts)
    check_git_ok(ok_empty, to_empty, "重置检查点索引失败", err_empty)

    local dynamic_excludes = collect_untracked_excludes(project_root, repo_dir, index_file, opts)
    local ps_items = { "." }
    for i = 1, #HARD_EXCLUDE_PATHSPECS do
        ps_items[#ps_items + 1] = HARD_EXCLUDE_PATHSPECS[i]
    end
    for i = 1, #dynamic_excludes do
        ps_items[#ps_items + 1] = ":(top,exclude,literal)" .. dynamic_excludes[i]
    end

    local ps_file = repo_dir .. "/tmp/pathspec." .. GitCheckpoint.generate_id("ps")
    local _ps_guard <close> = file_guard(ps_file, false)
    local _ = _ps_guard
    filesystem.atomic_write(ps_file, table.concat(ps_items, "\0") .. "\0", false)

    local ok_add, _, err_add, _, to_add = run_git(
        project_root,
        repo_dir,
        { "add", "-A", "--pathspec-from-file=" .. ps_file, "--pathspec-file-nul" },
        run_opts
    )
    check_git_ok(ok_add, to_add, "暂存项目工作区失败", err_add)

    -- 硬排除兜底校验：仅查硬排除目录，断言结果为空，不列出全仓文件。
    local check_args = { "ls-files", "-s", "-z", "--" }
    for i = 1, #HARD_EXCLUDE_CHECK_PATHSPECS do
        check_args[#check_args + 1] = HARD_EXCLUDE_CHECK_PATHSPECS[i]
    end
    local ok_chk, chk_out, err_chk, _, to_chk = run_git(project_root, repo_dir, check_args, {
        index_file = index_file,
        max_bytes = 64 * 1024,
        check_truncation = true,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    })
    check_git_ok(ok_chk, to_chk, "校验检查点硬排除边界失败", err_chk)
    assert(chk_out == "", "检查点索引意外收录了受保护排除目录")

    local ok_tree, tree_out, err_tree, _, to_tree = run_git(project_root, repo_dir, { "write-tree" }, run_opts)
    check_git_ok(ok_tree, to_tree, "写入快照树对象失败", err_tree)
    local tree_hash = assert(tree_out:match("^%s*([0-9a-f]+)%s*$"), "无效的树对象哈希")
    return tree_hash
end

---@param project_root string
---@param repo_dir string
---@param opts table?
local function prune_old_checkpoints(project_root, repo_dir, opts)
    local max_keep = (type(opts) == "table" and tonumber(opts.max_checkpoints)) or GitCheckpoint.MAX_CHECKPOINTS
    local items = list_checkpoint_refs(project_root, repo_dir, opts)
    local excess = #items - max_keep
    if excess <= 0 then return end
    for i = 1, excess do
        run_git(project_root, repo_dir, { "update-ref", "-d", "refs/checkpoints/" .. items[i].id }, {
            with_work_tree = false,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
    end
    local count = (prune_gc_counters[repo_dir] or 0) + excess
    if count >= 10 or (type(opts) == "table" and opts.force_gc == true) then
        prune_gc_counters[repo_dir] = 0
        run_git(project_root, repo_dir, { "gc", "--prune=now", "--quiet" }, {
            with_work_tree = false,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
    else
        prune_gc_counters[repo_dir] = count
    end
end

---为当前项目创建持久化影子检查点（自动写入 refs/checkpoints/<id> 防 gc 回收，首次自动锚定 baseline）。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string?
---@param opts table?
---@return { checkpoint_id: string, commit: string, tree: string }
function GitCheckpoint.create(project_root, repo_dir, checkpoint_id, opts)
    assert(type(project_root) == "string" and project_root ~= "", "项目目录无效")
    assert(type(repo_dir) == "string" and repo_dir ~= "", "影子仓库路径无效")
    local cp_id = checkpoint_id or GitCheckpoint.generate_id("cp")
    assert(GitCheckpoint.valid_id(cp_id), "检查点标识无效")

    return with_repo_lock(repo_dir, function()
        ensure_repo(project_root, repo_dir, opts)
        cleanup_stale_locks(repo_dir)

        local temp_index = repo_dir .. "/tmp/snap.index." .. GitCheckpoint.generate_id("idx")
        local _idx_guard <close> = file_guard(temp_index, true)
        local _ = _idx_guard
        local tree_hash = snapshot_worktree_to_tree(project_root, repo_dir, temp_index, opts)

        local ok_commit, commit_out, err_commit, _, to_commit = run_git(
            project_root,
            repo_dir,
            { "commit-tree", tree_hash, "-m", "checkpoint " .. cp_id },
            {
                with_work_tree = false,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        check_git_ok(ok_commit, to_commit, "生成检查点提交对象失败", err_commit)
        local commit_hash = assert(commit_out:match("^%s*([0-9a-f]+)%s*$"), "无效的提交对象哈希")

        local ok_ref, _, err_ref, _, to_ref = run_git(
            project_root,
            repo_dir,
            { "update-ref", "refs/checkpoints/" .. cp_id, commit_hash },
            {
                with_work_tree = false,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        check_git_ok(ok_ref, to_ref, "写入持久检查点引用失败", err_ref)

        -- baseline 仅作改动页默认对比起点：写失败仅记日志不阻断本轮保护，缺失时优先取最早现存的 cp-* 原子补建。
        if not resolve_ref(project_root, repo_dir, "refs/checkpoints/baseline", opts) then
            local baseline_commit = commit_hash
            local ok_list, existing = pcall(list_checkpoint_refs, project_root, repo_dir, opts)
            if ok_list and type(existing) == "table" then
                for _, item in ipairs(existing) do
                    if item.id:sub(1, 3) == "cp-" and item.commit then
                        baseline_commit = item.commit
                        break
                    end
                end
            end
            local ok_base, _, base_err = run_git(
                project_root,
                repo_dir,
                { "update-ref", "refs/checkpoints/baseline", baseline_commit, ZERO_OID },
                {
                    with_work_tree = false,
                    timeout_ms = opts and opts.timeout_ms,
                    git_sandbox = opts and opts.git_sandbox,
                    skynet = opts and opts.skynet,
                    launcher = opts and opts.launcher,
                }
            )
            if not ok_base then
                log.failure("agent.git_checkpoint", "baseline cp=" .. cp_id, base_err)
            end
        end

        local ok_prune, prune_err = pcall(prune_old_checkpoints, project_root, repo_dir, opts)
        if not ok_prune then
            log.failure("agent.git_checkpoint", "prune cp=" .. cp_id, prune_err)
        end
        return { checkpoint_id = cp_id, commit = commit_hash, tree = tree_hash }
    end)
end

---解析 `git diff --name-status -z` 与 `--numstat -z` 输出，合并生成改动文件清单。
---@param name_status_raw string
---@param numstat_raw string
---@return table[], integer, integer, boolean
local function parse_changes(name_status_raw, numstat_raw)
    local stats_by_path = {}
    do
        local pos, len = 1, #numstat_raw
        while pos <= len do
            local nul = numstat_raw:find("\0", pos, true)
            if not nul then break end
            local entry = numstat_raw:sub(pos, nul - 1)
            pos = nul + 1
            local add_s, del_s, path = entry:match("^([^\t]+)\t([^\t]+)\t(.*)$")
            if add_s and del_s then
                if path == "" then
                    -- 重命名格式在 -z 下为 "add\tdel\t\0old\0new\0"
                    local old_end = numstat_raw:find("\0", pos, true)
                    local new_end = old_end and numstat_raw:find("\0", old_end + 1, true)
                    if old_end and new_end then
                        path = numstat_raw:sub(old_end + 1, new_end - 1)
                        pos = new_end + 1
                    end
                end
                if path ~= "" then
                    local binary = add_s == "-" or del_s == "-"
                    stats_by_path[path] = {
                        additions = binary and 0 or (tonumber(add_s) or 0),
                        deletions = binary and 0 or (tonumber(del_s) or 0),
                        binary = binary,
                    }
                end
            end
        end
    end

    local files = {}
    local total_add, total_del = 0, 0
    local truncated = false
    local pos, len = 1, #name_status_raw
    while pos <= len do
        local nul = name_status_raw:find("\0", pos, true)
        if not nul then break end
        local code = name_status_raw:sub(pos, nul - 1)
        pos = nul + 1
        local p1_end = name_status_raw:find("\0", pos, true)
        if not p1_end then break end
        local p1 = name_status_raw:sub(pos, p1_end - 1)
        pos = p1_end + 1

        local status, path, old_path
        local head = code:sub(1, 1)
        if head == "R" or head == "C" then
            local p2_end = name_status_raw:find("\0", pos, true)
            if not p2_end then break end
            old_path = p1
            path = name_status_raw:sub(pos, p2_end - 1)
            pos = p2_end + 1
            status = head == "R" and "renamed" or "added"
        elseif head == "A" then
            status, path = "added", p1
        elseif head == "D" then
            status, path = "deleted", p1
        else
            status, path = "modified", p1
        end

        local stat = stats_by_path[path] or { additions = 0, deletions = 0, binary = false }
        total_add = total_add + stat.additions
        total_del = total_del + stat.deletions
        if #files < GitCheckpoint.MAX_CHANGED_FILES then
            files[#files + 1] = {
                path = path,
                old_path = old_path,
                status = status,
                additions = stat.additions,
                deletions = stat.deletions,
                binary = stat.binary,
            }
        else
            truncated = true
        end
    end
    return files, total_add, total_del, truncated
end

---规范化 git unified diff 为不含文件头且带显式 `,count` 的 hunk 文本，直接复用客户端 PatchDiff.tsx。
---@param raw_diff string
---@return string unified_diff, boolean binary, integer additions, integer deletions, boolean truncated
local function format_unified_diff(raw_diff)
    if raw_diff == "" then
        return "", false, 0, 0, false
    end
    local binary = false
    local hunks = {}
    local in_hunk = false
    local additions, deletions = 0, 0
    local used_bytes = 0
    local truncated = false
    local limit = GitCheckpoint.MAX_DIFF_BYTES

    for line in (raw_diff .. "\n"):gmatch("(.-)\n") do
        if line:match("^Binary files ") or line == "GIT binary patch" then
            binary = true
            break
        end
        if line:sub(1, 3) == "@@ " then
            local a1, a2, b1, b2 = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
            if a1 and b1 then
                in_hunk = true
                local old_count = (a2 ~= nil and a2 ~= "") and a2 or "1"
                local new_count = (b2 ~= nil and b2 ~= "") and b2 or "1"
                local normalized = string.format("@@ -%s,%s +%s,%s @@", a1, old_count, b1, new_count)
                if used_bytes + #normalized + 1 > limit then
                    truncated = true
                    break
                end
                hunks[#hunks + 1] = normalized
                used_bytes = used_bytes + #normalized + 1
            else
                in_hunk = false
            end
        elseif in_hunk then
            local first = line:sub(1, 1)
            if first == "+" or first == "-" or first == " " or line == "\\ No newline at end of file" then
                if first == "+" then
                    additions = additions + 1
                elseif first == "-" then
                    deletions = deletions + 1
                end
                if used_bytes + #line + 1 > limit then
                    truncated = true
                    break
                end
                hunks[#hunks + 1] = line
                used_bytes = used_bytes + #line + 1
            else
                in_hunk = false
            end
        end
    end
    if binary then
        return "", true, 0, 0, false
    end
    if truncated then
        -- 丢弃被截断的不完整尾部 hunk，避免前端 presentAppliedPatch 校验 hunk 行数失败。
        while #hunks > 0 and hunks[#hunks]:sub(1, 3) ~= "@@ " do
            hunks[#hunks] = nil
        end
        if #hunks > 0 and hunks[#hunks]:sub(1, 3) == "@@ " then
            hunks[#hunks] = nil
        end
    end
    return table.concat(hunks, "\n"), false, additions, deletions, truncated
end

---@param project_root string
---@param repo_dir string
---@param base_id string?
---@param opts table?
---@return table
function GitCheckpoint.list_changes(project_root, repo_dir, base_id, opts)
    return with_repo_lock(repo_dir, function()
        if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return {
                has_baseline = false,
                base_checkpoint_id = "",
                checkpoints = {},
                files = {},
                total_additions = 0,
                total_deletions = 0,
                truncated = false,
            }
        end
        local checkpoints = list_checkpoint_refs(project_root, repo_dir, opts)
        local target_ref = "refs/checkpoints/baseline"
        local resolved_base_id = "baseline"
        if type(base_id) == "string" and base_id ~= "" and base_id ~= "baseline" then
            assert(GitCheckpoint.valid_id(base_id), "无效的检查点标识")
            target_ref = "refs/checkpoints/" .. base_id
            resolved_base_id = base_id
        end
        local base_commit = resolve_ref(project_root, repo_dir, target_ref, opts)
        if not base_commit then
            if type(base_id) == "string" and base_id ~= "" and base_id ~= "baseline" then
                return { ok = false, not_found = true, error = "目标检查点不存在或已过期" }
            end
            return {
                has_baseline = false,
                base_checkpoint_id = "",
                checkpoints = checkpoints,
                files = {},
                total_additions = 0,
                total_deletions = 0,
                truncated = false,
            }
        end

        local temp_index = repo_dir .. "/tmp/diff.index." .. GitCheckpoint.generate_id("idx")
        local ok_tree, current_tree = pcall(snapshot_worktree_to_tree, project_root, repo_dir, temp_index, opts)
        os.remove(temp_index)
        assert(ok_tree, current_tree)

        local ok_ns, ns_out, ns_err = run_git(
            project_root,
            repo_dir,
            { "diff", "--name-status", "-z", "-M", base_commit, current_tree },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_ns, "读取改动文件列表失败: " .. ns_err)

        local ok_st, st_out, st_err = run_git(
            project_root,
            repo_dir,
            { "diff", "--numstat", "-z", "-M", base_commit, current_tree },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_st, "统计改动行数失败: " .. st_err)

        local files, total_add, total_del, truncated = parse_changes(ns_out, st_out)
        local cp_list = {}
        for i = #checkpoints, math.max(1, #checkpoints - 19), -1 do
            cp_list[#cp_list + 1] = {
                id = checkpoints[i].id,
                created_at = checkpoints[i].created_at,
            }
        end
        return {
            has_baseline = true,
            base_checkpoint_id = resolved_base_id,
            checkpoints = cp_list,
            files = files,
            total_additions = total_add,
            total_deletions = total_del,
            truncated = truncated,
        }
    end)
end

---@param project_root string
---@param repo_dir string
---@param rel_path string
---@param base_id string?
---@param opts table?
---@return table
function GitCheckpoint.file_diff(project_root, repo_dir, rel_path, base_id, opts)
    assert(type(rel_path) == "string" and rel_path ~= "" and rel_path:sub(1, 1) ~= "/"
        and not rel_path:find("%z") and not rel_path:find("\\", 1, true), "文件路径无效")
    return with_repo_lock(repo_dir, function()
        if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return { ok = false, not_found = true, error = "项目尚无改动基线" }
        end
        local target_ref = "refs/checkpoints/baseline"
        if type(base_id) == "string" and base_id ~= "" and base_id ~= "baseline" then
            assert(GitCheckpoint.valid_id(base_id), "无效的检查点标识")
            target_ref = "refs/checkpoints/" .. base_id
        end
        local base_commit = resolve_ref(project_root, repo_dir, target_ref, opts)
        if not base_commit then
            return { ok = false, not_found = true, error = "目标检查点不存在或已过期" }
        end

        local temp_index = repo_dir .. "/tmp/diff.index." .. GitCheckpoint.generate_id("idx")
        local ok_tree, current_tree = pcall(snapshot_worktree_to_tree, project_root, repo_dir, temp_index, opts)
        os.remove(temp_index)
        assert(ok_tree, current_tree)

        local ok_ns, ns_out = run_git(
            project_root,
            repo_dir,
            { "diff", "--name-status", "-z", base_commit, current_tree, "--", rel_path },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        local operation = "update"
        if ok_ns and ns_out ~= "" then
            local head = ns_out:sub(1, 1)
            if head == "A" then
                operation = "add"
            elseif head == "D" then
                operation = "delete"
            end
        end

        local ok_diff, diff_out, diff_err = run_git(
            project_root,
            repo_dir,
            { "diff", "--unified=3", "--no-color", "--no-ext-diff", base_commit, current_tree, "--", rel_path },
            {
                with_work_tree = false,
                max_bytes = GitCheckpoint.MAX_DIFF_BYTES * 2,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_diff, "生成文件差异失败: " .. diff_err)
        local unified_diff, binary, additions, deletions, truncated = format_unified_diff(diff_out)
        return {
            ok = true,
            path = rel_path,
            operation = operation,
            additions = additions,
            deletions = deletions,
            binary = binary,
            truncated = truncated,
            unified_diff = unified_diff,
        }
    end)
end

---回滚项目工作区到指定检查点：先自动拍摄回滚前备份快照，再在 Landlock 沙盒内原子切换工作区，绝不触碰忽略文件/附件/大文件/嵌套仓库。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string
---@param opts table?
---@return { ok: boolean, backup_checkpoint_id: string?, restored_count: integer?, deleted_count: integer?, error: string? }
function GitCheckpoint.rollback(project_root, repo_dir, checkpoint_id, opts)
    if not GitCheckpoint.valid_id(checkpoint_id) then
        return { ok = false, error = "无效的检查点标识" }
    end
    return with_repo_lock(repo_dir, function()
        if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end
        local target_commit = resolve_ref(project_root, repo_dir, "refs/checkpoints/" .. checkpoint_id, opts)
        if not target_commit then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end

        -- 1. 先拍回滚前备份快照（同时令主索引与当前全部受控工作区文件对齐）。
        local backup_id = GitCheckpoint.generate_id("bak")
        local backup_tree = snapshot_worktree_to_tree(project_root, repo_dir, nil, opts)
        local ok_bc, bc_out, bc_err = run_git(
            project_root,
            repo_dir,
            { "commit-tree", backup_tree, "-m", "backup before rollback to " .. checkpoint_id },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_bc, "生成回滚前备份提交失败: " .. bc_err)
        local backup_commit = assert(bc_out:match("^%s*([0-9a-f]+)%s*$"), "无效的备份提交哈希")
        local ok_bref, _, bref_err = run_git(
            project_root,
            repo_dir,
            { "update-ref", "refs/checkpoints/" .. backup_id, backup_commit },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_bref, "写入备份检查点引用失败: " .. bref_err)

        -- 2. 统计本次将被还原/删除的受控文件数。
        local restored_count, deleted_count = 0, 0
        local ok_ns, ns_out = run_git(
            project_root,
            repo_dir,
            { "diff", "--name-status", "-z", target_commit, backup_commit },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        if ok_ns and ns_out ~= "" then
            local files = parse_changes(ns_out, "")
            for _, file in ipairs(files) do
                if file.status == "added" then
                    deleted_count = deleted_count + 1
                else
                    restored_count = restored_count + 1
                end
            end
        end

        -- 3. 将 HEAD 指向备份提交后，在 Landlock git-sandbox 内执行 git checkout --force --detach <target_commit>：
        --    精准还原 target 中的受控文件并清理 target 之后新增的受控文件，绝不触碰 .gitignore / node_modules / 大文件 / 附件 / 嵌套仓库。
        local ok_head, _, head_err = run_git(
            project_root,
            repo_dir,
            { "update-ref", "--no-deref", "HEAD", backup_commit },
            {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        assert(ok_head, "准备回滚基线失败: " .. head_err)

        local ok_co, _, co_err = run_git(
            project_root,
            repo_dir,
            { "checkout", "--force", "--detach", target_commit },
            {
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        if not ok_co then
            log.failure("agent.git_checkpoint", "rollback checkout target=" .. checkpoint_id, co_err)
            return { ok = false, error = "回滚代码失败: " .. co_err }
        end

        prune_old_checkpoints(project_root, repo_dir, opts)
        return {
            ok = true,
            backup_checkpoint_id = backup_id,
            restored_count = restored_count,
            deleted_count = deleted_count,
        }
    end)
end

return GitCheckpoint
