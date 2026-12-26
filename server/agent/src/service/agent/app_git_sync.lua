local filesystem = require("agent_filesystem")
local process_runner = require("helper.process_runner")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")

local M = {}

M.MAX_BUNDLE_BYTES = 512 * 1024 * 1024
M.DEFAULT_TIMEOUT_MS = 120000
M.GIT_SANDBOX_BIN = "/usr/local/libexec/git-sandbox"
M.GIT_BIN = "/usr/bin/git"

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

local function base_git_flags(args)
    local out = {
        "-c", "protocol.file.allow=never",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.fsmonitor=false",
        "-c", "core.symlinks=false",
    }
    for i = 1, #args do
        out[#out + 1] = args[i]
    end
    return out
end

local function exec_git(args, opts)
    return process_runner.exec_binary(opts.git_bin or M.GIT_BIN, base_git_flags(args), {
        cwd = opts.cwd,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
    })
end

local function exec_git_sandboxed(ro_paths, rw_paths, git_args, opts)
    local sandbox_bin = opts.git_sandbox_bin or M.GIT_SANDBOX_BIN
    local argv = {}
    for _, p in ipairs(ro_paths) do
        argv[#argv + 1] = "--ro=" .. p
    end
    for _, p in ipairs(rw_paths) do
        argv[#argv + 1] = "--rw=" .. p
    end
    argv[#argv + 1] = "--"
    argv[#argv + 1] = opts.git_bin or M.GIT_BIN
    for _, item in ipairs(base_git_flags(git_args)) do
        argv[#argv + 1] = item
    end
    return process_runner.exec_binary(sandbox_bin, argv, {
        cwd = opts.cwd,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
    })
end

local function build_remote_env(work_dir, repo_info)
    assert(type(repo_info.repo_url) == "string" and repo_info.repo_url:match("^https?://[^%s%c@]+$"),
        "仓库地址无效或包含内嵌凭据")
    if repo_info.repo_url:sub(1, 8) == "https://" then
        assert(repo_info.gitea_insecure ~= true, "HTTPS Gitea 禁止跳过证书校验")
    end
    assert(type(repo_info.git_username) == "string" and repo_info.git_username ~= "", "缺少仓库机器人用户名")
    assert(type(repo_info.git_token) == "string" and repo_info.git_token ~= "", "缺少仓库机器人令牌")
    local askpass = write_askpass(work_dir .. "/creds", repo_info.git_username, repo_info.git_token)
    local home = work_dir .. "/home"
    ensure_dir(home)
    local env = {
        PATH = "/usr/local/bin:/usr/bin:/bin",
        HOME = home,
        GIT_TERMINAL_PROMPT = "0",
        GIT_ASKPASS = askpass,
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
        DOCKER_CONFIG = false,
        KUBECONFIG = false,
    }
    if type(repo_info.ca_file) == "string" and repo_info.ca_file ~= "" then
        env.GIT_SSL_CAINFO = repo_info.ca_file
    end
    return env
end

local function build_sandbox_env(work_dir)
    local home = work_dir .. "/sb-home"
    ensure_dir(home)
    return {
        PATH = "/usr/local/bin:/usr/bin:/bin",
        HOME = home,
        TMPDIR = home,
        GIT_TERMINAL_PROMPT = "0",
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
        GIT_ASKPASS = false,
        DOCKER_CONFIG = false,
        KUBECONFIG = false,
    }
end

---在主容器私有裸仓验证并解包来自沙盒的 .bundle，确认仅含 refs/heads/main 且历史完整，再推送至远端 main。
---@param project_root string
---@param bundle_rel_path string
---@param repo_info table
---@param opts table?
---@return { commit_sha: string, bundle_bytes: integer }
function M.push_bundle_from_workspace(project_root, bundle_rel_path, repo_info, opts)
    opts = opts or {}
    local max_bytes = opts.max_bundle_bytes or M.MAX_BUNDLE_BYTES
    local work_dir = assert(mkdtemp("/tmp/skynet-git-push-XXXXXX"))
    stat.chmod(work_dir, tonumber("700", 8))
    local cleanup <close> = setmetatable({}, {
        __close = function() remove_tree(work_dir) end,
    })
    local _ = cleanup

    -- 1. 经 agent_filesystem.open_read（O_NOFOLLOW）安全读取工作区 bundle 到主容器私有临时目录，拦截软链攻击。
    local reader <close>, open_err = filesystem.open_read(project_root, bundle_rel_path)
    assert(reader, "读取工作区 git bundle 失败（禁止符号链接）: " .. tostring(open_err or ""))
    local size = assert(math.tointeger(reader:size()), "git bundle 大小无效")
    assert(size > 0, "git bundle 为空，请先在 main 分支提交至少一次变更")
    assert(size <= max_bytes,
        string.format("仓库历史 bundle 体积（%d 字节）超过 512 MiB 总上限，请清理过大二进制历史后再推送", size))

    local local_bundle = work_dir .. "/in.bundle"
    do
        local out <close> = assert(io.open(local_bundle, "wb"))
        local copied = 0
        while true do
            local chunk, read_err = reader:read(65536)
            assert(read_err == nil, "读取工作区 git bundle 失败: " .. tostring(read_err))
            if not chunk or #chunk == 0 then break end
            copied = copied + #chunk
            assert(copied <= max_bytes, "仓库历史 bundle 体积超过 512 MiB 总上限")
            assert(out:write(chunk))
        end
        assert(out:flush())
        stat.chmod(local_bundle, tonumber("600", 8))
    end

    -- 2. 在私有 --bare 裸仓内经 git-sandbox（0 TCP + 隔离文件系统 + 零凭据 env）执行 bundle verify + unbundle。
    local bare_dir = work_dir .. "/bare.git"
    ensure_dir(bare_dir)
    stat.chmod(bare_dir, tonumber("700", 8))
    local sb_env = build_sandbox_env(work_dir)
    local sb_opts = {
        env = sb_env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
        git_sandbox_bin = opts.git_sandbox_bin,
    }

    local ok_init, out_init, err_init = exec_git_sandboxed({}, { bare_dir, sb_env.HOME }, { "init", "--bare", bare_dir },
        sb_opts)
    assert(ok_init, "初始化临时裸仓失败: " .. (err_init ~= "" and err_init or out_init))

    local ok_verify, out_verify, err_verify = exec_git_sandboxed(
        { local_bundle }, { bare_dir, sb_env.HOME },
        { "--git-dir=" .. bare_dir, "bundle", "verify", local_bundle },
        sb_opts
    )
    assert(ok_verify, "校验 git bundle 失败（须为 main 分支全量历史包）: " .. (err_verify ~= "" and err_verify or out_verify))

    local ok_unb, out_unb, err_unb = exec_git_sandboxed(
        { local_bundle }, { bare_dir, sb_env.HOME },
        { "--git-dir=" .. bare_dir, "bundle", "unbundle", local_bundle },
        sb_opts
    )
    assert(ok_unb, "解包 git bundle 到裸仓失败: " .. (err_unb ~= "" and err_unb or out_unb))

    local main_sha = nil
    for line in out_unb:gmatch("[^\r\n]+") do
        local oid, ref = line:match("^([0-9a-f]+)%s+(%S+)$")
        if oid and ref then
            assert(ref == "refs/heads/main" or ref == "HEAD",
                "第一层仅允许推送受保护主分支 main，拒绝包含其他引用的 bundle: " .. ref)
            if ref == "refs/heads/main" then
                main_sha = oid
            end
        end
    end
    assert(type(main_sha) == "string" and #main_sha == 40, "git bundle 缺少 refs/heads/main 引用")

    local ok_ref, out_ref, err_ref = exec_git_sandboxed(
        {}, { bare_dir, sb_env.HOME },
        { "--git-dir=" .. bare_dir, "update-ref", "refs/heads/main", main_sha },
        sb_opts
    )
    assert(ok_ref, "更新临时裸仓 main 引用失败: " .. (err_ref ~= "" and err_ref or out_ref))

    -- 3. 主容器持单仓机器人凭据仅向远端推送 refs/heads/main（禁止强推）。
    local remote_env = build_remote_env(work_dir, repo_info)
    local ok_push, out_push, err_push = exec_git({
        "--git-dir=" .. bare_dir,
        "push", repo_info.repo_url, "refs/heads/main:refs/heads/main",
    }, {
        env = remote_env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
    })
    assert(ok_push, "推送 main 分支到 Gitea 失败: " .. (err_push ~= "" and err_push or out_push))

    return {
        commit_sha = main_sha,
        bundle_bytes = size,
    }
end

---从 Gitea 拉取受保护的 main 分支到主容器私有裸仓；若非空则打包 <=512 MiB .bundle 并经 agent_filesystem 安全提交至工作区。
---@param workspace_root string
---@param project_root string
---@param tasks_rel_dir string
---@param bundle_filename string
---@param repo_info table
---@param opts table?
---@return { empty: boolean, commit_sha: string?, bundle_bytes: integer? }
function M.fetch_bundle_to_workspace(workspace_root, project_root, tasks_rel_dir, bundle_filename, repo_info, opts)
    opts = opts or {}
    local max_bytes = opts.max_bundle_bytes or M.MAX_BUNDLE_BYTES
    local work_dir = assert(mkdtemp("/tmp/skynet-git-fetch-XXXXXX"))
    stat.chmod(work_dir, tonumber("700", 8))
    local cleanup <close> = setmetatable({}, {
        __close = function() remove_tree(work_dir) end,
    })
    local _ = cleanup

    local remote_env = build_remote_env(work_dir, repo_info)
    local remote_opts = {
        env = remote_env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
        git_bin = opts.git_bin,
    }

    -- 1. 先探测远端 main 分支；若为空仓（无 refs/heads/main），直接返回 empty=true，由沙盒 git init -b main。
    local ok_ls, out_ls, err_ls = exec_git({
        "ls-remote", "--heads", repo_info.repo_url, "refs/heads/main",
    }, remote_opts)
    assert(ok_ls, "探测远端 Gitea 仓库失败: " .. (err_ls ~= "" and err_ls or out_ls))
    local remote_sha = out_ls:match("^([0-9a-f]+)%s+refs/heads/main")
    if not remote_sha then
        return { empty = true }
    end

    -- 2. 在私有裸仓拉取 main 并打包全量 HEAD .bundle 到同文件系统暂存目录（避免跨挂载点 EXDEV）。
    local bare_dir = work_dir .. "/bare.git"
    ensure_dir(bare_dir)
    stat.chmod(bare_dir, tonumber("700", 8))
    local ok_init, out_init, err_init = exec_git({ "init", "--bare", bare_dir }, remote_opts)
    assert(ok_init, "初始化临时裸仓失败: " .. (err_init ~= "" and err_init or out_init))

    local ok_fetch, out_fetch, err_fetch = exec_git({
        "--git-dir=" .. bare_dir,
        "fetch", "--no-tags", repo_info.repo_url, "+refs/heads/main:refs/heads/main",
    }, remote_opts)
    assert(ok_fetch, "拉取远端 main 分支失败: " .. (err_fetch ~= "" and err_fetch or out_fetch))

    local ok_rev, out_rev, err_rev = exec_git({
        "--git-dir=" .. bare_dir, "rev-parse", "refs/heads/main",
    }, remote_opts)
    assert(ok_rev, "解析 main 提交失败: " .. (err_rev ~= "" and err_rev or out_rev))
    local head_sha = out_rev:gsub("%s+$", "")

    local staging_root = workspace_root .. "/.skynet-git-staging"
    ensure_dir(staging_root)
    stat.chmod(staging_root, tonumber("700", 8))
    local stage_bundle = string.format("%s/stage-%s-%s.bundle",
        staging_root, head_sha:sub(1, 12), tostring(math.random(100000, 999999)))
    local stage_cleanup <close> = setmetatable({}, {
        __close = function() pcall(os.remove, stage_bundle) end,
    })
    local _ = stage_cleanup

    local ok_create, out_create, err_create = exec_git({
        "--git-dir=" .. bare_dir, "bundle", "create", stage_bundle, "refs/heads/main",
    }, remote_opts)
    assert(ok_create, "打包远端 main bundle 失败: " .. (err_create ~= "" and err_create or out_create))

    local attr = assert(lfs.symlinkattributes(stage_bundle), "暂存 bundle 文件不存在")
    assert(attr.size > 0 and attr.size <= max_bytes,
        string.format("远端仓库历史 bundle 大小（%d 字节）超过 512 MiB 上限", attr.size or 0))

    -- 3. 经 agent_filesystem.commit_file（O_NOFOLLOW + RENAME_NOREPLACE）原子投递至工作区，杜绝软链覆写。
    local ok_commit, commit_err = filesystem.commit_file(
        stage_bundle, project_root, tasks_rel_dir, bundle_filename, { create_only = true }
    )
    assert(ok_commit, "安全投递 bundle 到工作区失败（禁止符号链接或冲突文件）: " .. tostring(commit_err or ""))

    return {
        empty = false,
        commit_sha = head_sha,
        bundle_bytes = attr.size,
    }
end

return M
