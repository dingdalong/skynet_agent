local json = require("cjson")
local crypt = require("skynet.crypt")
local workspace = require("agent.workspace")
local store = require("agent.persistence")
local config = require("etc.cfg").agent
local error_code = require("error_code")
local Projects = {}

local VALID_SCOPES = {
    chat = true,
    workbench = true,
}

local function normalize_scope(scope)
    if scope == nil or scope == "" then return "chat" end
    assert(VALID_SCOPES[scope], "无效的项目作用域 scope")
    return scope
end

---将 project_catalog.records 规范化为严格以不可变 `project_id` 为键并补齐 `scope` 字段。
---@param catalog table?
---@return table
function Projects.normalize_catalog(catalog)
    local out = type(catalog) == "table" and table.deep_copy(catalog) or { records = {} }
    local raw_records = type(out.records) == "table" and out.records or {}
    local normalized = {}
    for key, item in pairs(raw_records) do
        if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
            local copy = table.copy(item)
            copy.scope = normalize_scope(copy.scope)
            normalized[copy.id] = copy
        elseif type(item) == "table" then
            local copy = table.copy(item)
            copy.scope = normalize_scope(copy.scope)
            normalized[key] = copy
        end
    end
    out.records = normalized
    return out
end

-- 持久化成功后才公开新状态，删除意图在释放会话和清理文件之前保存。
local function save(app, catalog)
    local normalized = Projects.normalize_catalog(catalog)
    store.settings(app, "projects", { catalog = json.encode(normalized) })
    app.project_catalog = normalized
end

local function changed(app)
    app:publish("AgentProjectsChangedNtf", {})
end

local function lookup_by_id(app, id)
    if type(id) ~= "string" or id == "" then return nil end
    local records = app.project_catalog and app.project_catalog.records or {}
    local direct = records[id]
    if type(direct) == "table" and direct.id == id and direct.storage_key then
        return direct
    end
    for _, item in pairs(records) do
        if type(item) == "table" and item.id == id and item.storage_key then
            return item
        end
    end
    return nil
end

local function lookup(app, id)
    local item = lookup_by_id(app, id)
    if item then return item end
    error("项目已移除，请刷新列表", 0)
end

local function find_by_name_in_scope(app, name, scope)
    local target_scope = normalize_scope(scope)
    local records = app.project_catalog and app.project_catalog.records or {}
    for _, item in pairs(records) do
        if type(item) == "table" and item.cloud_project == name and item.storage_key
            and normalize_scope(item.scope) == target_scope then
            return item
        end
    end
    return nil
end

---@param app agent.App
---@param scope string? 可选按 `"chat"` 或 `"workbench"` 过滤
---@return table[]
function Projects.list(app, scope)
    local filter_scope = scope ~= nil and scope ~= "" and normalize_scope(scope) or nil
    local result = {}
    local records = app.project_catalog and app.project_catalog.records or {}
    for _, item in pairs(records) do
        if type(item) == "table" and item.cloud_project and item.storage_key then
            local item_scope = normalize_scope(item.scope)
            if not filter_scope or item_scope == filter_scope then
                local entry = table.copy(item)
                entry.scope = item_scope
                entry.removed = not pcall(Projects.by_id, app, item.id)
                result[#result + 1] = entry
            end
        end
    end
    table.sort(result, function(a, b)
        if a.cloud_project ~= b.cloud_project then return a.cloud_project < b.cloud_project end
        return (a.id or "") < (b.id or "")
    end)
    return result
end

---按不可变项目 ID 定位云端项目目录与记录，供全链路统一复用。
---@param app agent.App
---@param project_id string
---@return string, table
function Projects.by_id(app, project_id)
    local item = lookup(app, project_id)
    local path = workspace.existing(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    return path, item
end

---按不可变项目 ID（优先）或同 scope 名称定位云端目录；所有项目统一位于 `<user>/projects-by-id/<storage_key>`。
---@param app agent.App
---@param name string?
---@param expected string?
---@param scope string?
---@return string, table
function Projects.cloud(app, name, expected, scope)
    local item = nil
    if type(expected) == "string" and expected ~= "" then
        item = lookup_by_id(app, expected)
        if item and scope ~= nil and scope ~= "" then
            assert(normalize_scope(item.scope) == normalize_scope(scope), "项目作用域不匹配")
        end
    else
        item = find_by_name_in_scope(app, name, scope or "chat")
    end
    assert(item and item.storage_key and (not expected or expected == "" or expected == item.id), "项目已变更，请重新选择")
    local path = workspace.existing(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    return path, item
end

---@param app agent.App
---@param name string
---@param opts { scope?: "chat"|"workbench", storage_key?: string, project_id?: string, allow_existing_same_id?: boolean }?
---@return boolean, table?
function Projects.create_cloud(app, name, opts)
    opts = type(opts) == "table" and opts or {}
    local scope = normalize_scope(opts.scope)
    local item = nil
    if type(opts.project_id) == "string" and opts.project_id ~= "" then
        item = lookup_by_id(app, opts.project_id)
    end
    if not item then
        local same_name = find_by_name_in_scope(app, name, scope)
        if same_name then
            if scope == "workbench" and not (opts.allow_existing_same_id and same_name.id == opts.project_id) then
                error("工作台已存在同名项目，请更换名称", 0)
            end
            item = same_name
        end
    end

    local exists = item and item.storage_key
        and pcall(workspace.existing, config.tools.workspace_root, app.identity.user_id, item.storage_key)
    if not exists then
        local Storage = require("agent.storage")
        local limit = Storage.limit()
        if Storage.measure(Projects.storage_projects(app)) >= limit * 1024 * 1024 then return false end
    end
    if not item or not item.storage_key then
        local storage = (type(opts.storage_key) == "string" and opts.storage_key ~= "")
            and opts.storage_key or crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
        local pid = (type(opts.project_id) == "string" and opts.project_id ~= "")
            and opts.project_id or ("project/" .. storage)
        item = {
            id = pid,
            cloud_project = name,
            storage_key = storage,
            scope = scope,
        }
        local catalog = Projects.normalize_catalog(app.project_catalog)
        catalog.records[pid] = item
        save(app, catalog)
    end
    workspace.create(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    changed(app)
    local entry = {
        id = item.id,
        cloud_project = item.cloud_project,
        storage_key = item.storage_key,
        scope = normalize_scope(item.scope),
        display_name = item.display_name,
        pinned = item.pinned,
        removed = false,
    }
    return true, entry
end

function Projects.names(app, scope)
    local filter_scope = scope ~= nil and scope ~= "" and normalize_scope(scope) or "chat"
    local names = {}
    local records = app.project_catalog and app.project_catalog.records or {}
    for _, item in pairs(records) do
        if type(item) == "table" and item.storage_key and normalize_scope(item.scope) == filter_scope
            and pcall(Projects.by_id, app, item.id) then
            names[#names + 1] = item.cloud_project
        end
    end
    table.sort(names)
    return names
end

---按不可变项目 ID 枚举全部有效云端项目（跨 chat / workbench 同名互不覆盖，供个人存储配额统一计量）。
function Projects.storage_projects(app)
    local entries = {}
    local records = app.project_catalog and app.project_catalog.records or {}
    for _, item in pairs(records) do
        if type(item) == "table" and item.id and item.storage_key then
            local ok_path, path = pcall(Projects.by_id, app, item.id)
            if ok_path and type(path) == "string" then
                entries[#entries + 1] = {
                    path = path,
                    project_id = item.id,
                    name = item.display_name or item.cloud_project,
                    scope = normalize_scope(item.scope),
                }
            end
        end
    end
    table.sort(entries, function(a, b) return (a.project_id or "") < (b.project_id or "") end)
    return entries
end

function Projects.storage_usage(app)
    local Storage = require("agent.storage")
    local entries, limit = Projects.storage_projects(app), Storage.limit()
    local total = Storage.measure(entries)
    for _, entry in ipairs(entries) do entry.path = nil end
    table.sort(entries, function(a, b)
        if a.used_bytes ~= b.used_bytes then return a.used_bytes > b.used_bytes end
        return a.name < b.name or (a.name == b.name and a.project_id < b.project_id)
    end)
    return { ret = error_code.succ, used_bytes = total, limit_mib = limit, projects = entries }
end

function Projects.update(app, args)
    local item = table.copy(lookup(app, args.project_id))
    assert(normalize_scope(item.scope) ~= "workbench", "工作台项目请通过工作台接口管理")
    if args.display_name ~= nil and args.display_name ~= "" then
        local name = args.display_name:match("^%s*(.-)%s*$")
        assert(name ~= "" and #name <= 255 and utf8.len(name) and not name:find("%c"), "项目名称无效")
        item.display_name = name
    else
        assert(type(args.pinned) == "boolean", "项目设置无效")
        item.pinned = args.pinned
    end
    local catalog = Projects.normalize_catalog(app.project_catalog)
    catalog.records[item.id] = item
    save(app, catalog)
    if item.cloud_project and item.display_name then
        for _, session in pairs(app.sessions) do
            local agent = session.agent
            if session.project_id == item.id and agent then
                if agent.project_label then agent.project_label.content = "当前云端项目: " .. item.display_name end
                local binding = agent.options.project
                if binding then binding.project_name = item.display_name end
            end
        end
    end
    changed(app)
    return { ret = error_code.succ }
end

local function release_container(app, item)
    local binding = workspace.binding(config.tools.workspace_root, app.identity.user_id, item)
    require("agent.tools.runtime").release_all(binding, config.tools)
end

local function cleanup_session_files_and_db(app, id, fallback_storage_key)
    local TaskFiles = require("agent.task_files")
    local log = require("log")
    local session = app.sessions[id]
    local project_root
    if session then
        if type(session.project_id) == "string" and session.project_id ~= "" then
            local ok_root, resolved = pcall(Projects.by_id, app, session.project_id)
            if ok_root and type(resolved) == "string" then project_root = resolved end
        elseif session.cloud_project then
            local ok_root, resolved = pcall(Projects.cloud, app, session.cloud_project, session.project_id, session
                .scope)
            if ok_root and type(resolved) == "string" then project_root = resolved end
        end
        session:close()
    elseif type(fallback_storage_key) == "string" and fallback_storage_key ~= "" then
        local ok_root, resolved = pcall(workspace.existing,
            config.tools.workspace_root, app.identity.user_id, fallback_storage_key)
        if ok_root and type(resolved) == "string" then project_root = resolved end
    end
    -- 必须在删库前清理任务目录，且失败仅记日志跳过，绝不阻断删会话导致账号被 503 锁死。
    local ok_call, ok_clean, clean_err = pcall(TaskFiles.cleanup_session,
        project_root, config.tools.workspace_root, app.identity.user_id, id)
    if not ok_call then
        log.failure("agent.projects", "cleanup_task_files session=" .. tostring(id), ok_clean)
    elseif ok_clean == false then
        log.failure("agent.projects", "cleanup_task_files session=" .. tostring(id), tostring(clean_err))
    end
    store.delete_session(app, id)
    app.sessions[id] = nil
end

function Projects.finish(app)
    local pending = app.project_catalog.pending
    local fallback_storage = pending.project and pending.project.storage_key or nil
    for _, id in ipairs(pending.sessions) do
        cleanup_session_files_and_db(app, id, fallback_storage)
    end
    for i = #app.session_order, 1, -1 do
        if not app.sessions[app.session_order[i]] then table.remove(app.session_order, i) end
    end
    local catalog = Projects.normalize_catalog(app.project_catalog)
    local project = pending.project
    if project then
        if app.active_streams and next(app.active_streams) then
            require("agent.files_http").abort_project_streams(app, project.id)
        end
        if project.storage_key then
            release_container(app, project)
            local repo_dir = workspace.checkpoint_repo(
                config.tools.workspace_root,
                app.identity.user_id,
                project.storage_key
            )
            require("agent.git_checkpoint").remove_repo(repo_dir)
            workspace.remove(config.tools.workspace_root, app.identity.user_id, project.storage_key)
        end
        if project.id then
            catalog.records[project.id] = nil
        end
    end
    catalog.pending = nil
    save(app, catalog)
    changed(app)
end

---仅供 `workflow_projects.pending_op(delete_project)` 调用的幂等工作台项目清理器（绝不写 `project_catalog.pending`）。
---@param app agent.App
---@param project_id string
---@param fallback_storage_key string?
function Projects.purge_workbench_project(app, project_id, fallback_storage_key)
    local item = lookup_by_id(app, project_id)
    local storage_key = (item and item.storage_key) or fallback_storage_key
    local sessions = {}
    for id, session in pairs(app.sessions) do
        if session.project_id == project_id then
            sessions[#sessions + 1] = id
        end
    end
    for _, id in ipairs(sessions) do
        cleanup_session_files_and_db(app, id, storage_key)
    end
    for i = #app.session_order, 1, -1 do
        if not app.sessions[app.session_order[i]] then table.remove(app.session_order, i) end
    end
    if app.active_streams and next(app.active_streams) then
        require("agent.files_http").abort_project_streams(app, project_id)
    end
    if type(storage_key) == "string" and storage_key ~= "" then
        local pseudo = item or { id = project_id, storage_key = storage_key, cloud_project = project_id }
        release_container(app, pseudo)
        local repo_dir = workspace.checkpoint_repo(
            config.tools.workspace_root,
            app.identity.user_id,
            storage_key
        )
        require("agent.git_checkpoint").remove_repo(repo_dir)
        workspace.remove(config.tools.workspace_root, app.identity.user_id, storage_key)
    end
    if item then
        local catalog = Projects.normalize_catalog(app.project_catalog)
        catalog.records[project_id] = nil
        save(app, catalog)
        changed(app)
    end
end

local function remove(app, sessions, project)
    for _, id in ipairs(sessions) do
        assert(not app.sessions[id].run, "项目中有运行中的任务，请先停止或等待完成")
    end
    local catalog = Projects.normalize_catalog(app.project_catalog)
    catalog.pending = { sessions = sessions, project = project }
    save(app, catalog)
    Projects.finish(app)
    return { ret = error_code.succ }
end

function Projects.delete_session(app, args)
    local session = app.sessions[args.session_id]
    if not session then return { ret = error_code.succ } end
    if app.workflow then
        local protected, reason = app.workflow:is_session_protected(session)
        assert(not protected, reason or "工作台活跃会话不可删除")
    end
    return remove(app, { args.session_id })
end

function Projects.delete(app, args)
    local project = lookup(app, args.project_id)
    assert(normalize_scope(project.scope) ~= "workbench", "工作台项目请通过工作台接口删除")
    local sessions = {}
    for id, session in pairs(app.sessions) do
        local matched = false
        if type(session.project_id) == "string" and session.project_id ~= "" then
            matched = (session.project_id == project.id)
        elseif normalize_scope(session.scope) == "chat" and session.cloud_project == project.cloud_project then
            matched = true
        end
        if matched then sessions[#sessions + 1] = id end
    end
    assert(#sessions == (args.session_count or 0), "会话数量已变化，请重新确认")
    return remove(app, sessions, project)
end

return Projects
