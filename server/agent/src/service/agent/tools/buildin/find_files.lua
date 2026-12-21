local FindFiles = {}

FindFiles.supports_parallel = true

FindFiles.spec = {
    type = "function",
    name = "find_files",
    description =
        "基于 ripgrep（rg --files）在当前项目工作区或只读平台参考目录（/opt/skynet、/usr/local/share/skynet-testkit）内快速查找文件，免权限审查且支持并发调用。"
        ..
        "搜索只读参考目录时返回绝对路径，可直接传给 read_file；搜索 /opt/skynet 时请通过 path 指定具体子目录（如 /opt/skynet/common、/opt/skynet/client/packages），避免扫描 node_modules。"
        .. "自动跳过 .git 与 .gitignore 忽略项，默认最多返回 100 条（上限 500 条）。"
        .. "glob 仅匹配文件名（自动忽略开头的 **/，可用 ! 开头排除，指定目录请用 path，排除目录请写 !目录名），且始终遵守 .git 与 .gitignore 忽略规则。"
        .. "若结果中 partial 为 true，表示遍历时跳过了部分无法读取的目录或文件，其余可读结果已返回。",
    parameters = {
        type = "object",
        properties = {
            path = { type = "string" },
            glob = { type = "string" },
            max_results = { type = "integer" },
        },
        additionalProperties = false,
    },
}

function FindFiles.prepare(action)
    local args = action.args
    if args.path ~= nil then
        assert(args.path:match("%S") and #args.path <= 4096, "查找目录路径无效")
    end
    if args.glob ~= nil then
        assert(args.glob:match("%S") and #args.glob <= 1024 and not args.glob:find("\\", 1, true), "glob 过滤模式无效")
        local pat = args.glob:sub(1, 1) == "!" and args.glob:sub(2) or args.glob
        while pat:sub(1, 3) == "**/" do pat = pat:sub(4) end
        assert(pat ~= "" and pat:sub(1, 1) ~= "!", "glob 过滤模式无效")
        assert(not pat:find("/", 1, true), "glob 仅支持匹配文件名，目录请用 path，排除目录请写 !目录名")
        if args.glob:sub(1, 1) ~= "!" then
            assert(not pat:find(":", 1, true), "glob 过滤模式不能包含冒号")
        end
    end
    if args.max_results ~= nil then
        assert(args.max_results >= 1 and args.max_results <= 500, "max_results 必须为 1 到 500 的整数")
    end
    action.cwd = action.workspace
    action.needs_permission = false
end

function FindFiles.execute(action, runtime, run, record)
    local args = action.args
    local result = runtime:read_only_tool({
        kind = "find_files",
        path = args.path,
        glob = args.glob,
        max_results = args.max_results,
    }, run, record)
    if run.cancelled then
        record.status = "cancelled"
        return result
    end
    record.output = type(result.files) == "table" and table.concat(result.files, "\n") or ""
    record.truncated = result.truncated == true
    record.error = result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return FindFiles
