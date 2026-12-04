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

function Projects.list(app, names)
    local records = {}
    for key, item in pairs(app.project_catalog.records) do
        if item.cloud_project then records[key] = item end
    end
    local function include(cloud)
        if not cloud then return end
        local key = project_key(cloud)
        if not records[key] then records[key] = { id = key, cloud_project = cloud } end
    end
    for _, name in ipairs(names) do include(name) end
    for _, session in pairs(app.chat.sessions) do include(session.cloud_project) end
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

-- 已有命名目录原地使用；新项目先持久化存储键，重试沿用同一位置。
function Projects.cloud(app, name, expected)
    local key = project_key(name)
    local item = app.project_catalog.records[key] or { id = key, cloud_project = name }
    assert(not item.removed and (not expected or expected == "" or expected == item.id), "项目已变更，请重新选择")
    local path = workspace.existing(config.tools.workspace_root, app.identity.user_id, name, item.storage_key)
    return path, item
end

function Projects.create_cloud(app, name)
    local key = project_key(name)
    local item = app.project_catalog.records[key]
    local exists = not (item and item.removed) and pcall(workspace.existing,
        config.tools.workspace_root, app.identity.user_id, name, item and item.storage_key)
    if not exists then
        local Storage = require("agent.storage")
        local limit = Storage.limit()
        if Storage.measure(Projects.storage_projects(app)) >= limit * 1024 * 1024 then return false end
    end
    if not item or item.removed then
        local legacy = not item and pcall(workspace.existing, config.tools.workspace_root, app.identity.user_id, name)
        local storage = not legacy and crypt.hexencode(crypt.randomkey() .. crypt.randomkey()) or nil
        item = { id = storage and "project/" .. storage or key, cloud_project = name, storage_key = storage }
        local catalog = table.deep_copy(app.project_catalog)
        catalog.records[key] = item
        save(app, catalog)
    end
    workspace.create(config.tools.workspace_root, app.identity.user_id, name, item.storage_key)
    changed(app)
    return true
end

function Projects.names(app)
    local names = workspace.list(config.tools.workspace_root, app.identity.user_id)
    for _, item in pairs(app.project_catalog.records) do
        if not item.removed and item.storage_key and pcall(Projects.cloud, app, item.cloud_project, item.id) then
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
        for _, session in pairs(app.chat.sessions) do
            local agent = session.agent
            if session.project_id == item.id and agent then
                if agent.project_label then agent.project_label.content = "当前云端项目: " .. item.display_name end
                local binding = agent.options.container_project
                if binding then binding.project_name = item.display_name end
            end
        end
    end
    changed(app)
    return { ret = error_code.succ }
end

local function release_container(app, item)
    if not config.tools.project_containers then return end
    local fs = require("agent_filesystem")
    local args = workspace.binding(config.tools.workspace_root, app.identity.user_id, item)
    args.release = true
    local input = fs.temporary_file(json.encode(args))
    local ok, process = pcall(require("agent_process").spawn,
        assert(fs.realpath("../server_template/bin/process_launcher")), "/",
        { "/opt/skynet/server/server_template/bin/lua", "/opt/skynet/server/agent/deploy/project/client.lua", input },
        {}, false)
    if not ok then
        os.remove(input); error(process, 0)
    end
    local skynet = require("skynet")
    local deadline = skynet.now() + 6000
    local code = process:poll()
    while code == nil and skynet.now() < deadline do
        skynet.sleep(1); code = process:poll()
    end
    process:close()
    os.remove(input)
    assert(code == 0, "无法确认项目容器已释放，请重试")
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
            release_container(app, project)
            workspace.remove(config.tools.workspace_root, app.identity.user_id,
                project.cloud_project, project.storage_key)
        end
        project = table.copy(project)
        project.removed, project.pinned, project.display_name = true, nil, nil
        catalog.records[project_key(project.cloud_project)] = project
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
        local key = project_key(session.cloud_project)
        catalog.records[key] = catalog.records[key] or {
            id = key, cloud_project = session.cloud_project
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
    local key = project_key(project.cloud_project)
    local sessions = {}
    for id, session in pairs(app.chat.sessions) do
        if project_key(session.cloud_project) == key then sessions[#sessions + 1] = id end
    end
    assert(#sessions == (args.session_count or 0), "会话数量已变化，请重新确认")
    return remove(app, sessions, project)
end

return Projects
