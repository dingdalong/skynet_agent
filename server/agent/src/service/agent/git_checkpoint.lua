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
    MAX_SKIPPED_PATHS = 500,
    DEFAULT_TIMEOUT_MS = 30000,
    GIT_SANDBOX_PATH = "/usr/local/libexec/git-sandbox",
}

local ZERO_OID = string.rep("0", 40)
local BATCH_PATH_LIMIT = 200
local ATTRIBUTES_CONTENT = "* -text -eol -ident -filter -working-tree-encoding\n"
local ERRNO_EPERM = 1
local ERRNO_EACCES = 13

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

---@param path string
local function remove_tree(path)
    local info = lfs.symlinkattributes(path)
    if not info then return end
    if info.mode == "directory" then
        if info.permissions and info.permissions:sub(1, 3) ~= "rwx" then
            pcall(filesystem.make_directory_removable, path)
        end
        local ok_dir, iter, dir_obj = pcall(lfs.dir, path)
        if ok_dir then
            for name in iter, dir_obj do
                if name ~= "." and name ~= ".." then
                    remove_tree(path .. "/" .. name)
                end
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
end

local DIR_GUARD_MT = {
    __close = function(guard)
        local path = guard.path
        if type(path) == "string" and path ~= "" then
            remove_tree(path)
        end
    end,
}

---@param path string
---@return table
local function dir_guard(path)
    return setmetatable({ path = path }, DIR_GUARD_MT)
end

---在影子库 info/attributes 禁用换行与属性转换（优先级高于工作区任意 .gitattributes）。
---@param repo_dir string
local function ensure_attributes(repo_dir)
    local info_dir = repo_dir .. "/info"
    Workspace.mkdir(info_dir)
    local attr_path = info_dir .. "/attributes"
    local f = io.open(attr_path, "rb")
    if f then
        local current = f:read("a")
        f:close()
        if current == ATTRIBUTES_CONTENT then return end
    end
    filesystem.atomic_write(attr_path, ATTRIBUTES_CONTENT, false)
end

---@param value any
---@return boolean
local function valid_oid(value)
    return type(value) == "string" and #value == 40 and value:match("^[0-9a-f]+$") ~= nil
end

---@param dir string
---@return string
local function escape_gitignore_dir(dir)
    return (dir:gsub("([\\#%*?%[%]])", "\\%1"))
end

---剥离行末未转义的空格/制表符（保留 `\ ` 转义的尾随空格）。
---@param line string
---@return string
local function strip_unescaped_trailing_space(line)
    local last = #line
    while last > 0 do
        local ch = line:sub(last, last)
        if ch ~= " " and ch ~= "\t" then break end
        -- 统计紧邻前面的连续反斜杠数量：奇数表示被转义，须保留。
        local bs = 0
        local p = last - 1
        while p > 0 and line:sub(p, p) == "\\" do
            bs = bs + 1
            p = p - 1
        end
        if bs % 2 == 1 then break end
        last = last - 1
    end
    return line:sub(1, last)
end

---将子目录 .gitignore 的全部有效规则转写为根级 --exclude-from 规则。
---@param dir string 空串表示根目录
---@param content string
---@param out string[]
local function rewrite_gitignore_lines(dir, content, out)
    if content:sub(1, 3) == "\239\187\191" then
        content = content:sub(4)
    end
    content = content:gsub("\r\n", "\n"):gsub("\r", "\n")
    local escaped_dir = dir ~= "" and escape_gitignore_dir(dir) or ""
    for raw_line in (content .. "\n"):gmatch("(.-)\n") do
        if raw_line ~= "" and raw_line:sub(1, 1) ~= "#" then
            local line = strip_unescaped_trailing_space(raw_line)
            if line ~= "" then
                if dir == "" then
                    out[#out + 1] = line
                else
                    local neg, body = "", line
                    if line:sub(1, 1) == "!" then
                        neg = "!"
                        body = line:sub(2)
                    end
                    if body ~= "" then
                        local trimmed = body:sub(-1) == "/" and body:sub(1, -2) or body
                        if body:sub(1, 1) == "/" or trimmed:find("/", 1, true) then
                            local rel = body:sub(1, 1) == "/" and body:sub(2) or body
                            if rel ~= "" then
                                out[#out + 1] = neg .. "/" .. escaped_dir .. "/" .. rel
                            end
                        else
                            out[#out + 1] = neg .. "/" .. escaped_dir .. "/**/" .. body
                        end
                    end
                end
            end
        end
    end
end

---清理强杀遗留在影子库中的共享锁文件与临时目录残留（须在 repo_lock 内调用）。
---@param repo_dir string
local function cleanup_stale_locks(repo_dir)
    pcall(os.remove, repo_dir .. "/index.lock")
    pcall(os.remove, repo_dir .. "/HEAD.lock")
    pcall(os.remove, repo_dir .. "/packed-refs.lock")
    local cp_refs_dir = repo_dir .. "/refs/checkpoints"
    local ok_refs, iter_refs, refs_dir_obj = pcall(lfs.dir, cp_refs_dir)
    if ok_refs then
        for name in iter_refs, refs_dir_obj do
            if name:sub(-5) == ".lock" then
                pcall(os.remove, cp_refs_dir .. "/" .. name)
            end
        end
    end
    local tmp_dir = repo_dir .. "/tmp"
    local ok_tmp, iter_tmp, tmp_dir_obj = pcall(lfs.dir, tmp_dir)
    if ok_tmp then
        for name in iter_tmp, tmp_dir_obj do
            if name ~= "." and name ~= ".." then
                remove_tree(tmp_dir .. "/" .. name)
            end
        end
    end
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

local state = require("agent.git_checkpoint_state")

---@param repo_dir string
---@param fn fun(): ...
---@return ...
local function with_repo_lock(repo_dir, fn)
    local queue_mod = require("skynet.queue")
    assert(type(queue_mod) == "function", "skynet.queue 不可用")
    local lock = state.repo_locks[repo_dir]
    if not lock then
        lock = queue_mod()
        state.repo_locks[repo_dir] = lock
    end
    return lock(fn)
end

---@return table?
local function resolve_skynet(opts)
    if type(opts) == "table" and opts.skynet == false then
        return nil
    end
    local mod = (type(opts) == "table" and opts.skynet ~= nil) and opts.skynet or require("skynet")
    assert(type(mod) == "table" and type(mod.now) == "function" and type(mod.sleep) == "function",
        "GitCheckpoint 依赖有效 skynet.now/sleep（离线单测请显式传 opts.skynet = false）")
    return mod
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
    local crypt = require("skynet.crypt")
    assert(type(crypt) == "table" and type(crypt.randomkey) == "function" and type(crypt.hexencode) == "function",
        "skynet.crypt 不可用")
    local suffix = crypt.hexencode(crypt.randomkey()):sub(1, 8)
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

local TRUNCATED_MARKER = "Git 输出超过上限，已截断"

local KNOWN_IGNORE_DIR_NAMES = {
    [".venv"] = true,
    ["venv"] = true,
    ["__pycache__"] = true,
    [".pytest_cache"] = true,
    [".mypy_cache"] = true,
    [".ruff_cache"] = true,
    [".tox"] = true,
    [".nox"] = true,
    ["target"] = true,
    ["dist"] = true,
    [".next"] = true,
    [".nuxt"] = true,
    [".svelte-kit"] = true,
    [".turbo"] = true,
    [".parcel-cache"] = true,
    [".cache"] = true,
    [".gradle"] = true,
    ["coverage"] = true,
    ["Pods"] = true,
    ["DerivedData"] = true,
    [".terraform"] = true,
    [".dart_tool"] = true,
    [".zig-cache"] = true,
    ["zig-out"] = true,
    ["bazel-out"] = true,
    ["bazel-bin"] = true,
}

local MAX_OVERFLOW_DIR_DEPTH = 4
local MAX_OVERFLOW_PATH_LEN = 160

---@param nul_output string?
---@return string? dir_path
---@return boolean is_known_ignorable
local function detect_overflow_dir(nul_output)
    if type(nul_output) ~= "string" or nul_output == "" then return nil, false end
    local has_nul = nul_output:find("\0", 1, true) ~= nil
    local known_counts = {}
    local prefix_counts = {}
    local prefix_depth = {}
    local total = 0
    local pos = 1
    local len = #nul_output
    while pos <= len do
        local nul = nul_output:find("\0", pos, true)
        -- 截断输出末尾最后一个未以 \0 结束的残片不计入统计，避免半截目录名干扰判断。
        if not nul and has_nul then break end
        local item = nul and nul_output:sub(pos, nul - 1) or nul_output:sub(pos)
        if item ~= "" then
            total = total + 1
            local dir_part = item:match("^(.+)/[^/]+$")
            if dir_part then
                local prefix = ""
                local depth = 0
                local matched_known = false
                for seg in dir_part:gmatch("[^/]+") do
                    if #seg > 64 or not seg:match("^[%w%.%-%_]+$") then
                        break
                    end
                    depth = depth + 1
                    prefix = prefix == "" and (seg .. "/") or (prefix .. seg .. "/")
                    if #prefix > MAX_OVERFLOW_PATH_LEN then
                        break
                    end
                    if not matched_known and KNOWN_IGNORE_DIR_NAMES[seg] then
                        known_counts[prefix] = (known_counts[prefix] or 0) + 1
                        matched_known = true
                    end
                    if depth <= MAX_OVERFLOW_DIR_DEPTH then
                        prefix_counts[prefix] = (prefix_counts[prefix] or 0) + 1
                        prefix_depth[prefix] = depth
                    end
                end
            end
        end
        if not nul then break end
        pos = nul + 1
    end
    if total == 0 then return nil, false end

    local best_known, best_known_count = nil, 0
    for dir, count in pairs(known_counts) do
        if count > best_known_count or (count == best_known_count and (not best_known or dir < best_known)) then
            best_known, best_known_count = dir, count
        end
    end
    if best_known and best_known_count * 2 >= total then
        return best_known, true
    end

    -- 未识别为已知依赖/构建目录时，挑选仍占多数的最深目录用于说明位置，绝不建议用户直接忽略源码目录。
    local best_dir, best_depth, best_count = nil, 0, 0
    for dir, count in pairs(prefix_counts) do
        if count * 2 >= total then
            local d = prefix_depth[dir] or 0
            if d > best_depth
                or (d == best_depth and count > best_count)
                or (d == best_depth and count == best_count and (not best_dir or dir < best_dir)) then
                best_dir, best_depth, best_count = dir, d, count
            end
        end
    end
    return best_dir, false
end

---@param detail string?
---@return boolean
local function is_no_space_error(detail)
    if type(detail) ~= "string" or detail == "" then return false end
    local lower = detail:lower()
    return lower:find("no space left on device", 1, true) ~= nil
        or lower:find("disk quota exceeded", 1, true) ~= nil
        or lower:find("enospc", 1, true) ~= nil
        or lower:find("edquot", 1, true) ~= nil
end

---@param ok boolean
---@param timed_out boolean?
---@param context string
---@param detail string?
---@param stdout string?
local function check_git_ok(ok, timed_out, context, detail, stdout)
    if ok then return end
    if timed_out then
        error(Run.error("checkpoint_timeout", "快照未完成，已保存部分进度，可直接重试"), 0)
    end
    if detail == TRUNCATED_MARKER then
        local dir_path, is_known = detect_overflow_dir(stdout)
        local msg
        if dir_path and is_known then
            msg = string.format(
                "项目内未忽略文件过多（快照清单已截断，超过上限，主要集中在 %s 目录），已阻止修改文件；请在文件面板将 %s 加入 .gitignore 或清理该目录后重试",
                dir_path,
                dir_path
            )
        elseif dir_path then
            msg = string.format(
                "项目内未忽略文件过多（快照清单已截断，超过上限，文件主要集中在 %s 目录），已阻止修改文件；请先在文件面板检查并清理无用文件，或将依赖与构建产物目录加入 .gitignore 后重试",
                dir_path
            )
        else
            msg = "项目内未忽略文件过多（快照清单已截断，超过上限），已阻止修改文件；请先在文件面板清理无用文件，或将 .venv、target、dist 等依赖与构建产物目录加入 .gitignore 后重试"
        end
        error(Run.error("checkpoint_list_too_large", msg), 0)
    end
    if is_no_space_error(detail) then
        error(Run.error(
            "checkpoint_no_space",
            "项目存储空间不足，无法建立代码保护快照，已阻止修改文件；请先在文件面板清理大文件或无用目录后重试"
        ), 0)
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
        return false, stdout, TRUNCATED_MARKER, code or -1, false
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
    ensure_attributes(repo_dir)
end

---@param project_root string
---@param repo_dir string
---@param ref string
---@param suffix string?
---@param opts table?
---@return string?
local function resolve_ref(project_root, repo_dir, ref, opts, suffix)
    if not lfs.symlinkattributes(repo_dir .. "/HEAD") then return nil end
    local spec = ref .. (suffix or "^{commit}")
    local ok, stdout = run_git(project_root, repo_dir, { "rev-parse", "--verify", "--quiet", spec }, {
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

    -- 1. 先按当前工作区 .gitignore 列出未忽略的未跟踪文件（不叠加目标规则，避免工作区 ! 规则干扰后续判断）。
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
    check_git_ok(ok_ls, ls_timeout, "扫描项目文件清单失败", ls_err, ls_out)

    local excludes = {}
    local candidates = {}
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
                else
                    candidates[#candidates + 1] = rel
                end
            elseif attr.mode ~= "link" then
                -- FIFO、socket、设备节点等特殊文件类型按不受保护跳过，防止 git add 失败或阻塞。
                excludes[#excludes + 1] = rel
            else
                candidates[#candidates + 1] = rel
            end
        end
    end

    -- 2. 若目标检查点携带忽略规则，独立按目标规则判定候选路径（不读工作区 .gitignore），
    --    任意一方忽略即通过 pathspec 显式排除，避免工作区根目录 ! 规则覆盖目标子目录忽略规则导致误删 .env。
    local target_excludes = type(opts) == "table" and opts.excludes_file or nil
    if type(target_excludes) == "string" and target_excludes ~= "" and #candidates > 0 then
        for start_idx = 1, #candidates, BATCH_PATH_LIMIT do
            local args = { "ls-files", "--others", "--exclude-from=" .. target_excludes, "--ignored", "-z", "--" }
            local end_idx = math.min(#candidates, start_idx + BATCH_PATH_LIMIT - 1)
            for i = start_idx, end_idx do
                args[#args + 1] = ":(top,literal)" .. candidates[i]
            end
            local ok_ig, ig_out, ig_err, _, ig_timeout = run_git(project_root, repo_dir, args, {
                index_file = index_file,
                max_bytes = max_list_bytes,
                check_truncation = true,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            })
            check_git_ok(ok_ig, ig_timeout, "校验目标检查点忽略规则失败", ig_err, ig_out)
            for _, ignored_rel in ipairs(split_nul_paths(ig_out)) do
                excludes[#excludes + 1] = ignored_rel
            end
        end
    end
    return excludes
end

---从已 read-tree 的目标索引中批量导出全部 .gitignore（含子目录）并转写为单一排除规则文件（供 --exclude-from 独立判定）。
---@param project_root string
---@param repo_dir string
---@param index_file string
---@param cached_paths string[]
---@param opts table?
---@return string? excludes_file
local function build_target_excludes_file(project_root, repo_dir, index_file, cached_paths, opts)
    local gi_paths = {}
    for _, p in ipairs(cached_paths) do
        if p == ".gitignore" or p:sub(-11) == "/.gitignore" then
            gi_paths[#gi_paths + 1] = p
        end
    end
    if #gi_paths == 0 then return nil end

    -- 按目录深度从浅到深排序，保持 Git 父子目录覆盖优先级一致。
    table.sort(gi_paths, function(a, b)
        local _, da = a:gsub("/", "")
        local _, db = b:gsub("/", "")
        if da ~= db then return da < db end
        return a < b
    end)

    local export_dir = repo_dir .. "/tmp/gi." .. GitCheckpoint.generate_id("gi")
    Workspace.mkdir(export_dir)
    local _export_guard <close> = dir_guard(export_dir)
    local _ = _export_guard

    local prefix = export_dir .. "/"
    for start_idx = 1, #gi_paths, BATCH_PATH_LIMIT do
        local args = { "checkout-index", "--prefix=" .. prefix, "--" }
        local end_idx = math.min(#gi_paths, start_idx + BATCH_PATH_LIMIT - 1)
        for i = start_idx, end_idx do
            args[#args + 1] = gi_paths[i]
        end
        local ok_coi, _, err_coi, _, to_coi = run_git(project_root, repo_dir, args, {
            index_file = index_file,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
        check_git_ok(ok_coi, to_coi, "读取目标检查点忽略规则失败", err_coi)
    end

    local rewritten = {}
    for _, p in ipairs(gi_paths) do
        local exported = prefix .. p
        local attr = lfs.symlinkattributes(exported)
        if not attr then
            error("读取目标检查点忽略规则失败: 缺少导出文件 " .. p, 0)
        elseif attr.mode == "file" then
            local f, open_err = io.open(exported, "rb")
            if not f then
                error("读取目标检查点忽略规则失败: " .. tostring(open_err), 0)
            end
            local content, read_err = f:read("a")
            f:close()
            if content == nil then
                error("读取目标检查点忽略规则失败: " .. tostring(read_err), 0)
            end
            local dir = p == ".gitignore" and "" or p:sub(1, -12)
            rewrite_gitignore_lines(dir, content, rewritten)
        end
    end
    if #rewritten == 0 then return nil end

    local excludes_file = repo_dir .. "/tmp/excludes." .. GitCheckpoint.generate_id("ex")
    filesystem.atomic_write(excludes_file, table.concat(rewritten, "\n") .. "\n", false)
    return excludes_file
end

---检查目标已有路径的父目录是否为嵌套子仓库或不可读目录（带目录缓存）。
---@param project_root string
---@param rel_path string
---@param cache table<string, { kind: string, root: string? }>
---@return { kind: string, root: string? }
local function inspect_cached_ancestors(project_root, rel_path, cache)
    local parent = rel_path:match("^(.*)/[^/]+$")
    if not parent or parent == "" then
        return { kind = "ok" }
    end
    local cached = cache[parent]
    if cached then return cached end

    local upper = inspect_cached_ancestors(project_root, parent, cache)
    if upper.kind == "nested_repo" or upper.kind == "unreadable" then
        cache[parent] = upper
        return upper
    end

    local abs_dir = project_root .. "/" .. parent
    local attr, _, err_no = lfs.symlinkattributes(abs_dir)
    local res
    if not attr then
        if err_no == ERRNO_EACCES or err_no == ERRNO_EPERM then
            res = { kind = "unreadable", root = parent .. "/" }
        else
            res = { kind = "ok" }
        end
    elseif attr.mode == "directory" then
        if lfs.symlinkattributes(abs_dir .. "/.git") ~= nil then
            res = { kind = "nested_repo", root = parent .. "/" }
        elseif not is_accessible_dir(abs_dir) then
            res = { kind = "unreadable", root = parent .. "/" }
        else
            res = { kind = "ok" }
        end
    else
        res = { kind = "ok" }
    end
    cache[parent] = res
    return res
end

---三步法建树（供预览与回滚共用）：基于目标检查点建树，保护多级 .gitignore、大文件、嵌套仓库、不可读项与特殊文件。
---@param project_root string
---@param repo_dir string
---@param target_commit string
---@param index_file string
---@param opts table?
---@return { tree: string, skipped_paths: table[], skipped_total: integer, skipped_truncated: boolean }
local function snapshot_against_target(project_root, repo_dir, target_commit, index_file, opts)
    local max_file_bytes = (type(opts) == "table" and tonumber(opts.max_file_bytes))
        or GitCheckpoint.MAX_TRACKED_FILE_BYTES
    local max_list_bytes = (type(opts) == "table" and tonumber(opts.max_list_bytes))
        or GitCheckpoint.MAX_LIST_BYTES
    local max_skipped = (type(opts) == "table" and tonumber(opts.max_skipped_paths))
        or GitCheckpoint.MAX_SKIPPED_PATHS

    pcall(os.remove, index_file)
    pcall(os.remove, index_file .. ".lock")

    local base_run_opts = {
        index_file = index_file,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    }

    -- 1. 先载入目标检查点树，使后来被加进 .gitignore 的原受控文件仍保持追踪并可安全备份与还原。
    local ok_rt, _, err_rt, _, to_rt = run_git(project_root, repo_dir, { "read-tree", target_commit }, base_run_opts)
    check_git_ok(ok_rt, to_rt, "载入目标检查点索引失败", err_rt)

    local ok_cached, cached_out, err_cached, _, to_cached = run_git(
        project_root,
        repo_dir,
        { "ls-files", "--cached", "-z" },
        {
            index_file = index_file,
            max_bytes = max_list_bytes,
            check_truncation = true,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        }
    )
    check_git_ok(ok_cached, to_cached, "读取目标检查点路径清单失败", err_cached, cached_out)
    local cached_paths = split_nul_paths(cached_out)

    -- 2. 批量导出并转写目标检查点各级 .gitignore，供未跟踪候选路径经 --exclude-from 独立判定，避免工作区 ! 规则覆盖导致误删 .env。
    local excludes_file = build_target_excludes_file(project_root, repo_dir, index_file, cached_paths, opts)
    local _excl_guard <close> = file_guard(excludes_file or "", false)
    local _ = _excl_guard

    -- 3a. 扫描目标已有路径：对超限大文件、嵌套仓库、不可读文件/目录、FIFO 等特殊类型分批标记 --assume-unchanged。
    local assume_unchanged = {}
    local skipped_paths = {}
    local skipped_seen = {}
    local skipped_total = 0
    local skipped_truncated = false
    local ancestor_cache = {}

    local function record_skipped(display_path, reason)
        if skipped_seen[display_path] then return end
        skipped_seen[display_path] = true
        skipped_total = skipped_total + 1
        if #skipped_paths < max_skipped then
            skipped_paths[#skipped_paths + 1] = { path = display_path, reason = reason }
        else
            skipped_truncated = true
        end
    end

    for _, rel in ipairs(cached_paths) do
        local anc = inspect_cached_ancestors(project_root, rel, ancestor_cache)
        if anc.kind == "nested_repo" or anc.kind == "unreadable" then
            assume_unchanged[#assume_unchanged + 1] = rel
            record_skipped(anc.root, anc.kind)
        else
            local abs_path = project_root .. "/" .. rel
            local attr, _, err_no = lfs.symlinkattributes(abs_path)
            if not attr then
                if err_no == ERRNO_EACCES or err_no == ERRNO_EPERM then
                    assume_unchanged[#assume_unchanged + 1] = rel
                    record_skipped(rel, "unreadable")
                end
            elseif attr.mode == "file" then
                if (attr.size or 0) > max_file_bytes then
                    assume_unchanged[#assume_unchanged + 1] = rel
                    record_skipped(rel, "too_large")
                elseif not is_readable_file(abs_path) then
                    assume_unchanged[#assume_unchanged + 1] = rel
                    record_skipped(rel, "unreadable")
                end
            elseif attr.mode == "directory" then
                if lfs.symlinkattributes(abs_path .. "/.git") ~= nil then
                    assume_unchanged[#assume_unchanged + 1] = rel
                    record_skipped(rel .. "/", "nested_repo")
                elseif not is_accessible_dir(abs_path) then
                    assume_unchanged[#assume_unchanged + 1] = rel
                    record_skipped(rel .. "/", "unreadable")
                end
            elseif attr.mode ~= "link" then
                assume_unchanged[#assume_unchanged + 1] = rel
                record_skipped(rel, "special_file")
            end
        end
    end

    for start_idx = 1, #assume_unchanged, BATCH_PATH_LIMIT do
        local args = { "update-index", "--assume-unchanged", "--" }
        local end_idx = math.min(#assume_unchanged, start_idx + BATCH_PATH_LIMIT - 1)
        for i = start_idx, end_idx do
            args[#args + 1] = assume_unchanged[i]
        end
        local ok_ui, _, err_ui, _, to_ui = run_git(project_root, repo_dir, args, base_run_opts)
        check_git_ok(ok_ui, to_ui, "标记未还原保护路径失败", err_ui)
    end

    -- 3b. 扫描未跟踪路径：凡上级目录含 .git 或不可读、或自身超限/不可读/特殊类型，逐路径排除。
    local untracked_opts = {
        max_file_bytes = max_file_bytes,
        max_list_bytes = max_list_bytes,
        excludes_file = excludes_file,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    }
    local dynamic_excludes = collect_untracked_excludes(project_root, repo_dir, index_file, untracked_opts)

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
        {
            index_file = index_file,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        }
    )
    check_git_ok(ok_add, to_add, "暂存项目工作区失败", err_add)

    -- 硬排除兜底校验：仅查硬排除目录，断言结果为空。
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

    local ok_tree, tree_out, err_tree, _, to_tree = run_git(project_root, repo_dir, { "write-tree" }, base_run_opts)
    check_git_ok(ok_tree, to_tree, "写入快照树对象失败", err_tree)
    local tree_hash = assert(tree_out:match("^%s*([0-9a-f]+)%s*$"), "无效的树对象哈希")
    assert(valid_oid(tree_hash), "无效的树对象哈希")

    return {
        tree = tree_hash,
        skipped_paths = skipped_paths,
        skipped_total = skipped_total,
        skipped_truncated = skipped_truncated,
    }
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

---@param id string?
---@return boolean
local function is_workflow_base_checkpoint(id)
    return type(id) == "string" and id:match("^wf%-.+%-base$") ~= nil
end

---@param project_root string
---@param repo_dir string
---@param opts table?
---@param protected_id string?
local function prune_old_checkpoints(project_root, repo_dir, opts, protected_id)
    local max_keep = (type(opts) == "table" and tonumber(opts.max_checkpoints)) or GitCheckpoint.MAX_CHECKPOINTS
    local items = list_checkpoint_refs(project_root, repo_dir, opts)
    -- 计算 excess 前先剔除全部受保护的工作台任务基准快照 `wf-*-base`，确保绝不误删也不挤占普通检查点名额。
    local prunable = {}
    for i = 1, #items do
        if not is_workflow_base_checkpoint(items[i].id) then
            prunable[#prunable + 1] = items[i]
        end
    end
    local excess = #prunable - max_keep
    if excess <= 0 then return end
    local removed = 0
    for i = 1, #prunable do
        if removed >= excess then break end
        if prunable[i].id ~= protected_id then
            run_git(project_root, repo_dir, { "update-ref", "-d", "refs/checkpoints/" .. prunable[i].id }, {
                with_work_tree = false,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            })
            removed = removed + 1
        end
    end
    local count = (state.prune_gc_counters[repo_dir] or 0) + removed
    if count >= 10 or (type(opts) == "table" and opts.force_gc == true) then
        state.prune_gc_counters[repo_dir] = 0
        run_git(project_root, repo_dir, { "gc", "--prune=now", "--quiet" }, {
            with_work_tree = false,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
    else
        state.prune_gc_counters[repo_dir] = count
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

        local ok_prune, prune_err = pcall(prune_old_checkpoints, project_root, repo_dir, opts, cp_id)
        if not ok_prune then
            log.failure("agent.git_checkpoint", "prune cp=" .. cp_id, prune_err)
        end
        return { checkpoint_id = cp_id, commit = commit_hash, tree = tree_hash }
    end)
end

---严格解析 `git diff --name-status -z -M` 与 `--numstat -z -M` 输出，在 500 行列表裁剪前完成全量计数与行数汇总。
---@param name_status_raw string
---@param numstat_raw string
---@return table[], integer, integer, boolean, integer, integer
local function parse_changes(name_status_raw, numstat_raw)
    if name_status_raw ~= "" then
        assert(name_status_raw:sub(-1) == "\0", "name-status 输出不完整，已拒绝")
    end
    if numstat_raw ~= "" then
        assert(numstat_raw:sub(-1) == "\0", "numstat 输出不完整，已拒绝")
    end

    local stats_by_path = {}
    local numstat_count = 0
    do
        local pos, len = 1, #numstat_raw
        while pos <= len do
            local nul = numstat_raw:find("\0", pos, true)
            assert(nul, "numstat 输出残缺，已拒绝")
            local entry = numstat_raw:sub(pos, nul - 1)
            pos = nul + 1
            local add_s, del_s, path = entry:match("^([^\t]+)\t([^\t]+)\t(.*)$")
            assert(add_s and del_s, "numstat 条目格式无效，已拒绝")
            if path == "" then
                -- 重命名格式在 -z 下为 "add\tdel\t\0old\0new\0"
                local old_end = numstat_raw:find("\0", pos, true)
                local new_end = old_end and numstat_raw:find("\0", old_end + 1, true)
                assert(old_end and new_end, "numstat 重命名条目不完整，已拒绝")
                path = numstat_raw:sub(old_end + 1, new_end - 1)
                pos = new_end + 1
            end
            assert(path ~= "", "numstat 缺少文件路径，已拒绝")
            local binary = add_s == "-" or del_s == "-"
            stats_by_path[path] = {
                additions = binary and 0 or (tonumber(add_s) or 0),
                deletions = binary and 0 or (tonumber(del_s) or 0),
                binary = binary,
            }
            numstat_count = numstat_count + 1
        end
    end

    local files = {}
    local total_add, total_del = 0, 0
    local restored_count, deleted_count = 0, 0
    local ns_count = 0
    local truncated = false
    local pos, len = 1, #name_status_raw
    while pos <= len do
        local nul = name_status_raw:find("\0", pos, true)
        assert(nul, "name-status 条目残缺，已拒绝")
        local code = name_status_raw:sub(pos, nul - 1)
        pos = nul + 1
        local p1_end = name_status_raw:find("\0", pos, true)
        assert(p1_end, "name-status 缺少路径，已拒绝")
        local p1 = name_status_raw:sub(pos, p1_end - 1)
        pos = p1_end + 1

        local status, path, old_path
        local head = code:sub(1, 1)
        if head == "R" or head == "C" then
            local p2_end = name_status_raw:find("\0", pos, true)
            assert(p2_end, "name-status 缺少重命名目标路径，已拒绝")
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

        if status == "added" then
            deleted_count = deleted_count + 1
        elseif status == "renamed" then
            -- 重命名在回滚时还原旧路径并移除新路径，各计一次；展示仍合并为一行。
            restored_count = restored_count + 1
            deleted_count = deleted_count + 1
        else
            restored_count = restored_count + 1
        end

        local stat = stats_by_path[path]
        assert(stat ~= nil, "改动统计与路径列表不一致，已拒绝")
        ns_count = ns_count + 1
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
    assert(ns_count == numstat_count, "改动清单与行数统计条目数不一致，已拒绝")
    return files, total_add, total_del, truncated, restored_count, deleted_count
end

---@param project_root string
---@param repo_dir string
---@param base_commit string
---@param current_tree string
---@param opts table?
---@return table[], integer, integer, boolean, integer, integer
local function diff_trees_summary(project_root, repo_dir, base_commit, current_tree, opts)
    local max_list_bytes = (type(opts) == "table" and tonumber(opts.max_list_bytes))
        or GitCheckpoint.MAX_LIST_BYTES
    local diff_opts = {
        with_work_tree = false,
        max_bytes = max_list_bytes,
        check_truncation = true,
        timeout_ms = opts and opts.timeout_ms,
        git_sandbox = opts and opts.git_sandbox,
        skynet = opts and opts.skynet,
        launcher = opts and opts.launcher,
    }
    local ok_ns, ns_out, ns_err, _, to_ns = run_git(
        project_root,
        repo_dir,
        { "diff", "--name-status", "-z", "-M", base_commit, current_tree },
        diff_opts
    )
    check_git_ok(ok_ns, to_ns, "读取改动文件列表失败", ns_err)

    local ok_st, st_out, st_err, _, to_st = run_git(
        project_root,
        repo_dir,
        { "diff", "--numstat", "-z", "-M", base_commit, current_tree },
        diff_opts
    )
    check_git_ok(ok_st, to_st, "统计改动行数失败", st_err)

    return parse_changes(ns_out, st_out)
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
        if lfs.symlinkattributes(project_root, "mode") ~= "directory"
            or not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return {
                has_baseline = false,
                base_checkpoint_id = "",
                checkpoints = {},
                files = {},
                total_additions = 0,
                total_deletions = 0,
                restored_count = 0,
                deleted_count = 0,
                tree_id = "",
                skipped_paths = {},
                skipped_total = 0,
                skipped_truncated = false,
                truncated = false,
            }
        end
        cleanup_stale_locks(repo_dir)
        ensure_attributes(repo_dir)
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
                restored_count = 0,
                deleted_count = 0,
                tree_id = "",
                skipped_paths = {},
                skipped_total = 0,
                skipped_truncated = false,
                truncated = false,
            }
        end

        local temp_index = repo_dir .. "/tmp/diff.index." .. GitCheckpoint.generate_id("idx")
        local _idx_guard <close> = file_guard(temp_index, true)
        local _ = _idx_guard
        local snap = snapshot_against_target(project_root, repo_dir, base_commit, temp_index, opts)

        local files, total_add, total_del, truncated, restored_count, deleted_count =
            diff_trees_summary(project_root, repo_dir, base_commit, snap.tree, opts)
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
            restored_count = restored_count,
            deleted_count = deleted_count,
            tree_id = snap.tree,
            skipped_paths = snap.skipped_paths,
            skipped_total = snap.skipped_total,
            skipped_truncated = snap.skipped_truncated,
            truncated = truncated,
        }
    end)
end

---按既定基线与汇总返回的 tree_id 直接计算单文件差异（不重扫工作区、不写索引、不新建树）。
---严格按顺序返回：参数无效直接 assert → 影子库/基线不存在返回 not_found → tree_id 查不到返回 conflict。
---@param project_root string
---@param repo_dir string
---@param rel_path string
---@param base_id string?
---@param opts table?
---@return table
function GitCheckpoint.file_diff(project_root, repo_dir, rel_path, base_id, opts)
    assert(type(rel_path) == "string" and rel_path ~= "" and rel_path:sub(1, 1) ~= "/"
        and not rel_path:find("%z") and not rel_path:find("\\", 1, true), "文件路径无效")
    local tree_id = type(opts) == "table" and opts.tree_id or nil
    assert(valid_oid(tree_id), "tree_id 无效")
    local old_path = type(opts) == "table" and opts.old_path or nil
    if old_path ~= nil and old_path ~= "" then
        assert(type(old_path) == "string" and old_path:sub(1, 1) ~= "/"
            and not old_path:find("%z") and not old_path:find("\\", 1, true), "原文件路径无效")
    else
        old_path = nil
    end

    return with_repo_lock(repo_dir, function()
        if lfs.symlinkattributes(project_root, "mode") ~= "directory"
            or not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return { ok = false, not_found = true, error = "项目尚无改动基线" }
        end
        cleanup_stale_locks(repo_dir)
        local target_ref = "refs/checkpoints/baseline"
        local resolved_base_id = "baseline"
        if type(base_id) == "string" and base_id ~= "" and base_id ~= "baseline" then
            assert(GitCheckpoint.valid_id(base_id), "无效的检查点标识")
            target_ref = "refs/checkpoints/" .. base_id
            resolved_base_id = base_id
        end
        local base_commit = resolve_ref(project_root, repo_dir, target_ref, opts)
        if not base_commit then
            return { ok = false, not_found = true, error = "目标检查点不存在或已过期" }
        end

        local resolved_tree = resolve_ref(project_root, repo_dir, tree_id, opts, "^{tree}")
        if not resolved_tree then
            return { ok = false, conflict = true, error = "当前改动视图已过期，请刷新改动汇总" }
        end

        local function run_single_diff(paths)
            local argv = {
                "--literal-pathspecs",
                "diff",
                "-M",
                "--unified=3",
                "--no-color",
                "--no-ext-diff",
                base_commit,
                resolved_tree,
                "--",
            }
            for i = 1, #paths do
                argv[#argv + 1] = paths[i]
            end
            return run_git(project_root, repo_dir, argv, {
                with_work_tree = false,
                max_bytes = GitCheckpoint.MAX_DIFF_BYTES * 2,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            })
        end

        local ok_diff, diff_out, diff_err
        if old_path and old_path ~= rel_path then
            ok_diff, diff_out, diff_err = run_single_diff({ old_path, rel_path })
            -- 若调用方传入了与 rel_path 无重命名配对关系的 old_path，避免混入两个文件块，回退为仅查 rel_path。
            if ok_diff and diff_out:find("\ndiff --git ", 1, true) then
                ok_diff, diff_out, diff_err = run_single_diff({ rel_path })
            end
        else
            ok_diff, diff_out, diff_err = run_single_diff({ rel_path })
        end
        assert(ok_diff, "生成文件差异失败: " .. diff_err)

        local operation = "update"
        if diff_out:find("\nnew file mode ", 1, true) then
            operation = "add"
        elseif diff_out:find("\ndeleted file mode ", 1, true) then
            operation = "delete"
        end
        local unified_diff, binary, additions, deletions, truncated = format_unified_diff(diff_out)
        return {
            ok = true,
            path = rel_path,
            base_checkpoint_id = resolved_base_id,
            tree_id = resolved_tree,
            operation = operation,
            additions = additions,
            deletions = deletions,
            binary = binary,
            truncated = truncated,
            unified_diff = unified_diff,
        }
    end)
end

---持仓库锁安全删除项目影子 Git 仓库并清理 GC 计数，防止与锁外只读差异接口并发复活僵尸目录。
---@param repo_dir string
function GitCheckpoint.remove_repo(repo_dir)
    if type(repo_dir) ~= "string" or repo_dir == "" then return end
    with_repo_lock(repo_dir, function()
        state.prune_gc_counters[repo_dir] = nil
        if lfs.symlinkattributes(repo_dir) then
            remove_tree(repo_dir)
        end
    end)
end

---回滚项目工作区到指定检查点：三步建树校验现场并持久化备份引用后，在同一一次性索引下非强制恢复受控文件。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string
---@param opts table?
---@return table
function GitCheckpoint.rollback(project_root, repo_dir, checkpoint_id, opts)
    if not GitCheckpoint.valid_id(checkpoint_id) then
        return { ok = false, error = "无效的检查点标识" }
    end
    local expected_tree_id = type(opts) == "table" and opts.expected_tree_id or nil
    local require_expected = type(opts) == "table" and opts.require_expected_tree == true
    if require_expected or expected_tree_id ~= nil then
        if not valid_oid(expected_tree_id) then
            return { ok = false, stale = true, error = "回滚预览凭据无效，请重新预览后再试" }
        end
    end

    return with_repo_lock(repo_dir, function()
        if lfs.symlinkattributes(project_root, "mode") ~= "directory"
            or not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end
        cleanup_stale_locks(repo_dir)
        ensure_attributes(repo_dir)

        local target_ref = "refs/checkpoints/" .. checkpoint_id
        local target_commit = resolve_ref(project_root, repo_dir, target_ref, opts, "^{commit}")
        local target_tree = target_commit and resolve_ref(project_root, repo_dir, target_ref, opts, "^{tree}") or nil
        if not target_commit or not target_tree then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end

        -- 1. 在唯一一次性索引中用三步法重建当前树（先通过预期树校验与非空改动检查再创建备份引用）。
        local temp_index = repo_dir .. "/tmp/rb.index." .. GitCheckpoint.generate_id("idx")
        local _idx_guard <close> = file_guard(temp_index, true)
        local _ = _idx_guard
        local snap = snapshot_against_target(project_root, repo_dir, target_commit, temp_index, opts)
        local backup_tree = snap.tree

        if expected_tree_id and backup_tree ~= expected_tree_id then
            return {
                ok = false,
                stale = true,
                skipped_paths = snap.skipped_paths,
                skipped_total = snap.skipped_total,
                skipped_truncated = snap.skipped_truncated,
                error = "工作区文件在预览后已发生变化，请刷新预览后再试",
            }
        end

        local _, _, _, _, restored_count, deleted_count =
            diff_trees_summary(project_root, repo_dir, target_commit, backup_tree, opts)

        if backup_tree == target_tree or (restored_count == 0 and deleted_count == 0) then
            return {
                ok = false,
                no_changes = true,
                skipped_paths = snap.skipped_paths,
                skipped_total = snap.skipped_total,
                skipped_truncated = snap.skipped_truncated,
                error = "当前可恢复文件已与该检查点一致，无需回滚",
            }
        end

        -- 2. 持久化并确认回滚前备份引用（仅在全部前置校验通过后才写入，不消耗检查点配额）。
        local backup_id = GitCheckpoint.generate_id("bak")
        local ok_bc, bc_out, bc_err, _, to_bc = run_git(
            project_root,
            repo_dir,
            { "commit-tree", backup_tree, "-m", "backup before rollback to " .. checkpoint_id },
            {
                with_work_tree = false,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        check_git_ok(ok_bc, to_bc, "生成回滚前备份提交失败", bc_err)
        local backup_commit = assert(bc_out:match("^%s*([0-9a-f]+)%s*$"), "无效的备份提交哈希")
        local ok_bref, _, bref_err, _, to_bref = run_git(
            project_root,
            repo_dir,
            { "update-ref", "refs/checkpoints/" .. backup_id, backup_commit },
            {
                with_work_tree = false,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        check_git_ok(ok_bref, to_bref, "写入备份检查点引用失败", bref_err)

        -- 3. 将 HEAD 指向备份提交后，在同一个一次性索引下执行非强制恢复（绝不覆盖未备份忽略冲突）。
        local ok_head, _, head_err, _, to_head = run_git(
            project_root,
            repo_dir,
            { "update-ref", "--no-deref", "HEAD", backup_commit },
            {
                with_work_tree = false,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        check_git_ok(ok_head, to_head, "准备回滚基线失败", head_err)

        local ok_co, _, co_err = run_git(
            project_root,
            repo_dir,
            { "checkout", "--no-overwrite-ignore", "--detach", target_commit },
            {
                index_file = temp_index,
                timeout_ms = opts and opts.timeout_ms,
                git_sandbox = opts and opts.git_sandbox,
                skynet = opts and opts.skynet,
                launcher = opts and opts.launcher,
            }
        )
        if not ok_co then
            log.failure("agent.git_checkpoint", "rollback checkout target=" .. checkpoint_id .. " bak=" .. backup_id,
                co_err)
            return {
                ok = false,
                partial = true,
                backup_checkpoint_id = backup_id,
                skipped_paths = snap.skipped_paths,
                skipped_total = snap.skipped_total,
                skipped_truncated = snap.skipped_truncated,
                error = "回滚被未备份文件冲突阻止或执行中断，请核查工作区；已保存备份检查点 " .. backup_id,
            }
        end

        -- 4. 写后校验：核对 HEAD 树、同一临时索引树与受控文件 diff-files（assume-unchanged 项自动跳过）。
        local head_tree_after = resolve_ref(project_root, repo_dir, "HEAD", opts, "^{tree}")
        local ok_wt, wt_out = run_git(project_root, repo_dir, { "write-tree" }, {
            index_file = temp_index,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
        local idx_tree_after = ok_wt and wt_out:match("^%s*([0-9a-f]+)%s*$") or nil
        local ok_df, _, df_err = run_git(project_root, repo_dir, { "diff-files", "--quiet" }, {
            index_file = temp_index,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
        if head_tree_after ~= target_tree or idx_tree_after ~= target_tree or not ok_df then
            log.failure(
                "agent.git_checkpoint",
                "rollback verify target=" .. checkpoint_id .. " bak=" .. backup_id,
                tostring(df_err or "post-checkout tree mismatch")
            )
            return {
                ok = false,
                partial = true,
                backup_checkpoint_id = backup_id,
                skipped_paths = snap.skipped_paths,
                skipped_total = snap.skipped_total,
                skipped_truncated = snap.skipped_truncated,
                error = "回滚后状态校验未通过，工作区可能部分完成，请核查文件；已保存备份检查点 " .. backup_id,
            }
        end

        local ok_prune, prune_err = pcall(prune_old_checkpoints, project_root, repo_dir, opts, backup_id)
        if not ok_prune then
            log.failure("agent.git_checkpoint", "rollback prune bak=" .. backup_id, prune_err)
        end
        return {
            ok = true,
            backup_checkpoint_id = backup_id,
            restored_count = restored_count,
            deleted_count = deleted_count,
            tree_id = backup_tree,
            skipped_paths = snap.skipped_paths,
            skipped_total = snap.skipped_total,
            skipped_truncated = snap.skipped_truncated,
        }
    end)
end

---显式删除指定检查点引用（用于工作台任务终结后清理 `wf-<task_id>-base`；若已不存在则幂等成功）。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string
---@param opts table?
---@return boolean
function GitCheckpoint.delete_checkpoint(project_root, repo_dir, checkpoint_id, opts)
    assert(GitCheckpoint.valid_id(checkpoint_id), "无效的检查点标识")
    return with_repo_lock(repo_dir, function()
        if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return true
        end
        cleanup_stale_locks(repo_dir)
        local target_ref = "refs/checkpoints/" .. checkpoint_id
        local existing = resolve_ref(project_root, repo_dir, target_ref, opts, "^{commit}")
        if not existing then
            return true
        end
        local ok_del, _, del_err, _, to_del = run_git(project_root, repo_dir, { "update-ref", "-d", target_ref }, {
            with_work_tree = false,
            timeout_ms = opts and opts.timeout_ms,
            git_sandbox = opts and opts.git_sandbox,
            skynet = opts and opts.skynet,
            launcher = opts and opts.launcher,
        })
        check_git_ok(ok_del, to_del, "删除检查点引用失败", del_err)
        return true
    end)
end

---只读查询指定检查点引用对应的 40 位 Git 树 ID（用于工作台双树幂等回滚锁定目标基准树）。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string
---@param opts table?
---@return string? tree_id
---@return string? err_message
function GitCheckpoint.read_tree_id(project_root, repo_dir, checkpoint_id, opts)
    if not GitCheckpoint.valid_id(checkpoint_id) then
        return nil, "无效的检查点标识"
    end
    return with_repo_lock(repo_dir, function()
        if not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return nil, "目标检查点不存在或已过期"
        end
        local target_ref = "refs/checkpoints/" .. checkpoint_id
        local tree_id = resolve_ref(project_root, repo_dir, target_ref, opts, "^{tree}")
        if not tree_id or not valid_oid(tree_id) then
            return nil, "目标检查点不存在或已过期"
        end
        return tree_id, nil
    end)
end

---只读按统一受控边界计算当前工作区 40 位树 ID（与 `rollback` 内部完全同源，用于工作台双树 4 态恢复核对）。
---@param project_root string
---@param repo_dir string
---@param checkpoint_id string
---@param opts table?
---@return { ok: boolean, current_tree_id?: string, target_tree_id?: string, error?: string }
function GitCheckpoint.inspect_trees(project_root, repo_dir, checkpoint_id, opts)
    if not GitCheckpoint.valid_id(checkpoint_id) then
        return { ok = false, error = "无效的检查点标识" }
    end
    return with_repo_lock(repo_dir, function()
        if lfs.symlinkattributes(project_root, "mode") ~= "directory"
            or not lfs.symlinkattributes(repo_dir .. "/HEAD") then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end
        cleanup_stale_locks(repo_dir)
        ensure_attributes(repo_dir)
        local target_ref = "refs/checkpoints/" .. checkpoint_id
        local target_commit = resolve_ref(project_root, repo_dir, target_ref, opts, "^{commit}")
        local target_tree = target_commit and resolve_ref(project_root, repo_dir, target_ref, opts, "^{tree}") or nil
        if not target_commit or not target_tree then
            return { ok = false, error = "目标检查点不存在或已过期" }
        end
        local temp_index = repo_dir .. "/tmp/inspect.index." .. GitCheckpoint.generate_id("idx")
        local _idx_guard <close> = file_guard(temp_index, true)
        local _ = _idx_guard
        local snap = snapshot_against_target(project_root, repo_dir, target_commit, temp_index, opts)
        return {
            ok = true,
            current_tree_id = snap.tree,
            target_tree_id = target_tree,
            skipped_paths = snap.skipped_paths,
            skipped_total = snap.skipped_total,
            skipped_truncated = snap.skipped_truncated,
        }
    end)
end

return GitCheckpoint
