local class = require("class")
local skynet = require("skynet")
local rpc = require("rpc")
local error_code = require("error_code")
local enum = require("enum")
local config = require("etc.cfg")
local cluster = require("skynet.cluster")
local crypto = require("helper.crypto")
local nodes = require("platform.nodes")
local k8s_names = require("k8s.names")
local log = require("log")
local Protocol = require("network.protocol")
local Frame = require("network.frame")
local Deployment = require("app_center.deployment")
local AppCatalog = require("app_center.app_catalog")
local AppEnvironment = require("app_environment")
local GiteaClient = require("gitea_client")
local InfraConfig = require("infra_config")
local Packages = require("app_center.client_package_store")
local StoreMeta = require("platform.store_meta")

local HEARTBEAT_TIMEOUT_TICKS = 500
local BUILDER_RPC_TIMEOUT_TICKS = 21000

---@class app_center.Service
---@field apps table<string, table>
---@field test_apps table<string, table>
---@field key string?
---@field epoch string?
---@field gateway integer?
---@field sandbox_manager integer?
---@field app_builder integer?
---@field documents table<string, table>
---@field locks table
---@field reconciling table
---@field platform_syncing table<string, boolean>
---@field uncertain table
---@field building_apps table<string, boolean>
---@field revision integer
---@field closed boolean
---@field freezing boolean
---@field codec network.Protocol
---@field package_files table<string, { digest: string, files: table<string, string> }> 客户端包文件清单缓存
local Center = class()

Center.commands = {
    directory = true,
    sandbox_policies = true,
    register = true,
    request = true,
    platform_create_app = true,
    platform_get_app_repo = true,
    platform_build_test_app = true,
    platform_get_test_logs = true,
    platform_submit_release = true,
    platform_run_ai_review = true,
    platform_prepare_ai_review = true,
    platform_save_ai_review = true,
}
Center.closing_commands = {
    directory = true,
    sandbox_policies = true,
    register = true,
}

function Center:ctor()
    self.apps = {}
    self.test_apps = {}
    self.key, self.epoch, self.gateway, self.sandbox_manager, self.app_builder = nil, nil, nil, nil, nil
    self.documents, self.locks, self.reconciling, self.uncertain = {}, {}, {}, {}
    self.platform_syncing = {}
    self.building_apps = {}
    self.ai_review_running = {}
    self.ai_review_errors = {}
    self.gitea_platform = nil
    self.gitea_override = nil
    self.revision = 0
    self.closed = false
    self.freezing = false
    self.codec = Protocol:new()
    self.package_files = {}
end

local function assert_cluster_key(expected, actual, message)
    assert(type(expected) == "string" and expected ~= ""
        and type(actual) == "string" and crypto.equals(actual, expected),
        message or "无效的集群凭据")
end

local function is_identity_app_admin(identity, app_id)
    if type(identity) ~= "table" then return false end
    if identity.system_role == "super_admin" then return true end
    for _, granted in ipairs(identity.app_admin_ids or {}) do
        if granted == app_id then return true end
    end
    return false
end

local function extract_error_message(err, fallback)
    if type(err) == "table" and type(err.message) == "string" then
        return err.message, err.retryable == true
    end
    local msg = (tostring(err):match("([^\n]+)") or fallback or "应用管理失败"):gsub("^.-:%d+: ", "")
    return msg, false
end

local function failure(message, retryable)
    log.info("app_center", "request", "%s", message)
    return { ret = error_code.fail, error = { message = message, retryable = retryable } }
end

function Center:_gitea_config()
    if type(self.gitea_override) == "table" then
        return self.gitea_override
    end
    local gitea = config.app_center and config.app_center.gitea or nil
    if type(gitea) == "table" and type(gitea.url) == "string" and gitea.url ~= "" then
        return gitea
    end
    return nil
end

function Center:_load_gitea_admin_override()
    local center_cfg = config.app_center or {}
    local base_gitea = center_cfg.gitea
    if type(base_gitea) ~= "table" or type(base_gitea.url) ~= "string" or base_gitea.url == "" then
        self.gitea_override = nil
        self.gitea_credential_source = "secret"
        return nil
    end
    if center_cfg.deploy_mode ~= "external-local" then
        self.gitea_override = nil
        self.gitea_credential_source = "secret"
        return base_gitea
    end
    local code, doc = rpc.call_timeout(
        180,
        ".database",
        "find_one",
        "platform_settings",
        { _id = InfraConfig.GITEA_CREDS_DOC_ID }
    )
    assert(code == error_code.succ, "读取外部 Gitea 管理员凭据配置失败")
    local effective, source = InfraConfig.merge_gitea_credentials(
        base_gitea,
        center_cfg.deploy_mode,
        doc
    )
    self.gitea_override = source == "database" and effective or nil
    self.gitea_credential_source = source
    return effective
end

function Center:_save_gitea_admin_override(creds, actor)
    local doc = {
        _id = InfraConfig.GITEA_CREDS_DOC_ID,
        username = creds.username,
        password = creds.password,
        token = creds.token,
        updated_at = os.time(),
        updated_by = tostring(actor or ""),
    }
    local code, existing = rpc.call_timeout(
        180,
        ".database",
        "find_one",
        "platform_settings",
        { _id = InfraConfig.GITEA_CREDS_DOC_ID }
    )
    assert(code == error_code.succ, "读取基础设施凭据记录失败")
    local wcode
    if existing ~= nil then
        wcode = rpc.call_timeout(
            180,
            ".database",
            "replace_one",
            "platform_settings",
            { _id = InfraConfig.GITEA_CREDS_DOC_ID },
            doc
        )
    else
        wcode = rpc.call_timeout(180, ".database", "insert", "platform_settings", doc)
    end
    assert(wcode == error_code.succ, "保存外部 Gitea 管理员凭据失败")
    local effective, source = InfraConfig.merge_gitea_credentials(
        config.app_center and config.app_center.gitea or nil,
        config.app_center and config.app_center.deploy_mode or "local",
        doc
    )
    self.gitea_override = effective
    self.gitea_credential_source = source
    return effective
end

function Center:_gitea_instance_hash()
    local center_cfg = config.app_center
    local core_ns = center_cfg.core_namespace or (center_cfg.project:gsub("_", "-") .. "-core")
    return GiteaClient.instance_hash(center_cfg.project, core_ns)
end

function Center:_package_opts_for_image(image, base_opts)
    local opts = {}
    if type(base_opts) == "table" then
        for k, v in pairs(base_opts) do opts[k] = v end
    end
    local gitea_cfg = self:_gitea_config()
    if gitea_cfg and type(gitea_cfg.registry_host) == "string" and gitea_cfg.registry_host ~= ""
        and type(image) == "string"
        and image:sub(1, #gitea_cfg.registry_host + 1) == gitea_cfg.registry_host .. "/" then
        local pull_bot = type(self.gitea_platform) == "table" and self.gitea_platform.pull_bot or nil
        assert(type(pull_bot) == "table" and type(pull_bot.username) == "string" and type(pull_bot.token) == "string",
            "Gitea 只读拉镜机器人凭据尚未就绪")
        opts.insecure = gitea_cfg.insecure == true
        opts.registry_auth = {
            server = gitea_cfg.registry_host,
            username = pull_bot.username,
            password = pull_bot.token,
        }
    end
    return opts
end

function Center:_save_gitea_platform_state(state)
    local doc = table.deep_copy(state)
    doc._id = "gitea_platform"
    local code, existing = rpc.call_timeout(180, ".database", "find_one", "platform_settings", { _id = "gitea_platform" })
    assert(code == error_code.succ, "读取 Gitea 平台归属状态失败")
    local wcode
    if existing ~= nil then
        wcode = rpc.call_timeout(180, ".database", "replace_one", "platform_settings", { _id = "gitea_platform" }, doc)
    else
        wcode = rpc.call_timeout(180, ".database", "insert", "platform_settings", doc)
    end
    assert(wcode == error_code.succ, "保存 Gitea 平台归属状态失败")
end

function Center:_ensure_gitea_platform()
    if config.app_center and config.app_center.deploy_mode == "external-local" and self.gitea_override == nil then
        self:_load_gitea_admin_override()
    end
    local gitea_cfg = self:_gitea_config()
    if not gitea_cfg then
        return false
    end
    local code, saved = rpc.call_timeout(180, ".database", "find_one", "platform_settings", { _id = "gitea_platform" })
    assert(code == error_code.succ, "读取 Gitea 平台归属状态失败，拒绝在归属未知状态下重建机器人")
    local existing = type(saved) == "table" and saved or nil
    local inst = self:_gitea_instance_hash()
    local state = GiteaClient.ensure_platform_bots(gitea_cfg, inst, existing, {
        on_progress = function(partial)
            self:_save_gitea_platform_state(partial)
        end,
    })
    self:_save_gitea_platform_state(state)
    Deployment.sync_pull_secret({
        name = "skynet-apps-gitea-pull",
        server = gitea_cfg.registry_host,
        username = state.pull_bot.username,
        password = state.pull_bot.token,
    })
    self.gitea_platform = state
    return true
end

function Center:_provision_app_git_repo(app_id, existing, on_progress)
    local gitea_cfg = self:_gitea_config()
    if not gitea_cfg then
        return nil, nil
    end
    if not self.gitea_platform then
        local ok_boot, boot_err = pcall(self._ensure_gitea_platform, self)
        if not ok_boot then
            return nil, "初始化 Gitea 平台机器人失败，请重试: " .. extract_error_message(boot_err, "Gitea 未就绪")
        end
    end
    local inst = self:_gitea_instance_hash()
    local ok, result = pcall(GiteaClient.provision_app_repo, gitea_cfg, app_id, inst, existing, {
        on_progress = on_progress,
    })
    if not ok then
        return nil, extract_error_message(result, "创建子应用 Gitea 仓库失败，请重试")
    end
    return result, nil
end

function Center:_remove_app_git_resources(app_id, git_repo)
    local gitea_cfg = self:_gitea_config()
    if not gitea_cfg then
        return false, "缺少 Gitea 配置，无法清理应用仓库资源"
    end
    local ok, err = pcall(GiteaClient.remove_app_resources, gitea_cfg, git_repo)
    if not ok then
        return false, extract_error_message(err, "清理应用 Gitea 资源失败，请重试")
    end
    log.info("app_center", "gitea_removed", "app=%s repo=%s/%s",
        tostring(app_id), tostring(git_repo.org), tostring(git_repo.repo))
    return true
end

local function extract_oci_version_key(candidate_image, candidate_image_id)
    if type(candidate_image) == "string" and candidate_image ~= "" then
        local last_slash = candidate_image:match("^.*()/") or 0
        local last_colon = candidate_image:match("^.*():") or 0
        if last_colon > last_slash then
            local tag = candidate_image:sub(last_colon + 1)
            if tag ~= "" and not tag:find("@", 1, true) then
                return tag
            end
        end
    end
    if type(candidate_image_id) == "string" then
        return candidate_image_id:match("@(sha256:[0-9a-f]+)$")
    end
    return nil
end

---精准单点回收已失去全部引用（approved / pending / test_slot）的 Gitea OCI 镜像版本。
---严格受 center.uncertain[app_id] 保护；删除失败仅记录日志，不阻断主流程。
---@param app_id string
---@param candidate_image_id string?
---@param candidate_image string?
---@return boolean deleted
function Center:_prune_unreferenced_image(app_id, candidate_image_id, candidate_image)
    if type(candidate_image_id) ~= "string" or not candidate_image_id:find("@sha256:", 1, true) then
        return false
    end
    if self.uncertain[app_id] then
        return false
    end
    local gitea_cfg = self:_gitea_config()
    if not gitea_cfg or type(gitea_cfg.registry_host) ~= "string" or gitea_cfg.registry_host == ""
        or type(gitea_cfg.org) ~= "string" or gitea_cfg.org == "" then
        return false
    end
    local prefix = gitea_cfg.registry_host .. "/" .. gitea_cfg.org .. "/" .. app_id .. "@"
    if candidate_image_id:sub(1, #prefix) ~= prefix then
        return false
    end
    local doc = self.documents[app_id]
    if doc then
        if doc.removed then
            return false
        end
        if (type(doc.approved) == "table" and doc.approved.image_id == candidate_image_id)
            or (type(doc.pending) == "table" and doc.pending.image_id == candidate_image_id)
            or (type(doc.test_slot) == "table" and doc.test_slot.image_id == candidate_image_id) then
            return false
        end
    end
    local version_key = extract_oci_version_key(candidate_image, candidate_image_id)
    if not version_key or version_key == "" then
        return false
    end
    local ok, deleted = pcall(GiteaClient.delete_oci_package_version, gitea_cfg, app_id, version_key)
    if not ok then
        log.failure("app_center", "prune_oci app=" .. tostring(app_id) .. " version=" .. tostring(version_key), deleted)
        return false
    end
    return deleted == true
end

local AI_REVIEWER_RPC_TIMEOUT_TICKS = 48000

function Center:_call_ai_reviewer(task)
    local agent_app = self.apps["agent"]
    if type(agent_app) ~= "table" or not agent_app.enabled
        or type(agent_app.endpoint) ~= "string" or agent_app.endpoint == ""
        or type(agent_app.key) ~= "string" or agent_app.key == "" then
        return error_code.call_fail, "内置 Agent 尚未在线，请稍后再试"
    end
    local ok, proxy = pcall(cluster.proxy, "app_prod_agent", "@ai_reviewer")
    if not ok or not proxy then
        return error_code.call_fail, "无法连接内置 Agent 审查服务"
    end
    local code, res = rpc.call_timeout(AI_REVIEWER_RPC_TIMEOUT_TICKS, proxy, "run_ai_review", agent_app.key, task)
    if code ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("app_prod_agent")
    end
    return code, res
end

function Center:_call_app_builder(command, ...)
    if not self.app_builder then
        local ok, proxy = pcall(cluster.proxy, "app_builder", "@app_builder")
        if ok and proxy then
            self.app_builder = proxy
        else
            return error_code.call_fail, "无法连接应用构建器"
        end
    end
    local code, res = rpc.call_timeout(BUILDER_RPC_TIMEOUT_TICKS, self.app_builder, command, self.key, ...)
    if code ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("app_builder")
    end
    return code, res
end

function Center:_call_gateway(command, ...)
    if not self.gateway then
        local ok, proxy = pcall(cluster.proxy, "gateway", "@gateway")
        if ok and proxy then
            self.gateway = proxy
        else
            return error_code.call_fail, "无法连接网关服务"
        end
    end
    local code, r1, r2 = rpc.call_timeout(1500, self.gateway, command, self.key, ...)
    if code ~= error_code.succ and nodes.reconnect then
        nodes.reconnect("gateway")
    end
    return code, r1, r2
end

function Center:_grant_app_admin(user_id, app_id)
    local code, ok, detail = self:_call_gateway("grant_app_admin", user_id, app_id)
    if code ~= error_code.succ then
        return false, "通知网关授予应用管理员失败，请重试"
    end
    if ok ~= true then
        return false, detail or "授予应用管理员失败"
    end
    return true
end

function Center:_revoke_all_app_admins(app_id)
    local code, ok, detail = self:_call_gateway("revoke_all_app_admins", app_id)
    if code ~= error_code.succ then
        return false, "通知网关收回应用管理员失败，请重试"
    end
    if ok ~= true then
        return false, detail or "收回应用管理员失败"
    end
    return true
end

function Center:_check_user_permission(user_id, app_id)
    local code, perm = self:_call_gateway("check_app_admin", user_id, app_id)
    if code ~= error_code.succ or type(perm) ~= "table" then
        return { ok = false, is_app_admin = false, is_center_admin = false, error = "无法向网关校验用户权限" }
    end
    return perm
end

function Center:_issue_test_url(user_id, username, app_id, as_admin)
    local code, res = self:_call_gateway("issue_test_ticket", {
        user_id = user_id,
        username = username,
        app_id = app_id,
        as_admin = as_admin ~= false,
    })
    if code ~= error_code.succ or type(res) ~= "table" or res.ok ~= true or type(res.ticket) ~= "string" then
        return nil, type(res) == "table" and res.error or "向网关签发测试会话票据失败"
    end
    local port = config.app_center.web_entry_port or 18788
    local host = k8s_names.test_subdomain(app_id, port)
    return string.format("http://%s:%d/#test-ticket=%s", host, port, res.ticket)
end

function Center:_verify_platform_caller(caller_app_id, caller_key)
    if type(caller_app_id) ~= "string" or not AppCatalog.is_platform_app(caller_app_id) then
        return false, "仅平台应用可调用此控制面接口"
    end
    local doc = self.documents[caller_app_id]
    if not doc or doc.removed or type(doc.registration_key) ~= "string" or #doc.registration_key ~= 64 then
        return false, "平台应用注册状态无效"
    end
    if type(caller_key) ~= "string" or not crypto.equals(doc.registration_key, caller_key) then
        return false, "平台应用凭据校验失败"
    end
    return true
end

function Center:_reconcile_test(id)
    if self.freezing then return end
    local doc = self.documents[id]
    local slot = doc and doc.test_slot or nil
    local app = self.test_apps[id]
    if not slot then
        if app then
            local stopped = self:_change(app, false)
            if stopped.ret ~= error_code.succ then return stopped end
            self.test_apps[id] = nil
            self:_sync()
        end
        return
    end
    if not app then
        app = {
            app_id = id,
            slot = "test",
            image = slot.image_id,
            build_id = slot.build_id,
            reset_revision = slot.reset_revision or 0,
            settings_revision = doc.test_settings_revision or 0,
            count = 0,
            enabled = false,
        }
        self.test_apps[id] = app
    end
    if skynet.now() < (app.retry_at or 0) then return end
    if app.address and app.enabled and skynet.now() - (app.last_seen or 0) >= HEARTBEAT_TIMEOUT_TICKS then
        log.failure("app_center", "heartbeat timeout test app=" .. id, "last_seen=" .. tostring(app.last_seen))
        app.address, app.endpoint, app.count, app.enabled = nil, nil, 0, false
        app.transition = "unavailable"
        self:_sync()
    end
    if self.freezing then return end
    local target_reset_rev = slot.reset_revision or 0
    local target_settings_rev = doc.test_settings_revision or 0
    if app.image ~= slot.image_id
        or app.build_id ~= slot.build_id
        or (app.reset_revision or 0) ~= target_reset_rev
        or (app.settings_revision or 0) ~= target_settings_rev then
        if app.enabled or app.address or not app.checked or app.transition then
            local stopped = self:_change(app, false)
            if stopped.ret ~= error_code.succ then return stopped end
            if self.freezing then return end
        end
        app.image = slot.image_id
        app.build_id = slot.build_id
        app.reset_revision = target_reset_rev
        app.settings_revision = target_settings_rev
    end
    local desired = doc.test_desired == true
    if app.enabled ~= desired or not app.checked or (app.transition and app.transition ~= "unavailable") then
        if self.freezing then return end
        if desired and app.checked and app.transition == "unavailable" then
            return
        end
        return self:_change(app, desired)
    end
end

---统一拆除并清理指定应用的隔离测试槽（下架与手动清槽共用同一流程）。
---@param id string
---@return table? err_res
function Center:_teardown_test_slot(id)
    local doc = self.documents[id]
    if not doc or (not doc.test_slot and not doc.test_database and not self.test_apps[id]) then
        return nil
    end
    local running = self.test_apps[id]
    if running then
        local stopped = self:_change(running, false)
        if stopped.ret ~= error_code.succ then return stopped end
        if self.freezing then return failure("节点正在关闭，请稍后重试", true) end
        self.test_apps[id] = nil
    end
    local test_img = (doc.test_slot and doc.test_slot.image_id)
        or "placeholder@sha256:" .. string.rep("0", 64)
    Deployment.manage({ app_id = id, image = test_img, slot = "test" }, "remove")
    if self.freezing then return failure("节点正在关闭，请稍后重试", true) end
    local old_image_id, old_image = AppCatalog.purge_test_slot(self, id)
    if not doc.removed then
        self:_prune_unreferenced_image(id, old_image_id, old_image)
    end
    return nil
end

function Center:_reconcile(id)
    if self.freezing then return end
    AppCatalog.refresh(self, id)
    if self.freezing then return end
    local doc = self.documents[id]
    local prod_result
    if doc and doc.removed then
        local has_test = doc.test_slot ~= nil or doc.test_database ~= nil or self.test_apps[id] ~= nil
        local has_prod = doc.approved ~= nil or doc.database ~= nil or self.apps[id] ~= nil
        local has_git = doc.git_repo ~= nil
        local needs_revoke = doc.revoke_admins_pending == true
        if not has_test and not has_prod and not has_git and not needs_revoke
            and not AppCatalog.has_pending_removal(doc) then
            return
        end
        if has_test then
            local err_res = self:_teardown_test_slot(id)
            if err_res then return err_res end
            if self.freezing then return end
        end
        if has_prod then
            local app = self.apps[id]
            if not app and doc.approved then
                app = {
                    app_id = id,
                    slot = "prod",
                    image = doc.approved.image_id,
                    request_id = doc.approved.request_id,
                    settings_revision = doc.settings_revision or 0,
                    count = 0,
                    enabled = false,
                }
                self.apps[id] = app
            end
            if app then
                if skynet.now() < (app.retry_at or 0) then return end
                local stopped = self:_change(app, false)
                if stopped.ret ~= error_code.succ then return stopped end
                if self.freezing then return end
                Deployment.manage(app, "remove")
                if self.freezing then return end
                self.apps[id] = nil
            end
            AppCatalog.purge_database(self, id)
        end
        if has_git then
            local removed_git, git_err = self:_remove_app_git_resources(id, doc.git_repo)
            if not removed_git then
                return failure(git_err or "清理应用 Gitea 仓库与凭据未完成，请重试", true)
            end
            if self.freezing then return end
            AppCatalog.clear_git_repo(self, id)
        end
        if needs_revoke then
            local revoked, revoke_err = self:_revoke_all_app_admins(id)
            if not revoked then
                return failure(revoke_err or "收回应用管理员权限未完成，请重试", true)
            end
            AppCatalog.clear_revoke_admins_pending(self, id)
        end
        self:_sync()
        return
    end
    if doc and doc.approved then
        local app = self.apps[id]
        if not app then
            app = {
                app_id = id,
                slot = "prod",
                image = doc.approved.image_id,
                request_id = doc.approved.request_id,
                settings_revision = doc.settings_revision or 0,
                count = 0,
                enabled = false,
            }
            self.apps[id] = app
        end
        if skynet.now() >= (app.retry_at or 0) then
            if app.address and app.enabled and skynet.now() - (app.last_seen or 0) >= HEARTBEAT_TIMEOUT_TICKS then
                log.failure("app_center", "heartbeat timeout app=" .. id, "last_seen=" .. tostring(app.last_seen))
                app.address, app.endpoint, app.count, app.enabled = nil, nil, 0, false
                app.transition = "unavailable"
                self:_sync()
            end
            if not self.freezing then
                local target_revision = doc.settings_revision or 0
                if app.image ~= doc.approved.image_id
                    or app.request_id ~= doc.approved.request_id
                    or (app.settings_revision or 0) ~= target_revision then
                    if app.enabled or app.address or not app.checked or app.transition then
                        local stopped = self:_change(app, false)
                        if stopped.ret ~= error_code.succ then return stopped end
                        if self.freezing then return end
                    end
                    app.image = doc.approved.image_id
                    app.request_id = doc.approved.request_id
                    app.settings_revision = target_revision
                end
                if app.enabled ~= doc.desired or not app.checked
                    or (app.transition and app.transition ~= "unavailable") then
                    if not self.freezing and not (doc.desired and app.checked and app.transition == "unavailable") then
                        prod_result = self:_change(app, doc.desired)
                    end
                end
            end
        end
    end
    if not self.freezing then
        self:_reconcile_test(id)
    end
    return prod_result
end

function Center:_reconcile_all()
    if self.freezing or self.closed then return end
    local ids = table.copy(self.uncertain)
    for id in pairs(self.documents) do ids[id] = true end
    for id in pairs(self.test_apps) do ids[id] = true end
    for id in pairs(ids) do
        local doc = self.documents[id]
        local retired = doc ~= nil and doc.removed == true
            and not AppCatalog.has_pending_removal(doc)
            and self.apps[id] == nil
            and self.test_apps[id] == nil
            and not self.uncertain[id]
        local awaiting_platform_sync = self.platform_syncing[id] and not (doc and doc.removed)
        if not retired and not self.reconciling[id] and not awaiting_platform_sync then
            self.reconciling[id] = true
            skynet.fork(function()
                local ok, err = pcall(AppCatalog.lock(self, id), self._reconcile, self, id)
                self.reconciling[id] = nil
                if not ok then log.failure("app_center", "reconcile " .. id, err) end
            end)
        end
    end
end

function Center:_reconcile_platform_app(spec)
    local id = spec.app_id
    local backoff = 100
    while not self.freezing and not self.closed do
        local ok, changed_or_err = pcall(function()
            local packaged = Deployment.package({ app_id = id, image = spec.image }, { allow_sandboxes = true })
            local stage_guard <close> = setmetatable({}, {
                __close = function()
                    if packaged.stage then
                        local removed, err = pcall(Packages.remove_tree, packaged.stage)
                        if not removed then log.failure("app_center", "cleanup stage " .. id, err) end
                    end
                end,
            })
            return AppCatalog.lock(self, id)(function()
                assert(not self.freezing and not self.closed, "节点正在关闭")
                AppCatalog.refresh(self, id)
                local ok_reconcile, result = pcall(AppCatalog.reconcile_platform_app, self, spec, packaged)
                AppCatalog.prune_packages(self, id)
                if not ok_reconcile then error(result, 0) end
                return result
            end)
        end)
        if ok then
            self.platform_syncing[id] = nil
            log.info("app_center", "platform_app", "app=%s image=%s updated=%s",
                id, spec.image, tostring(changed_or_err == true))
            self:_reconcile_all()
            return
        end
        log.failure("app_center", "platform_app " .. id, changed_or_err)
        if self.freezing or self.closed then
            self.platform_syncing[id] = nil
            return
        end
        skynet.sleep(backoff)
        backoff = math.min(3000, backoff * 2)
    end
    self.platform_syncing[id] = nil
end

function Center:init()
    self.key, self.epoch = nodes.key(), crypto.random_hex(8)
    cluster.register("center")
    self.codec:init("app-center")
    AppCatalog.open(self)
    local ok_gitea_ov, err_gitea_ov = pcall(self._load_gitea_admin_override, self)
    if not ok_gitea_ov then
        log.failure("app_center", "load_gitea_admin_override", err_gitea_ov)
    end
    log.info("app_center", "init", "client_package_root=%s", config.app_center.client_package_root)
    self.apps["app-center"] = {
        app_id = "app-center",
        slot = "prod",
        generation = self.epoch,
        enabled = true,
        version = require("helper.node_version").read()
    }
    local platform_apps = config.app_center.platform_apps or {}
    for _, spec in ipairs(platform_apps) do
        self.platform_syncing[spec.app_id] = true
    end
    self:_sync()
    if self:_gitea_config() then
        skynet.fork(function()
            local backoff = 100
            while not self.freezing and not self.closed do
                local ok, err = pcall(self._ensure_gitea_platform, self)
                if ok then
                    log.info("app_center", "gitea_platform", "org=%s pull_bot=%s push_bot=%s",
                        tostring(self.gitea_platform and self.gitea_platform.org),
                        tostring(self.gitea_platform and self.gitea_platform.pull_bot and
                            self.gitea_platform.pull_bot.username),
                        tostring(self.gitea_platform and self.gitea_platform.push_bot and
                            self.gitea_platform.push_bot.username))
                    self:_reconcile_all()
                    return
                end
                log.failure("app_center", "gitea_platform", err)
                if self.freezing or self.closed then return end
                skynet.sleep(backoff)
                backoff = math.min(3000, backoff * 2)
            end
        end)
    end
    for _, spec in ipairs(platform_apps) do
        skynet.fork(function()
            self:_reconcile_platform_app(spec)
        end)
    end
    skynet.fork(function()
        while not self.freezing and not self.closed do
            local ok, err = pcall(self._reconcile_all, self)
            if not ok then log.failure("app_center", "reconcile", err) end
            skynet.sleep(100)
        end
    end)
end

local function encode_snapshot_slot(codec, map)
    local out = {}
    for _, app in pairs(map) do
        out[#out + 1] = {
            app_id = app.app_id,
            endpoint = app.endpoint,
            generation = app.generation,
            key = app.key,
            enabled = app.enabled,
            transition = app.transition,
            notification = codec:encode_body(
                "AppCenterChangedNtf", { app_id = app.app_id, enabled = app.enabled }),
            offline_notification = codec:encode_body("AppCenterChangedNtf", { app_id = app.app_id }),
        }
    end
    return out
end

function Center:_snapshot()
    return {
        apps = encode_snapshot_slot(self.codec, self.apps),
        test_apps = encode_snapshot_slot(self.codec, self.test_apps),
        revision = self.revision,
        epoch = self.epoch,
    }
end

function Center:_desired(app, slot)
    local doc = self.documents[app.app_id]
    if slot == "test" then
        return doc and doc.test_slot ~= nil and doc.test_desired == true
    end
    return doc and doc.approved and not doc.removed and doc.desired
end

function Center:directory(_, key, epoch, revision)
    assert_cluster_key(self.key, key)
    if not self.gateway then self.gateway = cluster.proxy("gateway", "@gateway") end
    if epoch ~= self.epoch or revision ~= self.revision then return self:_snapshot() end
end

function Center:_sandbox_policies_snapshot()
    local policies = {}
    local platform_web_target = config.app_center.platform_web_target
    for id, doc in pairs(self.documents) do
        local approved = doc and not doc.removed and doc.desired and doc.approved or nil
        local deploy = approved and approved.deploy or nil
        if type(deploy) == "table" and type(deploy.sandboxes) == "table"
            and type(doc.sandbox_token) == "string" and doc.sandbox_token ~= "" then
            local sandboxes = table.deep_copy(deploy.sandboxes)
            if type(sandboxes.templates) == "table" then
                for _, tpl in pairs(sandboxes.templates) do
                    if type(tpl) == "table" and type(tpl.internal_targets) == "table" then
                        local resolved = {}
                        for _, target_name in ipairs(tpl.internal_targets) do
                            if target_name == "platform_web" and type(platform_web_target) == "string"
                                and platform_web_target ~= "" then
                                resolved.platform_web = platform_web_target
                                if type(config.app_center.web_entry_port) == "number" then
                                    resolved.platform_web_entry_port = tostring(config.app_center.web_entry_port)
                                end
                            end
                        end
                        if next(resolved) then
                            tpl.resolved_internal_targets = resolved
                        end
                    end
                end
            end
            policies[id] = {
                app_id = id,
                token = doc.sandbox_token,
                volume_name = deploy.volume_mount_path and k8s_names.pvc_name(id) or nil,
                sandboxes = sandboxes,
            }
        end
    end
    return { apps = policies, revision = self.revision, epoch = self.epoch }
end

function Center:sandbox_policies(_, key, epoch, revision)
    assert_cluster_key(self.key, key)
    if not self.sandbox_manager then
        local ok, proxy = pcall(cluster.proxy, "sandbox_manager", "@sandbox_manager")
        if ok then self.sandbox_manager = proxy end
    end
    if epoch ~= self.epoch or revision ~= self.revision then
        return self:_sandbox_policies_snapshot()
    end
end

function Center:_sync()
    self.revision = self.revision + 1
    if self.gateway then
        local code = rpc.call(self.gateway, "update", self.key, self:_snapshot())
        if code ~= error_code.succ and nodes.reconnect then
            nodes.reconnect("gateway")
        end
    end
    if self.sandbox_manager then
        local ok, code = pcall(rpc.call, self.sandbox_manager, "update_policies", self.key,
            self:_sandbox_policies_snapshot())
        if not ok then
            log.failure("app_center", "push sandbox policies", code)
        elseif code ~= error_code.succ and nodes.reconnect then
            nodes.reconnect("sandbox_manager")
        end
    end
end

function Center:register(_, id, key, port, generation, slot)
    if slot ~= nil and slot ~= "prod" and slot ~= "test" then
        return false
    end
    local norm_slot = slot == "test" and "test" or "prod"
    local app = norm_slot == "test" and self.test_apps[id] or self.apps[id]
    if not app or type(app.key) ~= "string" or app.key == ""
        or type(key) ~= "string" or not crypto.equals(app.key, key)
        or not app.host or not self:_desired(app, norm_slot)
        or self.freezing or app.transition == "disabling" then
        return false
    end
    assert(math.type(port) == "integer" and port > 0 and port <= 65535 and type(generation) == "string")
    local host = app.host:find(":", 1, true) and ("[" .. app.host .. "]") or app.host
    local endpoint = host .. ":" .. port
    local gateway_endpoint = config.cluster and config.cluster.peers and config.cluster.peers.gateway or nil
    if app.address and app.generation == generation and app.endpoint == endpoint then
        app.last_seen = skynet.now()
        return true, gateway_endpoint
    end
    local address = nodes.application(id, endpoint, true, norm_slot)
    local code, actual, instance, count, version = rpc.call(address, "hello", key)
    if code ~= error_code.succ or actual ~= id or instance ~= generation
        or type(count) ~= "number" or count < 1
        or (version ~= nil and type(version) ~= "string")
        or app.key ~= key or self.freezing or not self:_desired(app, norm_slot) or app.transition == "disabling" then
        return false
    end
    app.version = version
    app.address, app.endpoint, app.generation, app.count = address, endpoint, generation, count
    app.last_seen = skynet.now()
    if app.transition == "unavailable" and app.checked then
        app.transition = nil
        app.enabled = true
        self:_sync()
    elseif app.enabled then
        self:_sync()
    end
    return true, gateway_endpoint
end

function Center:_set(app, enabled)
    if enabled and app.enabled and not app.transition then return end
    app.transition = enabled and "enabling" or "disabling"
    app.enabled = false
    self:_sync()
    if enabled then
        Deployment.start(self, app)
    else
        Deployment.stop(self, app)
    end
    app.transition, app.checked = nil, true
    self:_sync()
end

function Center:_manage(id, operation, ...)
    if not Frame.valid_app(id) or Frame.is_reserved_app(id) then return failure("应用 ID 无效") end
    local ok, result = pcall(AppCatalog.lock(self, id), function(...)
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, id)
        return operation(self, id, ...)
    end, ...)
    if not ok then
        local detail = type(result) == "table" and type(result.message) == "string" and result.message or result
        log.failure("app_center", "manage " .. id, detail)
        local message, retryable = extract_error_message(result, "应用管理失败")
        local doc = self.documents[id]
        local revoking = AppCatalog.has_pending_removal(doc)
        return failure(message, retryable or self.uncertain[id] == true or revoking == true)
    end
    return type(result) == "table" and result or { ret = error_code.succ, request_id = result }
end

---平台应用内部 RPC：代用户发起新建应用立项申请（与前端应用中心立项走同一通道且幂等）。
function Center:platform_create_app(_, caller_app_id, caller_key, args)
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    if not AppCatalog.valid_app_name(args.name) then
        return { ok = false, error = "应用名称无效" }
    end
    if not AppCatalog.valid_description(args.description) then
        return { ok = false, error = "应用简介无效" }
    end
    local perm = self:_check_user_permission(args.user_id, args.app_id)
    if not perm.ok then return { ok = false, error = perm.error or "用户身份无效" } end
    local ok, res = pcall(AppCatalog.lock(self, args.app_id), function()
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, args.app_id)
        return AppCatalog.request_create(self, args.app_id, {
            name = args.name,
            description = args.description,
        }, {
            user_id = perm.user_id,
            username = perm.username,
        })
    end)
    if not ok then
        local msg = extract_error_message(res, "提交立项申请失败")
        return { ok = false, error = msg }
    end
    res.ok = true
    return res
end

---平台应用内部 RPC：仅限 agent 调用，鉴权并返回指定应用 Gitea 私有仓地址与单仓读写机器人凭据（供主容器裸仓同步）。
function Center:platform_get_app_repo(_, caller_app_id, caller_key, args)
    if caller_app_id ~= "agent" then
        return { ok = false, error = "仅 Agent 平台应用可查询应用仓库凭据" }
    end
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    if AppCatalog.is_platform_app(args.app_id) then
        return { ok = false, error = "平台内置应用不托管于子应用 Gitea 仓库" }
    end
    local app_id = args.app_id
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok then return { ok = false, error = perm.error or "用户身份无效" } end

    local ok, res = pcall(AppCatalog.lock(self, app_id), function()
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, app_id)
        local doc = self.documents[app_id]
        if not AppCatalog.is_created(doc) then
            if args.create_if_missing == true then
                local name = (type(args.name) == "string" and args.name ~= "" and args.name) or app_id
                local create_res = AppCatalog.request_create(self, app_id, {
                    name = name,
                    description = args.description or "",
                }, {
                    user_id = perm.user_id,
                    username = perm.username,
                })
                if create_res.status == "pending_create" then
                    return {
                        ok = true,
                        status = "pending_create",
                        app_id = app_id,
                        name = create_res.name,
                        request_id = create_res.request_id,
                    }
                end
            end
            error("应用尚未完成立项审批", 0)
        end
        if AppCatalog.has_pending_removal(doc) then
            error("应用下架清理未完成，请稍后重试", 0)
        end
        if not perm.is_app_admin then
            error("当前用户不是该应用的管理员，无权访问应用仓库", 0)
        end
        local gitea_cfg = assert(self:_gitea_config(), "当前环境未配置 Gitea 服务")
        assert(type(doc.git_repo) == "table" and type(doc.git_repo.org) == "string" and doc.git_repo.org ~= ""
            and type(doc.git_repo.repo) == "string" and doc.git_repo.repo ~= ""
            and type(doc.git_repo.bot_username) == "string" and type(doc.git_repo.bot_token) == "string",
            "该应用尚未分配 Gitea 仓库（如为旧测试应用请先下架后重新立项）")
        local repo_url = GiteaClient.repo_clone_url(gitea_cfg, doc.git_repo)
        return {
            ok = true,
            status = "ready",
            app_id = app_id,
            repo_url = repo_url,
            git_username = doc.git_repo.bot_username,
            git_token = doc.git_repo.bot_token,
            gitea_insecure = gitea_cfg.insecure == true,
            org = doc.git_repo.org,
            repo = doc.git_repo.repo,
        }
    end)
    if not ok then
        return { ok = false, error = extract_error_message(res, "获取应用仓库凭据失败") }
    end
    return res
end

---平台应用内部 RPC：单向调度 App Builder 从受保护 main 历史 commit_sha 执行封闭构建，
---由 App Center 持有整链互斥 building_apps、统一写前短锁重检与精准单点镜像回收。
function Center:platform_build_test_app(_, caller_app_id, caller_key, args)
    if caller_app_id ~= "agent" then
        return { ok = false, error = "仅 Agent 平台应用可触发平台封闭构建" }
    end
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    if AppCatalog.is_platform_app(args.app_id) then
        return { ok = false, error = "平台内置应用不可部署业务测试槽" }
    end
    if args.as_admin ~= nil and type(args.as_admin) ~= "boolean" then
        return { ok = false, error = "as_admin 必须是布尔值" }
    end
    local app_id = args.app_id
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok then return { ok = false, error = perm.error or "用户身份无效" } end

    if self.building_apps[app_id] then
        return { ok = false, busy = true, error = "该应用已有构建正在进行中，请稍后重试" }
    end
    self.building_apps[app_id] = true
    local _building_guard <close> = setmetatable({}, {
        __close = function()
            self.building_apps[app_id] = nil
        end,
    })
    local _ = _building_guard

    local as_admin = args.as_admin ~= false
    local reset = args.reset == true
    local req_name = (type(args.name) == "string" and args.name ~= "") and args.name or nil

    -- 1. 短锁 1：未立项则幂等提立项；已立项则核对权限、Gitea 仓与推镜机器人并快照构建上下文。
    local ok_snap, snap = pcall(AppCatalog.lock(self, app_id), function()
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, app_id)
        local doc = self.documents[app_id]
        if not AppCatalog.is_created(doc) then
            local name = req_name or app_id
            local create_res = AppCatalog.request_create(self, app_id, {
                name = name,
                description = args.description or "",
            }, {
                user_id = perm.user_id,
                username = perm.username,
            })
            if create_res.status == "pending_create" then
                return {
                    pending_create = {
                        ok = true,
                        status = "pending_create",
                        app_id = app_id,
                        name = create_res.name,
                        request_id = create_res.request_id,
                    },
                }
            end
            doc = self.documents[app_id]
        end
        assert(not AppCatalog.has_pending_removal(doc), "下架清理未完成，请重试")
        if not perm.is_app_admin then
            error("当前用户不是该应用的管理员，无权部署测试槽", 0)
        end
        local commit_sha = args.commit_sha
        assert(type(commit_sha) == "string" and #commit_sha == 40 and commit_sha:match("^[0-9a-f]+$"),
            "缺少有效的 40 位十六进制 commit_sha，请先通过 app_repo(push) 推送代码到 main 分支")
        local gitea_cfg = assert(self:_gitea_config(), "当前环境未配置 Gitea 服务")
        assert(type(doc.git_repo) == "table" and type(doc.git_repo.org) == "string" and doc.git_repo.org ~= ""
            and type(doc.git_repo.repo) == "string" and doc.git_repo.repo ~= ""
            and type(doc.git_repo.bot_username) == "string" and type(doc.git_repo.bot_token) == "string",
            "该应用尚未分配 Gitea 仓库（如为旧测试应用请先下架后重新立项）")
        local repo_url = GiteaClient.repo_clone_url(gitea_cfg, doc.git_repo)
        if not self.gitea_platform then
            self:_ensure_gitea_platform()
        end
        local push_bot = type(self.gitea_platform) == "table" and self.gitea_platform.push_bot or nil
        assert(type(push_bot) == "table" and type(push_bot.username) == "string" and type(push_bot.token) == "string",
            "Gitea 推镜机器人凭据尚未就绪，请稍后重试")
        return {
            build_id = crypto.random_hex(16),
            commit_sha = commit_sha,
            expected_lifecycle_id = doc.lifecycle_id,
            test_quota = AppCatalog.effective_test_quota(doc),
            repo_url = repo_url,
            org = doc.git_repo.org or gitea_cfg.org,
            registry_host = gitea_cfg.registry_host,
            gitea_insecure = gitea_cfg.insecure == true,
            git_username = doc.git_repo.bot_username,
            git_token = doc.git_repo.bot_token,
            push_username = push_bot.username,
            push_token = push_bot.token,
        }
    end)
    if not ok_snap then
        return { ok = false, error = extract_error_message(snap, "准备构建上下文失败") }
    end
    if snap.pending_create then
        return snap.pending_create
    end

    -- 2. 锁外单向调用 App Builder 集群 RPC（210s），不占用应用锁。
    local b_code, built = self:_call_app_builder("build_from_git", {
        app_id = app_id,
        build_id = snap.build_id,
        commit_sha = snap.commit_sha,
        repo_url = snap.repo_url,
        registry_host = snap.registry_host,
        org = snap.org,
        git_username = snap.git_username,
        git_token = snap.git_token,
        push_username = snap.push_username,
        push_token = snap.push_token,
        gitea_insecure = snap.gitea_insecure,
        test_quota = snap.test_quota,
    })
    if b_code ~= error_code.succ or type(built) ~= "table" then
        return { ok = false, error = type(built) == "string" and built or "调用应用构建器失败或超时，请刷新测试槽状态确认结果" }
    end
    if built.ok ~= true then
        return {
            ok = false,
            busy = built.busy == true or nil,
            error = built.error or "应用构建失败",
        }
    end

    -- 3. 正常构建分支：锁外持 bot-pull 抽客户端包并校清单；失败时确定未落库，精准清理孤儿镜像。
    local packaged
    local stage_cleanup
    if built.status == "built" then
        if type(built.image_id) ~= "string" or not built.image_id:find("@sha256:", 1, true) then
            return { ok = false, error = "构建器未返回不可变 @sha256 镜像摘要" }
        end
        local ok_pkg, pkg_res = pcall(Deployment.package, { app_id = app_id, image = built.image_id },
            self:_package_opts_for_image(built.image_id, { allow_sandboxes = false }))
        if not ok_pkg then
            self:_prune_unreferenced_image(app_id, built.image_id, built.image)
            return { ok = false, error = extract_error_message(pkg_res, "提取测试镜像产物失败") }
        end
        packaged = pkg_res
        stage_cleanup = setmetatable({}, {
            __close = function()
                if packaged and packaged.stage then
                    local removed, err = pcall(Packages.remove_tree, packaged.stage)
                    if not removed then log.failure("app_center", "cleanup test stage " .. app_id, err) end
                end
            end,
        })
    elseif built.status ~= "quota_exceeded" then
        return { ok = false, error = "构建器返回未知状态: " .. tostring(built.status) }
    end
    local _stage_guard <close> = stage_cleanup
    local _ = _stage_guard

    -- 4. 正常构建与 quota_exceeded 共用同一短锁写前检查（refresh + lifecycle_id / 未下架 / 当前管理员权限 / 最新额度）。
    local committed_new_image = false
    local old_image_id, old_image = nil, nil
    local ok_apply, result = pcall(AppCatalog.lock(self, app_id), function()
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, app_id)
        local doc = assert(self.documents[app_id], "应用已不存在")
        assert(AppCatalog.is_created(doc) and not AppCatalog.has_pending_removal(doc),
            "应用状态已变更或正在下架，拒绝更新测试槽")
        assert(doc.lifecycle_id == snap.expected_lifecycle_id,
            "应用生命周期已变更（可能已下架并重新立项），拒绝更新测试槽")

        local latest_perm = self:_check_user_permission(perm.user_id, app_id)
        if not latest_perm.ok or not latest_perm.is_app_admin then
            error(latest_perm.error or "当前用户已失去该应用管理权限，拒绝执行测试部署与额度申请", 0)
        end

        if built.status == "quota_exceeded" then
            local quota_pending = AppCatalog.check_or_request_test_quota(self, app_id, built.deploy, {
                user_id = perm.user_id,
                username = perm.username,
            })
            if quota_pending then
                self:_sync()
                return {
                    ok = true,
                    status = "pending_test_quota",
                    app_id = app_id,
                    request_id = quota_pending.request_id,
                    requested = quota_pending.requested,
                    approved = quota_pending.approved,
                }
            end
            return {
                ok = false,
                retryable = true,
                error = "测试资源额度已获批放行，请重新触发构建以完成编译与部署",
            }
        end

        local quota_pending = AppCatalog.check_or_request_test_quota(self, app_id, packaged.deploy, {
            user_id = perm.user_id,
            username = perm.username,
        })
        if quota_pending then
            self:_sync()
            return {
                ok = true,
                status = "pending_test_quota",
                app_id = app_id,
                request_id = quota_pending.request_id,
                requested = quota_pending.requested,
                approved = quota_pending.approved,
            }
        end

        if reset then
            local running = self.test_apps[app_id]
            if running then
                local stopped = self:_change(running, false)
                if stopped.ret ~= error_code.succ then
                    error("停用旧测试槽未完成，请重试", 0)
                end
                self.test_apps[app_id] = nil
            end
            Deployment.manage({ app_id = app_id, image = built.image_id, slot = "test" }, "remove")
            self:_sync()
        end

        local merged_report = {
            app_id = app_id,
            build_id = snap.build_id,
            commit_sha = snap.commit_sha,
            image = built.image,
            image_id = built.image_id,
            version = built.version,
            name = built.name or req_name,
        }
        local slot, pending_quota, missing_required, replaced_id, replaced_img = AppCatalog.apply_test_build(
            self, app_id, merged_report, packaged,
            {
                reset = reset,
                updated_by = perm.username,
                user_id = perm.user_id,
            }
        )
        if not slot and pending_quota then
            self:_sync()
            return {
                ok = true,
                status = "pending_test_quota",
                app_id = app_id,
                request_id = pending_quota.request_id,
                requested = pending_quota.requested,
                approved = pending_quota.approved,
            }
        end
        committed_new_image = true
        old_image_id, old_image = replaced_id, replaced_img
        AppCatalog.prune_packages(self, app_id)

        if missing_required and #missing_required > 0 then
            if self.test_apps[app_id] and self.test_apps[app_id].enabled then
                self:_change(self.test_apps[app_id], false)
            end
            self:_sync()
            return {
                ok = true,
                status = "needs_test_settings",
                app_id = app_id,
                build_id = snap.build_id,
                commit_sha = snap.commit_sha,
                image = slot.image,
                image_id = slot.image_id,
                version = slot.version,
                name = slot.name,
                missing_keys = missing_required,
            }
        end
        if self.test_apps[app_id] then
            self.test_apps[app_id].retry_at = nil
        end
        local start_res = self:_reconcile_test(app_id)
        if type(start_res) == "table" and start_res.ret ~= error_code.succ then
            return {
                ok = true,
                status = "start_failed",
                app_id = app_id,
                build_id = snap.build_id,
                commit_sha = snap.commit_sha,
                image = slot.image,
                image_id = slot.image_id,
                version = slot.version,
                name = slot.name,
                error = start_res.error and start_res.error.message or "测试槽启动未就绪",
            }
        end
        local test_url, url_err = self:_issue_test_url(perm.user_id, perm.username, app_id, as_admin)
        if not test_url then
            return { ok = false, error = url_err }
        end
        return {
            ok = true,
            status = "running",
            app_id = app_id,
            build_id = snap.build_id,
            commit_sha = snap.commit_sha,
            image = slot.image,
            image_id = slot.image_id,
            version = slot.version,
            name = slot.name,
            test_url = test_url,
            as_admin = as_admin,
        }
    end)

    -- 5. 锁外精准镜像回收（center.uncertain[app_id] 期间严禁删除任何镜像！）
    if built.status == "built" then
        if not committed_new_image then
            self:_prune_unreferenced_image(app_id, built.image_id, built.image)
        elseif old_image_id then
            self:_prune_unreferenced_image(app_id, old_image_id, old_image)
        end
    end

    if not ok_apply then
        return { ok = false, error = extract_error_message(result, "部署测试槽失败") }
    end
    return result
end

---平台应用内部 RPC：代码层把关读取指定应用测试槽（app-test-<hash>-*）Pod 尾部日志。
function Center:platform_get_test_logs(_, caller_app_id, caller_key, args)
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local app_id = args.app_id
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok or not perm.is_app_admin then
        return { ok = false, error = "当前用户不是该应用的管理员，无权查看测试槽日志" }
    end
    local doc = self.documents[app_id]
    if not doc or not doc.test_slot then
        return { ok = false, error = "该应用当前没有已部署的测试槽" }
    end
    local ok, res = pcall(Deployment.logs, app_id, args.tail_lines)
    if not ok then
        local msg = extract_error_message(res, "读取测试槽日志失败")
        return { ok = false, error = msg }
    end
    return {
        ok = true,
        app_id = app_id,
        found = res.found == true,
        pod = res.pod or "",
        logs = res.logs or "",
    }
end

---平台应用内部 RPC：将测试槽已验证的不可变 @sha256 镜像晋升提交为正式发布待审申请。
function Center:platform_submit_release(_, caller_app_id, caller_key, args)
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local app_id = args.app_id
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok or not perm.is_app_admin then
        return { ok = false, error = "当前用户不是该应用的管理员，无权提交正式发布" }
    end
    local res = self:_manage(app_id, AppCatalog.submit_release, {
        name = args.name,
        exception_note = args.exception_note,
    })
    if res.ret ~= error_code.succ then
        return { ok = false, error = res.error and res.error.message or "提交正式发布失败" }
    end
    return { ok = true, app_id = app_id, request_id = res.request_id }
end

function Center:_prepare_ai_review_snapshot(app_id)
    local snap_ok, snap = pcall(AppCatalog.lock(self, app_id), function()
        assert(not self.freezing and not self.closed, "节点正在关闭")
        AppCatalog.refresh(self, app_id)
        local doc = assert(self.documents[app_id], "应用未立项")
        assert(AppCatalog.is_created(doc), "应用尚未完成立项审批")
        assert(not AppCatalog.has_pending_removal(doc), "下架清理未完成，请重试")
        local slot = assert(doc.test_slot, "当前没有已部署的测试槽版本可供审查")
        assert(type(slot.image_id) == "string" and slot.image_id:find("@sha256:", 1, true),
            "测试槽镜像缺少不可变 @sha256 摘要")
        assert(type(slot.commit_sha) == "string" and #slot.commit_sha == 40,
            "测试槽缺少不可变 commit_sha，请重新通过平台构建部署测试槽")
        assert(not (type(doc.pending) == "table" and doc.pending.image_id == slot.image_id),
            "该镜像已提交待审，审查结果随申请冻结；如需重审请等待管理员驳回")
        local reviewed_name = slot.name or doc.name or app_id
        if type(slot.ai_review) == "table"
            and slot.ai_review.image_id == slot.image_id
            and slot.ai_review.commit_sha == slot.commit_sha
            and slot.ai_review.status == enum.ai_review_status.completed then
            return {
                cached = true,
                image_id = slot.image_id,
                commit_sha = slot.commit_sha,
                reviewed_name = reviewed_name,
                ai_review = table.deep_copy(slot.ai_review),
            }
        end
        local gitea_cfg = assert(self:_gitea_config(), "当前环境未配置 Gitea 服务")
        assert(type(doc.git_repo) == "table" and type(doc.git_repo.org) == "string" and doc.git_repo.org ~= ""
            and type(doc.git_repo.repo) == "string" and doc.git_repo.repo ~= ""
            and type(doc.git_repo.bot_username) == "string" and type(doc.git_repo.bot_token) == "string",
            "该应用缺少 Gitea 仓库与单仓凭据")
        local repo_url = GiteaClient.repo_clone_url(gitea_cfg, doc.git_repo)
        local base_commit_sha = AppCatalog.incremental_base_commit(doc)
        return {
            cached = false,
            app_id = app_id,
            image_id = slot.image_id,
            commit_sha = slot.commit_sha,
            base_commit_sha = base_commit_sha,
            reviewed_name = reviewed_name,
            repo_url = repo_url,
            git_username = doc.git_repo.bot_username,
            git_token = doc.git_repo.bot_token,
            gitea_insecure = gitea_cfg.insecure == true,
            app_meta = {
                app_id = app_id,
                name = reviewed_name,
                description = (slot.client and slot.client.description) or doc.description or "",
                category = (slot.client and slot.client.category) or "",
                introduction = (slot.client and slot.client.introduction) or "",
                release_notes = (slot.client and slot.client.release_notes) or "",
            },
        }
    end)
    if not snap_ok then
        return nil, extract_error_message(snap, "读取待审测试槽状态失败")
    end
    return snap, nil
end

---统一启动或复用单应用 AI 审查单飞任务（UI 按钮与 Agent ai_review_release 工具共用同一运行态与 @ai_reviewer 通道）。
---@param app_id string
---@return table
function Center:_start_ai_review(app_id)
    if self.building_apps[app_id] then
        return { ok = false, retryable = true, error = "该应用正在构建测试版本，请等待构建完成后再运行 AI 审查" }
    end
    local existing = self.ai_review_running[app_id]
    if type(existing) == "table" then
        return { ok = true, status = "reviewing", task = existing }
    end
    local snap, snap_err = self:_prepare_ai_review_snapshot(app_id)
    if not snap then
        return { ok = false, error = snap_err }
    end
    if snap.cached then
        return {
            ok = true,
            status = "cached",
            image_id = snap.image_id,
            commit_sha = snap.commit_sha,
            reviewed_name = snap.reviewed_name,
            ai_review = snap.ai_review,
        }
    end
    -- 在锁外查询返回后再次核对防重入，避免并发请求同时穿过快照阶段启动双份审查。
    existing = self.ai_review_running[app_id]
    if type(existing) == "table" then
        return { ok = true, status = "reviewing", task = existing }
    end
    local agent_app = self.apps["agent"]
    if type(agent_app) ~= "table" or not agent_app.enabled
        or type(agent_app.endpoint) ~= "string" or agent_app.endpoint == ""
        or type(agent_app.key) ~= "string" or agent_app.key == "" then
        return { ok = false, retryable = true, error = "内置 Agent 尚未在线，请稍后再试" }
    end
    local task = {
        app_id = app_id,
        image_id = snap.image_id,
        commit_sha = snap.commit_sha,
        waiters = {},
        done = false,
        result = nil,
    }
    -- 审查运行态与瞬时基础设施错误均仅存进程内存、绝不存库也不经 AppCenterChangedNtf 广播，前端复用权限过滤后的服务页轮询读取结果。
    self.ai_review_errors[app_id] = nil
    self.ai_review_running[app_id] = task
    skynet.fork(function()
        local outcome
        local _guard <close> = setmetatable({}, {
            __close = function()
                task.done = true
                task.result = outcome or { ok = false, retryable = true, error = "AI 审查异常中止，请重试" }
                if self.ai_review_running[app_id] == task then
                    self.ai_review_running[app_id] = nil
                end
                for _, co in ipairs(task.waiters) do
                    pcall(skynet.wakeup, co)
                end
                task.waiters = {}
            end,
        })
        local _ = _guard
        local code, res = self:_call_ai_reviewer(snap)
        if code ~= error_code.succ or type(res) ~= "table" or res.ok ~= true or type(res.report) ~= "table" then
            local detail = type(res) == "table" and tostring(res.error or "") or tostring(res or code)
            if detail == "" then detail = "触发 AI 审查失败，请稍后重试" end
            log.failure("app_center", "run_ai_review app=" .. app_id, detail)
            self.ai_review_errors[app_id] = {
                image_id = snap.image_id,
                commit_sha = snap.commit_sha,
                reviewed_name = snap.reviewed_name,
                error = detail,
                reviewed_at = os.time(),
                review_mode = snap.base_commit_sha and "incremental" or "full",
                base_commit_sha = snap.base_commit_sha,
            }
            outcome = { ok = false, retryable = true, error = detail }
            return
        end
        local saved = self:_manage(app_id, function(center, id)
            local report, was_saved = AppCatalog.save_ai_review(center, id, {
                image_id = snap.image_id,
                commit_sha = snap.commit_sha,
                reviewed_name = snap.reviewed_name,
                ai_review = res.report,
            })
            return { ret = error_code.succ, ai_review = report, saved = was_saved }
        end)
        if saved.ret ~= error_code.succ then
            local save_err = tostring(saved.error and saved.error.message or "保存审查结果失败")
            log.failure("app_center", "save_ai_review app=" .. app_id, save_err)
            self.ai_review_errors[app_id] = {
                image_id = snap.image_id,
                commit_sha = snap.commit_sha,
                reviewed_name = snap.reviewed_name,
                error = save_err,
                reviewed_at = os.time(),
                review_mode = snap.base_commit_sha and "incremental" or "full",
                base_commit_sha = snap.base_commit_sha,
            }
            outcome = { ok = false, retryable = true, error = save_err }
            return
        end
        self.ai_review_errors[app_id] = nil
        outcome = {
            ok = true,
            app_id = app_id,
            image_id = snap.image_id,
            commit_sha = snap.commit_sha,
            cached = saved.saved == false,
            ai_review = saved.ai_review,
        }
    end)
    return { ok = true, status = "reviewing", task = task }
end

---平台应用内部 RPC：仅限 agent 调用，与 UI 按钮共用单飞运行态与 @ai_reviewer 通道并同步等待完成结果。
function Center:platform_run_ai_review(_, caller_app_id, caller_key, args)
    if caller_app_id ~= "agent" then
        return { ok = false, error = "仅 Agent 平台应用可调用 AI 审查运行接口" }
    end
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local app_id = args.app_id
    if AppCatalog.is_platform_app(app_id) then
        return { ok = false, error = "平台内置应用无需执行测试槽 AI 审查" }
    end
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok or not perm.is_app_admin then
        return { ok = false, error = "当前用户不是该应用的管理员，无权执行上架前 AI 审查" }
    end
    local started = self:_start_ai_review(app_id)
    if not started.ok then
        return { ok = false, retryable = started.retryable, error = started.error }
    end
    if started.status == "cached" then
        return {
            ok = true,
            app_id = app_id,
            image_id = started.image_id,
            commit_sha = started.commit_sha,
            cached = true,
            ai_review = started.ai_review,
        }
    end
    local task = started.task
    if not task.done then
        local co = coroutine.running()
        task.waiters[#task.waiters + 1] = co
        skynet.wait(co)
    end
    return task.result
end

---平台应用内部 RPC：仅限 agent 调用，鉴权并返回轻量 Gitea 直读审查任务单（命中三元组缓存则直接返回）。
function Center:platform_prepare_ai_review(_, caller_app_id, caller_key, args)
    if caller_app_id ~= "agent" then
        return { ok = false, error = "仅 Agent 平台应用可调用 AI 审查准备接口" }
    end
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local app_id = args.app_id
    if AppCatalog.is_platform_app(app_id) then
        return { ok = false, error = "平台内置应用无需执行测试槽 AI 审查" }
    end
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok or not perm.is_app_admin then
        return { ok = false, error = "当前用户不是该应用的管理员，无权执行上架前 AI 审查" }
    end
    local snap, snap_err = self:_prepare_ai_review_snapshot(app_id)
    if not snap then
        return { ok = false, error = snap_err }
    end
    if snap.cached then
        return {
            ok = true,
            app_id = app_id,
            image_id = snap.image_id,
            commit_sha = snap.commit_sha,
            reviewed_name = snap.reviewed_name,
            cached = true,
            ai_review = snap.ai_review,
        }
    end
    return {
        ok = true,
        app_id = app_id,
        image_id = snap.image_id,
        commit_sha = snap.commit_sha,
        base_commit_sha = snap.base_commit_sha,
        reviewed_name = snap.reviewed_name,
        cached = false,
        repo_url = snap.repo_url,
        git_username = snap.git_username,
        git_token = snap.git_token,
        gitea_insecure = snap.gitea_insecure,
        app_meta = snap.app_meta,
    }
end

---平台应用内部 RPC：仅限 agent 调用，持久化 AI 审查报告并绑定当前测试槽镜像、提交与名称。
function Center:platform_save_ai_review(_, caller_app_id, caller_key, args)
    if caller_app_id ~= "agent" then
        return { ok = false, error = "仅 Agent 平台应用可调用 AI 审查保存接口" }
    end
    local ok_caller, caller_err = self:_verify_platform_caller(caller_app_id, caller_key)
    if not ok_caller then return { ok = false, error = caller_err } end
    if self.freezing or self.closed then return { ok = false, error = "应用中心正在关闭" } end
    if type(args) ~= "table" or not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local app_id = args.app_id
    local perm = self:_check_user_permission(args.user_id, app_id)
    if not perm.ok or not perm.is_app_admin then
        return { ok = false, error = "当前用户不是该应用的管理员，无权保存 AI 审查报告" }
    end
    local res = self:_manage(app_id, function(center, id)
        local report, saved = AppCatalog.save_ai_review(center, id, {
            image_id = args.image_id,
            commit_sha = args.commit_sha,
            reviewed_name = args.reviewed_name,
            ai_review = args.ai_review,
        })
        return { ret = error_code.succ, ai_review = report, saved = saved }
    end)
    if res.ret ~= error_code.succ then
        return { ok = false, error = res.error and res.error.message or "保存 AI 审查报告失败" }
    end
    self.ai_review_errors[app_id] = nil
    return {
        ok = true,
        app_id = app_id,
        ai_review = res.ai_review,
        saved = res.saved == true,
    }
end

local function build_test_slot_view(slot_doc, test_app, ai_review_running, ai_review_error)
    if type(slot_doc) ~= "table" then return nil end
    local effective_review = slot_doc.ai_review
    if not ai_review_running
        and type(ai_review_error) == "table"
        and ai_review_error.image_id == slot_doc.image_id
        and ai_review_error.commit_sha == slot_doc.commit_sha
        and (type(effective_review) ~= "table" or effective_review.status ~= "completed") then
        effective_review = {
            status = "failed",
            error = ai_review_error.error,
            image_id = slot_doc.image_id,
            commit_sha = slot_doc.commit_sha,
            reviewed_name = ai_review_error.reviewed_name or slot_doc.name,
            reviewed_at = ai_review_error.reviewed_at,
            review_mode = ai_review_error.review_mode,
            base_commit_sha = ai_review_error.base_commit_sha,
        }
    end
    return {
        image = slot_doc.image,
        image_id = slot_doc.image_id,
        commit_sha = slot_doc.commit_sha,
        version = slot_doc.version,
        enabled = test_app and test_app.enabled or false,
        instances = test_app and test_app.count or 0,
        transition = test_app and test_app.transition or nil,
        client = slot_doc.client,
        deploy = slot_doc.deploy,
        updated_by = slot_doc.updated_by,
        ai_review = effective_review,
        ai_review_running = ai_review_running == true,
    }
end

local function catalog_developer(id, doc)
    if id == "app-center" or AppCatalog.is_platform_app(id) then
        return "平台内置"
    end
    local creator = type(doc) == "table" and doc.creator_username or nil
    if type(creator) == "string" and creator ~= "" then
        return creator
    end
    return nil
end

local function can_read_preview_asset(client, digest, path)
    return type(client) == "table"
        and client.digest == digest
        and type(path) == "string"
        and StoreMeta.declared_asset_paths(client)[path] == true
end

function Center:_test_catalog_page(scope_app_id, after)
    if after ~= "" and not Frame.valid_app(after) then return failure("无效的目录游标") end
    local page = { ret = error_code.succ, catalog = {}, services = {}, administrator = false }
    if after == "" or scope_app_id > after then
        local doc = self.documents[scope_app_id]
        local slot = doc and doc.test_slot or nil
        if slot then
            local test_app = self.test_apps[scope_app_id]
            local online = test_app and test_app.enabled or false
            page.catalog[1] = {
                app_id = scope_app_id,
                name = slot.name or doc.name or scope_app_id,
                online = online,
                version = (online and test_app.version) or slot.version or nil,
                client = slot.client,
                is_test = true,
                developer = catalog_developer(scope_app_id, doc),
            }
        end
    end
    return page
end

function Center:_catalog_page(identity, after)
    if after ~= "" and not Frame.valid_app(after) then return failure("无效的目录游标") end
    local administrator = identity.administrator == true
    local ids = { "app-center" }
    for id in pairs(self.documents) do ids[#ids + 1] = id end
    table.sort(ids)
    local page = { ret = error_code.succ, catalog = {}, services = {}, administrator = administrator }
    local limits = Frame.limits()
    local page_target_bytes = limits.fragment_chunk_bytes
    local count = 0
    for _, id in ipairs(ids) do
        if id > after then
            local prev_cat_n = #page.catalog
            local prev_svc_n = #page.services
            local previous = page.next_app_id
            local ok_entry, entry_status = pcall(function()
                local doc, app = self.documents[id], self.apps[id]
                local test_app = self.test_apps[id]
                local approved = doc and not doc.removed and doc.approved or nil
                local catalog, service
                local online = app and app.enabled or false
                if id == "app-center" then
                    catalog = {
                        app_id = id,
                        name = "应用中心",
                        online = true,
                        version = app.version,
                        developer = "平台内置",
                    }
                    if administrator then
                        service = {
                            app_id = id,
                            name = catalog.name,
                            instances = 1,
                            enabled = true,
                            created = true,
                            is_app_admin = true,
                        }
                    end
                elseif doc then
                    if approved then
                        catalog = {
                            app_id = id,
                            name = approved.name,
                            online = online,
                            version = online and app.version or nil,
                            client = approved.client,
                            developer = catalog_developer(id, doc),
                        }
                    end
                    local app_admin = is_identity_app_admin(identity, id)
                    local own_pending_create = doc.pending_create ~= nil
                        and doc.pending_create.applicant_user_id == identity.user_id
                    local visible_state = not doc.removed or doc.pending ~= nil or doc.pending_create ~= nil
                        or doc.test_slot ~= nil or doc.pending_test_quota ~= nil or app ~= nil or doc.created == true
                    if visible_state and (administrator or app_admin or own_pending_create) then
                        local version = approved or doc.pending or doc.test_slot or doc.pending_create
                            or doc.approved or doc.last
                        local display_name = (version and version.name) or doc.name or id
                        service = {
                            app_id = id,
                            name = display_name,
                            description = doc.description,
                            created = AppCatalog.is_created(doc),
                            is_app_admin = app_admin,
                            lifecycle_id = doc.lifecycle_id,
                            approved = approved,
                            pending = doc.pending,
                            pending_create = doc.pending_create,
                            test_slot = build_test_slot_view(
                                doc.test_slot,
                                test_app,
                                self.ai_review_running[id] ~= nil,
                                self.ai_review_errors[id]
                            ),
                            test_quota = AppCatalog.effective_test_quota(doc),
                            pending_test_quota = doc.pending_test_quota,
                            last = doc.last,
                            instances = app and app.count or 0,
                            enabled = online,
                            can_set_enabled = AppCatalog.can_set_enabled(doc),
                            desired = doc.desired,
                            transition = app and app.transition,
                            settings = AppEnvironment.mask_settings(
                                approved and approved.deploy,
                                doc.pending and doc.pending.deploy,
                                doc.settings,
                                doc.secret_keys
                            ),
                            test_settings = AppEnvironment.mask_settings(
                                doc.test_slot and doc.test_slot.deploy,
                                nil,
                                doc.test_settings,
                                doc.test_secret_keys
                            ),
                        }
                    end
                end
                if not catalog and not service then
                    return "skip"
                end
                if catalog then page.catalog[prev_cat_n + 1] = catalog end
                if service then page.services[prev_svc_n + 1] = service end
                page.next_app_id = id
                -- 常规分页按单帧无分片阈值（192 KiB）控制；单条极限记录放宽至整包上限（4 MiB）交由网关透明分片下发。
                local encoded_len = #self.codec:encode_body("AppCenterListRes", page) + 6 + #"app-center"
                if count == 0 then
                    if encoded_len > limits.max_message_bytes then
                        error("应用目录单条记录超过消息上限", 0)
                    end
                    count = 1
                    return "added"
                elseif count == 64 or encoded_len > page_target_bytes then
                    return "full"
                else
                    count = count + 1
                    return "added"
                end
            end)
            if not ok_entry then
                while #page.catalog > prev_cat_n do table.remove(page.catalog) end
                while #page.services > prev_svc_n do table.remove(page.services) end
                page.next_app_id = previous
                log.failure("app_center", "catalog_page app=" .. id, entry_status)
            elseif entry_status == "full" then
                while #page.catalog > prev_cat_n do table.remove(page.catalog) end
                while #page.services > prev_svc_n do table.remove(page.services) end
                page.next_app_id = previous
                return page
            end
        end
    end
    page.next_app_id = nil
    return page
end

-- 包目录按摘要寻址且落盘后不变，按 app_id:digest 缓存清单，确保正式槽与测试槽互不覆盖。
function Center:_read_client_package(args)
    local root = config.app_center.client_package_root
    local cache_key = args.app_id .. ":" .. args.digest
    local cached = self.package_files[cache_key]
    if not cached or cached.digest ~= args.digest then
        cached = { digest = args.digest, files = Packages.files(root, args.app_id, args.digest) }
        self.package_files[cache_key] = cached
    end
    return Packages.read(root, args.app_id, args.digest, args.path, args.offset or 0, args.max_bytes,
        cached.files)
end

function Center:handle_request(identity, name, args)
    local test_scope = type(identity) == "table" and identity.test_scope or nil
    if test_scope then
        if name == "AppCenterListReq" then
            return self:_test_catalog_page(test_scope.app_id, args.after_app_id or "")
        end
        if name == "AppCenterClientPackageFileReq" then
            if args.app_id ~= test_scope.app_id then
                return failure("测试会话仅允许获取目标测试应用的客户端包")
            end
            local doc = self.documents[args.app_id]
            local slot = doc and doc.test_slot or nil
            if not (slot and slot.client and slot.client.digest == args.digest) then
                return failure("测试版客户端包已更新或不可用，请刷新后重新获取")
            end
            if type(args.max_bytes) ~= "number" or args.max_bytes < 1024 then
                return failure("客户端包分块上限无效")
            end
            local ok, data, size = pcall(self._read_client_package, self, args)
            if not ok then
                log.failure("app_center", "read test client package " .. tostring(args.app_id), data)
                return failure("客户端包文件或读取范围无效")
            end
            return { ret = error_code.succ, data = data, size = size }
        end
        return failure("测试会话无权执行此应用中心请求")
    end

    local administrator = identity.administrator == true
    if name == "AppCenterListReq" then return self:_catalog_page(identity, args.after_app_id or "") end
    if name == "AppCenterClientPackageFileReq" then
        local doc = self.documents[args.app_id]
        local approved = doc and not doc.removed and doc.approved
        local allowed = approved and approved.client and approved.client.digest == args.digest
        if not allowed and doc and not doc.removed
            and (administrator or is_identity_app_admin(identity, args.app_id)) then
            allowed = can_read_preview_asset(doc.pending and doc.pending.client, args.digest, args.path)
                or can_read_preview_asset(doc.test_slot and doc.test_slot.client, args.digest, args.path)
        end
        if not allowed then
            return failure("客户端包已更新或不可用，请刷新后重新获取")
        end
        if type(args.max_bytes) ~= "number" or args.max_bytes < 1024 then
            return failure("客户端包分块上限无效")
        end
        local ok, data, size = pcall(self._read_client_package, self, args)
        if not ok then
            log.failure("app_center", "read client package " .. tostring(args.app_id), data)
            return failure("客户端包文件或读取范围无效")
        end
        return { ret = error_code.succ, data = data, size = size }
    end

    if name == "AppCenterCreateAppReq" then
        if not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
            return failure("应用 ID 无效")
        end
        if not AppCatalog.valid_app_name(args.name) then
            return failure("应用名称无效")
        end
        if not AppCatalog.valid_description(args.description) then
            return failure("应用简介无效")
        end
        return self:_manage(args.app_id, function(center, id)
            local res = AppCatalog.request_create(center, id, args, {
                user_id = identity.user_id,
                username = identity.username,
            })
            return {
                ret = error_code.succ,
                request_id = res.request_id,
                auto_approved = res.auto_approved == true,
            }
        end)
    end

    if name == "AppCenterOpenTestReq" then
        if not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
            return failure("应用 ID 无效")
        end
        if not administrator and not is_identity_app_admin(identity, args.app_id) then
            return failure("需要该应用管理员或应用中心管理员权限")
        end
        local doc = self.documents[args.app_id]
        if not doc or not doc.test_slot then
            return failure("该应用当前没有运行中的测试槽")
        end
        local test_url, err = self:_issue_test_url(identity.user_id, identity.username, args.app_id, args.as_admin)
        if not test_url then
            return failure(err or "签发测试会话票据失败", true)
        end
        return { ret = error_code.succ, test_url = test_url }
    end

    if name == "AppCenterRemoveTestReq" then
        if not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
            return failure("应用 ID 无效")
        end
        if not administrator and not is_identity_app_admin(identity, args.app_id) then
            return failure("需要该应用管理员或应用中心管理员权限")
        end
        if self.building_apps[args.app_id] then
            return failure("该应用正在构建测试版本，请等待构建完成后再清理测试槽", true)
        end
        return self:_manage(args.app_id, function(center, id)
            local err_res = center:_teardown_test_slot(id)
            if err_res then return err_res end
            center:_sync()
            return { ret = error_code.succ }
        end)
    end

    if name == "AppCenterTestSettingsSetReq" then
        if not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
            return failure("应用 ID 无效")
        end
        if not administrator and not is_identity_app_admin(identity, args.app_id) then
            return failure("需要该应用管理员或应用中心管理员权限")
        end
        return self:_manage(args.app_id, function(center, id)
            local test_app = center.test_apps[id]
            assert(not (test_app and test_app.transition == "disable_failed"), "请先完成测试槽下线")
            local changed = AppCatalog.set_test_settings(center, id, args.settings)
            if not changed then return { ret = error_code.succ } end
            if test_app then test_app.retry_at = nil end
            local start_res = center:_reconcile_test(id)
            center:_sync()
            if type(start_res) == "table" and start_res.ret ~= error_code.succ then
                return start_res
            end
            return { ret = error_code.succ }
        end)
    end

    if name == "AppCenterRunAiReviewReq" then
        if not Frame.valid_app(args.app_id) or Frame.is_reserved_app(args.app_id) then
            return failure("应用 ID 无效")
        end
        if AppCatalog.is_platform_app(args.app_id) then
            return failure("平台内置应用无需执行测试槽 AI 审查")
        end
        if not administrator and not is_identity_app_admin(identity, args.app_id) then
            return failure("需要该应用管理员或应用中心管理员权限")
        end
        local started = self:_start_ai_review(args.app_id)
        if not started.ok then
            return failure(started.error, started.retryable)
        end
        if started.status == "cached" then
            return {
                ret = error_code.succ,
                status = "cached",
                ai_review = started.ai_review,
            }
        end
        return { ret = error_code.succ, status = "reviewing" }
    end

    if name == "AppCenterInfraGetReq" or name == "AppCenterInfraTestReq" or name == "AppCenterInfraSaveGiteaReq" then
        if type(identity) ~= "table" or identity.system_role ~= "super_admin" then
            return failure("仅超级管理员可查看或管理基础设施配置")
        end
        if name == "AppCenterInfraGetReq" then
            if config.app_center and config.app_center.deploy_mode == "external-local"
                and self.gitea_override == nil then
                pcall(self._load_gitea_admin_override, self)
            end
            local summary = InfraConfig.summary(config, self:_gitea_config(), self.gitea_credential_source)
            return {
                ret = error_code.succ,
                deploy_mode = summary.deploy_mode,
                mongo = summary.mongo,
                gitea = summary.gitea,
            }
        elseif name == "AppCenterInfraTestReq" then
            local target = type(args.target) == "string" and args.target or ""
            if target == "mongodb" then
                local code, ping_res = rpc.call_timeout(500, ".database", "ping")
                if code ~= error_code.succ or type(ping_res) ~= "table" or ping_res.ok ~= true then
                    return {
                        ret = error_code.succ,
                        target = "mongodb",
                        ok = false,
                        latency_ms = 0,
                        message = "MongoDB 连接检测失败（ping 未响应）",
                    }
                end
                local ms = math.tointeger(ping_res.latency_ms) or 0
                return {
                    ret = error_code.succ,
                    target = "mongodb",
                    ok = true,
                    latency_ms = ms,
                    message = string.format("MongoDB 连接正常（ping 耗时 %d ms）", ms),
                }
            elseif target == "gitea" then
                if config.app_center and config.app_center.deploy_mode == "external-local"
                    and self.gitea_override == nil then
                    pcall(self._load_gitea_admin_override, self)
                end
                local candidate
                if (type(args.gitea_username) == "string" and args.gitea_username ~= "")
                    or (type(args.gitea_password) == "string" and args.gitea_password ~= "")
                    or (type(args.gitea_token) == "string" and args.gitea_token ~= "") then
                    candidate = {
                        username = args.gitea_username,
                        password = args.gitea_password,
                        token = args.gitea_token,
                    }
                end
                local res = InfraConfig.test_gitea(self:_gitea_config(), candidate, {
                    now_ms = function() return math.floor(skynet.now() * 10) end,
                })
                return {
                    ret = error_code.succ,
                    target = "gitea",
                    ok = res.ok == true,
                    latency_ms = res.latency_ms or 0,
                    message = res.message or "",
                }
            end
            return failure("未知基础设施测试目标，仅支持 mongodb 或 gitea")
        elseif name == "AppCenterInfraSaveGiteaReq" then
            local deploy_mode = config.app_center and config.app_center.deploy_mode or "local"
            if deploy_mode ~= "external-local" then
                return failure("当前为内置 Gitea 模式，无需也不允许在线轮换外部 Gitea 凭据；切换模式请运行宿主机向导 ./server/setup-ui.sh")
            end
            local base_gitea = config.app_center and config.app_center.gitea or nil
            if type(base_gitea) ~= "table" or type(base_gitea.url) ~= "string" or base_gitea.url == "" then
                return failure("当前未配置外部 Gitea 连接")
            end
            local creds, cred_err = InfraConfig.validate_gitea_rotation_input(args)
            if not creds then
                return failure(cred_err)
            end
            local probe = InfraConfig.test_gitea(base_gitea, creds, {
                now_ms = function() return math.floor(skynet.now() * 10) end,
            })
            if not probe.ok then
                return failure("外部 Gitea 新凭据校验未通过，未保存：" .. tostring(probe.message))
            end
            local ok_save, saved_or_err = pcall(self._save_gitea_admin_override, self, creds, identity.username)
            if not ok_save then
                local msg = extract_error_message(saved_or_err, "保存外部 Gitea 凭据失败")
                return failure(msg, true)
            end
            local ok_sync, sync_err = pcall(self._ensure_gitea_platform, self)
            if not ok_sync then
                log.failure("app_center", "save_gitea_sync_platform", sync_err)
                local msg = extract_error_message(sync_err, "凭据已写入数据库，但刷新 Gitea 拉镜凭据失败")
                return failure(msg, true)
            end
            log.info("app_center", "infra_save_gitea", "by=%s mode=%s", tostring(identity.username), deploy_mode)
            local summary = InfraConfig.summary(config, saved_or_err, self.gitea_credential_source)
            return {
                ret = error_code.succ,
                gitea = summary.gitea,
            }
        end
    end

    if not administrator then return failure("需要应用中心管理员权限") end
    if name == "AppCenterReviewCreateReq" then
        return self:_manage(args.app_id, function(center, id)
            AppCatalog.review_create(center, id, args, identity.username, function(uid, aid)
                return center:_grant_app_admin(uid, aid)
            end, function(aid, existing, on_progress)
                return center:_provision_app_git_repo(aid, existing, on_progress)
            end, {
                remove_git = function(aid, git_repo)
                    return center:_remove_app_git_resources(aid, git_repo)
                end,
                revoke_admins = function(aid)
                    return center:_revoke_all_app_admins(aid)
                end,
            })
            return { ret = error_code.succ }
        end)
    elseif name == "AppCenterReviewTestQuotaReq" then
        return self:_manage(args.app_id, function(center, id)
            AppCatalog.review_test_quota(center, id, args, identity.username)
            return { ret = error_code.succ }
        end)
    elseif name == "AppCenterReviewReq" then
        local prune_id, prune_img
        local review_res = self:_manage(args.app_id, function(center, id)
            prune_id, prune_img = AppCatalog.review(center, id, args, identity.username)
            return { ret = error_code.succ }
        end)
        if review_res.ret == error_code.succ and prune_id then
            self:_prune_unreferenced_image(args.app_id, prune_id, prune_img)
        end
        return review_res
    elseif name == "AppCenterRemoveReq" then
        if self.building_apps[args.app_id] then
            return failure("该应用正在构建测试版本，请等待构建完成后再执行下架", true)
        end
        return self:_manage(args.app_id, function(center, id)
            AppCatalog.remove(center, id, args.expected_lifecycle_id)
            if center.apps[id] then center.apps[id].retry_at = nil end
            return center:_reconcile(id)
        end)
    elseif name == "AppCenterSetReq" then
        return self:_manage(args.app_id, function(center, id)
            local app = center.apps[id]
            assert(not (args.enabled and app and app.transition == "disable_failed"), "请先完成服务下线")
            AppCatalog.set(center, id, args.enabled == true)
            if app then app.retry_at = nil end
            return center:_reconcile(id)
        end)
    elseif name == "AppCenterSettingsSetReq" then
        return self:_manage(args.app_id, function(center, id)
            local app = center.apps[id]
            assert(not (app and app.transition == "disable_failed"), "请先完成服务下线")
            local changed = AppCatalog.set_settings(center, id, args.settings)
            if not changed then return { ret = error_code.succ } end
            if app then app.retry_at = nil end
            return center:_reconcile(id)
        end)
    end
    return failure("未知管理请求")
end

function Center:_change(app, enabled)
    local ok, err = pcall(self._set, self, app, enabled)
    local response
    if not ok then
        if app.transition then
            app.transition = enabled and "enable_failed" or "disable_failed"
            self:_sync()
        end
        log.failure("app_center", "set app=" .. app.app_id .. " slot=" .. tostring(app.slot or "prod"), err)
        response = failure("应用启停未完成，请刷新并重试", true)
        app.retry_delay = math.min(3000, (app.retry_delay or 50) * 2)
        app.retry_at = skynet.now() + app.retry_delay
    else
        app.retry_at, app.retry_delay = nil, nil
        response = { ret = error_code.succ }
    end
    return response
end

function Center:request(_, key, generation, identity, body)
    assert_cluster_key(self.key, key, "无效的目录请求")
    assert(generation == self.epoch, "无效的目录请求")
    local name, args = self.codec:decode_body(body, "Req")
    local response = self:handle_request(identity, name, args)
    return self.codec:encode_body(name:gsub("Req$", "Res"), response)
end

function Center:begin_close()
    self.freezing = true
end

function Center:close()
    self.freezing = true
    local targets = {}
    for id in pairs(self.apps) do
        if id ~= "app-center" then targets[id] = true end
    end
    for id in pairs(self.test_apps) do
        targets[id] = true
    end
    for id in pairs(self.reconciling) do
        if id ~= "app-center" then targets[id] = true end
    end
    local succeeded, remaining, waiter = true, 0, nil
    for id in pairs(targets) do
        remaining = remaining + 1
        skynet.fork(function()
            local ok, result = pcall(AppCatalog.lock(self, id), function()
                local prod_app = self.apps[id]
                if prod_app then
                    local res = self:_change(prod_app, false)
                    if res.ret ~= error_code.succ then return res end
                end
                local test_app = self.test_apps[id]
                if test_app then
                    local res = self:_change(test_app, false)
                    if res.ret ~= error_code.succ then return res end
                end
                return { ret = error_code.succ }
            end)
            if not ok or type(result) ~= "table" or result.ret ~= error_code.succ then
                succeeded = false
                if not ok then log.failure("app_center", "close app=" .. id, result) end
            end
            remaining = remaining - 1
            if remaining == 0 and waiter then skynet.wakeup(waiter) end
        end)
    end
    if remaining > 0 then
        waiter = coroutine.running()
        skynet.wait(waiter)
    end
    self.closed = true
    return succeeded
end

return Center
