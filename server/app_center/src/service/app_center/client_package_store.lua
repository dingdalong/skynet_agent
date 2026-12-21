local lfs = require("lfs")
local json = require("cjson")
local Frame = require("network.frame")
local M = {
    max_manifest = 64 * 1024,
    max_file = 16 * 1024 * 1024,
    max_package = 64 * 1024 * 1024,
    max_chunk = 192 * 1024,
}

function M.valid_digest(value)
    return type(value) == "string" and #value == 64 and value:match("^[0-9a-f]+$") ~= nil
end

function M.safe_path(path)
    if type(path) ~= "string" or path == "" or #path > 1024 or not utf8.len(path)
        or path:find("[\\%c]") or path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true)
    then
        return false
    end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." then return false end
    end
    return true
end

function M.manifest(path)
    assert(lfs.symlinkattributes(path, "mode") == "file", "应用清单不可用")
    local file <close> = assert(io.open(path, "rb"))
    local data = assert(file:read(M.max_manifest + 1), "应用清单为空")
    assert(#data <= M.max_manifest, "应用清单过大")
    local manifest = json.decode(data)
    assert(type(manifest) == "table" and type(manifest.files) == "table", "应用清单无效")
    return manifest, data
end

function M.files(root, id, digest)
    assert(Frame.valid_app(id) and M.valid_digest(digest), "客户端包路径无效")
    return M.manifest(root .. "/" .. id .. "/" .. digest .. "/manifest.json").files
end

---@param files table<string, string> 该包清单中的文件表，由调用方缓存
function M.read(root, id, digest, path, offset, maximum, files)
    assert(Frame.valid_app(id) and M.valid_digest(digest) and M.safe_path(path), "客户端包路径无效")
    assert(math.type(offset) == "integer" and offset >= 0 and math.type(maximum) == "integer" and maximum >= 1,
        "客户端包读取范围无效")
    assert(path == "manifest.json" or files[path], "文件不在应用清单内")
    local target = root .. "/" .. id .. "/" .. digest .. "/" .. path
    assert(lfs.symlinkattributes(target, "mode") == "file", "客户端包文件不可用")
    local file <close> = assert(io.open(target, "rb"))
    local size = assert(file:seek("end"))
    assert(offset <= size, "客户端包偏移超出文件大小")
    assert(file:seek("set", offset))
    local count = math.min(M.max_chunk, maximum, size - offset)
    local data = count == 0 and "" or assert(file:read(count))
    assert(#data == count, "客户端包读取不完整")
    return data, size
end

function M.remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode ~= "directory" then
        assert(os.remove(path))
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then M.remove_tree(path .. "/" .. item) end
    end
    assert(lfs.rmdir(path))
end

function M.ensure_directory(path)
    if lfs.symlinkattributes(path, "mode") == "directory" then return end
    local parent = path:match("^(.+)/[^/]+$")
    if parent then M.ensure_directory(parent) end
    assert(lfs.mkdir(path))
end

function M.temp_root(root)
    return root .. "/.tmp"
end

function M.commit_stage(root, id, digest, stage)
    assert(Frame.valid_app(id) and M.valid_digest(digest), "客户端包路径无效")
    local folder = root .. "/" .. id
    M.ensure_directory(folder)
    local destination = folder .. "/" .. digest
    if lfs.symlinkattributes(destination, "mode") == "directory" then
        M.remove_tree(stage)
    else
        assert(os.rename(stage, destination))
    end
end

function M.keep_set(doc)
    local keep = {}
    if doc then
        for _, version in pairs({ doc.pending, not doc.removed and doc.approved or nil, doc.test_slot }) do
            if type(version) == "table" and version.client and version.client.digest then
                keep[version.client.digest] = true
            end
        end
    end
    return keep
end

function M.prune_app(root, id, keep)
    assert(Frame.valid_app(id))
    local folder = root .. "/" .. id
    if lfs.symlinkattributes(folder, "mode") ~= "directory" then return end
    for item in lfs.dir(folder) do
        if not keep[item] and M.valid_digest(item) then
            M.remove_tree(folder .. "/" .. item)
        end
    end
    lfs.rmdir(folder)
end

function M.prune_all(root, documents)
    M.ensure_directory(root)
    M.remove_tree(M.temp_root(root))
    for id in lfs.dir(root) do
        if Frame.valid_app(id) then M.prune_app(root, id, M.keep_set(documents[id])) end
    end
end

return M
