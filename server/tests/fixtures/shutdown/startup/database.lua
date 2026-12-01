local class = require("class")
local Database = class()
function Database:ctor() end

package.loaded.database = Database
require("service").start("database")
