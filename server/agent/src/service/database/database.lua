local class = require("class")
local Base = require("database.base")

---@class agent.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    delete_session = "delete_session",
}, { __index = Base.commands })

function Database:delete_session(_, collection, user, session)
    assert(collection == "history" and type(user) == "string" and user ~= "" and type(session) == "string"
        and session ~= "", "会话归属无效")
    return self:write("delete", collection, "deletes", { q = { user_id = user, session_id = session }, limit = 0 })
end

return Database
