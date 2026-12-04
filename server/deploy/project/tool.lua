-- 独立项目容器内的准备、规则读取、二进制写入与补丁执行，所有路径均以挂载点为准。
local app = "/opt/skynet/server/"
package.path = app .. "src/service/app/?.lua;" .. package.path
package.cpath = app .. "luaclib/?.so;" .. package.cpath
local json = require("cjson")
local fs = require("agent_filesystem")
local base64 = require("agent.base64")
local workspace = require("agent.workspace")
local root = "/workspace"
local kind = ...
local input <close> = assert(io.open(arg[2], "rb"))
local args = json.decode(input:read("a"))

local function reject_symlinks(relative, base)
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
    local lfs = require("lfs")
    local current = base
    for _, segment in ipairs(parts) do
        current = current .. "/" .. segment
        assert(lfs.symlinkattributes(current, "mode") ~= "link", "截图保存路径不能包含符号链接")
    end
end

local function write_binary(relative, base64_data)
    assert(type(relative) == "string" and relative ~= "" and relative:sub(1, 1) ~= "/"
        and not relative:find("%z") and not relative:find("\\", 1, true), "截图保存路径必须为工作区相对路径")
    reject_symlinks(relative, root)
    local resolved = workspace.resolve(relative, root)
    assert(workspace.inside(resolved, root) and resolved ~= root, "截图保存路径超出当前项目")
    local parent = resolved:match("^(.*)/[^/]+$")
    if parent and parent ~= root then workspace.mkdir(parent) end
    local bytes = base64.decode(base64_data)
    fs.atomic_write(resolved, bytes, false)
    return { ok = true, path = relative, bytes = #bytes }
end

local function perform()
    if kind == "project" then return require("agent.prompts.project").load(root, args.max_bytes) end
    if kind == "cwd" then
        local cwd = workspace.resolve(args.cwd, root)
        assert(workspace.inside(cwd, root), "工作目录超出当前项目")
        assert(require("lfs").attributes(cwd, "mode") == "directory", "命令工作目录不存在")
        return { cwd = cwd }
    end
    if kind == "write_binary" then return write_binary(args.path, args.data_base64) end
    assert(kind == "prepare_patch" or kind == "patch", "未知项目工具")
    local patch = kind == "prepare_patch" and fs.prepare_patch or fs.apply_patch
    return json.decode(patch(args.patch, root, false))
end
local ok, result = pcall(perform)
print(json.encode(ok and result or { ok = false, error = tostring(result) }))
