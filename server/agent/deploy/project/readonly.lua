-- 沙盒容器内只读工具实现：安全按行读文件、基于 rg 查找文件与搜索代码。
local fs = require("agent_filesystem")
local lfs = require("lfs")
local json = require("cjson")
local process = require("agent_process")
local stream = require("deploy.project.stream")

local Readonly = {}

local MAX_FILE_BYTES = 2 * 1024 * 1024
local DEFAULT_READ_LINES = 250
local MAX_READ_LINES = 500
local MAX_OUTPUT_BYTES = 32 * 1024
local MAX_LINE_BYTES = 4096
local MAX_STDERR_BYTES = 4096
local DEFAULT_FIND_LIMIT = 100
local MAX_FIND_LIMIT = 500
local DEFAULT_GREP_LIMIT = 50
local MAX_GREP_LIMIT = 200
local DEFAULT_RG_TIMEOUT_MS = 30000
local MAX_RG_TIMEOUT_MS = 60000

---将只匹配文件名的 glob 转换为 rg 过滤参数（不覆盖 .gitignore 与 !.git）：
---普通写法用 `--type-add want:<glob> -t want`，`!` 开头用 `--glob=!<glob>`；
---自动剥离前导 `**/`，其余包含 `/` 的拒绝并提示目录请用 path。
---@param rg_args string[]
---@param raw_glob string?
---@return boolean, string?
local function append_glob_args(rg_args, raw_glob)
    if type(raw_glob) ~= "string" or raw_glob == "" then return true, nil end
    if raw_glob:find("%z") or raw_glob:find("\\", 1, true) then
        return false, "glob 过滤模式无效"
    end
    local negated = false
    local pattern = raw_glob
    if pattern:sub(1, 1) == "!" then
        negated = true
        pattern = pattern:sub(2)
    end
    while pattern:sub(1, 3) == "**/" do
        pattern = pattern:sub(4)
    end
    if pattern == "" then
        return false, "glob 过滤模式无效"
    end
    if pattern:find("/", 1, true) then
        return false, "glob 仅支持匹配文件名，目录请用 path，排除目录请写 !目录名: " .. raw_glob
    end
    if negated then
        if pattern:sub(1, 1) == "!" then
            return false, "glob 过滤模式无效: " .. raw_glob
        end
        rg_args[#rg_args + 1] = "--glob=!" .. pattern
    else
        if pattern:find(":", 1, true) then
            return false, "glob 过滤模式不能包含冒号: " .. raw_glob
        end
        rg_args[#rg_args + 1] = "--type-add"
        rg_args[#rg_args + 1] = "want:" .. pattern
        rg_args[#rg_args + 1] = "-t"
        rg_args[#rg_args + 1] = "want"
    end
    return true, nil
end

local function json_array(list)
    return setmetatable(list, json.array_mt)
end

---将文本中非法 UTF-8 字节替换为 U+FFFD，避免后续 JSON/Protobuf 编码失败。
---@param value string
---@return string
local function sanitize_utf8(value)
    if type(value) ~= "string" or value == "" then return "" end
    if utf8.len(value) then return value end
    local out, index, len = {}, 1, #value
    while index <= len do
        local b = value:byte(index)
        local step = b < 128 and 1 or b >= 194 and b <= 223 and 2
            or b >= 224 and b <= 239 and 3 or b >= 240 and b <= 244 and 4 or 1
        local slice = value:sub(index, index + step - 1)
        if #slice == step and utf8.len(slice) then
            out[#out + 1] = slice
            index = index + step
        else
            out[#out + 1] = "\u{FFFD}"
            index = index + 1
        end
    end
    return table.concat(out)
end

---按 UTF-8 边界截断超长单行。
---@param line string
---@param max_bytes integer
---@return string, boolean
local function cap_line(line, max_bytes)
    local clean = sanitize_utf8(line)
    if #clean <= max_bytes then return clean, false end
    local cut = max_bytes
    while cut > 0 do
        local b = clean:byte(cut)
        if b < 128 then
            break
        elseif b >= 192 then
            local width = b < 224 and 2 or b < 240 and 3 or 4
            if cut + width - 1 <= max_bytes then
                cut = cut + width - 1
            else
                cut = cut - 1
            end
            break
        end
        cut = cut - 1
    end
    return clean:sub(1, cut) .. "…", true
end

---@param input string
---@return string
local function lexical_normalize_abs(input)
    local abs_parts = {}
    for part in input:gmatch("[^/]+") do
        if part == ".." then
            table.remove(abs_parts)
        elseif part ~= "." then
            abs_parts[#abs_parts + 1] = part
        end
    end
    return "/" .. table.concat(abs_parts, "/")
end

---@param path string
---@param base string
---@return boolean
local function is_same_or_under(path, base)
    if base == "/" then return true end
    return path == base or path:sub(1, #base + 1) == base .. "/"
end

---@param display_rel string
---@param dir_name string
---@return boolean
local function is_rel_under_dir(display_rel, dir_name)
    return display_rel == dir_name or display_rel:sub(1, #dir_name + 1) == dir_name .. "/"
end

---@param rg_args string[]
---@param display_rel string
local function append_internal_dir_args(rg_args, display_rel)
    if is_rel_under_dir(display_rel, ".skynet-tasks") then
        -- 显式搜索任务目录时放开 .skynet-tasks/.gitignore（*），仍保持 --glob=!.git。
        rg_args[#rg_args + 1] = "--no-ignore"
    end
    if not is_rel_under_dir(display_rel, ".skynet-attachments") then
        rg_args[#rg_args + 1] = "--glob=!.skynet-attachments"
    end
end

---在项目根目录或附加只读参考目录内解析目标路径：
---工作区路径维持词法归一化并逐级拒绝符号链接；
---不可写只读附加根先经 fs.realpath 归一化再校验结果仍位于该只读根内，并返回规范绝对路径。
---@param root string
---@param raw_path string?
---@param allow_root boolean
---@param extra_roots string[]?
---@return string, string, string?
local function resolve_inside_root(root, raw_path, allow_root, extra_roots)
    local canonical_root = assert(fs.realpath(root), "项目工作目录不可用")
    assert(lfs.attributes(canonical_root, "mode") == "directory", "项目工作目录必须是目录")
    local input = raw_path == nil and "." or raw_path
    assert(type(input) == "string" and input ~= "" and not input:find("%z") and not input:find("\\", 1, true),
        "路径参数无效")

    local relative
    if input:sub(1, 1) == "/" then
        -- 允许传入 /workspace/... 或只读附加根下的绝对路径。
        local normalized = lexical_normalize_abs(input)
        if normalized == canonical_root then
            relative = ""
        elseif normalized:sub(1, #canonical_root + 1) == canonical_root .. "/" then
            relative = normalized:sub(#canonical_root + 2)
        else
            if type(extra_roots) == "table" then
                for _, raw_extra in ipairs(extra_roots) do
                    if type(raw_extra) == "string" and raw_extra:sub(1, 1) == "/" then
                        local canonical_extra = fs.realpath(raw_extra)
                        local lexical_extra = lexical_normalize_abs(raw_extra)
                        if canonical_extra
                            and lfs.attributes(canonical_extra, "mode") == "directory"
                            and (is_same_or_under(normalized, canonical_extra)
                                or is_same_or_under(normalized, lexical_extra))
                        then
                            local real = fs.realpath(normalized)
                            if not real then
                                if lfs.symlinkattributes(normalized, "mode") == "link" then
                                    error("路径指向无效符号链接: " .. input, 0)
                                end
                                return normalized, normalized, nil
                            end
                            if not is_same_or_under(real, canonical_extra) then
                                error("路径超出只读参考目录: " .. input, 0)
                            end
                            local final_mode = lfs.symlinkattributes(real, "mode")
                            return real, real, final_mode
                        end
                    end
                end
            end
            error("路径超出当前项目: " .. input, 0)
        end
    else
        local parts = {}
        for part in input:gmatch("[^/]+") do
            if part == ".." then
                if #parts == 0 then
                    error("路径超出当前项目: " .. input, 0)
                end
                parts[#parts] = nil
            elseif part ~= "." then
                parts[#parts + 1] = part
            end
        end
        relative = table.concat(parts, "/")
    end

    if relative == "" then
        assert(allow_root, "路径必须指向文件: " .. input)
        return canonical_root, ".", "directory"
    end

    local current = canonical_root
    for segment in relative:gmatch("[^/]+") do
        current = current .. "/" .. segment
        local mode = lfs.symlinkattributes(current, "mode")
        if mode == "link" then
            error("路径不能包含符号链接: " .. relative, 0)
        end
    end
    local final_mode = lfs.symlinkattributes(current, "mode")
    return current, relative, final_mode
end

---查找镜像内的 ripgrep 可执行文件。
---@return string
local function find_rg_binary()
    for _, candidate in ipairs({ "/usr/bin/rg", "/usr/local/bin/rg" }) do
        if lfs.attributes(candidate, "mode") == "file" then
            return candidate
        end
    end
    error("工作区镜像未安装 ripgrep (rg)", 0)
end

---在只读、无网络的沙盒环境中以 argv 数组直接执行 rg，流式按行数与字节上限提前收口。
---@param canonical_root string
---@param rg_args string[]
---@param opts table
---@return table
local function run_rg(canonical_root, rg_args, opts)
    local launcher = assert(opts.launcher, "缺少 process_launcher 路径")
    local argv = {}
    if opts.sandbox then
        -- --tcp= 为空表示禁止一切出站 TCP 连接。
        argv[#argv + 1] = opts.sandbox
        argv[#argv + 1] = "--tcp="
        argv[#argv + 1] = "--"
    end
    for _, arg_item in ipairs(rg_args) do
        argv[#argv + 1] = arg_item
    end

    local home = "/tmp/agent-home"
    if lfs.attributes(home, "mode") ~= "directory" then lfs.mkdir(home) end
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=" .. home,
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
    }

    local child = process.spawn(launcher, canonical_root, argv, env)
    local out_fd, err_fd = child:fds()
    local watch_stdin = opts.watch_stdin == true
    local fds = watch_stdin and { 0, out_fd, err_fd } or { out_fd, err_fd }

    local max_lines = opts.max_lines or DEFAULT_FIND_LIMIT
    local max_bytes = opts.max_bytes or MAX_OUTPUT_BYTES
    local timeout_ms = math.min(opts.timeout_ms or DEFAULT_RG_TIMEOUT_MS, MAX_RG_TIMEOUT_MS)
    local deadline = stream.now() + timeout_ms / 1000

    local lines = {}
    local total_bytes = 0
    local pending = ""
    local stderr_chunks = {}
    local stderr_bytes = 0
    local truncated = false
    local cancelled = false
    local timed_out = false
    local exited_code, drain_deadline

    local function close_remaining_fds()
        for _, fd in ipairs(fds) do
            if fd ~= 0 then
                stream.close(fd)
            end
        end
        fds = {}
    end

    local function remove_fd(target)
        for i, fd in ipairs(fds) do
            if fd == target then
                table.remove(fds, i)
                return
            end
        end
    end

    local function push_line(raw_line)
        local text = raw_line:gsub("\r$", "")
        if text:sub(1, 2) == "./" then
            text = text:sub(3)
        end
        if text == "" then return false end
        if #lines >= max_lines then
            truncated = true
            return true
        end
        local clean = cap_line(text, MAX_LINE_BYTES)
        if #lines > 0 and total_bytes + #clean + 1 > max_bytes then
            truncated = true
            return true
        end
        lines[#lines + 1] = clean
        total_bytes = total_bytes + #clean + 1
        return false
    end

    local function consume_stdout(chunk)
        pending = pending .. chunk
        while true do
            local nl = pending:find("\n", 1, true)
            if not nl then break end
            local line = pending:sub(1, nl - 1)
            pending = pending:sub(nl + 1)
            if push_line(line) then
                return true
            end
        end
        if #pending > MAX_LINE_BYTES * 2 then
            local cut_line = pending
            pending = ""
            if push_line(cut_line) then
                return true
            end
        end
        return false
    end

    while stream.now() < deadline do
        local wait_ms = #fds == 0 and 5 or 50
        for _, fd in ipairs(stream.poll(fds, wait_ms)) do
            local data = stream.read(fd)
            if data == "" then
                if watch_stdin and fd == 0 then
                    cancelled = true
                    break
                end
                remove_fd(fd)
                stream.close(fd)
            elseif data then
                if fd == out_fd then
                    if consume_stdout(data) then
                        break
                    end
                elseif fd == err_fd and stderr_bytes < MAX_STDERR_BYTES then
                    local take = data:sub(1, MAX_STDERR_BYTES - stderr_bytes)
                    stderr_chunks[#stderr_chunks + 1] = take
                    stderr_bytes = stderr_bytes + #take
                end
            end
        end
        if cancelled or truncated then
            break
        end
        if not exited_code then
            exited_code = child:poll()
            if exited_code ~= nil then
                drain_deadline = stream.now() + 0.2
            end
        end
        local open_pipes = 0
        for _, fd in ipairs(fds) do
            if fd ~= 0 then open_pipes = open_pipes + 1 end
        end
        if exited_code ~= nil and (open_pipes == 0 or stream.now() >= drain_deadline) then
            break
        end
    end

    if not cancelled and not truncated and exited_code == nil then
        timed_out = true
    end

    close_remaining_fds()
    child:close()

    if cancelled then
        return { _cancelled = true }
    end
    if timed_out then
        return { ok = false, error = "搜索超时，请缩小搜索目录或添加文件过滤条件" }
    end
    if not truncated and pending ~= "" then
        push_line(pending)
    end
    return {
        ok = true,
        exit_code = exited_code,
        lines = lines,
        truncated = truncated,
        stderr = sanitize_utf8(table.concat(stderr_chunks)):match("^%s*(.-)%s*$") or "",
    }
end

---按文件头魔数识别常见光栅图片（仅 PNG/JPEG/WebP/GIF）。
---@param head string?
---@return string? mime_type
local function sniff_raster_image(head)
    if type(head) ~= "string" then return nil end
    if #head >= 8 and head:sub(1, 8) == "\137PNG\r\n\026\n" then return "image/png" end
    if #head >= 3 and head:sub(1, 3) == "\255\216\255" then return "image/jpeg" end
    if #head >= 6 and (head:sub(1, 6) == "GIF87a" or head:sub(1, 6) == "GIF89a") then return "image/gif" end
    if #head >= 12 and head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return "image/webp" end
    return nil
end

---从光栅图片头部解析宽高（失败安全返回 nil, nil）。
---@param data string
---@param mime string
---@return integer? width
---@return integer? height
local function parse_image_dimensions(data, mime)
    if mime == "image/png" then
        if #data >= 24 and data:sub(13, 16) == "IHDR" then
            local w, h = string.unpack(">I4I4", data, 17)
            if w > 0 and h > 0 then return w, h end
        end
        return nil, nil
    end
    if mime == "image/gif" then
        if #data >= 10 then
            local w, h = string.unpack("<I2I2", data, 7)
            if w > 0 and h > 0 then return w, h end
        end
        return nil, nil
    end
    if mime == "image/webp" and #data >= 30 then
        local chunk = data:sub(13, 16)
        if chunk == "VP8X" then
            local b1, b2, b3, b4, b5, b6 = data:byte(25, 30)
            return (b1 + b2 * 256 + b3 * 65536) + 1, (b4 + b5 * 256 + b6 * 65536) + 1
        elseif chunk == "VP8 " and data:byte(24) == 0x9d and data:byte(25) == 0x01 and data:byte(26) == 0x2a then
            local raw_w, raw_h = string.unpack("<I2I2", data, 27)
            return raw_w & 0x3FFF, raw_h & 0x3FFF
        elseif chunk == "VP8L" and data:byte(21) == 0x2f then
            local bits = string.unpack("<I4", data, 22)
            return (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1
        end
        return nil, nil
    end
    if mime == "image/jpeg" then
        local pos, len = 3, #data
        while pos + 3 <= len do
            while pos <= len and data:byte(pos) ~= 0xFF do pos = pos + 1 end
            while pos <= len and data:byte(pos) == 0xFF do pos = pos + 1 end
            if pos > len then break end
            local marker = data:byte(pos)
            pos = pos + 1
            if marker == 0xD9 or marker == 0xDA then break end
            if marker ~= 0x01 and not (marker >= 0xD0 and marker <= 0xD7) then
                if pos + 1 > len then break end
                local seg_len = string.unpack(">I2", data, pos)
                if seg_len < 2 or pos + seg_len - 1 > len then break end
                local is_sof = (marker >= 0xC0 and marker <= 0xC3)
                    or (marker >= 0xC5 and marker <= 0xC7)
                    or (marker >= 0xC9 and marker <= 0xCB)
                    or (marker >= 0xCD and marker <= 0xCF)
                if is_sof and seg_len >= 7 then
                    local h, w = string.unpack(">I2I2", data, pos + 3)
                    if w > 0 and h > 0 then return w, h end
                    return nil, nil
                end
                pos = pos + seg_len
            end
        end
    end
    return nil, nil
end

---在沙盒容器内安全读取普通文本文件或项目内光栅图片元信息。
---@param root string
---@param task table
---@param opts table?
---@return table
function Readonly.read_file(root, task, opts)
    local extra_roots = type(opts) == "table" and opts.extra_roots or nil
    local resolved, display_rel, mode = resolve_inside_root(root, task.path, false, extra_roots)
    if not mode then
        return { ok = false, error = "文件不存在: " .. display_rel }
    end
    if mode == "directory" then
        return { ok = false, error = "路径是目录而非文件，请改用 find_files 查看目录内容: " .. display_rel }
    end
    if mode ~= "file" then
        return { ok = false, error = "目标不是普通文件: " .. display_rel }
    end

    local start_line = task.start_line == nil and 1 or task.start_line
    assert(type(start_line) == "number" and start_line % 1 == 0 and start_line >= 1, "start_line 必须为正整数")
    local end_line = task.end_line
    if end_line ~= nil then
        assert(type(end_line) == "number" and end_line % 1 == 0 and end_line >= start_line,
            "end_line 必须大于等于 start_line")
    end

    -- 底层 C read_file 逐级使用 O_NOFOLLOW 打开并用 fstat 校验普通文件，覆盖 FIFO 阻塞与替换竞态。
    local ok, raw = pcall(fs.read_file, resolved, MAX_FILE_BYTES + 1)
    if not ok then
        return { ok = false, error = "无法读取文件 " .. display_rel .. ": " .. tostring(raw) }
    end
    local image_mime = sniff_raster_image(raw:sub(1, 16))
    if image_mime then
        if #raw > MAX_FILE_BYTES then
            return {
                ok = false,
                error = "图片文件超过 2 MiB 上限，无法直接读取查看: " .. display_rel,
            }
        end
        local in_workspace = display_rel:sub(1, 1) ~= "/"
        if not in_workspace then
            return {
                ok = false,
                error = "暂不支持直接读取只读参考目录内的图片，请先复制到项目工作区后再读取: " .. display_rel,
            }
        end
        local width, height = parse_image_dimensions(raw, image_mime)
        return {
            ok = true,
            kind = "image",
            in_workspace = true,
            source_path = display_rel,
            path = display_rel,
            mime_type = image_mime,
            size_bytes = #raw,
            width = width,
            height = height,
        }
    end
    if #raw > MAX_FILE_BYTES then
        return {
            ok = false,
            error = "文件超过 2 MiB，请先用 grep_search 定位或用 exec_command 分段读取: " .. display_rel,
        }
    end
    if raw:find("%z", 1) then
        return { ok = false, error = "文件为二进制内容，无法按文本读取: " .. display_rel }
    end
    if raw == "" then
        return {
            ok = true,
            path = display_rel,
            start_line = 1,
            end_line = 0,
            total_lines = 0,
            truncated = false,
            has_more = false,
            content = "",
        }
    end

    local all_lines = {}
    local pos, len = 1, #raw
    while pos <= len do
        local nl = raw:find("\n", pos, true)
        if nl then
            local line = raw:sub(pos, nl - 1):gsub("\r$", "")
            all_lines[#all_lines + 1] = line
            pos = nl + 1
        else
            all_lines[#all_lines + 1] = raw:sub(pos):gsub("\r$", "")
            break
        end
    end

    local total_lines = #all_lines
    if start_line > total_lines then
        return {
            ok = true,
            path = display_rel,
            start_line = start_line,
            end_line = start_line - 1,
            total_lines = total_lines,
            truncated = false,
            has_more = false,
            content = "",
        }
    end

    local line_limit = end_line ~= nil and math.min(end_line, start_line + MAX_READ_LINES - 1)
        or (start_line + DEFAULT_READ_LINES - 1)
    local target_end = math.min(total_lines, line_limit)
    local truncated = (end_line ~= nil and end_line > start_line + MAX_READ_LINES - 1 and target_end < math.min(end_line, total_lines))
        or (end_line == nil and target_end < total_lines)

    local formatted = {}
    local used_bytes = 0
    local last_line = start_line - 1
    for line_no = start_line, target_end do
        local capped, line_cut = cap_line(all_lines[line_no], MAX_LINE_BYTES)
        if line_cut then truncated = true end
        local entry = string.format("%d: %s", line_no, capped)
        if #formatted > 0 and used_bytes + #entry + 1 > MAX_OUTPUT_BYTES then
            truncated = true
            break
        end
        formatted[#formatted + 1] = entry
        used_bytes = used_bytes + #entry + 1
        last_line = line_no
    end

    return {
        ok = true,
        path = display_rel,
        start_line = start_line,
        end_line = last_line,
        total_lines = total_lines,
        truncated = truncated,
        has_more = last_line < total_lines,
        content = table.concat(formatted, "\n"),
    }
end

---在沙盒容器内使用 rg --files 查找工作区文件。
---@param root string
---@param task table
---@param ctx table
---@return table
function Readonly.find_files(root, task, ctx)
    local canonical_root = assert(fs.realpath(root), "项目工作目录不可用")
    local extra_roots = type(ctx) == "table" and ctx.extra_roots or nil
    local resolved, display_rel, mode = resolve_inside_root(canonical_root, task.path, true, extra_roots)
    if not mode then
        return { ok = false, error = "目录不存在: " .. display_rel }
    end
    if mode ~= "directory" then
        return { ok = false, error = "路径不是目录: " .. display_rel }
    end
    if not pcall(lfs.dir, resolved) then
        return { ok = false, error = "目录无法读取: " .. display_rel }
    end

    local max_results = task.max_results == nil and DEFAULT_FIND_LIMIT or task.max_results
    assert(type(max_results) == "number" and max_results % 1 == 0
        and max_results >= 1 and max_results <= MAX_FIND_LIMIT,
        "max_results 必须为 1 到 " .. MAX_FIND_LIMIT .. " 的整数")

    local rg_args = {
        find_rg_binary(),
        "--files",
        "--sort=path",
        "--color=never",
        "--no-messages",
        "--no-require-git",
        "--hidden",
        "--glob=!.git",
    }
    append_internal_dir_args(rg_args, display_rel)
    local glob_ok, glob_err = append_glob_args(rg_args, task.glob)
    if not glob_ok then
        return { ok = false, error = glob_err }
    end
    rg_args[#rg_args + 1] = "--"
    rg_args[#rg_args + 1] = display_rel

    local run_res = run_rg(canonical_root, rg_args, {
        launcher = ctx.launcher,
        sandbox = ctx.sandbox,
        watch_stdin = ctx.watch_stdin,
        max_lines = max_results,
        max_bytes = MAX_OUTPUT_BYTES,
        timeout_ms = task.timeout_ms or task.timeout,
    })
    if run_res._cancelled or run_res.ok == false then return run_res end
    local partial = false
    if not run_res.truncated then
        if run_res.exit_code == 2 and run_res.stderr == "" then
            -- --no-messages 仅抑制遍历过程中的无权限目录等 I/O 报错，但 rg 仍返回退出码 2；
            -- 保留已收集结果并标记 partial，避免单个不可读子目录导致整次查找报失败。
            partial = true
        elseif run_res.exit_code ~= 0 and run_res.exit_code ~= 1 then
            return { ok = false, error = run_res.stderr ~= "" and run_res.stderr or "文件查找失败" }
        end
    end
    return {
        ok = true,
        path = display_rel,
        files = json_array(run_res.lines),
        count = #run_res.lines,
        truncated = run_res.truncated,
        partial = partial or nil,
    }
end

---在沙盒容器内使用 rg 搜索代码内容。
---@param root string
---@param task table
---@param ctx table
---@return table
function Readonly.grep_search(root, task, ctx)
    assert(type(task.pattern) == "string" and task.pattern ~= "" and not task.pattern:find("%z"),
        "pattern 不能为空")
    local canonical_root = assert(fs.realpath(root), "项目工作目录不可用")
    local extra_roots = type(ctx) == "table" and ctx.extra_roots or nil
    local resolved, display_rel, mode = resolve_inside_root(canonical_root, task.path, true, extra_roots)
    if not mode then
        return { ok = false, error = "搜索路径不存在: " .. display_rel }
    end
    if mode ~= "directory" and mode ~= "file" then
        return { ok = false, error = "搜索路径必须是文件或目录: " .. display_rel }
    end
    if mode == "directory" then
        if not pcall(lfs.dir, resolved) then
            return { ok = false, error = "搜索目录无法读取: " .. display_rel }
        end
    else
        local fh = io.open(resolved, "rb")
        if not fh then
            return { ok = false, error = "搜索文件无法读取: " .. display_rel }
        end
        fh:close()
    end

    local max_results = task.max_results == nil and DEFAULT_GREP_LIMIT or task.max_results
    assert(type(max_results) == "number" and max_results % 1 == 0
        and max_results >= 1 and max_results <= MAX_GREP_LIMIT,
        "max_results 必须为 1 到 " .. MAX_GREP_LIMIT .. " 的整数")

    local rg_args = {
        find_rg_binary(),
        "--line-number",
        "--no-heading",
        "--with-filename",
        "--sort=path",
        "--color=never",
        "--no-messages",
        "--no-require-git",
        "--max-columns=300",
        "--max-columns-preview",
        "--hidden",
        "--glob=!.git",
    }
    append_internal_dir_args(rg_args, display_rel)
    if task.fixed_strings == true then
        rg_args[#rg_args + 1] = "-F"
    end
    if task.case_sensitive == false then
        rg_args[#rg_args + 1] = "-i"
    end
    local glob_ok, glob_err = append_glob_args(rg_args, task.glob)
    if not glob_ok then
        return { ok = false, error = glob_err }
    end
    -- 使用 -e 与 -- 明确隔离模式和路径，避免以 - 开头的值被解析为命令行参数。
    rg_args[#rg_args + 1] = "-e"
    rg_args[#rg_args + 1] = task.pattern
    rg_args[#rg_args + 1] = "--"
    rg_args[#rg_args + 1] = display_rel

    local run_res = run_rg(canonical_root, rg_args, {
        launcher = ctx.launcher,
        sandbox = ctx.sandbox,
        watch_stdin = ctx.watch_stdin,
        max_lines = max_results,
        max_bytes = MAX_OUTPUT_BYTES,
        timeout_ms = task.timeout_ms or task.timeout,
    })
    if run_res._cancelled or run_res.ok == false then return run_res end
    local partial = false
    if not run_res.truncated then
        if run_res.exit_code == 2 and run_res.stderr == "" then
            -- --no-messages 仅抑制遍历过程中的无权限目录等 I/O 报错，但 rg 仍返回退出码 2；
            -- 保留已收集结果并标记 partial，避免单个不可读子目录导致整次搜索报失败。
            partial = true
        elseif run_res.exit_code ~= 0 and run_res.exit_code ~= 1 then
            return { ok = false, error = run_res.stderr ~= "" and run_res.stderr or "代码搜索失败" }
        end
    end
    return {
        ok = true,
        path = display_rel,
        matches = json_array(run_res.lines),
        count = #run_res.lines,
        truncated = run_res.truncated,
        partial = partial or nil,
    }
end

return Readonly
