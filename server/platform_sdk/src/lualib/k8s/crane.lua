local agent_archive = require("agent_archive")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local unistd = require("posix.unistd")

local M = {}

M.CRANE_BIN = "/usr/local/bin/crane"
M.DEFAULT_TIMEOUT_MS = 45000
M.DEFAULT_MAX_FILES = 2048
M.DEFAULT_MAX_BYTES = 32 * 1024 * 1024
M.REVIEW_MAX_FILE_BYTES = 128 * 1024
M.REVIEW_MAX_FILES = 128
M.REVIEW_MAX_BYTES = 2 * 1024 * 1024
M.REVIEW_MAX_SKIPPED_SAMPLES = 10
M.REVIEW_MAX_SKIPPED_PATH_BYTES = 128

local function ensure_dir(path)
    local current = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        current = (current == "" or current == "/") and (current .. part) or (current .. "/" .. part)
        local mode = lfs.attributes(current, "mode")
        if not mode then
            assert(lfs.mkdir(current))
        elseif mode ~= "directory" then
            error("路径不是目录: " .. current)
        end
    end
end

---剥离镜像引用末尾的 :tag 或 @sha256:...，保留注册表地址中的 :port。
---@param image string
---@return string repo
function M.normalize_repo(image)
    assert(type(image) == "string" and #image > 0 and #image <= 255 and not image:find("%s"), "镜像名称无效")
    local without_digest = image:match("^([^@]+)@sha256:[0-9a-f]+$") or image
    assert(not without_digest:find("@", 1, true), "镜像摘要格式无效")
    local last_slash = without_digest:match("^.*()/") or 0
    local last_colon = without_digest:match("^.*():") or 0
    if last_colon > last_slash then
        local repo = without_digest:sub(1, last_colon - 1)
        assert(repo ~= "", "镜像仓库名无效")
        return repo
    end
    return without_digest
end

local function base_args(subcommand, opts)
    local args = { subcommand }
    if opts.platform and opts.platform ~= "" then
        args[#args + 1] = "--platform"
        args[#args + 1] = opts.platform
    end
    if opts.insecure then
        args[#args + 1] = "--insecure"
    end
    return args
end

---读取镜像在仓库中的不可变 sha256 摘要，并返回 repo@sha256:... 锁定引用。
---@param image string
---@param opts table?
---@return string pinned_ref, string digest
function M.digest(image, opts)
    opts = opts or {}
    local repo = M.normalize_repo(image)
    local args = base_args("digest", opts)
    args[#args + 1] = image
    local ok, stdout, stderr = process_runner.exec_binary(opts.bin or M.CRANE_BIN, args, {
        launcher = opts.launcher,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
    })
    assert(ok, "读取镜像摘要失败: " .. (stderr ~= "" and stderr or image))
    local digest = stdout:gsub("%s+$", "")
    assert(digest:match("^sha256:[0-9a-f]+$") and #digest == 71, "镜像摘要格式无效: " .. digest)
    return repo .. "@" .. digest, digest
end

---无特权将单个 tar 层叠加至基础镜像并直接推送至新标签，返回 repo@sha256:... 不可变引用与摘要。
---@param base_image string
---@param layer_tar string
---@param new_tag string
---@param opts table?
---@return string pinned_ref, string digest
function M.append(base_image, layer_tar, new_tag, opts)
    opts = opts or {}
    assert(type(base_image) == "string" and base_image ~= "" and not base_image:find("%s"), "基础镜像名称无效")
    assert(type(layer_tar) == "string" and layer_tar ~= "", "缺少待叠加的 tar 层文件")
    local repo = M.normalize_repo(new_tag)
    local args = base_args("append", opts)
    args[#args + 1] = "--base"
    args[#args + 1] = base_image
    args[#args + 1] = "--new_layer"
    args[#args + 1] = layer_tar
    args[#args + 1] = "--new_tag"
    args[#args + 1] = new_tag
    local ok, stdout, stderr = process_runner.exec_binary(opts.bin or M.CRANE_BIN, args, {
        launcher = opts.launcher,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
    })
    assert(ok, "叠加推送镜像失败: " .. (stderr ~= "" and stderr or new_tag))
    local digest = stdout:match("(sha256:[0-9a-f]+)")
    assert(digest and #digest == 71, "crane append 未返回合法镜像摘要: " .. stdout)
    return repo .. "@" .. digest, digest
end

---无特权将单个 tar 层叠加至基础镜像并输出到本地 tar 文件（仅访问基础镜像仓库，不推送目标仓）。
---@param base_image string
---@param layer_tar string
---@param new_tag string
---@param output_tar string
---@param opts table?
---@return string output_tar
function M.append_to_file(base_image, layer_tar, new_tag, output_tar, opts)
    opts = opts or {}
    assert(type(base_image) == "string" and base_image ~= "" and not base_image:find("%s"), "基础镜像名称无效")
    assert(type(layer_tar) == "string" and layer_tar ~= "", "缺少待叠加的 tar 层文件")
    assert(type(new_tag) == "string" and new_tag ~= "" and not new_tag:find("%s"), "缺少 --new_tag 参数")
    assert(type(output_tar) == "string" and output_tar ~= "", "缺少输出镜像 tar 路径")
    M.normalize_repo(new_tag)
    local args = base_args("append", opts)
    args[#args + 1] = "--base"
    args[#args + 1] = base_image
    args[#args + 1] = "--new_layer"
    args[#args + 1] = layer_tar
    args[#args + 1] = "--new_tag"
    args[#args + 1] = new_tag
    args[#args + 1] = "--output"
    args[#args + 1] = output_tar
    local ok, _, stderr = process_runner.exec_binary(opts.bin or M.CRANE_BIN, args, {
        launcher = opts.launcher,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
    })
    assert(ok, "本地叠加镜像失败: " .. (stderr ~= "" and stderr or new_tag))
    return output_tar
end

---将本地镜像 tar 推送到独立目标仓库（独立控制目标仓库 DOCKER_CONFIG 与 TLS 校验），返回 repo@sha256:... 不可变引用与摘要。
---@param image_tar string
---@param target_tag string
---@param opts table?
---@return string pinned_ref, string digest
function M.push(image_tar, target_tag, opts)
    opts = opts or {}
    assert(type(image_tar) == "string" and image_tar ~= "", "缺少待推送的本地镜像 tar 路径")
    local repo = M.normalize_repo(target_tag)
    local args = base_args("push", opts)
    args[#args + 1] = image_tar
    args[#args + 1] = target_tag
    local ok, stdout, stderr = process_runner.exec_binary(opts.bin or M.CRANE_BIN, args, {
        launcher = opts.launcher,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
    })
    assert(ok, "推送镜像失败: " .. (stderr ~= "" and stderr or target_tag))
    local digest = stdout:match("(sha256:[0-9a-f]+)")
    assert(digest and #digest == 71, "crane push 未返回合法镜像摘要: " .. stdout)
    return repo .. "@" .. digest, digest
end

local function normalize_tar_path(raw)
    local path = raw:gsub("^%./+", ""):gsub("^/+", "")
    while path:find("//", 1, true) do
        path = path:gsub("//", "/")
    end
    return (path:gsub("/+$", ""))
end

local function assert_safe_segments(rel, raw_path, err_prefix)
    for segment in rel:gmatch("[^/]+") do
        if segment == "." or segment == ".." or segment:find("[%z\r\n]") then
            error(err_prefix .. raw_path)
        end
    end
end

local function match_allowed_target(raw_path)
    local path = normalize_tar_path(raw_path)
    if path == "opt/skynet/deploy.json" then
        return "deploy.json", true
    end
    if path == "opt/skynet/client" then
        return nil, false
    end
    local rel = path:match("^opt/skynet/client/(.+)$")
    if not rel then
        return nil, false
    end
    assert_safe_segments(rel, raw_path, "镜像内客户端包路径非法: ")
    return "client/" .. rel, true
end

local function match_review_source(raw_path)
    local path = normalize_tar_path(raw_path)
    if path == "opt/skynet/deploy.json" then
        return "deploy.json", true
    end
    if path == "opt/skynet/server/app/VERSION" then
        return "VERSION", true
    end
    if path == "opt/skynet/client/manifest.json" then
        return "client/manifest.json", true
    end
    local proto_rel = path:match("^opt/skynet/common/proto/(.+%.proto)$")
    if proto_rel then
        assert_safe_segments(proto_rel, raw_path, "镜像内源码路径非法: ")
        return "proto/" .. proto_rel, true
    end
    local service_rel = path:match("^opt/skynet/server/app/src/service/(.+%.lua)$")
    if service_rel then
        assert_safe_segments(service_rel, raw_path, "镜像内源码路径非法: ")
        return "src/service/" .. service_rel, true
    end
    local lualib_rel = path:match("^opt/skynet/server/app/src/lualib/(.+%.lua)$")
    if lualib_rel then
        assert_safe_segments(lualib_rel, raw_path, "镜像内源码路径非法: ")
        return "src/lualib/" .. lualib_rel, true
    end
    return nil, false
end

local function write_entry_to_file(reader, dest, size)
    local parent = dest:match("^(.*)/[^/]+$")
    if parent then ensure_dir(parent) end
    local file <close> = assert(io.open(dest, "wb"))
    local left = size
    while left > 0 do
        local chunk = reader:read(math.min(65536, left))
        assert(file:write(chunk))
        left = left - #chunk
    end
    assert(file:flush())
end

---按 UTF-8 字符边界安全截断路径，避免把多字节字符（如中文文件名）拦腰截断成非法 UTF-8。
---@param path string
---@param limit integer
---@return string
function M.truncate_path(path, limit)
    if type(path) ~= "string" then return "" end
    if #path <= limit then return path end
    if limit <= 3 then return "" end
    local max_head = limit - 3
    local cut = max_head
    while cut > 0 do
        local b = path:byte(cut)
        if b < 128 then
            break
        elseif b >= 192 then
            local char_len = b < 224 and 2 or b < 240 and 3 or 4
            if cut + char_len - 1 <= max_head then
                cut = cut + char_len - 1
            else
                cut = cut - 1
            end
            break
        end
        cut = cut - 1
    end
    return path:sub(1, cut) .. "..."
end

---公共流式 crane export 骨架：负责子进程启动、超时、libarchive 读取与资源清理。
---@param pinned_image string
---@param out_dir string
---@param opts table?
---@param on_entry fun(reader: table, path: string, kind: string, size: integer)
local function stream_export(pinned_image, out_dir, opts, on_entry)
    opts = opts or {}
    assert(not opts.skynet, "crane 流式导出为阻塞操作，禁止在 Skynet 服务内传入 opts.skynet 调用")
    assert(type(pinned_image) == "string" and pinned_image:find("@sha256:", 1, true), "导出必须使用 @sha256 锁定镜像")
    assert(type(out_dir) == "string" and out_dir ~= "", "缺少导出目标目录")
    ensure_dir(out_dir)

    local args = base_args("export", opts)
    args[#args + 1] = pinned_image
    args[#args + 1] = "-"

    local timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
    local deadline = process_runner.monotonic_ms() + timeout_ms

    local child = process_runner.spawn(opts.bin or M.CRANE_BIN, args, opts)
    local open_out, open_err = child:fds()
    if open_out and open_out < 0 then open_out = nil end
    if open_err and open_err < 0 then open_err = nil end

    local guard <close> = setmetatable({}, {
        __close = function()
            if open_out then
                pcall(unistd.close, open_out)
                open_out = nil
            end
            if open_err then
                pcall(unistd.close, open_err)
                open_err = nil
            end
            if child then
                pcall(child.terminate, child)
                pcall(child.close, child)
                child = nil
            end
        end,
    })

    assert(open_out, "crane 导出缺少 stdout 管道")
    local reader_err = ""
    do
        local reader <close> = agent_archive.open_fd(open_out, open_err or -1, timeout_ms)
        while true do
            local path, kind, size = reader:next()
            if not path then break end
            on_entry(reader, path, kind, size)
        end
        reader_err = reader:stderr()
    end

    local proc, out_fd, err_fd = child, open_out, open_err
    child, open_out, open_err = nil, nil, nil
    local status, stderr, timed_out = process_runner.finish_stream(proc, out_fd, err_fd, deadline, reader_err)
    assert(not timed_out, "等待 crane export 退出超时")
    assert(status == 0, "crane export 失败 code=" .. tostring(status) .. ": " .. stderr)
end

---流式调用 crane export 并经 libarchive 按白名单仅落盘 /opt/skynet/deploy.json 与 /opt/skynet/client/...
---@param pinned_image string
---@param out_dir string
---@param opts table?
---@return { deploy_json: string?, client_dir: string?, files: integer, bytes: integer }
function M.export_paths(pinned_image, out_dir, opts)
    opts = opts or {}
    local max_files = opts.max_files or M.DEFAULT_MAX_FILES
    local max_bytes = opts.max_bytes or M.DEFAULT_MAX_BYTES
    local seen = {}
    local stats = { deploy_json = nil, client_dir = nil, files = 0, bytes = 0 }

    stream_export(pinned_image, out_dir, opts, function(reader, path, kind, size)
        local target_rel, matched = match_allowed_target(path)
        if not matched or kind == "dir" then
            reader:skip()
        elseif kind == "file" then
            assert(not seen[target_rel], "镜像内存在重复路径: " .. target_rel)
            seen[target_rel] = true
            stats.files = stats.files + 1
            stats.bytes = stats.bytes + size
            assert(stats.files <= max_files, "提取文件数量超出上限")
            assert(stats.bytes <= max_bytes, "提取文件总大小超出上限")
            local dest = out_dir .. "/" .. target_rel
            write_entry_to_file(reader, dest, size)
            if target_rel == "deploy.json" then
                stats.deploy_json = dest
            elseif target_rel:sub(1, 7) == "client/" then
                stats.client_dir = out_dir .. "/client"
            end
        else
            error("镜像目标路径仅允许普通文件: " .. path)
        end
    end)

    return stats
end

---流式调用 crane export 导出供 AI 审查的明文源码与配置清单（跳过 client/ui 与 client/runtime.js），
---单文件或总量超限时跳过并计数留样，不中断整次导出。
---@param pinned_image string
---@param out_dir string
---@param opts table?
---@return { files: integer, bytes: integer, paths: string[], skipped_file_count: integer, skipped_files: string[] }
function M.export_review_sources(pinned_image, out_dir, opts)
    opts = opts or {}
    local max_file_bytes = opts.max_file_bytes or M.REVIEW_MAX_FILE_BYTES
    local max_files = opts.max_files or M.REVIEW_MAX_FILES
    local max_bytes = opts.max_bytes or M.REVIEW_MAX_BYTES
    local max_samples = opts.max_skipped_samples or M.REVIEW_MAX_SKIPPED_SAMPLES
    local max_path_bytes = opts.max_skipped_path_bytes or M.REVIEW_MAX_SKIPPED_PATH_BYTES
    local seen = {}
    local stats = {
        files = 0,
        bytes = 0,
        paths = {},
        skipped_file_count = 0,
        skipped_files = {},
    }

    local function record_skipped(rel)
        stats.skipped_file_count = stats.skipped_file_count + 1
        if #stats.skipped_files < max_samples then
            stats.skipped_files[#stats.skipped_files + 1] = M.truncate_path(rel, max_path_bytes)
        end
    end

    stream_export(pinned_image, out_dir, opts, function(reader, path, kind, size)
        local target_rel, matched = match_review_source(path)
        if not matched or kind == "dir" then
            reader:skip()
        elseif kind == "file" then
            assert(not seen[target_rel], "镜像内存在重复路径: " .. target_rel)
            seen[target_rel] = true
            if size > max_file_bytes or stats.files + 1 > max_files or stats.bytes + size > max_bytes then
                reader:skip()
                record_skipped(target_rel)
                return
            end
            stats.files = stats.files + 1
            stats.bytes = stats.bytes + size
            stats.paths[#stats.paths + 1] = target_rel
            write_entry_to_file(reader, out_dir .. "/" .. target_rel, size)
        else
            error("镜像目标路径仅允许普通文件: " .. path)
        end
    end)

    table.sort(stats.paths)
    return stats
end

return M
