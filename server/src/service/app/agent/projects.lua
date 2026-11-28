local json = require("cjson")
local crypt = require("skynet.crypt")
local workspace = require("agent.workspace")
local store = require("agent.persistence")
local config = require("etc.cfg").agent
local error_code = require("error_code")
local Projects = {}

local function project_key(cloud, target)
    if target then return "local/" .. target.device_id .. "/" .. target.workspace_id end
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

function Projects.list(app, names)
    local records = table.copy(app.project_catalog.records)
    local function include(cloud, target)
        local key = project_key(cloud, target)
        if not records[key] then records[key] = { id = key, cloud_project = cloud, target = target } end
    end
    for _, name in ipairs(names) do include(name) end
    for _, session in pairs(app.chat.sessions) do include(session.cloud_project, session.execution_target) end
    local result = {}
    for _, item in pairs(records) do result[#result + 1] = item end
    return result
end

local function lookup(app, id)
    for _, item in ipairs(Projects.list(app, workspace.list(config.tools.workspace_root, app.identity.user_id))) do
        if item.id == id and not item.removed then return item end
    end
    error("项目已移除，请刷新列表", 0)
end

function Projects.removed(app, target)
    local item = app.project_catalog and app.project_catalog.records[project_key(nil, target)]
    return item and item.removed
end

function Projects.register(app, targets, connection)
    assert(#targets <= 32, "本机项目数量过多")
    local next_catalog = table.deep_copy(app.project_catalog)
    local dirty = false
    for _, target in ipairs(targets) do
        assert(target.device_id == connection.device_id, "目录所属设备无效")
        if not Projects.removed(app, target) then
            app.desktop_connections:validate_target(target, connection)
            local key = project_key(nil, target)
            local item = next_catalog.records[key]
            if not item then
                item = { id = key }; next_catalog.records[key] = item
            end
            if not item.target or item.target.directory ~= target.directory then
                item.target = target
                dirty = true
            end
        end
    end
    if dirty then
        save(app, next_catalog); changed(app)
    end
end

function Projects.created(app, name)
    local key = project_key(name)
    local old = app.project_catalog.records[key]
    if old and old.removed then
        local catalog = table.deep_copy(app.project_catalog)
        catalog.records[key] = { id = "project/" .. crypt.hexencode(crypt.randomkey()), cloud_project = name }
        save(app, catalog)
    end
    changed(app)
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
    catalog.records[project_key(item.cloud_project, item.target)] = item
    save(app, catalog)
    changed(app)
    return { ret = error_code.succ }
end

function Projects.finish(app)
    local pending = app.project_catalog.pending
    for _, id in ipairs(pending.sessions) do
        local session = app.chat.sessions[id]
        if session then session:close() end
        store.delete_session(app, id)
        app.chat.sessions[id] = nil
    end
    for i = #app.chat.session_order, 1, -1 do
        if not app.chat.sessions[app.chat.session_order[i]] then table.remove(app.chat.session_order, i) end
    end
    local catalog = table.deep_copy(app.project_catalog)
    local project = pending.project
    if project then
        if project.cloud_project then
            workspace.remove(config.tools.workspace_root, app.identity.user_id,
                project.cloud_project)
        end
        project = table.copy(project)
        project.removed, project.pinned, project.display_name = true, nil, nil
        catalog.records[project_key(project.cloud_project, project.target)] = project
    end
    catalog.pending = nil
    save(app, catalog)
    changed(app)
end

local function remove(app, sessions, project)
    for _, id in ipairs(sessions) do
        assert(not app.chat.sessions[id].run, "项目中有运行中的任务，请先停止或等待完成")
    end
    local catalog = table.deep_copy(app.project_catalog)
    if not project then
        local session = app.chat.sessions[sessions[1]]
        local key = project_key(session.cloud_project, session.execution_target)
        catalog.records[key] = catalog.records[key] or {
            id = key, cloud_project = session.cloud_project, target = session.execution_target
        }
    end
    catalog.pending = { sessions = sessions, project = project }
    save(app, catalog)
    Projects.finish(app)
    return { ret = error_code.succ }
end

function Projects.delete_session(app, args)
    if not app.chat.sessions[args.session_id] then return { ret = error_code.succ } end
    return remove(app, { args.session_id })
end

function Projects.delete(app, args)
    local project = lookup(app, args.project_id)
    local key = project_key(project.cloud_project, project.target)
    local sessions = {}
    for id, session in pairs(app.chat.sessions) do
        if project_key(session.cloud_project, session.execution_target) == key then sessions[#sessions + 1] = id end
    end
    assert(#sessions == (args.session_count or 0), "会话数量已变化，请重新确认")
    return remove(app, sessions, project)
end

return Projects
