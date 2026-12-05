local Patch = {}

Patch.spec = {
    type = "function",
    name = "apply_patch",
    description =
        "使用 *** Begin Patch / *** End Patch 格式增删改文件，支持 *** Move to:。"
        .. "相对路径基于会话工作目录，写入限制在当前项目工作区内。",
    parameters = {
        type = "object",
        properties = {
            patch = { type = "string" },
        },
        required = { "patch" },
        additionalProperties = false
    }
}

function Patch.prepare(action, runtime, run)
    action.paths = runtime:project_result({ kind = "prepare_patch", patch = action.args.patch }, run).changed_files
end

function Patch.execute(action, runtime, run, record)
    local result = runtime:project_result({ kind = "patch", patch = action.args.patch }, run)
    record.changed_files, record.error = result.changed_files or {}, result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return Patch
