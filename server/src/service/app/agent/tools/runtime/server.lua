local class = require("class")
local json = require("cjson")
local native = require("agent_process")
local filesystem = require("agent_filesystem")
local skynet = require("skynet")
local socket = require("skynet.socket")
local sandbox = require("agent.sandbox")
local project = require("agent.prompts.project")
local log = require("log")

---@class agent.tools.runtime.Server
---@field root string
---@field config agent.ToolConfig
---@field owner agent.session.AgentSession?
---@field session_id string
---@field processes table<string, table>
---@field sequence integer
---@field closed boolean
---@field launcher string
local Server = class()

function Server:ctor(options)
    self.root, self.config = options.workspace, options.tools
    self.container_project = options.container_project
    assert(not self.config.project_containers or self.container_project, "云端执行缺少项目绑定")
    self.owner, self.session_id = options.owner, options.session_id
    self.processes, self.sequence, self.closed, self.browser_used = {}, 0, false, false
    self.launcher = assert(filesystem.realpath("bin/process_launcher"))
    log.info("agent.tools.runtime.server", "init", "session=%s sandbox=%s max_processes=%d timeout_ms=%d",
        self.session_id, sandbox.platform(), self.config.max_processes, self.config.timeout_ms)
end

-- 准备和执行在同一容器解析路径；控制进程只持有项目定位信息。
function Server:project_result(task, run)
    local record = { output = "", internal = true }
    local process = self:start({}, self.root, false, "use_default", self.config.timeout_ms, run, record, nil, nil, task)
    while not process.done do skynet.sleep(1) end
    assert(not run.cancelled, "任务已取消")
    assert(process.exit_code == 0 and not process.truncated, "项目执行环境不可用")
    local result = json.decode(process.pending)
    if task.kind ~= "patch" then assert(result.ok ~= false, result.error) end
    return result
end

local b64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local b64_lookup = {}
for index = 1, #b64_alphabet do
    b64_lookup[b64_alphabet:byte(index)] = index - 1
end

local function decode_base64(text)
    assert(type(text) == "string" and #text <= 1024 * 1024, "二进制数据过大或无效")
    local cleaned = text:gsub("%s+", "")
    assert(#cleaned % 4 == 0, "Base64 数据长度无效")
    local out = {}
    for index = 1, #cleaned, 4 do
        local a = assert(b64_lookup[cleaned:byte(index)], "Base64 字符无效")
        local b = assert(b64_lookup[cleaned:byte(index + 1)], "Base64 字符无效")
        local c3, c4 = cleaned:byte(index + 2), cleaned:byte(index + 3)
        local c = c3 == 61 and 0 or assert(b64_lookup[c3], "Base64 字符无效")
        local d = c4 == 61 and 0 or assert(b64_lookup[c4], "Base64 字符无效")
        local combined = (a << 18) | (b << 12) | (c << 6) | d
        out[#out + 1] = string.char((combined >> 16) & 0xff)
        if c3 ~= 61 then out[#out + 1] = string.char((combined >> 8) & 0xff) end
        if c4 ~= 61 then out[#out + 1] = string.char(combined & 0xff) end
    end
    return table.concat(out)
end

function Server:write_workspace_binary(relative, base64_data, run)
    if self.container_project then
        return self:project_result({ kind = "write_binary", path = relative, data_base64 = base64_data }, run)
    end
    local workspace = require("agent.workspace")
    local resolved = workspace.resolve(relative, self.root)
    assert(workspace.inside(resolved, self.root) and resolved ~= self.root, "截图保存路径超出当前项目")
    local parent = resolved:match("^(.*)/[^/]+$")
    if parent and parent ~= self.root then workspace.mkdir(parent) end
    local bytes = decode_base64(base64_data)
    filesystem.atomic_write(resolved, bytes, false)
    return { ok = true, path = relative, bytes = #bytes }
end

function Server:browser(task, run, record)
    if not self.container_project then
        if type(self.config.browser_handler) == "function" then
            return self.config.browser_handler(task, run, record)
        end
        return { ok = false, error = "浏览器执行环境未启用" }
    end
    local timeout = math.min(task.timeout_ms or 60000, self.config.timeout_ms or 300000)
    local internal = { output = "", internal = true }
    local process = self:start({}, self.root, false, "use_default", timeout, run, internal, nil, nil, task)
    record.process_id = process.id
    if task.action == "close" then
        self.browser_used = false
    else
        self.browser_used = true
    end
    while not process.done do skynet.sleep(1) end
    if run.cancelled then return { ok = false, error = "任务已停止" } end
    if process.timed_out then return { ok = false, error = "浏览器操作超时" } end
    assert(process.exit_code == 0 and not process.truncated, "浏览器执行环境不可用")
    local ok, decoded = pcall(json.decode, process.pending)
    assert(ok and type(decoded) == "table", "浏览器执行环境不可用")
    return decoded
end

function Server:project(run, max_bytes)
    if self.container_project then return self:project_result({ kind = "project", max_bytes = max_bytes }, run) end
    return project.load(self.root, max_bytes)
end

function Server:prepare(tool, action, run)
    if self.container_project and action.name == "exec_command" then
        assert(action.args.cmd:match("%S") and #action.args.cmd <= 65536, "命令为空或过长")
        action.cwd = self:project_result({ kind = "cwd", cwd = action.args.workdir or "." }, run).cwd
    elseif self.container_project and action.name == "apply_patch" then
        action.paths = self:project_result({ kind = "prepare_patch", patch = action.args.patch }, run).changed_files
    else
        tool.prepare(action, self)
    end
    return action
end

function Server:execute(tool, action, run, record)
    if self.container_project and action.name == "apply_patch" then
        local result = self:project_result({ kind = "patch", patch = action.args.patch }, run)
        record.changed_files, record.error = result.changed_files or {}, result.error
        record.status = result.ok == false and "failed" or "completed"
        return result
    end
    return tool.execute(action, self, run, record)
end

function Server:publish(process)
    if self.owner and not process.record.internal then self.owner:_on_tool_update(process.message_id, process.record) end
end

local function text_bytes(bytes, final)
    local output, index = {}, 1
    while index <= #bytes do
        local first = bytes:byte(index)
        local length = first < 128 and 1 or first >= 194 and first <= 223 and 2
            or first >= 224 and first <= 239 and 3 or first >= 240 and first <= 244 and 4 or 1
        if index + length - 1 > #bytes and not final then break end
        local value = bytes:sub(index, index + length - 1)
        if utf8.len(value) then output[#output + 1] = value else output[#output + 1] = "�" end
        index = index + length
    end
    return table.concat(output):gsub("[%z\1-\8\11\12\14-\31\127]", ""), bytes:sub(index)
end

function Server:_append(process, bytes)
    process.dirty = true
    local cap = self.config.max_output_bytes
    process.pending = process.pending .. bytes
    if #process.pending > cap then
        process.pending = process.pending:sub(-cap)
        process.truncated = true
    end
    process.record.output = (process.record.output .. bytes):sub(-32768)
    -- Truncation may split a code point; normalize only the retained tail.
    process.record.output = text_bytes(process.record.output, true)
    process.record.truncated = process.truncated or #process.pending > 32768
    if skynet.now() - process.published_at >= 10 then
        process.published_at = skynet.now()
        self:publish(process)
    end
end

function Server:_read(process, id)
    local pending = ""
    local ok, err = pcall(function()
        while true do
            local bytes = socket.read(id)
            if not bytes then break end
            local text
            text, pending = text_bytes(pending .. bytes, false)
            self:_append(process, text)
        end
        if pending ~= "" then self:_append(process, text_bytes(pending, true)) end
    end)
    if not ok then log.failure("agent.tools.runtime.server", "read session=" .. process.id, err) end
    local closed, close_error = pcall(socket.close, id)
    if not closed then log.failure("agent.tools.runtime.server", "close fd=" .. tostring(id), close_error) end
    process.readers = process.readers - 1
end

function Server:_watch(process)
    while process.exit_code == nil do
        if skynet.now() >= process.deadline and not process.stopping then
            process.record.error, process.timed_out = "命令执行超时", true
            self:terminate(process.id)
        end
        if process.dirty and skynet.now() - process.published_at >= 10 then
            process.dirty, process.published_at = false, skynet.now()
            self:publish(process)
        end
        process.exit_code = process.handle:poll()
        if process.exit_code == nil then skynet.sleep(1) end
    end
    while process.readers > 0 do skynet.sleep(1) end
    process.done = true
    process.record.exit_code = process.exit_code
    process.record.status = (process.timed_out or process.start_failed) and "failed" or process.stopping and "cancelled"
        or process.exit_code == 0 and "completed" or "failed"
    if process.exit_code ~= 0 then
        log.info("agent.tools.runtime.server", "exit", "process=%s mode=%s code=%d status=%s",
            process.id, process.mode or "use_default", process.exit_code, process.record.status)
    end
    process.handle:close()
    if process.cleanup_path then os.remove(process.cleanup_path) end
    self:publish(process)
end

function Server:spawn(argv, cwd, tty, mode, timeout, dependencies, extra_env, task)
    if self.container_project then
        task = task or {
            kind = "shell",
            argv = argv,
            cwd = cwd,
            mode = mode,
            tty = tty,
            ports = self.config.tcp_ports or "53,80,443"
        }
        task.timeout = timeout
        local input = filesystem.temporary_file(json.encode({
            directory = self.container_project.directory,
            project_id = self.container_project.project_id,
            project_name = self.container_project.project_name,
            task = task
        }))
        local ok, handle = pcall(native.spawn, self.launcher, "/", {
            "/opt/skynet/server/bin/lua", "/opt/skynet/server/deploy/project/client.lua", input
        }, { "PATH=/usr/bin:/bin" }, tty)
        if not ok then
            os.remove(input); error(handle, 0)
        end
        return handle, input
    end
    local env = sandbox.environment(self.root)
    for _, value in ipairs(extra_env or {}) do env[#env + 1] = value end
    if mode ~= "require_escalated" then
        argv = sandbox.command(argv, self.root, dependencies, self.config)
    end
    return native.spawn(self.launcher, cwd, argv, env, tty)
end

function Server:start(argv, cwd, tty, mode, timeout, run, record, dependencies, extra_env, task)
    assert(not self.closed, "工具执行器已经关闭")
    local active, count = 0, 0
    for id, process in pairs(self.processes) do
        count = count + 1
        if not process.done then active = active + 1 elseif count > 64 then self.processes[id] = nil end
    end
    assert(active < self.config.max_processes, "会话运行进程数量已达上限")
    local handle, input = self:spawn(argv, cwd, tty, mode, timeout, dependencies, extra_env, task)
    self.sequence = self.sequence + 1
    local id = self.session_id .. ":" .. self.sequence
    local output, errors = handle:fds()
    local process = {
        id = id,
        handle = handle,
        cleanup_path = input,
        tty = tty,
        mode = mode,
        argv = argv,
        cwd = cwd,
        pending = "",
        record = record,
        message_id = run.message_id,
        published_at = skynet.now(),
        deadline = skynet.now() + math.ceil(timeout / 10),
        readers = 0
    }
    self.processes[id] = process
    run.executions[id] = self
    record.process_id, record.status = id, "running"
    local attached, attach_error = pcall(function()
        process.output_id = socket.bind(output)
        process.readers = process.readers + 1
        skynet.fork(function() self:_read(process, process.output_id) end)
        if errors then
            process.error_id = socket.bind(errors)
            process.readers = process.readers + 1
            skynet.fork(function() self:_read(process, process.error_id) end)
        end
    end)
    if not attached then
        process.start_failed, record.error = true, "进程 I/O 接入失败"
        self:terminate(id)
    end
    skynet.fork(function() self:_watch(process) end)
    if not attached then error(attach_error, 0) end
    self:publish(process)
    return process
end

function Server:get(id)
    return assert(self.processes[id], "执行会话不存在或不属于当前聊天会话")
end

function Server:collect(process, duration, max_tokens, input)
    if input and input ~= "" then
        assert(not process.done and process.tty, "执行会话输入已关闭，交互命令请使用 tty=true")
        assert(socket.write(process.output_id, input), "写入终端失败")
    end
    local deadline = skynet.now() + math.ceil(duration / 10)
    repeat
        if process.done then break end
        skynet.sleep(1)
    until skynet.now() >= deadline
    local output = process.pending
    process.pending = ""
    local cap = math.min(65536, max_tokens * 4)
    local truncated = process.truncated or #output > cap
    if #output > cap then output = output:sub(1, cap // 2) .. "\n… 输出已截断 …\n" .. output:sub(-cap // 2) end
    output = text_bytes(output, true)
    self:publish(process)
    return {
        session_id = not process.done and process.id or nil,
        output = output,
        exit_code = process.exit_code,
        truncated = truncated,
        error = process.record.error
    }
end

function Server:collect_result(process, action, record)
    local response = self:collect(process, action.wait_ms, action.max_tokens, action.args.chars)
    record.status = response.session_id and "running" or process.record.status
    record.exit_code, record.output = response.exit_code, response.output
    return response
end

function Server:terminate(id)
    local process = self.processes[id]
    if process and not process.done then
        process.stopping = true; process.handle:terminate()
    end
end

function Server:close()
    self.closed = true
    for id in pairs(self.processes) do self:terminate(id) end
    for _, process in pairs(self.processes) do while not process.done do skynet.sleep(1) end end
    if self.browser_used and self.container_project then
        self.browser_used = false
        local ok, input = pcall(filesystem.temporary_file, json.encode({
            directory = self.container_project.directory,
            project_id = self.container_project.project_id,
            project_name = self.container_project.project_name,
            task = { kind = "browser", session_id = self.session_id or "default", action = "close", timeout = 3000 }
        }))
        if ok and input then
            local spawned, handle = pcall(native.spawn, self.launcher, "/", {
                "/opt/skynet/server/bin/lua", "/opt/skynet/server/deploy/project/client.lua", input
            }, { "PATH=/usr/bin:/bin" }, false)
            if spawned and handle then
                local deadline = skynet.now() + 300
                while handle:poll() == nil and skynet.now() < deadline do skynet.sleep(1) end
                handle:terminate()
                handle:close()
            end
            os.remove(input)
        end
    end
end

return Server
