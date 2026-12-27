local json = require("cjson").new()
json.decode_array_with_array_mt(true)
local rpc = require("rpc")
local error_code = require("error_code")
local enum = require("enum")
local log = require("log")
local Session = require("agent.session")
local Run = require("agent.run")
local RewindFilter = require("rewind_filter")
local crypt = require("skynet.crypt")
local Store = {}

-- 两次尝试共 1.8 秒，给网关的 3 秒业务请求留出返回错误的时间。
local attempt_ticks = 90

local function database(command, collection, ...)
    local code, result = rpc.call_timeout(attempt_ticks, ".database", command, collection, ...)
    if code ~= error_code.succ then
        code, result = rpc.call_timeout(attempt_ticks, ".database", command, collection, ...)
    end
    if code ~= error_code.succ then
        error(Run.error("db_unconfirmed", "数据库操作未确认"), 0)
    end
    return result
end

function Store.model_provider()
    local doc = database("find_one", "app_settings", { _id = "model_provider" })
    assert(not doc or doc.schema_version == 2, "模型服务配置版本无效")
    return doc
end

function Store.save_model_provider(base, doc)
    doc._id, doc.schema_version = "model_provider", 2
    doc.revision = crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
    local ok, count
    if base == "" then
        ok, count = pcall(database, "insert", "app_settings", doc)
    else
        ok, count = pcall(database, "replace_one", "app_settings", { _id = doc._id, revision = base }, doc)
    end
    if ok and count == 1 then return true end
    -- 超时与重复写的结果以实际文档为准。
    local current = Store.model_provider()
    local revision = current and current.revision or ""
    if revision == doc.revision then return true end
    if revision ~= base then return false end
    error("模型服务配置写入未确认", 0)
end

local MAX_SEARCH_TEXT_BYTES = 16 * 1024

---@param raw any
---@return table?
local function normalize_forked_from(raw)
    if type(raw) ~= "table" then return nil end
    local sid = raw.session_id
    if type(sid) ~= "string" or sid == "" then return nil end
    return {
        session_id = sid,
        title = type(raw.title) == "string" and raw.title or "",
        message_id = type(raw.message_id) == "string" and raw.message_id or "",
    }
end

---@param session agent.session.AgentSession
---@param overrides table?
---@return table
local function session_meta_fields(session, overrides)
    local fields = {
        schema_version = 1,
        title = session.title,
        pinned = session.pinned == true,
        title_locked = session.title_locked == true,
        title_auto_generated = session.title_auto_generated == true,
        updated_at = session.updated_at,
        cloud_project = session.cloud_project,
        project_id = session.project_id,
        scope = session.scope or "chat",
        workflow_role = session.workflow_role,
        workflow_project_id = session.workflow_project_id,
        workflow_task_id = session.workflow_task_id,
        kernel_type = session.kernel_type or "native",
        external_session_id = session.external_session_id or "",
        model_id = session.model_id,
        reasoning_effort = session.reasoning_effort or "",
        fast_mode = session.fast_mode == true,
        context_tokens = session.context_tokens or 0,
    }
    local forked_from = normalize_forked_from(session.forked_from)
    if forked_from then
        fields.forked_from = forked_from
    end
    if overrides then
        for key, value in pairs(overrides) do
            fields[key] = value
        end
    end
    return fields
end

---@param session agent.session.AgentSession
---@param fields table
---@param opts table?
---@return boolean
function Store.update_session_meta(session, fields, opts)
    local user = session.owner.identity.user_id
    local key = { _id = user .. "/" .. session.id, user_id = user, session_id = session.id }
    local ok, count = pcall(database, "store_fields", "sessions", key, fields, opts)
    return ok and count == 1
end

---在用户串行锁外直接按时间倒序搜索会话正文历史（单次限时 RPC，不阻塞取消）。
---@param user_id string
---@param query string
---@param limit integer?
---@param scope string?
---@return table[]? hits
---@return string? err_message
function Store.search_history(user_id, query, limit, scope)
    local code, result = rpc.call_timeout(attempt_ticks * 2, ".database", "search_history", user_id, query, limit, scope)
    if code ~= error_code.succ or type(result) ~= "table" then
        return nil, "搜索会话内容超时或失败，请稍后重试"
    end
    return result, nil
end

---按严格递增 seq 分页读取指定会话的原始历史记录（供流式导出、重发与分叉复用）。
---@param user_id string
---@param session_id string
---@param after_seq integer?
---@param limit integer?
---@param max_seq integer?
---@return table[]
function Store.find_history_seq_page(user_id, session_id, after_seq, limit, max_seq)
    local seq_filter = { ["$gt"] = math.tointeger(after_seq) or 0 }
    if max_seq ~= nil and max_seq ~= math.huge then
        seq_filter["$lte"] = math.tointeger(max_seq)
    end
    local filter = {
        user_id = user_id,
        session_id = session_id,
        seq = seq_filter,
    }
    local opts = {
        sort = { seq = 1 },
        limit = math.min(math.max(math.tointeger(limit) or 64, 1), 128),
    }
    local rows = database("find", "history", filter, opts)
    return type(rows) == "table" and rows or {}
end

---读取单个会话的全部重发记账记录（走部分索引，无重发会话返回空列表）。
---@param user_id string
---@param session_id string
---@return { seq: integer, rewind_to: integer }[]
function Store.find_session_rewinds(user_id, session_id)
    local rows = database("find", "history", {
        user_id = user_id,
        session_id = session_id,
        rewind_to = { ["$exists"] = true },
    }, {
        projection = { seq = 1, rewind_to = 1, _id = 0 },
        sort = { seq = 1 },
    })
    return type(rows) == "table" and rows or {}
end

---读取单个会话当前物理最大序号（供流式导出锁定一致快照上界）。
---@param user_id string
---@param session_id string
---@return integer
function Store.find_session_max_seq(user_id, session_id)
    local rows = database("find", "history", {
        user_id = user_id,
        session_id = session_id,
    }, {
        projection = { seq = 1, _id = 0 },
        sort = { seq = -1 },
        limit = 1,
    })
    local first = type(rows) == "table" and rows[1] or nil
    return first and math.tointeger(first.seq) or 0
end

---剥离 NUL 并规范化非法 UTF-8 字节，避免远端模型异常字节触发 Skynet BSON 编码失败锁死会话。
---@param raw string
---@return string
local function sanitize_bson_text(raw)
    local clean = raw:gsub("%z", "")
    if utf8.len(clean) then
        return clean
    end
    local out = {}
    local idx, len = 1, #clean
    while idx <= len do
        local b = clean:byte(idx)
        local width = b < 128 and 1
            or (b >= 194 and b <= 223) and 2
            or (b >= 224 and b <= 239) and 3
            or (b >= 240 and b <= 244) and 4
            or 1
        local seg = clean:sub(idx, idx + width - 1)
        if #seg == width and utf8.len(seg) then
            out[#out + 1] = seg
            idx = idx + width
        else
            out[#out + 1] = "\u{FFFD}"
            idx = idx + 1
        end
    end
    return table.concat(out)
end

---@param kind string
---@param data table
---@return string?
local function extract_search_text(kind, data)
    if kind ~= "ask" and kind ~= "response" and kind ~= "steer" then
        return nil
    end
    local raw = type(data) == "table" and data.text or nil
    if type(raw) ~= "string" then
        return nil
    end
    local clean = sanitize_bson_text(raw)
    if not clean:match("%S") then
        return nil
    end
    if #clean <= MAX_SEARCH_TEXT_BYTES then
        return clean
    end
    return require("agent.tools").truncate_utf8(clean, MAX_SEARCH_TEXT_BYTES)
end

---@param session agent.session.AgentSession
---@param fields table
local function save_session_meta(session, fields)
    local user = session.owner.identity.user_id
    local key = { _id = user .. "/" .. session.id, user_id = user, session_id = session.id }
    local ok, count = pcall(database, "store_fields", "sessions", key, fields)
    if not ok or count ~= 1 then
        session.storage_failed = true
        session.recovery_notice = "数据库写入未确认，请重新同步"
        error(Run.error("db_write_unconfirmed", "数据库写入未确认"), 0)
    end
end

function Store.append(session, kind, data, doc_opts)
    if session.read_only or session.storage_failed then
        error(Run.error("session_readonly", "会话不可写"), 0)
    end
    local user = session.owner.identity.user_id
    local seq = session.sequence + 1
    local created_at = (type(data) == "table" and type(data.time) == "number" and data.time > 0)
        and math.floor(data.time) or (os.time() * 1000)
    local stored_data = data
    if kind == "result" and type(data) == "table" and type(data.result) == "table" then
        stored_data = table.copy(data)
        stored_data.result = require("agent.media_image").strip_result_for_persistence(data.result)
    end
    local doc = {
        _id = user .. "/" .. session.id .. "/" .. seq,
        user_id = user,
        session_id = session.id,
        seq = seq,
        schema_version = 1,
        scope = session.scope or "chat",
        kind = kind,
        created_at = created_at,
        payload = json.encode(stored_data),
    }
    if kind == "ask" and type(doc_opts) == "table" and doc_opts.rewind_to ~= nil then
        local rt = math.tointeger(doc_opts.rewind_to)
        assert(rt and rt == doc_opts.rewind_to and rt >= 0 and rt < seq, "无效的 rewind_to 序号")
        -- rewind_to 仅存事件文档顶层，绝不重复写入 payload 避免双源不一致。
        doc.rewind_to = rt
    end
    local search_text = extract_search_text(kind, data)
    if search_text then
        doc.search_text = search_text
    end
    session.sequence = seq
    if seq == 1 then doc.session_schema_version = 1 end
    local ok, n = pcall(database, "append_once", "history", doc)
    if not ok or n ~= 1 then
        session.storage_failed = true
        session.recovery_notice = "数据库写入未确认，请重新同步"
        error(Run.error("db_write_unconfirmed", "数据库写入未确认"), 0)
    end
    if kind == "ask" then
        save_session_meta(session, session_meta_fields(session, {
            updated_at = data.time,
            cloud_project = data.cloud_project,
            project_id = data.project_id,
            model_id = data.model_id,
            reasoning_effort = data.reasoning_effort or "",
            fast_mode = data.fast_mode == true,
        }))
        session.has_session_meta = true
    elseif kind == "model" then
        save_session_meta(session, session_meta_fields(session, {
            model_id = data.model_id,
            reasoning_effort = data.reasoning_effort or "",
            fast_mode = data.fast_mode == true,
        }))
    elseif kind == "compaction" and data.status == "completed" then
        save_session_meta(session, session_meta_fields(session, {
            context_tokens = data.after_tokens or 0,
        }))
    elseif kind == "finish" then
        save_session_meta(session, session_meta_fields(session, {
            updated_at = data.time,
            context_tokens = data.context_tokens or session.context_tokens or 0,
        }))
    end
end

local function warn(s, reason, lock)
    if s.recovery_notice ~= "当前版本无法完整读取" then s.recovery_notice = reason end
    if lock then s.read_only = true end
end

local function interrupted()
    return "工具执行中断，结果未知，可能已产生副作用。请先核查当前状态。"
end

local function settle(s, state)
    local missing = false
    for _, tool in ipairs(state.calls) do
        if not state.results[tool.id] then
            missing = true
            tool.status, tool.error = "interrupted", tool.error or interrupted()
            table.insert(s.saved_context, {
                type = "function_call_output",
                call_id = tool.id,
                output = json.encode({ error = interrupted() }),
                source = "tool",
            })
        end
    end
    if missing then
        table.insert(s.saved_context, {
            role = "developer",
            source = "environment",
            content = "工具结果未确认，继续前先核查副作用，避免重复执行。",
        })
    end
    state.calls, state.results = {}, {}
end

---外部内核并发工具全边界结算（不动 native 的 `settle()` 语义）：
---仅在 4 类边界（终态 `response`、`finish`、新 `ask`、历史末尾）将未销号的外部工具标记为 `interrupted`。
local function settle_external_tools(s, state)
    if type(state.open_external_tool_order) ~= "table" or #state.open_external_tool_order == 0 then
        return
    end
    local missing = false
    for _, call_id in ipairs(state.open_external_tool_order) do
        local tool = state.open_external_tools[call_id]
        if tool then
            missing = true
            tool.status = "interrupted"
            tool.error = tool.error or interrupted()
        end
    end
    if missing then
        table.insert(s.saved_context, {
            role = "developer",
            source = "environment",
            content = "外部内核工具结果未确认，继续前先核查副作用，避免重复执行。",
        })
    end
    state.open_external_tools = {}
    state.open_external_tool_order = {}
end

---仅在轮次切换（新 ask）或会话恢复末尾结算未终结/未通知的异步协作任务，严禁在同轮 response 中误标在途任务中断。
local function settle_tasks(s, state)
    if type(state.task_order) ~= "table" or #state.task_order == 0 then
        return
    end
    local unfinished = {}
    for _, tid in ipairs(state.task_order) do
        local task = state.tasks[tid]
        if task and not state.settled_tasks[tid] and not state.notified_tasks[tid] then
            if task.status == enum.task_status.running then
                task.status = enum.task_status.interrupted
                if task.card then
                    task.card.status = enum.task_status.interrupted
                    task.card.error = task.card.error or "服务中断，任务已停止"
                end
            end
            state.settled_tasks[tid] = true
            unfinished[#unfinished + 1] = task
        end
    end
    if #unfinished > 0 then
        local note = require("agent.scheduler").build_interruption_reminder(unfinished)
        if note then
            table.insert(s.saved_context, {
                role = "developer",
                source = "environment",
                content = note,
            })
        end
    end
    state.tasks = {}
    state.task_cards = {}
    state.task_order = {}
    state.notified_tasks = {}
    state.settled_tasks = {}
end

local function validate_attachments(list)
    if list == nil then return nil end
    assert(type(list) == "table")
    local normalized = {}
    for _, item in ipairs(list) do
        assert(type(item) == "table"
            and type(item.name) == "string"
            and type(item.mime_type) == "string"
            and (item.kind == "image" or item.kind == "video" or item.kind == "file")
            and type(item.path) == "string" and item.path ~= "")
        local size_bytes = math.tointeger(item.size_bytes) or 0
        assert(size_bytes >= 0)
        normalized[#normalized + 1] = {
            name = item.name,
            mime_type = item.mime_type,
            size_bytes = size_bytes,
            kind = item.kind,
            path = item.path,
        }
    end
    return #normalized > 0 and normalized or nil
end

local function merge_restored_citations(target, raw_list)
    if type(raw_list) ~= "table" or #raw_list == 0 then return target end
    local out = type(target) == "table" and target or {}
    local seen = {}
    for _, item in ipairs(out) do
        if type(item) == "table" and type(item.url) == "string" then
            seen[item.url] = true
        end
    end
    for _, item in ipairs(raw_list) do
        if #out >= 32 then break end
        assert(type(item) == "table" and type(item.url) == "string" and item.url ~= ""
            and (item.url:sub(1, 7) == "http://" or item.url:sub(1, 8) == "https://")
            and (item.title == nil or type(item.title) == "string"))
        if not seen[item.url] then
            seen[item.url] = true
            out[#out + 1] = {
                url = item.url,
                title = (type(item.title) == "string" and item.title ~= "") and item.title or item.url,
            }
        end
    end
    return #out > 0 and out or nil
end

local function close_question(s, state)
    if state.message and not state.has_response and not state.finished then
        table.insert(s.saved_context, {
            role = "user",
            content = state.text,
            source = "user",
            attachments = state.attachments,
        })
    end
end

local tool_fields = {
    "status", "permission_reason", "permission_allowed",
    "output", "exit_code", "truncated", "changed_files", "image_paths", "error",
    "process_id", "run_id", "working_directory", "patch_diffs", "patch_diff_omitted",
}

local function restore_tool(tool, record)
    assert(type(record) == "table" and record.id == tool.id and record.name == tool.name)
    for _, field in ipairs(tool_fields) do
        if record[field] ~= nil then
            tool[field] = record[field]
        end
    end
end

local function message_position(state, position)
    position = position or state.position + 1
    state.position = math.max(state.position, position)
    return position
end

local function reply_text(replies, start)
    table.sort(replies, function(left, right) return left.position < right.position end)
    local chunks = {}
    for index = start, #replies do chunks[#chunks + 1] = replies[index].text end
    return table.concat(chunks)
end

---@param session_id string
---@param raw_path any
---@return string
local function normalize_task_output_path(session_id, raw_path)
    if type(raw_path) ~= "string" or raw_path == "" then return "" end
    local filename = raw_path:match("^%.skynet%-tasks/[a-zA-Z0-9][a-zA-Z0-9_%-]*/([^/]+)$")
    if filename and type(session_id) == "string" and session_id ~= "" then
        return ".skynet-tasks/" .. session_id .. "/" .. filename
    end
    return raw_path
end

local function apply(s, state, kind, d)
    if kind == "ask" then
        assert(type(d.text) == "string" and type(d.run) == "string" and type(d.message) == "string")
        assert(type(d.user_message) == "string" and type(d.model_id) == "string")
        close_question(s, state)
        settle(s, state)
        settle_external_tools(s, state)
        settle_tasks(s, state)
        if type(d.kernel_type) == "string" and d.kernel_type ~= "" then
            s.kernel_type = d.kernel_type
        end
        s.model_id = d.model_id
        if type(d.reasoning_effort) == "string" then
            s.reasoning_effort = d.reasoning_effort
        end
        if d.fast_mode ~= nil then
            s.fast_mode = d.fast_mode == true
        end
        assert(d.cloud_project ~= nil, "缺少会话项目")
        assert(require("agent.workspace").valid_name(d.cloud_project))
        s.cloud_project = d.cloud_project
        s.project_id = d.project_id or s.project_id
        if d.scope == "workbench" or d.scope == "chat" then
            s.scope = d.scope
        end
        s.updated_at = math.tointeger(d.time) or 0
        local attachments = validate_attachments(d.attachments)
        -- 仅记录首条 ask 作为 sessions 元数据缺失时的兜底标题；重放历史绝不覆盖 sessions 权威标题。
        if not state.fallback_title then
            local raw_title = type(d.title) == "string" and d.title ~= "" and d.title
                or d.text:match("^[^\n]+")
                or require("agent.files_http").summarize_attachments_text(d.text, attachments)
            state.fallback_title = (type(raw_title) == "string" and raw_title ~= "") and raw_title or "会话"
        end
        if type(s.plan) == "table" and #s.plan > 0 then
            local all_finished = true
            for _, step in ipairs(s.plan) do
                if step.status ~= "done" and step.status ~= "skipped" then
                    all_finished = false
                    break
                end
            end
            if all_finished then s.plan = {} end
        end
        local user_msg = {
            id = d.user_message,
            role = 1,
            status = enum.message_status.completed,
            content = d.text,
            created_at = s.updated_at,
            attachments = attachments,
        }
        table.insert(s.messages, user_msg)
        state.user_message = user_msg
        state.message = {
            id = d.message,
            role = 2,
            status = enum.message_status.failed,
            created_at = s.updated_at,
            run_id = d.run,
            content = "",
            tool_calls = {},
            reasoning = {},
            replies = {},
            compactions = {},
            steers = {},
            tasks = {},
            error = { message = "服务中断，可发送消息继续（如有尚未执行的排队插话请重新发送）" },
        }
        table.insert(s.messages, state.message)
        state.position, state.has_response = 0, false
        state.reply_start = 1
        state.text, state.attachments, state.finished = d.text, attachments, false
    elseif kind == "model" then
        assert(type(d.model_id) == "string")
        s.model_id = d.model_id
        if type(d.reasoning_effort) == "string" then
            s.reasoning_effort = d.reasoning_effort
        end
        if d.fast_mode ~= nil then
            s.fast_mode = d.fast_mode == true
        end
    elseif kind == "rollback" then
        assert(type(d.checkpoint_id) == "string" and d.checkpoint_id ~= "")
        local restored_count = math.max(0, math.floor(tonumber(d.restored_count) or 0))
        local deleted_count = math.max(0, math.floor(tonumber(d.deleted_count) or 0))
        local backup_id = type(d.backup_checkpoint_id) == "string" and d.backup_checkpoint_id or ""
        local content
        if d.partial == true then
            content = string.format(
                "用户尝试将项目工作区代码回滚到检查点 %s，但执行中途受阻或状态校验未通过，工作区文件可能已部分变更（回滚前已自动保存备份检查点 %s）。继续操作前请重新核对当前工作区实际文件。",
                d.checkpoint_id,
                backup_id
            )
        else
            content = string.format(
                "用户已将项目工作区代码回滚到检查点 %s（还原 %d 个文件、清理 %d 个新增文件；回滚前已自动保存备份检查点 %s）。继续操作前请重新核对当前工作区实际文件。",
                d.checkpoint_id,
                restored_count,
                deleted_count,
                backup_id
            )
        end
        table.insert(s.saved_context, {
            role = "developer",
            source = "environment",
            content = content,
        })
        s.updated_at = math.tointeger(d.time) or s.updated_at
    elseif kind == "fork_tasks" then
        assert(type(d.src_session_id) == "string" and d.src_session_id ~= ""
            and type(d.content) == "string" and d.content ~= "", "无效的分叉任务迁入记录")
        table.insert(s.saved_context, {
            role = "developer",
            source = "environment",
            content = d.content,
        })
        s.updated_at = math.tointeger(d.time) or s.updated_at
    else
        local msg = assert(state.message)
        assert(d.run == msg.run_id)
        if kind == "response" then
            settle(s, state)
            settle_external_tools(s, state)
            assert(type(d.items) == "table" and type(d.calls) == "table" and type(d.text) == "string")
            assert(#d.items > 0, "缺少模型上下文")
            local calls, has_question, has_output = {}, state.has_response, false
            for _, item in ipairs(d.items) do
                assert(type(item) == "table" and (type(item.role) == "string" or type(item.type) == "string"))
                if item.role then
                    assert((item.role == "assistant" or item.role == "user" or item.role == "developer")
                        and (type(item.content) == "string" or type(item.content) == "table"))
                end
                if item.attachments ~= nil then
                    item.attachments = validate_attachments(item.attachments)
                end
                if item.role == "user" and item.content == state.text then has_question = true end
                if item.role == "assistant" or item.type == "function_call" then has_output = true end
                if item.role == "assistant" and type(item.content) == "table" then
                    for _, part in ipairs(item.content) do
                        assert(type(part) == "table" and type(part.type) == "string"
                            and (type(part.text) == "string" or type(part.refusal) == "string"))
                    end
                end
                if item.type == "function_call" then
                    assert(type(item.call_id) == "string" and not calls[item.call_id])
                    calls[item.call_id] = item
                end
                table.insert(s.saved_context, item)
            end
            local replies = msg.replies
            if d.text ~= "" and reply_text(replies, state.reply_start) ~= d.text then
                local first = replies[state.reply_start]
                for index = #replies, state.reply_start, -1 do replies[index] = nil end
                replies[state.reply_start] = {
                    position = first and first.position or message_position(state),
                    text = d.text,
                }
            end
            state.reply_start = #replies + 1
            local tool_position = #d.calls > 0 and message_position(state, d.tool_position) or nil
            for _, call in ipairs(d.calls) do
                assert(type(call.call_id) == "string" and type(call.name) == "string"
                    and type(call.arguments) == "string" and not state.seen[call.call_id])
                local item = assert(calls[call.call_id])
                assert(item.name == call.name and item.arguments == call.arguments)
                calls[call.call_id] = nil
                local tool = {
                    id = call.call_id,
                    name = call.name,
                    arguments = call.arguments,
                    status = "interrupted",
                    run_id = d.run,
                    position = tool_position,
                    error = interrupted(),
                }
                table.insert(msg.tool_calls, tool)
                table.insert(state.calls, tool)
                state.seen[call.call_id] = tool
            end
            assert(not next(calls) and has_question and has_output, "缺少模型上下文")
            if d.citations ~= nil then
                assert(type(d.citations) == "table")
                msg.citations = merge_restored_citations(msg.citations, d.citations)
            end
            msg.content = reply_text(replies, 1)
            state.has_response = true
            state.had_response = true
        elseif kind == "result" then
            local tool = assert(state.seen[d.id])
            assert(tool.run_id == d.run and not state.resolved[d.id] and type(d.result) == "table"
                and (type(d.result.ok) == "boolean" or type(d.result.output) == "string"
                    or type(d.result.exit_code) == "number")
                and (not d.result.error or type(d.result.error) == "string"))
            if d.tool then restore_tool(tool, d.tool) end
            tool.error = d.result.error
            if tool.status == "interrupted" then tool.status = d.result.ok == false and "failed" or "completed" end
            if tool.status == "running" then tool.status, tool.error = "interrupted", interrupted() end
            state.results[d.id], state.resolved[d.id] = true, true
            if tool.name == "wait_tasks" and type(d.result.events) == "table" then
                for _, ev in ipairs(d.result.events) do
                    if type(ev) == "table" and type(ev.task_id) == "string" and ev.task_id ~= ""
                        and ev.monitor_alert ~= true and ev.non_terminal ~= true then
                        local tracked = state.tasks[ev.task_id]
                        local ev_turn = math.tointeger(ev.turn)
                        if not tracked or not ev_turn or ev_turn == (tracked.turn_count or 1) then
                            state.notified_tasks[ev.task_id] = true
                        end
                    end
                end
            end
            table.insert(s.saved_context,
                require("agent.media_image").build_tool_output_item(nil, d.id, d.result, { skip_hydrate = true })
            )
        elseif kind == "compaction" then
            settle(s, state)
            assert(d.status == "completed" or d.status == "failed", "无效的压缩状态")
            local position = message_position(state, math.tointeger(d.position))
            local before_tokens = math.tointeger(d.before_tokens) or 0
            local after_tokens = math.tointeger(d.after_tokens) or 0
            assert(before_tokens >= 0 and after_tokens >= 0, "无效的压缩 token 计数")
            if d.status == "completed" then
                assert(type(d.context) == "table" and #d.context > 0, "缺少压缩后上下文")
                for _, item in ipairs(d.context) do
                    assert(type(item) == "table" and (type(item.role) == "string" or type(item.type) == "string"),
                        "压缩上下文条目无效")
                end
                s.saved_context = d.context
                s.context_tokens = after_tokens
                state.had_compaction = true
            end
            msg.compactions = msg.compactions or {}
            msg.compactions[#msg.compactions + 1] = {
                position = position,
                status = d.status,
                before_tokens = before_tokens,
                after_tokens = after_tokens,
            }
        elseif kind == "steer" then
            settle(s, state)
            assert(type(d.id) == "string" and d.id ~= "" and type(d.text) == "string" and d.text ~= "",
                "无效的插话记录")
            local position = message_position(state, math.tointeger(d.position))
            msg.steers = msg.steers or {}
            msg.steers[#msg.steers + 1] = {
                id = d.id,
                text = d.text,
                created_at = math.tointeger(d.time) or s.updated_at,
                position = position,
            }
            table.insert(s.saved_context, {
                role = "user",
                content = d.text,
                source = "user",
            })
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "task_notification" then
            settle(s, state)
            assert(type(d.event_id) == "string" and d.event_id ~= ""
                and type(d.task_id) == "string" and d.task_id ~= ""
                and type(d.content) == "string" and d.content ~= "",
                "无效的任务通知记录")
            if d.non_terminal ~= true then
                local tracked = state.tasks[d.task_id]
                local ev_turn = math.tointeger(d.turn)
                if not tracked or not ev_turn or ev_turn == (tracked.turn_count or 1) then
                    state.notified_tasks[d.task_id] = true
                end
            end
            table.insert(s.saved_context, {
                role = "user",
                content = d.content,
                source = "task_event",
            })
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "task_interruption" then
            assert(type(d.content) == "string" and d.content ~= "", "无效的任务中断提醒")
            if type(d.task_ids) == "table" then
                for _, tid in ipairs(d.task_ids) do
                    if type(tid) == "string" and tid ~= "" then
                        state.settled_tasks[tid] = true
                    end
                end
            end
            table.insert(s.saved_context, {
                role = "developer",
                source = "environment",
                content = d.content,
            })
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "task_event" then
            assert(type(d.task) == "table" and type(d.task.id) == "string" and d.task.id ~= "",
                "无效的任务状态记录")
            local raw = d.task
            local tid = raw.id
            local turn_count = math.tointeger(raw.turn_count) or 1
            local card_key = tid .. ":" .. tostring(turn_count)
            local normalized_path = normalize_task_output_path(s.id, raw.output_path)
            if raw.status == enum.task_status.running then
                -- 同轮内追问同一 task_id 启动新轮次时重置已通知/已结算标记，防崩溃回放漏标 interrupted。
                state.notified_tasks[tid] = nil
                state.settled_tasks[tid] = nil
            end
            msg.tasks = msg.tasks or {}
            state.task_cards = state.task_cards or {}
            local card = state.task_cards[card_key]
            if not card then
                card = {
                    id = tid,
                    kind = type(raw.kind) == "string" and raw.kind or "",
                    title = type(raw.title) == "string" and raw.title or tid,
                    status = type(raw.status) == "string" and raw.status or enum.task_status.running,
                    turn_count = turn_count,
                    output_path = normalized_path,
                    summary = type(raw.summary) == "string" and raw.summary or "",
                    exit_code = raw.exit_code,
                    error = type(raw.error) == "string" and raw.error or nil,
                    resumable = raw.resumable == true,
                    created_at = math.tointeger(raw.created_at) or s.updated_at,
                    finished_at = math.tointeger(raw.finished_at) or 0,
                    position = message_position(state, math.tointeger(raw.position)),
                    -- 回放强制归一为所属消息主 Run ID，消除旧历史残留子 Run ID。
                    run_id = d.run,
                }
                msg.tasks[#msg.tasks + 1] = card
                state.task_cards[card_key] = card
            else
                if type(raw.status) == "string" and raw.status ~= "" then
                    card.status = raw.status
                end
                if type(raw.output_path) == "string" then
                    card.output_path = normalized_path
                end
                if type(raw.title) == "string" and raw.title ~= "" then
                    card.title = raw.title
                end
                if type(raw.summary) == "string" then
                    card.summary = raw.summary
                end
                if raw.status == enum.task_status.running then
                    card.exit_code = nil
                    card.error = nil
                    card.finished_at = 0
                else
                    if raw.exit_code ~= nil then card.exit_code = raw.exit_code end
                    if raw.error ~= nil then card.error = raw.error end
                    if math.tointeger(raw.finished_at) then
                        card.finished_at = math.tointeger(raw.finished_at)
                    end
                end
                if raw.resumable ~= nil then card.resumable = raw.resumable == true end
            end

            local tracked = state.tasks[tid]
            if not tracked then
                tracked = {
                    id = tid,
                    kind = card.kind,
                    status = card.status,
                    output_path = card.output_path,
                    turn_count = card.turn_count,
                    resumable = card.resumable == true,
                    card = card,
                }
                state.tasks[tid] = tracked
                state.task_order[#state.task_order + 1] = tid
            else
                tracked.kind = card.kind
                tracked.status = card.status
                tracked.output_path = card.output_path
                tracked.turn_count = card.turn_count
                tracked.resumable = card.resumable == true
                tracked.card = card
            end
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "checkpoint" then
            assert(type(d.checkpoint_id) == "string" and d.checkpoint_id ~= "")
            if state.user_message and (d.user_message == nil or state.user_message.id == d.user_message) then
                state.user_message.checkpoint_id = d.checkpoint_id
            end
        elseif kind == "plan" then
            assert(type(d.steps) == "table" and #d.steps <= 12, "无效的任务计划")
            local valid_status = { pending = true, in_progress = true, done = true, skipped = true }
            local steps = {}
            for index = 1, #d.steps do
                local step = d.steps[index]
                assert(type(step) == "table" and type(step.title) == "string" and step.title ~= ""
                    and type(step.status) == "string" and valid_status[step.status], "无效的计划步骤")
                steps[index] = { title = step.title, status = step.status }
            end
            s.plan = steps
        elseif kind == "external_session" then
            assert(type(d.external_session_id) == "string" and d.external_session_id ~= "", "无效的外部会话标识")
            s.external_session_id = d.external_session_id
            if type(d.kernel_type) == "string" and d.kernel_type ~= "" then
                s.kernel_type = d.kernel_type
            end
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "external_tool_start" then
            assert(type(d.id) == "string" and d.id ~= "" and type(d.tool) == "table", "无效的外部工具开始记录")
            assert(not state.external_seen[d.id], "重复的外部工具开始记录")
            local raw = d.tool
            local name = type(raw.name) == "string" and raw.name ~= "" and raw.name or "tool"
            local arguments = type(raw.arguments) == "string" and raw.arguments or "{}"
            local position = message_position(state, math.tointeger(raw.position))
            local tool = {
                id = d.id,
                name = name,
                arguments = arguments,
                status = "running",
                run_id = d.run,
                position = position,
                output = type(raw.output) == "string" and raw.output or "",
                working_directory = type(raw.working_directory) == "string" and raw.working_directory or nil,
            }
            table.insert(msg.tool_calls, tool)
            state.external_seen[d.id] = tool
            state.open_external_tools[d.id] = tool
            state.open_external_tool_order[#state.open_external_tool_order + 1] = d.id
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "external_tool_result" then
            local tool = assert(state.external_seen[d.id], "缺少对应的外部工具开始记录")
            assert(tool.run_id == d.run and not state.external_resolved[d.id], "外部工具结果归属或重复无效")
            assert(type(d.result) == "table", "外部工具结果格式无效")
            if type(d.tool) == "table" then
                restore_tool(tool, d.tool)
            end
            if d.result.error ~= nil then
                tool.error = tostring(d.result.error)
            end
            if tool.status == "running" or tool.status == "interrupted" or tool.status == nil then
                tool.status = d.result.ok == false and "failed" or "completed"
            end
            if type(d.result.output) == "string" and (tool.output == nil or tool.output == "") then
                tool.output = d.result.output
            end
            if d.result.exit_code ~= nil and tool.exit_code == nil then
                tool.exit_code = d.result.exit_code
            end
            if type(d.result.changed_files) == "table" and tool.changed_files == nil then
                tool.changed_files = d.result.changed_files
            end
            state.open_external_tools[d.id] = nil
            state.external_resolved[d.id] = true
            s.updated_at = math.tointeger(d.time) or s.updated_at
        elseif kind == "finish" then
            settle_external_tools(s, state)
            assert(d.status == enum.message_status.completed or d.status == enum.message_status.cancelled or
                d.status == enum.message_status.failed)
            assert(not d.content or type(d.content) == "string")
            if d.status == enum.message_status.completed then assert(state.has_response, "缺少模型上下文") end
            if d.reasoning ~= nil then
                assert(type(d.reasoning) == "table")
                local reasoning = {}
                for _, block in ipairs(d.reasoning) do
                    assert(type(block) == "table" and type(block.id) == "string" and type(block.text) == "string")
                    local position = message_position(state, math.tointeger(block.position))
                    reasoning[#reasoning + 1] = {
                        id = block.id,
                        run_id = type(block.run_id) == "string" and block.run_id or d.run,
                        model_id = type(block.model_id) == "string" and block.model_id or s.model_id,
                        text = block.text,
                        status = type(block.status) == "string" and block.status or "completed",
                        position = position,
                    }
                end
                msg.reasoning = reasoning
            end
            if d.replies ~= nil then
                assert(type(d.replies) == "table")
                local replies = {}
                for _, block in ipairs(d.replies) do
                    assert(type(block) == "table" and type(block.text) == "string")
                    local position = message_position(state, math.tointeger(block.position))
                    replies[#replies + 1] = { position = position, text = block.text }
                end
                if #replies > 0 then
                    reply_text(replies, 1)
                    msg.replies = replies
                end
            else
                reply_text(msg.replies, 1)
            end
            if d.citations ~= nil then
                assert(type(d.citations) == "table")
                msg.citations = merge_restored_citations(nil, d.citations)
            end
            state.finished = true
            msg.content, msg.status = d.content or msg.content, d.status
            msg.error = d.error and { message = tostring(d.error.message or "请求失败"), retryable = false } or nil
            if type(d.usage) == "table" then
                msg.usage = {
                    input_tokens = math.max(0, math.floor(tonumber(d.usage.input_tokens) or 0)),
                    cached_tokens = math.max(0, math.floor(tonumber(d.usage.cached_tokens) or 0)),
                    output_tokens = math.max(0, math.floor(tonumber(d.usage.output_tokens) or 0)),
                    requests = math.max(0, math.floor(tonumber(d.usage.requests) or 0)),
                }
            end
            if type(d.context_tokens) == "number" then
                s.context_tokens = math.max(0, math.floor(d.context_tokens))
            end
            s.updated_at = math.tointeger(d.time) or s.updated_at
        else
            error("不支持的历史事件")
        end
    end
end

local VALID_HISTORY_KINDS = {
    ask = true,
    model = true,
    rollback = true,
    fork_tasks = true,
    response = true,
    result = true,
    compaction = true,
    steer = true,
    task_notification = true,
    task_interruption = true,
    task_event = true,
    checkpoint = true,
    plan = true,
    external_session = true,
    external_tool_start = true,
    external_tool_result = true,
    finish = true,
}

---@param app agent.App
---@param id string
---@param effective_rows table[]
---@param physical_seq integer
---@param physical_errors table<integer, { reason: string, version: any, unsupported: boolean }>?
---@param extra_read_only boolean?
---@return agent.session.AgentSession
local function replay_effective_rows(app, id, effective_rows, physical_seq, physical_errors, extra_read_only)
    local s = Session:new(app, "", id)
    s.updated_at = 0
    s.sequence = physical_seq
    local state = {
        calls = {},
        results = {},
        resolved = {},
        seen = {},
        external_seen = {},
        external_resolved = {},
        open_external_tools = {},
        open_external_tool_order = {},
        tasks = {},
        task_cards = {},
        task_order = {},
        notified_tasks = {},
        settled_tasks = {},
    }
    local user = s.owner.identity.user_id
    for _, doc in ipairs(effective_rows) do
        local expected = user .. "/" .. id .. "/" .. tostring(doc.seq)
        local phys_err = physical_errors and physical_errors[doc.seq] or nil
        local emitted_gap = false
        if phys_err and phys_err.seq_gap and not phys_err.row_invalid then
            -- 单纯序号缺失仅说明前面少了记录，本条记录本身完好，先留痕并置只读后照常回放。
            table.insert(s.messages, {
                id = "gap-" .. tostring(doc.seq),
                role = 2,
                status = enum.message_status.unspecified,
                content = "部分历史未能恢复",
                created_at = s.updated_at,
            })
            log.info("agent.persistence", "restore", "document=%s version=%s reason=sequence",
                expected, tostring(doc.schema_version))
            warn(s, "部分历史未能恢复", true)
            emitted_gap = true
        end
        local ok = pcall(function()
            assert(not (phys_err and phys_err.row_invalid), phys_err and phys_err.reason or "physical_error")
            assert(doc._id == expected and doc.seq > 0)
            assert(doc.schema_version == 1
                and (not doc.session_schema_version or doc.session_schema_version == 1))
            local d = json.decode(doc.payload)
            assert(type(d) == "table")
            apply(s, state, doc.kind, d)
        end)
        if not ok then
            if not (phys_err and phys_err.row_invalid) and doc.kind == "result" then
                local decoded, result = pcall(json.decode, doc.payload)
                local tool = decoded and type(result) == "table" and state.seen[result.id]
                if tool then
                    tool.status, tool.error, tool.output = "interrupted", "执行中断，结果无法确认", ""
                    tool.changed_files, tool.exit_code = {}, nil
                    tool.patch_diffs, tool.patch_diff_omitted = nil, nil
                end
            end
            table.insert(s.messages, {
                id = emitted_gap and ("gap-" .. tostring(doc.seq) .. "-invalid") or ("gap-" .. tostring(doc.seq)),
                role = 2,
                status = enum.message_status.unspecified,
                content = "部分历史未能恢复",
                created_at = s.updated_at,
            })
            local version = doc.schema_version
            local reason = (phys_err and phys_err.row_invalid and phys_err.reason)
                or (doc.kind == "result" and "invalid_result" or "invalid_record")
            log.info("agent.persistence", "restore", "document=%s version=%s reason=%s",
                expected, tostring(version), reason)
            local unsupported = (phys_err and phys_err.unsupported)
                or (version and version ~= 1)
                or (doc.session_schema_version and doc.session_schema_version ~= 1)
            warn(s, unsupported and "当前版本无法完整读取" or "部分历史未能恢复", true)
        end
    end
    if extra_read_only then
        warn(s, "部分历史未能恢复", true)
    end
    settle(s, state)
    settle_external_tools(s, state)
    settle_tasks(s, state)
    close_question(s, state)
    s.title = state.fallback_title or "会话"
    s.project_loaded = (state.had_response == true) or (state.had_compaction == true)
    if not state.message then warn(s, "当前版本无法完整读取", true) end
    if s.project_id or s.cloud_project then
        local Projects = require("agent.projects")
        if type(s.project_id) == "string" and s.project_id ~= "" then
            s.needs_workspace = not pcall(Projects.by_id, app, s.project_id)
        else
            s.needs_workspace = not pcall(Projects.cloud, app, s.cloud_project, s.project_id, s.scope)
        end
    else
        warn(s, "当前版本无法完整读取", true)
    end
    s.revision = s.sequence
    return s
end

local function restore_session(app, id, rows)
    table.sort(rows, function(a, b)
        return a.seq < b.seq or a.seq == b.seq and tostring(a._id) < tostring(b._id)
    end)
    local user = app.identity.user_id
    local expected_seq = 0
    local max_seq = 0
    local rewinds = {}
    local physical_errors = {}
    local any_physical_error = false
    local any_unsupported = false

    -- 第一遍：对全部物理记录先检查连续序号、物理主键、版本与顶层 rewind_to，不解析作废记录 payload。
    for _, doc in ipairs(rows) do
        local seq = doc.seq
        local expected = user .. "/" .. id .. "/" .. tostring(seq)
        local version = doc.schema_version
        local seq_gap = seq ~= expected_seq + 1
        local bad_id = doc._id ~= expected or seq <= 0
        expected_seq = seq
        if seq > max_seq then max_seq = seq end
        local unsupported = (version ~= 1)
            or (doc.session_schema_version ~= nil and doc.session_schema_version ~= 1)
        local bad_rewind = false
        if doc.rewind_to ~= nil then
            local rt = math.tointeger(doc.rewind_to)
            if doc.kind ~= "ask" or not rt or rt ~= doc.rewind_to or rt < 0 or rt >= seq then
                bad_rewind = true
                -- 仍交给 RewindFilter.compute_valid_prefix，保证回放与分叉统一截止在首个损坏重发点之前。
                rewinds[#rewinds + 1] = { seq = seq, rewind_to = (doc.kind == "ask") and doc.rewind_to or -1 }
            else
                rewinds[#rewinds + 1] = { seq = seq, rewind_to = rt }
            end
        end
        if seq_gap or bad_id or unsupported or bad_rewind then
            any_physical_error = true
            if unsupported then any_unsupported = true end
            local row_invalid = bad_id or unsupported or bad_rewind
            local reason
            if bad_id or seq_gap then
                reason = "sequence"
            elseif bad_rewind then
                reason = "invalid_rewind"
            else
                reason = "unsupported_version"
            end
            physical_errors[seq] = {
                reason = reason,
                version = version,
                unsupported = unsupported,
                seq_gap = seq_gap,
                row_invalid = row_invalid,
            }
        end
    end

    local ranges, rewind_corrupted, range_err = RewindFilter.compute_valid_prefix(rewinds, max_seq)
    if rewind_corrupted then
        log.info("agent.persistence", "restore", "session=%s reason=invalid_rewind_ranges detail=%s",
            tostring(id), tostring(range_err))
    end

    -- 第二遍：仅对有效区间内的记录执行 JSON 解码与回放；若作废区存在物理异常，仍标记会话只读防静默放过。
    local effective_rows = {}
    local effective_seqs = {}
    for _, doc in ipairs(rows) do
        if RewindFilter.is_effective(ranges, doc.seq) then
            effective_rows[#effective_rows + 1] = doc
            effective_seqs[doc.seq] = true
        end
    end

    local s = replay_effective_rows(app, id, effective_rows, max_seq, physical_errors, rewind_corrupted)
    if any_physical_error then
        for seq, info in pairs(physical_errors) do
            if not effective_seqs[seq] then
                log.info("agent.persistence", "restore", "document=%s/%s/%s version=%s reason=%s",
                    user, id, tostring(seq), tostring(info.version), info.reason)
            end
        end
        warn(s, any_unsupported and "当前版本无法完整读取" or "部分历史未能恢复", true)
    end
    return s
end

function Store.delete_session(app, id)
    database("delete_session", "history", app.identity.user_id, id)
end

function Store.settings(app, key, fields)
    local id = app.identity.user_id
    local filter = { _id = id .. "/" .. key, user_id = id, schema_version = 1 }
    assert(database("store_fields", "settings", filter, fields) == 1, "设置写入未确认")
end

local CLI_AUTH_KERNELS = { agy = true, codex = true }
local CLI_AUTH_MUTABLE_FIELDS = {
    "authorized",
    "auth_mode",
    "account_label",
    "status",
    "message",
    "updated_at",
    "models",
    "default_model_id",
    "quota_summary",
}

local function cli_auth_doc_id(user_id)
    assert(type(user_id) == "string" and user_id ~= "", "缺少用户标识")
    return user_id .. "/cli_auth_status"
end

local function ensure_cli_auth_doc(user_id)
    local doc_id = cli_auth_doc_id(user_id)
    local filter = { _id = doc_id, user_id = user_id, schema_version = 1 }
    assert(database("store_fields", "settings", filter, { schema_version = 1 }) == 1, "CLI 授权记录初始化未确认")
    return doc_id
end

---读取当前用户的持久化 CLI 授权文档（绝不跨用户，不启动任何沙盒）。
---@param app agent.App
---@return table?
function Store.get_cli_auth_doc(app)
    local user = app.identity.user_id
    local doc = database("find_one", "settings", {
        _id = cli_auth_doc_id(user),
        user_id = user,
    })
    if type(doc) == "table" and doc.user_id == user and doc.schema_version == 1 then
        return doc
    end
    return nil
end

---按点路径更新单个外部内核的非锁状态字段（绝不覆写 `codex.active_exec`）。
---@param app agent.App
---@param kernel_type "agy"|"codex"
---@param fields table
function Store.save_cli_auth_kernel(app, kernel_type, fields)
    assert(CLI_AUTH_KERNELS[kernel_type], "不支持的外部内核类型")
    assert(type(fields) == "table", "无效的 CLI 授权状态")
    local user = app.identity.user_id
    local doc_id = ensure_cli_auth_doc(user)
    local set_fields = {}
    for _, key in ipairs(CLI_AUTH_MUTABLE_FIELDS) do
        if fields[key] ~= nil then
            set_fields[kernel_type .. "." .. key] = fields[key]
        end
    end
    assert(next(set_fields) ~= nil, "CLI 授权状态缺少可写入字段")
    local matched = database("update_fields", "settings", {
        _id = doc_id,
        user_id = user,
    }, set_fields)
    assert(matched == 1, "CLI 授权状态写入未确认")
end

---仅在 `codex.active_exec` 不存在时原子预写 `starting` 锁（单次 RPC + 读后核实，绝不误覆盖他人锁）。
---@param app agent.App
---@param active_exec table
---@return boolean acquired
function Store.set_codex_active_exec_if_absent(app, active_exec)
    assert(type(active_exec) == "table" and type(active_exec.exec_id) == "string" and active_exec.exec_id ~= "",
        "active_exec 缺少 exec_id")
    assert(active_exec.state == "starting", "预写 active_exec 状态必须为 starting")
    local user = app.identity.user_id
    local doc_id = ensure_cli_auth_doc(user)
    local filter = {
        _id = doc_id,
        user_id = user,
        ["codex.active_exec"] = { ["$exists"] = false },
    }
    local code, matched = rpc.call_timeout(attempt_ticks, ".database", "update_fields", "settings", filter, {
        ["codex.active_exec"] = active_exec,
    })
    if code == error_code.succ then
        return matched == 1
    end
    -- 超时后回读核实真实落库结果，避免盲目重试掩盖已写入事实。
    local current = Store.get_cli_auth_doc(app)
    local existing = current and type(current.codex) == "table" and current.codex.active_exec or nil
    if type(existing) == "table" and existing.exec_id == active_exec.exec_id then
        return true
    end
    if type(existing) == "table" then
        return false
    end
    error(Run.error("db_unconfirmed", "预写 Codex 执行锁未确认"), 0)
end

---仅在 `codex.active_exec.exec_id` 匹配时更新锁状态/Pod 坐标。
---@param app agent.App
---@param exec_id string
---@param fields table
---@return boolean updated
function Store.update_codex_active_exec_if(app, exec_id, fields)
    assert(type(exec_id) == "string" and exec_id ~= "", "缺少 exec_id")
    assert(type(fields) == "table" and next(fields) ~= nil, "缺少更新字段")
    local user = app.identity.user_id
    local doc_id = cli_auth_doc_id(user)
    local set_fields = {}
    for key, value in pairs(fields) do
        set_fields["codex.active_exec." .. key] = value
    end
    local matched = database("update_fields", "settings", {
        _id = doc_id,
        user_id = user,
        ["codex.active_exec.exec_id"] = exec_id,
    }, set_fields)
    return matched == 1
end

---仅在 `codex.active_exec.exec_id` 匹配时通过 MongoDB `$unset` 彻底删除该字段（绝不传 nil 给 $set）。
---@param app agent.App
---@param exec_id string
---@return boolean cleared
function Store.clear_codex_active_exec_if(app, exec_id)
    assert(type(exec_id) == "string" and exec_id ~= "", "缺少 exec_id")
    local user = app.identity.user_id
    local doc_id = cli_auth_doc_id(user)
    local filter = {
        _id = doc_id,
        user_id = user,
        ["codex.active_exec.exec_id"] = exec_id,
    }
    local code, matched = rpc.call_timeout(attempt_ticks, ".database", "clear_field_if", "settings", filter, {
        ["codex.active_exec"] = "",
    })
    if code == error_code.succ then
        return matched == 1
    end
    -- 超时后回读核实：若字段已删除直接视作成功；若仍属于同一 exec_id 则安全补清一次。
    local current = Store.get_cli_auth_doc(app)
    local existing = current and type(current.codex) == "table" and current.codex.active_exec or nil
    if existing == nil then
        return true
    end
    if type(existing) ~= "table" or existing.exec_id ~= exec_id then
        return false
    end
    local retry_matched = database("clear_field_if", "settings", filter, {
        ["codex.active_exec"] = "",
    })
    return retry_matched == 1
end

function Store.restore(app)
    local user = app.identity.user_id
    local settings = database("find", "settings", { user_id = user })
    local sessions = database("find", "sessions", { user_id = user })
    for _, doc in ipairs(settings) do
        if doc.user_id == user and doc.schema_version == 1
            and type(doc._id) == "string" and doc._id:sub(1, #user + 1) == user .. "/" then
            local key = doc._id:sub(#user + 2)
            if key == "projects" and type(doc.catalog) == "string" then
                app.project_catalog = require("agent.projects").normalize_catalog(json.decode(doc.catalog))
            elseif key == "model" and type(doc.model_id) == "string" then
                app.default_model = doc.model_id
                if type(doc.reasoning_effort) == "string" then
                    app.default_reasoning_effort = doc.reasoning_effort
                end
            elseif key == "custom_skills" and type(doc.skills) == "string" then
                local ok_decode, decoded = pcall(json.decode, doc.skills)
                if ok_decode and type(decoded) == "table" then
                    app.custom_skills = require("agent.skills").normalize_user_list(decoded, app.skill_registry)
                end
            elseif key == "cli_auth_status" then
                require("agent.cli_auth").restore_from_doc(app, doc)
            end
        end
    end
    local workspace = require("agent.workspace")
    for _, row in ipairs(sessions) do
        local id = row.session_id
        if row.user_id == user and row.schema_version == 1
            and type(id) == "string" and #id <= 128 and id:match("^[%w_-]+$")
            and workspace.valid_name(row.cloud_project) then
            local model_id = type(row.model_id) == "string" and row.model_id or ""
            local reasoning_effort = type(row.reasoning_effort) == "string" and row.reasoning_effort or ""
            local kernel_type = type(row.kernel_type) == "string" and row.kernel_type ~= ""
                and row.kernel_type or "native"
            local session = Session:new(
                app,
                model_id,
                id,
                row.cloud_project,
                reasoning_effort,
                kernel_type,
                row.fast_mode == true,
                {
                    project_id = type(row.project_id) == "string" and row.project_id or nil,
                    scope = row.scope == "workbench" and "workbench" or "chat",
                    workflow_role = type(row.workflow_role) == "string" and row.workflow_role or nil,
                    workflow_project_id = type(row.workflow_project_id) == "string" and row.workflow_project_id or nil,
                    workflow_task_id = type(row.workflow_task_id) == "string" and row.workflow_task_id or nil,
                }
            )
            session.external_session_id = type(row.external_session_id) == "string"
                and row.external_session_id ~= "" and row.external_session_id or nil
            session.title = type(row.title) == "string" and row.title ~= "" and row.title or "会话"
            session.pinned = row.pinned == true
            session.title_locked = row.title_locked == true
            session.title_auto_generated = row.title_auto_generated == true
            session.forked_from = normalize_forked_from(row.forked_from)
            session.has_session_meta = true
            session.updated_at = tonumber(row.updated_at) or 0
            session.context_tokens = math.max(0, math.floor(tonumber(row.context_tokens) or 0))
            session.unloaded = true
            app.sessions[id] = session
            table.insert(app.session_order, id)
        end
    end
    table.sort(app.session_order, function(a, b)
        local sa, sb = app.sessions[a], app.sessions[b]
        if (sa.pinned == true) ~= (sb.pinned == true) then
            return sa.pinned == true
        end
        local x, y = sa.updated_at, sb.updated_at
        return x > y or x == y and a < b
    end)
end

---写入超时后从库中重建该会话，其他会话的活动任务继续使用原对象。
function Store.reload(app, old)
    local user = app.identity.user_id
    local filter = { user_id = user, session_id = old.id }
    local valid, damaged, after = {}, false, nil
    repeat
        local page = database("find_page", "history", filter, after)
        for _, row in ipairs(page.rows) do
            if row.user_id == user and row.session_id == old.id then
                if math.type(row.seq) == "integer" and row.seq > 0 and row.seq < 0xffffffff then
                    table.insert(valid, row)
                else
                    damaged = true
                end
            end
        end
        after = page.after
    until after == nil
    if #valid == 0 and not damaged then
        pcall(Store.delete_session, app, old.id)
        old:close()
        app.sessions[old.id] = nil
        for i, id in ipairs(app.session_order) do
            if id == old.id then
                table.remove(app.session_order, i); break
            end
        end
        return
    end
    local restored = restore_session(app, old.id, valid)
    if damaged then warn(restored, "部分历史未能恢复", true) end
    -- 从 sessions 集合读取一次权威元数据（标题、置顶、锁定、自动标题标记、分叉来源等），避免用过期内存覆盖库中最新标题。
    local meta_doc = database("find_one", "sessions", {
        _id = user .. "/" .. old.id,
        user_id = user,
        session_id = old.id,
    })
    local has_valid_meta = type(meta_doc) == "table" and meta_doc.schema_version == 1
    if has_valid_meta then
        if type(meta_doc.title) == "string" and meta_doc.title ~= "" then
            restored.title = meta_doc.title
        end
        restored.pinned = meta_doc.pinned == true
        restored.title_locked = meta_doc.title_locked == true
        restored.title_auto_generated = meta_doc.title_auto_generated == true
        restored.forked_from = normalize_forked_from(meta_doc.forked_from)
        if type(meta_doc.kernel_type) == "string" and meta_doc.kernel_type ~= "" then
            restored.kernel_type = meta_doc.kernel_type
        end
        if meta_doc.scope == "workbench" or meta_doc.scope == "chat" then
            restored.scope = meta_doc.scope
        end
        if type(meta_doc.workflow_role) == "string" and meta_doc.workflow_role ~= "" then
            restored.workflow_role = meta_doc.workflow_role
        end
        if type(meta_doc.workflow_project_id) == "string" and meta_doc.workflow_project_id ~= "" then
            restored.workflow_project_id = meta_doc.workflow_project_id
        end
        if type(meta_doc.workflow_task_id) == "string" and meta_doc.workflow_task_id ~= "" then
            restored.workflow_task_id = meta_doc.workflow_task_id
        end
        if not restored.project_id and type(meta_doc.project_id) == "string" and meta_doc.project_id ~= "" then
            restored.project_id = meta_doc.project_id
        end
        if not restored.external_session_id
            and type(meta_doc.external_session_id) == "string" and meta_doc.external_session_id ~= "" then
            restored.external_session_id = meta_doc.external_session_id
        end
        restored.has_session_meta = true
        restored.updated_at = math.max(tonumber(meta_doc.updated_at) or 0, restored.updated_at or 0)
    elseif old.has_session_meta or old.title_locked or old.title_auto_generated or old.pinned or old.forked_from then
        if type(old.title) == "string" and old.title ~= "" then
            restored.title = old.title
        end
        restored.pinned = old.pinned == true
        restored.title_locked = old.title_locked == true
        restored.title_auto_generated = old.title_auto_generated == true
        restored.forked_from = normalize_forked_from(old.forked_from)
        restored.scope = old.scope or restored.scope
        restored.workflow_role = old.workflow_role or restored.workflow_role
        restored.workflow_project_id = old.workflow_project_id or restored.workflow_project_id
        restored.workflow_task_id = old.workflow_task_id or restored.workflow_task_id
        restored.project_id = restored.project_id or old.project_id
        restored.has_session_meta = true
        restored.updated_at = math.max(old.updated_at or 0, restored.updated_at or 0)
    end
    restored.revision = math.max(restored.revision, old.revision + 1)
    -- 元数据缺失，或历史回放出的时间、模型、项目等摘要字段比库里更新时幂等回补；标题以库中记录为准。
    local meta_drifted = not has_valid_meta
    if not meta_drifted then
        local db_updated_at = tonumber(meta_doc.updated_at) or 0
        local db_model_id = type(meta_doc.model_id) == "string" and meta_doc.model_id or ""
        local db_reasoning = type(meta_doc.reasoning_effort) == "string" and meta_doc.reasoning_effort or ""
        local db_context_tokens = math.max(0, math.floor(tonumber(meta_doc.context_tokens) or 0))
        local db_title = type(meta_doc.title) == "string" and meta_doc.title or ""
        meta_drifted = (db_updated_at ~= (restored.updated_at or 0))
            or (db_model_id ~= (restored.model_id or ""))
            or (db_reasoning ~= (restored.reasoning_effort or ""))
            or (db_context_tokens ~= (restored.context_tokens or 0))
            or (meta_doc.cloud_project ~= restored.cloud_project)
            or (meta_doc.project_id ~= restored.project_id)
            or (db_title == "" and restored.title ~= "")
    end
    if meta_drifted and restored.cloud_project then
        local key = { _id = user .. "/" .. restored.id, user_id = user, session_id = restored.id }
        local healed, err = pcall(database, "store_fields", "sessions", key, session_meta_fields(restored))
        if healed then
            restored.has_session_meta = true
        else
            log.failure("agent.persistence", "heal_meta session=" .. restored.id, err)
        end
    end
    old:close()
    app.sessions[old.id] = restored
end

local FORK_COPY_BATCH_SIZE = 64

---@param user_id string
---@param session_id string
---@param opts { allow_valid_prefix?: boolean, action_label: string, match_ask: fun(d: table): boolean, stop_at_ask?: boolean, stop_after_target_turn?: boolean }
---@return { turns: table[], target_index: integer?, ranges: table[] }? result
---@return string? err_message
local function scan_history_turns(user_id, session_id, opts)
    local allow_valid_prefix = opts.allow_valid_prefix == true
    local label = opts.action_label
    local rewinds = Store.find_session_rewinds(user_id, session_id)
    local ranges = RewindFilter.compute_ranges(rewinds)
    if not ranges then
        if not allow_valid_prefix then
            return nil, "会话历史记录损坏，无法" .. label
        end
        -- 只读损坏会话中若重发记账在某个损坏点后出现异常，保留首个非法重发之前的可信有效区间前缀。
        ranges = RewindFilter.compute_valid_prefix(rewinds)
    end

    local workspace = require("agent.workspace")
    local turns = {}
    local current_turn = nil
    local target_index = nil
    local stopped_at_corruption = false
    local done_early = false

    local function fail_or_stop(msg)
        if allow_valid_prefix then
            stopped_at_corruption = true
            return nil
        end
        return msg
    end

    for _, seg in ipairs(ranges) do
        if stopped_at_corruption or done_early then break end
        local expected_seq = seg.from
        local after_seq = seg.from - 1
        local seg_bound = seg.to ~= math.huge and seg.to or nil

        while not stopped_at_corruption and not done_early do
            if seg_bound and expected_seq > seg_bound then break end
            local rows = Store.find_history_seq_page(user_id, session_id, after_seq, 128, seg_bound)
            if #rows == 0 then
                if seg_bound and expected_seq <= seg_bound then
                    local err = fail_or_stop("会话历史不完整，无法" .. label)
                    if err then return nil, err end
                end
                break
            end
            for _, row in ipairs(rows) do
                local expected_id = user_id .. "/" .. session_id .. "/" .. tostring(expected_seq)
                if math.tointeger(row.seq) ~= expected_seq or row._id ~= expected_id then
                    local err = fail_or_stop("会话历史不完整，无法" .. label)
                    if err then return nil, err end
                    break
                end
                if row.schema_version ~= 1
                    or (row.session_schema_version ~= nil and row.session_schema_version ~= 1) then
                    local err = fail_or_stop("当前版本无法" .. label .. "该历史记录")
                    if err then return nil, err end
                    break
                end
                local kind = row.kind
                if type(kind) ~= "string" or not VALID_HISTORY_KINDS[kind] then
                    local err = fail_or_stop("会话历史记录损坏，无法" .. label)
                    if err then return nil, err end
                    break
                end
                if row.rewind_to ~= nil then
                    local rt = math.tointeger(row.rewind_to)
                    if kind ~= "ask" or not rt or rt ~= row.rewind_to or rt < 0 or rt >= expected_seq then
                        local err = fail_or_stop("会话历史记录损坏，无法" .. label)
                        if err then return nil, err end
                        break
                    end
                end
                local ok_decode, d = pcall(json.decode, row.payload)
                if not ok_decode or type(d) ~= "table" then
                    local err = fail_or_stop("会话历史记录损坏，无法" .. label)
                    if err then return nil, err end
                    break
                end
                if kind == "ask" then
                    if type(d.text) ~= "string"
                        or type(d.run) ~= "string" or d.run == ""
                        or type(d.message) ~= "string" or d.message == ""
                        or type(d.user_message) ~= "string" or d.user_message == ""
                        or type(d.model_id) ~= "string"
                        or d.cloud_project == nil or not workspace.valid_name(d.cloud_project) then
                        local err = fail_or_stop("会话历史记录损坏，无法" .. label)
                        if err then return nil, err end
                        break
                    end
                    if target_index and opts.stop_after_target_turn then
                        done_early = true
                        break
                    end
                    current_turn = {
                        index = #turns + 1,
                        run_id = d.run,
                        user_message = d.user_message,
                        assistant_message = d.message,
                        text = d.text,
                        attachments = type(d.attachments) == "table" and d.attachments or nil,
                        ask_seq = expected_seq,
                        finish_seq = nil,
                        finished = false,
                        pending_calls = {},
                        open_external_calls = {},
                        unsettled_tools = false,
                    }
                    turns[#turns + 1] = current_turn
                    if opts.match_ask(d) then
                        target_index = #turns
                        if opts.stop_at_ask then
                            done_early = true
                            break
                        end
                    end
                elseif kind == "response" then
                    if current_turn and d.run == current_turn.run_id then
                        if next(current_turn.pending_calls) ~= nil
                            or next(current_turn.open_external_calls) ~= nil then
                            current_turn.unsettled_tools = true
                        end
                        current_turn.pending_calls = {}
                        current_turn.open_external_calls = {}
                        if type(d.calls) == "table" then
                            for _, call in ipairs(d.calls) do
                                if type(call) == "table" and type(call.call_id) == "string" then
                                    current_turn.pending_calls[call.call_id] = true
                                end
                            end
                        end
                    end
                elseif kind == "result" then
                    if current_turn and d.run == current_turn.run_id and type(d.id) == "string" then
                        current_turn.pending_calls[d.id] = nil
                    end
                elseif kind == "external_tool_start" then
                    if current_turn and d.run == current_turn.run_id and type(d.id) == "string" and d.id ~= "" then
                        current_turn.open_external_calls[d.id] = true
                    end
                elseif kind == "external_tool_result" then
                    if current_turn and d.run == current_turn.run_id and type(d.id) == "string" then
                        current_turn.open_external_calls[d.id] = nil
                    end
                elseif kind == "compaction" or kind == "steer" or kind == "task_notification" then
                    if current_turn and d.run == current_turn.run_id then
                        if next(current_turn.pending_calls) ~= nil then
                            current_turn.unsettled_tools = true
                        end
                        current_turn.pending_calls = {}
                    end
                elseif kind == "finish" then
                    if current_turn and d.run == current_turn.run_id then
                        if next(current_turn.pending_calls) ~= nil
                            or next(current_turn.open_external_calls) ~= nil then
                            current_turn.unsettled_tools = true
                        end
                        current_turn.open_external_calls = {}
                        current_turn.finished = true
                        current_turn.finish_seq = expected_seq
                        if target_index == current_turn.index and opts.stop_after_target_turn then
                            done_early = true
                            break
                        end
                    end
                end
                after_seq = expected_seq
                expected_seq = expected_seq + 1
            end
        end
    end

    return {
        turns = turns,
        target_index = target_index,
        ranges = ranges,
    }, nil
end

---扫描父会话有效 history 区间，校验完整轮次边界并定位精确截止序号 cutoff_seq。
---支持从压缩点之前的任意有效历史轮次分叉；禁止在未完成、已作废或工具缺结果的半截状态分叉。
---当 opts.allow_valid_prefix == true（只读损坏会话）时，遇首个缺号/版本不兼容/损坏 payload 停止向后扫描，
---仅允许从损坏点之前的连续完整有效轮次分叉。
---@param user_id string
---@param session_id string
---@param anchor_message_id string
---@param mode "after"|"before"
---@param opts { allow_valid_prefix?: boolean }?
---@return integer? cutoff_seq
---@return string? err_message
function Store.locate_fork_cutoff(user_id, session_id, anchor_message_id, mode, opts)
    local scanned, err = scan_history_turns(user_id, session_id, {
        allow_valid_prefix = type(opts) == "table" and opts.allow_valid_prefix == true,
        action_label = "分叉",
        match_ask = function(d)
            return d.user_message == anchor_message_id or d.message == anchor_message_id
        end,
        stop_at_ask = mode == "before",
        stop_after_target_turn = mode == "after",
    })
    if not scanned then
        return nil, err
    end
    local target_index = scanned.target_index
    if not target_index then
        return nil, "未找到指定的消息，请刷新会话后重试"
    end

    local turns = scanned.turns
    if mode == "before" then
        if target_index <= 1 then
            return nil, "该消息前没有历史轮次，请直接新建会话"
        end
        local prev_turn = turns[target_index - 1]
        if not prev_turn or not prev_turn.finished or prev_turn.unsettled_tools then
            return nil, "前序轮次未完整结束或工具结果未确认，无法从此处分叉"
        end
        local target_turn = turns[target_index]
        -- 通过 rewind_filter 取目标 ask 之前最近一条有效事件序号，避免物理 ask_seq - 1 重新引入已作废历史。
        local cutoff = RewindFilter.prev_effective_seq(scanned.ranges, target_turn.ask_seq)
        if cutoff < 1 then
            return nil, "该消息前没有历史轮次，请直接新建会话"
        end
        return cutoff, nil
    end

    local target_turn = turns[target_index]
    if not target_turn.finished or not target_turn.finish_seq or target_turn.unsettled_tools then
        return nil, "所选消息所在轮次未完整结束或工具结果未确认，无法从此处分叉"
    end
    return target_turn.finish_seq, nil
end

---从保留消息历史中汇总分叉点前需要克隆的任务清单（仅包含截止点之前的任务与最大轮次）。
---@param messages agent.session.Message[]
---@return agent.TaskCloneItem[]
local function collect_task_clone_manifest(messages)
    local TaskFiles = require("agent.task_files")
    local by_task, manifest = {}, {}
    for _, msg in ipairs(messages or {}) do
        for _, card in ipairs(type(msg) == "table" and msg.tasks or {}) do
            if type(card) == "table" and TaskFiles.valid_task_id(card.id)
                and (card.kind == enum.task_kind.subagent or card.kind == enum.task_kind.command) then
                local entry = by_task[card.id]
                if not entry then
                    entry = {
                        task_id = card.id,
                        kind = card.kind,
                        max_turn = math.tointeger(card.turn_count) or 1,
                    }
                    by_task[card.id] = entry
                    manifest[#manifest + 1] = entry
                elseif card.kind == enum.task_kind.subagent then
                    local tc = math.tointeger(card.turn_count) or 1
                    if tc > (entry.max_turn or 1) then
                        entry.max_turn = tc
                    end
                end
            end
        end
    end
    return manifest
end

---按 cutoff_seq 逐条复制父会话历史事件到新会话，先校验重放完整性，最后再写入 sessions 元数据。
---任何中间步骤失败时都不会暴露半成品 sessions 元数据，并尽力清理已写入的残留历史事件与分叉任务文件。
---@param app agent.App
---@param src_session_id string
---@param dst_session_id string
---@param cutoff_seq integer
---@param meta { title: string, forked_from: table, updated_at: integer, model_id: string?, reasoning_effort: string? }
---@return agent.session.AgentSession
function Store.fork_session(app, src_session_id, dst_session_id, cutoff_seq, meta)
    local user = app.identity.user_id
    assert(math.type(cutoff_seq) == "integer" and cutoff_seq >= 1, "无效的分叉截止序号")

    local cloned_project_root = nil
    local cloned_workspace_root = nil
    local function cleanup_partial()
        pcall(Store.delete_session, app, dst_session_id)
        if cloned_project_root or cloned_workspace_root then
            pcall(require("agent.task_files").cleanup_session,
                cloned_project_root, cloned_workspace_root, user, dst_session_id)
        end
    end

    local ok_fork, result = pcall(function()
        local from_seq = 1
        while from_seq <= cutoff_seq do
            local to_seq = math.min(cutoff_seq, from_seq + FORK_COPY_BATCH_SIZE - 1)
            local copied = database("clone_history", user, src_session_id, dst_session_id, from_seq, to_seq)
            assert(copied == (to_seq - from_seq + 1), "分叉历史复制数量不匹配")
            from_seq = to_seq + 1
        end

        local valid, after_seq = {}, 0
        while true do
            local rows = Store.find_history_seq_page(user, dst_session_id, after_seq, 128)
            if #rows == 0 then break end
            for _, row in ipairs(rows) do
                valid[#valid + 1] = row
                after_seq = row.seq
            end
        end
        assert(#valid == cutoff_seq, "分叉后历史记录数量不完整")

        local restored = restore_session(app, dst_session_id, valid)
        assert(not restored.read_only and restored.cloud_project, "分叉后的会话历史不完整")

        -- 复制分叉点前保留的任务报告/日志与宿主机上下文快照，确保删父会话后子会话独立可读可追问。
        local manifest = collect_task_clone_manifest(restored.messages)
        if #manifest > 0 then
            local Projects = require("agent.projects")
            local ok_proj, project_root
            if type(restored.project_id) == "string" and restored.project_id ~= "" then
                ok_proj, project_root = pcall(Projects.by_id, app, restored.project_id)
            else
                ok_proj, project_root = pcall(Projects.cloud, app, restored.cloud_project, restored.project_id,
                    restored.scope)
            end
            if ok_proj and type(project_root) == "string" and project_root ~= "" then
                local ok_cfg, cfg = pcall(require, "etc.cfg")
                local workspace_root = ok_cfg and type(cfg) == "table" and type(cfg.agent) == "table"
                    and type(cfg.agent.tools) == "table" and cfg.agent.tools.workspace_root or nil
                cloned_project_root = project_root
                cloned_workspace_root = workspace_root
                local stats = require("agent.task_files").clone_session(
                    project_root, workspace_root, user, src_session_id, dst_session_id, manifest
                )
                if stats.copied_workspace_files > 0 or stats.copied_contexts > 0 then
                    local note = string.format(
                        "本会话由会话 %s 分叉而来；分叉点前保留的协作任务报告与日志已复制至当前会话目录 `.skynet-tasks/%s/`（历史记录中出现的 `.skynet-tasks/%s/` 路径在当前会话中均对应 `.skynet-tasks/%s/`，后续查阅产物或追问子智能体请读取当前会话目录）。",
                        src_session_id, dst_session_id, src_session_id, dst_session_id
                    )
                    local fork_seq = restored.sequence + 1
                    local fork_time = math.tointeger(meta.updated_at) or (os.time() * 1000)
                    local fork_doc = {
                        _id = user .. "/" .. dst_session_id .. "/" .. fork_seq,
                        user_id = user,
                        session_id = dst_session_id,
                        seq = fork_seq,
                        schema_version = 1,
                        scope = restored.scope or "chat",
                        kind = "fork_tasks",
                        created_at = fork_time,
                        payload = json.encode({
                            src_session_id = src_session_id,
                            content = note,
                            time = fork_time,
                        }),
                    }
                    assert(database("append_once", "history", fork_doc) == 1, "写入分叉任务迁入记录未确认")
                    restored.sequence = fork_seq
                    restored.revision = math.max(restored.revision, fork_seq)
                    table.insert(restored.saved_context, {
                        role = "developer",
                        source = "environment",
                        content = note,
                    })
                end
            end
        end

        -- 若父会话当前已切换至新的可用模型（例如早期轮次使用了已下线/改名的旧模型），
        -- 向新分支末尾补记一条 model 事件，避免分叉后退回旧模型触发“原模型不可用”或重启回放回退。
        local target_model = type(meta.model_id) == "string" and meta.model_id ~= "" and meta.model_id or nil
        local target_effort = type(meta.reasoning_effort) == "string" and meta.reasoning_effort or nil
        if target_model and (target_model ~= restored.model_id
                or (target_effort ~= nil and target_effort ~= (restored.reasoning_effort or ""))) then
            local model_seq = restored.sequence + 1
            local model_payload = {
                model_id = target_model,
                reasoning_effort = target_effort or restored.reasoning_effort or "",
            }
            local doc = {
                _id = user .. "/" .. dst_session_id .. "/" .. model_seq,
                user_id = user,
                session_id = dst_session_id,
                seq = model_seq,
                schema_version = 1,
                kind = "model",
                created_at = math.tointeger(meta.updated_at) or (os.time() * 1000),
                payload = json.encode(model_payload),
            }
            assert(database("append_once", "history", doc) == 1, "写入分支模型事件未确认")
            restored.sequence = model_seq
            restored.revision = math.max(restored.revision, model_seq)
            restored.model_id = target_model
            restored.reasoning_effort = model_payload.reasoning_effort
        end

        restored.title = meta.title
        restored.pinned = false
        restored.title_locked = false
        restored.title_auto_generated = true
        restored.forked_from = normalize_forked_from(meta.forked_from)
        if type(meta.kernel_type) == "string" and meta.kernel_type ~= "" then
            restored.kernel_type = meta.kernel_type
        end
        -- 分叉出的新外部会话必须独立新建外部线程，严禁复用父会话的 external_session_id。
        restored.external_session_id = nil
        restored.updated_at = math.max(math.tointeger(meta.updated_at) or 0, restored.updated_at or 0)
        restored.has_session_meta = true
        -- 最后写入 sessions 元数据，保证分叉过程原子对外可见。
        save_session_meta(restored, session_meta_fields(restored))
        return restored
    end)

    if not ok_fork then
        cleanup_partial()
        error(result, 0)
    end
    return result
end

---定位原地编辑重发或重新生成对应的目标有效轮次，校验前序边界完整并返回保留序号、有效区间与原轮提问信息。
---@param user_id string
---@param session_id string
---@param anchor_message_id string
---@param mode "edit"|"regenerate"
---@return { keep_seq: integer, text: string, attachments: table[]?, ranges: table[] }? target
---@return string? err_message
function Store.locate_rewind_target(user_id, session_id, anchor_message_id, mode)
    local scanned, err = scan_history_turns(user_id, session_id, {
        allow_valid_prefix = false,
        action_label = "回退重发",
        match_ask = function(d)
            return (mode == "edit" and d.user_message == anchor_message_id)
                or (mode == "regenerate" and d.message == anchor_message_id)
        end,
        stop_at_ask = true,
    })
    if not scanned then
        return nil, err
    end
    local target_index = scanned.target_index
    if not target_index then
        return nil, mode == "edit" and "未找到要编辑的历史消息" or "未找到要重新生成的助手回复"
    end
    local turns = scanned.turns
    local target_turn = turns[target_index]
    if target_index > 1 then
        local prev_turn = turns[target_index - 1]
        if not prev_turn or not prev_turn.finished or prev_turn.unsettled_tools then
            return nil, "前序轮次未完整结束或工具结果未确认，无法回退到此位置"
        end
    end
    local keep_seq = RewindFilter.prev_effective_seq(scanned.ranges, target_turn.ask_seq)
    return {
        keep_seq = keep_seq,
        text = target_turn.text,
        attachments = target_turn.attachments,
        ranges = scanned.ranges,
    }, nil
end

---在临时会话中仅回放 `<= keep_seq` 的有效前缀（不改动原会话与数据库），并将物理序号接在原会话末尾。
---@param app agent.App
---@param old agent.session.AgentSession
---@param keep_seq integer
---@param ranges { from: integer, to: integer|number }[]
---@return agent.session.AgentSession
function Store.build_rewind_session(app, old, keep_seq, ranges)
    local user = app.identity.user_id
    assert(math.type(keep_seq) == "integer" and keep_seq >= 0, "无效的回退序号")

    local temp
    if keep_seq == 0 then
        temp = Session:new(app, old.model_id, old.id, old.cloud_project, old.reasoning_effort or "")
        temp.project_id = old.project_id
        temp.messages = {}
        temp.saved_context = {}
        temp.plan = {}
        temp.project_loaded = false
        temp.context_tokens = 0
    else
        local prefix_ranges = RewindFilter.clip_ranges(ranges, keep_seq)
        local effective_rows = {}
        for _, seg in ipairs(prefix_ranges) do
            local expected_seq = seg.from
            local after_seq = seg.from - 1
            while expected_seq <= seg.to do
                local rows = Store.find_history_seq_page(user, old.id, after_seq, 128, seg.to)
                assert(#rows > 0, "回退前缀历史记录不完整")
                for _, row in ipairs(rows) do
                    local expected_id = user .. "/" .. old.id .. "/" .. tostring(expected_seq)
                    assert(math.tointeger(row.seq) == expected_seq and row._id == expected_id,
                        "回退前缀历史序号不连续")
                    effective_rows[#effective_rows + 1] = row
                    after_seq = expected_seq
                    expected_seq = expected_seq + 1
                end
            end
        end
        temp = replay_effective_rows(app, old.id, effective_rows, old.sequence)
        assert(not temp.read_only, "回退前缀历史未能完整恢复")
    end

    -- 物理序号必须严格接在原会话物理末尾，避免后续 append_once 撞主键。
    temp.sequence = old.sequence
    -- 回放后先覆写为当前会话模型与思考深度再打开 Agent，防止早期已下线旧模型导致误报不可用。
    temp.model_id = old.model_id
    temp.reasoning_effort = old.reasoning_effort or ""
    temp.cloud_project = old.cloud_project
    temp.project_id = old.project_id or temp.project_id
    temp.title = old.title
    temp.pinned = old.pinned == true
    temp.title_locked = old.title_locked == true
    if keep_seq == 0 and not old.title_locked then
        temp.title_auto_generated = false
    else
        temp.title_auto_generated = (old.title_auto_generated == true)
    end
    temp.forked_from = normalize_forked_from(old.forked_from)
    temp.has_session_meta = old.has_session_meta == true
    temp.write_lock = old.write_lock
    temp.updated_at = math.max(old.updated_at or 0, temp.updated_at or 0)
    temp.revision = math.max(old.sequence, old.revision)
    return temp
end

return Store
