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

local function user_root(root, user_id)
    assert(type(user_id) == "string" and user_id ~= "", "缺少账号身份")
    local encoded = user_id:gsub(".", function(byte) return string.format("%02x", byte:byte()) end)
    local path = Workspace.resolve(root) .. "/" .. encoded
    assert(Workspace.resolve(path) == path, "账号工作区根目录已变更")
    return path
end

local function projects_root(root, user_id)
    local path = user_root(root, user_id) .. "/projects-by-id"
    assert(Workspace.resolve(path) == path, "项目根目录已变更")
    return path
end

---返回指定项目对应的外部影子 Git 仓库路径（<workspace_root>/<hex(user_id)>/checkpoints/<storage_key>.git）。
---@param root string
---@param user_id string
---@param storage_key string
---@return string
function Workspace.checkpoint_repo(root, user_id, storage_key)
    assert(type(storage_key) == "string" and #storage_key == 32 and storage_key:match("^%x+$"), "无效的项目存储键")
    local dir = user_root(root, user_id) .. "/checkpoints"
    local path = dir .. "/" .. storage_key .. ".git"
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "影子检查点目录不可用")
    return path
end

function Workspace.valid_name(name)
    return type(name) == "string" and #name <= 255 and utf8.len(name) and name:match("%S")
        and name ~= "." and name ~= ".." and not name:find("[/%c]") and not name:find("\\", 1, true)
end

local function project_path(root, user_id, storage_key)
    assert(type(storage_key) == "string" and #storage_key == 32 and storage_key:match("^%x+$"), "无效的项目存储键")
    local path = projects_root(root, user_id) .. "/" .. storage_key
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "项目目录不可用")
    return path
end

---返回用户级外部 CLI 凭据/状态目录与相对子路径（<workspace_root>/<hex(user_id)>/cli-state/<kernel>）。
---@param root string
---@param user_id string
---@param kernel_name string
---@return { path: string, subpath: string }
function Workspace.cli_state_dir(root, user_id, kernel_name)
    assert(type(kernel_name) == "string" and kernel_name:match("^[a-z0-9][a-z0-9%-]*$"), "无效的外部内核名称")
    local base = user_root(root, user_id) .. "/cli-state"
    local path = base .. "/" .. kernel_name
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "CLI 状态目录不可用")
    local resolved_root = Workspace.resolve(root)
    return {
        path = path,
        subpath = path:sub(#resolved_root + 2),
    }
end

---确保用户级外部 CLI 状态目录存在。
---@param root string
---@param user_id string
---@param kernel_name string
---@return { path: string, subpath: string }
function Workspace.ensure_cli_state(root, user_id, kernel_name)
    local info = Workspace.cli_state_dir(root, user_id, kernel_name)
    Workspace.mkdir(info.path)
    return info
end

---返回独立于项目源码目录的项目级 CLI 状态根目录（<workspace_root>/<hex(user_id)>/project-cli-state/<storage_key>）。
---@param root string
---@param user_id string
---@param storage_key string
---@return string
function Workspace.project_cli_state_root(root, user_id, storage_key)
    assert(type(storage_key) == "string" and #storage_key == 32 and storage_key:match("^%x+$"), "无效的项目存储键")
    local path = user_root(root, user_id) .. "/project-cli-state/" .. storage_key
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "项目 CLI 状态目录不可用")
    return path
end

---返回独立于项目源码目录的项目级 CLI 状态子目录与相对挂载子路径（<user>/project-cli-state/<storage_key>/<kernel>）。
---@param root string
---@param user_id string
---@param storage_key string
---@param kernel_name string
---@return { path: string, subpath: string }
function Workspace.project_cli_state_dir(root, user_id, storage_key, kernel_name)
    assert(type(kernel_name) == "string" and kernel_name:match("^[a-z0-9][a-z0-9%-]*$"), "无效的外部内核名称")
    local path = Workspace.project_cli_state_root(root, user_id, storage_key) .. "/" .. kernel_name
    assert(not lfs.symlinkattributes(path) or lfs.symlinkattributes(path, "mode") == "directory", "项目 CLI 状态目录不可用")
    local resolved_root = Workspace.resolve(root)
    return {
        path = path,
        subpath = path:sub(#resolved_root + 2),
    }
end

---确保独立于项目源码目录的项目级 CLI 状态目录存在。
---@param root string
---@param user_id string
---@param storage_key string
---@param kernel_name string
---@return { path: string, subpath: string }
function Workspace.ensure_project_cli_state(root, user_id, storage_key, kernel_name)
    local info = Workspace.project_cli_state_dir(root, user_id, storage_key, kernel_name)
    Workspace.mkdir(info.path)
    return info
end

function Workspace.binding(root, user_id, item)
    local path = project_path(root, user_id, item.storage_key)
    return {
        directory = path:sub(#Workspace.resolve(root) + 2),
        project_id = item.id,
        storage_key = item.storage_key,
        user_id = user_id,
        project_name = item.display_name or item.cloud_project,
    }
end

function Workspace.existing(root, user_id, storage_key)
    local path = project_path(root, user_id, storage_key)
    assert(lfs.symlinkattributes(path, "mode") == "directory", "原项目目录不可用，请恢复目录或新建会话")
    return path
end

function Workspace.create(root, user_id, storage_key)
    local path = project_path(root, user_id, storage_key)
    Workspace.mkdir(path)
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

function Workspace.remove(root, user_id, storage_key)
    local projects = projects_root(root, user_id)
    local path = project_path(root, user_id, storage_key)
    -- 先移出可访问的项目目录。按账号串行执行，未完成的移除会先于下一次创建恢复。
    local detached = projects:match("^(.*)/[^/]+$") .. "/removing-project"
    if lfs.symlinkattributes(path) then
        assert(not lfs.symlinkattributes(detached), "项目清理尚未完成")
        assert(os.rename(path, detached))
    end
    remove_tree(detached)
    -- 同步清理对应的外部影子 Git 仓库与独立项目级 CLI 状态目录，确保删项目后零残留。
    local repo = Workspace.checkpoint_repo(root, user_id, storage_key)
    if lfs.symlinkattributes(repo) then
        remove_tree(repo)
    end
    local cli_state_root = Workspace.project_cli_state_root(root, user_id, storage_key)
    if lfs.symlinkattributes(cli_state_root) then
        remove_tree(cli_state_root)
    end
end

---返回上传临时文件目录路径（位于工作区根目录下 .skynet-tmp，确保与项目目录同文件系统以便原子 renameat）。
---@param root string
---@return string
function Workspace.tmp_dir(root)
    local resolved = Workspace.resolve(root)
    return resolved .. "/.skynet-tmp"
end

---启动时清扫 .skynet-tmp 下残留的未提交临时文件，绝不跟随符号链接。
---@param root string
function Workspace.clean_tmp(root)
    local dir = Workspace.tmp_dir(root)
    local info = lfs.symlinkattributes(dir)
    if not info or info.mode ~= "directory" then return end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            remove_tree(dir .. "/" .. name)
        end
    end
end

return Workspace
