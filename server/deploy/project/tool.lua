-- 独立项目容器内的准备、规则读取、二进制写入与补丁执行，所有路径均以挂载点为准。
local app = "/opt/skynet/server/"
package.path = app .. "src/service/app/?.lua;" .. package.path
package.cpath = app .. "luaclib/?.so;" .. package.cpath
local json = require("cjson")
local fs = require("agent_filesystem")
local workspace = require("agent.workspace")
local root = "/workspace"
local kind = ...
local input <close> = assert(io.open(arg[2], "rb"))
local args = json.decode(input:read("a"))

local b64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local b64_lookup = {}
for index = 1, #b64_alphabet do
    b64_lookup[b64_alphabet:byte(index)] = index - 1
end

local function decode_base64(text)
    assert(type(text) == "string" and #text <= 1024 * 1024, "二进制数据过大或无效")
    local cleaned = text:gsub("%s+", "")
    assert(#cleaned % 4 == 0, "Base64 数据长度无效")
    local out = {}
    for index = 1, #cleaned, 4 do
        local a = assert(b64_lookup[cleaned:byte(index)], "Base64 字符无效")
        local b = assert(b64_lookup[cleaned:byte(index + 1)], "Base64 字符无效")
        local c3, c4 = cleaned:byte(index + 2), cleaned:byte(index + 3)
        local c = c3 == 61 and 0 or assert(b64_lookup[c3], "Base64 字符无效")
        local d = c4 == 61 and 0 or assert(b64_lookup[c4], "Base64 字符无效")
        local combined = (a << 18) | (b << 12) | (c << 6) | d
        out[#out + 1] = string.char((combined >> 16) & 0xff)
        if c3 ~= 61 then out[#out + 1] = string.char((combined >> 8) & 0xff) end
        if c4 ~= 61 then out[#out + 1] = string.char(combined & 0xff) end
    end
    return table.concat(out)
end

local function write_binary(relative, base64_data)
    assert(type(relative) == "string" and relative ~= "" and relative:sub(1, 1) ~= "/"
        and not relative:find("%z") and not relative:find("\\", 1, true), "截图保存路径必须为工作区相对路径")
    local resolved = workspace.resolve(relative, root)
    assert(workspace.inside(resolved, root) and resolved ~= root, "截图保存路径超出当前项目")
    local parent = resolved:match("^(.*)/[^/]+$")
    if parent and parent ~= root then workspace.mkdir(parent) end
    local bytes = decode_base64(base64_data)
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
