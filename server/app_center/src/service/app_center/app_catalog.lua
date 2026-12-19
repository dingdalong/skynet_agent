local rpc = require("rpc")
local error_code = require("error_code")
local queue = require("skynet.queue")
local crypt = require("skynet.crypt")
local crypto = require("helper.crypto")
local Deployment = require("app_center.deployment")
local Packages = require("app_center.client_package_store")
local AppEnvironment = require("app_environment")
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

function AppCatalog.prune_packages(center, id)
    if center.uncertain[id] then return end
    local ok, err = pcall(Packages.prune_app, config.app_center.client_package_root, id,
        Packages.keep_set(center.documents[id]))
    if not ok then log.failure("app_center", "prune packages " .. id, err) end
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

local function decision(pending, accepted, reviewer)
    return {
        request_id = pending.request_id,
        accepted = accepted,
        reviewer = reviewer,
        name = pending.name,
        image = pending.image,
        image_id = pending.image_id,
        client = pending.client,
        deploy = pending.deploy,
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
    doc.approved, doc.settings, doc.secret_keys, doc.sandbox_token, doc.registration_key = nil, nil, nil, nil, nil
    save(center, doc)
end

function AppCatalog.open(center)
    local code, documents = store("find")
    assert(code == error_code.succ, "无法读取应用目录")
    for _, doc in ipairs(documents) do
        center.documents[doc._id] = doc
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
    assert(type(spec.name) == "string" and #spec.name > 0 and #spec.name <= 128 and utf8.len(spec.name),
        "应用名称无效")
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
    if doc.removed and (doc.database or doc.approved) then retryable_error("下架清理未完成，请重试") end
    if not doc.removed and same(doc.approved, candidate) then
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
    doc.last = decision(candidate, true, "platform")
    if not doc.approved or doc.removed then doc.desired = true end
    doc.approved, doc.removed, doc.pending = candidate, nil, nil
    save(center, doc)
    return true
end

function AppCatalog.submit(center, id, args, packaged)
    assert(type(args.name) == "string" and #args.name > 0 and #args.name <= 128 and utf8.len(args.name),
        "应用名称无效")
    assert(type(packaged) == "table" and type(packaged.image_id) == "string", "应用镜像信息无效")
    local client = packaged.client and table.deep_copy(packaged.client) or nil
    local deploy = packaged.deploy and table.deep_copy(packaged.deploy) or nil
    assert(not client or client.name == args.name, "应用包名称与上架申请不一致")
    if client then client.name = nil end
    local candidate = {
        name = args.name,
        image = args.image,
        image_id = packaged.image_id,
        client = client,
        deploy = deploy,
    }
    local doc = table.deep_copy(center.documents[id] or { _id = id })
    if doc.removed and (doc.database or doc.approved) then retryable_error("下架清理未完成") end
    if doc.pending then
        assert(same(doc.pending, candidate), "已有其他待审申请")
        return doc.pending.request_id
    end
    assert(doc.removed or not same(doc.approved, candidate), "此版本已获批准")
    if client and packaged.stage then
        Packages.commit_stage(config.app_center.client_package_root, id, client.digest, packaged.stage)
        packaged.stage = nil
    end
    candidate.request_id = crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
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
    if doc.removed and (doc.database or doc.approved) then retryable_error("下架清理未完成，请重试") end
    local pending = doc.pending
    if accepted then
        local base_settings = doc.removed and {} or doc.settings
        local base_secrets = doc.removed and {} or doc.secret_keys
        local next_settings, next_secrets, settings_changed = AppEnvironment.apply_settings(
            pending.deploy, base_settings, base_secrets, args.settings
        )
        -- 先校验必填项并让 Docker 保留待批主镜像与全部沙盒镜像，再按 request_id 确定性建库，最后一次写回批准与凭据。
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
                doc.sandbox_token = crypt.hexencode(
                    crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey()
                )
            end
        else
            doc.sandbox_token = nil
        end
        doc.settings = next_settings
        doc.secret_keys = next_secrets
        if settings_changed or not doc.approved or doc.removed then
            doc.settings_revision = (doc.settings_revision or 0) + 1
        end
        doc.last = decision(pending, true, reviewer)
        if not doc.approved or doc.removed then doc.desired = true end
        doc.approved, doc.removed, doc.pending = pending, nil, nil
    else
        if not doc.database then
            local code = rpc.call_no_timeout(".database", "revoke", "app_" .. pending.request_id)
            if code ~= error_code.succ then retryable_error("清理应用数据库账号未完成，请重试") end
        end
        doc.last = decision(pending, false, reviewer)
        doc.pending = nil
    end
    save(center, doc)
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

function AppCatalog.remove(center, id)
    local doc = table.deep_copy(assert(center.documents[id], "应用未登记"))
    if doc.removed then return end
    assert(doc.approved, "应用尚未批准")
    doc.removed, doc.desired, doc.pending = true, false, nil
    doc.settings, doc.secret_keys, doc.sandbox_token, doc.registration_key = nil, nil, nil, nil
    save(center, doc)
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
