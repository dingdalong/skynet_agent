local ReadFile = {}

ReadFile.supports_parallel = true

ReadFile.spec = {
    type = "function",
    name = "read_file",
    description =
        "按行读取当前项目工作区及只读平台参考目录（/opt/skynet、/usr/local/share/skynet-testkit）内的普通文本文件并返回行号，免权限审查且支持并发调用。"
        .. "工作区内自动拒绝符号链接，只读参考目录解析至目录内真实文件；拒绝二进制文件，默认返回 250 行（单次最多 500 行或 32 KiB）。",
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
    record.output = type(result.content) == "string" and result.content or ""
    record.truncated = result.truncated == true
    record.error = result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return ReadFile
