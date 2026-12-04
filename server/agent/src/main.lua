require("app_host").start(function(node)
    local config = require("etc.cfg")
    if config.agent.tools.project_containers and config.agent.tools.web_host_port
        and require("lfs").attributes("/run/skynet-web-host", "mode") == "directory" then
        node:launch("agent.web_host_bridge", 1, { port = config.agent.tools.web_host_port }, ".web_host_bridge")
    end
end)
