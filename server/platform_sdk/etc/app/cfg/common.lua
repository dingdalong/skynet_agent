local skynet = require("skynet")
local platform = require("platform.config")
local defaults = platform.defaults()

defaults.database = platform.app_database("database.base", skynet.getenv("start") == "app_main")
defaults.application = platform.application_defaults()
defaults.cluster = platform.app_cluster()

return defaults
