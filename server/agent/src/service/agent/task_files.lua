local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local Workspace = require("agent.workspace")
local crypto = require("helper.crypto")
local cjson_mod = require("cjson")

-- 使用独立实例开启空数组元表保真，防止 reasoning.summary=[] 往返落盘后退化为 {}。
local strict_json = cjson_mod.new()
strict_json.decode_array_with_array_mt(true)

local TASKS_DIR = ".skynet-tasks"
local GITIGNORE_NAME = ".gitignore"
local GITIGNORE_CONTENT = "*\n"
local CONTEXTS_DIR = "session-contexts"
local MAX_REPORT_BYTES = 256 * 1024
local MAX_LOG_BYTES = 2 * 1024 * 1024
local MAX_CONTEXT_BYTES = 4 * 1024 * 1024
local MAX_CLEANUP_DEPTH = 16
local MAX_CLEANUP_PAGES = 100
local REPORT_TRUNCATION_SUFFIX = "\n\n[报告已达 256 KiB 上限，后续内容已截断]\n"

---@class agent.TaskCloneItem
---@field task_id string
---@field kind "subagent"|"command"
---@field max_turn integer?

local TaskFiles = {
    TASKS_DIR = TASKS_DIR,
    GITIGNORE_CONTENT = GITIGNORE_CONTENT,
    MAX_REPORT_BYTES = MAX_REPORT_BYTES,
    MAX_LOG_BYTES = MAX_LOG_BYTES,
    MAX_CONTEXT_BYTES = MAX_CONTEXT_BYTES,
}

---@param task_id any
---@return boolean
function TaskFiles.valid_task_id(task_id)
    return type(task_id) == "string"
        and #task_id >= 1
        and #task_id <= 64
        and task_id:match("^[a-z0-9][a-z0-9_-]*$") ~= nil
end

---@param session_id any
---@return boolean
function TaskFiles.valid_session_id(session_id)
    return type(session_id) == "string"
        and #session_id >= 1
        and #session_id <= 128
        and session_id:match("^[a-zA-Z0-9][a-zA-Z0-9_-]*$") ~= nil
end

---@param turn any
---@return boolean
function TaskFiles.valid_turn(turn)
    return math.type(turn) == "integer" and turn >= 1 and turn <= 10000
end

---@param session_id string
---@return string
function TaskFiles.session_rel_dir(session_id)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    return TASKS_DIR .. "/" .. session_id
end

---@param session_id string
---@param task_id string
---@param turn integer
---@return string
function TaskFiles.report_rel_path(session_id, task_id, turn)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    assert(TaskFiles.valid_turn(turn), "无效的任务轮次")
    return TASKS_DIR .. "/" .. session_id .. "/" .. task_id .. "-t" .. tostring(turn) .. ".md"
end

---@param session_id string
---@param task_id string
---@return string
function TaskFiles.log_rel_path(session_id, task_id)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    return TASKS_DIR .. "/" .. session_id .. "/" .. task_id .. ".log"
end

---@param workspace_root string
---@param user_id string
---@return string
local function user_contexts_root(workspace_root, user_id)
    assert(type(workspace_root) == "string" and workspace_root ~= "", "缺少工作区根目录")
    assert(type(user_id) == "string" and user_id ~= "", "缺少账号身份")
    local encoded = user_id:gsub(".", function(byte) return string.format("%02x", byte:byte()) end)
    local root = Workspace.resolve(workspace_root)
    local user_dir = root .. "/" .. encoded
    local user_mode = lfs.symlinkattributes(user_dir, "mode")
    assert(user_mode == nil or user_mode == "directory", "账号工作区根目录不可用")
    local ctx_root = user_dir .. "/" .. CONTEXTS_DIR
    local ctx_mode = lfs.symlinkattributes(ctx_root, "mode")
    assert(ctx_mode == nil or ctx_mode == "directory", "上下文快照目录不可用")
    return ctx_root
end

---@param workspace_root string
---@param user_id string
---@param session_id string
---@return string
function TaskFiles.context_dir(workspace_root, user_id, session_id)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    local dir = user_contexts_root(workspace_root, user_id) .. "/" .. session_id
    local mode = lfs.symlinkattributes(dir, "mode")
    assert(mode == nil or mode == "directory", "会话上下文快照目录不可用")
    return dir
end

---@param workspace_root string
---@param user_id string
---@param session_id string
---@param task_id string
---@param turn integer
---@return string
function TaskFiles.context_path(workspace_root, user_id, session_id, task_id, turn)
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    assert(TaskFiles.valid_turn(turn), "无效的任务轮次")
    return TaskFiles.context_dir(workspace_root, user_id, session_id)
        .. "/" .. task_id .. "-t" .. tostring(turn) .. ".json"
end

---按 UTF-8 字符边界安全截断字节数，不切坏多字节字符。
---@param text string
---@param max_bytes integer
---@return string
local function truncate_utf8_bytes(text, max_bytes)
    if #text <= max_bytes then return text end
    local cut = max_bytes
    while cut > 0 do
        local b = text:byte(cut)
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
    return text:sub(1, cut)
end

---@param project_root string
---@param workspace_root string?
---@return string
local function resolve_tmp_dir(project_root, workspace_root)
    local resolved_proj = assert(filesystem.realpath(project_root), "项目目录不可用")
    if type(workspace_root) == "string" and workspace_root ~= "" then
        local ok_ws, resolved_ws = pcall(Workspace.resolve, workspace_root)
        if ok_ws and Workspace.inside(resolved_proj, resolved_ws) then
            local dir = Workspace.tmp_dir(resolved_ws)
            Workspace.mkdir(dir)
            return dir
        end
    end
    local parent = resolved_proj:match("^(.*)/[^/]+$")
    assert(parent and parent ~= "", "无法解析临时目录")
    return parent
end

---@param project_root string
---@param rel_dir string
---@param filename string
---@param bytes string
---@param workspace_root string?
---@param create_only boolean?
local function commit_bytes_in_root(project_root, rel_dir, filename, bytes, workspace_root, create_only)
    local tmp_dir = resolve_tmp_dir(project_root, workspace_root)
    local tmp_path = string.format("%s/.skynet-task-%s.tmp", tmp_dir, crypto.random_hex(16))
    local cleanup <close> = setmetatable({ path = nil }, {
        __close = function(self)
            if self.path then
                pcall(os.remove, self.path)
            end
        end,
    })
    filesystem.atomic_write(tmp_path, bytes, true)
    cleanup.path = tmp_path
    local ok_commit, commit_err, commit_code = filesystem.commit_file(
        tmp_path,
        project_root,
        rel_dir,
        filename,
        { create_only = create_only == true }
    )
    if not ok_commit then
        if create_only and commit_code == "EEXIST" then
            return false, "EEXIST"
        end
        error("写入任务文件失败: " .. tostring(commit_err or commit_code), 0)
    end
    cleanup.path = nil
    return true, nil
end

---按需创建 `.skynet-tasks/`、`.skynet-tasks/.gitignore`（`*`）与 `.skynet-tasks/<session_id>/`。
---全程基于 O_NOFOLLOW 锚定，任何一级被替换为符号链接立即拒绝。
---@param project_root string
---@param session_id string
---@param workspace_root string?
---@return string
function TaskFiles.ensure_session_dir(project_root, session_id, workspace_root)
    assert(type(project_root) == "string" and project_root ~= "", "缺少项目根目录")
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    local ok_root, root_err, root_code = filesystem.mkdir_in_root(project_root, "", TASKS_DIR, { exist_ok = true })
    assert(ok_root, "创建任务根目录失败: " .. tostring(root_err or root_code))

    local reader, read_err, read_code = filesystem.open_read(project_root, TASKS_DIR .. "/" .. GITIGNORE_NAME)
    if reader then
        reader:close()
    elseif read_code == "ENOENT" then
        commit_bytes_in_root(project_root, TASKS_DIR, GITIGNORE_NAME, GITIGNORE_CONTENT, workspace_root, true)
    else
        error("校验任务目录 .gitignore 失败: " .. tostring(read_err or read_code), 0)
    end

    local ok_sid, sid_err, sid_code = filesystem.mkdir_in_root(project_root, TASKS_DIR, session_id, { exist_ok = true })
    assert(ok_sid, "创建会话任务目录失败: " .. tostring(sid_err or sid_code))
    return TASKS_DIR .. "/" .. session_id
end

---原子写入子智能体按轮不可变报告（硬上限 256 KiB，严格对齐在线预览上限）。
---@param project_root string
---@param session_id string
---@param task_id string
---@param turn integer
---@param content string
---@param workspace_root string?
---@return string rel_path
---@return boolean truncated
---@return integer written_bytes
function TaskFiles.write_report(project_root, session_id, task_id, turn, content, workspace_root)
    assert(type(content) == "string", "任务报告正文必须是字符串")
    local rel_dir = TaskFiles.ensure_session_dir(project_root, session_id, workspace_root)
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    assert(TaskFiles.valid_turn(turn), "无效的任务轮次")

    local final_content = content
    local truncated = false
    if #final_content > MAX_REPORT_BYTES then
        truncated = true
        local budget = math.max(0, MAX_REPORT_BYTES - #REPORT_TRUNCATION_SUFFIX)
        final_content = truncate_utf8_bytes(final_content, budget) .. REPORT_TRUNCATION_SUFFIX
    end

    local filename = task_id .. "-t" .. tostring(turn) .. ".md"
    commit_bytes_in_root(project_root, rel_dir, filename, final_content, workspace_root, false)
    return rel_dir .. "/" .. filename, truncated, #final_content
end

---经 O_NOFOLLOW 描述符安全读取指定文件，最多读取 max_bytes 字节。
---@param project_root string
---@param rel_path string
---@param max_bytes integer
---@return string? bytes
---@return string? err_code
local function read_in_root(project_root, rel_path, max_bytes)
    local reader, err, code = filesystem.open_read(project_root, rel_path)
    if not reader then
        return nil, code or tostring(err)
    end
    local _close <close> = reader
    local size = reader:size()
    if size > max_bytes then
        return nil, "EFBIG"
    end
    if size == 0 then
        return "", nil
    end
    local chunks = {}
    local total = 0
    while true do
        local chunk, r_err, r_code = reader:read(math.min(262144, max_bytes - total + 1))
        if chunk == nil then
            if r_code then return nil, r_code end
            break
        end
        total = total + #chunk
        if total > max_bytes then
            return nil, "EFBIG"
        end
        chunks[#chunks + 1] = chunk
    end
    return table.concat(chunks), nil
end

---读取子智能体指定轮次报告正文（用于测试或服务端校验）。
---@param project_root string
---@param session_id string
---@param task_id string
---@param turn integer
---@return string? content
---@return string? err_code
function TaskFiles.read_report(project_root, session_id, task_id, turn)
    local rel_path = TaskFiles.report_rel_path(session_id, task_id, turn)
    return read_in_root(project_root, rel_path, MAX_REPORT_BYTES)
end

---@param messages any
---@return boolean, string?
local function validate_context_messages(messages)
    if type(messages) ~= "table" then
        return false, "上下文消息必须是数组"
    end
    for index = 1, #messages do
        local item = messages[index]
        if type(item) ~= "table" then
            return false, "上下文条目无效"
        end
        if item.source == "app" then
            return false, "禁止持久化或加载 source=app 的系统消息"
        end
    end
    return true, nil
end

---保存子智能体按轮不可变上下文快照到宿主机私有目录（容器不可见，保留空数组元表）。
---超过 4 MiB 上限时返回 false, "context_too_large"，由调用方尝试压缩或标记 resumable = false 而保持任务成功。
---@param workspace_root string
---@param user_id string
---@param session_id string
---@param task_id string
---@param turn integer
---@param messages table[]
---@return boolean ok
---@return string? path_or_reason
---@return integer? bytes
function TaskFiles.save_context(workspace_root, user_id, session_id, task_id, turn, messages)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    assert(TaskFiles.valid_turn(turn), "无效的任务轮次")
    local valid, valid_err = validate_context_messages(messages)
    assert(valid, valid_err)

    local encoded = strict_json.encode({
        schema_version = 1,
        task_id = task_id,
        turn = turn,
        messages = messages,
    })
    if #encoded > MAX_CONTEXT_BYTES then
        return false, "context_too_large", #encoded
    end

    local dir = TaskFiles.context_dir(workspace_root, user_id, session_id)
    Workspace.mkdir(dir)
    local path = dir .. "/" .. task_id .. "-t" .. tostring(turn) .. ".json"
    assert(lfs.symlinkattributes(path, "mode") ~= "link", "上下文快照路径不能为符号链接")
    filesystem.atomic_write(path, encoded, false)
    return true, path, #encoded
end

---从宿主机私有目录读取子智能体指定轮次上下文快照，保留空数组元表并拒绝 source="app"。
---@param workspace_root string
---@param user_id string
---@param session_id string
---@param task_id string
---@param turn integer
---@return table[]? messages
---@return string? err_reason
function TaskFiles.load_context(workspace_root, user_id, session_id, task_id, turn)
    assert(TaskFiles.valid_session_id(session_id), "无效的会话标识")
    assert(TaskFiles.valid_task_id(task_id), "无效的任务标识")
    assert(TaskFiles.valid_turn(turn), "无效的任务轮次")

    local path = TaskFiles.context_path(workspace_root, user_id, session_id, task_id, turn)
    local ok_read, raw = pcall(filesystem.read_file, path, MAX_CONTEXT_BYTES + 1)
    if not ok_read then
        return nil, "context_missing"
    end
    if #raw > MAX_CONTEXT_BYTES then
        return nil, "context_too_large"
    end
    local ok_dec, doc = pcall(strict_json.decode, raw)
    if not ok_dec or type(doc) ~= "table" then
        return nil, "context_corrupted"
    end
    if doc.schema_version ~= 1 or doc.task_id ~= task_id or doc.turn ~= turn then
        return nil, "context_mismatch"
    end
    local valid, valid_err = validate_context_messages(doc.messages)
    if not valid then
        return nil, valid_err or "context_invalid"
    end
    return doc.messages, nil
end

---仅通过不跟随符号链接的 list_dir_in_root + remove_in_root 安全递归删除目标子目录。
---@param root string
---@param rel_dir string
---@param depth integer
---@return boolean ok
---@return string? err
local function remove_dir_in_root_safe(root, rel_dir, depth)
    if depth > MAX_CLEANUP_DEPTH then
        return false, "目录嵌套过深: " .. rel_dir
    end
    for _ = 1, MAX_CLEANUP_PAGES do
        local listed, list_err, list_code = filesystem.list_dir_in_root(root, rel_dir, 1000)
        if not listed then
            if list_code == "ENOENT" then
                return true, nil
            end
            return false, tostring(list_err or list_code)
        end
        for _, entry in ipairs(listed.entries or {}) do
            local child_rel = rel_dir .. "/" .. entry.name
            if entry.kind == "dir" then
                local ok_sub, sub_err = remove_dir_in_root_safe(root, child_rel, depth + 1)
                if not ok_sub then return false, sub_err end
            elseif entry.kind == "file" then
                local ok_rm, rm_err, rm_code = filesystem.remove_in_root(root, child_rel)
                if not ok_rm and rm_code ~= "ENOENT" then
                    return false, tostring(rm_err or rm_code)
                end
            else
                return false, "拒绝跟随非普通条目: " .. child_rel
            end
        end
        if not listed.truncated then
            break
        end
    end
    local ok_dir, dir_err, dir_code = filesystem.remove_in_root(root, rel_dir)
    if not ok_dir and dir_code ~= "ENOENT" then
        return false, tostring(dir_err or dir_code)
    end
    return true, nil
end

---安全清理单个会话在项目工作区 `.skynet-tasks/<sid>/` 及宿主机 `session-contexts/<sid>/` 下的产物。
---全程不跟随符号链接；发生异常返回 false 与原因，由调用方记日志跳过而不阻断删会话。
---@param project_root string?
---@param workspace_root string?
---@param user_id string?
---@param session_id string
---@return boolean ok
---@return string? err
function TaskFiles.cleanup_session(project_root, workspace_root, user_id, session_id)
    if not TaskFiles.valid_session_id(session_id) then
        return false, "无效的会话标识"
    end
    local errors = {}

    if type(project_root) == "string" and project_root ~= "" then
        local ok_ws, err_ws = remove_dir_in_root_safe(project_root, TASKS_DIR .. "/" .. session_id, 1)
        if not ok_ws then
            errors[#errors + 1] = "workspace:" .. tostring(err_ws)
        end
    end

    if type(workspace_root) == "string" and workspace_root ~= ""
        and type(user_id) == "string" and user_id ~= "" then
        local ok_root, ctx_root = pcall(user_contexts_root, workspace_root, user_id)
        if not ok_root then
            errors[#errors + 1] = "context_root:" .. tostring(ctx_root)
        elseif lfs.symlinkattributes(ctx_root, "mode") == "directory" then
            local ok_ctx, err_ctx = remove_dir_in_root_safe(ctx_root, session_id, 1)
            if not ok_ctx then
                errors[#errors + 1] = "contexts:" .. tostring(err_ctx)
            end
        end
    end

    if #errors > 0 then
        return false, table.concat(errors, "; ")
    end
    return true, nil
end

---在会话分叉（fork_session）时按保留清单复制分叉点前的任务产物与宿主机上下文快照。
---若清单为空则零文件操作（不创建空的 `.skynet-tasks/<dst_sid>/`）。
---@param project_root string
---@param workspace_root string?
---@param user_id string?
---@param src_sid string
---@param dst_sid string
---@param manifest agent.TaskCloneItem[]
---@return { copied_workspace_files: integer, copied_contexts: integer }
function TaskFiles.clone_session(project_root, workspace_root, user_id, src_sid, dst_sid, manifest)
    assert(TaskFiles.valid_session_id(src_sid), "无效的源会话标识")
    assert(TaskFiles.valid_session_id(dst_sid) and dst_sid ~= src_sid, "无效的目标会话标识")
    assert(type(manifest) == "table", "分叉任务清单必须是列表")

    local stats = { copied_workspace_files = 0, copied_contexts = 0 }
    if #manifest == 0 then
        return stats
    end

    local dst_ws_ready = false
    local dst_ctx_dir = nil

    local function ensure_dst_ws()
        if not dst_ws_ready then
            TaskFiles.ensure_session_dir(project_root, dst_sid, workspace_root)
            dst_ws_ready = true
        end
    end

    local function copy_ws_file(src_rel, dst_filename, max_bytes)
        local data, code = read_in_root(project_root, src_rel, max_bytes)
        if not data then
            if code == "ENOENT" then return end
            error("复制任务产物失败 " .. src_rel .. ": " .. tostring(code), 0)
        end
        ensure_dst_ws()
        commit_bytes_in_root(project_root, TASKS_DIR .. "/" .. dst_sid, dst_filename, data, workspace_root, false)
        stats.copied_workspace_files = stats.copied_workspace_files + 1
    end

    local function copy_context_file(task_id, turn)
        if type(workspace_root) ~= "string" or workspace_root == ""
            or type(user_id) ~= "string" or user_id == "" then
            return
        end
        local src_path = TaskFiles.context_path(workspace_root, user_id, src_sid, task_id, turn)
        local ok_read, raw = pcall(filesystem.read_file, src_path, MAX_CONTEXT_BYTES + 1)
        if not ok_read or #raw > MAX_CONTEXT_BYTES then
            return
        end
        if not dst_ctx_dir then
            dst_ctx_dir = TaskFiles.context_dir(workspace_root, user_id, dst_sid)
            Workspace.mkdir(dst_ctx_dir)
        end
        local dst_path = dst_ctx_dir .. "/" .. task_id .. "-t" .. tostring(turn) .. ".json"
        assert(lfs.symlinkattributes(dst_path, "mode") ~= "link", "目标上下文快照路径不能为符号链接")
        filesystem.atomic_write(dst_path, raw, false)
        stats.copied_contexts = stats.copied_contexts + 1
    end

    for _, item in ipairs(manifest) do
        assert(type(item) == "table" and TaskFiles.valid_task_id(item.task_id), "分叉任务清单项无效")
        if item.kind == "subagent" then
            local max_turn = math.tointeger(item.max_turn) or 1
            assert(TaskFiles.valid_turn(max_turn), "分叉任务最大轮次无效")
            for turn = 1, max_turn do
                local name = item.task_id .. "-t" .. tostring(turn) .. ".md"
                copy_ws_file(TASKS_DIR .. "/" .. src_sid .. "/" .. name, name, MAX_REPORT_BYTES)
                copy_context_file(item.task_id, turn)
            end
        elseif item.kind == "command" then
            local name = item.task_id .. ".log"
            copy_ws_file(TASKS_DIR .. "/" .. src_sid .. "/" .. name, name, MAX_LOG_BYTES)
        else
            error("未知的协作任务类型: " .. tostring(item.kind), 0)
        end
    end

    return stats
end

return TaskFiles
