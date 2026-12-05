local class = require("class")
local Base = require("database.base")

---@class agent.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    aggregate = true,
    append_once = true,
    delete_session = true,
}, { __index = Base.commands })

function Database:aggregate(_, collection, pipeline)
    return Base.collect(Base.get_collection(self.db, collection):aggregate(pipeline))
end

---同一条记录可以重试，内容冲突由唯一主键拒绝。
function Database:append_once(_, collection, document)
    return self:write("update", collection, "updates",
        { q = document, u = { ["$setOnInsert"] = { schema_version = document.schema_version } }, upsert = true })
end

function Database:delete_session(_, collection, user, session)
    assert(collection == "history" and type(user) == "string" and user ~= "" and type(session) == "string"
        and session ~= "", "会话归属无效")
    return self:write("delete", collection, "deletes", { q = { user_id = user, session_id = session }, limit = 0 })
end

return Database
