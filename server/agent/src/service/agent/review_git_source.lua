local AppSourceFilter = require("platform.app_source_filter")
local process_runner = require("helper.process_runner")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")

local M = {}

M.GIT_BIN = "/usr/bin/git"
M.GIT_SANDBOX_BIN = "/usr/local/libexec/git-sandbox"
M.DEFAULT_TIMEOUT_MS = 60000
-- 与 AiReview 统一唯一上限：单批正文 <= 100 KiB，最多 8 批（总计 <= 800 KiB）。
M.MAX_CHUNK_BYTES = 100 * 1024
M.MAX_CHUNKS = 8
M.MAX_FILE_BYTES = M.MAX_CHUNK_BYTES
M.MAX_TOTAL_BYTES = M.MAX_CHUNK_BYTES * M.MAX_CHUNKS
M.MAX_DIFF_BYTES = 64 * 1024
M.MAX_SKIPPED_SAMPLES = 10
M.MAX_SKIPPED_PATH_BYTES = 128

local function ensure_dir(path)
    local current = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        current = (current == "" or current == "/") and (current .. part) or (current .. "/" .. part)
        local mode = lfs.symlinkattributes(current, "mode")
        if not mode then
            assert(lfs.mkdir(current), "创建目录失败: " .. current)
        elseif mode ~= "directory" then
            error("路径不是目录: " .. current)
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

local function format_numbered_lines(raw)
    if raw == "" then
        return "", 0
    end
    local normalized = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    if normalized:sub(-1) == "\n" then
        normalized = normalized:sub(1, -2)
    end
    local out = {}
    local n = 0
    local pos = 1
    while true do
        local nl = normalized:find("\n", pos, true)
        n = n + 1
        if not nl then
            out[n] = "L" .. n .. ": " .. normalized:sub(pos)
            break
        end
        out[n] = "L" .. n .. ": " .. normalized:sub(pos, nl - 1)
        pos = nl + 1
    end
    return table.concat(out, "\n"), n
end

local function parse_ls_tree_z(raw)
    assert(type(raw) == "string", "git ls-tree 输出无效")
    if raw == "" then
        return {}
    end
    assert(raw:sub(-1) == "\0", "git ls-tree 输出不完整（缺少末尾 NUL 分隔符）")
    local entries = {}
    local pos = 1
    local len = #raw
    while pos <= len do
        local nul = raw:find("\0", pos, true)
        assert(nul, "git ls-tree 输出不完整（缺少末尾 NUL 分隔符）")
        local rec = raw:sub(pos, nul - 1)
        pos = nul + 1
        assert(rec ~= "", "git ls-tree 存在空记录")
        local tab = rec:find("\t", 1, true)
        assert(tab, "git ls-tree 输出格式无效")
        local meta = rec:sub(1, tab - 1)
        local path = rec:sub(tab + 1)
        local mode, obj_type, oid, size_str = meta:match("^(%d+)%s+(%S+)%s+([0-9a-f]+)%s+(%S+)$")
        assert(mode and obj_type and oid and size_str, "git ls-tree 元数据无效")
        entries[#entries + 1] = {
            mode = mode,
            obj_type = obj_type,
            oid = oid,
            size = tonumber(size_str) or 0,
            path = path,
        }
    end
    return entries
end

---解析 `git diff --name-status -z --no-renames` 输出，返回 `{ status, path }[]`；不完整记录返回 nil 以触发安全回退。
local function parse_name_status_z(raw)
    if type(raw) ~= "string" then return nil end
    if raw == "" then return {} end
    if raw:sub(-1) ~= "\0" then return nil end
    local items = {}
    local pos = 1
    local len = #raw
    while pos <= len do
        local nul1 = raw:find("\0", pos, true)
        if not nul1 then return nil end
        local status = raw:sub(pos, nul1 - 1)
        pos = nul1 + 1
        if status == "" then return nil end
        local nul2 = raw:find("\0", pos, true)
        if not nul2 then return nil end
        local path = raw:sub(pos, nul2 - 1)
        pos = nul2 + 1
        if path == "" then return nil end
        items[#items + 1] = { status = status:sub(1, 1), path = path }
    end
    return items
end

local function write_askpass(creds_dir, username, token)
    ensure_dir(creds_dir)
    stat.chmod(creds_dir, tonumber("700", 8))
    local uf_path = creds_dir .. "/user"
    local pf_path = creds_dir .. "/pass"
    local script_path = creds_dir .. "/askpass.sh"

    local uf <close> = assert(io.open(uf_path, "wb"))
    assert(uf:write(username))
    stat.chmod(uf_path, tonumber("600", 8))

    local pf <close> = assert(io.open(pf_path, "wb"))
    assert(pf:write(token))
    stat.chmod(pf_path, tonumber("600", 8))

    local sf <close> = assert(io.open(script_path, "wb"))
    assert(sf:write(
        "#!/bin/sh\n"
        .. "case \"$1\" in\n"
        .. "  *Username*|*username*) cat '" .. uf_path .. "' ;;\n"
        .. "  *) cat '" .. pf_path .. "' ;;\n"
        .. "esac\n"
    ))
    stat.chmod(script_path, tonumber("700", 8))
    return script_path
end

local function git_safe_args(args)
    local full = {
        "-c", "protocol.file.allow=never",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.fsmonitor=false",
        "-c", "core.symlinks=false",
    }
    for i = 1, #args do
        full[#full + 1] = args[i]
    end
    return full
end

local function run_sandboxed_git(repo_dir, home_dir, args, opts)
    local argv = {
        "--ro=" .. repo_dir,
        "--rw=" .. home_dir,
        "--",
        opts.git_bin or M.GIT_BIN,
    }
    for _, item in ipairs(git_safe_args(args)) do
        argv[#argv + 1] = item
    end
    return process_runner.exec_binary(opts.git_sandbox_bin or M.GIT_SANDBOX_BIN, argv, {
        env = {
            PATH = "/usr/local/bin:/usr/bin:/bin",
            HOME = home_dir,
            TMPDIR = home_dir,
            GIT_TERMINAL_PROMPT = "0",
            GIT_CONFIG_NOSYSTEM = "1",
            GIT_CONFIG_GLOBAL = "/dev/null",
            GIT_ASKPASS = false,
            DOCKER_CONFIG = false,
            KUBECONFIG = false,
        },
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        max_bytes = opts.max_bytes,
        skynet = opts.skynet,
        launcher = opts.launcher,
    })
end

local function valid_sha40(value)
    return type(value) == "string" and #value == 40 and value:match("^[0-9a-f]+$") ~= nil
end

---在私有裸仓内尝试基于 base_commit_sha 计算现场增量差异；若基准缺失、非祖先或 diff 超限，返回 nil 以回退全量分批审查。
local function try_build_incremental_plan(repo_dir, work_home, base_sha, head_sha, opts)
    if not valid_sha40(base_sha) then
        return nil
    end
    local name_status_max_bytes = opts.name_status_max_bytes or (2 * 1024 * 1024)
    local sb_opts = {
        timeout_ms = opts.timeout_ms,
        max_bytes = name_status_max_bytes + 1,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
        git_sandbox_bin = opts.git_sandbox_bin,
    }
    local ok_exists = run_sandboxed_git(repo_dir, work_home, {
        "--git-dir=" .. repo_dir, "cat-file", "-e", base_sha .. "^{commit}",
    }, sb_opts)
    if not ok_exists then
        return nil
    end
    local ok_anc = run_sandboxed_git(repo_dir, work_home, {
        "--git-dir=" .. repo_dir, "merge-base", "--is-ancestor", base_sha, head_sha,
    }, sb_opts)
    if not ok_anc then
        return nil
    end

    local ok_ns, raw_ns = run_sandboxed_git(repo_dir, work_home, {
        "--git-dir=" .. repo_dir, "diff", "--name-status", "-z", "--no-renames", base_sha, head_sha,
    }, sb_opts)
    if not ok_ns or #raw_ns > name_status_max_bytes then
        return nil
    end

    local items = parse_name_status_z(raw_ns)
    if not items then
        return nil
    end
    local added, modified, deleted = 0, 0, 0
    local changed_paths = {}
    local changed_present = {}
    for _, item in ipairs(items) do
        if AppSourceFilter.is_reviewable_text(item.path) then
            changed_paths[#changed_paths + 1] = item.path
            if item.status == "A" then
                added = added + 1
                changed_present[item.path] = true
            elseif item.status == "D" then
                deleted = deleted + 1
            else
                modified = modified + 1
                changed_present[item.path] = true
            end
        end
    end
    table.sort(changed_paths)

    local total_changed = added + modified + deleted
    local diff_summary
    if total_changed == 0 then
        diff_summary = string.format("增量对比 %s..%s：可审源码无变更",
            base_sha:sub(1, 8), head_sha:sub(1, 8))
        return {
            base_commit_sha = base_sha,
            diff_summary = diff_summary,
            diff_text = "",
            changed_present = changed_present,
        }
    end

    diff_summary = string.format("增量对比 %s..%s：变更 %d 个文件（+%d / ~%d / -%d）",
        base_sha:sub(1, 8), head_sha:sub(1, 8), total_changed, added, modified, deleted)

    local diff_args = {
        "--git-dir=" .. repo_dir, "diff", "--unified=3", "--no-color", "--no-renames",
        base_sha, head_sha, "--",
    }
    for i = 1, #changed_paths do
        diff_args[#diff_args + 1] = changed_paths[i]
    end
    local max_diff_bytes = opts.max_diff_bytes or M.MAX_DIFF_BYTES
    local ok_diff, diff_text = run_sandboxed_git(repo_dir, work_home, diff_args, {
        timeout_ms = opts.timeout_ms,
        max_bytes = max_diff_bytes + 1,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
        git_sandbox_bin = opts.git_sandbox_bin,
    })
    if not ok_diff or #diff_text > max_diff_bytes or diff_text:find("%z") or not utf8.len(diff_text) then
        -- 增量 diff 过大或不可读取时安全回退到全量分批审查，绝不静默截断遗漏改动。
        return nil
    end

    return {
        base_commit_sha = base_sha,
        diff_summary = diff_summary,
        diff_text = diff_text,
        changed_present = changed_present,
    }
end

---直接从本地裸仓经 git-sandbox 与共享 platform.app_source_filter 读取指定提交的原始明文 Git blob（支持可选安全增量 diff）。
---@param repo_dir string
---@param commit_sha string
---@param opts table?
---@return { review_mode: string, base_commit_sha?: string, diff_summary?: string, diff_text?: string, files: table[], skipped_file_count: integer, skipped_files: string[], total_bytes: integer }
function M.read_commit_from_bare_repo(repo_dir, commit_sha, opts)
    opts = opts or {}
    assert(valid_sha40(commit_sha), "commit_sha 必须是 40 位小写十六进制提交哈希")
    local work_home = assert(mkdtemp("/tmp/skynet-rev-home-XXXXXX"))
    stat.chmod(work_home, tonumber("700", 8))
    local home_guard <close> = setmetatable({}, {
        __close = function() remove_tree(work_home) end,
    })
    local _ = home_guard

    local ls_tree_max_bytes = opts.ls_tree_max_bytes or (16 * 1024 * 1024)
    local ok_ls, raw_tree, err_ls = run_sandboxed_git(repo_dir, work_home, {
        "--git-dir=" .. repo_dir, "ls-tree", "-r", "-l", "-z", commit_sha,
    }, {
        timeout_ms = opts.timeout_ms,
        max_bytes = ls_tree_max_bytes + 1,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
        git_sandbox_bin = opts.git_sandbox_bin,
    })
    assert(ok_ls, "列出待审提交文件树失败: " .. (err_ls ~= "" and err_ls or raw_tree))
    assert(#raw_tree <= ls_tree_max_bytes, "待审提交文件树输出超出大小上限，拒绝不完整解析")

    local entries = parse_ls_tree_z(raw_tree)
    local filtered = AppSourceFilter.filter_git_tree(entries)
    local size_by_path = {}
    for _, item in ipairs(entries) do
        size_by_path[item.path] = item.size
    end

    local inc = try_build_incremental_plan(repo_dir, work_home, opts.base_commit_sha, commit_sha, opts)
    local target_entries = filtered.reviewable
    if inc then
        target_entries = {}
        for _, entry in ipairs(filtered.reviewable) do
            if inc.changed_present[entry.path] then
                target_entries[#target_entries + 1] = entry
            end
        end
    end

    local max_file_bytes = opts.max_file_bytes or M.MAX_FILE_BYTES
    local max_total_bytes = opts.max_total_bytes or M.MAX_TOTAL_BYTES
    local max_samples = opts.max_skipped_samples or M.MAX_SKIPPED_SAMPLES
    local max_path_bytes = opts.max_skipped_path_bytes or M.MAX_SKIPPED_PATH_BYTES

    local files = {}
    local skipped_count = 0
    local skipped_files = {}
    local total_bytes = 0

    local function record_skipped(rel)
        skipped_count = skipped_count + 1
        if #skipped_files < max_samples then
            skipped_files[#skipped_files + 1] = AppSourceFilter.truncate_path(rel, max_path_bytes)
        end
    end

    for _, entry in ipairs(target_entries) do
        local sz = size_by_path[entry.path] or 0
        if sz > max_file_bytes or total_bytes + sz > max_total_bytes then
            record_skipped(entry.path)
        else
            local ok_blob, blob, err_blob = run_sandboxed_git(repo_dir, work_home, {
                "--git-dir=" .. repo_dir, "cat-file", "blob", entry.oid,
            }, {
                timeout_ms = opts.timeout_ms,
                max_bytes = max_file_bytes + 1,
                skynet = opts.skynet,
                launcher = opts.launcher,
                git_bin = opts.git_bin,
                git_sandbox_bin = opts.git_sandbox_bin,
            })
            assert(ok_blob, "读取待审源码对象失败 " .. entry.path .. ": " .. tostring(err_blob))
            if #blob > max_file_bytes or blob:find("%z") or not utf8.len(blob) then
                record_skipped(entry.path)
            else
                local content, line_count = format_numbered_lines(blob)
                if #content > max_file_bytes or total_bytes + #content > max_total_bytes then
                    record_skipped(entry.path)
                else
                    total_bytes = total_bytes + #content
                    files[#files + 1] = {
                        path = entry.path,
                        line_count = line_count,
                        content = content,
                    }
                end
            end
        end
    end

    return {
        review_mode = inc and "incremental" or "full",
        base_commit_sha = inc and inc.base_commit_sha or nil,
        diff_summary = inc and inc.diff_summary or nil,
        diff_text = inc and inc.diff_text or nil,
        files = files,
        skipped_file_count = skipped_count,
        skipped_files = skipped_files,
        total_bytes = total_bytes,
    }
end

---从 Gitea 私有裸仓直接拉取受保护 main 并读取 commit_sha 原始明文源码供 AI 审查（Gitea 故障抛可重试错误，绝不判 pass）。
---@param task { repo_url: string, git_username: string, git_token: string, commit_sha: string, base_commit_sha?: string, gitea_insecure?: boolean, ca_file?: string }
---@param opts table?
---@return { review_mode: string, base_commit_sha?: string, diff_summary?: string, diff_text?: string, files: table[], skipped_file_count: integer, skipped_files: string[], total_bytes: integer }
function M.collect(task, opts)
    opts = opts or {}
    assert(type(task) == "table", "缺少审查取码任务")
    assert(type(task.repo_url) == "string" and task.repo_url:match("^https?://[^%s%c@]+$"),
        "审查仓库地址无效")
    if task.repo_url:sub(1, 8) == "https://" then
        assert(task.gitea_insecure ~= true, "HTTPS Gitea 禁止跳过证书校验")
    end
    assert(type(task.git_username) == "string" and task.git_username ~= "", "缺少单仓凭据用户名")
    assert(type(task.git_token) == "string" and task.git_token ~= "", "缺少单仓凭据令牌")
    assert(valid_sha40(task.commit_sha), "缺少有效的 40 位 commit_sha")

    local work_dir = assert(mkdtemp("/tmp/skynet-review-git-XXXXXX"))
    stat.chmod(work_dir, tonumber("700", 8))
    local cleanup <close> = setmetatable({}, {
        __close = function() remove_tree(work_dir) end,
    })
    local _ = cleanup

    local repo_dir = work_dir .. "/bare.git"
    local home_dir = work_dir .. "/home"
    ensure_dir(repo_dir)
    ensure_dir(home_dir)
    stat.chmod(repo_dir, tonumber("700", 8))
    local askpass = write_askpass(work_dir .. "/creds", task.git_username, task.git_token)

    local env = {
        PATH = "/usr/local/bin:/usr/bin:/bin",
        HOME = home_dir,
        GIT_TERMINAL_PROMPT = "0",
        GIT_ASKPASS = askpass,
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
        DOCKER_CONFIG = false,
        KUBECONFIG = false,
    }
    if type(task.ca_file) == "string" and task.ca_file ~= "" then
        env.GIT_SSL_CAINFO = task.ca_file
    end

    local exec_opts = {
        env = env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
    }
    local git_bin = opts.git_bin or M.GIT_BIN

    local ok_init, out_init, err_init = process_runner.exec_binary(git_bin, git_safe_args({ "init", "--bare", repo_dir }),
        exec_opts)
    assert(ok_init, "初始化审查临时裸仓失败: " .. (err_init ~= "" and err_init or out_init))

    local ok_fetch, out_fetch, err_fetch = process_runner.exec_binary(git_bin, git_safe_args({
        "--git-dir=" .. repo_dir, "fetch", "--no-tags", task.repo_url, "+refs/heads/main:refs/remotes/origin/main",
    }), exec_opts)
    assert(ok_fetch, "从 Gitea 拉取待审源码失败（请稍后重试）: " .. (err_fetch ~= "" and err_fetch or out_fetch))

    local ok_anc = process_runner.exec_binary(git_bin, git_safe_args({
        "--git-dir=" .. repo_dir, "merge-base", "--is-ancestor", task.commit_sha, "refs/remotes/origin/main",
    }), exec_opts)
    assert(ok_anc, "待审提交不在受保护的 main 分支历史中: " .. task.commit_sha)

    local read_opts = {}
    for k, v in pairs(opts) do read_opts[k] = v end
    if read_opts.base_commit_sha == nil then
        read_opts.base_commit_sha = task.base_commit_sha
    end
    return M.read_commit_from_bare_repo(repo_dir, task.commit_sha, read_opts)
end

return M
