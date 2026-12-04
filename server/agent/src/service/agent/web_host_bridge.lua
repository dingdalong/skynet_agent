local class = require("class")
local skynet = require("skynet")
local native = require("agent_process")
local filesystem = require("agent_filesystem")
local log = require("log")

---@class agent.WebHostBridge
---@field handle userdata?
---@field port integer?
---@field socket_path string
---@field closing boolean
local WebHostBridge = class()

WebHostBridge.commands = {}

function WebHostBridge:ctor()
    self.handle = nil
    self.port = nil
    self.socket_path = "/run/skynet-web-host/web-host.sock"
    self.closing = false
end

---@param params { port: integer, socket_path: string? }
function WebHostBridge:init(params)
    self.port = assert(math.tointeger(params and params.port), "缺少 Web 宿主桥接端口")
    self.socket_path = (params and params.socket_path) or self.socket_path
    self:_spawn()
    skynet.fork(function() self:_watch() end)
    log.info("agent.web_host_bridge", "init", "socket=%s target=127.0.0.1:%d", self.socket_path, self.port)
end

function WebHostBridge:_spawn()
    local launcher = assert(filesystem.realpath("../server_template/bin/process_launcher"))
    self.handle = native.spawn(launcher, "/", {
        "/opt/skynet/server/server_template/bin/lua",
        "/opt/skynet/server/agent/deploy/project/web_host_bridge.lua",
        self.socket_path,
        tostring(self.port)
    }, { "PATH=/usr/bin:/bin", "SKYNET_BRIDGE_WATCH_STDIN=0" }, false)
end

function WebHostBridge:_watch()
    while not self.closing do
        if self.handle then
            local code = self.handle:poll()
            if code ~= nil then
                self.handle:close()
                self.handle = nil
                if not self.closing then
                    log.info("agent.web_host_bridge", "restart", "exit=%d target=127.0.0.1:%d", code, self.port)
                end
            end
        end
        if not self.handle and not self.closing then
            skynet.sleep(100)
            if not self.closing then
                local ok, err = pcall(self._spawn, self)
                if not ok then log.failure("agent.web_host_bridge", "spawn", err) end
            end
        else
            skynet.sleep(50)
        end
    end
end

function WebHostBridge:close()
    self.closing = true
    if self.handle then
        self.handle:terminate()
        local deadline = skynet.now() + 200
        while self.handle:poll() == nil and skynet.now() < deadline do
            skynet.sleep(1)
        end
        self.handle:close()
        self.handle = nil
    end
    os.remove(self.socket_path)
    return true
end

return WebHostBridge
