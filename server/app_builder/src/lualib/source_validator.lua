local AppSourceFilter = require("platform.app_source_filter")
local Frame = require("network.frame")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local stat = require("posix.sys.stat")

local strict = require("cjson").new()
strict.decode_array_with_array_mt(true)

local M = {}

M.MAX_FILES = 1024
M.MAX_FILE_BYTES = 16 * 1024 * 1024
M.MAX_TOTAL_BYTES = 96 * 1024 * 1024
M.MAX_DEPLOY_BYTES = 64 * 1024
M.DEFAULT_GIT_TIMEOUT_MS = 60000

local TOP_LEVEL_DEPLOY_KEYS = {
    schemaVersion = true,
    main = true,
    settings = true,
    sandboxes = true,
}

local MAIN_KEYS = {
    schema = true,
    memoryMiB = true,
    egress = true,
    volume = true,
}

local SETTING_KEYS = {
    title = true,
    default = true,
    secret = true,
    required = true,
}

local FORBIDDEN_MOUNT_ROOTS = {
    "/bin", "/boot", "/client-packages", "/cluster", "/dev", "/etc", "/gitea-admin", "/lib", "/lib64",
    "/manifests", "/mongo-config", "/mongo-secret", "/opt/skynet", "/proc", "/root", "/run", "/sbin",
    "/sys", "/tmp", "/usr", "/var/run",
}

local RESERVED_ENV = {
    APP_ID = true,
    APP_SCHEMA = true,
    APP_SLOT = true,
    APP_REGISTRATION_KEY = true,
    APP_DATABASE_CONFIG = true,
    APP_CENTER_PORT = true,
    APP_CENTER_ADDR = true,
    APP_CLUSTER_PORT = true,
    APP_PROJECT = true,
    APP_IMAGE = true,
    APP_SANDBOX_TOKEN = true,
    APP_DEPLOYER = true,
    APP_BUILDER_ADDR = true,
    PLATFORM_WEB_TARGET = true,
    WEB_ENTRY_PORT = true,
    SANDBOX_MANAGER_ADDR = true,
    SANDBOX_MANAGER_CLUSTER_ADDR = true,
    GATEWAY_CLUSTER_ADDR = true,
    CLUSTER_BIND_HOST = true,
    CORE_NAMESPACE = true,
    APPS_NAMESPACE = true,
    POD_IP = true,
    CRANE_INSECURE = true,
    CRANE_PLATFORM = true,
    NODE_CONTROL_DIR = true,
    SKYNET_CFG_OVERRIDE = true,
    SKYNET_DEBUG_CONSOLE_PORT = true,
    MONGO_HOST = true,
    MONGO_PORT = true,
    MONGO_AUTHDB = true,
    MONGO_DB_NAME = true,
    MONGO_CONFIG_DIR = true,
    MONGO_EGRESS_CIDRS = true,
    MONGO_ROOT_PASSWORD_FILE = true,
    MONGO_INITDB_ROOT_PASSWORD = true,
    MONGO_INITDB_ROOT_PASSWORD_FILE = true,
    DEPLOY_MODE = true,
    GITEA_ADMIN_DIR = true,
    GITEA_URL = true,
    GITEA_ORG = true,
    GITEA_REGISTRY_HOST = true,
    GITEA_INSECURE = true,
    GITEA_EGRESS_CIDRS = true,
    CLUSTER_KEY_FILE = true,
    PATH = true,
    HOME = true,
}

local function is_object(value)
    return type(value) == "table" and getmetatable(value) ~= strict.array_mt
end

function M.ensure_dir(path)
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

function M.remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode ~= "directory" then
        os.remove(path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            M.remove_tree(path .. "/" .. item)
        end
    end
    lfs.rmdir(path)
end

local function write_askpass_script(creds_dir, username, token)
    M.ensure_dir(creds_dir)
    stat.chmod(creds_dir, tonumber("700", 8))
    local user_file = creds_dir .. "/git.user"
    local pass_file = creds_dir .. "/git.pass"
    local askpass = creds_dir .. "/askpass.sh"

    local uf <close> = assert(io.open(user_file, "wb"))
    assert(uf:write(username))
    stat.chmod(user_file, tonumber("600", 8))

    local pf <close> = assert(io.open(pass_file, "wb"))
    assert(pf:write(token))
    stat.chmod(pass_file, tonumber("600", 8))

    local sf <close> = assert(io.open(askpass, "wb"))
    assert(sf:write(
        "#!/bin/sh\n"
        .. "case \"$1\" in\n"
        .. "  *Username*|*username*) cat '" .. user_file .. "' ;;\n"
        .. "  *) cat '" .. pass_file .. "' ;;\n"
        .. "esac\n"
    ))
    stat.chmod(askpass, tonumber("700", 8))
    return askpass
end

local function git_exec(args, opts)
    local full_args = {
        "-c", "protocol.file.allow=never",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.fsmonitor=false",
        "-c", "core.symlinks=false",
    }
    for i = 1, #args do
        full_args[#full_args + 1] = args[i]
    end
    return process_runner.exec_binary("/usr/bin/git", full_args, {
        cwd = opts.cwd,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_GIT_TIMEOUT_MS,
        max_bytes = opts.max_bytes,
        skynet = opts.skynet,
        launcher = opts.launcher,
    })
end

---解析 `git ls-tree -r -l -z <commit_sha>` 输出，返回带 mode、oid、size 与 path 的条目数组。
---每条记录必须以 NUL（\0）结尾，拒绝截断或不完整的输出。
---@param raw string
---@return { mode: string, oid: string, size: integer, path: string }[]
function M.parse_ls_tree_z(raw)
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
        assert(tab, "git ls-tree 记录格式无效")
        local meta = rec:sub(1, tab - 1)
        local path = rec:sub(tab + 1)
        local mode, obj_type, oid, size_str = meta:match("^(%d+)%s+(%S+)%s+([0-9a-f]+)%s+(%S+)$")
        assert(mode and obj_type and oid and size_str, "git ls-tree 元数据无效: " .. meta)
        local size = tonumber(size_str) or 0
        entries[#entries + 1] = {
            mode = mode,
            obj_type = obj_type,
            oid = oid,
            size = size,
            path = path,
        }
    end
    return entries
end

---从 Gitea 裸仓拉取受保护的 main 分支、核验 commit_sha 属于 main 祖先历史，
---再按共享 platform.app_source_filter 白名单提取指定提交的原始 Git blob（不检出工作树，不复制被忽略文件）。
---@param work_dir string
---@param req table
---@param opts table?
---@return { src_dir: string, build_files: string[], ignored_files: string[], total_bytes: integer }
function M.fetch_and_extract(work_dir, req, opts)
    opts = opts or {}
    assert(type(req) == "table", "缺少构建请求")
    local commit_sha = req.commit_sha
    assert(type(commit_sha) == "string" and #commit_sha == 40 and commit_sha:match("^[0-9a-f]+$"),
        "commit_sha 必须是 40 位小写十六进制提交哈希")
    local repo_url = req.repo_url
    assert(type(repo_url) == "string" and repo_url:match("^https?://[^%s%c@]+$"),
        "repo_url 必须是合法的 http/https 仓库地址且不能内嵌凭据")
    if repo_url:sub(1, 8) == "https://" then
        assert(req.gitea_insecure ~= true, "HTTPS Gitea 禁止跳过 TLS 校验")
    end
    local git_user = req.git_username
    local git_token = req.git_token
    assert(type(git_user) == "string" and git_user ~= "", "缺少单仓机器人用户名")
    assert(type(git_token) == "string" and git_token ~= "", "缺少单仓机器人令牌")

    local repo_dir = work_dir .. "/repo.git"
    local src_dir = work_dir .. "/src"
    local creds_dir = work_dir .. "/creds/git"
    M.ensure_dir(repo_dir)
    M.ensure_dir(src_dir)
    stat.chmod(repo_dir, tonumber("700", 8))

    local askpass = write_askpass_script(creds_dir, git_user, git_token)
    local git_env = {
        GIT_TERMINAL_PROMPT = "0",
        GIT_ASKPASS = askpass,
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
        HOME = work_dir .. "/git-home",
        DOCKER_CONFIG = false,
        KUBECONFIG = false,
    }
    if type(req.ca_file) == "string" and req.ca_file ~= "" then
        git_env.GIT_SSL_CAINFO = req.ca_file
    end
    M.ensure_dir(git_env.HOME)

    local exec_opts = {
        env = git_env,
        timeout_ms = opts.git_timeout_ms or M.DEFAULT_GIT_TIMEOUT_MS,
        skynet = opts.skynet,
        launcher = opts.launcher,
    }

    local ok_init, out_init, err_init = git_exec({ "init", "--bare", repo_dir }, exec_opts)
    assert(ok_init, "初始化临时裸仓失败: " .. (err_init ~= "" and err_init or out_init))

    -- 仅拉取受保护主分支 main，绝不拉取非 main 分支或任意未受保护引用。
    local ok_fetch, out_fetch, err_fetch = git_exec({
        "--git-dir=" .. repo_dir,
        "fetch", "--no-tags", "--prune", repo_url,
        "+refs/heads/main:refs/remotes/origin/main",
    }, exec_opts)
    assert(ok_fetch, "拉取应用主分支 main 失败: " .. (err_fetch ~= "" and err_fetch or out_fetch))

    -- 强制校验 commit_sha 必须是受保护 refs/remotes/origin/main 的祖先提交，封堵悬空提交与其他分支提交。
    local ok_anc = git_exec({
        "--git-dir=" .. repo_dir,
        "merge-base", "--is-ancestor", commit_sha, "refs/remotes/origin/main",
    }, exec_opts)
    assert(ok_anc, "目标提交不在受保护的 main 分支历史中，拒绝构建: " .. commit_sha)

    return M.extract_from_bare_repo(repo_dir, commit_sha, src_dir, exec_opts)
end

---直接从已准备好的本地裸仓（方便单测与正式拉取共用）校验并提取指定提交的原始 Git blob。
---@param repo_dir string
---@param commit_sha string
---@param src_dir string
---@param opts table?
---@return { src_dir: string, build_files: string[], ignored_files: string[], total_bytes: integer }
function M.extract_from_bare_repo(repo_dir, commit_sha, src_dir, opts)
    opts = opts or {}
    M.ensure_dir(src_dir)
    local ls_tree_max_bytes = opts.ls_tree_max_bytes or (16 * 1024 * 1024)
    local ok_ls, raw_tree, err_ls = git_exec({
        "--git-dir=" .. repo_dir,
        "ls-tree", "-r", "-l", "-z", commit_sha,
    }, {
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_GIT_TIMEOUT_MS,
        max_bytes = ls_tree_max_bytes + 1,
        skynet = opts.skynet,
        launcher = opts.launcher,
    })
    assert(ok_ls, "列出提交文件树失败: " .. (err_ls ~= "" and err_ls or raw_tree))
    assert(#raw_tree <= ls_tree_max_bytes, "提交文件树输出超出大小上限，拒绝不完整解析")

    local entries = M.parse_ls_tree_z(raw_tree)
    local filtered = AppSourceFilter.filter_git_tree(entries)

    local size_by_path = {}
    for _, item in ipairs(entries) do
        size_by_path[item.path] = item.size
    end

    local total_bytes = 0
    local build_files = {}
    assert(#filtered.build <= M.MAX_FILES, "构建源码文件数量超出上限")
    for _, entry in ipairs(filtered.build) do
        local sz = size_by_path[entry.path] or 0
        assert(sz >= 0 and sz <= M.MAX_FILE_BYTES, "单个源码文件超过 16 MiB 上限: " .. entry.path)
        total_bytes = total_bytes + sz
        assert(total_bytes <= M.MAX_TOTAL_BYTES, "源码提取总大小超出上限")

        local ok_blob, blob, err_blob = git_exec({
            "--git-dir=" .. repo_dir,
            "cat-file", "blob", entry.oid,
        }, {
            env = opts.env,
            timeout_ms = opts.timeout_ms or M.DEFAULT_GIT_TIMEOUT_MS,
            max_bytes = M.MAX_FILE_BYTES + 1,
            skynet = opts.skynet,
            launcher = opts.launcher,
        })
        assert(ok_blob, "读取 Git 原始对象失败 " .. entry.path .. ": " .. tostring(err_blob))
        assert(#blob <= M.MAX_FILE_BYTES, "单个源码文件超过 16 MiB 上限: " .. entry.path)

        local dest = src_dir .. "/" .. entry.path
        local parent = dest:match("^(.+)/[^/]+$")
        if parent then M.ensure_dir(parent) end
        local out <close> = assert(io.open(dest, "wb"))
        assert(out:write(blob))
        assert(out:flush())
        build_files[#build_files + 1] = entry.path
    end

    local ignored_files = {}
    for _, entry in ipairs(filtered.ignored) do
        ignored_files[#ignored_files + 1] = entry.path
    end

    return {
        src_dir = src_dir,
        build_files = build_files,
        ignored_files = ignored_files,
        total_bytes = total_bytes,
    }
end

local function read_regular(path, max_bytes, label)
    local attr = lfs.symlinkattributes(path)
    assert(attr and attr.mode == "file", "缺少必填普通文件 " .. label)
    assert(attr.size > 0 and attr.size <= max_bytes, label .. " 文件大小无效")
    local file <close> = assert(io.open(path, "rb"))
    return assert(file:read("a"))
end

function M.validate_deploy_json(raw)
    local ok, doc = pcall(strict.decode, raw)
    assert(ok and is_object(doc), "deploy.json 必须是有效的 JSON 对象")
    for k in pairs(doc) do
        assert(TOP_LEVEL_DEPLOY_KEYS[k], "deploy.json 包含不支持的字段: " .. tostring(k))
    end
    assert(doc.schemaVersion == 1, "deploy.json schemaVersion 必须为 1")
    assert(doc.sandboxes == nil, "独立业务应用禁止在 deploy.json 中声明 sandboxes")
    assert(is_object(doc.main), "deploy.json 缺少必填的 main 对象")
    for k in pairs(doc.main) do
        assert(MAIN_KEYS[k], "deploy.json main 包含不支持的字段: " .. tostring(k))
    end

    local schema = doc.main.schema
    assert(type(schema) == "string" and #schema >= 7 and #schema <= 128
        and schema:sub(1, 1) ~= "/" and schema:sub(-1) ~= "/"
        and not schema:find("//", 1, true) and schema:sub(-6) == ".proto",
        "deploy.json main.schema 无效")
    for seg in schema:gmatch("[^/]+") do
        assert(seg ~= "." and seg ~= ".." and seg:match("^[A-Za-z0-9._-]+$"),
            "deploy.json main.schema 包含非法路径段: " .. seg)
    end
    if doc.main.memoryMiB ~= nil then
        local mem = doc.main.memoryMiB
        assert(type(mem) == "number" and mem % 1 == 0 and mem >= 64 and mem <= 16384,
            "deploy.json main.memoryMiB 超出范围")
    end
    if doc.main.egress ~= nil then
        assert(type(doc.main.egress) == "boolean", "deploy.json main.egress 必须是布尔值")
    end
    if doc.main.volume ~= nil then
        assert(is_object(doc.main.volume), "deploy.json main.volume 必须是对象")
        for k in pairs(doc.main.volume) do
            assert(k == "mountPath", "deploy.json main.volume 包含不支持的字段: " .. tostring(k))
        end
        local mp = doc.main.volume.mountPath
        assert(type(mp) == "string" and #mp >= 2 and #mp <= 128 and mp:sub(1, 1) == "/"
            and mp:sub(-1) ~= "/" and not mp:find("//", 1, true),
            "deploy.json main.volume.mountPath 无效")
        for seg in mp:gmatch("[^/]+") do
            assert(seg ~= "." and seg ~= ".." and seg:match("^[A-Za-z0-9._-]+$"),
                "deploy.json main.volume.mountPath 包含非法路径段: " .. seg)
        end
        for _, bad in ipairs(FORBIDDEN_MOUNT_ROOTS) do
            assert(mp ~= bad and mp:sub(1, #bad + 1) ~= bad .. "/",
                "deploy.json main.volume.mountPath 不允许挂载系统或平台目录: " .. mp)
        end
    end
    if doc.settings ~= nil then
        assert(is_object(doc.settings), "deploy.json settings 必须是对象")
        local count = 0
        for key, def in pairs(doc.settings) do
            count = count + 1
            assert(count <= 64, "deploy.json settings 数量超过上限")
            assert(type(key) == "string" and #key >= 1 and #key <= 64 and key:match("^[A-Z_][A-Z0-9_]*$"),
                "deploy.json settings 参数名无效: " .. tostring(key))
            assert(not RESERVED_ENV[key] and key:sub(1, 3) ~= "LD_",
                "deploy.json settings 不能覆盖平台保留键: " .. key)
            assert(is_object(def), "deploy.json settings." .. key .. " 必须是对象")
            for sk in pairs(def) do
                assert(SETTING_KEYS[sk], "deploy.json settings." .. key .. " 包含不支持的字段: " .. tostring(sk))
            end
            local tlen = type(def.title) == "string" and utf8.len(def.title)
            assert(tlen and tlen >= 1 and tlen <= 128 and not def.title:find("%c"),
                "deploy.json settings." .. key .. ".title 无效")
            if def.secret ~= nil then assert(type(def.secret) == "boolean", "secret 必须是布尔值") end
            if def.required ~= nil then assert(type(def.required) == "boolean", "required 必须是布尔值") end
            if def.default ~= nil then
                assert(type(def.default) == "string" and #def.default <= 4096
                    and utf8.len(def.default) and not def.default:find("[%z\r\n]"),
                    "default 必须是有效字符串")
                assert(not (def.secret and def.default ~= ""), "机密参数不能声明默认值: " .. key)
            end
        end
    end
    return schema, {
        schema = schema,
        memory_mib = doc.main.memoryMiB or 512,
        egress = doc.main.egress == true,
        volume_mount_path = type(doc.main.volume) == "table" and doc.main.volume.mountPath or nil,
    }
end

---校验提取出的源码元信息（server/VERSION、server/deploy.json、协议入口与服务入口）。
---@param src_dir string
---@param app_id string
---@return { app_id: string, version: string, schema: string, deploy: table, has_client: boolean }
function M.validate_metadata(src_dir, app_id)
    assert(Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id), "应用 ID 无效")
    local version = read_regular(src_dir .. "/server/VERSION", 64, "server/VERSION"):gsub("%s+$", "")
    assert(version:match("^%d+%.%d+%.%d+$"), "server/VERSION 必须是 X.Y.Z 语义化版本")

    local deploy_raw = read_regular(src_dir .. "/server/deploy.json", M.MAX_DEPLOY_BYTES, "server/deploy.json")
    local schema, deploy_summary = M.validate_deploy_json(deploy_raw)

    local proto_file = src_dir .. "/server/proto/" .. schema
    assert(lfs.symlinkattributes(proto_file, "mode") == "file", "缺少 main.schema 指定的协议文件: " .. schema)

    local service_name = app_id:gsub("-", "_")
    local entry_file = src_dir .. "/server/src/service/" .. service_name .. "/init.lua"
    assert(lfs.symlinkattributes(entry_file, "mode") == "file",
        "缺少服务入口文件: server/src/service/" .. service_name .. "/init.lua")

    local has_client = lfs.symlinkattributes(src_dir .. "/client/manifest.json", "mode") == "file"
    return {
        app_id = app_id,
        version = version,
        schema = schema,
        deploy = deploy_summary,
        has_client = has_client,
    }
end

---判断 deploy 声明资源是否超出当前已批准的测试槽额度（超额时直接拦截并返回由 App Center 建额度单）。
---@param deploy table
---@param test_quota table?
---@return boolean
function M.exceeds_test_quota(deploy, test_quota)
    assert(type(deploy) == "table", "缺少 deploy 摘要")
    local q = type(test_quota) == "table" and test_quota or {}
    local max_mem = math.tointeger(q.max_memory_mib) or 512
    local allow_egress = q.allow_egress == true
    local allow_volume = q.allow_volume == true
    if (deploy.memory_mib or 512) > max_mem then
        return true
    end
    if deploy.egress == true and not allow_egress then
        return true
    end
    if type(deploy.volume_mount_path) == "string" and deploy.volume_mount_path ~= "" and not allow_volume then
        return true
    end
    return false
end

return M
