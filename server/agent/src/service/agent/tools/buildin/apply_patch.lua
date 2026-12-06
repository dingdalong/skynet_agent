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
            reason = { type = "string" },
        },
        required = { "patch" },
        additionalProperties = false
    }
}

local function has_destructive_operation(text)
    if type(text) ~= "string" then return false end
    local padded = "\n" .. text
    return padded:find("\n%*%*%* Delete File: ") ~= nil
        or padded:find("\n%*%*%* Move to: ") ~= nil
end

local function touches_git_metadata(paths)
    if type(paths) ~= "table" then return false end
    for _, path in ipairs(paths) do
        if type(path) == "string" then
            if path == ".git" or path:sub(1, 5) == ".git/"
                or path:find("/.git/", 1, true) ~= nil
                or path:sub(-5) == "/.git"
            then
                return true
            end
        end
    end
    return false
end

function Patch.prepare(action, runtime, run)
    action.paths = runtime:project_result({ kind = "prepare_patch", patch = action.args.patch }, run).changed_files
    action.needs_permission = has_destructive_operation(action.args.patch) or touches_git_metadata(action.paths)
end

function Patch.execute(action, runtime, run, record)
    local result = runtime:project_result({ kind = "patch", patch = action.args.patch }, run)
    record.changed_files, record.error = result.changed_files or {}, result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return Patch
