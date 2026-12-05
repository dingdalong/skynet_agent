local workspace = require("agent.workspace")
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

local function has_delete_operation(text)
    if type(text) ~= "string" then return false end
    return ("\n" .. text):find("\n%*%*%* Delete File: ") ~= nil
end

local function has_outside_path(paths, root)
    if type(paths) ~= "table" or type(root) ~= "string" or root == "" then return false end
    for _, path in ipairs(paths) do
        if type(path) == "string" and path ~= "" then
            local resolved = workspace.resolve(path, root)
            if not workspace.inside(resolved, root) then return true end
        end
    end
    return false
end

function Patch.prepare(action, runtime, run)
    action.paths = runtime:project_result({ kind = "prepare_patch", patch = action.args.patch }, run).changed_files
    action.needs_permission = has_delete_operation(action.args.patch) or has_outside_path(action.paths, action.workspace)
end

function Patch.execute(action, runtime, run, record)
    local result = runtime:project_result({ kind = "patch", patch = action.args.patch }, run)
    record.changed_files, record.error = result.changed_files or {}, result.error
    record.status = result.ok == false and "failed" or "completed"
    return result
end

return Patch
