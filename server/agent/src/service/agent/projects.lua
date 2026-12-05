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
            result[#result + 1] = item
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
    return true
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
        "../server_template/bin/process_launcher", "/",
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
        local session = app.sessions[id]
        if session then session:close() end
        store.delete_session(app, id)
        app.sessions[id] = nil
    end
    for i = #app.session_order, 1, -1 do
        if not app.sessions[app.session_order[i]] then table.remove(app.session_order, i) end
    end
    local catalog = table.deep_copy(app.project_catalog)
    local project = pending.project
    if project then
        if project.storage_key then
            release_container(app, project)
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
