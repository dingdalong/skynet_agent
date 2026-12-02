local json = require("cjson").new()
json.decode_array_with_array_mt(true)
local rpc = require("rpc")
local error_code = require("error_code")
local enum = require("enum")
local log = require("log")
local Session = require("agent.session")
local crypt = require("skynet.crypt")
local Store = {}

-- 两次尝试共 1.8 秒，给网关的 3 秒业务请求留出返回错误的时间。
local attempt_ticks = 90

local function database(command, collection, ...)
    local code, result = rpc.call_timeout(attempt_ticks, ".database", command, collection, ...)
    if code ~= error_code.succ then
        code, result = rpc.call_timeout(attempt_ticks, ".database", command, collection, ...)
    end
    assert(code == error_code.succ, "数据库操作未确认")
    return result
end

function Store.model_provider()
    local doc = database("find_one", "app_settings", { _id = "model_provider" })
    assert(not doc or doc.schema_version == 1, "模型服务配置版本无效")
    return doc
end

function Store.save_model_provider(base, doc)
    doc._id, doc.schema_version = "model_provider", 1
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

function Store.append(session, kind, data)
    assert(not session.read_only and not session.storage_failed, "会话不可写")
    local user = session.owner.app.identity.user_id
    local seq = session.sequence + 1
    local doc = {
        _id = user .. "/" .. session.id .. "/" .. seq,
        user_id = user,
        session_id = session.id,
        seq = seq,
        schema_version = 1,
        kind = kind,
        payload = json.encode(data)
    }
    if kind == "ask" then
        doc.summary = json.encode({ title = data.title, time = data.time })
        doc.binding = json.encode({
            target = data.target, cloud_project = data.cloud_project, project_id = data.project_id
        })
    end
    if kind == "ask" or kind == "finish" then doc.updated_at = data.time end
    session.sequence = seq
    if seq == 1 then doc.session_schema_version = 1 end
    local ok, n = pcall(database, "append_once", "history", doc)
    if not ok or n ~= 1 then
        session.storage_failed = true
        session.recovery_notice = "数据库写入未确认，请重新同步"
        error("数据库写入未确认", 0)
    end
end

local function valid_target(target)
    return type(target) == "table" and type(target.device_id) == "string" and target.device_id ~= ""
        and type(target.workspace_id) == "string" and target.workspace_id ~= ""
        and type(target.directory) == "string" and target.directory:sub(1, 1) == "/" and not target.directory:find("%z")
        and (target.platform == "macos" or target.platform == "linux")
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
                source = "tool"
            })
        end
    end
    if missing then
        table.insert(s.saved_context, {
            role = "developer",
            source = "environment",
            content = "工具结果未确认，继续前先核查副作用，避免重复执行。"
        })
    end
    state.calls, state.results = {}, {}
end

local function close_question(s, state)
    if state.message and not state.has_response and not state.finished then
        table.insert(s.saved_context, { role = "user", content = state.text, source = "user" })
    end
end

local function restore_tool(tool, record)
    assert(record.id == tool.id and record.name == tool.name and record.arguments == tool.arguments)
    require("helper.protobuf").attach()
    local pb = require("pb")
    local public = pb.decode("skynet.agent.v1.ToolCall", pb.encode("skynet.agent.v1.ToolCall", record))
    for k, v in pairs(public) do
        if k ~= "position" then tool[k] = v end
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

local function apply(s, state, kind, d)
    if kind == "ask" then
        assert(type(d.text) == "string" and type(d.run) == "string" and type(d.message) == "string")
        assert(type(d.user_message) == "string" and type(d.model_id) == "string")
        if not d.retry then close_question(s, state) end
        settle(s, state)
        s.model_id = d.model_id
        assert((d.cloud_project ~= nil) ~= (d.target ~= nil), "缺少会话项目")
        if d.cloud_project ~= nil then
            assert(require("agent.workspace").valid_name(d.cloud_project))
            s.cloud_project, s.execution_target = d.cloud_project, nil
            s.project_id = d.project_id or s.project_id
        else
            assert(valid_target(d.target))
            s.execution_target, s.cloud_project = d.target, nil
        end
        s.updated_at = math.tointeger(d.time) or 0
        s.title = type(d.title) == "string" and d.title or d.text:match("^[^\n]+") or "会话"
        local previous = state.message
        if d.retry then
            assert(previous and previous.id == d.message)
            for i, message in ipairs(s.messages) do
                if message == previous then
                    table.remove(s.messages, i); break
                end
            end
        else
            table.insert(s.messages, {
                id = d.user_message,
                role = 1,
                status = enum.message_status.completed,
                content = d.text,
                created_at = s.updated_at
            })
        end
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
            error = { message = "服务中断，可发送消息继续" }
        }
        table.insert(s.messages, state.message)
        if d.retry then
            state.message.tool_calls, state.message.reasoning = previous.tool_calls, previous.reasoning
            state.message.replies, state.message.content = previous.replies, previous.content
        else
            state.position, state.has_response = 0, false
        end
        state.reply_start = #state.message.replies + 1
        state.text, state.finished = d.text, false
    elseif kind == "tool_end" then
        local tool = assert(state.seen[d.id])
        assert(tool.run_id == d.run and state.resolved[d.id])
        restore_tool(tool, d.tool)
        tool.error = d.tool.error
    elseif kind == "model" then
        assert(type(d.model_id) == "string")
        s.model_id = d.model_id
    else
        local msg = assert(state.message)
        assert(d.run == msg.run_id)
        if kind == "response" then
            settle(s, state)
            assert(type(d.items) == "table" and type(d.calls) == "table" and type(d.text) == "string")
            assert(#d.items > 0, "缺少模型上下文")
            local calls, has_question, has_output = {}, state.has_response, false
            assert(not d.project or type(d.project) == "table" and type(d.project.workspace) == "string"
                and (not d.project.text or type(d.project.text) == "string" and type(d.project.path) == "string"))
            for _, item in ipairs(d.items) do
                assert(type(item) == "table" and (type(item.role) == "string" or type(item.type) == "string"))
                if item.role then
                    assert((item.role == "assistant" or item.role == "user" or item.role == "developer")
                        and (type(item.content) == "string" or type(item.content) == "table"))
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
                    text = d.text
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
                    error = interrupted()
                }
                table.insert(msg.tool_calls, tool)
                table.insert(state.calls, tool)
                state.seen[call.call_id] = tool
            end
            assert(not next(calls) and has_question and has_output, "缺少模型上下文")
            s.saved_project = d.project
            msg.content = reply_text(replies, 1)
            state.has_response = true
        elseif kind == "result" then
            local tool = assert(state.seen[d.id])
            assert(tool.run_id == d.run and not state.resolved[d.id] and type(d.result) == "table"
                and (type(d.result.ok) == "boolean" or type(d.result.output) == "string"
                    or type(d.result.exit_code) == "number" or type(d.result.session_id) == "string")
                and (not d.result.error or type(d.result.error) == "string"))
            if d.tool then restore_tool(tool, d.tool) end
            tool.error = d.result.error
            if tool.status == "interrupted" then tool.status = d.result.ok == false and "failed" or "completed" end
            if tool.status == "running" then tool.status, tool.error = "interrupted", interrupted() end
            state.results[d.id], state.resolved[d.id] = true, true
            table.insert(s.saved_context, {
                type = "function_call_output",
                call_id = d.id,
                output = json.encode(d.result),
                source = "tool"
            })
        elseif kind == "block" then
            assert(type(d.text) == "string" and type(d.id) == "string")
            if d.tool then return end
            local position = message_position(state, d.position)
            if d.reasoning then
                table.insert(msg.reasoning, {
                    id = d.id,
                    run_id = d.run,
                    model_id = type(d.model_id) == "string" and d.model_id or s.model_id,
                    text = d.text,
                    status = d.status or "completed",
                    position = position
                })
            else
                table.insert(msg.replies, { position = position, text = d.text })
                msg.content = msg.content .. d.text
            end
        elseif kind == "finish" then
            assert(d.status == enum.message_status.completed or d.status == enum.message_status.cancelled or
                d.status == enum.message_status.failed)
            assert(not d.content or type(d.content) == "string")
            if d.status == enum.message_status.completed then assert(state.has_response, "缺少模型上下文") end
            reply_text(msg.replies, 1)
            state.finished = true
            msg.content, msg.status = d.content or msg.content, d.status
            msg.error = d.error and { message = tostring(d.error.message or "请求失败"), retryable = false } or nil
            s.updated_at = math.tointeger(d.time) or s.updated_at
        else
            error("不支持的历史事件")
        end
    end
end

local function restore_session(chat, id, rows)
    local s = Session:new(chat, "", nil, id)
    s.updated_at = 0
    local state = { calls = {}, results = {}, resolved = {}, seen = {} }
    table.sort(rows, function(a, b)
        return a.seq < b.seq or a.seq == b.seq and tostring(a._id) < tostring(b._id)
    end)
    for _, doc in ipairs(rows) do
        local expected = s.owner.app.identity.user_id .. "/" .. id .. "/" .. doc.seq
        local version = doc.schema_version
        local gap = doc.seq ~= s.sequence + 1 or doc._id ~= expected
        s.sequence = doc.seq
        local ok = pcall(function()
            assert(doc._id == expected and doc.seq > 0)
            assert(version == 1
                and (not doc.session_schema_version or doc.session_schema_version == 1))
            local d = json.decode(doc.payload)
            assert(type(d) == "table")
            apply(s, state, doc.kind, d)
        end)
        if gap or not ok then
            if not ok and doc.kind == "result" then
                local decoded, result = pcall(json.decode, doc.payload)
                local tool = decoded and type(result) == "table" and state.seen[result.id]
                if tool then
                    tool.status, tool.error, tool.output = "interrupted", "执行中断，结果无法确认", ""
                    tool.changed_files, tool.exit_code = {}, nil
                    tool.patch_diffs, tool.patch_diff_omitted = nil, nil
                end
            end
            table.insert(s.messages, {
                id = "gap-" .. doc.seq,
                role = 2,
                status = enum.message_status.unspecified,
                content = "部分历史未能恢复",
                created_at = s.updated_at
            })
            local reason = gap and "sequence" or doc.kind == "result" and "invalid_result" or "invalid_record"
            log.info("agent.persistence", "restore", "document=%s version=%s reason=%s",
                expected, tostring(version), reason)
            local unsupported = version and version ~= 1
                or doc.session_schema_version and doc.session_schema_version ~= 1
            warn(s, unsupported and "当前版本无法完整读取" or "部分历史未能恢复",
                gap or doc.kind ~= "block" or version ~= 1)
        end
    end
    settle(s, state)
    close_question(s, state)
    if not state.message then warn(s, "当前版本无法完整读取", true) end
    if s.cloud_project then
        s.needs_workspace = not pcall(require("agent.projects").cloud, chat.app, s.cloud_project, s.project_id)
    elseif not s.execution_target then
        warn(s, "当前版本无法完整读取", true)
    end
    s.revision = s.sequence
    return s
end

function Store.delete_session(app, id)
    database("delete_session", "history", app.identity.user_id, id)
end

function Store.settings(app, key, fields)
    assert(not app.blocked_settings[key], "当前版本无法修改该设置")
    local id = app.identity.user_id
    local filter = { _id = id .. "/" .. key, user_id = id, schema_version = 1 }
    if app.legacy_settings[key] then
        filter.schema_version = nil
        filter["$or"] = { { schema_version = { ["$exists"] = false } }, { schema_version = 1 } }
        fields.schema_version = 1
    end
    assert(database("store_fields", "settings", filter, fields) == 1, "设置写入未确认")
    app.legacy_settings[key] = nil
end

function Store.restore(app)
    local user = app.identity.user_id
    local settings = database("find", "settings", { user_id = user })
    -- Only the latest question can supply a legacy title; larger response/tool payloads stay in MongoDB.
    local history = database("aggregate", "history", {
        { ["$match"] = { user_id = user } },
        {
            ["$project"] = {
                session_id = 1,
                seq = 1,
                updated_at = 1,
                ask = { ["$cond"] = { { ["$eq"] = { "$kind", "ask" } }, "$seq", 0 } },
                binding = {
                    ["$cond"] = { { ["$eq"] = { "$kind", "ask" } },
                        { ["$ifNull"] = { "$binding", "$payload" } }, "" }
                },
                question = {
                    ["$cond"] = { { ["$eq"] = { "$kind", "ask" } },
                        { ["$ifNull"] = { "$summary", "$payload" } }, "" }
                }
            }
        },
        {
            ["$group"] = {
                _id = "$session_id",
                updated_at = { ["$max"] = "$updated_at" },
                binding = { ["$top"] = { sortBy = { ask = -1 }, output = "$binding" } },
                question = { ["$top"] = { sortBy = { ask = -1 }, output = "$question" } }
            }
        },
    })
    for _, doc in ipairs(settings) do
        if doc.user_id == user and type(doc._id) == "string" and doc._id:sub(1, #user + 1) == user .. "/" then
            local key = doc._id:sub(#user + 2)
            local device = key:match("^device/([%w_-]+)$")
            local known = key == "projects" and type(doc.catalog) == "string" or
                key == "model" and type(doc.model_id) == "string"
                or device and type(doc.name) == "string"
            if known and doc.schema_version == nil then app.legacy_settings[key] = true end
            if not known or doc.schema_version ~= 1 and not app.legacy_settings[key] then
                app.blocked_settings[key] = true
            elseif key == "projects" then
                app.project_catalog = json.decode(doc.catalog)
            elseif key == "model" and type(doc.model_id) == "string" then
                app.default_model = doc.model_id
            elseif key:sub(1, 7) == "device/" and type(doc.name) == "string" then
                local id = key:sub(8)
                app.desktop_connections.devices[id] = {
                    id = id,
                    name = doc.name,
                    remote_enabled = doc.remote_enabled == true,
                }
            end
        end
    end
    for _, row in ipairs(history) do
        local id = row._id
        if type(id) == "string" and #id <= 128 and id:match("^[%w_-]+$") then
            local decoded, binding = pcall(json.decode, row.binding)
            local cloud_project = decoded and type(binding) == "table"
                and require("agent.workspace").valid_name(binding.cloud_project) and binding.cloud_project or nil
            local target = decoded and type(binding) == "table"
                and valid_target(binding.target) and binding.target or nil
            if (cloud_project ~= nil) ~= (target ~= nil) then
                local session = Session:new(app.chat, "", target, id, cloud_project)
                session.project_id = binding.project_id
                local ok, ask = pcall(json.decode, row.question)
                if not ok or type(ask) ~= "table" then ask = {} end
                session.title = type(ask.title) == "string" and ask.title
                    or type(ask.text) == "string" and ask.text:match("^[^\n]+") or "会话"
                session.updated_at = tonumber(row.updated_at) or tonumber(ask.time) or 0
                session.unloaded = true
                app.chat.sessions[id] = session
                table.insert(app.chat.session_order, id)
            end
        end
    end
    table.sort(app.chat.session_order, function(a, b)
        local x, y = app.chat.sessions[a].updated_at, app.chat.sessions[b].updated_at
        return x > y or x == y and a < b
    end)
end

---写入超时后从库中重建该会话，其他会话的活动任务继续使用原对象。
function Store.reload(app, old)
    local user, chat = app.identity.user_id, app.chat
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
        old:close()
        chat.sessions[old.id] = nil
        for i, id in ipairs(chat.session_order) do
            if id == old.id then
                table.remove(chat.session_order, i); break
            end
        end
        return
    end
    local restored = restore_session(chat, old.id, valid)
    if damaged then warn(restored, "部分历史未能恢复", true) end
    restored.revision = math.max(restored.revision, old.revision + 1)
    old:close()
    chat.sessions[old.id] = restored
end

return Store
