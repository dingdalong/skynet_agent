local rpc = require("rpc")
local error_code = require("error_code")
local enum = require("enum")
local cjson = require("cjson")
local queue = require("skynet.queue")
local crypto = require("helper.crypto")
local Frame = require("network.frame")
local Deployment = require("app_center.deployment")
local Packages = require("app_center.client_package_store")
local AppEnvironment = require("app_environment")
local K8sCompiler = require("k8s_compiler")
local StoreMeta = require("platform.store_meta")
local config = require("etc.cfg")
local log = require("log")
local AppCatalog = {}

local RETRYABLE_MT = {
    __tostring = function(err) return err.message end,
}

local function retryable_error(message)
    error(setmetatable({ message = message, retryable = true }, RETRYABLE_MT), 0)
end

local function store(command, ...)
    return rpc.call_timeout(180, ".database", command, "app_center", ...)
end

local MAX_EXCEPTION_NOTE_CHARS = 500
local MAX_AI_REVIEW_BYTES = 6 * 1024
local MAX_AI_REVIEW_FINDINGS = 32
local MAX_AI_REVIEW_SKIPPED_FILES = 10
local MAX_AI_REVIEW_SKIPPED_PATH_BYTES = 128

local function valid_utf8_bytes(text, min_bytes, max_bytes, allow_newline)
    if type(text) ~= "string" then return false end
    if #text < min_bytes or #text > max_bytes or not utf8.len(text) then return false end
    if allow_newline then
        return not text:find("[%z\1-\8\11\12\14-\31\127]")
    end
    return not text:find("%c")
end

local function normalize_exception_note(note)
    if note == nil or note == "" then
        return nil
    end
    assert(type(note) == "string", "例外说明必须是字符串")
    local len = utf8.len(note)
    assert(len and len <= MAX_EXCEPTION_NOTE_CHARS and not note:find("%c"),
        "例外说明无效（最多 500 字且不含控制字符）")
    if not note:match("%S") then
        return nil
    end
    return note
end

local function sanitize_ai_review(raw, image_id, commit_sha)
    assert(type(raw) == "table", "AI 审查报告格式无效")
    assert(type(image_id) == "string" and image_id:find("@sha256:", 1, true), "AI 审查镜像摘要无效")
    assert(type(commit_sha) == "string" and #commit_sha == 40 and commit_sha:match("^[0-9a-f]+$") ~= nil,
        "AI 审查提交哈希无效")
    if raw.image_id ~= nil then
        assert(raw.image_id == image_id, "AI 审查报告内部 image_id 与请求镜像摘要不一致")
    end
    if raw.commit_sha ~= nil then
        assert(raw.commit_sha == commit_sha, "AI 审查报告内部 commit_sha 与请求提交版本不一致")
    end
    local status = raw.status
    assert(status == enum.ai_review_status.completed or status == enum.ai_review_status.failed,
        "AI 审查报告状态无效")

    local clean = {
        status = status,
        image_id = image_id,
        commit_sha = commit_sha,
        reviewed_at = os.time(),
    }
    if raw.review_mode ~= nil and raw.review_mode ~= "" then
        assert(raw.review_mode == "full" or raw.review_mode == "incremental", "AI 审查模式无效")
        clean.review_mode = raw.review_mode
    end
    if raw.base_commit_sha ~= nil and raw.base_commit_sha ~= "" then
        assert(type(raw.base_commit_sha) == "string" and #raw.base_commit_sha == 40
            and raw.base_commit_sha:match("^[0-9a-f]+$") ~= nil, "AI 审查基准提交哈希无效")
        clean.base_commit_sha = raw.base_commit_sha
    end
    if raw.diff_summary ~= nil and raw.diff_summary ~= "" then
        assert(valid_utf8_bytes(raw.diff_summary, 1, 256, false), "AI 审查变更摘要无效")
        clean.diff_summary = raw.diff_summary
    end
    if raw.reviewer_model ~= nil and raw.reviewer_model ~= "" then
        assert(valid_utf8_bytes(raw.reviewer_model, 1, 256, false), "AI 审查模型标识无效")
        clean.reviewer_model = raw.reviewer_model
    end
    local skipped_count = raw.skipped_file_count
    if skipped_count ~= nil then
        assert(math.type(skipped_count) == "integer" and skipped_count >= 0, "AI 审查跳过文件数无效")
        if skipped_count > 0 then clean.skipped_file_count = skipped_count end
    end
    if raw.skipped_files ~= nil then
        assert(type(raw.skipped_files) == "table" and #raw.skipped_files <= MAX_AI_REVIEW_SKIPPED_FILES,
            "AI 审查跳过文件样例超出上限")
        if #raw.skipped_files > 0 then
            local samples = {}
            for i = 1, #raw.skipped_files do
                local path = raw.skipped_files[i]
                assert(valid_utf8_bytes(path, 1, MAX_AI_REVIEW_SKIPPED_PATH_BYTES, false),
                    "AI 审查跳过文件路径无效")
                samples[i] = path
            end
            clean.skipped_files = samples
        end
    end

    if status == enum.ai_review_status.completed then
        local verdict = raw.verdict
        assert(verdict == enum.ai_review_verdict.pass
            or verdict == enum.ai_review_verdict.warn
            or verdict == enum.ai_review_verdict.block, "AI 审查结论无效")
        assert(valid_utf8_bytes(raw.summary, 1, 1024, true), "AI 审查总评无效")
        clean.verdict = verdict
        clean.summary = raw.summary
        if raw.findings ~= nil then
            assert(type(raw.findings) == "table" and #raw.findings <= MAX_AI_REVIEW_FINDINGS,
                "AI 审查发现条数超出上限")
            if #raw.findings > 0 then
                local findings = {}
                for i = 1, #raw.findings do
                    local item = raw.findings[i]
                    assert(type(item) == "table", "AI 审查发现项无效")
                    assert(type(item.rule_id) == "string" and item.rule_id:match("^R%d+$"),
                        "AI 审查规则编号无效")
                    assert(item.severity == enum.ai_review_severity.warn
                        or item.severity == enum.ai_review_severity.block, "AI 审查发现级别无效")
                    assert(valid_utf8_bytes(item.file, 1, 1024, false), "AI 审查发现文件路径无效")
                    assert(math.type(item.line) == "integer" and item.line >= 1, "AI 审查发现行号无效")
                    assert(valid_utf8_bytes(item.title, 1, 256, false), "AI 审查发现标题无效")
                    assert(valid_utf8_bytes(item.detail, 1, 1024, true), "AI 审查发现详情无效")
                    local entry = {
                        rule_id = item.rule_id,
                        severity = item.severity,
                        file = item.file,
                        line = item.line,
                        title = item.title,
                        detail = item.detail,
                    }
                    if item.suggestion ~= nil and item.suggestion ~= "" then
                        assert(valid_utf8_bytes(item.suggestion, 1, 512, true), "AI 审查修复建议无效")
                        entry.suggestion = item.suggestion
                    end
                    findings[i] = entry
                end
                clean.findings = findings
            end
        end
    else
        assert(valid_utf8_bytes(raw.error, 1, 256, false), "AI 审查失败原因无效")
        clean.error = raw.error
    end

    assert(#cjson.encode(clean) <= MAX_AI_REVIEW_BYTES, "AI 审查报告体积超过 6 KiB 上限")
    return clean
end

local function valid_app_name(name)
    local len = type(name) == "string" and utf8.len(name)
    return len and len >= 1 and len <= 128 and not name:find("%c")
end

local function valid_description(desc)
    if desc == nil or desc == "" then
        return true
    end
    local len = type(desc) == "string" and utf8.len(desc)
    return len and len <= 256 and not desc:find("%c")
end

AppCatalog.valid_app_name = valid_app_name
AppCatalog.valid_description = valid_description

function AppCatalog.effective_test_quota(doc)
    return K8sCompiler.normalize_test_quota(type(doc) == "table" and doc.test_quota or nil)
end

---判断已下架应用是否仍有残留资源（正式库/版本、测试槽/测试库、Gitea 仓与机器人、待收回管理员权限）尚未清理完成。
---@param doc table?
---@return boolean
function AppCatalog.has_pending_removal(doc)
    return type(doc) == "table" and doc.removed == true and (
        doc.database ~= nil
        or doc.approved ~= nil
        or doc.test_slot ~= nil
        or doc.test_database ~= nil
        or doc.git_repo ~= nil
        or doc.revoke_admins_pending == true
    )
end

function AppCatalog.is_created(doc)
    return type(doc) == "table" and not doc.removed and (doc.created == true or doc.approved ~= nil)
end

function AppCatalog.prune_packages(center, id)
    if center.uncertain[id] then return end
    local keep = Packages.keep_set(center.documents[id])
    local ok, err = pcall(Packages.prune_app, config.app_center.client_package_root, id, keep)
    if not ok then log.failure("app_center", "prune packages " .. id, err) end
    if type(center.package_files) == "table" then
        local prefix = id .. ":"
        for cache_key in pairs(center.package_files) do
            if cache_key:sub(1, #prefix) == prefix then
                local digest = cache_key:sub(#prefix + 1)
                if not keep[digest] then
                    center.package_files[cache_key] = nil
                end
            end
        end
    end
end

local function save(center, doc)
    local code, count
    if center.documents[doc._id] == nil then
        code, count = store("insert", doc)
    else
        code, count = store("replace_one", { _id = doc._id }, doc)
    end
    if code ~= error_code.succ or count ~= 1 then
        center.uncertain[doc._id] = true
        retryable_error("数据库写入未确认，请重试")
    end
    center.documents[doc._id] = doc
    AppCatalog.prune_packages(center, doc._id)
end

function AppCatalog.refresh(center, id)
    if not center.uncertain[id] then return end
    local code, current = store("find_one", { _id = id })
    if code ~= error_code.succ then retryable_error("数据库暂时不可用") end
    center.documents[id] = current
    center.uncertain[id] = nil
    AppCatalog.prune_packages(center, id)
end

function AppCatalog.lock(center, id)
    center.locks[id] = center.locks[id] or queue()
    return center.locks[id]
end

local function decision(pending, accepted, reviewer, override_risk)
    return {
        request_id = pending.request_id,
        accepted = accepted,
        reviewer = reviewer,
        name = pending.name,
        image = pending.image,
        image_id = pending.image_id,
        client = pending.client,
        deploy = pending.deploy,
        override_risk = override_risk == true or nil,
    }
end

function AppCatalog.purge_database(center, id)
    local doc = table.deep_copy(center.documents[id])
    assert(doc.removed, "应用尚未下架")
    if doc.database then
        local code = rpc.call_no_timeout(".database", "revoke", doc.database.name)
        if code ~= error_code.succ then retryable_error("数据库账号撤销未完成，请重试") end
        local drop_code = rpc.call_no_timeout(".database", "drop_database", doc.database.name)
        if drop_code ~= error_code.succ then retryable_error("应用数据库删除未完成，请重试") end
        doc.database = nil
    end
    if doc.test_database then
        local revoke_code = rpc.call_no_timeout(".database", "revoke", doc.test_database.name)
        if revoke_code ~= error_code.succ then retryable_error("测试库账号撤销未完成，请重试") end
        local drop_code = rpc.call_no_timeout(".database", "drop_database", doc.test_database.name)
        if drop_code ~= error_code.succ then retryable_error("测试库删除未完成，请重试") end
        doc.test_database = nil
    end
    doc.approved, doc.settings, doc.secret_keys, doc.sandbox_token, doc.registration_key = nil, nil, nil, nil, nil
    doc.created, doc.creator_user_id, doc.creator_username = nil, nil, nil
    doc.test_slot, doc.test_desired, doc.test_registration_key = nil, nil, nil
    doc.test_settings, doc.test_secret_keys, doc.test_settings_revision = nil, nil, nil
    doc.test_quota, doc.pending_test_quota = nil, nil
    doc.block_image_count = nil
    save(center, doc)
end

function AppCatalog.open(center)
    local code, documents = store("find")
    assert(code == error_code.succ, "无法读取应用目录")
    for _, doc in ipairs(documents) do
        if type(doc) == "table" and Frame.valid_app(doc._id) then
            center.documents[doc._id] = doc
        else
            log.failure("app_center", "open",
                "跳过无效应用文档 _id=" .. tostring(type(doc) == "table" and doc._id or doc))
        end
    end
    local ok, err = pcall(Packages.prune_all, config.app_center.client_package_root, center.documents)
    if not ok then log.failure("app_center", "prune all packages", err) end
    Deployment.cleanup_packages()
end

local function collect_sandbox_images(deploy)
    local result = {}
    if type(deploy) ~= "table" or type(deploy.sandboxes) ~= "table"
        or type(deploy.sandboxes.templates) ~= "table" then
        return result
    end
    local tpl_names = {}
    for name in pairs(deploy.sandboxes.templates) do
        tpl_names[#tpl_names + 1] = name
    end
    table.sort(tpl_names)
    for _, tpl_name in ipairs(tpl_names) do
        local tpl = deploy.sandboxes.templates[tpl_name]
        for _, c in ipairs(tpl.containers or {}) do
            result[#result + 1] = {
                template = tpl_name,
                container = c.name,
                image = c.image,
                image_id = c.image_id,
            }
        end
    end
    return result
end

local function same_sandboxes(left_deploy, right_deploy)
    local left_imgs = collect_sandbox_images(left_deploy)
    local right_imgs = collect_sandbox_images(right_deploy)
    if #left_imgs ~= #right_imgs then return false end
    for i = 1, #left_imgs do
        if left_imgs[i].template ~= right_imgs[i].template
            or left_imgs[i].container ~= right_imgs[i].container
            or left_imgs[i].image ~= right_imgs[i].image
            or left_imgs[i].image_id ~= right_imgs[i].image_id then
            return false
        end
    end
    return true
end

local function same(left, right)
    return left and left.name == right.name and left.image == right.image and left.image_id == right.image_id
        and (left.client or {}).digest == (right.client or {}).digest
        and (left.deploy or {}).schema == (right.deploy or {}).schema
        and same_sandboxes(left.deploy, right.deploy)
end

function AppCatalog.is_platform_app(id)
    local list = config.app_center and config.app_center.platform_apps
    if type(list) ~= "table" then return false end
    for _, item in ipairs(list) do
        if type(item) == "table" and item.app_id == id then
            return true
        end
    end
    return false
end

local function platform_request_id(id, candidate)
    local parts = {
        "platform",
        id,
        candidate.image_id,
        candidate.client and candidate.client.digest or "",
        candidate.deploy and candidate.deploy.schema or "",
    }
    for _, item in ipairs(collect_sandbox_images(candidate.deploy)) do
        parts[#parts + 1] = item.template .. "/" .. item.container .. "=" .. (item.image_id or item.image)
    end
    return crypto.sha256_hex(table.concat(parts, "\0")):sub(1, 32)
end

function AppCatalog.reconcile_platform_app(center, spec, packaged)
    local id = assert(type(spec) == "table" and spec.app_id, "平台应用配置无效")
    assert(valid_app_name(spec.name), "应用名称无效")
    assert(type(packaged) == "table" and type(packaged.image_id) == "string", "应用镜像信息无效")
    local client = packaged.client and table.deep_copy(packaged.client) or nil
    local deploy = packaged.deploy and table.deep_copy(packaged.deploy) or nil
    assert(not client or client.name == spec.name, "应用包名称与平台应用配置不一致")
    if client then client.name = nil end
    local candidate = {
        name = spec.name,
        image = spec.image,
        image_id = packaged.image_id,
        client = client,
        deploy = deploy,
    }
    local doc = table.deep_copy(center.documents[id] or { _id = id })
    if AppCatalog.has_pending_removal(doc) then retryable_error("下架清理未完成，请重试") end
    if not doc.removed and same(doc.approved, candidate) then
        if not doc.created or doc.name ~= spec.name
            or type(doc.lifecycle_id) ~= "string" or doc.lifecycle_id == "" then
            doc.created = true
            doc.name = spec.name
            if type(doc.lifecycle_id) ~= "string" or doc.lifecycle_id == "" then
                doc.lifecycle_id = crypto.random_hex(16)
            end
            save(center, doc)
        end
        return false
    end

    local base_settings = doc.removed and {} or doc.settings
    local base_secrets = doc.removed and {} or doc.secret_keys
    local next_settings, next_secrets, settings_changed = AppEnvironment.apply_settings(
        candidate.deploy, base_settings, base_secrets, nil
    )
    if client and packaged.stage then
        Packages.commit_stage(config.app_center.client_package_root, id, client.digest, packaged.stage)
        packaged.stage = nil
    end
    candidate.request_id = platform_request_id(id, candidate)

    local sandbox_images = collect_sandbox_images(candidate.deploy)
    local retain_extra = #sandbox_images > 0 and { sandbox_images = sandbox_images } or nil
    Deployment.manage({ app_id = id, image = candidate.image_id }, "retain", retain_extra)
    if not doc.database then
        local code, account = rpc.call_no_timeout(".database", "provision", candidate.request_id)
        if code ~= error_code.succ then retryable_error("创建应用数据库未完成，请重试") end
        doc.database = account
    end
    if doc.removed or type(doc.registration_key) ~= "string" or #doc.registration_key ~= 64 then
        doc.registration_key = crypto.random_hex(32)
    end
    if type(candidate.deploy) == "table" and type(candidate.deploy.sandboxes) == "table" then
        if doc.removed or not doc.sandbox_token then
            doc.sandbox_token = crypto.random_hex(32)
        end
    else
        doc.sandbox_token = nil
    end
    doc.settings = next_settings
    doc.secret_keys = next_secrets
    if settings_changed or not doc.approved or doc.removed then
        doc.settings_revision = (doc.settings_revision or 0) + 1
    end
    if not doc.approved or doc.removed or type(doc.lifecycle_id) ~= "string" or doc.lifecycle_id == "" then
        doc.lifecycle_id = crypto.random_hex(16)
    end
    doc.created = true
    doc.name = spec.name
    doc.pending_create = nil
    doc.last = decision(candidate, true, "platform")
    if not doc.approved or doc.removed then doc.desired = true end
    doc.approved, doc.removed, doc.pending = candidate, nil, nil
    save(center, doc)
    return true
end

---双入口新建应用立项申请（无论普通用户或管理员均进入待审队列须人工批准；同申请人重复提交幂等返回，已立项幂等返回 already_created）。
---@param center app_center.Service
---@param id string
---@param args { name: string, description?: string }
---@param actor { user_id: string, username: string }
---@return table
function AppCatalog.request_create(center, id, args, actor)
    assert(not AppCatalog.is_platform_app(id), "平台内置应用不可手动立项")
    local name = args and args.name or ""
    local description = args and args.description or ""
    assert(valid_app_name(name), "应用名称无效")
    assert(valid_description(description), "应用简介无效")
    assert(type(actor) == "table" and type(actor.user_id) == "string" and actor.user_id ~= ""
        and type(actor.username) == "string" and actor.username ~= "", "申请人身份无效")

    local doc = table.deep_copy(center.documents[id] or { _id = id })
    if AppCatalog.has_pending_removal(doc) then
        retryable_error("下架清理未完成，请重试")
    end
    if doc.removed then
        -- 旧生命周期已彻底清理完毕，新立项使用干净文档，绝不沿用旧生命周期的 removed 等下架遗留字段。
        doc = { _id = id }
    end
    if AppCatalog.is_created(doc) then
        return {
            status = "already_created",
            app_id = id,
            name = doc.name or (doc.approved and doc.approved.name) or name,
            auto_approved = true,
        }
    end

    if doc.pending_create then
        if doc.pending_create.applicant_user_id == actor.user_id then
            return {
                status = "pending_create",
                app_id = id,
                name = doc.pending_create.name,
                request_id = doc.pending_create.request_id,
                auto_approved = false,
            }
        end
        error("该应用 ID 已有其他用户的待审立项申请", 0)
    end

    local request_id = crypto.random_hex(16)
    doc.pending_create = {
        request_id = request_id,
        name = name,
        description = description,
        applicant_user_id = actor.user_id,
        applicant_username = actor.username,
    }
    doc.name = doc.name or name
    doc.description = description
    save(center, doc)
    return {
        status = "pending_create",
        app_id = id,
        name = name,
        request_id = request_id,
        auto_approved = false,
    }
end

---审批新建应用立项申请；批准时先完成 Gitea 私有仓与单仓机器人准备再授予申请者管理员权限，并生成全新随机 lifecycle_id；
---若曾触发外部副作用后改判驳回，须先彻底清理残留 Gitea 资源并收回任何残留管理员权限，绝不跨申请继承。
---@param center app_center.Service
---@param id string
---@param args { request_id: string, approve: boolean }
---@param reviewer string
---@param grant_admin_fn fun(user_id: string, app_id: string): boolean, string?
---@param provision_git_fn (fun(app_id: string, existing_git_repo: table?, on_progress: fun(partial: table)): table?, string?)?
---@param cleanup_fns { remove_git?: fun(app_id: string, git_repo: table): (boolean, string?), revoke_admins?: fun(app_id: string): (boolean, string?) }?
function AppCatalog.review_create(center, id, args, reviewer, grant_admin_fn, provision_git_fn, cleanup_fns)
    local doc = table.deep_copy(assert(center.documents[id], "未找到立项申请"))
    local accepted = args.approve == true
    if not doc.pending_create then
        if doc.last_create and doc.last_create.request_id == args.request_id then
            assert(doc.last_create.accepted == accepted, "该立项申请已完成审批")
            return
        end
        error("待审立项申请已变更", 0)
    end
    assert(doc.pending_create.request_id == args.request_id, "待审立项申请已变更")
    if AppCatalog.has_pending_removal(doc) then
        retryable_error("下架清理未完成，请重试")
    end
    local pending = doc.pending_create
    if accepted then
        if type(provision_git_fn) == "function" then
            local git_repo, git_err = provision_git_fn(id, doc.git_repo, function(partial)
                doc.git_repo = table.deep_copy(partial)
                save(center, doc)
            end)
            if git_err ~= nil then
                retryable_error(git_err)
            end
            if git_repo ~= nil then
                doc.git_repo = table.deep_copy(git_repo)
            end
        end
        local granted, grant_err = grant_admin_fn(pending.applicant_user_id, id)
        if not granted then
            retryable_error(grant_err or "授予初始应用管理员权限未完成，请重试")
        end
        doc.lifecycle_id = crypto.random_hex(16)
        doc.created = true
        doc.name = pending.name
        doc.description = pending.description or ""
        doc.creator_user_id = pending.applicant_user_id
        doc.creator_username = pending.applicant_username
        doc.removed = nil
        doc.pending_create = nil
        doc.last_create = {
            request_id = pending.request_id,
            accepted = true,
            reviewer = reviewer,
            name = pending.name,
        }
    else
        local remove_git = type(cleanup_fns) == "table" and cleanup_fns.remove_git or nil
        local revoke_admins = type(cleanup_fns) == "table" and cleanup_fns.revoke_admins or nil
        if doc.git_repo ~= nil then
            assert(type(remove_git) == "function", "缺少清理残留 Gitea 资源的回调")
            local removed_git, git_err = remove_git(id, doc.git_repo)
            if not removed_git then
                retryable_error(git_err or "清理立项残留 Gitea 仓库与机器人未完成，请重试")
            end
            doc.git_repo = nil
            save(center, doc)
        end
        if type(revoke_admins) == "function" then
            local revoked, revoke_err = revoke_admins(id)
            if not revoked then
                retryable_error(revoke_err or "收回立项残留应用管理员权限未完成，请重试")
            end
        end
        doc.pending_create = nil
        doc.last_create = {
            request_id = pending.request_id,
            accepted = false,
            reviewer = reviewer,
            name = pending.name,
        }
    end
    save(center, doc)
end

---检查测试槽部署清单是否超出已批准测试资源额度；超出时幂等登记待审额度申请并返回待审状态。
---@param center app_center.Service
---@param id string
---@param deploy table?
---@param actor { user_id?: string, username?: string }?
---@return table? pending_quota
function AppCatalog.check_or_request_test_quota(center, id, deploy, actor)
    local doc = table.deep_copy(assert(center.documents[id], "应用未立项"))
    assert(AppCatalog.is_created(doc), "应用尚未完成立项审批")
    local ok_quota, _, desired, quota = K8sCompiler.check_test_quota(deploy, doc.test_quota)
    if ok_quota then
        return nil
    end
    local existing = doc.pending_test_quota
    if type(existing) == "table"
        and existing.max_memory_mib == desired.max_memory_mib
        and (existing.allow_egress == true) == desired.allow_egress
        and (existing.allow_volume == true) == desired.allow_volume then
        return {
            status = "pending_test_quota",
            request_id = existing.request_id,
            requested = desired,
            approved = quota,
        }
    end
    local request_id = crypto.random_hex(16)
    doc.pending_test_quota = {
        request_id = request_id,
        max_memory_mib = desired.max_memory_mib,
        allow_egress = desired.allow_egress,
        allow_volume = desired.allow_volume,
        applicant_user_id = type(actor) == "table" and actor.user_id or "",
        applicant_username = type(actor) == "table" and actor.username or "",
    }
    save(center, doc)
    return {
        status = "pending_test_quota",
        request_id = request_id,
        requested = desired,
        approved = quota,
    }
end

---应用中心管理员审批测试槽资源额度申请。
---@param center app_center.Service
---@param id string
---@param args { request_id: string, approve: boolean }
---@param reviewer string
function AppCatalog.review_test_quota(center, id, args, reviewer)
    local doc = table.deep_copy(assert(center.documents[id], "未找到资源申请"))
    local pending = doc.pending_test_quota
    local accepted = args.approve == true
    if not pending then
        if doc.last_test_quota and doc.last_test_quota.request_id == args.request_id then
            assert(doc.last_test_quota.accepted == accepted, "该资源申请已完成审批")
            return
        end
        error("待审测试资源申请已变更", 0)
    end
    assert(pending.request_id == args.request_id, "待审测试资源申请已变更")
    if accepted then
        local cur = AppCatalog.effective_test_quota(doc)
        doc.test_quota = {
            max_memory_mib = math.max(cur.max_memory_mib, pending.max_memory_mib or 512),
            allow_egress = cur.allow_egress or (pending.allow_egress == true),
            allow_volume = cur.allow_volume or (pending.allow_volume == true),
        }
    end
    doc.last_test_quota = {
        request_id = pending.request_id,
        accepted = accepted,
        reviewer = reviewer,
        max_memory_mib = pending.max_memory_mib,
        allow_egress = pending.allow_egress == true,
        allow_volume = pending.allow_volume == true,
    }
    doc.pending_test_quota = nil
    save(center, doc)
end

---应用来自 app-builder 的不可变 @sha256 测试构建，隔离初始化测试库与测试包，绝不触碰正式槽。
---@param center app_center.Service
---@param id string
---@param report table
---@param packaged table
---@param opts { reset?: boolean, updated_by?: string, user_id?: string }?
---@return table? slot
---@return table? pending_quota
function AppCatalog.apply_test_build(center, id, report, packaged, opts)
    assert(not AppCatalog.is_platform_app(id), "平台内置应用不可部署测试槽")
    local doc = table.deep_copy(assert(center.documents[id], "应用未立项"))
    assert(AppCatalog.is_created(doc), "应用尚未完成立项审批")
    if AppCatalog.has_pending_removal(doc) then
        retryable_error("下架清理未完成，请重试")
    end
    assert(type(packaged) == "table" and type(packaged.image_id) == "string"
        and packaged.image_id:find("@sha256:", 1, true), "测试槽镜像必须锁定 @sha256 摘要")
    local client = packaged.client and table.deep_copy(packaged.client) or nil
    local deploy = packaged.deploy and table.deep_copy(packaged.deploy) or nil
    assert(not (type(deploy) == "table" and deploy.sandboxes ~= nil), "业务应用禁止声明 sandboxes")
    local pending_quota = AppCatalog.check_or_request_test_quota(center, id, deploy, {
        user_id = type(opts) == "table" and opts.user_id or "",
        username = type(opts) == "table" and opts.updated_by or "",
    })
    if pending_quota then
        return nil, pending_quota
    end
    local name = (type(report.name) == "string" and report.name ~= "" and report.name)
        or (client and client.name)
        or doc.name
        or (doc.approved and doc.approved.name)
        or id
    assert(valid_app_name(name), "应用名称无效")
    assert(not client or client.name == name, "应用包名称与应用名称不一致")
    if client then client.name = nil end

    if type(opts) == "table" and opts.reset == true and doc.test_database then
        local revoke_code = rpc.call_no_timeout(".database", "revoke", doc.test_database.name)
        if revoke_code ~= error_code.succ then retryable_error("撤销旧测试库账号未完成，请重试") end
        local drop_code = rpc.call_no_timeout(".database", "drop_database", doc.test_database.name)
        if drop_code ~= error_code.succ then retryable_error("删除旧测试库未完成，请重试") end
        doc.test_database = nil
        doc.test_registration_key = nil
    end

    if not doc.test_database then
        local code, account = rpc.call_no_timeout(".database", "provision", report.build_id, "test")
        if code ~= error_code.succ then retryable_error("创建测试槽数据库未完成，请重试") end
        doc.test_database = account
    end
    if type(doc.test_registration_key) ~= "string" or #doc.test_registration_key ~= 64 then
        doc.test_registration_key = crypto.random_hex(32)
    end
    if client and packaged.stage then
        Packages.commit_stage(config.app_center.client_package_root, id, client.digest, packaged.stage)
        packaged.stage = nil
    end
    local next_test_settings, next_test_secrets, test_settings_changed = AppEnvironment.apply_settings(
        deploy, doc.test_settings, doc.test_secret_keys, nil, { allow_missing_required = true }
    )
    local missing_required = AppEnvironment.missing_required(deploy, next_test_settings)
    doc.test_settings = next_test_settings
    doc.test_secret_keys = next_test_secrets
    if test_settings_changed or not doc.test_settings_revision then
        doc.test_settings_revision = (doc.test_settings_revision or 0) + 1
    end
    local prev_reset = doc.test_slot and doc.test_slot.reset_revision or 0
    local prev_image_id = doc.test_slot and doc.test_slot.image_id or nil
    local prev_image = doc.test_slot and doc.test_slot.image or nil
    local report_sha = (type(report.commit_sha) == "string" and #report.commit_sha == 40
        and report.commit_sha:match("^[0-9a-f]+$")) and report.commit_sha or nil
    -- 仅当 (commit_sha, image_id, reviewed_name) 三元组完全未变时继承当前测试槽已有 AI 审查报告；改名或换提交不继承旧报告。
    local inherited_ai_review
    if type(doc.test_slot) == "table"
        and doc.test_slot.image_id == packaged.image_id
        and (doc.test_slot.commit_sha or "") == (report_sha or "")
        and (doc.test_slot.name or doc.name or id) == name
        and type(doc.test_slot.ai_review) == "table"
        and doc.test_slot.ai_review.image_id == packaged.image_id
        and (not report_sha or doc.test_slot.ai_review.commit_sha == report_sha) then
        inherited_ai_review = table.deep_copy(doc.test_slot.ai_review)
    end
    doc.test_slot = {
        build_id = report.build_id,
        commit_sha = report_sha,
        name = name,
        image = report.image,
        image_id = packaged.image_id,
        version = (type(report.version) == "string" and report.version ~= "" and report.version)
            or (client and client.version) or "",
        client = client,
        deploy = deploy,
        ai_review = inherited_ai_review,
        updated_by = type(opts) == "table" and opts.updated_by or "",
        updated_at = os.time(),
        reset_revision = prev_reset + ((type(opts) == "table" and opts.reset == true) and 1 or 0),
    }
    doc.test_desired = #missing_required == 0
    doc.name = doc.name or name
    save(center, doc)
    local replaced_id = (prev_image_id and prev_image_id ~= packaged.image_id) and prev_image_id or nil
    local replaced_image = replaced_id and prev_image or nil
    return doc.test_slot, nil, (#missing_required > 0 and missing_required or nil), replaced_id, replaced_image
end

---配置隔离测试槽的独立运行参数（与正式槽 settings 彻底隔离），满足全部必填参数后自动拉起或重启测试槽。
---@param center app_center.Service
---@param id string
---@param inputs table[]?
---@return boolean changed
function AppCatalog.set_test_settings(center, id, inputs)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    assert(not doc.removed and doc.test_slot ~= nil, "该应用当前没有隔离测试槽")
    local next_settings, next_secrets, changed = AppEnvironment.apply_settings(
        doc.test_slot.deploy, doc.test_settings, doc.test_secret_keys, inputs
    )
    local was_paused = doc.test_desired ~= true
    if not changed and not was_paused then return false end
    doc.test_settings = next_settings
    doc.test_secret_keys = next_secrets
    if changed then
        doc.test_settings_revision = (doc.test_settings_revision or 0) + 1
    end
    doc.test_desired = true
    save(center, doc)
    return true
end

---彻底清理测试槽元数据、独立测试参数与测试库（不影响正式槽）。
---@param center app_center.Service
---@param id string
function AppCatalog.purge_test_slot(center, id)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    local old_image_id = doc.test_slot and doc.test_slot.image_id or nil
    local old_image = doc.test_slot and doc.test_slot.image or nil
    if doc.test_database then
        local revoke_code = rpc.call_no_timeout(".database", "revoke", doc.test_database.name)
        if revoke_code ~= error_code.succ then retryable_error("测试库账号撤销未完成，请重试") end
        local drop_code = rpc.call_no_timeout(".database", "drop_database", doc.test_database.name)
        if drop_code ~= error_code.succ then retryable_error("测试库删除未完成，请重试") end
        doc.test_database = nil
    end
    doc.test_slot, doc.test_desired, doc.test_registration_key = nil, nil, nil
    doc.test_settings, doc.test_secret_keys, doc.test_settings_revision = nil, nil, nil
    save(center, doc)
    return old_image_id, old_image
end

---返回允许作为本次安全增量审查基准的上一正式版 commit_sha；
---仅当上一正式版存在 40 位 commit_sha、原 AI 审查结论为 pass 且非例外强行批准时放行，否则返回 nil 强制走全量分批审查。
---@param doc table?
---@return string?
function AppCatalog.incremental_base_commit(doc)
    if type(doc) ~= "table" or doc.removed then
        return nil
    end
    local approved = doc.approved
    if type(approved) ~= "table" then
        return nil
    end
    local sha = approved.commit_sha
    if type(sha) ~= "string" or #sha ~= 40 or not sha:match("^[0-9a-f]+$") then
        return nil
    end
    if approved.ai_review_verdict ~= enum.ai_review_verdict.pass then
        return nil
    end
    if approved.ai_review_override_risk == true then
        return nil
    end
    return sha
end

---保存测试槽不可变镜像对应的 AI 辅助审查报告（同 (commit_sha, image_id, reviewed_name) 已 completed 时不覆盖直接返回库版）。
---@param center app_center.Service
---@param id string
---@param args { image_id: string, commit_sha?: string, reviewed_name: string, ai_review: table }
---@return table report
---@return boolean saved
function AppCatalog.save_ai_review(center, id, args)
    assert(not AppCatalog.is_platform_app(id), "平台内置应用无需保存测试槽 AI 审查报告")
    assert(type(args) == "table", "缺少 AI 审查报告参数")
    local doc = table.deep_copy(assert(center.documents[id], "应用未立项"))
    assert(AppCatalog.is_created(doc), "应用尚未完成立项审批")
    if AppCatalog.has_pending_removal(doc) then
        retryable_error("下架清理未完成，请重试")
    end
    local slot = assert(doc.test_slot, "当前没有已部署的测试槽")
    assert(type(args.image_id) == "string" and slot.image_id == args.image_id,
        "测试槽镜像已变更，本次 AI 审查结果已过期")
    assert(type(slot.commit_sha) == "string" and #slot.commit_sha == 40
        and slot.commit_sha:match("^[0-9a-f]+$") ~= nil,
        "测试槽缺少不可变 commit_sha，请重新通过平台构建部署测试槽")
    assert(type(args.commit_sha) == "string" and args.commit_sha == slot.commit_sha,
        "测试槽提交版本不匹配或缺失，本次 AI 审查结果已过期")
    local current_name = slot.name or doc.name or id
    assert(type(args.reviewed_name) == "string" and current_name == args.reviewed_name,
        "测试槽应用名称已变更，本次 AI 审查结果已过期")
    assert(not (type(doc.pending) == "table" and doc.pending.image_id == args.image_id),
        "该镜像已提交待审，审查结果随申请冻结；如需重审请等待管理员驳回")
    if type(slot.ai_review) == "table"
        and slot.ai_review.image_id == args.image_id
        and slot.ai_review.commit_sha == slot.commit_sha
        and slot.ai_review.status == enum.ai_review_status.completed then
        return table.deep_copy(slot.ai_review), false
    end
    -- 增量审查落盘前必须在应用短锁内再次核对当前正式版提交是否仍等于基准提交，防止审查途中正式版变更引入漏检。
    if type(args.ai_review) == "table" and args.ai_review.review_mode == "incremental" then
        local current_base = AppCatalog.incremental_base_commit(doc)
        assert(current_base ~= nil and args.ai_review.base_commit_sha == current_base,
            "审查期间正式版本已变更，增量基准已失效，请重新运行 AI 审查")
    end
    local clean = sanitize_ai_review(args.ai_review, args.image_id, args.commit_sha)
    slot.ai_review = clean
    if clean.status == enum.ai_review_status.completed and clean.verdict == enum.ai_review_verdict.block then
        doc.block_image_count = (math.tointeger(doc.block_image_count) or 0) + 1
    end
    save(center, doc)
    return table.deep_copy(clean), true
end

---将测试槽已验证的不可变 @sha256 镜像晋升提交为正式发布待审申请。
---@param center app_center.Service
---@param id string
---@param args { name?: string, exception_note?: string }?
---@return string request_id
function AppCatalog.submit_release(center, id, args)
    assert(not AppCatalog.is_platform_app(id), "平台内置应用不可通过测试槽提交发布")
    local doc = table.deep_copy(assert(center.documents[id], "应用未立项"))
    assert(AppCatalog.is_created(doc), "应用尚未完成立项审批")
    if AppCatalog.has_pending_removal(doc) then
        retryable_error("下架清理未完成，请重试")
    end
    local slot = assert(doc.test_slot, "当前没有已部署的测试槽版本可供正式发布")
    assert(type(slot.image_id) == "string" and slot.image_id:find("@sha256:", 1, true),
        "测试槽镜像缺少不可变 @sha256 摘要")
    local reviewed_name = slot.name or doc.name or id
    local name = (type(args) == "table" and type(args.name) == "string" and args.name ~= "" and args.name)
        or reviewed_name
    assert(valid_app_name(name), "应用名称无效")
    assert(name == reviewed_name, "正式发布应用名称必须与已审测试槽一致")
    if slot.client ~= nil then
        StoreMeta.assert_release_ready(slot.client)
    end
    assert(type(slot.ai_review) == "table" and slot.ai_review.image_id == slot.image_id
        and (not slot.commit_sha or slot.ai_review.commit_sha == slot.commit_sha),
        "提交正式发布前必须先对当前测试槽镜像完成上架前 AI 辅助审查（ai_review_release）")
    local exception_note = normalize_exception_note(type(args) == "table" and args.exception_note or nil)
    local ai_review = table.deep_copy(slot.ai_review)
    local block_count = math.tointeger(doc.block_image_count) or 0
    local candidate = {
        name = name,
        commit_sha = slot.commit_sha,
        image = slot.image,
        image_id = slot.image_id,
        client = slot.client and table.deep_copy(slot.client) or nil,
        deploy = slot.deploy and table.deep_copy(slot.deploy) or nil,
        ai_review = ai_review,
        exception_note = exception_note,
        block_count = block_count > 0 and block_count or nil,
    }
    if doc.pending then
        assert(same(doc.pending, candidate), "已有其他待审正式发布申请")
        assert((doc.pending.exception_note or "") == (candidate.exception_note or ""),
            "已有同版本待审申请，但例外说明与原申请不一致")
        return doc.pending.request_id
    end
    assert(doc.removed or not same(doc.approved, candidate), "此版本已正式发布")
    candidate.request_id = crypto.random_hex(16)
    doc.pending = candidate
    save(center, doc)
    return candidate.request_id
end

function AppCatalog.review(center, id, args, reviewer)
    local doc = table.deep_copy(assert(center.documents[id], "未找到申请"))
    local accepted = args.approve == true
    if doc.last and doc.last.request_id == args.request_id then
        assert(doc.last.accepted == accepted, "该申请已完成审批")
        return
    end
    assert(doc.pending and doc.pending.request_id == args.request_id, "待审申请已变更")
    if AppCatalog.has_pending_removal(doc) then retryable_error("下架清理未完成，请重试") end
    local pending = doc.pending
    local audit_entry
    local prune_image_id, prune_image
    if accepted then
        local prev_approved_id = doc.approved and doc.approved.image_id or nil
        local prev_approved_image = doc.approved and doc.approved.image or nil
        if pending.client ~= nil then
            StoreMeta.assert_release_ready(pending.client)
        end
        local ai_review = pending.ai_review
        assert(type(ai_review) == "table" and ai_review.image_id == pending.image_id,
            "该待审申请缺少与当前镜像匹配的 AI 辅助审查报告，请驳回后让开发者重新审查提交")
        local needs_force = ai_review.status == enum.ai_review_status.failed
            or (ai_review.status == enum.ai_review_status.completed
                and ai_review.verdict == enum.ai_review_verdict.block)
        local override_risk = false
        if needs_force then
            assert(args.force_approve == true,
                ai_review.status == enum.ai_review_status.failed
                and "AI 辅助审查未完成，批准前必须进行二次强确认"
                or "AI 辅助审查判定存在高风险问题，批准前必须进行二次强确认")
            override_risk = true
        end
        local base_settings = doc.removed and {} or doc.settings
        local base_secrets = doc.removed and {} or doc.secret_keys
        local next_settings, next_secrets, settings_changed = AppEnvironment.apply_settings(
            pending.deploy, base_settings, base_secrets, args.settings
        )
        -- 先校验必填项并确认镜像已锁定摘要，再按 request_id 确定性建库，最后一次写回批准与凭据。
        local sandbox_images = collect_sandbox_images(pending.deploy)
        local retain_extra = #sandbox_images > 0 and { sandbox_images = sandbox_images } or nil
        Deployment.manage({ app_id = doc._id, image = pending.image_id }, "retain", retain_extra)
        if not doc.database then
            local code, account = rpc.call_no_timeout(".database", "provision", pending.request_id)
            if code ~= error_code.succ then retryable_error("创建应用数据库未完成，请重试") end
            doc.database = account
        end
        if doc.removed or type(doc.registration_key) ~= "string" or #doc.registration_key ~= 64 then
            doc.registration_key = crypto.random_hex(32)
        end
        if type(pending.deploy) == "table" and type(pending.deploy.sandboxes) == "table" then
            if doc.removed or not doc.sandbox_token then
                doc.sandbox_token = crypto.random_hex(32)
            end
        else
            doc.sandbox_token = nil
        end
        doc.settings = next_settings
        doc.secret_keys = next_secrets
        if settings_changed or not doc.approved or doc.removed then
            doc.settings_revision = (doc.settings_revision or 0) + 1
        end
        doc.created = true
        if type(doc.lifecycle_id) ~= "string" or doc.lifecycle_id == "" or doc.removed then
            doc.lifecycle_id = crypto.random_hex(16)
        end
        doc.name = doc.name or pending.name
        doc.last = decision(pending, true, reviewer, override_risk)
        if not doc.approved or doc.removed then doc.desired = true end
        local approved_version = table.deep_copy(pending)
        approved_version.ai_review = nil
        approved_version.exception_note = nil
        approved_version.block_count = nil
        approved_version.override_risk = nil
        approved_version.ai_review_verdict = ai_review.verdict
        approved_version.ai_review_override_risk = override_risk == true or nil
        local deducted = math.max(0,
            (math.tointeger(doc.block_image_count) or 0) - (math.tointeger(pending.block_count) or 0))
        doc.block_image_count = deducted > 0 and deducted or nil
        doc.approved, doc.removed, doc.pending = approved_version, nil, nil
        if prev_approved_id and prev_approved_id ~= pending.image_id then
            prune_image_id, prune_image = prev_approved_id, prev_approved_image
        end
        if override_risk then
            audit_entry = {
                request_id = pending.request_id,
                image_id = pending.image_id,
                ai_status = ai_review.status,
                ai_verdict = ai_review.verdict,
                block_count = math.tointeger(pending.block_count) or 0,
            }
        end
    else
        if not doc.database then
            local code = rpc.call_no_timeout(".database", "revoke", "app_" .. pending.request_id)
            if code ~= error_code.succ then retryable_error("清理应用数据库账号未完成，请重试") end
        end
        prune_image_id, prune_image = pending.image_id, pending.image
        doc.last = decision(pending, false, reviewer)
        doc.pending = nil
    end
    save(center, doc)
    if audit_entry then
        log.warn("app_center.audit", "override_risk",
            "app_id=%s request_id=%s reviewer=%s image_id=%s ai_status=%s ai_verdict=%s block_count=%d",
            tostring(id), tostring(audit_entry.request_id), tostring(reviewer or ""),
            tostring(audit_entry.image_id or ""), tostring(audit_entry.ai_status or ""),
            tostring(audit_entry.ai_verdict or ""), audit_entry.block_count)
    end
    return prune_image_id, prune_image
end

function AppCatalog.set_settings(center, id, inputs)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    assert(AppCatalog.can_set_enabled(doc), "应用尚未上架")
    local next_settings, next_secrets, changed = AppEnvironment.apply_settings(
        doc.approved.deploy, doc.settings, doc.secret_keys, inputs
    )
    if not changed then return false end
    doc.settings = next_settings
    doc.secret_keys = next_secrets
    doc.settings_revision = (doc.settings_revision or 0) + 1
    save(center, doc)
    return true
end

function AppCatalog.remove(center, id, expected_lifecycle_id)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    assert(type(expected_lifecycle_id) == "string" and expected_lifecycle_id ~= "",
        "下架请求缺少必填的生命周期标识 expected_lifecycle_id")
    if doc.removed then
        assert(doc.lifecycle_id == expected_lifecycle_id,
            "应用生命周期标识已过期或变更，请刷新后重试")
        return
    end
    assert(doc.approved or doc.created or doc.test_slot, "应用尚未批准或立项")
    assert(type(doc.lifecycle_id) == "string" and doc.lifecycle_id == expected_lifecycle_id,
        "应用生命周期标识不匹配，可能已下架并重新立项，请刷新后重试")
    doc.removed, doc.desired, doc.pending, doc.pending_create = true, false, nil, nil
    doc.created, doc.creator_user_id, doc.creator_username = nil, nil, nil
    doc.test_desired = false
    doc.test_settings, doc.test_secret_keys, doc.test_settings_revision = nil, nil, nil
    doc.test_quota, doc.pending_test_quota = nil, nil
    doc.block_image_count = nil
    doc.revoke_admins_pending = true
    doc.settings, doc.secret_keys, doc.sandbox_token, doc.registration_key = nil, nil, nil, nil
    save(center, doc)
end

function AppCatalog.clear_git_repo(center, id)
    local doc = center.documents[id]
    if not doc or doc.git_repo == nil then return end
    local copy = table.deep_copy(doc)
    copy.git_repo = nil
    save(center, copy)
end

function AppCatalog.clear_revoke_admins_pending(center, id)
    local doc = center.documents[id]
    if not doc or not doc.revoke_admins_pending then return end
    local copy = table.deep_copy(doc)
    copy.revoke_admins_pending = nil
    save(center, copy)
end

function AppCatalog.can_set_enabled(doc)
    return doc.approved ~= nil and not doc.removed
end

function AppCatalog.set(center, id, desired)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    assert(AppCatalog.can_set_enabled(doc), "应用尚未上架")
    if doc.desired == desired then return end
    doc.desired = desired
    save(center, doc)
end

return AppCatalog
