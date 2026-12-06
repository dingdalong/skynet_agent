local bson = require("bson")
local class = require("class")
local Base = require("database.base")

---@class agent.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    append_once = true,
    delete_session = true,
}, { __index = Base.commands })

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

return Database
