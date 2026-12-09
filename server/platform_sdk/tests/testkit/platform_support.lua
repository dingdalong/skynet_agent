local skynet = require("skynet")
local socket = require("skynet.socket")
local httpc = require("http.httpc")
local cjson = require("cjson")
local BaseSupport = require("testkit.support")

local M = setmetatable({}, { __index = BaseSupport })

function M.health(base_url)
    httpc.timeout = 500
    local status, body = httpc.get(base_url, "/health")
    M.equal(status, 200, "假模型健康检查失败")
    return cjson.decode(body)
end

---通过平台原生进程桥执行实际控制脚本，同时让出测试服务以接收 WebSocket 关闭事件。
---@param config table
---@param command string
---@param timeout_ticks? integer
---@param skip_center? boolean
---@return string
function M.control(config, command, timeout_ticks, skip_center)
    if command == "stop" and not skip_center then
        M.contains(M.console(18004, 'call .main "shutdown"'), "<CMD OK>")
        M.until_true(function()
            local fd = socket.open("127.0.0.1", 18004)
            if fd then
                socket.close(fd); return false
            end
            return true
        end, "应用中心应先排空应用并关闭", 2000)
    end
    local process_runner = require("helper.process_runner")
    local base_root = assert(skynet.getenv("base_root"), "缺少 base_root")
    local ok, stdout, stderr, code, timed_out = process_runner.exec_binary("/bin/sh",
        { base_root .. "deploy/console.sh", command, tostring(config.control_port) }, {
            skynet = skynet,
            cwd = ".",
            env = { PATH = "/usr/bin:/bin", LC_ALL = "C" },
            timeout_ms = (timeout_ticks or 1500) * 10,
        })
    local output = stdout .. stderr
    assert(not timed_out, "控制脚本执行超时: " .. command)
    M.equal(code, 0, "控制脚本失败:\n" .. output)
    assert(ok, "控制脚本失败:\n" .. output)
    return output
end

return M
