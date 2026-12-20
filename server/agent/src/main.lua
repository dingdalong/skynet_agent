require("platform.app_host").start(function()
    local config = require("etc.cfg").agent
    local Workspace = require("agent.workspace")
    local log = require("log")
    if config and config.tools and config.tools.workspace_root then
        local ok, err = pcall(Workspace.clean_tmp, config.tools.workspace_root)
        if not ok then
            log.failure("agent", "clean_tmp", err)
        end
    end
end)
