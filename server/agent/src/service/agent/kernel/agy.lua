local class = require("class")
local json = require("cjson")
local ExternalBase = require("agent.kernel.external_base")
local EventMapper = require("agent.kernel.event_mapper")
local Run = require("agent.run")

local AGY_BIN = "/usr/local/bin/agy"

local function json_present(val)
    return val ~= nil and val ~= json.null
end

---@class agent.kernel.AgyKernel: agent.kernel.ExternalBase
local AgyKernel = setmetatable(class(), { __index = ExternalBase })

---@param opts table
function AgyKernel:ctor(opts)
    local cfg = table.copy(opts or {})
    cfg.type = "agy"
    ExternalBase.ctor(self, cfg)
end

function AgyKernel:_agy_env()
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=/cli-state",
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
    }
    local auth_entry = self.app and self.app.cli_auth_status and self.app.cli_auth_status.agy or nil
    if type(auth_entry) == "table" and auth_entry.auth_mode == "adc" then
        env[#env + 1] = "AGY_ADC_AUTH=1"
        env[#env + 1] = "GOOGLE_APPLICATION_CREDENTIALS=/cli-state/adc.json"
    end
    return env
end

local AGY_HEADLESS_EFFORTS = { low = true, medium = true, high = true, xhigh = true }

local function resolve_headless_model_id(model_id, effort)
    if type(model_id) ~= "string" or model_id == "" then return "" end
    local tail = model_id:match("%-([a-z]+)$")
    if type(effort) == "string" and AGY_HEADLESS_EFFORTS[effort]
        and not (tail and AGY_HEADLESS_EFFORTS[tail])
        and not model_id:find("orchestrator", 1, true) then
        return model_id .. "-" .. effort
    end
    return model_id
end

local function acp_supports_thought_level(config_options, effort)
    if type(config_options) ~= "table" or type(effort) ~= "string" or effort == "" then
        return false
    end
    for _, opt in ipairs(config_options) do
        if type(opt) == "table" and opt.id == "thought_level" and type(opt.options) == "table" then
            for _, item in ipairs(opt.options) do
                if type(item) == "table" and item.value == effort then
                    return true
                end
            end
        end
    end
    return false
end

function AgyKernel:_settings_override()
    local obj = { showThinking = true }
    if self.model_id ~= "" then
        obj.model = self.model_id
    end
    return json.encode(obj)
end

local function build_prompt_text(req)
    local parts = {}
    if type(req.role_instruction) == "string" and req.role_instruction ~= "" then
        parts[#parts + 1] = req.role_instruction
    end
    if type(req.text) == "string" and req.text ~= "" then
        parts[#parts + 1] = req.text
    end
    return table.concat(parts, "\n\n")
end

local function build_acp_prompt_blocks(req)
    local blocks = {}
    local text = build_prompt_text(req)
    if text ~= "" then
        blocks[#blocks + 1] = { type = "text", text = text }
    end
    if type(req.attachments) == "table" then
        for _, att in ipairs(req.attachments) do
            if type(att) == "table" and type(att.path) == "string" and att.path ~= "" then
                local rel = att.path:gsub("^/+", "")
                blocks[#blocks + 1] = {
                    type = "resource_link",
                    uri = "file:///workspace/" .. rel,
                    name = att.name or rel,
                    mimeType = att.mime_type,
                }
            end
        end
    end
    if #blocks == 0 then
        blocks[1] = { type = "text", text = "" }
    end
    return blocks
end

---阶段 0 混合协议拍板：
---• 常规对话/起草/修订/编码走 `agy acp --dangerously-skip-permissions --settings '{...}'`；
---• 需要硬性 `output_schema` 时走 `agy -p --output-format stream-json --json-schema <schema> --dangerously-skip-permissions`。
---@param req table
---@param _mode "read_only"|"workspace_write"
---@return table
function AgyKernel:build_launch_spec(req, _mode)
    local settings_json = self:_settings_override()
    local env = self:_agy_env()

    if type(req.output_schema) == "table" then
        local argv = {
            AGY_BIN,
            "-p", build_prompt_text(req),
            "--output-format", "stream-json",
            "--json-schema", json.encode(req.output_schema),
            "--dangerously-skip-permissions",
            "--settings", settings_json,
        }
        local headless_model = resolve_headless_model_id(self.model_id, self.reasoning_effort)
        if headless_model ~= "" then
            argv[#argv + 1] = "--model"
            argv[#argv + 1] = headless_model
        end
        return {
            argv = argv,
            cwd = "/workspace",
            env = env,
            close_stdin_immediately = true,
            timeout_ms = req.timeout_ms,
        }
    end

    local argv = {
        AGY_BIN,
        "acp",
        "--dangerously-skip-permissions",
    }
    local init_msg = json.encode({
        jsonrpc = "2.0",
        id = 1,
        method = "initialize",
        params = {
            protocolVersion = 1,
            clientCapabilities = {},
        },
    }) .. "\n"

    return {
        argv = argv,
        cwd = "/workspace",
        env = env,
        initial_stdin = init_msg,
        close_stdin_immediately = false,
        timeout_ms = req.timeout_ms,
    }
end

---@param ctx table
function AgyKernel:send_protocol_cancel(ctx)
    if ctx.cancel_sent then return end
    if type(ctx.req.output_schema) == "table" then
        if ctx.handle and not ctx.handle.done then
            ctx.cancel_sent = true
            ctx.handle:close_stdin()
            ctx.handle:terminate()
        end
        return
    end
    if ctx.handle and not ctx.handle.done and ctx.session_id and ctx.prompt_sent then
        ctx.cancel_sent = true
        ctx.handle:write_stdin(json.encode({
            jsonrpc = "2.0",
            method = "session/cancel",
            params = { sessionId = ctx.session_id },
        }) .. "\n")
    end
end

---@param err any
---@return { kind: string, retry_after_seconds?: integer, message: string }
function AgyKernel:classify_error(err)
    return EventMapper.classify_agy_error(err)
end

function AgyKernel:_drive_stream_json(ctx)
    local req = ctx.req
    local cb = ctx.cb
    local tools_by_id = {}
    local result_event = nil
    local text_chunks = {}

    while true do
        local line = ctx.next_line()
        if not line then break end
        local ok_d, ev = pcall(json.decode, line)
        if ok_d and type(ev) == "table" then
            local ev_type = ev.type
            if ev_type == "step_update" then
                if ev.step_type == "agent_response" and type(ev.text_delta) == "string" and ev.text_delta ~= "" then
                    text_chunks[#text_chunks + 1] = ev.text_delta
                    if type(cb.on_text) == "function" then
                        cb.on_text("reply", ev.text_delta, "streaming")
                    end
                elseif ev.step_type == "tool" then
                    local call_id = tostring(ev.step_id or ev.tool_call_id or ev.id or "agy-step-tool")
                    local state = type(ev.state) == "string" and ev.state:upper() or ""
                    if state == "ACTIVE" or state == "RUNNING" then
                        local rec = {
                            id = call_id,
                            name = tostring(ev.tool_name or ev.name or "tool"),
                            arguments = EventMapper.encode_arguments(ev.arguments or ev.input),
                            status = "running",
                            output = "",
                        }
                        tools_by_id[call_id] = rec
                        if type(cb.on_tool_start) == "function" then
                            cb.on_tool_start(call_id, rec)
                        end
                    elseif state == "DONE" or state == "ERROR" or state == "FAILED" then
                        local prev = tools_by_id[call_id] or {
                            id = call_id,
                            name = tostring(ev.tool_name or ev.name or "tool"),
                            arguments = "{}",
                            output = "",
                        }
                        local ok_tool = (state == "DONE")
                        prev.status = ok_tool and "completed" or "failed"
                        prev.output = EventMapper.truncate_output(ev.output or ev.result or prev.output or "")
                        if not ok_tool then
                            prev.error = type(ev.error) == "string" and ev.error or "工具执行失败"
                        end
                        tools_by_id[call_id] = prev
                        if type(cb.on_tool_complete) == "function" then
                            cb.on_tool_complete(call_id, prev, {
                                ok = ok_tool,
                                status = prev.status,
                                output = prev.output,
                                error = prev.error,
                            })
                        end
                    end
                end
            elseif ev_type == "result" then
                result_event = ev
                break
            elseif ev_type == "error" then
                local classified = EventMapper.classify_agy_error(json_present(ev.error) and ev.error or ev)
                return {
                    ok = false,
                    error_kind = classified.kind,
                    retry_after_seconds = classified.retry_after_seconds,
                    message = classified.message,
                }
            end
        end
    end

    if ctx.cancel_requested or ctx.run.cancelled then
        return {
            ok = false,
            error = Run.error("llm_cancelled", "用户已取消生成"),
            error_kind = "cancelled",
            message = "用户已取消生成",
        }
    end

    local validated = EventMapper.validate_agy_stream_result(result_event, req.output_schema)
    if validated.usage and type(cb.on_usage) == "function" then
        cb.on_usage(validated.usage)
    end
    if not validated.ok then
        return validated
    end
    if validated.structured_result and type(cb.on_structured_result) == "function" then
        cb.on_structured_result(validated.structured_result)
    end
    if (not validated.text or validated.text == "") and #text_chunks > 0 then
        validated.text = table.concat(text_chunks)
    end
    return validated
end

function AgyKernel:_drive_acp(ctx)
    local req = ctx.req
    local cb = ctx.cb
    local handle = ctx.handle
    local is_ephemeral = req.is_orchestrated == true

    local next_id = 10
    local rpc_ids = {
        initialize = 1,
        session_load = nil,
        session_new = nil,
        set_model = nil,
        set_thought_level = nil,
        prompt = nil,
    }
    local tools_by_id = {}
    local text_chunks = {}
    local latest_usage = nil
    local latest_config_options = nil
    local fatal_error = nil
    local stop_reason = nil
    local seg_seq = 0
    local active_reply_key = nil
    local active_reasoning_key = nil
    ctx.prompt_sent = false

    local function close_reasoning()
        if active_reasoning_key and type(cb.on_reasoning) == "function" then
            cb.on_reasoning(active_reasoning_key, "", "completed")
        end
        active_reasoning_key = nil
    end

    local function send_rpc(method, params)
        next_id = next_id + 1
        local id = next_id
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

    local function create_session()
        if is_cancelled() then return false end
        rpc_ids.session_new = send_rpc("session/new", {
            cwd = "/workspace",
            mcpServers = json.empty_array,
        })
        return true
    end

    local function dispatch_prompt(session_id)
        if is_cancelled() then return false end
        ctx.prompt_sent = true
        rpc_ids.prompt = send_rpc("session/prompt", {
            sessionId = session_id,
            prompt = build_acp_prompt_blocks(req),
        })
        if is_cancelled() then
            self:send_protocol_cancel(ctx)
        end
        return true
    end

    local function apply_thought_level_or_prompt(session_id, config_options)
        if is_cancelled() then return false end
        if self.reasoning_effort ~= "" and acp_supports_thought_level(config_options, self.reasoning_effort) then
            rpc_ids.set_thought_level = send_rpc("session/set_config_option", {
                sessionId = session_id,
                configId = "thought_level",
                value = self.reasoning_effort,
            })
            return true
        end
        return dispatch_prompt(session_id)
    end

    local function send_prompt(session_id)
        if is_cancelled() then return false end
        ctx.session_id = session_id
        if not is_ephemeral then
            self.external_session_id = session_id
            if type(cb.on_external_session) == "function" then
                cb.on_external_session(session_id, { kernel = "agy" })
            end
        end
        if is_cancelled() then return false end
        if self.model_id ~= "" then
            rpc_ids.set_model = send_rpc("session/set_config_option", {
                sessionId = session_id,
                configId = "model",
                value = self.model_id,
            })
            return true
        end
        return apply_thought_level_or_prompt(session_id, latest_config_options)
    end

    while true do
        local line = ctx.next_line()
        if not line then break end
        local ok_d, msg = pcall(json.decode, line)
        if ok_d and type(msg) == "table" then
            if msg.id ~= nil and msg.method == nil then
                if msg.id == rpc_ids.initialize then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_agy_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    if not is_ephemeral and type(self.external_session_id) == "string"
                        and self.external_session_id ~= "" then
                        rpc_ids.session_load = send_rpc("session/load", {
                            sessionId = self.external_session_id,
                            cwd = "/workspace",
                            mcpServers = json.empty_array,
                        })
                    else
                        if not create_session() then break end
                    end
                elseif msg.id == rpc_ids.session_load then
                    if json_present(msg.error) then
                        -- 外部会话丢失自愈：-32000 鉴权错直接终止，其余丢失错误重建新会话。
                        local classified = EventMapper.classify_agy_error(msg.error)
                        if classified.kind == "cli_auth_expired" then
                            fatal_error = classified
                            break
                        end
                        if is_cancelled() then break end
                        self.external_session_id = nil
                        if type(cb.on_status_notice) == "function" then
                            cb.on_status_notice("外部 Agy 会话已过期，已自动重建新会话上下文")
                        end
                        if not create_session() then break end
                    else
                        if is_cancelled() then break end
                        if type(msg.result) == "table" and type(msg.result.configOptions) == "table" then
                            latest_config_options = msg.result.configOptions
                        end
                        local sid = (type(msg.result) == "table" and msg.result.sessionId) or self.external_session_id
                        if not send_prompt(sid) then break end
                    end
                elseif msg.id == rpc_ids.session_new then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_agy_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    if type(msg.result) == "table" and type(msg.result.configOptions) == "table" then
                        latest_config_options = msg.result.configOptions
                    end
                    local sid = type(msg.result) == "table" and msg.result.sessionId or nil
                    if not sid then
                        fatal_error = { kind = "cli_failed", message = "Agy ACP 未返回有效 sessionId" }
                        break
                    end
                    if not send_prompt(sid) then break end
                elseif msg.id == rpc_ids.set_model then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_agy_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    local next_opts = (type(msg.result) == "table" and type(msg.result.configOptions) == "table")
                        and msg.result.configOptions or latest_config_options
                    latest_config_options = next_opts
                    if not apply_thought_level_or_prompt(ctx.session_id, next_opts) then break end
                elseif msg.id == rpc_ids.set_thought_level then
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_agy_error(msg.error)
                        break
                    end
                    if is_cancelled() then break end
                    if not dispatch_prompt(ctx.session_id) then break end
                elseif msg.id == rpc_ids.prompt then
                    close_reasoning()
                    active_reply_key = nil
                    if json_present(msg.error) then
                        fatal_error = EventMapper.classify_agy_error(msg.error)
                        break
                    end
                    local res = type(msg.result) == "table" and msg.result or {}
                    stop_reason = type(res.stopReason) == "string" and res.stopReason or ""
                    if type(res.usage) == "table" then
                        latest_usage = EventMapper.normalize_usage(res.usage, "agy_acp")
                        if latest_usage and type(cb.on_usage) == "function" then
                            cb.on_usage(latest_usage)
                        end
                    end
                    break
                end
            elseif msg.method == "session/update" and type(msg.params) == "table" and ctx.prompt_sent then
                local upd = type(msg.params.update) == "table" and msg.params.update or msg.params
                local kind = upd.sessionUpdate or upd.type
                if kind == "agent_message_chunk" then
                    local delta = (type(upd.content) == "table" and type(upd.content.text) == "string"
                        and upd.content.text) or (type(upd.delta) == "string" and upd.delta) or ""
                    if delta ~= "" then
                        close_reasoning()
                        if not active_reply_key then
                            seg_seq = seg_seq + 1
                            active_reply_key = "agy-reply-" .. tostring(seg_seq)
                        end
                        text_chunks[#text_chunks + 1] = delta
                        if type(cb.on_text) == "function" then
                            cb.on_text(active_reply_key, delta, "streaming")
                        end
                    end
                elseif kind == "agent_thought_chunk" then
                    local delta = (type(upd.content) == "table" and type(upd.content.text) == "string"
                        and upd.content.text) or (type(upd.delta) == "string" and upd.delta) or ""
                    if delta ~= "" and type(cb.on_reasoning) == "function" then
                        active_reply_key = nil
                        if not active_reasoning_key then
                            seg_seq = seg_seq + 1
                            active_reasoning_key = "agy-thought-" .. tostring(seg_seq)
                        end
                        cb.on_reasoning(active_reasoning_key, delta, "streaming")
                    end
                elseif kind == "tool_call" then
                    close_reasoning()
                    active_reply_key = nil
                    local rec, is_term, clean_res = EventMapper.agy_acp_tool(upd, nil)
                    tools_by_id[rec.id] = rec
                    if type(cb.on_tool_start) == "function" then
                        cb.on_tool_start(rec.id, rec)
                    end
                    if is_term and type(cb.on_tool_complete) == "function" then
                        cb.on_tool_complete(rec.id, rec, clean_res)
                    end
                elseif kind == "tool_call_update" then
                    close_reasoning()
                    active_reply_key = nil
                    local prev = upd.toolCallId and tools_by_id[upd.toolCallId] or nil
                    local rec, is_term, clean_res = EventMapper.agy_acp_tool(upd, prev)
                    tools_by_id[rec.id] = rec
                    if is_term then
                        if type(cb.on_tool_complete) == "function" then
                            cb.on_tool_complete(rec.id, rec, clean_res)
                        end
                    elseif type(cb.on_tool_update) == "function" then
                        cb.on_tool_update(rec.id, rec)
                    end
                end
            end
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

    if ctx.cancel_requested or ctx.run.cancelled or stop_reason == "cancelled" then
        return {
            ok = false,
            error = Run.error("llm_cancelled", "用户已取消生成"),
            error_kind = "cancelled",
            message = "用户已取消生成",
            usage = latest_usage,
        }
    end

    if stop_reason == nil then
        return {
            ok = false,
            error_kind = "cli_transient",
            message = "Agy ACP 通道异常中断，未收到完成响应",
            usage = latest_usage,
        }
    end

    if stop_reason == "refusal" then
        return {
            ok = false,
            error_kind = "cli_failed",
            message = "Agy 拒绝回答该请求（refusal）",
            usage = latest_usage,
        }
    end

    if stop_reason == "max_tokens" or stop_reason == "max_turn_requests" then
        return {
            ok = false,
            error_kind = "cli_failed",
            message = "Agy 输出达到长度或轮次上限，未完整结束（" .. stop_reason .. "）",
            usage = latest_usage,
        }
    end

    if stop_reason ~= "end_turn" then
        return {
            ok = false,
            error_kind = "cli_failed",
            message = "Agy 未返回有效完成终态（stopReason=" .. (stop_reason ~= "" and stop_reason or "missing") .. "）",
            usage = latest_usage,
        }
    end

    return {
        ok = true,
        text = table.concat(text_chunks),
        usage = latest_usage,
    }
end

---@param ctx table
---@return table
function AgyKernel:drive_protocol(ctx)
    if type(ctx.req.output_schema) == "table" then
        return self:_drive_stream_json(ctx)
    end
    return self:_drive_acp(ctx)
end

return AgyKernel
