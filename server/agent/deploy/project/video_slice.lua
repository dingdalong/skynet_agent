-- 沙盒容器内通用视频探元与抽帧工具：全 argv 数组调用 ffprobe/ffmpeg，拒绝符号链接，
-- 抽帧 JPEG 直接原子写入 /workspace/.skynet-attachments/video-<16hex>-<idx>_t<ts>s.jpg，
-- stdout 仅返回极小 JSON 元数据（彻底绕开 2 MiB 通道上限）。
local fs = require("agent_filesystem")
local lfs = require("lfs")
local json = require("cjson")
local process = require("agent_process")
local stream = require("deploy.project.stream")
local MediaVideo = require("agent.media_video")

local VideoSlice = {}

local ATTACHMENTS_DIR = ".skynet-attachments"
local MAX_STDOUT_BYTES = 256 * 1024
local MAX_STDERR_BYTES = 64 * 1024
local READ_CHUNK_BYTES = 256 * 1024

local function json_array(list)
    return setmetatable(list, json.array_mt)
end

---@return string
local function random_hex16()
    local f = io.open("/dev/urandom", "rb")
    if f then
        local bytes = f:read(8)
        f:close()
        if bytes and #bytes == 8 then
            return (bytes:gsub(".", function(c)
                return string.format("%02x", c:byte())
            end))
        end
    end
    local out = {}
    for i = 1, 8 do
        out[i] = string.format("%02x", math.random(0, 255))
    end
    return table.concat(out)
end

---@param path string
local function rm_rf(path)
    if type(path) ~= "string" or path == "" then return end
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                rm_rf(path .. "/" .. entry)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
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

---在项目工作区内解析视频文件路径并逐级拒绝符号链接与目录穿越。
---@param root string
---@param raw_path string
---@return string abs_path
---@return string rel_path
local function resolve_workspace_file(root, raw_path)
    local canonical_root = assert(fs.realpath(root), "项目工作目录不可用")
    assert(lfs.attributes(canonical_root, "mode") == "directory", "项目工作目录必须是目录")
    assert(
        type(raw_path) == "string" and raw_path ~= "" and not raw_path:find("%z") and not raw_path:find("\\", 1, true),
        "视频文件路径无效")

    local relative
    if raw_path:sub(1, 1) == "/" then
        local normalized = lexical_normalize_abs(raw_path)
        if normalized:sub(1, #canonical_root + 1) == canonical_root .. "/" then
            relative = normalized:sub(#canonical_root + 2)
        else
            error("路径超出当前项目: " .. raw_path, 0)
        end
    else
        local parts = {}
        for part in raw_path:gmatch("[^/]+") do
            if part == ".." then
                if #parts == 0 then
                    error("路径超出当前项目: " .. raw_path, 0)
                end
                parts[#parts] = nil
            elseif part ~= "." then
                parts[#parts + 1] = part
            end
        end
        relative = table.concat(parts, "/")
    end

    assert(relative ~= "", "路径必须指向视频文件")
    local current = canonical_root
    for segment in relative:gmatch("[^/]+") do
        current = current .. "/" .. segment
        local mode = lfs.symlinkattributes(current, "mode")
        if mode == "link" then
            error("路径不能包含符号链接: " .. relative, 0)
        end
    end
    return current, relative
end

---@param name string
---@return string
local function find_binary(name)
    for _, candidate in ipairs({ "/usr/bin/" .. name, "/usr/local/bin/" .. name }) do
        if lfs.attributes(candidate, "mode") == "file" then
            return candidate
        end
    end
    error("工作区镜像未安装 " .. name, 0)
end

---经 process_launcher（可选 workspace-sandbox --tcp= 全禁网络）以纯 argv 数组执行外部命令。
---@param cwd string
---@param cmd_argv string[]
---@param opts table
---@param deadline number
---@return table
local function run_argv_cmd(cwd, cmd_argv, opts, deadline)
    local launcher = assert(opts.launcher, "缺少 process_launcher 路径")
    local argv = {}
    if opts.sandbox then
        argv[#argv + 1] = opts.sandbox
        argv[#argv + 1] = "--tcp="
        argv[#argv + 1] = "--"
    end
    for _, item in ipairs(cmd_argv) do
        argv[#argv + 1] = item
    end

    local home = "/tmp/agent-home"
    if lfs.attributes(home, "mode") ~= "directory" then lfs.mkdir(home) end
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=" .. home,
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
    }

    local child = process.spawn(launcher, cwd, argv, env)
    local out_fd, err_fd = child:fds()
    local watch_stdin = opts.watch_stdin == true
    local fds = watch_stdin and { 0, out_fd, err_fd } or { out_fd, err_fd }

    local out_chunks, out_bytes = {}, 0
    local err_chunks, err_bytes = {}, 0
    local cancelled = false
    local timed_out = false
    local exited_code, drain_deadline

    local function remove_fd(target)
        for i, fd in ipairs(fds) do
            if fd == target then
                table.remove(fds, i)
                return
            end
        end
    end

    while true do
        local now = stream.now()
        if now >= deadline then
            timed_out = true
            break
        end
        local active_pipes = watch_stdin and (#fds - 1) or #fds
        local wait_ms = active_pipes <= 0 and 5 or math.min(50, math.max(1, math.floor((deadline - now) * 1000)))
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
                    if out_bytes < MAX_STDOUT_BYTES then
                        local take = data:sub(1, MAX_STDOUT_BYTES - out_bytes)
                        out_chunks[#out_chunks + 1] = take
                        out_bytes = out_bytes + #take
                    end
                elseif fd == err_fd then
                    if err_bytes < MAX_STDERR_BYTES then
                        local take = data:sub(1, MAX_STDERR_BYTES - err_bytes)
                        err_chunks[#err_chunks + 1] = take
                        err_bytes = err_bytes + #take
                    end
                end
            end
        end
        if cancelled then break end
        if exited_code == nil then
            exited_code = child:poll()
            if exited_code ~= nil then
                drain_deadline = stream.now() + 0.2
            end
        end
        active_pipes = watch_stdin and (#fds - 1) or #fds
        if exited_code ~= nil and (active_pipes <= 0 or stream.now() >= drain_deadline) then
            break
        end
    end

    for _, fd in ipairs(fds) do
        if not (watch_stdin and fd == 0) then
            stream.close(fd)
        end
    end
    child:close()

    return {
        cancelled = cancelled,
        timed_out = timed_out,
        exit_code = exited_code,
        stdout = table.concat(out_chunks),
        stderr = table.concat(err_chunks),
    }
end

---@param raw any
---@return number?
local function parse_fraction(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local num, den = raw:match("^(%d+)/(%d+)$")
    if num and den then
        local n, d = tonumber(num), tonumber(den)
        if n and d and d > 0 and n > 0 then
            return math.floor((n / d) * 100 + 0.5) / 100
        end
        return nil
    end
    local direct = tonumber(raw)
    if direct and direct > 0 and direct == direct and direct ~= math.huge then
        return math.floor(direct * 100 + 0.5) / 100
    end
    return nil
end

---@param value any
---@param digits integer
---@return number?
local function round_num(value, digits)
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n == -math.huge then return nil end
    local scale = 10 ^ digits
    return math.floor(n * scale + 0.5) / scale
end

---解析 JPEG 文件宽高（SOF0/SOF2 段）。
---@param data string
---@return integer? width
---@return integer? height
local function parse_jpeg_dimensions(data)
    if type(data) ~= "string" or #data < 4 or data:sub(1, 3) ~= "\255\216\255" then
        return nil, nil
    end
    local pos = 3
    local len = #data
    while pos + 1 <= len do
        while pos <= len and data:byte(pos) == 0xFF do pos = pos + 1 end
        if pos > len then break end
        local marker = data:byte(pos)
        pos = pos + 1
        if marker == 0xD9 or marker == 0xDA then break end
        if marker == 0xD8 or (marker >= 0xD0 and marker <= 0xD7) or marker == 0x01 then
            -- 无长度字段标记
        else
            if pos + 1 > len then break end
            local seg_len = string.unpack(">I2", data, pos)
            if seg_len < 2 or pos + seg_len - 1 > len then break end
            if (marker >= 0xC0 and marker <= 0xC3)
                or (marker >= 0xC5 and marker <= 0xC7)
                or (marker >= 0xC9 and marker <= 0xCB)
                or (marker >= 0xCD and marker <= 0xCF) then
                if seg_len >= 7 then
                    local h, w = string.unpack(">I2I2", data, pos + 3)
                    if w > 0 and h > 0 then return w, h end
                end
                break
            end
            pos = pos + seg_len
        end
    end
    return nil, nil
end

---从 ffmpeg showinfo 滤镜 stderr 中提取各输出帧的实际 pts_time（秒）。
---@param stderr string
---@return number[]
local function parse_showinfo_pts(stderr)
    local pts_list = {}
    if type(stderr) ~= "string" then return pts_list end
    for raw in stderr:gmatch("pts_time:([%-%d%.]+)") do
        local v = tonumber(raw)
        if v and v == v and v ~= math.huge and v ~= -math.huge then
            pts_list[#pts_list + 1] = math.max(0, v)
        end
    end
    return pts_list
end

---@param path string
---@return string?
local function read_all_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local chunks = {}
    while true do
        local chunk = f:read(READ_CHUNK_BYTES)
        if not chunk or #chunk == 0 then break end
        chunks[#chunks + 1] = chunk
    end
    f:close()
    return table.concat(chunks)
end

---@param seconds number
---@return string
local function format_ts_slug(seconds)
    local clean = math.max(0, round_num(seconds, 2) or 0)
    local formatted = string.format("%.2f", clean):gsub("0+$", ""):gsub("%.$", "")
    return formatted == "" and "0" or formatted
end

---探测视频元信息。
---@param canonical_root string
---@param abs_path string
---@param opts table
---@param deadline number
---@return table? meta
---@return string? err_message
---@return boolean? cancelled
local function probe_video(canonical_root, abs_path, opts, deadline)
    local ffprobe_bin = opts.ffprobe_bin or find_binary("ffprobe")
    local res = run_argv_cmd(canonical_root, {
        ffprobe_bin,
        "-v", "error",
        "-print_format", "json",
        "-show_format",
        "-show_streams",
        abs_path,
    }, opts, deadline)
    if res.cancelled then return nil, nil, true end
    if res.timed_out then return nil, "视频元信息读取超时", false end
    if res.exit_code ~= 0 then
        local detail = (res.stderr or ""):match("^%s*(.-)%s*$") or ""
        if #detail > 200 then detail = detail:sub(1, 200) end
        return nil, "无法解析视频元信息" .. (detail ~= "" and (": " .. detail) or ""), false
    end
    local ok_dec, parsed = pcall(json.decode, res.stdout)
    if not ok_dec or type(parsed) ~= "table" then
        return nil, "ffprobe 返回数据无效", false
    end
    local video_stream, has_audio = nil, false
    if type(parsed.streams) == "table" then
        for _, s in ipairs(parsed.streams) do
            if type(s) == "table" then
                if s.codec_type == "video" and not video_stream then
                    video_stream = s
                elseif s.codec_type == "audio" then
                    has_audio = true
                end
            end
        end
    end
    if not video_stream then
        return nil, "文件不包含有效视频轨", false
    end
    local duration = round_num(parsed.format and parsed.format.duration, 3)
        or round_num(video_stream.duration, 3)
        or 0
    if duration < 0 then duration = 0 end
    local width = math.tointeger(video_stream.width) or 0
    local height = math.tointeger(video_stream.height) or 0
    local fps = parse_fraction(video_stream.avg_frame_rate)
        or parse_fraction(video_stream.r_frame_rate)
    return {
        duration_seconds = duration,
        width = width,
        height = height,
        fps = fps,
        has_audio = has_audio,
        codec = type(video_stream.codec_name) == "string" and video_stream.codec_name or "unknown",
    }, nil, false
end

---执行视频元信息探测或抽帧落盘。
---@param root string
---@param task table
---@param opts { launcher: string, sandbox?: string, watch_stdin?: boolean, ffprobe_bin?: string, ffmpeg_bin?: string }
---@return table
function VideoSlice.run(root, task, opts)
    local params, param_err = MediaVideo.validate_slice_args(task)
    if not params then
        return { ok = false, error = param_err }
    end

    local ok_res, abs_path, rel_path = pcall(resolve_workspace_file, root, params.path)
    if not ok_res then
        return { ok = false, error = tostring(abs_path) }
    end
    local canonical_root = assert(fs.realpath(root), "项目工作目录不可用")

    -- 通过 O_NOFOLLOW 内核级描述符校验普通文件、体积上限与真实视频魔数（拒绝伪造扩展名与符号链接）。
    local size_bytes, mime_type
    do
        local reader <close>, _, fs_code = fs.open_read(canonical_root, rel_path)
        if not reader then
            if fs_code == "ENOENT" then
                return { ok = false, error = "视频文件不存在: " .. rel_path }
            end
            return { ok = false, error = "视频文件不可读取或包含符号链接: " .. rel_path }
        end
        size_bytes = reader:size()
        if size_bytes <= 0 then
            return { ok = false, error = "视频文件为空" }
        end
        if size_bytes > MediaVideo.MAX_VIDEO_BYTES then
            return { ok = false, error = "视频文件超过 50 MiB 上限" }
        end
        local head, read_err = reader:read(MediaVideo.SNIFF_HEAD_BYTES)
        if read_err or not head then
            return { ok = false, error = "读取视频文件头失败" }
        end
        local detected_mime, kind = MediaVideo.sniff_head(head)
        if kind ~= "video" then
            return { ok = false, error = "文件不是受支持的视频格式（仅支持 MP4、WebM、MOV）" }
        end
        mime_type = detected_mime
    end

    local timeout_ms = math.min(
        MediaVideo.TIMEOUT_MS,
        math.max(1000, tonumber(task.timeout_ms) or MediaVideo.TIMEOUT_MS)
    )
    local deadline = stream.now() + timeout_ms / 1000

    local meta, probe_err, probe_cancelled = probe_video(canonical_root, abs_path, opts, deadline)
    if probe_cancelled then
        return { _cancelled = true }
    end
    if not meta then
        return { ok = false, error = probe_err or "无法读取视频元信息" }
    end

    if params.action == "metadata" then
        return {
            ok = true,
            action = "metadata",
            path = rel_path,
            mime_type = mime_type,
            size_bytes = size_bytes,
            duration_seconds = meta.duration_seconds,
            width = meta.width,
            height = meta.height,
            fps = meta.fps,
            has_audio = meta.has_audio,
            codec = meta.codec,
        }
    end

    local duration = meta.duration_seconds
    local range_start = params.start_seconds or 0
    if duration > 0 and range_start >= duration then
        return {
            ok = false,
            error = string.format("start_seconds (%.2f) 超出视频总时长 (%.2f 秒)", range_start, duration),
        }
    end
    local range_end = params.end_seconds
    if range_end == nil then
        range_end = duration
    elseif duration > 0 and range_end > duration then
        range_end = duration
    end
    if range_end < range_start then
        return { ok = false, error = "视频抽取时间段无效" }
    end

    local span = math.max(0, range_end - range_start)
    local max_frames = params.max_frames or MediaVideo.DEFAULT_FRAMES
    local effective_fps
    if params.fps ~= nil then
        effective_fps = params.fps
    elseif span > 0.05 then
        -- 未显式指定 fps 时在 [range_start, range_end] 均匀抽取最多 max_frames 帧。
        effective_fps = math.min(MediaVideo.MAX_FPS, math.max(0.05, max_frames / span))
    else
        effective_fps = 1
    end

    local token = random_hex16()
    local tmp_dir = "/tmp/skynet-video-" .. token
    local ok_mk, mk_err = lfs.mkdir(tmp_dir)
    if not ok_mk then
        return { ok = false, error = "无法创建视频抽帧临时目录: " .. tostring(mk_err) }
    end

    local function run_ffmpeg_extract(jpeg_q)
        local ffmpeg_bin = opts.ffmpeg_bin or find_binary("ffmpeg")
        local vf = string.format(
            "fps=%.6f,scale=w='min(%d,iw)':h='min(%d,ih)':force_original_aspect_ratio=decrease,showinfo",
            effective_fps, MediaVideo.MAX_FRAME_EDGE, MediaVideo.MAX_FRAME_EDGE
        )
        local argv = {
            ffmpeg_bin,
            "-nostdin",
            "-hide_banner",
            "-loglevel", "info",
            "-ss", string.format("%.3f", range_start),
            "-i", abs_path,
        }
        if span > 0 then
            argv[#argv + 1] = "-t"
            argv[#argv + 1] = string.format("%.3f", span + 0.05)
        end
        argv[#argv + 1] = "-an"
        argv[#argv + 1] = "-sn"
        argv[#argv + 1] = "-dn"
        argv[#argv + 1] = "-vf"
        argv[#argv + 1] = vf
        argv[#argv + 1] = "-frames:v"
        argv[#argv + 1] = tostring(max_frames)
        argv[#argv + 1] = "-q:v"
        argv[#argv + 1] = tostring(jpeg_q)
        argv[#argv + 1] = "-f"
        argv[#argv + 1] = "image2"
        argv[#argv + 1] = tmp_dir .. "/frame-%02d.jpg"
        return run_argv_cmd(canonical_root, argv, opts, deadline)
    end

    local ok_run, result_or_err = pcall(function()
        -- 默认 JPEG 质量约 0.8（ffmpeg mjpeg q=5）。
        local ff_res = run_ffmpeg_extract(5)
        if ff_res.cancelled then
            return { _cancelled = true }
        end
        if ff_res.timed_out then
            return { ok = false, error = "视频抽帧超时（超过 20 秒上限）" }
        end
        if ff_res.exit_code ~= 0 then
            return { ok = false, error = "视频抽帧失败（ffmpeg 退出码 " .. tostring(ff_res.exit_code) .. "）" }
        end

        local pts_times = parse_showinfo_pts(ff_res.stderr)
        local generated = {}
        for idx = 1, max_frames do
            local frame_file = string.format("%s/frame-%02d.jpg", tmp_dir, idx)
            if lfs.attributes(frame_file, "mode") ~= "file" then
                break
            end
            local bytes = read_all_file(frame_file)
            if bytes and #bytes >= 4 and bytes:sub(1, 3) == "\255\216\255" then
                local pts = pts_times[idx]
                local ts
                if pts ~= nil then
                    ts = round_num(range_start + pts, 2) or range_start
                else
                    ts = round_num(range_start + (idx - 1) / effective_fps, 2) or range_start
                end
                if duration > 0 and ts > duration then ts = round_num(duration, 2) or duration end
                generated[#generated + 1] = {
                    index = idx,
                    timestamp_seconds = ts,
                    bytes = bytes,
                }
            end
        end

        -- 若片段极短或 seek 边界导致滤镜未输出任何帧，退回抽取起始点单帧。
        if #generated == 0 then
            local ffmpeg_bin = opts.ffmpeg_bin or find_binary("ffmpeg")
            local fallback_file = tmp_dir .. "/frame-01.jpg"
            local fallback_res = run_argv_cmd(canonical_root, {
                ffmpeg_bin,
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-ss", string.format("%.3f", range_start),
                "-i", abs_path,
                "-an", "-sn", "-dn",
                "-vf", string.format(
                "scale=w='min(%d,iw)':h='min(%d,ih)':force_original_aspect_ratio=decrease",
                MediaVideo.MAX_FRAME_EDGE, MediaVideo.MAX_FRAME_EDGE
            ),
                "-frames:v", "1",
                "-q:v", "5",
                "-f", "image2",
                fallback_file,
            }, opts, deadline)
            if fallback_res.cancelled then return { _cancelled = true } end
            if fallback_res.timed_out then return { ok = false, error = "视频抽帧超时（超过 20 秒上限）" } end
            local bytes = read_all_file(fallback_file)
            if bytes and #bytes >= 4 and bytes:sub(1, 3) == "\255\216\255" then
                generated[1] = {
                    index = 1,
                    timestamp_seconds = round_num(range_start, 2) or range_start,
                    bytes = bytes,
                }
            end
        end

        if #generated == 0 then
            return { ok = false, error = "在指定时间范围内未能提取到任何有效画面帧" }
        end

        local ok_dir, _, dir_code = fs.mkdir_in_root(canonical_root, "", ATTACHMENTS_DIR, { exist_ok = true })
        if not ok_dir then
            return { ok = false, error = "无法创建附件目录: " .. tostring(dir_code) }
        end

        local frames = {}
        local image_paths = {}
        local total_bytes = 0
        local truncated = false
        for _, item in ipairs(generated) do
            local size = #item.bytes
            if size > MediaVideo.MAX_SINGLE_FRAME_BYTES
                or total_bytes + size > MediaVideo.MAX_TOTAL_FRAME_BYTES then
                truncated = true
                break
            end
            local slug = format_ts_slug(item.timestamp_seconds)
            local target_name = string.format("video-%s-%02d_t%ss.jpg", token, item.index, slug)
            -- 先在同文件系统 .skynet-attachments/ 内原子写临时文件，再经 O_NOFOLLOW commit_file(create_only) 提交，避免跨挂载点 EXDEV。
            local stage_path = string.format("%s/%s/.video-stage-%s-%02d.tmp",
                canonical_root, ATTACHMENTS_DIR, token, item.index)
            local ok_write, write_err = fs.atomic_write(stage_path, item.bytes, true)
            if not ok_write then
                pcall(os.remove, stage_path)
                return { ok = false, error = "写入视频关键帧临时文件失败: " .. tostring(write_err) }
            end
            local ok_commit, _, fs_code = fs.commit_file(
                stage_path, canonical_root, ATTACHMENTS_DIR, target_name, { create_only = true }
            )
            if not ok_commit then
                pcall(os.remove, stage_path)
                return { ok = false, error = "提交视频关键帧失败: " .. tostring(fs_code) }
            end
            local rel_frame = ATTACHMENTS_DIR .. "/" .. target_name
            local w, h = parse_jpeg_dimensions(item.bytes)
            total_bytes = total_bytes + size
            frames[#frames + 1] = {
                index = item.index,
                timestamp_seconds = item.timestamp_seconds,
                path = rel_frame,
                width = w,
                height = h,
                size_bytes = size,
            }
            image_paths[#image_paths + 1] = rel_frame
        end

        if #frames == 0 then
            return { ok = false, error = "提取的关键帧超过总字节上限（3 MiB）" }
        end

        return {
            ok = true,
            action = "frames",
            path = rel_path,
            mime_type = mime_type,
            size_bytes = size_bytes,
            duration_seconds = meta.duration_seconds,
            width = meta.width,
            height = meta.height,
            fps = meta.fps,
            has_audio = meta.has_audio,
            codec = meta.codec,
            range = {
                start_seconds = round_num(range_start, 2) or range_start,
                end_seconds = round_num(range_end, 2) or range_end,
            },
            frame_count = #frames,
            total_frame_bytes = total_bytes,
            truncated = truncated,
            frames = json_array(frames),
            image_paths = json_array(image_paths),
        }
    end)

    rm_rf(tmp_dir)
    if not ok_run then
        return { ok = false, error = tostring(result_or_err) }
    end
    return result_or_err
end

return VideoSlice
