local Manager = require("class")()
Manager.commands = { login = "login" }

function Manager:ctor() end

function Manager:login(_, name)
    return { ret = 1, identity = { username = name, user_id = "fixture-" .. name }, session = "fixture-session" }
end

package.loaded.user_manager = Manager
require("service").start("user_manager")
