local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local base64 = require("agent.base64")
local Workspace = {}

function Workspace.inside(path, root)
    return path == root or path:sub(1, #root + 1) == root .. "/"
end

function Workspace.resolve(path, base)
    assert(type(path) == "string" and not path:find("%z"), "路径无效")
    if path:sub(1, 1) ~= "/" then path = (base or assert(filesystem.realpath("."))) .. "/" .. path end
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then table.remove(parts) elseif part ~= "." then parts[#parts + 1] = part end
    end
    path = "/" .. table.concat(parts, "/")
    local resolved = filesystem.realpath(path)
    if resolved then return resolved end
    local parent, name = path:match("^(.*)/([^/]+)$")
    assert(parent and parent ~= path, "无法解析路径")
    local resolved_parent = Workspace.resolve(parent == "" and "/" or parent)
    return (resolved_parent == "/" and "" or resolved_parent) .. "/" .. name
end

function Workspace.mkdir(path)
    if lfs.attributes(path, "mode") == "directory" then return end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= path then Workspace.mkdir(parent) end
    local ok, err = lfs.mkdir(path)
    assert(ok or lfs.attributes(path, "mode") == "directory", err)
end

---逐级检查保存路径，任何一级是符号链接都拒绝，避免写入被链接引到别处或覆盖链接指向的文件。
---@param root string 工作区根目录
---@param relative string 工作区相对路径
local function assert_no_symlink(root, relative)
    local parts = {}
    for segment in relative:gmatch("[^/]+") do
        if segment == ".." then
            assert(#parts > 0, "截图保存路径超出当前项目")
            parts[#parts] = nil
        elseif segment ~= "." then
            parts[#parts + 1] = segment
        end
    end
    assert(#parts > 0, "截图保存路径超出当前项目")
    local current = root
    for _, segment in ipairs(parts) do
        current = current .. "/" .. segment
        assert(lfs.symlinkattributes(current, "mode") ~= "link", "截图保存路径不能包含符号链接")
    end
end

---把 Base64 截图数据写入工作区相对路径，服务端工作区与项目容器共用同一套路径校验。
---@param root string 工作区根目录
---@param relative string 工作区相对路径
---@param data_base64 string Base64 编码的文件内容
---@return { ok: true, path: string, bytes: integer }
function Workspace.write_binary(root, relative, data_base64)
    assert(type(relative) == "string" and relative ~= "" and relative:sub(1, 1) ~= "/"
        and not relative:find("%z") and not relative:find("\\", 1, true), "截图保存路径必须为工作区相对路径")
    assert_no_symlink(root, relative)
    local resolved = Workspace.resolve(relative, root)
    assert(Workspace.inside(resolved, root) and resolved ~= root, "截图保存路径超出当前项目")
    local parent = resolved:match("^(.*)/[^/]+$")
    if parent and parent ~= root then Workspace.mkdir(parent) end
    local bytes = base64.decode(data_base64)
    filesystem.atomic_write(resolved, bytes, false)
    return { ok = true, path = relative, bytes = #bytes }
end

local function projects_root(root, user_id, storage_key)
    assert(type(user_id) == "string" and user_id ~= "", "缺少账号身份")
    local encoded = user_id:gsub(".", function(byte) return string.format("%02x", byte:byte()) end)
    assert(not storage_key or #storage_key == 32 and storage_key:match("^%x+$"), "无效的项目存储键")
    local path = Workspace.resolve(root) .. "/" .. encoded .. (storage_key and "/projects-by-id" or "/projects")
    assert(Workspace.resolve(path) == path, "项目根目录已变更")
    return path
end

function Workspace.valid_name(name)
    return type(name) == "string" and #name <= 255 and utf8.len(name) and name:match("%S")
        and name ~= "." and name ~= ".." and not name:find("[/%c]") and not name:find("\\", 1, true)
end

local function project_path(root, user_id, name, storage_key)
    assert(Workspace.valid_name(name), "请输入有效的单个项目名称")
    local path = projects_root(root, user_id, storage_key) .. "/" .. (storage_key or name)
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "项目目录不可用")
    return path
end

function Workspace.binding(root, user_id, item)
    local path = project_path(root, user_id, item.cloud_project, item.storage_key)
    return {
        directory = path:sub(#Workspace.resolve(root) + 2),
        project_id = item.id,
        project_name = item.display_name or item.cloud_project,
    }
end

function Workspace.list(root, user_id)
    local path = projects_root(root, user_id)
    local names = {}
    if not lfs.attributes(path) then return names end
    for name in lfs.dir(path) do
        if Workspace.valid_name(name) and lfs.symlinkattributes(path .. "/" .. name, "mode") == "directory" then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return names
end

function Workspace.existing(root, user_id, name, storage_key)
    local path = project_path(root, user_id, name, storage_key)
    assert(lfs.symlinkattributes(path, "mode") == "directory", "原项目目录不可用，请恢复目录或新建会话")
    return path
end

function Workspace.create(root, user_id, name, storage_key)
    local path = project_path(root, user_id, name, storage_key)
    Workspace.mkdir(path)
    for _, suffix in ipairs({ "/.agent-tmp", "/.agent-home" }) do
        local dir = path .. suffix
        assert(not lfs.symlinkattributes(dir) or lfs.symlinkattributes(dir, "mode") == "directory", "项目运行目录不可用")
        Workspace.mkdir(dir)
    end
    return path
end

local function remove_tree(path)
    local info = lfs.symlinkattributes(path)
    if not info then return end
    if info.mode == "directory" then
        -- 项目容器和工具进程已经退出。只恢复被删目录自己的权限，不跟随项目内的链接。
        if info.permissions:sub(1, 3) ~= "rwx" then
            filesystem.make_directory_removable(path)
        end
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then remove_tree(path .. "/" .. name) end
        end
        assert(lfs.rmdir(path))
    else
        assert(os.remove(path))
    end
end

function Workspace.remove(root, user_id, name, storage_key)
    assert(Workspace.valid_name(name), "项目名称无效")
    local projects = projects_root(root, user_id, storage_key)
    local path = projects .. "/" .. (storage_key or name)
    -- 先移出可访问的项目目录。按账号串行执行，未完成的移除会先于下一次创建恢复。
    local detached = projects:match("^(.*)/[^/]+$") .. "/removing-project"
    if lfs.symlinkattributes(path) then
        assert(not lfs.symlinkattributes(detached), "项目清理尚未完成")
        assert(os.rename(path, detached))
    end
    remove_tree(detached)
end

return Workspace
