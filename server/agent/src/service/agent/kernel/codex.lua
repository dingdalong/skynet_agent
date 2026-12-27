local class = require("class")
local skynet = require("skynet")
local json = require("cjson")
local ExternalBase = require("agent.kernel.external_base")
local EventMapper = require("agent.kernel.event_mapper")
local Run = require("agent.run")

local CODEX_BIN = "/usr/local/bin/codex"
local STEER_ACK_TIMEOUT_TICKS = 500

---@class agent.kernel.CodexKernel: agent.kernel.ExternalBase
local CodexKernel = setmetatable(class(), { __index = ExternalBase })

---@param opts table
function CodexKernel:ctor(opts)
    local cfg = table.copy(opts or {})
    cfg.type = "codex"
    ExternalBase.ctor(self, cfg)
end

local function json_present(val)
    return val ~= nil and val ~= json.null
end

local function toml_escape_string(str)
    return (tostring(str):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("[\r\n]", " "))
end

---@param req table
---@param _mode "read_only"|"workspace_write"
---@return table
function CodexKernel:build_launch_spec(req, _mode)
    -- 启动显式 `-c` 覆写防止用户目录 `config.toml` 配置中毒；
    -- SQLite 与日志彻底落在独立于 `/workspace` 的 `/proj-state`。
    local argv = {
        CODEX_BIN,
        "-c", 'cli_auth_credentials_store="file"',
        "-c", 'approval_policy="never"',
        "-c", 'history.persistence="none"',
    }
    if self.model_id ~= "" then
        argv[#argv + 1] = "-c"
        argv[#argv + 1] = 'model="' .. toml_escape_string(self.model_id) .. '"'
    end
    argv[#argv + 1] = "app-server"
    argv[#argv + 1] = "--log-dir"
    argv[#argv + 1] = "/proj-state/logs"
    argv[#argv + 1] = "--listen"
    argv[#argv + 1] = "stdio://"

    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=/cli-state",
        "CODEX_HOME=/cli-state",
        "CODEX_SQLITE_HOME=/proj-state/sqlite",
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
    }

    local init_msg = json.encode({
        jsonrpc = "2.0",
        id = 1,
        method = "initialize",
        params = { clientInfo = { name = "skynet-agent", version = "1.0.0" } },
    }) .. "\n"

    return {
        argv = argv,
        cwd = "/workspace",
        env = env,
        mkdirs = { "/proj-state/sqlite", "/proj-state/logs" },
        initial_stdin = init_msg,
        close_stdin_immediately = false,
        timeout_ms = req.timeout_ms,
    }
end

local function build_codex_input(req)
    local items = {}
    local text = type(req.text) == "string" and req.text or ""
    if text ~= "" then
        items[#items + 1] = { type = "text", text = text }
    end
    if type(req.attachments) == "table" then
        for _, att in ipairs(req.attachments) do
            if type(att) == "table" and att.kind == "image" and type(att.path) == "string" and att.path ~= "" then
                local rel = att.path:gsub("^/+", "")
                items[#items + 1] = { type = "localImage", path = "/workspace/" .. rel }
            end
        end
    end
    if #items == 0 then
        items[1] = { type = "text", text = "" }
    end
    return items
end

---@param ctx table
function CodexKernel:send_protocol_cancel(ctx)
    if ctx.interrupt_sent then return end
    if ctx.handle and not ctx.handle.done and ctx.thread_id and ctx.turn_id then
        ctx.interrupt_sent = true
        ctx.next_req_id = (ctx.next_req_id or 10) + 1
        ctx.handle:write_stdin(json.encode({
            jsonrpc = "2.0",
            id = ctx.next_req_id,
            method = "turn/interrupt",
            params = {
                threadId = ctx.thread_id,
                turnId = ctx.turn_id,
            },
        }) .. "\n")
    end
end

---@param ctx table
---@param text string
---@return boolean, string?, "accepted"|"rejected"|"not_ready"|"unconfirmed"
function CodexKernel:send_protocol_steer(ctx, text)
    if not ctx.handle or ctx.handle.done or ctx.protocol_done
        or ctx.cancel_requested or (ctx.run and ctx.run.cancelled)
        or not ctx.thread_id or not ctx.turn_id
        or type(ctx.pending_steers) ~= "table" then
        return false, "Codex 轮次尚未就绪，暂无法原生插话", "not_ready"
    end
    ctx.next_req_id = (ctx.next_req_id or 10) + 1
    local req_id = ctx.next_req_id
    local entry = {
        id = req_id,
        co = coroutine.running(),
        done = false,
        status = nil,
        message = nil,
    }
    ctx.pending_steers[req_id] = entry
    local ok = ctx.handle:write_stdin(json.encode({
        jsonrpc = "2.0",
        id = req_id,
        method = "turn/steer",
        params = {
            threadId = ctx.thread_id,
            expectedTurnId = ctx.turn_id,
            input = { { type = "text", text = text } },
        },
    }) .. "\n")
    if not ok then
        ctx.pending_steers[req_id] = nil
        return false, "向 Codex 发送插话失败", "not_ready"
    end
    skynet.timeout(STEER_ACK_TIMEOUT_TICKS, function()
        if not entry.done then
            entry.done = true
            entry.status = "unconfirmed"
            entry.message = "插话请求已发出但等待模型确认超时，为避免重复执行未自动重发"
            ctx.pending_steers[req_id] = nil
            skynet.wakeup(entry.co)
        end
    end)
    while not entry.done do
        skynet.wait(entry.co)
    end
    if entry.status == "accepted" then
        return true, nil, "accepted"
    end
    return false, entry.message or "Codex 未确认接收插话", entry.status or "unconfirmed"
end

---@param err any
---@return { kind: string, retry_after_seconds?: integer, immediate_interrupt?: boolean, message: string }
function CodexKernel:classify_error(err)
    return EventMapper.classify_codex_error(err)
end

---@param ctx table
---@return table
function CodexKernel:drive_protocol(ctx)
    local req = ctx.req
    local cb = ctx.cb
    local handle = ctx.handle
    local require_schema = type(req.output_schema) == "table"
    local is_ephemeral = req.is_orchestrated == true

    ctx.next_req_id = 10
    ctx.pending_steers = {}
    local rpc_ids = {
        initialize = 1,
        account_read = nil,
        thread_resume = nil,
        thread_start = nil,
        turn_start = nil,
    }

    local tools_by_id = {}
    local completed_items = {}
    local text_chunks = {}
    local reasoning_seen = {}
    local reasoning_has_summary = {}
    local latest_usage = nil
    local fatal_error = nil
    local turn_status = nil

    local function send_rpc(method, params)
        ctx.next_req_id = ctx.next_req_id + 1
        local id = ctx.next_req_id
        handle:write_stdin(json.encode({
            jsonrpc = "2.0",
            id = id,
            method = method,
            params = params,
        }) .. "\n")
        return id
    end

    local function is_cancelled()
        return ctx.cancel_requested == true or ctx.run.cancelled == true
    end

    local function start_new_thread()
        if is_cancelled() then return false end
        local params = {
            approvalPolicy = "never",
            cwd = "/workspace",
            ephemeral = is_ephemeral,
        }
        if self.model_id ~= "" then params.model = self.model_id end
        if self.fast_mode then params.serviceTier = "priority" end
        if type(req.role_instruction) == "string" and req.role_instruction ~= "" then
            params.baseInstructions = req.role_instruction
        end
        rpc_ids.thread_start = send_rpc("thread/start", params)
        return true
    end

    local function start_turn(thread_id)
        if is_cancelled() then return false end
        ctx.thread_id = thread_id
        if not is_ephemeral then
            self.external_session_id = thread_id
            if type(cb.on_external_session) == "function" then
                cb.on_external_session(thread_id, { kernel = "codex" })
            end
        end
        if is_cancelled() then return false end
        local params = {
            threadId = thread_id,
            input = build_codex_input(req),
            approvalPolicy = "never",
            sandboxPolicy = {
                type = "externalSandbox",
                networkAccess = "enabled",
            },
        }
        if self.model_id ~= "" then params.model = self.model_id end
        if self.reasoning_effort ~= "" then params.effort = self.reasoning_effort end
        -- OpenAI/Codex 仅支持可选的思考摘要（不吐原始 CoT），请求 "auto" 由服务端按模型能力决定是否返回摘要。
        params.summary = "auto"
        params.serviceTierForTurn = self.fast_mode and "priority" or "default"
        if require_schema then params.outputSchema = req.output_schema end
        rpc_ids.turn_start = send_rpc("turn/start", params)
        return true
    end

    while true do
        local line = ctx.next_line()
        if not line then break end
        local ok_d, msg = pcall(json.decode, line)
        if ok_d and type(msg) == "table" then
            if msg.id ~= nil and msg.method == nil then
                -- JSON-RPC 响应
                if msg.id == rpc_ids.initialize then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_codex_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    handle:write_stdin(json.encode({
                        jsonrpc = "2.0",
                        method = "initialized",
                    }) .. "\n")
                    rpc_ids.account_read = send_rpc("account/read", {})
                elseif msg.id == rpc_ids.account_read then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_codex_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    local acct = type(msg.result) == "table" and msg.result.account or nil
                    if type(acct) ~= "table" or next(acct) == nil then
                        fatal_error = {
                            kind = "cli_auth_expired",
                            message = "Codex 未登录或凭据已失效，请重新授权",
                        }
                        break
                    end
                    if not is_ephemeral and type(self.external_session_id) == "string"
                        and self.external_session_id ~= "" then
                        local resume_params = {
                            threadId = self.external_session_id,
                            approvalPolicy = "never",
                            cwd = "/workspace",
                        }
                        if self.model_id ~= "" then resume_params.model = self.model_id end
                        rpc_ids.thread_resume = send_rpc("thread/resume", resume_params)
                    else
                        if not start_new_thread() then break end
                    end
                elseif msg.id == rpc_ids.thread_resume then
                    if is_cancelled() then break end
                    if json_present(msg.error) then
                        -- 外部会话丢失自愈：清除失效 threadId 并自动新建线程继续服务。
                        self.external_session_id = nil
                        if type(cb.on_status_notice) == "function" then
                            cb.on_status_notice("外部 Codex 会话已过期，已自动重建新会话上下文")
                        end
                        if not start_new_thread() then break end
                    else
                        local tid = (type(msg.result) == "table" and type(msg.result.thread) == "table"
                            and msg.result.thread.id) or self.external_session_id
                        if not start_turn(tid) then break end
                    end
                elseif msg.id == rpc_ids.thread_start then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_codex_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    local tid = type(msg.result) == "table" and type(msg.result.thread) == "table"
                        and msg.result.thread.id or nil
                    if not tid then
                        fatal_error = { kind = "cli_failed", message = "Codex 未返回有效 threadId" }
                        break
                    end
                    if not start_turn(tid) then break end
                elseif msg.id == rpc_ids.turn_start then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_codex_error(msg.error)
                        break
                    end
                    local turn_id = type(msg.result) == "table" and type(msg.result.turn) == "table"
                        and msg.result.turn.id or nil
                    if turn_id then
                        ctx.turn_id = turn_id
                        if ctx.cancel_requested then
                            self:send_protocol_cancel(ctx)
                        end
                    end
                elseif ctx.pending_steers[msg.id] then
                    local steer_entry = ctx.pending_steers[msg.id]
                    ctx.pending_steers[msg.id] = nil
                    if not steer_entry.done then
                        steer_entry.done = true
                        if json_present(msg.error) then
                            steer_entry.status = "rejected"
                            steer_entry.message = (type(msg.error) == "table" and type(msg.error.message) == "string"
                                and msg.error.message ~= "") and msg.error.message or "当前轮次已拒绝插话"
                        else
                            steer_entry.status = "accepted"
                        end
                        skynet.wakeup(steer_entry.co)
                    end
                end
            elseif type(msg.method) == "string" then
                local m = msg.method
                local p = type(msg.params) == "table" and msg.params or {}
                if m == "turn/started" and type(p.turn) == "table" and type(p.turn.id) == "string" then
                    ctx.turn_id = p.turn.id
                    if ctx.cancel_requested then
                        self:send_protocol_cancel(ctx)
                    end
                elseif m == "item/agentMessage/delta" then
                    local delta = type(p.delta) == "string" and p.delta or ""
                    if delta ~= "" then
                        text_chunks[#text_chunks + 1] = delta
                        if type(cb.on_text) == "function" then
                            cb.on_text(tostring(p.itemId or "reply"), delta, "streaming")
                        end
                    end
                elseif m == "item/reasoning/summaryPartAdded" then
                    local rid = tostring(p.itemId or "reasoning")
                    local idx = math.tointeger(p.summaryIndex) or 0
                    if idx > 0 and reasoning_seen[rid] and type(cb.on_reasoning) == "function" then
                        cb.on_reasoning(rid, "\n\n", "streaming")
                    end
                elseif m == "item/reasoning/summaryTextDelta" then
                    local rid = tostring(p.itemId or "reasoning")
                    local delta = type(p.delta) == "string" and p.delta or ""
                    if delta ~= "" and type(cb.on_reasoning) == "function" then
                        reasoning_seen[rid] = true
                        reasoning_has_summary[rid] = true
                        cb.on_reasoning(rid, delta, "streaming")
                    end
                elseif m == "item/reasoning/textDelta" then
                    local rid = tostring(p.itemId or "reasoning")
                    local delta = type(p.delta) == "string" and p.delta or ""
                    if delta ~= "" and not reasoning_has_summary[rid] and type(cb.on_reasoning) == "function" then
                        reasoning_seen[rid] = true
                        cb.on_reasoning(rid, delta, "streaming")
                    end
                elseif m == "item/started" and type(p.item) == "table" then
                    local record = EventMapper.codex_tool_start(p.item)
                    if record then
                        tools_by_id[record.id] = record
                        if type(cb.on_tool_start) == "function" then
                            cb.on_tool_start(record.id, record)
                        end
                    end
                elseif (m == "item/commandExecution/outputDelta" or m == "item/fileChange/outputDelta") then
                    local call_id = p.itemId
                    local delta = type(p.delta) == "string" and p.delta or ""
                    if call_id and tools_by_id[call_id] and delta ~= "" then
                        local rec = tools_by_id[call_id]
                        rec.output = EventMapper.truncate_output((rec.output or "") .. delta)
                        if type(cb.on_tool_update) == "function" then
                            cb.on_tool_update(call_id, rec)
                        end
                    end
                elseif m == "item/completed" and type(p.item) == "table" then
                    completed_items[#completed_items + 1] = p.item
                    if p.item.type == "reasoning" and type(cb.on_reasoning) == "function" then
                        local rid = tostring(p.item.id or "reasoning")
                        if reasoning_seen[rid] then
                            cb.on_reasoning(rid, "", "completed")
                        else
                            local parts = {}
                            local src = (type(p.item.summary) == "table" and #p.item.summary > 0) and p.item.summary
                                or (type(p.item.content) == "table" and p.item.content or nil)
                            if src then
                                for _, seg in ipairs(src) do
                                    if type(seg) == "string" and seg:match("%S") then
                                        parts[#parts + 1] = seg
                                    end
                                end
                            end
                            if #parts > 0 then
                                reasoning_seen[rid] = true
                                cb.on_reasoning(rid, table.concat(parts, "\n\n"), "completed")
                            end
                        end
                    elseif EventMapper.is_codex_tool_item(p.item) then
                        local prev = p.item.id and tools_by_id[p.item.id] or nil
                        local record, clean_result = EventMapper.codex_tool_complete(p.item, prev)
                        tools_by_id[record.id] = record
                        if type(cb.on_tool_complete) == "function" then
                            cb.on_tool_complete(record.id, record, clean_result)
                        end
                    end
                elseif m == "thread/tokenUsage/updated" then
                    local norm = EventMapper.normalize_usage(p.tokenUsage or p, "codex")
                    if norm then
                        latest_usage = norm
                        if type(cb.on_usage) == "function" then
                            cb.on_usage(norm)
                        end
                    end
                elseif m == "error" then
                    local classified = EventMapper.classify_codex_error(json_present(p.error) and p.error or p)
                    -- 阶段 0 实证：WebSocket 401/403 会设 willRetry=true 自动重连 5 次，
                    -- 首次捕获即立刻 `turn/interrupt` 截断并判 `cli_auth_expired`！
                    if classified.immediate_interrupt then
                        fatal_error = classified
                        self:send_protocol_cancel(ctx)
                        break
                    elseif p.willRetry ~= true then
                        fatal_error = classified
                        break
                    end
                elseif m == "turn/completed" then
                    local turn = type(p.turn) == "table" and p.turn or {}
                    turn_status = type(turn.status) == "string" and turn.status or ""
                    if type(turn.items) == "table" and #turn.items > 0 then
                        completed_items = turn.items
                    end
                    if json_present(turn.error) and not fatal_error then
                        fatal_error = EventMapper.classify_codex_error(turn.error)
                    elseif turn_status == "failed" and not fatal_error then
                        fatal_error = { kind = "cli_failed", message = "Codex 轮次执行失败" }
                    end
                    break
                end
            end
        end
    end

    -- 协议循环结束：尚未收到明确响应的在途 `turn/steer` 统一标记 `unconfirmed` 并唤醒等待者，严禁自动重发。
    for req_id, steer_entry in pairs(ctx.pending_steers) do
        ctx.pending_steers[req_id] = nil
        if not steer_entry.done then
            steer_entry.done = true
            steer_entry.status = "unconfirmed"
            steer_entry.message = "轮次已结束且未收到插话确认，为避免重复执行未自动重发"
            skynet.wakeup(steer_entry.co)
        end
    end

    if fatal_error then
        return {
            ok = false,
            error_kind = fatal_error.kind,
            retry_after_seconds = fatal_error.retry_after_seconds,
            message = fatal_error.message,
            usage = latest_usage,
        }
    end

    if ctx.cancel_requested or ctx.run.cancelled or turn_status == "interrupted" then
        return {
            ok = false,
            error = Run.error("llm_cancelled", "用户已取消生成"),
            error_kind = "cancelled",
            message = "用户已取消生成",
            usage = latest_usage,
        }
    end

    if turn_status ~= "completed" then
        return {
            ok = false,
            error_kind = "cli_transient",
            message = "Codex 通道异常中断，未收到完成确认",
            usage = latest_usage,
        }
    end

    local final_text = EventMapper.extract_codex_final_text(completed_items, require_schema)
    if not final_text and not require_schema then
        final_text = table.concat(text_chunks)
    end

    if require_schema then
        -- 阶段 0 铁律：结构化输出严格仅解析 `agentMessage.phase == "final_answer"`，绝不解析 commentary！
        if type(final_text) ~= "string" or not final_text:match("%S") then
            return {
                ok = false,
                error_kind = "cli_failed",
                message = "Codex 未输出 phase=final_answer 的结构化结果",
                usage = latest_usage,
            }
        end
        local trimmed = final_text:match("^%s*(.-)%s*$") or ""
        local ok_json, decoded = pcall(json.decode, trimmed)
        if not ok_json or type(decoded) ~= "table" then
            return {
                ok = false,
                error_kind = "cli_failed",
                message = "Codex 结构化 JSON 输出解析失败",
                usage = latest_usage,
            }
        end
        if type(cb.on_structured_result) == "function" then
            cb.on_structured_result(decoded)
        end
        return {
            ok = true,
            text = trimmed,
            structured_result = decoded,
            usage = latest_usage,
        }
    end

    return {
        ok = true,
        text = final_text or "",
        usage = latest_usage,
    }
end

return CodexKernel
