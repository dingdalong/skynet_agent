local json = require("cjson")
local crypt = require("skynet.crypt")
local workspace = require("agent.workspace")
local store = require("agent.persistence")
local config = require("etc.cfg").agent
local error_code = require("error_code")
local Projects = {}

local function project_key(cloud)
    return "cloud/" .. cloud
end

-- 持久化成功后才公开新状态，删除意图在释放会话和清理文件之前保存。
local function save(app, catalog)
    store.settings(app, "projects", { catalog = json.encode(catalog) })
    app.project_catalog = catalog
end

local function changed(app)
    app:publish("AgentProjectsChangedNtf", {})
end

function Projects.list(app)
    local result = {}
    for _, item in pairs(app.project_catalog.records) do
        if item.cloud_project and item.storage_key then
            local entry = table.copy(item)
            entry.removed = not pcall(Projects.cloud, app, item.cloud_project, item.id)
            result[#result + 1] = entry
        end
    end
    table.sort(result, function(a, b) return a.cloud_project < b.cloud_project end)
    return result
end

local function lookup(app, id)
    for _, item in pairs(app.project_catalog.records) do
        if item.id == id and item.storage_key then return item end
    end
    error("项目已移除，请刷新列表", 0)
end

---按不可变项目 ID 定位云端目录，所有项目统一位于 <user>/projects-by-id/<storage_key>。
function Projects.cloud(app, name, expected)
    local item = app.project_catalog.records[project_key(name)]
    assert(item and item.storage_key and (not expected or expected == "" or expected == item.id), "项目已变更，请重新选择")
    local path = workspace.existing(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    return path, item
end

---按不可变项目 ID 定位云端项目目录与记录，供统一文件 HTTP 接口复用。
---@param app agent.App
---@param project_id string
---@return string, table
function Projects.by_id(app, project_id)
    local item = lookup(app, project_id)
    local path = workspace.existing(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    return path, item
end

function Projects.create_cloud(app, name)
    local key = project_key(name)
    local item = app.project_catalog.records[key]
    local exists = item and item.storage_key
        and pcall(workspace.existing, config.tools.workspace_root, app.identity.user_id, item.storage_key)
    if not exists then
        local Storage = require("agent.storage")
        local limit = Storage.limit()
        if Storage.measure(Projects.storage_projects(app)) >= limit * 1024 * 1024 then return false end
    end
    if not item or not item.storage_key then
        local storage = crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
        item = { id = "project/" .. storage, cloud_project = name, storage_key = storage }
        local catalog = table.deep_copy(app.project_catalog)
        catalog.records[key] = item
        save(app, catalog)
    end
    workspace.create(config.tools.workspace_root, app.identity.user_id, item.storage_key)
    changed(app)
    local entry = {
        id = item.id,
        cloud_project = item.cloud_project,
        display_name = item.display_name,
        pinned = item.pinned,
        removed = false,
    }
    return true, entry
end

function Projects.names(app)
    local names = {}
    for _, item in pairs(app.project_catalog.records) do
        if item.storage_key and pcall(Projects.cloud, app, item.cloud_project, item.id) then
            names[#names + 1] = item.cloud_project
        end
    end
    table.sort(names)
    return names
end

function Projects.storage_projects(app)
    local entries = {}
    for _, name in ipairs(Projects.names(app)) do
        local path, project = Projects.cloud(app, name)
        entries[#entries + 1] = { path = path, project_id = project.id, name = project.display_name or name }
    end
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
    if args.display_name ~= nil and args.display_name ~= "" then
        local name = args.display_name:match("^%s*(.-)%s*$")
        assert(name ~= "" and #name <= 255 and utf8.len(name) and not name:find("%c"), "项目名称无效")
        item.display_name = name
    else
        assert(type(args.pinned) == "boolean", "项目设置无效")
        item.pinned = args.pinned
    end
    local catalog = table.deep_copy(app.project_catalog)
    catalog.records[project_key(item.cloud_project)] = item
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

function Projects.finish(app)
    local pending = app.project_catalog.pending
    local TaskFiles = require("agent.task_files")
    local log = require("log")
    for _, id in ipairs(pending.sessions) do
        local session = app.sessions[id]
        local project_root
        if session then
            if session.cloud_project then
                local ok_root, resolved = pcall(Projects.cloud, app, session.cloud_project, session.project_id)
                if ok_root and type(resolved) == "string" then
                    project_root = resolved
                end
            end
            session:close()
        elseif pending.project and pending.project.storage_key then
            local ok_root, resolved = pcall(workspace.existing,
                config.tools.workspace_root, app.identity.user_id, pending.project.storage_key)
            if ok_root and type(resolved) == "string" then
                project_root = resolved
            end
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
    for i = #app.session_order, 1, -1 do
        if not app.sessions[app.session_order[i]] then table.remove(app.session_order, i) end
    end
    local catalog = table.deep_copy(app.project_catalog)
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
        catalog.records[project_key(project.cloud_project)] = nil
    end
    catalog.pending = nil
    save(app, catalog)
    changed(app)
end

local function remove(app, sessions, project)
    for _, id in ipairs(sessions) do
        assert(not app.sessions[id].run, "项目中有运行中的任务，请先停止或等待完成")
    end
    local catalog = table.deep_copy(app.project_catalog)
    catalog.pending = { sessions = sessions, project = project }
    save(app, catalog)
    Projects.finish(app)
    return { ret = error_code.succ }
end

function Projects.delete_session(app, args)
    if not app.sessions[args.session_id] then return { ret = error_code.succ } end
    return remove(app, { args.session_id })
end

function Projects.delete(app, args)
    local project = lookup(app, args.project_id)
    local key = project_key(project.cloud_project)
    local sessions = {}
    for id, session in pairs(app.sessions) do
        if project_key(session.cloud_project) == key then sessions[#sessions + 1] = id end
    end
    assert(#sessions == (args.session_count or 0), "会话数量已变化，请重新确认")
    return remove(app, sessions, project)
end

return Projects
