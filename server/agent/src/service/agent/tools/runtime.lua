local class = require("class")
local json = require("cjson")
local skynet = require("skynet")
local socket = require("skynet.socket")
local dns = require("helper.dns")
local crypto = require("helper.crypto")
local enum = require("enum")
local Run = require("agent.run")
local TaskFiles = require("agent.task_files")
local log = require("log")

local DEFAULT_SANDBOX_ADDR = "127.0.0.1:18091"
local DEFAULT_SANDBOX_TEMPLATE = "workspace"
local WIRE_LIMIT = 2 * 1024 * 1024
local MAX_FRAME_BYTES = 4 * 1024 * 1024
local SENTINEL_PREFIX = "SKYNET_EXEC_TERMINATED:"

local KIND_STDOUT = 1
local KIND_STDERR = 2
local KIND_EXIT = 3
local KIND_STDIN = 4
local KIND_META = 5
local KIND_ERROR = 6

---@class agent.tools.RuntimeWaiter
---@field id string
---@field priority "high"|"normal"
---@field co thread
---@field granted boolean
---@field cancelled boolean
---@field closed boolean

---@class agent.tools.Runtime
---@field new fun(self: agent.tools.Runtime, options: agent.Options): agent.tools.Runtime
---@field root string
---@field project_root string?
---@field config agent.ToolConfig
---@field skill_registry agent.SkillRegistry?
---@field app_release table?
---@field prompt_templates agent.PromptTemplates?
---@field app_id string
---@field binding table?
---@field owner agent.session.AgentSession?
---@field session_id string
---@field processes table<string, table>
---@field active_slots integer
---@field high_waiters agent.tools.RuntimeWaiter[]
---@field normal_waiters agent.tools.RuntimeWaiter[]
---@field waiters_by_id table<string, agent.tools.RuntimeWaiter>
---@field sequence integer
---@field closed boolean
---@field browser_used boolean
---@field browser_url string? 当前浏览器会话最近访问的页面 URL
local Runtime = class()

Runtime.PROJECT_TEMPLATES = {
    "workspace",
    "agy-rw",
    "agy-ro",
    "codex-rw",
    "codex-ro",
}

function Runtime.is_capacity_full_error(message)
    return type(message) == "string" and message:find("sandbox_capacity_full", 1, true) ~= nil
end

function Runtime.is_instance_destroyed_error(message)
    return type(message) == "string" and message:find("sandbox_instance_destroyed", 1, true) ~= nil
end

function Runtime.generate_nonce()
    return crypto.random_hex(16)
end

local function sanitized_error_tag(message)
    if Runtime.is_capacity_full_error(message) then
        return "sandbox_capacity_full"
    end
    if Runtime.is_instance_destroyed_error(message) then
        return "sandbox_instance_destroyed"
    end
    return "sandbox_error"
end

local function text_bytes(bytes, final)
    local output, index = {}, 1
    while index <= #bytes do
        local first = bytes:byte(index)
        local length = first < 128 and 1 or first >= 194 and first <= 223 and 2
            or first >= 224 and first <= 239 and 3 or first >= 240 and first <= 244 and 4 or 1
        if index + length - 1 > #bytes and not final then break end
        local value = bytes:sub(index, index + length - 1)
        if utf8.len(value) then output[#output + 1] = value else output[#output + 1] = "\u{FFFD}" end
        index = index + length
    end
    return table.concat(output):gsub("[%z\1-\8\11\12\14-\31\127]", ""), bytes:sub(index)
end

local function parse_endpoint(addr)
    local endpoint = addr or DEFAULT_SANDBOX_ADDR
    local host, raw_port = endpoint:match("^%[([%x:]+)%]:(%d+)$")
    if not host then
        host, raw_port = endpoint:match("^([^:%s]+):(%d+)$")
    end
    local port = raw_port and math.tointeger(raw_port) or nil
    assert(host and port and port >= 1 and port <= 65535, "沙盒管理器地址无效: " .. tostring(endpoint))
    return host, port
end

local function lease_key(binding)
    return tostring(binding.directory) .. ":" .. tostring(binding.project_id)
end

Runtime.project_lease_key = lease_key

local function encode_handshake(payload)
    local encoded = json.encode(payload)
    assert(#encoded <= 65536, "沙盒握手请求过长")
    return string.pack(">I4", #encoded) .. encoded
end

local function encode_stdin_frame(bytes)
    assert(#bytes <= MAX_FRAME_BYTES, "沙盒 stdin 帧过长")
    return string.pack(">BI4", KIND_STDIN, #bytes) .. bytes
end

local function encode_stdin_task(task)
    local encoded = json.encode(task)
    assert(#encoded <= WIRE_LIMIT, "项目请求过长")
    local inner = string.pack(">I4", #encoded) .. encoded
    return encode_stdin_frame(inner)
end

local function connect_sandbox(addr)
    local host, port = parse_endpoint(addr)
    local deadline = skynet.now() + 50
    local last_err = nil
    while true do
        local remaining = deadline - skynet.now()
        if remaining <= 0 then
            error(Run.error("runtime_unavailable", "沙盒执行环境不可用: " .. tostring(last_err or "timeout")), 0)
        end
        local ip, resolve_err = dns.resolve(host, { timeout_ticks = remaining })
        if ip then
            local sid, err = socket.open(ip, port)
            if sid then
                return sid
            end
            last_err = err
        else
            last_err = resolve_err
        end
        if skynet.now() < deadline then
            skynet.sleep(2)
        end
    end
end

local function read_exit_code(sid, timeout_ticks)
    local done, exit_code, err_message, meta = false, nil, nil, nil
    skynet.timeout(timeout_ticks, function()
        if not done then
            pcall(socket.shutdown, sid)
        end
    end)
    local ok, err = pcall(function()
        while true do
            local header = socket.read(sid, 5)
            if not header or #header < 5 then break end
            local kind, length = string.unpack(">BI4", header)
            if length > MAX_FRAME_BYTES then break end
            local data = length > 0 and socket.read(sid, length) or ""
            if length > 0 and (not data or #data < length) then break end
            if kind == KIND_META then
                local ok_m, decoded = pcall(json.decode, data)
                if ok_m and type(decoded) == "table" then
                    meta = decoded
                end
            elseif kind == KIND_EXIT then
                exit_code = data:byte(1) or 125
                break
            elseif kind == KIND_ERROR then
                err_message = data
                exit_code = 125
                break
            end
        end
    end)
    done = true
    pcall(socket.close, sid)
    if not ok then return nil, err, meta end
    return exit_code, err_message, meta
end

---经平台 Sandbox Manager 释放指定项目的单个沙盒模板。
---@param project table
---@param tools_config agent.ToolConfig?
---@param template_name string?
---@param custom_lease_key string?
function Runtime.release(project, tools_config, template_name, custom_lease_key)
    local cfg = type(tools_config) == "table" and tools_config or {}
    local sid = connect_sandbox(cfg.sandbox_addr)
    local packet = encode_handshake({
        op = "release",
        app_id = cfg.app_id or "agent",
        token = cfg.sandbox_token,
        template = template_name or cfg.sandbox_template or DEFAULT_SANDBOX_TEMPLATE,
        lease_key = custom_lease_key or lease_key(project),
        display_name = project and project.project_name or nil,
    })
    local ok, write_err = pcall(socket.write, sid, packet)
    if not ok or not write_err then
        pcall(socket.close, sid)
        error("无法发送项目沙盒释放请求", 0)
    end
    local code, err_msg = read_exit_code(sid, 6000)
    assert(code == 0, err_msg or "无法确认项目沙盒已释放，请重试")
end

---释放指定项目关联的全部沙盒模板（workspace + agy-rw/ro + codex-rw/ro）。
---@param project table
---@param tools_config agent.ToolConfig?
function Runtime.release_all(project, tools_config)
    for _, template_name in ipairs(Runtime.PROJECT_TEMPLATES) do
        Runtime.release(project, tools_config, template_name)
    end
end

---经平台 Sandbox Manager 按精确实例坐标 (template, lease_key, pod_name, pod_uid) 销毁并确认旧 Pod 彻底消失。
---@param params { template: string, lease_key: string, pod_name: string, pod_uid: string, display_name?: string }
---@param tools_config agent.ToolConfig?
---@return "confirmed_destroyed" | "unconfirmed" state, string? err
function Runtime.release_and_confirm(params, tools_config)
    if type(params) ~= "table"
        or type(params.template) ~= "string" or params.template == ""
        or type(params.lease_key) ~= "string" or params.lease_key == ""
        or type(params.pod_name) ~= "string" or params.pod_name == ""
        or type(params.pod_uid) ~= "string" or params.pod_uid == "" then
        return "unconfirmed", "invalid release_confirm params"
    end
    local cfg = type(tools_config) == "table" and tools_config or {}
    local ok_conn, sid = pcall(connect_sandbox, cfg.sandbox_addr)
    if not ok_conn or not sid then
        return "unconfirmed", tostring(sid or "sandbox manager unavailable")
    end
    local packet = encode_handshake({
        op = "release_confirm",
        app_id = cfg.app_id or "agent",
        token = cfg.sandbox_token,
        template = params.template,
        lease_key = params.lease_key,
        pod_name = params.pod_name,
        pod_uid = params.pod_uid,
        display_name = params.display_name,
    })
    local ok_w, written = pcall(socket.write, sid, packet)
    if not ok_w or not written then
        pcall(socket.close, sid)
        return "unconfirmed", "failed to send release_confirm"
    end
    local code, err_msg, meta = read_exit_code(sid, 3000)
    if code == 0 and type(meta) == "table" and meta.state == "confirmed_destroyed" then
        return "confirmed_destroyed", nil
    end
    local reason = (type(meta) == "table" and meta.error) or err_msg or "unconfirmed"
    return "unconfirmed", tostring(reason)
end

---两步握手公共实现：仅先发握手帧，读回 KIND_META 后同步调用持久化回调；
---任何失败或取消直接返回错误，由调用方关连且绝不发送 KIND_STDIN 执行载荷。
---@param sid integer
---@param handshake string
---@param opts table
---@return table? instance_meta, table? err_info
local function perform_two_step_handshake(sid, handshake, opts)
    local ok_hs, hs_written = pcall(socket.write, sid, handshake)
    if not ok_hs or not hs_written then
        return nil, {
            error_kind = "runtime_unavailable",
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = "沙盒握手发送失败",
        }
    end

    local meta_done = false
    local meta_timeout_ticks = math.max(100, math.ceil((opts.handshake_timeout_ms or 60000) / 10))
    skynet.timeout(meta_timeout_ticks, function()
        if not meta_done then
            pcall(socket.shutdown, sid)
        end
    end)

    local instance_meta = nil
    local meta_err_body = nil
    local ok_read_meta = pcall(function()
        local header = socket.read(sid, 5)
        if not header or #header < 5 then
            meta_err_body = "沙盒握手未返回实例元信息"
            return
        end
        local kind, length = string.unpack(">BI4", header)
        if length > MAX_FRAME_BYTES then
            meta_err_body = "沙盒元信息帧超出上限"
            return
        end
        local body = length > 0 and socket.read(sid, length) or ""
        if length > 0 and (not body or #body < length) then
            meta_err_body = "沙盒元信息帧读取中断"
            return
        end
        if kind == KIND_ERROR then
            meta_err_body = body
            return
        end
        if kind ~= KIND_META then
            meta_err_body = "沙盒握手未返回 KIND_META"
            return
        end
        local ok_dec, decoded = pcall(json.decode, body)
        if not ok_dec or type(decoded) ~= "table" then
            meta_err_body = "沙盒元信息 JSON 无效"
            return
        end
        instance_meta = decoded
    end)
    meta_done = true

    if not ok_read_meta or not instance_meta then
        local raw_err = meta_err_body or "沙盒握手失败"
        local is_cap = Runtime.is_capacity_full_error(raw_err)
        if not opts.suppress_raw_stderr_log then
            log.failure("agent.tools.runtime", "stream_handshake", raw_err)
        else
            log.info("agent.tools.runtime", "stream_handshake_rejected", "template=%s reason=%s",
                tostring(opts.template or ""), sanitized_error_tag(raw_err))
        end
        return nil, {
            error_kind = is_cap and "sandbox_capacity_full" or "runtime_unavailable",
            capacity_full = is_cap,
            sandbox_error = raw_err,
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = is_cap and "sandbox_capacity_full" or raw_err,
        }
    end

    if type(opts.is_cancelled) == "function" and opts.is_cancelled() then
        return nil, {
            error_kind = "cancelled",
            instance_meta = instance_meta,
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = "任务已取消",
        }
    end

    -- 必须先由调用方显式返回 true 确认持久化 Pod 坐标，任何 nil/false/异常一律直接关连、绝不发送执行载荷。
    if type(opts.on_instance_meta) == "function" then
        local ok_cb, cb_res, cb_err = pcall(opts.on_instance_meta, instance_meta)
        if not ok_cb or cb_res ~= true then
            return nil, {
                error_kind = "meta_persist_failed",
                instance_meta = instance_meta,
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = tostring(cb_err or (not ok_cb and cb_res) or "持久化沙盒坐标未明确确认"),
            }
        end
    end

    if type(opts.is_cancelled) == "function" and opts.is_cancelled() then
        return nil, {
            error_kind = "cancelled",
            instance_meta = instance_meta,
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = "任务已取消",
        }
    end

    return instance_meta, nil
end

---无项目绑定或指定模板的流式沙盒通道（支持两步屏障：先收 KIND_META 落库坐标再发载荷、
---双向流式 stdin、skynet_exec_terminated(exec_nonce) 校验与抑制原始 stderr 凭据日志）。
---@param tools_config agent.ToolConfig?
---@param opts table
---@return table? handle, table? err_info
function Runtime.open_stream(tools_config, opts)
    local cfg = type(tools_config) == "table" and tools_config or {}
    assert(type(opts) == "table", "open_stream 缺少参数")
    assert(type(opts.template) == "string" and opts.template ~= "", "open_stream 缺少 template")
    assert(type(opts.channel) == "string" and opts.channel ~= "", "open_stream 缺少 channel")
    assert(type(opts.lease_key) == "string" and opts.lease_key ~= "", "open_stream 缺少 lease_key")
    assert(type(opts.task) == "table", "open_stream 缺少 task")

    local run = opts.run
    if run and run.cancelled then
        return nil, {
            error_kind = "cancelled",
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = "任务已取消",
        }
    end

    local ok_conn, sid = pcall(connect_sandbox, cfg.sandbox_addr)
    if not ok_conn or not sid then
        return nil, {
            error_kind = "runtime_unavailable",
            dispatched_to_remote = false,
            termination_state = "not_started",
            message = tostring(sid or "沙盒执行环境不可用"),
        }
    end

    local suppress_raw = opts.suppress_raw_stderr_log ~= false
    local two_step = opts.two_step_barrier ~= false
    local timeout_ms = math.max(1000, tonumber(opts.timeout_ms) or cfg.timeout_ms or 600000)
    local handshake = encode_handshake({
        op = "exec",
        app_id = opts.app_id or cfg.app_id or "agent",
        token = cfg.sandbox_token,
        template = opts.template,
        lease_key = opts.lease_key,
        mountSubpaths = opts.mount_subpaths,
        display_name = opts.display_name,
        channel = opts.channel,
        existing_only = opts.existing_only == true or nil,
    })

    local request_task = table.copy(opts.task)
    local expect_terminated = opts.expect_exec_terminated ~= false
    local exec_nonce = nil
    if expect_terminated then
        exec_nonce = request_task.exec_nonce or opts.exec_nonce or Runtime.generate_nonce()
        request_task.exec_nonce = exec_nonce
    end
    if request_task.timeout_ms == nil then
        request_task.timeout_ms = timeout_ms
    end

    local instance_meta = nil
    if two_step then
        local hs_err
        instance_meta, hs_err = perform_two_step_handshake(sid, handshake, {
            template = opts.template,
            handshake_timeout_ms = opts.handshake_timeout_ms,
            suppress_raw_stderr_log = suppress_raw,
            is_cancelled = function() return run and run.cancelled == true end,
            on_instance_meta = opts.on_instance_meta,
        })
        if not instance_meta then
            pcall(socket.close, sid)
            return nil, hs_err
        end

        local ok_send, sent = pcall(socket.write, sid, encode_stdin_task(request_task))
        if not ok_send or not sent then
            pcall(socket.close, sid)
            return nil, {
                error_kind = "runtime_unavailable",
                instance_meta = instance_meta,
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "沙盒执行载荷发送失败",
            }
        end
    else
        local packet = handshake .. encode_stdin_task(request_task)
        local ok_send, sent = pcall(socket.write, sid, packet)
        if not ok_send or not sent then
            pcall(socket.close, sid)
            return nil, {
                error_kind = "runtime_unavailable",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "沙盒执行请求发送失败",
            }
        end
    end

    local handle = {
        sid = sid,
        template = opts.template,
        lease_key = opts.lease_key,
        exec_nonce = exec_nonce,
        expect_exec_terminated = expect_terminated,
        instance_meta = instance_meta,
        dispatched_to_remote = true,
        suppress_raw_stderr_log = suppress_raw,
        done = false,
        closing = false,
        stopping = false,
        timed_out = false,
        stdin_closed = false,
        exit_code = nil,
        cli_exit_code = nil,
        exec_terminated_ok = false,
        sandbox_error = nil,
        instance_destroyed = false,
        done_waiters = {},
    }

    function handle:write_stdin(data)
        if self.done or self.closing or self.stdin_closed or not self.sid then
            return false
        end
        if type(data) ~= "string" or #data == 0 then
            return true
        end
        local pos = 1
        while pos <= #data do
            local part = data:sub(pos, pos + 65535)
            local ok_w, res = pcall(socket.write, self.sid, encode_stdin_frame(part))
            if not ok_w or not res then
                return false
            end
            pos = pos + #part
        end
        return true
    end

    function handle:close_stdin()
        if self.done or self.closing or self.stdin_closed or not self.sid then
            return
        end
        self.stdin_closed = true
        pcall(socket.write, self.sid, encode_stdin_frame(""))
    end

    function handle:terminate()
        if not self.done and not self.closing and not self.stopping then
            self.stopping = true
            if self.sid then
                pcall(socket.shutdown, self.sid)
            end
        end
    end

    function handle:wait(max_wait_ms)
        if self.done then return true end
        if max_wait_ms == 0 then return false end
        local co = coroutine.running()
        local timed_out = false
        local timer_active = false
        if max_wait_ms ~= nil then
            timer_active = true
            skynet.timeout(math.max(1, math.ceil(max_wait_ms / 10)), function()
                if timer_active then
                    timer_active = false
                    timed_out = true
                    skynet.wakeup(co)
                end
            end)
        end
        while not self.done and not timed_out do
            local exists = false
            for i = 1, #self.done_waiters do
                if self.done_waiters[i] == co then
                    exists = true
                    break
                end
            end
            if not exists then self.done_waiters[#self.done_waiters + 1] = co end
            skynet.wait(co)
        end
        timer_active = false
        for i = #self.done_waiters, 1, -1 do
            if self.done_waiters[i] == co then
                table.remove(self.done_waiters, i)
            end
        end
        return self.done == true
    end

    function handle:is_confirmed_exited()
        if not self.done or self.timed_out or self.sandbox_error ~= nil then
            return false
        end
        if self.expect_exec_terminated then
            return self.exec_terminated_ok == true and self.exit_code == 0
        end
        return self.exit_code == 0
    end

    skynet.timeout(math.max(1, math.ceil(timeout_ms / 10)), function()
        if not handle.done and not handle.closing and not handle.stopping then
            handle.timed_out = true
            handle:terminate()
        end
    end)

    skynet.fork(function()
        local stderr_buf = ""
        local function process_stderr_line(line, with_newline)
            if handle.expect_exec_terminated and line:sub(1, #SENTINEL_PREFIX) == SENTINEL_PREFIX then
                local ok_s, decoded = pcall(json.decode, line:sub(#SENTINEL_PREFIX + 1))
                if ok_s and type(decoded) == "table"
                    and decoded.event == "skynet_exec_terminated"
                    and decoded.nonce == handle.exec_nonce then
                    handle.exec_terminated_ok = true
                    handle.cli_exit_code = math.tointeger(decoded.cli_exit_code)
                    return
                end
            end
            if type(opts.on_stderr) == "function" then
                pcall(opts.on_stderr, with_newline and (line .. "\n") or line)
            end
        end

        local ok_loop = pcall(function()
            while true do
                local header = socket.read(sid, 5)
                if not header or #header < 5 then break end
                local kind, length = string.unpack(">BI4", header)
                if length > MAX_FRAME_BYTES then break end
                if kind == KIND_EXIT then
                    local body = length > 0 and socket.read(sid, length) or ""
                    if body and #body >= 1 then
                        handle.exit_code = body:byte(1)
                    end
                    break
                elseif kind == KIND_ERROR then
                    local body = length > 0 and socket.read(sid, length) or ""
                    handle.sandbox_error = body
                    handle.instance_destroyed = Runtime.is_instance_destroyed_error(body)
                    handle.exit_code = 125
                    if not handle.suppress_raw_stderr_log then
                        log.failure("agent.tools.runtime", "stream_error", body)
                    else
                        log.info("agent.tools.runtime", "stream_error", "template=%s reason=%s",
                            handle.template, sanitized_error_tag(body))
                    end
                    break
                elseif kind == KIND_META then
                    local body = length > 0 and socket.read(sid, length) or ""
                    local ok_m, decoded = pcall(json.decode, body)
                    if ok_m and type(decoded) == "table" then
                        handle.instance_meta = decoded
                        if type(opts.on_instance_meta) == "function" then
                            pcall(opts.on_instance_meta, decoded)
                        end
                    end
                else
                    local remaining = length
                    while remaining > 0 do
                        local take = math.min(remaining, 32768)
                        local chunk = socket.read(sid, take)
                        if not chunk or #chunk < take then return end
                        remaining = remaining - #chunk
                        if kind == KIND_STDOUT then
                            if type(opts.on_stdout) == "function" then
                                pcall(opts.on_stdout, chunk)
                            end
                        elseif kind == KIND_STDERR then
                            stderr_buf = stderr_buf .. chunk
                            while true do
                                local nl = stderr_buf:find("\n", 1, true)
                                if not nl then break end
                                local line = stderr_buf:sub(1, nl - 1)
                                stderr_buf = stderr_buf:sub(nl + 1)
                                process_stderr_line(line, true)
                            end
                        end
                    end
                end
            end
        end)
        if not ok_loop and not handle.suppress_raw_stderr_log then
            log.failure("agent.tools.runtime", "stream_read", "stream read failed")
        end
        if #stderr_buf > 0 then
            process_stderr_line(stderr_buf, false)
            stderr_buf = ""
        end

        handle.closing = true
        handle.sid = nil
        pcall(socket.close, sid)
        if handle.exit_code == nil then handle.exit_code = 125 end
        handle.done = true
        if #handle.done_waiters > 0 then
            local waiters = handle.done_waiters
            handle.done_waiters = {}
            for _, co in ipairs(waiters) do
                skynet.wakeup(co)
            end
        end
    end)

    return handle, nil
end

---在当前 Runtime 实例上打开受控流式沙盒通道（自动继承配置与可选项目绑定）。
---@param opts table
---@return table? handle, table? err_info
function Runtime:start_stream(opts)
    local req = table.copy(opts)
    req.app_id = req.app_id or self.app_id
    if req.display_name == nil and self.binding then
        req.display_name = self.binding.project_name
    end
    return Runtime.open_stream(self.config, req)
end

function Runtime:ctor(options)
    self.root = options.workspace
    self.project_root = options.project_root
    self.config = options.tools
    self.skill_registry = options.skill_registry
    self.app_release = options.app_release
    self.prompt_templates = options.prompt_templates
    self.app_id = options.app_id or (self.config and self.config.app_id) or "agent"
    self.binding = options.project
    self.owner = options.owner
    self.session_id = options.session_id
    self.processes = {}
    self.active_slots = 0
    self.high_waiters = {}
    self.normal_waiters = {}
    self.waiters_by_id = {}
    self.sequence = 0
    self.closed = false
    self.browser_used = false
    self.browser_url = nil
    log.info("agent.tools.runtime", "init", "session=%s max_processes=%d timeout_ms=%d",
        tostring(self.session_id), self.config.max_processes or 0, self.config.timeout_ms or 0)
end

---@param queue agent.tools.RuntimeWaiter[]
---@return agent.tools.RuntimeWaiter?
local function pop_live_waiter(queue)
    while #queue > 0 do
        local entry = table.remove(queue, 1)
        if not entry.cancelled and not entry.closed then
            return entry
        end
    end
    return nil
end

---@param queue agent.tools.RuntimeWaiter[]
---@param target agent.tools.RuntimeWaiter
local function remove_waiter(queue, target)
    for index = 1, #queue do
        if queue[index] == target then
            table.remove(queue, index)
            return
        end
    end
end

---在放行时立即原子占住槽位再唤醒等待协程，避免多个协程并发建连突破 max_processes。
function Runtime:_dispatch_waiters()
    local cap = self.config.max_processes or 8
    while not self.closed and self.active_slots < cap do
        local entry = pop_live_waiter(self.high_waiters) or pop_live_waiter(self.normal_waiters)
        if not entry then return end
        self.waiters_by_id[entry.id] = nil
        self.active_slots = self.active_slots + 1
        entry.granted = true
        skynet.wakeup(entry.co)
    end
end

function Runtime:_release_slot()
    if self.active_slots > 0 then
        self.active_slots = self.active_slots - 1
    end
    self:_dispatch_waiters()
end

---将运行中的进程从原 Run / 展示记录平滑移交给后台子 Run 与独立记录（供超时转后台复用）。
---@param process table
---@param new_run agent.Run
---@param new_record table
function Runtime:transfer_process(process, new_run, new_record)
    if not process then return end
    local old_run = process.run
    if old_run and old_run.executions and old_run.executions[process.id] == self then
        old_run.executions[process.id] = nil
    end
    process.run = new_run
    process.record = new_record
    process.message_id = new_run and new_run.message_id or nil
    if new_run and new_run.executions and not process.done then
        new_run.executions[process.id] = self
    end
    if new_record then
        new_record.process_id = process.id
        if not process.done then
            new_record.status = "running"
        end
    end
end

function Runtime:publish(process)
    if self.owner and not process.record.internal and not process.record.silent then
        self.owner:_on_tool_update(process.message_id, process.record)
    end
end

function Runtime:_append(process, bytes)
    local cap = self.config.max_output_bytes or 1048576
    process.pending = process.pending .. bytes
    if #process.pending > cap then
        process.pending = process.pending:sub(-cap)
        process.truncated = true
    end
    process.record.output = (process.record.output .. bytes):sub(-32768)
    process.record.output = text_bytes(process.record.output, true)
    process.record.truncated = process.truncated or #process.pending > 32768
    if type(process.on_output) == "function" and type(bytes) == "string" and bytes ~= "" then
        pcall(process.on_output, bytes)
    end
    local now = skynet.now()
    if now - process.published_at >= 10 then
        process.published_at = now
        process.dirty = false
        self:publish(process)
    elseif not process.dirty then
        process.dirty = true
        skynet.timeout(10, function()
            if not process.done and process.dirty then
                process.dirty = false
                process.published_at = skynet.now()
                self:publish(process)
            end
        end)
    end
end

function Runtime:_read(process)
    local sid = process.sid
    local internal = process.record.internal == true
    local raw_chunks, raw_bytes = {}, 0
    local raw_cap = math.max(self.config.max_output_bytes or 1048576, WIRE_LIMIT)
    local utf8_pending = ""
    local ok, err = pcall(function()
        while true do
            local header = socket.read(sid, 5)
            if not header or #header < 5 then break end
            local kind, length = string.unpack(">BI4", header)
            if length > MAX_FRAME_BYTES then
                error("沙盒返回帧超出上限")
            end
            if kind == KIND_META then
                local body = length > 0 and socket.read(sid, length) or ""
                local ok_m, decoded = pcall(json.decode, body)
                if ok_m and type(decoded) == "table" then
                    process.instance_meta = decoded
                    if not process.meta_notified and type(process.on_instance_meta) == "function" then
                        process.meta_notified = true
                        pcall(process.on_instance_meta, decoded)
                    end
                end
            elseif kind == KIND_EXIT then
                local body = length > 0 and socket.read(sid, length) or ""
                process.exit_frame_received = true
                if body and #body >= 1 then
                    process.exit_code = body:byte(1)
                end
                break
            elseif kind == KIND_ERROR then
                local body = length > 0 and socket.read(sid, length) or ""
                process.sandbox_error = body
                process.exit_code = 125
                if process.suppress_raw_stderr_log then
                    log.info("agent.tools.runtime", "sandbox_error", "process=%s reason=%s",
                        process.id, sanitized_error_tag(body))
                else
                    log.failure("agent.tools.runtime", "sandbox_error process=" .. process.id, body)
                end
                break
            else
                local remaining = length
                while remaining > 0 do
                    local take = math.min(remaining, 32768)
                    local chunk = socket.read(sid, take)
                    if not chunk or #chunk < take then return end
                    remaining = remaining - #chunk
                    if internal then
                        if kind == KIND_STDOUT or (kind == KIND_STDERR and process.record.merge_stderr == true) then
                            if raw_bytes + #chunk <= raw_cap then
                                raw_chunks[#raw_chunks + 1] = chunk
                                raw_bytes = raw_bytes + #chunk
                            else
                                process.truncated = true
                            end
                        elseif kind == KIND_STDERR and not process.suppress_raw_stderr_log then
                            log.failure("agent.tools.runtime", "stderr process=" .. process.id, chunk:sub(1, 512))
                        end
                    elseif kind == KIND_STDOUT or kind == KIND_STDERR then
                        local text
                        text, utf8_pending = text_bytes(utf8_pending .. chunk, false)
                        self:_append(process, text)
                    end
                end
            end
        end
        if not internal and utf8_pending ~= "" then
            self:_append(process, text_bytes(utf8_pending, true))
        end
    end)
    if not ok then
        log.failure("agent.tools.runtime", "read process=" .. process.id, err)
    end
    if internal then
        process.pending = table.concat(raw_chunks)
    end
    -- 先置 closing 再让出关闭，避免超时或取消回调在 socket.close 期间覆写已完成的退出状态。
    process.closing = true
    process.sid = nil
    pcall(socket.close, sid)
    if process.exit_code == nil then process.exit_code = 125 end
    process.done = true
    if process.done_waiters and #process.done_waiters > 0 then
        local waiters = process.done_waiters
        process.done_waiters = {}
        for _, co in ipairs(waiters) do
            skynet.wakeup(co)
        end
    end
    if process.run and process.run.executions and process.run.executions[process.id] == self then
        process.run.executions[process.id] = nil
    end
    process.record.exit_code = process.exit_code
    process.record.status = process.timed_out and "failed"
        or process.stopping and "cancelled"
        or process.exit_code == 0 and "completed"
        or "failed"
    if process.sandbox_error and not process.record.error then
        process.record.error = process.sandbox_error
    end
    if process.exit_code ~= 0 then
        log.info("agent.tools.runtime", "exit", "process=%s code=%d status=%s",
            process.id, process.exit_code, process.record.status)
    end
    if not process.slot_released then
        process.slot_released = true
        self:_release_slot()
    end
    if type(process.on_process_exit) == "function" then
        pcall(process.on_process_exit, process)
    end
    self:publish(process)
end

local SLOT_GUARD_MT = {
    __close = function(guard)
        if not guard.handed_off then
            guard.runtime:_release_slot()
        end
    end,
}

function Runtime:start(task, timeout, run, record, opts)
    if self.closed then error(Run.error("runtime_closed", "工具执行器已经关闭"), 0) end
    if run and run.cancelled then error(Run.error("llm_cancelled", "任务已取消"), 0) end
    assert(self.binding, "云端执行缺少项目绑定")
    local count = 0
    for id, process in pairs(self.processes) do
        count = count + 1
        if process.done and count > 64 then self.processes[id] = nil end
    end

    local cap = self.config.max_processes or 8
    local no_queue = (type(opts) == "table" and opts.no_queue == true) or task.background == true
    local priority = ((type(opts) == "table" and opts.priority == "normal")
        or (type(run) == "table" and run.is_subagent == true)) and "normal" or "high"
    local has_ahead = #self.high_waiters > 0 or (priority == "normal" and #self.normal_waiters > 0)

    if self.active_slots < cap and not has_ahead then
        self.active_slots = self.active_slots + 1
    elseif no_queue then
        error(Run.error("process_limit_reached", "会话运行进程数量已达上限"), 0)
    else
        self.sequence = self.sequence + 1
        local wait_id = "wait:" .. tostring(self.session_id) .. ":" .. self.sequence
        local entry = {
            id = wait_id,
            priority = priority,
            co = coroutine.running(),
            granted = false,
            cancelled = false,
            closed = false,
        }
        local target_queue = priority == "normal" and self.normal_waiters or self.high_waiters
        target_queue[#target_queue + 1] = entry
        self.waiters_by_id[wait_id] = entry
        if run and run.executions then run.executions[wait_id] = self end
        while not entry.granted and not entry.cancelled and not entry.closed do
            skynet.wait(entry.co)
        end
        if run and run.executions and run.executions[wait_id] == self then
            run.executions[wait_id] = nil
        end
        self.waiters_by_id[wait_id] = nil
        if entry.granted then
            if self.closed or (run and run.cancelled) then
                self:_release_slot()
                if self.closed then error(Run.error("runtime_closed", "工具执行器已经关闭"), 0) end
                error(Run.error("llm_cancelled", "任务已取消"), 0)
            end
        elseif entry.closed then
            error(Run.error("runtime_closed", "工具执行器已经关闭"), 0)
        else
            error(Run.error("llm_cancelled", "任务已取消"), 0)
        end
    end

    local slot_guard <close> = setmetatable({ runtime = self, handed_off = false }, SLOT_GUARD_MT)

    local request_task = table.copy(task)
    request_task.timeout = timeout
    local is_browser = task.kind == "browser"
    local opt_tbl = type(opts) == "table" and opts or {}
    local target_template = opt_tbl.template or self.sandbox_template_override
        or self.config.sandbox_template or DEFAULT_SANDBOX_TEMPLATE
    local target_lease_key = opt_tbl.lease_key or self.lease_key_override or lease_key(self.binding)
    local target_mounts = opt_tbl.mount_subpaths or { workspace = self.binding.directory }
    local target_channel = opt_tbl.channel or (is_browser and "browser" or "exec")
    local on_instance_meta = opt_tbl.on_instance_meta or self.on_instance_meta
    local on_sandbox_dispatched = opt_tbl.on_sandbox_dispatched or self.on_sandbox_dispatched
    local on_process_exit = opt_tbl.on_process_exit or self.on_process_exit
    local suppress_raw_stderr = opt_tbl.suppress_raw_stderr_log == true
        or (type(record) == "table" and record.suppress_raw_stderr_log == true)
    local use_two_step = opt_tbl.two_step_barrier == true
        or self.two_step_barrier == true
        or type(on_instance_meta) == "function"
        or (type(self.lease_key_override) == "string" and self.lease_key_override ~= "")
        or (type(opt_tbl.lease_key) == "string" and opt_tbl.lease_key ~= "")
    local handshake = encode_handshake({
        op = "exec",
        app_id = self.app_id,
        token = self.config.sandbox_token,
        template = target_template,
        lease_key = target_lease_key,
        mountSubpaths = target_mounts,
        display_name = self.binding.project_name,
        channel = target_channel,
        existing_only = task.existing_only == true or nil,
    })
    local payload = encode_stdin_task(request_task)
    local sid = connect_sandbox(self.config.sandbox_addr)
    if self.closed or (run and run.cancelled) then
        pcall(socket.close, sid)
        if self.closed then error(Run.error("runtime_closed", "工具执行器已经关闭"), 0) end
        error(Run.error("llm_cancelled", "任务已取消"), 0)
    end
    local instance_meta = nil
    if use_two_step then
        local hs_err
        instance_meta, hs_err = perform_two_step_handshake(sid, handshake, {
            template = target_template,
            handshake_timeout_ms = opt_tbl.handshake_timeout_ms or 60000,
            suppress_raw_stderr_log = suppress_raw_stderr,
            is_cancelled = function() return self.closed or (run and run.cancelled == true) end,
            on_instance_meta = on_instance_meta,
        })
        if not instance_meta then
            pcall(socket.close, sid)
            if self.closed then
                error(Run.error("runtime_closed", "工具执行器已经关闭"), 0)
            end
            if hs_err and hs_err.error_kind == "cancelled" then
                error(Run.error("llm_cancelled", "任务已取消"), 0)
            end
            if hs_err and hs_err.error_kind == "meta_persist_failed" then
                error(Run.error("meta_persist_failed", hs_err.message or "持久化沙盒坐标失败"), 0)
            end
            if hs_err and hs_err.capacity_full then
                error(Run.error("sandbox_capacity_full", hs_err.message or "sandbox_capacity_full"), 0)
            end
            error(Run.error("runtime_unavailable", (hs_err and hs_err.message) or "沙盒握手失败"), 0)
        end
        if type(on_sandbox_dispatched) == "function" then
            pcall(on_sandbox_dispatched, instance_meta)
        end
        local written_ok, written = pcall(socket.write, sid, payload)
        if not written_ok or not written then
            pcall(socket.close, sid)
            error(Run.error("runtime_unavailable", "沙盒执行载荷发送失败"), 0)
        end
    else
        if type(on_sandbox_dispatched) == "function" then
            pcall(on_sandbox_dispatched, nil)
        end
        local written_ok, written = pcall(socket.write, sid, handshake .. payload)
        if not written_ok or not written then
            pcall(socket.close, sid)
            error(Run.error("runtime_unavailable", "沙盒执行请求发送失败"), 0)
        end
    end
    self.sequence = self.sequence + 1
    local id = tostring(self.session_id) .. ":" .. self.sequence
    local process = {
        id = id,
        sid = sid,
        pending = "",
        record = record,
        run = run,
        message_id = run and run.message_id or nil,
        published_at = skynet.now(),
        dirty = false,
        done = false,
        closing = false,
        stopping = false,
        timed_out = false,
        truncated = false,
        slot_released = false,
        exit_code = nil,
        exit_frame_received = false,
        sandbox_error = nil,
        instance_meta = instance_meta,
        meta_notified = (instance_meta ~= nil),
        on_instance_meta = on_instance_meta,
        on_process_exit = on_process_exit,
        suppress_raw_stderr_log = suppress_raw_stderr,
        done_waiters = {},
    }
    self.processes[id] = process
    slot_guard.handed_off = true
    if run and run.executions then run.executions[id] = self end
    record.process_id, record.status = id, "running"
    skynet.timeout(math.max(1, math.ceil(timeout / 10)), function()
        if not process.done and not process.closing and not process.stopping then
            process.record.error = "命令执行超时"
            process.timed_out = true
            self:terminate(id)
        end
    end)
    skynet.fork(function() self:_read(process) end)
    self:publish(process)
    return process
end

-- 准备和执行在同一工作区沙盒解析路径；控制进程只持有项目定位信息。
function Runtime:project_result(task, run)
    local record = { output = "", internal = true }
    local process = self:start(task, self.config.timeout_ms or 300000, run, record)
    self:wait_process(process)
    local raw = process.pending
    process.pending, process.record.output = "", ""
    if run.cancelled then error(Run.error("llm_cancelled", "任务已取消"), 0) end
    if process.exit_code ~= 0 or process.truncated then
        error(Run.error("runtime_unavailable", process.sandbox_error or "项目执行环境不可用"), 0)
    end
    local ok, result = pcall(json.decode, raw)
    if not ok or type(result) ~= "table" then
        error(Run.error("runtime_unavailable", "项目执行环境不可用"), 0)
    end
    if task.kind ~= "patch" then assert(result.ok ~= false, result.error) end
    return result
end

function Runtime:write_workspace_binary(relative, base64_data, run)
    return self:project_result({ kind = "write_binary", path = relative, data_base64 = base64_data }, run)
end

---执行容器内只读工具任务（不流式透传原始 JSON，保留取消、超时与结构化业务错误）。
---@param task table
---@param run agent.Run
---@param record agent.ToolCall?
---@return table
function Runtime:read_only_tool(task, run, record)
    local internal = { output = "", internal = true }
    -- 外层连接超时覆盖沙盒冷启动与容器内执行，避免冷启动慢时截断 Sandbox Manager 的真实错误；
    -- 容器内 rg 实际搜索由 task.timeout_ms（默认 30 秒，上限 60 秒）独立收口。
    local outer_timeout = self.config.timeout_ms or 300000
    local request = table.copy(task)
    request.timeout_ms = math.min(outer_timeout, task.timeout_ms or 30000)
    local process = self:start(request, outer_timeout, run, internal)
    if record then record.process_id = process.id end
    while not process.done do skynet.sleep(1) end
    local raw = process.pending
    process.pending, process.record.output = "", ""
    if run.cancelled then
        if record then record.status = "cancelled" end
        return { ok = false, error = "任务已停止" }
    end
    if process.sandbox_error then
        error(Run.error("runtime_unavailable", process.sandbox_error), 0)
    end
    if process.timed_out then
        return { ok = false, error = "只读工具执行超时" }
    end
    if process.exit_code ~= 0 or process.truncated then
        error(Run.error("runtime_unavailable", "项目执行环境不可用"), 0)
    end
    local ok, result = pcall(json.decode, raw)
    if not ok or type(result) ~= "table" then
        error(Run.error("runtime_unavailable", "项目执行环境不可用"), 0)
    end
    return result
end

---在项目工作区沙盒内执行受控网页抓取（复用校验后 IP 直连，防 DNS 换址）。
---@param task table
---@param run agent.Run
---@param record agent.ToolCall?
---@return table
function Runtime:web_fetch(task, run, record)
    local internal = { output = "", internal = true }
    local outer_timeout = self.config.timeout_ms or 300000
    local request = table.copy(task)
    request.timeout_ms = math.min(15000, math.max(1000, tonumber(task.timeout_ms) or 15000))
    local process = self:start(request, outer_timeout, run, internal)
    if record then record.process_id = process.id end
    while not process.done do skynet.sleep(1) end
    local raw = process.pending
    process.pending, process.record.output = "", ""
    if run and run.cancelled then
        if record then record.status = "cancelled" end
        return { ok = false, error = "任务已停止" }
    end
    if process.sandbox_error then
        error(Run.error("runtime_unavailable", process.sandbox_error), 0)
    end
    if process.timed_out then
        return { ok = false, error = "网页抓取超时" }
    end
    if process.exit_code ~= 0 or process.truncated then
        error(Run.error("runtime_unavailable", "网页抓取执行环境不可用"), 0)
    end
    local ok, result = pcall(json.decode, raw)
    if not ok or type(result) ~= "table" then
        error(Run.error("runtime_unavailable", "网页抓取返回格式无效"), 0)
    end
    return result
end

---在项目工作区沙盒内执行受控视频探元与关键帧抽取（帧直写 .skynet-attachments/，stdout 仅返回小 JSON）。
---@param task table
---@param run agent.Run
---@param record agent.ToolCall?
---@return table
function Runtime:video_slice(task, run, record)
    local internal = { output = "", internal = true }
    local outer_timeout = self.config.timeout_ms or 300000
    local request = table.copy(task)
    request.kind = "video_slice"
    request.timeout_ms = math.min(20000, math.max(1000, tonumber(task.timeout_ms) or 20000))
    local process = self:start(request, outer_timeout, run, internal)
    if record then record.process_id = process.id end
    while not process.done do skynet.sleep(1) end
    local raw = process.pending
    process.pending, process.record.output = "", ""
    if run and run.cancelled then
        if record then record.status = "cancelled" end
        return { ok = false, error = "任务已停止" }
    end
    if process.sandbox_error then
        error(Run.error("runtime_unavailable", process.sandbox_error), 0)
    end
    if process.timed_out then
        return { ok = false, error = "视频抽帧执行超时" }
    end
    if process.exit_code ~= 0 or process.truncated then
        error(Run.error("runtime_unavailable", "视频处理环境不可用"), 0)
    end
    local ok, result = pcall(json.decode, raw)
    if not ok or type(result) ~= "table" then
        error(Run.error("runtime_unavailable", "视频处理返回格式无效"), 0)
    end
    return result
end

function Runtime:release_client()
    if not self.app_release then
        self.app_release = require("agent.tools.app_release_client")
    end
    return self.app_release
end

function Runtime:actor()
    local app = self.owner and self.owner.owner or nil
    local identity = app and app.identity or nil
    if type(identity) == "table" and type(identity.user_id) == "string" and type(identity.username) == "string" then
        return { user_id = identity.user_id, username = identity.username }
    end
    return nil
end

function Runtime:run_argv(argv, cwd, timeout, run)
    local internal = { output = "", internal = true, merge_stderr = true }
    local process = self:start({
        kind = "shell",
        argv = argv,
        cwd = cwd,
    }, timeout or self.config.timeout_ms or 300000, run, internal)
    while not process.done do skynet.sleep(1) end
    local output = process.pending
    process.pending = ""
    if #output > 32768 then
        output = output:sub(1, 16384) .. "\n… 输出已截断 …\n" .. output:sub(-16384)
    end
    output = text_bytes(output, true)
    return {
        output = output,
        exit_code = process.exit_code,
        error = process.record.error,
    }
end

---@param action table
---@return string
local function build_command_title(action)
    local raw = (type(action.reason) == "string" and action.reason:match("%S"))
        and action.reason or (action.args and action.args.cmd or "")
    local first_line = tostring(raw):match("^%s*([^\r\n]+)") or "后台命令"
    first_line = first_line:match("^%s*(.-)%s*$") or "后台命令"
    local tools_mod = require("agent.tools")
    local clipped = tools_mod.truncate_utf8(first_line, 128, "…")
    return clipped ~= "" and clipped or "后台命令"
end

---@param text string
---@return string
local function tail_summary(text)
    if type(text) ~= "string" then return "" end
    local trimmed = text:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then return "" end
    local max_bytes = 1536
    if #trimmed <= max_bytes then return trimmed end
    local prefix = "…（前文已省略，完整输出见日志文件）\n"
    local budget = max_bytes - #prefix
    local tail = trimmed:sub(-budget)
    local offset = 1
    while offset <= #tail do
        local byte = tail:byte(offset)
        if byte < 0x80 or byte >= 0xC0 then break end
        offset = offset + 1
    end
    return prefix .. text_bytes(tail:sub(offset), true)
end

---等待进程退出（可选最长等待毫秒数；返回进程是否已退出）。
---@param process table
---@param max_wait_ms integer?
---@return boolean
function Runtime:wait_process(process, max_wait_ms)
    if not process or process.done then return true end
    if max_wait_ms == 0 then return false end
    assert(
        type(skynet.wait) == "function"
        and type(skynet.wakeup) == "function"
        and type(process.done_waiters) == "table",
        "Runtime:wait_process 依赖 skynet.wait/wakeup 与 process.done_waiters"
    )
    if max_wait_ms ~= nil then
        assert(type(skynet.timeout) == "function", "Runtime:wait_process 定时等待依赖 skynet.timeout")
    end

    local co = coroutine.running()
    local timed_out = false
    local timer_active = false
    if max_wait_ms ~= nil then
        timer_active = true
        skynet.timeout(math.max(1, math.ceil(max_wait_ms / 10)), function()
            if timer_active then
                timer_active = false
                timed_out = true
                skynet.wakeup(co)
            end
        end)
    end
    while not process.done and not timed_out do
        local waiters = process.done_waiters
        local exists = false
        for i = 1, #waiters do
            if waiters[i] == co then
                exists = true
                break
            end
        end
        if not exists then waiters[#waiters + 1] = co end
        skynet.wait(co)
    end
    timer_active = false
    if type(process.done_waiters) == "table" then
        for i = #process.done_waiters, 1, -1 do
            if process.done_waiters[i] == co then
                table.remove(process.done_waiters, i)
            end
        end
    end
    return process.done == true
end

---@param action table
---@param process table
---@param record table
---@return table
function Runtime:_finish_sync_shell(action, process, record)
    local output = process.pending
    process.pending = ""
    local cap = math.min(65536, (action.max_tokens or 4000) * 4)
    local truncated = process.truncated or #output > cap
    if #output > cap then
        output = output:sub(1, cap // 2) .. "\n… 输出已截断 …\n" .. output:sub(-cap // 2)
    end
    output = text_bytes(output, true)
    record.output = output
    record.exit_code = process.exit_code
    record.status = process.record.status
    record.truncated = truncated
    self:publish(process)
    return {
        output = output,
        exit_code = process.exit_code,
        truncated = truncated,
        error = process.record.error,
    }
end

function Runtime:run_shell(action, run, record)
    local task = {
        kind = "shell",
        argv = { "/bin/bash", "--noprofile", "--norc", "-c", action.args.cmd },
        cwd = action.cwd,
    }
    local process = self:start(task, action.timeout, run, record)
    local Monitor = require("agent.monitor")
    local _tool_monitor <close> = Monitor.attach({
        kind = "tool",
        title = build_command_title(action),
        run = run,
        parent_run = run,
        scheduler = run and run.scheduler or nil,
        session = self.owner,
        templates = self.prompt_templates,
        identity = (run and run.identity) or self:actor(),
        process = process,
        initial_output = process.pending,
    })
    local _ = _tool_monitor
    self:wait_process(process)
    return self:_finish_sync_shell(action, process, record)
end

---以 wait_ms 方式启动异步/可移交后台 shell 命令：
---`wait_ms == 0` 立即转入独立子 Run 后台执行；`wait_ms > 0` 先同步等待，超时自动平滑移交子 Run 与独立后台日志。
---@param action table
---@param run agent.Run
---@param record agent.ToolCall
---@return table
function Runtime:run_shell_background(action, run, record)
    local scheduler = run and run.scheduler
    if not scheduler then
        record.status = "failed"
        record.error = "当前会话未启用异步任务调度器"
        return { ok = false, error = record.error }
    end
    local ok_cap, cap_err = scheduler:can_launch(enum.task_kind.command)
    if not ok_cap then
        record.status = "failed"
        record.error = cap_err or "后台命令并发已达上限"
        return { ok = false, error = record.error }
    end
    local session_id = (run.owner and run.owner.id) or self.session_id or run.session_id
    if not TaskFiles.valid_session_id(session_id) then
        record.status = "failed"
        record.error = "会话标识无效，无法启动后台命令"
        return { ok = false, error = record.error }
    end

    local wait_ms = action.args.wait_ms
    local task_id = scheduler:next_task_id("cmd")
    local log_path = TaskFiles.log_rel_path(session_id, task_id)
    local title = build_command_title(action)
    local task = {
        kind = "shell",
        argv = { "/bin/bash", "--noprofile", "--norc", "-c", action.args.cmd },
        cwd = action.cwd,
        background = true,
        log_path = log_path,
        max_log_bytes = TaskFiles.MAX_LOG_BYTES,
    }

    local function handoff_to_scheduler(process, bg_record, notice_text)
        local child_run = scheduler:create_child_run(task_id, enum.task_kind.command)
        self:transfer_process(process, child_run, bg_record)
        local launched, launch_err = scheduler:launch({
            id = task_id,
            kind = enum.task_kind.command,
            title = title,
            turn_count = 1,
            output_path = log_path,
            resumable = false,
            child_run = child_run,
        }, function(_scheduled_task, _child_run)
            local Monitor = require("agent.monitor")
            local _cmd_monitor <close> = Monitor.attach({
                kind = "command",
                task_id = task_id,
                title = title,
                run = _child_run,
                parent_run = scheduler.run,
                scheduler = scheduler,
                session = self.owner,
                templates = self.prompt_templates,
                identity = _child_run.identity,
                process = process,
                initial_output = process.pending,
            })
            local _ = _cmd_monitor
            self:wait_process(process)
            local raw = process.pending or ""
            process.pending = ""
            local summary = tail_summary(raw)
            if _child_run.cancelled then
                return {
                    status = scheduler.run.cancelled and enum.task_status.interrupted or enum.task_status.cancelled,
                    exit_code = process.exit_code,
                    output_path = log_path,
                    summary = summary,
                    error = scheduler.run.cancelled and "主任务已中断" or "任务已取消",
                }
            end
            if process.timed_out then
                return {
                    status = enum.task_status.failed,
                    exit_code = process.exit_code,
                    output_path = log_path,
                    summary = summary,
                    error = bg_record.error or "命令执行超时",
                }
            end
            local status = process.exit_code == 0 and enum.task_status.completed or enum.task_status.failed
            local err_msg = bg_record.error
            if status == enum.task_status.failed and (not err_msg or err_msg == "") then
                err_msg = string.format("命令退出码 %d", tonumber(process.exit_code) or 125)
            end
            return {
                status = status,
                exit_code = process.exit_code,
                output_path = log_path,
                summary = summary,
                error = err_msg,
            }
        end)
        if not launched then
            pcall(child_run.cancel, child_run)
            record.status = "failed"
            record.error = launch_err or "后台任务登记失败"
            record.truncated = nil
            return { ok = false, error = record.error }
        end
        record.status = "completed"
        record.error = nil
        record.exit_code = nil
        record.process_id = nil
        record.truncated = nil
        record.output = notice_text
        return {
            ok = true,
            background = true,
            task_id = task_id,
            kind = enum.task_kind.command,
            status = enum.task_status.running,
            output_path = log_path,
        }
    end

    if wait_ms == 0 then
        local bg_record = { output = "", silent = true }
        local process = self:start(task, action.timeout, run, bg_record)
        return handoff_to_scheduler(process, bg_record,
            string.format("命令已转入后台执行（任务 %s，日志：%s）", task_id, log_path))
    end

    local process = self:start(task, action.timeout, run, record)
    local finished = self:wait_process(process, wait_ms)
    if finished or run.cancelled then
        if not process.done then
            self:wait_process(process)
        end
        if type(self.project_root) == "string" and self.project_root ~= "" then
            local filesystem = require("agent_filesystem")
            pcall(filesystem.remove_in_root, self.project_root, log_path)
        end
        return self:_finish_sync_shell(action, process, record)
    end

    local bg_record = { output = "", silent = true }
    return handoff_to_scheduler(process, bg_record,
        string.format("命令运行超过 %d ms，已转入后台继续执行（任务 %s，日志：%s）",
            wait_ms, task_id, log_path))
end

function Runtime:browser(task, run, record)
    -- 浏览器守护进程按单步超时给动作设整体截止时间，超时会重置会话并返回原因；进程超时只作外层兜底。
    -- 若跟随模型传入的 timeout_ms，连接会先于守护进程被断开，会话被误重置且模型拿不到真实错误。
    local timeout = self.config.timeout_ms or 300000
    local internal = { output = "", internal = true }
    local process = self:start(task, timeout, run, internal)
    record.process_id = process.id
    self.browser_used = task.action ~= "close"
    local Monitor = require("agent.monitor")
    local _tool_monitor <close> = (task.action ~= "close") and Monitor.attach({
        kind = "tool",
        title = "browser:" .. tostring(task.action or ""),
        run = run,
        parent_run = run,
        scheduler = run and run.scheduler or nil,
        session = self.owner,
        templates = self.prompt_templates,
        identity = (run and run.identity) or self:actor(),
    }) or nil
    local _ = _tool_monitor
    while not process.done do skynet.sleep(1) end
    local raw = process.pending
    process.pending, process.record.output = "", ""
    if run.cancelled then return { ok = false, error = "任务已停止" } end
    if process.timed_out then return { ok = false, error = "浏览器操作超时，会话已重置，请重新 navigate" } end
    if task.existing_only and process.exit_code == 0 and raw == "" then
        return { ok = true, action = task.action, closed = false }
    end
    if process.exit_code ~= 0 or process.truncated then
        error(Run.error("browser_unavailable", process.sandbox_error or "浏览器执行环境不可用"), 0)
    end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        error(Run.error("browser_unavailable", "浏览器执行环境不可用"), 0)
    end
    return decoded
end

function Runtime:prepare(tool, action, run, record)
    tool.prepare(action, self, run, record)
    return action
end

function Runtime:execute(tool, action, run, record)
    return tool.execute(action, self, run, record)
end

function Runtime:terminate(id)
    local waiter = self.waiters_by_id[id]
    if waiter then
        self.waiters_by_id[id] = nil
        if not waiter.granted and not waiter.cancelled and not waiter.closed then
            waiter.cancelled = true
            local target_queue = waiter.priority == "normal" and self.normal_waiters or self.high_waiters
            remove_waiter(target_queue, waiter)
            skynet.wakeup(waiter.co)
        end
        return
    end
    local process = self.processes[id]
    if process and not process.done and not process.closing and not process.stopping then
        process.stopping = true
        if process.sid then pcall(socket.shutdown, process.sid) end
    end
end

function Runtime:close()
    self.closed = true
    local to_wake = {}
    for _, queue in ipairs({ self.high_waiters, self.normal_waiters }) do
        for index = 1, #queue do
            local entry = queue[index]
            entry.closed = true
            self.waiters_by_id[entry.id] = nil
            to_wake[#to_wake + 1] = entry.co
        end
        for index = #queue, 1, -1 do
            queue[index] = nil
        end
    end
    for _, co in ipairs(to_wake) do
        skynet.wakeup(co)
    end
    for id in pairs(self.processes) do self:terminate(id) end
    for _, process in pairs(self.processes) do
        while not process.done do skynet.sleep(1) end
    end
    if self.browser_used and self.binding then
        self.browser_used = false
        pcall(function()
            local sid = connect_sandbox(self.config.sandbox_addr)
            local packet = encode_handshake({
                op = "exec",
                app_id = self.app_id,
                token = self.config.sandbox_token,
                template = self.config.sandbox_template or DEFAULT_SANDBOX_TEMPLATE,
                lease_key = lease_key(self.binding),
                mountSubpaths = { workspace = self.binding.directory },
                display_name = self.binding.project_name,
                channel = "browser",
                existing_only = true,
            }) .. encode_stdin_task({
                kind = "browser",
                session_id = self.session_id or "default",
                action = "close",
                existing_only = true,
                timeout = 3000,
            })
            local ok, written = pcall(socket.write, sid, packet)
            if not ok or not written then
                pcall(socket.close, sid)
                return
            end
            read_exit_code(sid, 300)
        end)
    end
end

return Runtime
