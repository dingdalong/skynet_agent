local MediaImage = require("agent.media_image")

local ReadFile = {}

ReadFile.supports_parallel = true

ReadFile.spec = {
    type = "function",
    name = "read_file",
    description =
        "读取当前项目工作区及只读平台参考目录（/opt/skynet、/usr/local/share/skynet-testkit）内的普通文本文件（按行返回行号），"
        .. "或直接读取当前项目工作区内的常见光栅图片/设计稿（PNG、JPEG、WebP、GIF，单张不超过 2 MiB，免权限审查且支持并发调用）。"
        .. "工作区内自动拒绝符号链接，只读参考目录解析至目录内真实文件；普通文本默认返回 250 行（单次最多 500 行或 32 KiB），拒绝其他二进制文件。",
    parameters = {
        type = "object",
        properties = {
            path = { type = "string" },
            start_line = { type = "integer" },
            end_line = { type = "integer" },
        },
        required = { "path" },
        additionalProperties = false,
    },
}

function ReadFile.prepare(action)
    local args = action.args
    assert(args.path:match("%S") and #args.path <= 4096, "文件路径无效")
    local start_line = args.start_line == nil and 1 or args.start_line
    assert(start_line >= 1, "start_line 必须大于等于 1")
    if args.end_line ~= nil then
        assert(args.end_line >= start_line, "end_line 必须大于等于 start_line")
    end
    action.cwd = action.workspace
    action.needs_permission = false
end

function ReadFile.execute(action, runtime, run, record)
    local args = action.args
    local result = runtime:read_only_tool({
        kind = "read_file",
        path = args.path,
        start_line = args.start_line,
        end_line = args.end_line,
    }, run, record)
    if run.cancelled then
        record.status = "cancelled"
        return result
    end
    if result.ok and result.kind == "image" then
        local project_root = runtime.project_root or (runtime.root ~= "/workspace" and runtime.root or nil)
        local source_path = type(result.source_path) == "string" and result.source_path or result.path
        local snap, snap_err = MediaImage.snapshot_workspace_image(
            project_root,
            runtime.config and runtime.config.workspace_root or nil,
            source_path,
            "read"
        )
        if not snap then
            local failed = { ok = false, error = "无法读取或保存图片副本: " .. tostring(snap_err or "未知错误") }
            record.output = ""
            record.error = failed.error
            record.status = "failed"
            return failed
        end
        local dims = (snap.width and snap.height)
            and string.format("%dx%d, ", snap.width, snap.height) or ""
        record.image_paths = { snap.path }
        record.output = string.format("图片已读取: %s (%s, %s%d B)",
            snap.source_path, snap.mime_type, dims, snap.size_bytes)
        record.truncated = false
        record.error = nil
        record.status = "completed"
        return {
            ok = true,
            kind = "image",
            source_path = snap.source_path,
            path = snap.path,
            image_paths = { snap.path },
            mime_type = snap.mime_type,
            size_bytes = snap.size_bytes,
            width = snap.width,
            height = snap.height,
        }
    end
    record.output = type(result.content) == "string" and result.content or ""
    record.truncated = result.truncated == true
    record.error = result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return ReadFile
