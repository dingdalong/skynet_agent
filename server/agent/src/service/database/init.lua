local bson = require("bson")
local class = require("class")
local Base = require("database.base")

local SEARCH_SCAN_LIMIT = 500
local SEARCH_SNIPPET_BEFORE_CHARS = 24
local SEARCH_SNIPPET_AFTER_CHARS = 64

---@class agent.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    append_once = true,
    delete_session = true,
    search_history = true,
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
    local sessions = self.db:runCommand("createIndexes", "sessions", "indexes", {
        { key = { user_id = 1 }, name = "user_id" },
    }, "writeConcern", { w = 1, j = true })
    assert(sessions.ok == 1 and not sessions.writeConcernError, "无法创建会话元数据索引")
    self:ensure_collection(self.db, "history")
    local history = self.db:runCommand("createIndexes", "history", "indexes", {
        { key = bson.encode_order("user_id", 1, "session_id", 1, "_id", 1), name = "user_session_id" },
        { key = bson.encode_order("user_id", 1, "session_id", 1, "seq", 1), name = "user_session_seq" },
        { key = bson.encode_order("user_id", 1, "created_at", -1),          name = "user_created_at_desc" },
    }, "writeConcern", { w = 1, j = true })
    assert(history.ok == 1 and not history.writeConcernError, "无法创建会话历史索引")
    self:ensure_collection(self.db, "settings")
    local settings = self.db:runCommand("createIndexes", "settings", "indexes", {
        { key = { user_id = 1 }, name = "user_id" },
    }, "writeConcern", { w = 1, j = true })
    assert(settings.ok == 1 and not settings.writeConcernError, "无法创建用户设置索引")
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

---按 created_at 倒序检索当前用户的会话历史正文，并按 session_id 去重合并会话元数据。
---@param _ base.CommandContext
---@param user_id string
---@param query string
---@param limit integer?
---@return table[]
function Database:search_history(_, user_id, query, limit)
    assert(type(user_id) == "string" and user_id ~= "", "用户标识无效")
    if type(query) ~= "string" then return {} end
    local trimmed = query:match("^%s*(.-)%s*$")
    if trimmed == "" or #trimmed > 256 or not utf8.len(trimmed) then return {} end
    local cap = math.min(math.max(math.tointeger(limit) or 20, 1), 50)
    local pattern = escape_regex(trimmed)
    local filter = {
        user_id = user_id,
        search_text = { ["$regex"] = pattern, ["$options"] = "i" },
    }
    local projection = { session_id = 1, created_at = 1, search_text = 1, _id = 0 }
    local cursor = self.get_collection(self.db, "history")
        :find(filter, projection)
        :sort(bson.encode_order("created_at", -1, "seq", -1))
        :limit(SEARCH_SCAN_LIMIT)
    local _guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _guard

    local raw_hits, seen, matched_ids = {}, {}, {}
    while cursor:hasNext() do
        local row = cursor:next()
        local sid = type(row.session_id) == "string" and row.session_id or nil
        if sid and not seen[sid] then
            seen[sid] = true
            matched_ids[#matched_ids + 1] = sid
            raw_hits[#raw_hits + 1] = {
                session_id = sid,
                matched_at = math.tointeger(row.created_at) or 0,
                snippet = make_snippet(type(row.search_text) == "string" and row.search_text or "", trimmed),
            }
            if #raw_hits >= cap then break end
        end
    end
    if #raw_hits == 0 then return {} end

    local meta_rows = self.collect(self.get_collection(self.db, "sessions"):find({
        user_id = user_id,
        session_id = { ["$in"] = matched_ids },
    }, { session_id = 1, title = 1, cloud_project = 1, _id = 0 }))
    local meta_by_id = {}
    for _, row in ipairs(meta_rows) do
        if type(row.session_id) == "string" then
            meta_by_id[row.session_id] = row
        end
    end
    local hits = {}
    for _, hit in ipairs(raw_hits) do
        local meta = meta_by_id[hit.session_id]
        if meta then
            hits[#hits + 1] = {
                session_id = hit.session_id,
                title = type(meta.title) == "string" and meta.title ~= "" and meta.title or "会话",
                cloud_project = type(meta.cloud_project) == "string" and meta.cloud_project or "",
                snippet = hit.snippet,
                matched_at = hit.matched_at,
            }
        end
    end
    return hits
end

return Database
