local cjson = require("cjson")
local GiteaClient = require("gitea_client")

describe("gitea_client 组织隔离、三类机器人归属核对、受保护 main 与下架清理", function()
    local function new_fake_gitea(seed)
        local state = {
            next_id = 100,
            orgs = {},
            teams = {},
            users = {},
            repos = {},
            protections = {},
            collaborators = {},
            packages = {},
            calls = {},
        }
        if type(seed) == "table" then
            for k, v in pairs(seed) do state[k] = v end
        end

        local function find_user_by_basic(auth)
            if type(auth) ~= "string" or auth:sub(1, 6) ~= "Basic " then return nil end
            local decoded = auth:sub(7)
            for username, u in pairs(state.users) do
                local expected = require("helper.http_client").basic_auth(username, u.password):sub(7)
                if decoded == expected then
                    return u
                end
            end
            return nil
        end

        local http = {
            request_json = function(opts)
                local method = opts.method
                local path = opts.url:match("^https?://[^/]+(.*)$")
                local body = opts.json
                local auth = opts.headers and opts.headers.Authorization or ""
                state.calls[#state.calls + 1] = { method = method, path = path, auth = auth, body = body }

                -- Orgs
                local org = path:match("^/api/v1/orgs/([^/]+)$")
                if org then
                    if method == "GET" then
                        local o = state.orgs[org]
                        return true,
                            o and { status = 200, json = o } or { status = 404, json = { message = "not found" } }
                    end
                end
                if path == "/api/v1/orgs" and method == "POST" then
                    state.next_id = state.next_id + 1
                    local o = { id = state.next_id, username = body.username, visibility = body.visibility }
                    state.orgs[body.username] = o
                    return true, { status = 201, json = o }
                end

                -- Teams
                local t_org = path:match("^/api/v1/orgs/([^/]+)/teams$")
                if t_org then
                    if method == "GET" then
                        local list = {}
                        for _, t in pairs(state.teams) do
                            if t.org == t_org then list[#list + 1] = t end
                        end
                        return true, { status = 200, json = list }
                    elseif method == "POST" then
                        state.next_id = state.next_id + 1
                        local t = { id = state.next_id, org = t_org, name = body.name, members = {} }
                        state.teams[t.id] = t
                        return true, { status = 201, json = t }
                    end
                end
                local tid, member = path:match("^/api/v1/teams/(%d+)/members/([^/]+)$")
                if tid and member and method == "PUT" then
                    local t = state.teams[tonumber(tid)]
                    if not t then return true, { status = 404, json = {} } end
                    t.members[member] = true
                    return true, { status = 204, body = "" }
                end

                -- Users & admin users
                local uname = path:match("^/api/v1/users/([^/]+)$")
                if uname and method == "GET" then
                    local u = state.users[uname]
                    return true, u and { status = 200, json = { id = u.id, username = u.username } }
                        or { status = 404, json = { message = "not found" } }
                end
                if path == "/api/v1/admin/users" and method == "POST" then
                    state.next_id = state.next_id + 1
                    local u = {
                        id = state.next_id,
                        username = body.username,
                        password = body.password,
                        tokens = {},
                    }
                    state.users[body.username] = u
                    return true, { status = 201, json = { id = u.id, username = u.username } }
                end
                local patch_user = path:match("^/api/v1/admin/users/([^/?]+)")
                if patch_user and method == "PATCH" then
                    local u = state.users[patch_user]
                    if not u then return true, { status = 404, json = {} } end
                    u.password = body.password
                    return true, { status = 200, json = { id = u.id, username = u.username } }
                end
                if patch_user and method == "DELETE" then
                    if not state.users[patch_user] then return true, { status = 404, json = {} } end
                    state.users[patch_user] = nil
                    return true, { status = 204, body = "" }
                end

                -- Bot tokens (must use bot Basic Auth)
                local tok_user = path:match("^/api/v1/users/([^/]+)/tokens$")
                if tok_user then
                    local authed = find_user_by_basic(auth)
                    if not authed or authed.username ~= tok_user then
                        return true, { status = 401, json = { message = "basic auth required" } }
                    end
                    if method == "GET" then
                        local list = {}
                        for _, tok in pairs(authed.tokens) do list[#list + 1] = tok end
                        return true, { status = 200, json = list }
                    elseif method == "POST" then
                        for _, tok in pairs(authed.tokens) do
                            if tok.name == body.name then
                                return true, { status = 400, json = { message = "duplicate token name" } }
                            end
                        end
                        state.next_id = state.next_id + 1
                        local tok = {
                            id = state.next_id,
                            name = body.name,
                            scopes = body.scopes,
                            sha1 = "tok-" .. tok_user .. "-" .. tostring(state.next_id),
                        }
                        authed.tokens[tok.id] = tok
                        return true, { status = 201, json = tok }
                    end
                end
                local del_tok_user, del_tok_id = path:match("^/api/v1/users/([^/]+)/tokens/(%d+)$")
                if del_tok_user and del_tok_id and method == "DELETE" then
                    local authed = find_user_by_basic(auth)
                    if not authed or authed.username ~= del_tok_user then
                        return true, { status = 401, json = {} }
                    end
                    authed.tokens[tonumber(del_tok_id)] = nil
                    return true, { status = 204, body = "" }
                end

                -- Repos
                local r_org = path:match("^/api/v1/orgs/([^/]+)/repos$")
                if r_org and method == "POST" then
                    local key = r_org .. "/" .. body.name
                    if state.repos[key] then return true, { status = 409, json = { message = "exists" } } end
                    state.next_id = state.next_id + 1
                    local r = {
                        id = state.next_id,
                        owner = r_org,
                        name = body.name,
                        private = body.private == true,
                    }
                    state.repos[key] = r
                    return true, { status = 201, json = r }
                end
                local repo_org, repo_name = path:match("^/api/v1/repos/([^/]+)/([^/]+)$")
                if repo_org and repo_name then
                    local key = repo_org .. "/" .. repo_name
                    if method == "GET" then
                        local r = state.repos[key]
                        return true, r and { status = 200, json = r } or { status = 404, json = {} }
                    elseif method == "DELETE" then
                        if not state.repos[key] then return true, { status = 404, json = {} } end
                        state.repos[key] = nil
                        return true, { status = 204, body = "" }
                    end
                end

                -- Branch protections
                local bp_org, bp_repo, bp_name = path:match("^/api/v1/repos/([^/]+)/([^/]+)/branch_protections/([^/]+)$")
                if bp_org and bp_repo and bp_name then
                    local key = bp_org .. "/" .. bp_repo .. ":" .. bp_name
                    if method == "GET" then
                        local p = state.protections[key]
                        return true, p and { status = 200, json = p } or { status = 404, json = {} }
                    elseif method == "PATCH" then
                        state.protections[key] = body
                        return true, { status = 200, json = body }
                    end
                end
                local bp_org2, bp_repo2 = path:match("^/api/v1/repos/([^/]+)/([^/]+)/branch_protections$")
                if bp_org2 and bp_repo2 and method == "POST" then
                    local key = bp_org2 .. "/" .. bp_repo2 .. ":" .. (body.rule_name or body.branch_name)
                    state.protections[key] = body
                    return true, { status = 201, json = body }
                end

                -- Collaborators
                local c_org, c_repo, c_user = path:match("^/api/v1/repos/([^/]+)/([^/]+)/collaborators/([^/]+)$")
                if c_org and c_repo and c_user and method == "PUT" then
                    state.collaborators[c_org .. "/" .. c_repo .. ":" .. c_user] = body.permission
                    return true, { status = 204, body = "" }
                end

                -- Packages（精确包路径 /api/v1/packages/{org}/container/{repo}?page=1&limit=50，仅返回目标应用版本）
                local pkg_org, pkg_name = path:match("^/api/v1/packages/([^/]+)/container/([^/?]+)%?")
                if pkg_org and pkg_name and method == "GET" then
                    local all = {}
                    for k, p in pairs(state.packages) do
                        if p.org == pkg_org and p.type == "container" and p.name == pkg_name then
                            all[#all + 1] = { key = k, pkg = p }
                        end
                    end
                    table.sort(all, function(a, b) return a.key < b.key end)
                    local page = tonumber(path:match("[?&]page=(%d+)")) or 1
                    local limit = tonumber(path:match("[?&]limit=(%d+)")) or 50
                    local start_idx = (page - 1) * limit + 1
                    local end_idx = math.min(#all, page * limit)
                    local list = setmetatable({}, cjson.array_mt)
                    for i = start_idx, end_idx do
                        list[#list + 1] = all[i].pkg
                    end
                    return true, { status = 200, json = list }
                end
                local dp_org, dp_name, dp_ver = path:match("^/api/v1/packages/([^/]+)/container/([^/]+)/([^/]+)$")
                if dp_org and dp_name and dp_ver and method == "DELETE" then
                    local key = dp_org .. "/" .. dp_name .. ":" .. dp_ver
                    if not state.packages[key] then return true, { status = 404, json = {} } end
                    state.packages[key] = nil
                    return true, { status = 204, body = "" }
                end

                error("unexpected fake gitea call: " .. method .. " " .. path)
            end,
        }
        return state, http
    end

    local cfg = {
        url = "https://git.example.test",
        org = "skynet-apps",
        registry_host = "git.example.test",
        token = "admin-pat-secret",
    }

    it("拒绝接入非 private 外部组织，并拒绝接管无归属 ID 的未知同名机器人或仓库", function()
        local _, http_pub = new_fake_gitea({
            orgs = {
                ["skynet-apps"] = { id = 10, username = "skynet-apps", visibility = "public" },
            },
        })
        assert.error_matches(function()
            GiteaClient.ensure_org_and_teams(cfg, { http = http_pub })
        end, "必须是私有组织")

        -- 外部已存在同名机器人但未持有归属 ID → 绝不改密码、绝不删令牌
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")
        local pull_name = GiteaClient.pull_bot_name(inst)
        local state_conflict, http_conflict = new_fake_gitea({
            orgs = {
                ["skynet-apps"] = { id = 11, username = "skynet-apps", visibility = "private" },
            },
            users = {
                [pull_name] = {
                    id = 999,
                    username = pull_name,
                    password = "foreign-password",
                    tokens = { [1] = { id = 1, name = "skynet-pull", sha1 = "foreign-tok" } },
                },
            },
        })
        assert.error_matches(function()
            GiteaClient.ensure_platform_bots(cfg, inst, nil, { http = http_conflict })
        end, "未知同名账号")
        assert.are.equal("foreign-password", state_conflict.users[pull_name].password)
        assert.are.equal("foreign-tok", state_conflict.users[pull_name].tokens[1].sha1)

        -- 外部已存在同名仓库但无归属 repo_id → 拒绝接管
        local _, http_repo_conflict = new_fake_gitea({
            orgs = {
                ["skynet-apps"] = { id = 12, username = "skynet-apps", visibility = "private" },
            },
            repos = {
                ["skynet-apps/notes"] = { id = 888, owner = "skynet-apps", name = "notes", private = true },
            },
        })
        assert.error_matches(function()
            GiteaClient.provision_app_repo(cfg, "notes", inst, nil, { http = http_repo_conflict })
        end, "未知同名仓库")
    end)

    it("幂等建私有组织、双包团队、三类机器人与受保护 main，重试签发先删重名旧令牌，下架核对归属 ID 全清", function()
        local state, http = new_fake_gitea()
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")

        local bots = GiteaClient.ensure_platform_bots(cfg, inst, nil, { http = http })
        assert.are.equal("bot-pull-" .. inst, bots.pull_bot.username)
        assert.are.equal("bot-push-" .. inst, bots.push_bot.username)
        assert.is_true(state.teams[bots.readers_team_id].members[bots.pull_bot.username])
        assert.is_true(state.teams[bots.writers_team_id].members[bots.push_bot.username])

        -- 持有已持久化归属 ID 重试签发：自动先删同名旧令牌，不触发 400
        local bots2 = GiteaClient.ensure_platform_bots(cfg, inst, bots, { http = http })
        assert.are.equal(bots.pull_bot.user_id, bots2.pull_bot.user_id)
        assert.are.not_equal(bots.pull_bot.token, bots2.pull_bot.token)

        -- 立项建仓：自动开启受保护 main（允许正常推送、禁强推）、建单仓机器人并授 write 协作者（不固化 clone_url）
        local git_repo = GiteaClient.provision_app_repo(cfg, "notes", inst, nil, { http = http })
        assert.are.equal("skynet-apps", git_repo.org)
        assert.are.equal("notes", git_repo.repo)
        assert.is_nil(git_repo.clone_url)
        assert.are.equal("https://git.example.test/skynet-apps/notes.git",
            GiteaClient.repo_clone_url(cfg, git_repo))
        assert.are.equal("https://git-new.example.test/skynet-apps/notes.git",
            GiteaClient.repo_clone_url({ url = "https://git-new.example.test/", org = "skynet-apps" }, git_repo))
        assert.is_number(git_repo.repo_id)
        assert.is_number(git_repo.bot_user_id)
        local bp = state.protections["skynet-apps/notes:main"]
        assert.is_table(bp)
        assert.is_true(bp.enable_push)
        assert.is_false(bp.enable_force_push)
        assert.are.equal("write", state.collaborators["skynet-apps/notes:" .. git_repo.bot_username])

        -- 模拟该应用存在 2 个 OCI 镜像版本
        state.packages["skynet-apps/notes:build-1"] = {
            org = "skynet-apps",
            type = "container",
            name = "notes",
            version =
            "build-1"
        }
        state.packages["skynet-apps/notes:build-2"] = {
            org = "skynet-apps",
            type = "container",
            name = "notes",
            version =
            "build-2"
        }

        -- 缺少 org_id 时直接报错拒绝删除（即使仓库和机器人已 404，绝不得跳过组织核对误删 OCI 镜像）
        local no_org_id = table.deep_copy(git_repo)
        no_org_id.org_id = nil
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, no_org_id, { http = http })
        end, "缺少 Gitea 组织归属 ID")
        assert.is_table(state.packages["skynet-apps/notes:build-1"])
        assert.is_table(state.packages["skynet-apps/notes:build-2"])
        assert.is_table(state.repos["skynet-apps/notes"])
        assert.is_table(state.users[git_repo.bot_username])

        -- 归属 repo_id 不一致时前置拦截：零删除，镜像包、仓库与机器人全部完好
        local wrong_repo = table.deep_copy(git_repo)
        wrong_repo.repo_id = 999999
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, wrong_repo, { http = http })
        end, "仓库归属 ID 不匹配")
        assert.is_table(state.packages["skynet-apps/notes:build-1"])
        assert.is_table(state.packages["skynet-apps/notes:build-2"])
        assert.is_table(state.repos["skynet-apps/notes"])
        assert.is_table(state.users[git_repo.bot_username])

        -- 归属 bot_user_id 不一致时前置拦截：零删除，镜像包、仓库与机器人全部完好
        local wrong_bot = table.deep_copy(git_repo)
        wrong_bot.bot_user_id = 999998
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, wrong_bot, { http = http })
        end, "机器人归属 ID 不匹配")
        assert.is_table(state.packages["skynet-apps/notes:build-1"])
        assert.is_table(state.packages["skynet-apps/notes:build-2"])
        assert.is_table(state.repos["skynet-apps/notes"])
        assert.is_table(state.users[git_repo.bot_username])

        -- 正常下架全清 OCI 镜像包、Git 仓库与单仓机器人
        GiteaClient.remove_app_resources(cfg, git_repo, { http = http })
        assert.is_nil(state.packages["skynet-apps/notes:build-1"])
        assert.is_nil(state.packages["skynet-apps/notes:build-2"])
        assert.is_nil(state.repos["skynet-apps/notes"])
        assert.is_nil(state.users[git_repo.bot_username])
    end)

    it("下架清理 OCI 镜像包超过单轮上限时返回可重试错误且不提前删仓，下次重试可彻底清空", function()
        local state, http = new_fake_gitea()
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")
        local git_repo = GiteaClient.provision_app_repo(cfg, "many-imgs", inst, nil, { http = http })
        for i = 1, 101 do
            local ver = string.format("build-%03d", i)
            state.packages["skynet-apps/many-imgs:" .. ver] = {
                org = "skynet-apps",
                type = "container",
                name = "many-imgs",
                version = ver,
            }
        end

        -- 限制单轮最多 2 页（每页 50 条）：首轮删 100 条剩 1 条，必须报错重试且保留仓与机器人
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, git_repo, { http = http, max_package_rounds = 2 })
        end, "超过单轮上限")
        local remaining = 0
        for _ in pairs(state.packages) do remaining = remaining + 1 end
        assert.are.equal(1, remaining)
        assert.is_table(state.repos["skynet-apps/many-imgs"])
        assert.is_table(state.users[git_repo.bot_username])

        -- 第二轮重试清完最后 1 条并彻底删除仓库与机器人
        GiteaClient.remove_app_resources(cfg, git_repo, { http = http, max_package_rounds = 2 })
        assert.is_nil(next(state.packages))
        assert.is_nil(state.repos["skynet-apps/many-imgs"])
        assert.is_nil(state.users[git_repo.bot_username])
    end)

    it("下架查询 OCI 镜像包返回 HTTP 200 非 JSON 或非列表结构时报错拒绝，绝不误判清空并删仓", function()
        local state, http = new_fake_gitea()
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")
        local git_repo = GiteaClient.provision_app_repo(cfg, "badjson", inst, nil, { http = http })
        state.packages["skynet-apps/badjson:v1"] = {
            org = "skynet-apps",
            type = "container",
            name = "badjson",
            version = "v1",
        }

        local malformed_mode = "non_json"
        local strict_json = cjson.new()
        strict_json.decode_array_with_array_mt(true)
        local bad_pkg_http = {
            request_json = function(req)
                if req.method == "GET" and req.url:find("/api/v1/packages/", 1, true) then
                    if malformed_mode == "non_json" then
                        return true, { status = 200, body = "<html>proxy error</html>", json = nil }
                    elseif malformed_mode == "empty_object" then
                        return true, { status = 200, body = "{}", json = strict_json.decode("{}") }
                    end
                    return true, { status = 200, body = '{"error":"bad"}', json = strict_json.decode('{"error":"bad"}') }
                end
                return http.request_json(req)
            end,
        }
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, git_repo, { http = bad_pkg_http })
        end, "非 JSON 响应")
        assert.is_table(state.packages["skynet-apps/badjson:v1"])
        assert.is_table(state.repos["skynet-apps/badjson"])
        assert.is_table(state.users[git_repo.bot_username])

        malformed_mode = "non_array"
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, git_repo, { http = bad_pkg_http })
        end, "非法列表结构")
        assert.is_table(state.packages["skynet-apps/badjson:v1"])
        assert.is_table(state.repos["skynet-apps/badjson"])
        assert.is_table(state.users[git_repo.bot_username])

        -- 空 JSON 对象 {} 不带 cjson.array_mt，绝不能被误判为空数组 [] 而继续删除仓库与机器人
        malformed_mode = "empty_object"
        assert.error_matches(function()
            GiteaClient.remove_app_resources(cfg, git_repo, { http = bad_pkg_http })
        end, "非法列表结构")
        assert.is_table(state.packages["skynet-apps/badjson:v1"])
        assert.is_table(state.repos["skynet-apps/badjson"])
        assert.is_table(state.users[git_repo.bot_username])
    end)

    it("下架清理 OCI 镜像包时跨页扫描，短名应用不会被第 1 页同名片段包挤掉", function()
        local state, http = new_fake_gitea()
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")
        local git_repo = GiteaClient.provision_app_repo(cfg, "app", inst, nil, { http = http })
        -- 造 55 个字典序排在 app 之前且含子串 app 的包（填满第 1 页 50 条），再放目标包 z/app 落在第 2 页
        for i = 1, 55 do
            local other = string.format("a-%02d-app", i)
            state.packages["skynet-apps/" .. other .. ":v1"] = {
                org = "skynet-apps",
                type = "container",
                name = other,
                version = "v1",
            }
        end
        state.packages["skynet-apps/app:build-target"] = {
            org = "skynet-apps",
            type = "container",
            name = "app",
            version = "build-target",
        }
        GiteaClient.remove_app_resources(cfg, git_repo, { http = http })
        assert.is_nil(state.packages["skynet-apps/app:build-target"])
        -- 绝不误删其他应用的镜像包
        assert.is_table(state.packages["skynet-apps/a-01-app:v1"])
        assert.is_table(state.packages["skynet-apps/a-55-app:v1"])
    end)

    it("新建平台机器人、子应用仓库或单仓机器人后归属 ID 落库失败时自动回滚，重试可直接恢复不卡死", function()
        local state, http = new_fake_gitea()
        local inst = GiteaClient.instance_hash("skynet-agent", "skynet-agent-core")
        local pull_name = GiteaClient.pull_bot_name(inst)

        -- 1. 首次建平台 pull_bot 后持久化失败：应立即删除刚创建的 pull_bot，重试自动成功
        local persisted_platform = nil
        local fail_pull_save = true
        assert.error_matches(function()
            GiteaClient.ensure_platform_bots(cfg, inst, persisted_platform, {
                http = http,
                on_progress = function(partial)
                    if fail_pull_save and partial.pull_bot and partial.pull_bot.user_id then
                        fail_pull_save = false
                        error("模拟 MongoDB 写入超时", 0)
                    end
                    persisted_platform = partial
                end,
            })
        end, "模拟 MongoDB 写入超时")
        assert.is_nil(state.users[pull_name])

        local bots = GiteaClient.ensure_platform_bots(cfg, inst, persisted_platform, {
            http = http,
            on_progress = function(partial) persisted_platform = partial end,
        })
        assert.is_table(state.users[pull_name])
        assert.are.equal(state.users[pull_name].id, bots.pull_bot.user_id)

        -- 2. 批准新应用建仓库后持久化 repo_id 失败：立即删除刚创建的空仓库，重试可恢复
        local persisted_repo = nil
        local fail_repo_save = true
        assert.error_matches(function()
            GiteaClient.provision_app_repo(cfg, "billing", inst, persisted_repo, {
                http = http,
                on_progress = function(partial)
                    if fail_repo_save and partial.repo_id then
                        fail_repo_save = false
                        error("模拟写 repo_id 失败", 0)
                    end
                    persisted_repo = partial
                end,
            })
        end, "模拟写 repo_id 失败")
        assert.is_nil(state.repos["skynet-apps/billing"])

        -- 3. 仓库落库成功但紧接着建单仓机器人后持久化 bot_user_id 失败：仅删除刚创建的机器人，保留已落库仓库，重试完整收敛
        local fail_app_bot_save = true
        local app_bot_name = GiteaClient.app_bot_name(inst, "billing")
        assert.error_matches(function()
            GiteaClient.provision_app_repo(cfg, "billing", inst, persisted_repo, {
                http = http,
                on_progress = function(partial)
                    if fail_app_bot_save and partial.bot_user_id then
                        fail_app_bot_save = false
                        error("模拟写 bot_user_id 失败", 0)
                    end
                    persisted_repo = partial
                end,
            })
        end, "模拟写 bot_user_id 失败")
        assert.is_table(state.repos["skynet-apps/billing"])
        assert.is_number(persisted_repo and persisted_repo.repo_id)
        assert.is_nil(state.users[app_bot_name])

        local final_repo = GiteaClient.provision_app_repo(cfg, "billing", inst, persisted_repo, {
            http = http,
            on_progress = function(partial) persisted_repo = partial end,
        })
        assert.are.equal(persisted_repo.repo_id, final_repo.repo_id)
        assert.is_table(state.users[app_bot_name])
        assert.are.equal(state.users[app_bot_name].id, final_repo.bot_user_id)

        -- 4. 若回滚 DELETE 本身也失败（例如 Gitea 返回 500），错误信息必须写明需要人工清理的具体账号/仓库名
        local failing_delete_http = {
            request_json = function(req)
                if req.method == "DELETE" then
                    return true, { status = 500, body = '{"message":"gitea busy"}', json = { message = "gitea busy" } }
                end
                return http.request_json(req)
            end,
        }
        assert.error_matches(function()
            GiteaClient.provision_app_repo(cfg, "orphan-repo", inst, nil, {
                http = failing_delete_http,
                on_progress = function(partial)
                    if partial.repo_id then error("模拟写库中断", 0) end
                end,
            })
        end, "请人工删除 Gitea 仓库 skynet%-apps/orphan%-repo 后重试")

        local orphan_bot = GiteaClient.app_bot_name(inst, "orphan-bot-app")
        assert.error_matches(function()
            GiteaClient.ensure_bot_with_token(cfg, {
                http = failing_delete_http,
                username = orphan_bot,
                token_name = "skynet-repo",
                scopes = { "write:repository" },
                on_user_created = function() error("模拟写库中断", 0) end,
            })
        end, "请人工删除 Gitea 账号 " .. orphan_bot:gsub("%-", "%%-") .. " 后重试")
    end)
end)
