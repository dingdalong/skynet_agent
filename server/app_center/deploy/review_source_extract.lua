local crane = require("k8s.crane")
local json = require("cjson")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local store = require("app_center.client_package_store")

local M = {}

-- 严格低于 deployment.lua 的 MAX_RESULT_BYTES（256 KiB），避免 JSON 转义膨胀触发读取超限。
M.MAX_JSON_BYTES = 200 * 1024
M.MAX_SKIPPED_SAMPLES = 10
M.MAX_SKIPPED_PATH_BYTES = 128

local function truncate_path(path, limit)
    if #path <= limit then return path end
    if limit <= 3 then return path:sub(1, limit) end
    return path:sub(1, limit - 3) .. "..."
end

local function file_priority(rel)
    if rel == "deploy.json" then return 1 end
    if rel == "VERSION" then return 2 end
    if rel == "client/manifest.json" then return 3 end
    if rel:sub(1, 6) == "proto/" then return 4 end
    if rel:sub(1, 12) == "src/service/" then return 5 end
    if rel:sub(1, 11) == "src/lualib/" then return 6 end
    return 7
end

local function format_numbered_lines(raw)
    if raw == "" then
        return "", 0
    end
    local normalized = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    if normalized:sub(-1) == "\n" then
        normalized = normalized:sub(1, -2)
    end
    local out = {}
    local n = 0
    local pos = 1
    while true do
        local nl = normalized:find("\n", pos, true)
        n = n + 1
        if not nl then
            out[n] = "L" .. n .. ": " .. normalized:sub(pos)
            break
        end
        out[n] = "L" .. n .. ": " .. normalized:sub(pos, nl - 1)
        pos = nl + 1
    end
    return table.concat(out, "\n"), n
end

local function collect_files(root_dir)
    local paths = {}
    local function walk(abs_dir, rel_prefix)
        local names = {}
        for name in lfs.dir(abs_dir) do
            if name ~= "." and name ~= ".." then
                names[#names + 1] = name
            end
        end
        table.sort(names)
        for _, name in ipairs(names) do
            local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
            local full = abs_dir .. "/" .. name
            local attr = assert(lfs.symlinkattributes(full))
            if attr.mode == "directory" then
                walk(full, rel)
            elseif attr.mode == "file" then
                paths[#paths + 1] = rel
            else
                error("抽码目录仅允许普通文件或目录: " .. rel)
            end
        end
    end
    walk(root_dir, "")
    table.sort(paths, function(a, b)
        local pa, pb = file_priority(a), file_priority(b)
        if pa ~= pb then return pa < pb end
        return a < b
    end)
    return paths
end

---将已导出的源码目录按优先级打包为带 L<n>: 行号且严格受实际 JSON 编码字节约束的结果。
---@param root_dir string
---@param opts table?
---@return { files: table[], skipped_file_count: integer, skipped_files: string[] }
function M.pack_directory(root_dir, opts)
    opts = opts or {}
    local max_json_bytes = opts.max_json_bytes or M.MAX_JSON_BYTES
    local max_samples = opts.max_skipped_samples or M.MAX_SKIPPED_SAMPLES
    local max_path_bytes = opts.max_skipped_path_bytes or M.MAX_SKIPPED_PATH_BYTES
    local skipped_count = math.tointeger(opts.pre_skipped_count) or 0
    local skipped_samples = {}
    if type(opts.pre_skipped_files) == "table" then
        for _, rel in ipairs(opts.pre_skipped_files) do
            if type(rel) == "string" and #skipped_samples < max_samples then
                skipped_samples[#skipped_samples + 1] = truncate_path(rel, max_path_bytes)
            end
        end
    end

    local function add_skipped(rel)
        skipped_count = skipped_count + 1
        if #skipped_samples < max_samples then
            skipped_samples[#skipped_samples + 1] = truncate_path(rel, max_path_bytes)
        end
    end

    -- 为最多 max_samples 条跳过路径保留固定编码余量，避免后续追加跳过路径时把整包推过预算。
    local reserve = max_json_bytes > 4096 and (max_samples * (max_path_bytes + 8) + 256) or 0
    local entry_budget = math.max(512, max_json_bytes - reserve)
    local files = {}
    local ordered = collect_files(root_dir)

    for _, rel in ipairs(ordered) do
        local f <close> = assert(io.open(root_dir .. "/" .. rel, "rb"), "无法读取待审源码: " .. rel)
        local raw = assert(f:read("a"))
        if raw:find("%z") or not utf8.len(raw) then
            add_skipped(rel)
        else
            local content, line_count = format_numbered_lines(raw)
            local candidate = {
                path = rel,
                line_count = line_count,
                content = content,
            }
            files[#files + 1] = candidate
            local encoded = json.encode({
                value = {
                    files = files,
                    skipped_file_count = skipped_count,
                    skipped_files = skipped_samples,
                },
            })
            if #encoded > entry_budget then
                files[#files] = nil
                add_skipped(rel)
            end
        end
    end

    if #files == 0 then setmetatable(files, json.empty_array_mt) end
    if #skipped_samples == 0 then setmetatable(skipped_samples, json.empty_array_mt) end
    return {
        files = files,
        skipped_file_count = skipped_count,
        skipped_files = skipped_samples,
    }
end

local function crane_options(opts)
    opts = opts or {}
    local insecure = opts.insecure
    if insecure == nil then
        local env_val = os.getenv("CRANE_INSECURE")
        insecure = env_val == "1" or env_val == "true" or env_val == "yes"
    end
    local platform = opts.platform or os.getenv("CRANE_PLATFORM")
    if platform == "" then platform = nil end
    return {
        bin = opts.crane_bin,
        insecure = insecure,
        platform = platform,
        timeout_ms = opts.timeout_ms,
        max_file_bytes = opts.max_file_bytes,
        max_files = opts.max_files,
        max_bytes = opts.max_bytes,
        max_skipped_samples = opts.max_skipped_samples or M.MAX_SKIPPED_SAMPLES,
        max_skipped_path_bytes = opts.max_skipped_path_bytes or M.MAX_SKIPPED_PATH_BYTES,
    }
end

---从不可变 @sha256 镜像流式导出明文源码与配置清单并按 JSON 字节预算打包。
---@param pinned_image string
---@param opts table?
---@return { files: table[], skipped_file_count: integer, skipped_files: string[] }
function M.inspect(pinned_image, opts)
    opts = opts or {}
    assert(type(pinned_image) == "string" and pinned_image:find("@sha256:", 1, true),
        "抽码镜像必须锁定 @sha256 摘要")
    local tmp_parent = opts.tmp_root or "/tmp"
    store.ensure_directory(tmp_parent)
    local export_dir = assert(mkdtemp(tmp_parent .. "/skynet-review-XXXXXX"))
    local cleanup <close> = setmetatable({}, {
        __close = function()
            store.remove_tree(export_dir)
        end,
    })
    local exported = crane.export_review_sources(pinned_image, export_dir, crane_options(opts))
    return M.pack_directory(export_dir, {
        max_json_bytes = opts.max_json_bytes,
        max_skipped_samples = opts.max_skipped_samples,
        max_skipped_path_bytes = opts.max_skipped_path_bytes,
        pre_skipped_count = exported.skipped_file_count,
        pre_skipped_files = exported.skipped_files,
    })
end

return M
