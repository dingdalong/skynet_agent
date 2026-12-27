local bson = require("bson")
local class = require("class")
local Base = require("database.base")
local RewindFilter = require("rewind_filter")
local log = require("log")

local SEARCH_SCAN_LIMIT = 500
local SEARCH_RAW_SCAN_LIMIT = 5000
local SEARCH_SNIPPET_BEFORE_CHARS = 24
local SEARCH_SNIPPET_AFTER_CHARS = 64

---@class agent.Database: database.Base
---@field new fun(self: agent.Database): agent.Database
local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    append_once = true,
    delete_session = true,
    clone_history = true,
    search_history = true,
    inc_usage = true,
    query_usage = true,
    clear_field_if = true,
    scan_workflow_recovery_batch = true,
}, { __index = Base.commands })

local CURSOR_GUARD_MT = {
    __close = function(guard)
        local cursor = guard.cursor
        if type(cursor) == "table" and type(cursor.close) == "function" then
            pcall(cursor.close, cursor)
        end
    end,
}

---@param raw string
---@return string
local function escape_regex(raw)
    return (raw:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?\\|{}])", "\\%1"))
end

---@param text string
---@param query string
---@return string
local function make_snippet(text, query)
    local single = (text:gsub("%s+", " "):match("^%s*(.-)%s*$") or "")
    if single == "" then return "" end
    local lower_text = single:lower()
    local lower_query = query:lower()
    local match_pos = lower_text:find(lower_query, 1, true)
    local char_len = utf8.len(single)
    if not char_len then
        return single:sub(1, 160)
    end
    if not match_pos then
        if char_len <= 96 then return single end
        local cut = utf8.offset(single, 97)
        return (cut and single:sub(1, cut - 1) or single) .. "…"
    end
    local prefix_len = match_pos > 1 and utf8.len(single, 1, match_pos - 1) or 0
    local match_char = (prefix_len or 0) + 1
    local start_char = math.max(1, match_char - SEARCH_SNIPPET_BEFORE_CHARS)
    local end_char = math.min(char_len, match_char + (utf8.len(query) or #query) + SEARCH_SNIPPET_AFTER_CHARS)
    local start_byte = utf8.offset(single, start_char) or 1
    local end_byte = end_char < char_len and ((utf8.offset(single, end_char + 1) or (#single + 1)) - 1) or #single
    local snippet = single:sub(start_byte, end_byte)
    if start_char > 1 then snippet = "…" .. snippet end
    if end_char < char_len then snippet = snippet .. "…" end
    return snippet
end

function Database:init()
    Base.init(self)
    self:ensure_collection(self.db, "sessions")
    self:ensure_indexes("sessions", {
        { key = { user_id = 1 }, name = "user_id" },
    })
    self:ensure_collection(self.db, "history")
    self:ensure_indexes("history", {
        { keys = { { "user_id", 1 }, { "session_id", 1 }, { "_id", 1 } }, name = "user_session_id" },
        { keys = { { "user_id", 1 }, { "session_id", 1 }, { "seq", 1 } }, name = "user_session_seq" },
        { keys = { { "user_id", 1 }, { "created_at", -1 } },              name = "user_created_at_desc" },
        {
            keys = { { "user_id", 1 }, { "session_id", 1 }, { "seq", 1 }, { "rewind_to", 1 } },
            name = "user_session_rewind_seq",
            partialFilterExpression = { rewind_to = { ["$exists"] = true } },
        },
        {
            keys = { { "user_id", 1 }, { "scope", 1 }, { "created_at", -1 } },
            name = "user_scope_created_at_desc",
        },
    })
    self:ensure_collection(self.db, "settings")
    self:ensure_indexes("settings", {
        { key = { user_id = 1 }, name = "user_id" },
    })
    self:ensure_collection(self.db, "usage_daily")
    self:ensure_indexes("usage_daily", {
        { keys = { { "date", 1 }, { "user_id", 1 } },  name = "date_user_id" },
        { keys = { { "user_id", 1 }, { "date", -1 } }, name = "user_date_desc" },
    })
    self:ensure_collection(self.db, "workflow_projects")
    self:ensure_indexes("workflow_projects", {
        { keys = { { "user_id", 1 }, { "updated_at", -1 } }, name = "user_updated_at_desc" },
        {
            keys = { { "user_id", 1 }, { "cloud_project_id", 1 } },
            name = "user_cloud_project_id",
            unique = true,
        },
        {
            keys = { { "user_id", 1 }, { "_id", 1 } },
            name = "user_pending_op",
            partialFilterExpression = { pending_op = { ["$exists"] = true } },
        },
    })
    self:ensure_collection(self.db, "workflow_milestones")
    self:ensure_indexes("workflow_milestones", {
        { keys = { { "user_id", 1 }, { "project_id", 1 }, { "order", 1 } }, name = "user_project_order" },
    })
    self:ensure_collection(self.db, "workflow_tasks")
    self:ensure_indexes("workflow_tasks", {
        { keys = { { "user_id", 1 }, { "project_id", 1 }, { "order", 1 } }, name = "user_project_order" },
        { keys = { { "status", 1 }, { "cooldown_until", 1 } },              name = "status_cooldown_until" },
        {
            keys = { { "user_id", 1 }, { "_id", 1 } },
            name = "user_pending_op",
            partialFilterExpression = { pending_op = { ["$exists"] = true } },
        },
    })
    self:ensure_collection(self.db, "workflow_proposals")
    self:ensure_indexes("workflow_proposals", {
        {
            keys = { { "user_id", 1 }, { "project_id", 1 }, { "status", 1 }, { "created_at", 1 } },
            name = "user_project_status_created_at",
        },
        {
            keys = { { "user_id", 1 }, { "_id", 1 } },
            name = "user_pending_op",
            partialFilterExpression = { pending_op = { ["$exists"] = true } },
        },
    })
    self:ensure_collection(self.db, "workflow_runs")
    self:ensure_indexes("workflow_runs", {
        { keys = { { "user_id", 1 }, { "task_id", 1 }, { "started_at", 1 } }, name = "user_task_started_at" },
    })
end

---按条件使用 MongoDB `$unset` 彻底删除指定字段（并可选同时 `$set` 其他字段），`upsert = false, multi = false`。
---用于按 `exec_id` 条件清零 `codex.active_exec` 等需要真删字段而非置空的场景。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@param unset_fields table
---@param set_fields table?
---@return integer matched
---@return integer? modified
function Database:clear_field_if(_, collection, filter, unset_fields, set_fields)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "clear_field_if 过滤条件必须是非空 table")
    assert(type(unset_fields) == "table" and next(unset_fields) ~= nil, "clear_field_if 待清除字段必须是非空 table")
    local unset_doc = {}
    for key, value in pairs(unset_fields) do
        if type(key) == "number" then
            assert(type(value) == "string" and value ~= "", "clear_field_if 字段名必须是非空字符串")
            unset_doc[value] = ""
        else
            assert(type(key) == "string" and key ~= "", "clear_field_if 字段名必须是非空字符串")
            unset_doc[key] = ""
        end
    end
    assert(next(unset_doc) ~= nil, "clear_field_if 缺少有效的待清除字段")
    local update_doc = { ["$unset"] = unset_doc }
    if set_fields ~= nil then
        assert(type(set_fields) == "table", "clear_field_if set_fields 必须是 table")
        if next(set_fields) ~= nil then
            update_doc["$set"] = set_fields
        end
    end
    return self:write("update", collection, "updates", {
        q = filter,
        u = update_doc,
        upsert = false,
        multi = false,
    })
end

---同一条记录可以重试，内容冲突由唯一主键拒绝。
function Database:append_once(_, collection, document)
    return self:write("update", collection, "updates",
        { q = document, u = { ["$setOnInsert"] = { schema_version = document.schema_version } }, upsert = true })
end

function Database:delete_session(_, collection, user, session)
    assert(collection == "history" and type(user) == "string" and user ~= "" and type(session) == "string"
        and session ~= "", "会话归属无效")
    self:write("delete", "history", "deletes", { q = { user_id = user, session_id = session }, limit = 0 })
    return self:write("delete", "sessions", "deletes",
        { q = { _id = user .. "/" .. session, user_id = user, session_id = session }, limit = 1 })
end

---按严格递增 seq 区间逐条复制父会话历史事件到新分叉会话（避免单文档 16 MiB 上限与压缩后丢失早期上下文）。
---@param _ base.CommandContext
---@param user_id string
---@param src_session_id string
---@param dst_session_id string
---@param from_seq integer
---@param to_seq integer
---@return integer copied
function Database:clone_history(_, user_id, src_session_id, dst_session_id, from_seq, to_seq)
    assert(type(user_id) == "string" and user_id ~= "", "用户标识无效")
    assert(type(src_session_id) == "string" and src_session_id ~= "", "源会话标识无效")
    assert(type(dst_session_id) == "string" and dst_session_id ~= "" and dst_session_id ~= src_session_id,
        "目标会话标识无效")
    from_seq = math.tointeger(from_seq)
    to_seq = math.tointeger(to_seq)
    assert(from_seq and to_seq and from_seq >= 1 and to_seq >= from_seq, "复制序号范围无效")

    local filter = {
        user_id = user_id,
        session_id = src_session_id,
        seq = { ["$gte"] = from_seq, ["$lte"] = to_seq },
    }
    local cursor = self.get_collection(self.db, "history")
        :find(filter)
        :sort(bson.encode_order("seq", 1))
    local _guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _guard

    local expected = from_seq
    local copied = 0
    while cursor:hasNext() do
        local row = cursor:next()
        assert(math.tointeger(row.seq) == expected, "源会话历史序号不连续")
        local copy = {
            _id = user_id .. "/" .. dst_session_id .. "/" .. expected,
            user_id = user_id,
            session_id = dst_session_id,
            seq = expected,
            schema_version = row.schema_version,
            kind = row.kind,
            created_at = row.created_at,
            payload = row.payload,
        }
        if row.session_schema_version ~= nil then
            copy.session_schema_version = row.session_schema_version
        end
        if row.search_text ~= nil then
            copy.search_text = row.search_text
        end
        if row.rewind_to ~= nil then
            copy.rewind_to = row.rewind_to
        end
        if row.scope ~= nil then
            copy.scope = row.scope
        end
        assert(self:append_once(nil, "history", copy) == 1, "复制历史事件写入未确认")
        expected = expected + 1
        copied = copied + 1
    end
    assert(copied == (to_seq - from_seq + 1), "源会话历史记录数量不完整")
    return copied
end

---按 created_at 倒序检索当前用户的有效会话历史正文（通过部分索引 1 次查出重发记录，跳过作废序号且不计预算），
---并按 session_id 去重合并会话元数据。
---@param _ base.CommandContext
---@param user_id string
---@param query string
---@param limit integer?
---@param scope string?
---@return table[]
function Database:search_history(_, user_id, query, limit, scope)
    assert(type(user_id) == "string" and user_id ~= "", "用户标识无效")
    if scope ~= nil and scope ~= "" then
        assert(scope == "chat" or scope == "workbench", "无效的搜索范围 scope")
    else
        scope = nil
    end
    if type(query) ~= "string" then return {} end
    local trimmed = query:match("^%s*(.-)%s*$")
    if trimmed == "" or #trimmed > 256 or not utf8.len(trimmed) then return {} end
    local cap = math.min(math.max(math.tointeger(limit) or 20, 1), 50)

    local history_col = self.get_collection(self.db, "history")
    local rewind_rows = self.collect(history_col:find({
        user_id = user_id,
        rewind_to = { ["$exists"] = true },
    }, { session_id = 1, seq = 1, rewind_to = 1, _id = 0 }))
    local rewinds_by_session = {}
    for _, row in ipairs(rewind_rows) do
        local sid = type(row.session_id) == "string" and row.session_id or nil
        if sid then
            local list = rewinds_by_session[sid]
            if not list then
                list = {}
                rewinds_by_session[sid] = list
            end
            list[#list + 1] = { seq = row.seq, rewind_to = row.rewind_to }
        end
    end
    local ranges_by_session = {}
    local corrupted_sessions = {}
    for sid, list in pairs(rewinds_by_session) do
        local ranges, rw_err = RewindFilter.compute_ranges(list)
        if ranges then
            ranges_by_session[sid] = ranges
        else
            corrupted_sessions[sid] = true
            log.failure("agent.database", "search_history_rewind user=" .. user_id .. " session=" .. sid, rw_err)
        end
    end

    local pattern = escape_regex(trimmed)
    local filter = {
        user_id = user_id,
        search_text = { ["$regex"] = pattern, ["$options"] = "i" },
    }
    if scope then
        filter.scope = scope
    end
    local projection = { session_id = 1, seq = 1, created_at = 1, search_text = 1, _id = 0 }
    -- 只按 created_at 倒序排序，直接复用 user_scope_created_at_desc / user_created_at_desc 索引零排序流式读取；
    -- limit(5000) 限制匹配文档返回上限（非全表扫描上限），低命中率冷门词仍可能扫描该用户全部历史。
    local cursor = history_col
        :find(filter, projection)
        :sort(bson.encode_order("created_at", -1))
        :limit(SEARCH_RAW_SCAN_LIMIT)
    local _guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _guard

    local raw_hits, seen, matched_meta_ids = {}, {}, {}
    local valid_scanned = 0
    while cursor:hasNext() do
        local row = cursor:next()
        local sid = type(row.session_id) == "string" and row.session_id or nil
        local seq = math.tointeger(row.seq)
        if sid and not corrupted_sessions[sid] then
            local ranges = ranges_by_session[sid]
            local effective = (not ranges) or (seq ~= nil and RewindFilter.is_effective(ranges, seq))
            if effective then
                valid_scanned = valid_scanned + 1
                if not seen[sid] then
                    seen[sid] = true
                    matched_meta_ids[#matched_meta_ids + 1] = user_id .. "/" .. sid
                    raw_hits[#raw_hits + 1] = {
                        session_id = sid,
                        matched_at = math.tointeger(row.created_at) or 0,
                        snippet = make_snippet(type(row.search_text) == "string" and row.search_text or "", trimmed),
                    }
                    if #raw_hits >= cap then break end
                end
                if valid_scanned >= SEARCH_SCAN_LIMIT then break end
            end
        end
    end
    if #raw_hits == 0 then return {} end

    local meta_rows = self.collect(self.get_collection(self.db, "sessions"):find({
        _id = { ["$in"] = matched_meta_ids },
        user_id = user_id,
    }, { session_id = 1, title = 1, cloud_project = 1, project_id = 1, scope = 1, _id = 0 }))
    local meta_by_id = {}
    for _, row in ipairs(meta_rows) do
        if type(row.session_id) == "string" then
            meta_by_id[row.session_id] = row
        end
    end
    local hits = {}
    for _, hit in ipairs(raw_hits) do
        local meta = meta_by_id[hit.session_id]
        local meta_scope = meta and (type(meta.scope) == "string" and meta.scope ~= "" and meta.scope or "chat") or nil
        if meta and (not scope or meta_scope == scope) then
            hits[#hits + 1] = {
                session_id = hit.session_id,
                title = type(meta.title) == "string" and meta.title ~= "" and meta.title or "会话",
                cloud_project = type(meta.cloud_project) == "string" and meta.cloud_project or "",
                project_id = type(meta.project_id) == "string" and meta.project_id or "",
                snippet = hit.snippet,
                matched_at = hit.matched_at,
            }
        end
    end
    return hits
end

local RECOVERY_SOURCES = {
    {
        collection = "workflow_tasks",
        base_filter = function()
            return { status = { ["$in"] = { "running", "cooling_down", "queued" } } }
        end,
    },
    {
        collection = "workflow_tasks",
        base_filter = function()
            return { pending_op = { ["$exists"] = true } }
        end,
    },
    {
        collection = "workflow_projects",
        base_filter = function()
            return { pending_op = { ["$exists"] = true } }
        end,
    },
    {
        collection = "workflow_proposals",
        base_filter = function()
            return { pending_op = { ["$exists"] = true } }
        end,
    },
}

---按 4 个带索引来源分批扫描开机需要恢复工作台编排或未完成 pending_op 的用户（按批去重、零全表加载）。
---@param _ base.CommandContext
---@param cursor table? { source: integer, after_id?: string }
---@param batch_size integer?
---@return { users: { user_id: string, username: string }[], next_cursor: table? }
function Database:scan_workflow_recovery_batch(_, cursor, batch_size)
    local cap = math.min(math.max(math.tointeger(batch_size) or 100, 1), 500)
    local src_idx = (type(cursor) == "table" and math.tointeger(cursor.source)) or 1
    local after_id = (type(cursor) == "table" and type(cursor.after_id) == "string" and cursor.after_id ~= "")
        and cursor.after_id or nil
    if src_idx < 1 then src_idx = 1 end

    local users = {}
    local seen_users = {}
    local next_cursor = nil

    while src_idx <= #RECOVERY_SOURCES and #users < cap do
        local src = RECOVERY_SOURCES[src_idx]
        local filter = src.base_filter()
        if after_id then
            filter._id = { ["$gt"] = after_id }
        end
        local col = self.get_collection(self.db, src.collection)
        local doc_cursor = col
            :find(filter, { _id = 1, user_id = 1, username = 1 })
            :sort(bson.encode_order("_id", 1))
            :limit(cap * 2)
        local _guard <close> = setmetatable({ cursor = doc_cursor }, CURSOR_GUARD_MT)
        local _ = _guard

        local count_in_page = 0
        local last_id = after_id
        local hit_cap = false
        while doc_cursor:hasNext() do
            local row = doc_cursor:next()
            count_in_page = count_in_page + 1
            if type(row._id) == "string" then
                last_id = row._id
            end
            local uid = type(row.user_id) == "string" and row.user_id or ""
            local uname = type(row.username) == "string" and row.username or ""
            if uid ~= "" and uname ~= "" and not seen_users[uid] then
                seen_users[uid] = true
                users[#users + 1] = { user_id = uid, username = uname }
                if #users >= cap then
                    hit_cap = true
                    break
                end
            end
        end

        if hit_cap then
            next_cursor = { source = src_idx, after_id = last_id }
            break
        elseif count_in_page >= cap * 2 and last_id and last_id ~= after_id then
            after_id = last_id
        else
            src_idx = src_idx + 1
            after_id = nil
        end
    end

    if not next_cursor and src_idx <= #RECOVERY_SOURCES then
        next_cursor = { source = src_idx, after_id = after_id }
    end
    return {
        users = users,
        next_cursor = next_cursor,
    }
end

local VALID_PURPOSES = {
    main = true,
    permission = true,
    compaction = true,
    title = true,
    ai_review = true,
    subagent = true,
    monitor = true,
    workflow = true,
}

---@param value any
---@return integer
local function non_negative_int(value)
    local n = tonumber(value)
    if not n or n ~= n or n < 0 then return 0 end
    return math.floor(n)
end

---@param acc table
---@param row table
local function add_usage_bucket(acc, row)
    acc.input_tokens = acc.input_tokens + non_negative_int(row.input_tokens)
    acc.cached_tokens = acc.cached_tokens + non_negative_int(row.cached_tokens)
    acc.output_tokens = acc.output_tokens + non_negative_int(row.output_tokens)
    acc.requests = acc.requests + non_negative_int(row.requests)
end

local function new_usage_bucket()
    return { input_tokens = 0, cached_tokens = 0, output_tokens = 0, requests = 0 }
end

---按日累加 Token 用量，并同步 $set username 供管理员排行展示（调用方须保证不重试防重复累加）。
---@param _ base.CommandContext
---@param entry table
---@return integer
function Database:inc_usage(_, entry)
    assert(type(entry) == "table", "用量记录必须是 table")
    local date = entry.date
    local user_id = entry.user_id
    local username = type(entry.username) == "string" and entry.username or ""
    local model = entry.model
    local purpose = entry.purpose
    assert(type(date) == "string" and date:match("^%d%d%d%d%-%d%d%-%d%d$"), "用量日期格式无效")
    assert(type(user_id) == "string" and user_id ~= "", "用户标识无效")
    assert(type(model) == "string" and model ~= "", "模型标识无效")
    assert(type(purpose) == "string" and VALID_PURPOSES[purpose], "用量用途无效")

    local input_tokens = non_negative_int(entry.input_tokens)
    local cached_tokens = non_negative_int(entry.cached_tokens)
    local output_tokens = non_negative_int(entry.output_tokens)
    local requests = math.max(1, non_negative_int(entry.requests))
    local id = date .. "/" .. user_id .. "/" .. model .. "/" .. purpose
    return self:write("update", "usage_daily", "updates", {
        q = { _id = id },
        u = {
            ["$inc"] = {
                input_tokens = input_tokens,
                cached_tokens = cached_tokens,
                output_tokens = output_tokens,
                requests = requests,
            },
            ["$set"] = {
                username = username,
                updated_at = non_negative_int(entry.updated_at),
            },
            ["$setOnInsert"] = {
                schema_version = 1,
                date = date,
                user_id = user_id,
                model = model,
                purpose = purpose,
            },
        },
        upsert = true,
    })
end

---按时间范围与视角聚合 usage_daily，在数据库服务侧完成聚合以减少跨服务数据量。
---@param _ base.CommandContext
---@param opts table?
---@return table
function Database:query_usage(_, opts)
    opts = type(opts) == "table" and opts or {}
    local filter = {}
    if type(opts.user_id) == "string" and opts.user_id ~= "" then
        filter.user_id = opts.user_id
    end
    if type(opts.since_date) == "string" and opts.since_date:match("^%d%d%d%d%-%d%d%-%d%d$") then
        filter.date = { ["$gte"] = opts.since_date }
    end
    local include_users = opts.include_users == true
    local projection = {
        user_id = 1,
        username = 1,
        model = 1,
        purpose = 1,
        input_tokens = 1,
        cached_tokens = 1,
        output_tokens = 1,
        requests = 1,
        updated_at = 1,
        _id = 0,
    }
    local cursor = self.get_collection(self.db, "usage_daily"):find(filter, projection)
    local _guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _guard

    local total = new_usage_bucket()
    local by_model_map, by_purpose_map, by_user_map = {}, {}, {}
    while cursor:hasNext() do
        local row = cursor:next()
        add_usage_bucket(total, row)
        local model = type(row.model) == "string" and row.model ~= "" and row.model or "unknown"
        local m_bucket = by_model_map[model]
        if not m_bucket then
            m_bucket = new_usage_bucket()
            by_model_map[model] = m_bucket
        end
        add_usage_bucket(m_bucket, row)

        local purpose = type(row.purpose) == "string" and row.purpose ~= "" and row.purpose or "main"
        local p_bucket = by_purpose_map[purpose]
        if not p_bucket then
            p_bucket = new_usage_bucket()
            by_purpose_map[purpose] = p_bucket
        end
        add_usage_bucket(p_bucket, row)

        if include_users and type(row.user_id) == "string" and row.user_id ~= "" then
            local u_entry = by_user_map[row.user_id]
            if not u_entry then
                u_entry = {
                    user_id = row.user_id,
                    username = type(row.username) == "string" and row.username or "",
                    updated_at = non_negative_int(row.updated_at),
                    usage = new_usage_bucket(),
                }
                by_user_map[row.user_id] = u_entry
            else
                local row_updated = non_negative_int(row.updated_at)
                if type(row.username) == "string" and row.username ~= ""
                    and (u_entry.username == "" or row_updated >= u_entry.updated_at) then
                    u_entry.username = row.username
                    u_entry.updated_at = row_updated
                end
            end
            add_usage_bucket(u_entry.usage, row)
        end
    end

    local function usage_weight(u)
        return (u.input_tokens or 0) + (u.output_tokens or 0)
    end

    local by_model = {}
    for key, usage in pairs(by_model_map) do
        by_model[#by_model + 1] = { key = key, label = key, usage = usage }
    end
    table.sort(by_model, function(a, b)
        local wa, wb = usage_weight(a.usage), usage_weight(b.usage)
        return wa > wb or (wa == wb and a.key < b.key)
    end)

    local by_purpose = {}
    for key, usage in pairs(by_purpose_map) do
        by_purpose[#by_purpose + 1] = { key = key, label = key, usage = usage }
    end
    table.sort(by_purpose, function(a, b)
        local wa, wb = usage_weight(a.usage), usage_weight(b.usage)
        return wa > wb or (wa == wb and a.key < b.key)
    end)

    local by_user = {}
    if include_users then
        for _, item in pairs(by_user_map) do
            by_user[#by_user + 1] = {
                user_id = item.user_id,
                username = item.username ~= "" and item.username or item.user_id,
                usage = item.usage,
            }
        end
        table.sort(by_user, function(a, b)
            local wa, wb = usage_weight(a.usage), usage_weight(b.usage)
            return wa > wb or (wa == wb and a.user_id < b.user_id)
        end)
    end

    return {
        total = total,
        by_model = by_model,
        by_purpose = by_purpose,
        by_user = by_user,
    }
end

return Database
