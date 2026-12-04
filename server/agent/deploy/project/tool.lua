-- 独立项目容器内的准备、规则读取、二进制写入与补丁执行，所有路径均以挂载点为准。
local app = "/opt/skynet/server/agent/"
local template = "/opt/skynet/server/server_template/"
package.path = app .. "src/service/?.lua;" .. app .. "src/service/?/init.lua;" .. package.path
package.cpath = template .. "luaclib/?.so;" .. package.cpath
local json = require("cjson")
local fs = require("agent_filesystem")
local workspace = require("agent.workspace")
local root = "/workspace"
local kind = ...
local input <close> = assert(io.open(arg[2], "rb"))
local args = json.decode(input:read("a"))

local function perform()
    if kind == "project" then return require("agent.prompts.project").load(root, args.max_bytes) end
    if kind == "cwd" then
        local cwd = workspace.resolve(args.cwd, root)
        assert(workspace.inside(cwd, root), "工作目录超出当前项目")
        assert(require("lfs").attributes(cwd, "mode") == "directory", "命令工作目录不存在")
        return { cwd = cwd }
    end
    if kind == "write_binary" then return workspace.write_binary(root, args.path, args.data_base64) end
    assert(kind == "prepare_patch" or kind == "patch", "未知项目工具")
    local patch = kind == "prepare_patch" and fs.prepare_patch or fs.apply_patch
    return json.decode(patch(args.patch, root, false))
end
local ok, result = pcall(perform)
print(json.encode(ok and result or { ok = false, error = tostring(result) }))
