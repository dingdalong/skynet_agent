local error_code = require("error_code")
local config = require("etc.cfg")
local frame = require("network.frame")
local rpc = require("rpc")
local protobuf = require("helper.protobuf")

require("node").init(function(node)
    local app = config.application
    assert(frame.valid_app(app.id) and app.schema, "缺少应用节点配置")
    node:launch("database", 1, nil, ".database")
    protobuf.load(config.protocol.agent_gateway_schema_dir, app.schema)
    local workers = node:launch("app." .. app.id:gsub("-", "_"), app.instances)
    if app.id == "agent" and config.agent.tools.project_containers and config.agent.tools.web_host_port
        and require("lfs").attributes("/run/skynet-web-host", "mode") == "directory" then
        node:launch("app.agent.web_host_bridge", 1, { port = config.agent.tools.web_host_port }, ".web_host_bridge")
    end
    local endpoint = node:launch("app_endpoint", 1, { app = app.id, workers = workers }, ".app_endpoint")[1]
    local _, port = require("network.nodes").open(0)
    require("log").info("app", "listen", "app=%s endpoint=127.0.0.1:%d", app.id, port)
    assert(rpc.call(endpoint, "announce", port) == error_code.succ)
end)
