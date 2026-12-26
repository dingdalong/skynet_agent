local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("infra_config & super_admin infrastructure RPC", function()
    local InfraConfig

    before_each(function()
        InfraConfig = require("infra_config")
    end)

    it("脱敏展示摘要且永不泄漏明文密码或令牌", function()
        local cfg = {
            database = {
                host = "10.20.30.40",
                port = 27017,
                authdb = "admin",
                name = "skynet_agent",
                username = "skynet_root_admin",
                password = "SuperSecretMongoPassword!",
            },
            app_center = {
                deploy_mode = "external-local",
                mongo_egress_cidrs = { "10.20.30.40/32" },
                gitea_egress_cidrs = { "10.20.30.50/32" },
                gitea = {
                    url = "https://git.corp.example:3000",
                    org = "skynet-apps",
                    registry_host = "git.corp.example:3000",
                    insecure = false,
                    username = "gitea-admin",
                    password = "SuperSecretGiteaPassword!",
                    token = "secret-admin-token-xyz",
                },
            },
        }
        local summary = InfraConfig.summary(cfg, nil, "database")
        assert.are.equal("external-local", summary.deploy_mode)
        assert.are.equal("external", summary.mongo.mode)
        assert.are.equal("sk***in", summary.mongo.username)
        assert.is_true(summary.mongo.password_configured)
        assert.is_nil(summary.mongo.password)
        assert.are.equal("external", summary.gitea.mode)
        assert.are.equal("gi***in", summary.gitea.username)
        assert.is_true(summary.gitea.password_configured)
        assert.is_true(summary.gitea.token_configured)
        assert.is_nil(summary.gitea.password)
        assert.is_nil(summary.gitea.token)
        assert.are.equal("database", summary.gitea.credential_source)
    end)

    it("凭据轮换严禁修改地址、组织、镜像仓或网段", function()
        local ok_creds, err = InfraConfig.validate_gitea_rotation_input({
            username = "new-admin",
            password = "new-password",
            url = "https://evil.example",
        })
        assert.is_nil(ok_creds)
        assert.is_truthy(err:find("setup-ui.sh", 1, true))

        local ok_org, org_err = InfraConfig.validate_gitea_rotation_input({
            username = "new-admin",
            password = "new-password",
            org = "other-org",
        })
        assert.is_nil(ok_org)
        assert.is_truthy(org_err:find("轮换", 1, true))

        local half, half_err = InfraConfig.validate_gitea_rotation_input({
            username = "only-user",
        })
        assert.is_nil(half)
        assert.is_truthy(half_err:find("同时填写", 1, true))

        local valid, valid_err = InfraConfig.validate_gitea_rotation_input({
            username = "new-admin",
            password = "new-password",
        })
        assert.is_nil(valid_err)
        assert.are.equal("new-admin", valid.username)
        assert.are.equal("new-password", valid.password)
    end)

    it("test_gitea 校验管理员、私有组织、Basic Auth 与 OCI Registry", function()
        local base_cfg = {
            url = "https://git.corp.example:3000",
            org = "skynet-apps",
            registry_host = "git.corp.example:3000",
            insecure = false,
            username = "admin1",
            password = "pw1",
        }
        local function make_http(overrides)
            overrides = overrides or {}
            return {
                request_json = function(req)
                    if req.url:find("/api/v1/user$", 1) then
                        return true, overrides.user or { status = 200, json = { is_admin = true } }
                    elseif req.url:find("/api/v1/admin/users", 1, true) then
                        return true, overrides.admin or { status = 200, json = {} }
                    elseif req.url:find("/api/v1/orgs/skynet%-apps$") then
                        return true, overrides.org or { status = 200, json = { visibility = "private" } }
                    elseif req.url:find("/api/v1/users/.+/tokens$") then
                        return true, overrides.tokens or { status = 200, json = {} }
                    end
                    return false, "unexpected url " .. req.url
                end,
                request = function(req)
                    if req.url == "https://git.corp.example:3000/v2/" then
                        return true, overrides.oci or {
                            status = 401,
                            headers = { ["Docker-Distribution-Api-Version"] = "registry/2.0" },
                        }
                    end
                    return false, "unexpected oci url " .. req.url
                end,
            }
        end

        local ok_res = InfraConfig.test_gitea(base_cfg, nil, { http = make_http(), now_ms = function() return 100 end })
        assert.is_true(ok_res.ok)
        assert.is_truthy(ok_res.message:find("Basic Auth", 1, true))

        local non_admin = InfraConfig.test_gitea(base_cfg, nil, {
            http = make_http({ user = { status = 200, json = { is_admin = false } } }),
        })
        assert.is_false(non_admin.ok)
        assert.is_truthy(non_admin.message:find("站点管理员", 1, true))

        local pub_org = InfraConfig.test_gitea(base_cfg, nil, {
            http = make_http({ org = { status = 200, json = { visibility = "public" } } }),
        })
        assert.is_false(pub_org.ok)
        assert.is_truthy(pub_org.message:find("私有组织", 1, true))

        local bad_basic = InfraConfig.test_gitea(base_cfg, nil, {
            http = make_http({ tokens = { status = 401, json = { message = "unauthorized" } } }),
        })
        assert.is_false(bad_basic.ok)
        assert.is_truthy(bad_basic.message:find("Basic Auth", 1, true))

        local bad_oci = InfraConfig.test_gitea(base_cfg, nil, {
            http = make_http({ oci = { status = 404, headers = {} } }),
        })
        assert.is_false(bad_oci.ok)
        assert.is_truthy(bad_oci.message:find("OCI", 1, true))
    end)

    it("App Center 严格拒绝非 super_admin 调用基础设施接口，且支持超管 ping 与凭据热轮换", function()
        local docs = {}
        local sync_calls = 0
        local test_gitea_calls = 0
        local fake_cfg = {
            database = {
                host = "10.0.0.10",
                port = 27017,
                authdb = "admin",
                name = "skynet_agent",
                username = "root",
                password = "mongo-secret-password",
            },
            cluster = { peers = {} },
            app_center = {
                deploy_mode = "external-local",
                project = "skynet-agent",
                core_namespace = "skynet-agent-core",
                apps_namespace = "skynet-agent-apps",
                mongo_egress_cidrs = { "10.0.0.10/32" },
                gitea_egress_cidrs = { "10.0.0.20/32" },
                gitea = {
                    url = "https://git.corp.example:3000",
                    org = "skynet-apps",
                    registry_host = "git.corp.example:3000",
                    insecure = false,
                    username = "old-admin",
                    password = "old-password",
                },
            },
        }
        local fake_infra = setmetatable({
            test_gitea = function(_base, cand)
                test_gitea_calls = test_gitea_calls + 1
                if cand and cand.password == "bad-pass" then
                    return { target = "gitea", ok = false, latency_ms = 12, message = "Gitea 管理员鉴权失败（HTTP 401）" }
                end
                return { target = "gitea", ok = true, latency_ms = 15, message = "ok" }
            end,
        }, { __index = InfraConfig })

        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function() end,
                sleep = function() end,
                error = function() end,
            },
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = { register = function() end, proxy = function() end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            rpc = {
                call_timeout = function(_t, svc, cmd, coll, query, doc)
                    if svc == ".database" and cmd == "ping" then
                        return error_code.succ, { ok = true, latency_ms = 7 }
                    elseif svc == ".database" and cmd == "find_one" and coll == "platform_settings" then
                        return error_code.succ, docs[query._id]
                    elseif svc == ".database" and cmd == "insert" and coll == "platform_settings" then
                        docs[query._id] = query
                        return error_code.succ, 1
                    elseif svc == ".database" and cmd == "replace_one" and coll == "platform_settings" then
                        docs[query._id] = doc
                        return error_code.succ, 1
                    end
                    return error_code.fail
                end,
            },
            ["etc.cfg"] = fake_cfg,
            ["platform.nodes"] = { key = function() return string.rep("a", 64) end },
            ["network.protocol"] = { new = function() return {} end },
            ["app_center.deployment"] = {},
            ["app_center.app_catalog"] = {},
            ["app_environment"] = {},
            ["gitea_client"] = {},
            ["infra_config"] = fake_infra,
            ["app_center.client_package_store"] = {},
            ["platform.store_meta"] = {},
            ["log"] = { info = function() end, failure = function() end },
            ["app_center"] = false,
        })
        finally(function() scope:restore() end)

        local Center = require("app_center")

        local function dispatch(req_name, args, identity)
            local center = Center:new()
            center._ensure_gitea_platform = function()
                sync_calls = sync_calls + 1
                return true
            end
            return center:handle_request(identity, req_name, args or {})
        end

        -- 权限拦截：普通用户、系统 admin、app-center 普通管理员全被拒
        for _, bad_actor in ipairs({
            { user_id = "u1", username = "bob",      system_role = "user" },
            { user_id = "u2", username = "sysadmin", system_role = "admin" },
            { user_id = "u3", username = "acadmin",  system_role = "user", app_admin_ids = { "app-center" } },
        }) do
            for _, req in ipairs({ "AppCenterInfraGetReq", "AppCenterInfraTestReq", "AppCenterInfraSaveGiteaReq" }) do
                local res = dispatch(req, { target = "mongodb" }, bad_actor)
                assert.are.equal(error_code.fail, res.ret)
                assert.is_truthy(res.error.message:find("超级管理员", 1, true))
            end
        end

        local super_id = { user_id = "u0", username = "rootadmin", system_role = "super_admin" }

        -- 1. 获取脱敏摘要
        local got = dispatch("AppCenterInfraGetReq", {}, super_id)
        assert.are.equal(error_code.succ, got.ret)
        assert.are.equal("external-local", got.deploy_mode)
        assert.are.equal("secret", got.gitea.credential_source)
        assert.are.equal("ol***in", got.gitea.username)

        -- 2. MongoDB ping 测试
        local ping_res = dispatch("AppCenterInfraTestReq", { target = "mongodb" }, super_id)
        assert.are.equal(error_code.succ, ping_res.ret)
        assert.is_true(ping_res.ok)
        assert.are.equal(7, ping_res.latency_ms)

        -- 3. 外部 Gitea 错误凭据拒绝落库
        local bad_save = dispatch("AppCenterInfraSaveGiteaReq", {
            username = "new-admin",
            password = "bad-pass",
        }, super_id)
        assert.are.equal(error_code.fail, bad_save.ret)
        assert.is_nil(docs[InfraConfig.GITEA_CREDS_DOC_ID])
        assert.are.equal(0, sync_calls)

        -- 4. 外部 Gitea 合法凭据轮换：实测通过 -> 落库 platform_settings -> 同步刷新拉镜 Secret
        local ok_save = dispatch("AppCenterInfraSaveGiteaReq", {
            username = "rotated-admin",
            password = "good-password",
        }, super_id)
        assert.are.equal(error_code.succ, ok_save.ret)
        assert.are.equal("database", ok_save.gitea.credential_source)
        assert.are.equal("ro***in", ok_save.gitea.username)
        assert.are.equal("rotated-admin", docs[InfraConfig.GITEA_CREDS_DOC_ID].username)
        assert.are.equal(1, sync_calls)
        assert.is_true(test_gitea_calls >= 2)

        -- 5. 内置模式拒绝轮换外部 Gitea 凭据
        fake_cfg.app_center.deploy_mode = "local"
        local local_save = dispatch("AppCenterInfraSaveGiteaReq", {
            username = "rotated-admin",
            password = "good-password",
        }, super_id)
        assert.are.equal(error_code.fail, local_save.ret)
        assert.is_truthy(local_save.error.message:find("内置 Gitea 模式", 1, true))
    end)
end)
