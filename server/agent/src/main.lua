require("platform.app_host").start(function(node)
    local config = require("etc.cfg").agent
    local Workspace = require("agent.workspace")
    local log = require("log")
    if config and config.tools and config.tools.workspace_root then
        local ok, err = pcall(Workspace.clean_tmp, config.tools.workspace_root)
        if not ok then
            log.failure("agent", "clean_tmp", err)
        end
    end
    node:launch("llm_limiter", 1, nil, ".llm_limiter")
    node:launch("ai_reviewer", 1, nil, ".ai_reviewer")
end)
