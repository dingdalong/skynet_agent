local lfs = require("lfs")

local M = {}

local BLOCK_SIZE = 512
local ZERO_BLOCK = string.rep("\0", BLOCK_SIZE)

---@param text string
---@param width integer
---@return string
local function pad_right(text, width)
    if #text >= width then
        return text:sub(1, width)
    end
    return text .. string.rep("\0", width - #text)
end

---@param value integer
---@param width integer
---@return string
local function octal_field(value, width)
    local digits = width - 1
    local formatted = string.format("%0" .. tostring(digits) .. "o", value)
    assert(#formatted <= digits, "tar 数值字段溢出")
    return formatted .. "\0"
end

---@param name string
---@param mode integer
---@param size integer
---@param typeflag string
---@param prefix string?
---@return string
local function build_header(name, mode, size, typeflag, prefix)
    local raw = table.concat({
        pad_right(name, 100),
        octal_field(mode, 8),
        octal_field(0, 8),
        octal_field(0, 8),
        octal_field(size, 12),
        octal_field(0, 12),
        "        ",
        typeflag,
        pad_right("", 100),
        "ustar\0",
        "00",
        pad_right("root", 32),
        pad_right("root", 32),
        octal_field(0, 8),
        octal_field(0, 8),
        pad_right(prefix or "", 155),
        string.rep("\0", 12),
    })
    assert(#raw == BLOCK_SIZE, "tar 头块长度异常")
    local sum = 0
    for i = 1, BLOCK_SIZE do
        sum = sum + raw:byte(i)
    end
    local checksum = string.format("%06o\0 ", sum)
    return raw:sub(1, 148) .. checksum .. raw:sub(157)
end

---@param key string
---@param value string
---@return string
local function pax_record(key, value)
    local suffix = " " .. key .. "=" .. value .. "\n"
    local length = #suffix + 1
    while true do
        local candidate = tostring(length) .. suffix
        if #candidate == length then
            return candidate
        end
        length = #candidate
    end
end

---@param out file*
---@param bytes string
local function write_padded_payload(out, bytes)
    if #bytes == 0 then
        return
    end
    assert(out:write(bytes))
    local rem = #bytes % BLOCK_SIZE
    if rem ~= 0 then
        assert(out:write(string.rep("\0", BLOCK_SIZE - rem)))
    end
end

---@param out file*
---@param archive_path string
---@param typeflag string
---@param mode integer
---@param size integer
local function write_entry_header(out, archive_path, typeflag, mode, size)
    if #archive_path <= 100 then
        assert(out:write(build_header(archive_path, mode, size, typeflag)))
        return
    end
    local pax_body = pax_record("path", archive_path)
    local pax_name = "PaxHeaders.0/" .. archive_path:sub(-80)
    assert(out:write(build_header(pax_name, tonumber("644", 8), #pax_body, "x")))
    write_padded_payload(out, pax_body)
    assert(out:write(build_header(archive_path:sub(-100), mode, size, typeflag)))
end

---@param entries { archive_path: string, source_path: string }[]
---@param dir string
---@param archive_prefix string
local function collect_tree(entries, dir, archive_prefix)
    local names = {}
    for item in lfs.dir(dir) do
        if item ~= "." and item ~= ".." then
            names[#names + 1] = item
        end
    end
    table.sort(names)
    for _, item in ipairs(names) do
        local full = dir .. "/" .. item
        local rel = archive_prefix .. "/" .. item
        local attr = assert(lfs.symlinkattributes(full), "无法读取待打包条目: " .. full)
        if attr.mode == "directory" then
            collect_tree(entries, full, rel)
        elseif attr.mode == "file" then
            entries[#entries + 1] = { archive_path = rel, source_path = full, size = attr.size }
        else
            error("构建层仅允许普通文件或目录: " .. full)
        end
    end
end

---将校验通过的业务应用包目录打包为无特权 OCI 叠层 tar（映射到 /opt/skynet/...）。
---@param bundle_dir string
---@param output_tar string
---@return { files: integer, bytes: integer }
function M.build_layer(bundle_dir, output_tar)
    assert(type(bundle_dir) == "string" and bundle_dir ~= "", "缺少待打包目录")
    assert(type(output_tar) == "string" and output_tar ~= "", "缺少目标 tar 路径")

    local entries = {}
    local function add_file(rel_src, archive_path)
        local full = bundle_dir .. "/" .. rel_src
        local attr = assert(lfs.symlinkattributes(full), "缺少构建文件: " .. rel_src)
        assert(attr.mode == "file", "构建文件必须是普通文件: " .. rel_src)
        entries[#entries + 1] = { archive_path = archive_path, source_path = full, size = attr.size }
    end

    add_file("deploy.json", "opt/skynet/deploy.json")
    add_file("VERSION", "opt/skynet/server/app/VERSION")
    collect_tree(entries, bundle_dir .. "/proto", "opt/skynet/common/proto")
    collect_tree(entries, bundle_dir .. "/src", "opt/skynet/server/app/src")
    if lfs.symlinkattributes(bundle_dir .. "/client", "mode") == "directory" then
        collect_tree(entries, bundle_dir .. "/client", "opt/skynet/client")
    end

    table.sort(entries, function(left, right)
        return left.archive_path < right.archive_path
    end)

    local dirs = {}
    local dir_list = {}
    for _, entry in ipairs(entries) do
        local current = ""
        local parent = entry.archive_path:match("^(.+)/[^/]+$")
        if parent then
            for seg in parent:gmatch("[^/]+") do
                current = current == "" and seg or (current .. "/" .. seg)
                if not dirs[current] then
                    dirs[current] = true
                    dir_list[#dir_list + 1] = current
                end
            end
        end
    end
    table.sort(dir_list)

    local out <close> = assert(io.open(output_tar, "wb"))
    for _, dir_path in ipairs(dir_list) do
        write_entry_header(out, dir_path .. "/", "5", tonumber("755", 8), 0)
    end

    local total_bytes = 0
    for _, entry in ipairs(entries) do
        write_entry_header(out, entry.archive_path, "0", tonumber("644", 8), entry.size)
        local src <close> = assert(io.open(entry.source_path, "rb"))
        local remaining = entry.size
        while remaining > 0 do
            local chunk = assert(src:read(math.min(65536, remaining)))
            assert(#chunk > 0, "读取待打包文件提前结束: " .. entry.archive_path)
            assert(out:write(chunk))
            remaining = remaining - #chunk
        end
        local rem = entry.size % BLOCK_SIZE
        if rem ~= 0 then
            assert(out:write(string.rep("\0", BLOCK_SIZE - rem)))
        end
        total_bytes = total_bytes + entry.size
    end

    assert(out:write(ZERO_BLOCK))
    assert(out:write(ZERO_BLOCK))
    assert(out:flush())

    return {
        files = #entries,
        bytes = total_bytes,
    }
end

return M
