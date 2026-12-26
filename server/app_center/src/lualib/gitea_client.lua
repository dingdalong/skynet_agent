local crypto = require("helper.crypto")
local HttpClient = require("helper.http_client")

local GiteaClient = {}

GiteaClient.DEFAULT_TIMEOUT_MS = 15000
GiteaClient.READERS_TEAM_NAME = "skynet-package-readers"
GiteaClient.WRITERS_TEAM_NAME = "skynet-package-writers"

---计算平台实例短哈希，用于隔离多平台实例共享同一外部 Gitea 时的机器人命名空间。
---@param project string
---@param core_namespace string
---@return string
function GiteaClient.instance_hash(project, core_namespace)
    assert(type(project) == "string" and project ~= "", "缺少 project")
    assert(type(core_namespace) == "string" and core_namespace ~= "", "缺少 core_namespace")
    return crypto.sha256_hex(project .. ":" .. core_namespace):sub(1, 8)
end

---@param inst string
---@return string
function GiteaClient.pull_bot_name(inst)
    return "bot-pull-" .. assert(inst)
end

---@param inst string
---@return string
function GiteaClient.push_bot_name(inst)
    return "bot-push-" .. assert(inst)
end

---@param inst string
---@param app_id string
---@return string
function GiteaClient.app_bot_name(inst, app_id)
    assert(type(app_id) == "string" and app_id ~= "", "缺少 app_id")
    return "bot-" .. assert(inst) .. "-" .. crypto.sha256_hex(app_id):sub(1, 12)
end

---@param url string
---@return string
local function trim_slash(url)
    assert(type(url) == "string" and url ~= "", "缺少 Gitea 地址")
    return (url:gsub("/+$", ""))
end

---@param value string
---@return string
local function url_encode(value)
    return (tostring(value):gsub("([^%w%-_%.~])", function(ch)
        return string.format("%%%02X", ch:byte())
    end))
end

---@param cfg table
---@return string
local function admin_auth_header(cfg)
    if type(cfg.token) == "string" and cfg.token ~= "" then
        return "token " .. cfg.token
    end
    if type(cfg.username) == "string" and cfg.username ~= ""
        and type(cfg.password) == "string" and cfg.password ~= "" then
        return HttpClient.basic_auth(cfg.username, cfg.password)
    end
    error("缺少 Gitea 管理员凭据（token 或 username/password）")
end

---@param http table
---@param cfg table
---@param method string
---@param path string
---@param body any
---@param auth_override string?
---@return table
local function api_call(http, cfg, method, path, body, auth_override)
    local url = trim_slash(cfg.url) .. path
    local ok, res = http.request_json({
        method = method,
        url = url,
        headers = {
            Authorization = auth_override or admin_auth_header(cfg),
        },
        json = body,
        timeout_ms = cfg.timeout_ms or GiteaClient.DEFAULT_TIMEOUT_MS,
        ca_file = cfg.ca_file,
    })
    assert(ok, "请求 Gitea 失败（" .. method .. " " .. path .. "）: " .. tostring(res))
    return res
end

---@param res table
---@param action string
local function assert_status(res, allowed, action)
    for _, code in ipairs(allowed) do
        if res.status == code then
            return
        end
    end
    local msg = type(res.json) == "table" and type(res.json.message) == "string" and res.json.message or ""
    error(string.format("%s失败（HTTP %d%s）", action, tonumber(res.status) or 0,
        msg ~= "" and (": " .. msg) or ""), 0)
end

---@param http table
---@param cfg table
---@param org string
---@param team_spec table
---@return integer team_id
local function ensure_team(http, cfg, org, team_spec)
    local list_res = api_call(http, cfg, "GET", "/api/v1/orgs/" .. url_encode(org) .. "/teams")
    assert_status(list_res, { 200 }, "查询 Gitea 组织团队")
    if type(list_res.json) == "table" then
        for _, team in ipairs(list_res.json) do
            if type(team) == "table" and team.name == team_spec.name then
                return assert(math.tointeger(team.id), "Gitea 团队缺少有效 ID")
            end
        end
    end
    local create_res = api_call(http, cfg, "POST", "/api/v1/orgs/" .. url_encode(org) .. "/teams", team_spec)
    assert_status(create_res, { 201 }, "创建 Gitea 组织团队 " .. team_spec.name)
    assert(type(create_res.json) == "table", "创建 Gitea 组织团队响应无效")
    return assert(math.tointeger(create_res.json.id), "新建 Gitea 组织团队缺少有效 ID")
end

---校验或创建专用私有组织与包只读/包读写两个团队（外部组织非 private 一律强拒）。
---@param cfg table
---@param opts { http?: table, expected_org_id?: integer }?
---@return { org: string, org_id: integer, readers_team_id: integer, writers_team_id: integer }
function GiteaClient.ensure_org_and_teams(cfg, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    local org = assert(type(cfg.org) == "string" and cfg.org ~= "" and cfg.org, "缺少 Gitea 组织名")

    local get_res = api_call(http, cfg, "GET", "/api/v1/orgs/" .. url_encode(org))
    local org_id
    if get_res.status == 200 then
        assert(type(get_res.json) == "table", "查询 Gitea 组织响应无效")
        assert(get_res.json.visibility == "private",
            "Gitea 平台专属组织必须是私有组织（visibility=private），当前=" .. tostring(get_res.json.visibility))
        org_id = assert(math.tointeger(get_res.json.id), "Gitea 组织缺少有效 ID")
        if opts.expected_org_id ~= nil then
            assert(org_id == opts.expected_org_id,
                string.format("Gitea 组织归属 ID 不匹配（期望=%s 实际=%s）",
                    tostring(opts.expected_org_id), tostring(org_id)))
        end
    elseif get_res.status == 404 then
        local create_res = api_call(http, cfg, "POST", "/api/v1/orgs", {
            username = org,
            visibility = "private",
        })
        assert_status(create_res, { 201 }, "创建 Gitea 私有组织 " .. org)
        assert(type(create_res.json) == "table", "创建 Gitea 组织响应无效")
        org_id = assert(math.tointeger(create_res.json.id), "新建 Gitea 组织缺少有效 ID")
    else
        assert_status(get_res, { 200, 404 }, "查询 Gitea 组织 " .. org)
    end

    local readers_team_id = ensure_team(http, cfg, org, {
        name = GiteaClient.READERS_TEAM_NAME,
        permission = "read",
        includes_all_repositories = true,
        units_map = { ["repo.packages"] = "read" },
    })
    local writers_team_id = ensure_team(http, cfg, org, {
        name = GiteaClient.WRITERS_TEAM_NAME,
        permission = "write",
        includes_all_repositories = true,
        units_map = { ["repo.packages"] = "write" },
    })
    return {
        org = org,
        org_id = org_id,
        readers_team_id = readers_team_id,
        writers_team_id = writers_team_id,
    }
end

---三类机器人共用的创建/归属核对/先删重名再 Basic Auth 签发最小作用域令牌流程。
---若目标用户名已存在但未持有匹配的 expected_user_id，立即拒绝接管（不改密码、不删令牌）。
---@param cfg table
---@param spec { username: string, expected_user_id?: integer, token_name: string, scopes: string[], team_id?: integer, on_user_created?: fun(user_id: integer), http?: table }
---@return { user_id: integer, username: string, token: string }
function GiteaClient.ensure_bot_with_token(cfg, spec)
    local http = spec.http or HttpClient
    local username = assert(type(spec.username) == "string" and spec.username ~= "" and spec.username,
        "缺少机器人用户名")
    local token_name = assert(type(spec.token_name) == "string" and spec.token_name ~= "" and spec.token_name,
        "缺少令牌名称")
    assert(type(spec.scopes) == "table" and #spec.scopes > 0, "缺少令牌权限作用域")

    local temp_password = "SkynetBot_" .. crypto.random_hex(24)
    local email = username .. "@skynet.local"
    local user_id

    local get_res = api_call(http, cfg, "GET", "/api/v1/users/" .. url_encode(username))
    if get_res.status == 200 then
        assert(type(get_res.json) == "table", "查询 Gitea 机器人响应无效")
        local found_id = assert(math.tointeger(get_res.json.id), "Gitea 机器人缺少有效 ID")
        if spec.expected_user_id == nil or found_id ~= spec.expected_user_id then
            error("Gitea 已存在未知同名账号，拒绝接管: " .. username, 0)
        end
        user_id = found_id
        local patch_res = api_call(http, cfg, "PATCH", "/api/v1/admin/users/" .. url_encode(username), {
            login_name = username,
            source_id = 0,
            email = email,
            password = temp_password,
            must_change_password = false,
            active = true,
        })
        assert_status(patch_res, { 200 }, "重置归属机器人临时密码 " .. username)
    elseif get_res.status == 404 then
        local create_res = api_call(http, cfg, "POST", "/api/v1/admin/users", {
            username = username,
            email = email,
            password = temp_password,
            must_change_password = false,
            send_notify = false,
        })
        assert_status(create_res, { 201 }, "创建 Gitea 机器人账号 " .. username)
        assert(type(create_res.json) == "table", "创建 Gitea 机器人响应无效")
        user_id = assert(math.tointeger(create_res.json.id), "新建 Gitea 机器人缺少有效 ID")
        if type(spec.on_user_created) == "function" then
            local ok_save, save_err = pcall(spec.on_user_created, user_id)
            if not ok_save then
                -- 归属 ID 落库失败时立即清理刚新建的机器人账号，避免下次重试因缺归属记录被永久判为“未知同名账号，拒绝接管”。
                local ok_del, del_res = pcall(api_call, http, cfg, "DELETE",
                    "/api/v1/admin/users/" .. url_encode(username) .. "?purge=true")
                if not ok_del or type(del_res) ~= "table"
                    or (del_res.status ~= 204 and del_res.status ~= 404) then
                    local del_reason = ok_del
                        and ("HTTP " .. tostring(type(del_res) == "table" and del_res.status or 0))
                        or tostring(del_res)
                    error(string.format("%s（自动回滚新建 Gitea 账号失败[%s]，请人工删除 Gitea 账号 %s 后重试）",
                        tostring(save_err), del_reason, username), 0)
                end
                error(save_err, 0)
            end
        end
    else
        assert_status(get_res, { 200, 404 }, "查询 Gitea 机器人账号 " .. username)
    end

    if spec.team_id ~= nil then
        local member_res = api_call(
            http,
            cfg,
            "PUT",
            string.format("/api/v1/teams/%d/members/%s", assert(math.tointeger(spec.team_id)), url_encode(username))
        )
        assert_status(member_res, { 204 }, "将机器人加入 Gitea 团队 " .. username)
    end

    -- 使用机器人自身 Basic Auth 签发受限作用域令牌；重试前先删除同名旧令牌，避免 Gitea 返回 400。
    local bot_auth = HttpClient.basic_auth(username, temp_password)
    local tok_list = api_call(http, cfg, "GET", "/api/v1/users/" .. url_encode(username) .. "/tokens", nil, bot_auth)
    assert_status(tok_list, { 200 }, "查询机器人已有令牌 " .. username)
    if type(tok_list.json) == "table" then
        for _, item in ipairs(tok_list.json) do
            if type(item) == "table" and item.name == token_name and math.tointeger(item.id) then
                local del_res = api_call(
                    http,
                    cfg,
                    "DELETE",
                    string.format("/api/v1/users/%s/tokens/%d", url_encode(username), math.tointeger(item.id)),
                    nil,
                    bot_auth
                )
                assert_status(del_res, { 204, 404 }, "删除机器人同名旧令牌 " .. username)
            end
        end
    end

    local issue_res = api_call(http, cfg, "POST", "/api/v1/users/" .. url_encode(username) .. "/tokens", {
        name = token_name,
        scopes = spec.scopes,
    }, bot_auth)
    assert_status(issue_res, { 201 }, "签发机器人受限令牌 " .. username)
    assert(type(issue_res.json) == "table" and type(issue_res.json.sha1) == "string" and issue_res.json.sha1 ~= "",
        "Gitea 签发令牌未返回 sha1 值")

    return {
        user_id = user_id,
        username = username,
        token = issue_res.json.sha1,
    }
end

---初始化或校验平台级组织包只读机器人（bot-pull-<inst>）与包读写机器人（bot-push-<inst>）。
---@param cfg table
---@param inst string
---@param existing table?
---@param opts { http?: table, on_progress?: fun(state: table) }?
---@return table
function GiteaClient.ensure_platform_bots(cfg, inst, existing, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    local org_info = GiteaClient.ensure_org_and_teams(cfg, {
        http = http,
        expected_org_id = type(existing) == "table" and existing.org_id or nil,
    })
    local state = {
        inst = inst,
        org = org_info.org,
        org_id = org_info.org_id,
        readers_team_id = org_info.readers_team_id,
        writers_team_id = org_info.writers_team_id,
        pull_bot = type(existing) == "table" and type(existing.pull_bot) == "table"
            and table.deep_copy(existing.pull_bot) or nil,
        push_bot = type(existing) == "table" and type(existing.push_bot) == "table"
            and table.deep_copy(existing.push_bot) or nil,
    }
    local function report_progress()
        if type(opts.on_progress) == "function" then
            opts.on_progress(table.deep_copy(state))
        end
    end
    report_progress()

    local pull_bot = GiteaClient.ensure_bot_with_token(cfg, {
        http = http,
        username = GiteaClient.pull_bot_name(inst),
        expected_user_id = state.pull_bot and state.pull_bot.user_id or nil,
        token_name = "skynet-pull",
        scopes = { "read:package" },
        team_id = org_info.readers_team_id,
        on_user_created = function(uid)
            state.pull_bot = { user_id = uid, username = GiteaClient.pull_bot_name(inst) }
            report_progress()
        end,
    })
    state.pull_bot = pull_bot
    report_progress()

    local push_bot = GiteaClient.ensure_bot_with_token(cfg, {
        http = http,
        username = GiteaClient.push_bot_name(inst),
        expected_user_id = state.push_bot and state.push_bot.user_id or nil,
        token_name = "skynet-push",
        scopes = { "write:package" },
        team_id = org_info.writers_team_id,
        on_user_created = function(uid)
            state.push_bot = { user_id = uid, username = GiteaClient.push_bot_name(inst) }
            report_progress()
        end,
    })
    state.push_bot = push_bot
    report_progress()
    return state
end

---为受保护主分支 main 启用分支保护（允许正常追加推送、禁止强推与删除分支，首次业务推送前生效）。
---@param http table
---@param cfg table
---@param org string
---@param repo string
local function ensure_main_branch_protection(http, cfg, org, repo)
    local path = string.format("/api/v1/repos/%s/%s/branch_protections", url_encode(org), url_encode(repo))
    local get_res = api_call(http, cfg, "GET", path .. "/main")
    if get_res.status == 200 then
        local patch_res = api_call(http, cfg, "PATCH", path .. "/main", {
            enable_push = true,
            enable_push_whitelist = false,
            enable_force_push = false,
            enable_force_push_allowlist = false,
            block_on_rejected_reviews = false,
            block_on_official_review_requests = false,
            block_on_outdated_branch = false,
            dismiss_stale_approvals = false,
            require_signed_commits = false,
        })
        assert_status(patch_res, { 200 }, "更新 main 分支保护规则")
        return
    end
    assert_status(get_res, { 404 }, "查询 main 分支保护规则")
    local create_res = api_call(http, cfg, "POST", path, {
        branch_name = "main",
        rule_name = "main",
        enable_push = true,
        enable_push_whitelist = false,
        enable_force_push = false,
        enable_force_push_allowlist = false,
        block_on_rejected_reviews = false,
        block_on_official_review_requests = false,
        block_on_outdated_branch = false,
        dismiss_stale_approvals = false,
        require_signed_commits = false,
    })
    assert_status(create_res, { 201 }, "创建 main 分支保护规则")
end

---基于当前可信 Gitea 配置地址与已确认归属的组织、仓库名拼装仓库地址，绝不复用历史上固化的旧 URL。
---@param cfg table
---@param git_repo table
---@return string
function GiteaClient.repo_clone_url(cfg, git_repo)
    assert(type(cfg) == "table" and type(cfg.url) == "string" and cfg.url ~= "", "缺少当前 Gitea 服务地址")
    assert(type(git_repo) == "table", "缺少应用 Gitea 仓库元数据")
    local org = assert(type(git_repo.org) == "string" and git_repo.org ~= "" and git_repo.org, "缺少应用 Gitea 组织名")
    local repo = assert(type(git_repo.repo) == "string" and git_repo.repo ~= "" and git_repo.repo, "缺少应用 Gitea 仓库名")
    assert(not org:find("[/%s%c@]") and not repo:find("[/%s%c@]"), "应用 Gitea 组织或仓库名无效")
    if type(cfg.org) == "string" and cfg.org ~= "" then
        assert(org == cfg.org, "应用 Gitea 组织名与当前平台配置不一致")
    end
    return trim_slash(cfg.url) .. "/" .. org .. "/" .. repo .. ".git"
end

---批准立项时为业务子应用幂等建私有仓、启用受保护 main 分支并签发单仓读写机器人凭据。
---@param cfg table
---@param app_id string
---@param inst string
---@param existing table?
---@param opts { http?: table, on_progress?: fun(git_repo: table) }?
---@return table git_repo
function GiteaClient.provision_app_repo(cfg, app_id, inst, existing, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    local org_info = GiteaClient.ensure_org_and_teams(cfg, {
        http = http,
        expected_org_id = type(existing) == "table" and existing.org_id or nil,
    })
    local org = org_info.org
    local repo_name = assert(type(app_id) == "string" and app_id ~= "" and app_id, "缺少 app_id")
    local state = {
        org = org,
        org_id = org_info.org_id,
        repo = repo_name,
        repo_id = type(existing) == "table" and existing.repo_id or nil,
        bot_username = GiteaClient.app_bot_name(inst, app_id),
        bot_user_id = type(existing) == "table" and existing.bot_user_id or nil,
        bot_token = type(existing) == "table" and existing.bot_token or nil,
    }
    local function report_progress()
        if type(opts.on_progress) == "function" then
            opts.on_progress(table.deep_copy(state))
        end
    end

    local repo_get = api_call(http, cfg, "GET",
        string.format("/api/v1/repos/%s/%s", url_encode(org), url_encode(repo_name)))
    if repo_get.status == 200 then
        assert(type(repo_get.json) == "table", "查询 Gitea 仓库响应无效")
        local found_repo_id = assert(math.tointeger(repo_get.json.id), "Gitea 仓库缺少有效 ID")
        if state.repo_id == nil or found_repo_id ~= state.repo_id then
            error("Gitea 组织内已存在未知同名仓库，拒绝接管: " .. org .. "/" .. repo_name, 0)
        end
        assert(repo_get.json.private == true, "子应用 Git 仓库必须为私有仓库")
    elseif repo_get.status == 404 then
        local create_res = api_call(http, cfg, "POST", "/api/v1/orgs/" .. url_encode(org) .. "/repos", {
            name = repo_name,
            private = true,
            auto_init = false,
            default_branch = "main",
        })
        assert_status(create_res, { 201 }, "创建子应用私有仓库 " .. org .. "/" .. repo_name)
        assert(type(create_res.json) == "table", "创建子应用仓库响应无效")
        state.repo_id = assert(math.tointeger(create_res.json.id), "新建子应用仓库缺少有效 ID")
        local ok_save, save_err = pcall(report_progress)
        if not ok_save then
            -- 归属 ID 落库失败时立即清理刚新建的空仓库，避免下次重试因缺 repo_id 被永久判为“未知同名仓库，拒绝接管”。
            local ok_del, del_res = pcall(api_call, http, cfg, "DELETE",
                string.format("/api/v1/repos/%s/%s", url_encode(org), url_encode(repo_name)))
            if not ok_del or type(del_res) ~= "table"
                or (del_res.status ~= 204 and del_res.status ~= 404) then
                local del_reason = ok_del
                    and ("HTTP " .. tostring(type(del_res) == "table" and del_res.status or 0))
                    or tostring(del_res)
                error(string.format("%s（自动回滚新建 Gitea 仓库失败[%s]，请人工删除 Gitea 仓库 %s/%s 后重试）",
                    tostring(save_err), del_reason, org, repo_name), 0)
            end
            error(save_err, 0)
        end
    else
        assert_status(repo_get, { 200, 404 }, "查询子应用仓库 " .. org .. "/" .. repo_name)
    end

    -- 在首次业务推送前即启用 main 分支保护（允许追加推送，禁止强推与删除分支）。
    ensure_main_branch_protection(http, cfg, org, repo_name)

    local bot = GiteaClient.ensure_bot_with_token(cfg, {
        http = http,
        username = state.bot_username,
        expected_user_id = state.bot_user_id,
        token_name = "skynet-repo",
        scopes = { "write:repository" },
        on_user_created = function(uid)
            state.bot_user_id = uid
            report_progress()
        end,
    })
    state.bot_user_id = bot.user_id
    state.bot_token = bot.token
    report_progress()

    local collab_res = api_call(
        http,
        cfg,
        "PUT",
        string.format("/api/v1/repos/%s/%s/collaborators/%s",
            url_encode(org), url_encode(repo_name), url_encode(bot.username)),
        { permission = "write" }
    )
    assert_status(collab_res, { 204 }, "授予单仓机器人写权限 " .. bot.username)
    return state
end

---删除指定应用在 Gitea 组织下的单个 OCI 镜像版本（精准单点清理失引测试/历史镜像）。
---@param cfg table
---@param package_name string
---@param tag_or_version string
---@param opts { http?: table }?
---@return boolean deleted
function GiteaClient.delete_oci_package_version(cfg, package_name, tag_or_version, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    local org = assert(type(cfg.org) == "string" and cfg.org ~= "" and cfg.org, "缺少 Gitea 组织名")
    assert(type(package_name) == "string" and package_name ~= "", "缺少包名")
    assert(type(tag_or_version) == "string" and tag_or_version ~= "", "缺少包版本标识")
    local del_res = api_call(
        http,
        cfg,
        "DELETE",
        string.format("/api/v1/packages/%s/container/%s/%s",
            url_encode(org), url_encode(package_name), url_encode(tag_or_version))
    )
    assert_status(del_res, { 204, 404 }, "删除 Gitea OCI 镜像版本 " .. package_name .. ":" .. tag_or_version)
    return del_res.status == 204
end

---彻底下架时先前置核对组织、Git 仓库与单仓机器人的全部归属 ID，全部通过后才开始删除 OCI 镜像包、仓库与机器人。
---@param cfg table
---@param git_repo table
---@param opts { http?: table, max_package_rounds?: integer }?
function GiteaClient.remove_app_resources(cfg, git_repo, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    assert(type(git_repo) == "table", "缺少 git_repo 元数据")
    local org = assert(type(git_repo.org) == "string" and git_repo.org ~= "" and git_repo.org, "缺少组织名")
    local repo = assert(type(git_repo.repo) == "string" and git_repo.repo ~= "" and git_repo.repo, "缺少仓库名")

    -- 阶段 1：前置只读核对组织、仓库与机器人归属 ID；任一归属缺失或不匹配时零删除直接报错。
    local expected_org_id = assert(math.tointeger(git_repo.org_id),
        "缺少 Gitea 组织归属 ID（org_id），拒绝在归属不明状态下执行下架删除")
    local org_exists = false
    local org_res = api_call(http, cfg, "GET", "/api/v1/orgs/" .. url_encode(org))
    if org_res.status == 200 then
        assert(type(org_res.json) == "table" and math.tointeger(org_res.json.id) == expected_org_id,
            "Gitea 组织归属 ID 不匹配，停止下架删除")
        org_exists = true
    elseif org_res.status == 404 then
        org_exists = false
    else
        assert_status(org_res, { 200, 404 }, "核对 Gitea 组织归属")
    end

    local repo_exists = false
    local repo_get = api_call(http, cfg, "GET",
        string.format("/api/v1/repos/%s/%s", url_encode(org), url_encode(repo)))
    if repo_get.status == 200 then
        assert(type(repo_get.json) == "table" and git_repo.repo_id ~= nil
            and math.tointeger(repo_get.json.id) == git_repo.repo_id,
            "Gitea 仓库归属 ID 不匹配，拒绝误删: " .. org .. "/" .. repo)
        repo_exists = true
    else
        assert_status(repo_get, { 200, 404 }, "核对子应用 Git 仓库归属")
    end

    local bot_exists = false
    if type(git_repo.bot_username) == "string" and git_repo.bot_username ~= "" then
        local bot_get = api_call(http, cfg, "GET", "/api/v1/users/" .. url_encode(git_repo.bot_username))
        if bot_get.status == 200 then
            assert(type(bot_get.json) == "table" and git_repo.bot_user_id ~= nil
                and math.tointeger(bot_get.json.id) == git_repo.bot_user_id,
                "Gitea 机器人归属 ID 不匹配，拒绝误删: " .. git_repo.bot_username)
            bot_exists = true
        else
            assert_status(bot_get, { 200, 404 }, "核对子应用机器人归属")
        end
    end

    -- 阶段 2：全部归属验证通过后才执行删除；按精确包路径 /api/v1/packages/{org}/container/{repo} 逐轮从第 1 页清空，
    -- 严格要求 HTTP 200 返回有效 JSON 列表且每轮有删除进展，彻底避免兄弟应用包占页或异常响应误判清空。
    if org_exists then
        local page_limit = 50
        local max_rounds = math.tointeger(opts.max_package_rounds) or 100
        local packages_drained = false
        for _ = 1, max_rounds do
            local pkg_res = api_call(
                http,
                cfg,
                "GET",
                string.format("/api/v1/packages/%s/container/%s?page=1&limit=%d",
                    url_encode(org), url_encode(repo), page_limit)
            )
            if pkg_res.status == 404 then
                packages_drained = true
                break
            end
            assert_status(pkg_res, { 200 }, "查询待清理 OCI 镜像包 " .. repo)
            assert(type(pkg_res.json) == "table",
                "查询应用 OCI 镜像包返回非 JSON 响应，无法确认清空: " .. repo)
            local items = pkg_res.json
            local key_count = 0
            for _ in pairs(items) do key_count = key_count + 1 end
            assert(key_count == #items,
                "查询应用 OCI 镜像包返回非法列表结构，无法确认清空: " .. repo)
            if #items == 0 then
                packages_drained = true
                break
            end
            local deleted_any = false
            for _, pkg in ipairs(items) do
                if type(pkg) == "table" and pkg.type == "container" and pkg.name == repo
                    and type(pkg.version) == "string" and pkg.version ~= "" then
                    local del_pkg = api_call(
                        http,
                        cfg,
                        "DELETE",
                        string.format("/api/v1/packages/%s/container/%s/%s",
                            url_encode(org), url_encode(repo), url_encode(pkg.version))
                    )
                    assert_status(del_pkg, { 204, 404 }, "删除应用 OCI 镜像包版本")
                    deleted_any = true
                end
            end
            assert(deleted_any,
                "查询应用 OCI 镜像包返回了无法识别的条目，无法推进清理: " .. repo)
        end
        assert(packages_drained,
            "清理应用 OCI 镜像包超过单轮上限（仍有未清理版本），请重试下架完成剩余清理")
    end

    if repo_exists then
        local del_repo = api_call(http, cfg, "DELETE",
            string.format("/api/v1/repos/%s/%s", url_encode(org), url_encode(repo)))
        assert_status(del_repo, { 204, 404 }, "删除子应用 Git 仓库 " .. org .. "/" .. repo)
    end

    if bot_exists then
        local del_bot = api_call(
            http,
            cfg,
            "DELETE",
            "/api/v1/admin/users/" .. url_encode(git_repo.bot_username) .. "?purge=true"
        )
        assert_status(del_bot, { 204, 404 }, "删除子应用机器人账号 " .. git_repo.bot_username)
    end
end

return GiteaClient
