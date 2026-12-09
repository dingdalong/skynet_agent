local class = require("class")
local Base = require("database.base")

---@class database.App : database.Base
local Database = setmetatable(class(), { __index = Base })

-- 应用库的默认集合：App Center 开通专属库时创建，应用节点启动时确认可写。
Database.initial_collection = "_app_center"
Database.commands = setmetatable({}, { __index = Base.commands })

return Database
