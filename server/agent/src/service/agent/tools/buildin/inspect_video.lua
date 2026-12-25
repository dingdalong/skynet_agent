local MediaImage = require("agent.media_image")
local MediaVideo = require("agent.media_video")

local InspectVideo = {}

InspectVideo.supports_parallel = true

InspectVideo.spec = {
    type = "function",
    name = "inspect_video",
    description =
        "查看当前项目工作区内的视频文件（支持 MP4、WebM、MOV，单文件不超过 50 MiB，免权限审查且支持并发调用）。"
        .. "建议先用 action=\"metadata\" 获取时长、分辨率、帧率与音轨信息，"
        .. "再用 action=\"frames\" 按 start_seconds/end_seconds/fps/max_frames 抽取关键帧（单次最多 8 帧、长边 ≤ 1024px、总字节 ≤ 3 MiB、超时 20 秒），"
        .. "系统会将抽取的 JPEG 关键帧以不可变副本交给识图模型与前端预览。工作区内自动拒绝符号链接与伪造扩展名文件。",
    parameters = {
        type = "object",
        properties = {
            path = {
                type = "string",
                description = "视频文件相对路径或 /workspace/... 路径",
            },
            action = {
                type = "string",
                enum = { "metadata", "frames" },
                description = "metadata 仅查视频元信息；frames 按指定时段抽取关键帧。未传时若带时间/帧数参数则默认 frames，否则默认 metadata。",
            },
            start_seconds = {
                type = "number",
                description = "抽帧起始时间（秒，>= 0，默认 0）",
            },
            end_seconds = {
                type = "number",
                description = "抽帧结束时间（秒，须严格大于 start_seconds，默认至视频结尾）",
            },
            fps = {
                type = "number",
                description = "抽帧采样率（0 < fps <= 5）；不传时在指定区间内均匀抽取 max_frames 帧",
            },
            max_frames = {
                type = "integer",
                description = "单次最多抽取的关键帧数（1–8，默认 4）",
            },
        },
        required = { "path" },
        additionalProperties = false,
    },
}

function InspectVideo.prepare(action)
    local normalized, err = MediaVideo.validate_slice_args(action.args)
    assert(normalized, err)
    action.video_params = normalized
    action.cwd = action.workspace
    action.needs_permission = false
end

---@param result table
---@return string
local function format_summary(result)
    local dims = (result.width and result.width > 0 and result.height and result.height > 0)
        and string.format("%dx%d", result.width, result.height) or "未知分辨率"
    local duration = type(result.duration_seconds) == "number"
        and string.format("%.2fs", result.duration_seconds) or "未知时长"
    local fps = type(result.fps) == "number" and string.format(", %.2f fps", result.fps) or ""
    local audio = result.has_audio and "含音轨" or "无音轨"
    local codec = type(result.codec) == "string" and result.codec ~= "" and (", " .. result.codec) or ""
    local header = string.format("视频信息: %s (%s, %s%s, %s%s)",
        tostring(result.path or ""), duration, dims, fps, audio, codec)
    if result.action ~= "frames" then
        return header
    end
    local lines = { header }
    if type(result.range) == "table" then
        lines[#lines + 1] = string.format("抽帧区间: %.2fs–%.2fs，共 %d 帧（%d B）%s",
            tonumber(result.range.start_seconds) or 0,
            tonumber(result.range.end_seconds) or 0,
            tonumber(result.frame_count) or (type(result.frames) == "table" and #result.frames or 0),
            tonumber(result.total_frame_bytes) or 0,
            result.truncated and "（已按 3 MiB 总预算截断）" or "")
    end
    if type(result.frames) == "table" then
        for _, frame in ipairs(result.frames) do
            if type(frame) == "table" then
                lines[#lines + 1] = string.format("- #%d @ %.2fs → %s (%dx%d, %d B)",
                    tonumber(frame.index) or 0,
                    tonumber(frame.timestamp_seconds) or 0,
                    tostring(frame.path or ""),
                    tonumber(frame.width) or 0,
                    tonumber(frame.height) or 0,
                    tonumber(frame.size_bytes) or 0)
            end
        end
    end
    return table.concat(lines, "\n")
end

function InspectVideo.execute(action, runtime, run, record)
    local params = action.video_params or assert(MediaVideo.validate_slice_args(action.args))
    local result = runtime:video_slice({
        kind = "video_slice",
        path = params.path,
        action = params.action,
        start_seconds = params.start_seconds,
        end_seconds = params.end_seconds,
        fps = params.fps,
        max_frames = params.max_frames,
        timeout_ms = MediaVideo.TIMEOUT_MS,
    }, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return result
    end
    if type(result) ~= "table" or result.ok == false then
        local err_msg = type(result) == "table" and result.error or "视频查看失败"
        record.output = ""
        record.error = err_msg
        record.status = "failed"
        return { ok = false, error = err_msg }
    end

    if result.action == "frames" then
        local raw_paths = type(result.image_paths) == "table" and result.image_paths or {}
        local valid_paths = {}
        local normalized = MediaImage.normalize_image_paths(raw_paths) or {}
        for _, rel_path in ipairs(normalized) do
            if MediaImage.is_immutable_snapshot_path(rel_path) then
                valid_paths[#valid_paths + 1] = rel_path
            end
        end
        if #valid_paths == 0 then
            local err_msg = "视频抽帧未返回有效的不可变帧文件"
            record.output = ""
            record.error = err_msg
            record.status = "failed"
            return { ok = false, error = err_msg }
        end
        result.image_paths = valid_paths
        record.image_paths = valid_paths
    end

    record.output = format_summary(result)
    record.truncated = result.truncated == true
    record.error = nil
    record.status = "completed"
    return result
end

return InspectVideo
