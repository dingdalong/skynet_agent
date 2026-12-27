local class = require("class")
local cjson = require("cjson")
local Registry = require("agent.kernel.registry")
local Tools = require("agent.tools")
local Run = require("agent.run")
local Runtime = require("agent.tools.runtime")

---@class agent.kernel.NativeKernel
---@field type "native"
---@field agent agent
---@field base_registry agent.ToolRegistry?
local NativeKernel = class()

---@param opts { agent: agent, tool_registry?: agent.ToolRegistry }
function NativeKernel:ctor(opts)
    assert(type(opts) == "table" and opts.agent ~= nil, "NativeKernel 缺少 agent 实例")
    self.type = "native"
    self.agent = opts.agent
    self.base_registry = opts.tool_registry or (opts.agent.options and opts.agent.options.tool_registry) or nil
end

---@return table
function NativeKernel:capabilities()
    return Registry.capabilities("native")
end

---@param _model_id string
---@param _effort string
---@param llm_config llm.Config
---@param permission_config llm.Config?
function NativeKernel:set_model(_model_id, _effort, llm_config, permission_config)
    assert(type(llm_config) == "table", "NativeKernel:set_model 缺少 llm_config")
    self.agent:set_llm(llm_config, permission_config)
end

---@param base agent.ToolRegistry?
---@param req table
---@return agent.ToolRegistry?
local function resolve_turn_tool_registry(base, req)
    if not base then return nil end
    local allowed_list = nil
    if type(req.strict_tool_whitelist) == "table" then
        allowed_list = req.strict_tool_whitelist
    elseif req.mode == "read_only" then
        allowed_list = Tools.READONLY_SUBAGENT_TOOLS
    end

    if allowed_list == nil and req.disable_ask_user ~= true then
        return nil
    end

    local names = {}
    local seen = {}
    if allowed_list ~= nil then
        local ro_set = nil
        if req.mode == "read_only" then
            ro_set = {}
            for _, name in ipairs(Tools.READONLY_SUBAGENT_TOOLS) do
                ro_set[name] = true
            end
        end
        for _, name in ipairs(allowed_list) do
            if type(name) == "string" and not seen[name] then
                if (req.disable_ask_user ~= true or name ~= "ask_user")
                    and (ro_set == nil or ro_set[name] == true or name:sub(1, 9) == "workflow_") then
                    seen[name] = true
                    names[#names + 1] = name
                end
            end
        end
    else
        for _, spec in ipairs(base.specs or {}) do
            local name = spec.name
            if type(name) == "string" and name ~= "ask_user" and not seen[name] then
                seen[name] = true
                names[#names + 1] = name
            end
        end
    end
    return Tools.subset(base, names)
end

---@param req table
---@param run agent.Run
---@param cb table?
---@return table outcome
function NativeKernel:run_turn(req, run, cb)
    assert(type(req) == "table", "NativeKernel:run_turn 缺少 req")
    assert(type(run) == "table", "NativeKernel:run_turn 缺少 run")
    cb = type(cb) == "table" and cb or {}

    if run.cancelled then
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error("llm_cancelled", "用户已取消生成"),
            error_kind = "cancelled",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end

    local exclusive_lease_key = type(req.exclusive_lease_key) == "string" and req.exclusive_lease_key ~= ""
        and req.exclusive_lease_key or nil
    if req.require_destroy_on_exit == true and not exclusive_lease_key then
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error("invalid_exclusive_lease", "独占沙盒任务缺少 exclusive_lease_key"),
            error_kind = "cli_failed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end

    local on_text = type(cb.on_text) == "function"
        and function(delta, key) cb.on_text(key, delta, "streaming") end
        or function() end
    local on_reasoning = type(cb.on_reasoning) == "function"
        and function(delta, key, complete)
            cb.on_reasoning(key, delta, complete and "completed" or "streaming")
        end
        or nil

    local base_registry = self.base_registry or (self.agent.options and self.agent.options.tool_registry)
    local turn_registry = resolve_turn_tool_registry(base_registry, req)

    local seen_instances = {}
    local sandbox_dispatched = false
    local unconfirmed_process_exit = false
    local meta_persist_err = nil
    local meta_received_invalid = false

    local function has_valid_coords(meta)
        return type(meta) == "table"
            and type(meta.pod_name) == "string" and meta.pod_name ~= ""
            and type(meta.pod_uid) == "string" and meta.pod_uid ~= ""
    end

    local function record_valid_instance(meta)
        if has_valid_coords(meta) then
            seen_instances[meta.pod_uid] = {
                pod_name = meta.pod_name,
                pod_uid = meta.pod_uid,
            }
            return true
        end
        return false
    end

    local function handle_instance_meta(meta)
        local valid_coords = has_valid_coords(meta)
        if req.require_destroy_on_exit == true and not valid_coords then
            meta_received_invalid = true
            meta_persist_err = Run.error("meta_persist_failed", "沙盒元信息缺少 pod_name 或 pod_uid")
            return false, meta_persist_err.message
        end
        if type(cb.on_instance_meta) == "function" then
            local ok_cb, cb_res, cb_err = pcall(cb.on_instance_meta, meta)
            if not ok_cb or cb_res ~= true then
                local msg = tostring(cb_err or (not ok_cb and cb_res) or "持久化沙盒坐标未明确确认")
                meta_persist_err = Run.error("meta_persist_failed", msg)
                return false, msg
            end
        end
        record_valid_instance(meta)
        return true
    end

    local function handle_sandbox_dispatched(meta)
        sandbox_dispatched = true
        record_valid_instance(meta)
    end

    local function handle_process_exit(proc)
        if type(proc) == "table" and not proc.exit_frame_received then
            unconfirmed_process_exit = true
        end
    end

    local use_two_step = exclusive_lease_key ~= nil or req.require_destroy_on_exit == true
        or type(cb.on_instance_meta) == "function"
    local turn_opts = {
        llm_purpose = req.is_orchestrated == true and "workflow" or "main",
        tool_registry = turn_registry,
        output_schema = type(req.output_schema) == "table" and req.output_schema or nil,
        role_instruction = type(req.role_instruction) == "string" and req.role_instruction ~= ""
            and req.role_instruction or nil,
        exclusive_lease_key = exclusive_lease_key,
        two_step_barrier = use_two_step,
        on_instance_meta = use_two_step and handle_instance_meta or nil,
        on_sandbox_dispatched = handle_sandbox_dispatched,
        on_process_exit = handle_process_exit,
    }

    local ok_call, text, err = xpcall(function()
        return self.agent:chat(req.text or "", on_text, run, on_reasoning, req.attachments, turn_opts)
    end, debug.traceback)

    -- 尚未向独占沙盒发送任何执行载荷即被两步屏障（持久化失败/容量满）拦下并中止本轮：返回 not_started。
    if (not ok_call or text == nil) and not sandbox_dispatched and next(seen_instances) == nil then
        local barrier_err = meta_persist_err
            or ((not ok_call and Run.is_error(text)) and text or nil)
            or ((ok_call and text == nil and Run.is_error(err)) and err or nil)
        if barrier_err and (barrier_err.code == "meta_persist_failed"
                or barrier_err.code == "sandbox_capacity_full") then
            run:mark_terminated("not_started")
            return {
                ok = false,
                error = barrier_err,
                error_kind = barrier_err.code,
                dispatched_to_remote = false,
                termination_state = "not_started",
            }
        end
    end

    local termination_state = "confirmed_exited"
    local destroy_err = nil
    local need_destroy = (req.require_destroy_on_exit == true
            and (sandbox_dispatched or next(seen_instances) ~= nil or meta_received_invalid
                or meta_persist_err ~= nil or unconfirmed_process_exit))
        or (unconfirmed_process_exit and exclusive_lease_key ~= nil)

    if need_destroy then
        if next(seen_instances) == nil then
            -- 缺少必要实例坐标，绝不默认 confirmed_exited。
            termination_state = "unconfirmed"
            destroy_err = "独占沙盒缺少可核验的 pod_name/pod_uid 坐标，无法确认已退出"
        else
            local tools_cfg = self.agent.options and self.agent.options.tools or {}
            local template_name = tools_cfg.sandbox_template or "workspace"
            termination_state = "confirmed_destroyed"
            for _, inst in pairs(seen_instances) do
                local st, derr = Runtime.release_and_confirm({
                    template = template_name,
                    lease_key = exclusive_lease_key,
                    pod_name = inst.pod_name,
                    pod_uid = inst.pod_uid,
                }, tools_cfg)
                if st ~= "confirmed_destroyed" then
                    termination_state = "unconfirmed"
                    destroy_err = derr or destroy_err or "独占可写沙盒销毁未确认"
                end
            end
        end
    elseif unconfirmed_process_exit then
        -- 沙盒进程异常断连/无 KIND_EXIT 退出帧，缺少退出证据，绝不默认 confirmed_exited。
        termination_state = "unconfirmed"
        destroy_err = "沙盒进程未返回有效退出帧，远端退出状态未确认"
    end

    run:mark_terminated(termination_state)

    if not ok_call then
        return {
            ok = false,
            error = text,
            error_kind = self:classify_error(text).kind,
            dispatched_to_remote = true,
            termination_state = termination_state,
        }
    end

    if text == nil then
        local failure_err = err or Run.error("llm_request_failed", "LLM 请求失败")
        return {
            ok = false,
            error = failure_err,
            error_kind = self:classify_error(failure_err).kind,
            dispatched_to_remote = true,
            termination_state = termination_state,
        }
    end

    if termination_state == "unconfirmed" then
        return {
            ok = false,
            text = text,
            error = Run.error("remote_stop_unconfirmed", destroy_err or "独占可写沙盒销毁未确认"),
            error_kind = "remote_stop_unconfirmed",
            dispatched_to_remote = true,
            termination_state = "unconfirmed",
        }
    end

    local structured_result = nil
    if type(req.output_schema) == "table" then
        local trimmed = tostring(text):match("^%s*(.-)%s*$") or ""
        local ok_dec, decoded = pcall(cjson.decode, trimmed)
        if not ok_dec or type(decoded) ~= "table" then
            return {
                ok = false,
                text = text,
                error = Run.error("invalid_structured_output", "结构化 JSON 输出解析失败"),
                error_kind = "cli_failed",
                dispatched_to_remote = true,
                termination_state = termination_state,
            }
        end
        structured_result = decoded
        if type(cb.on_structured_result) == "function" then
            cb.on_structured_result(decoded)
        end
    end

    return {
        ok = true,
        text = text,
        dispatched_to_remote = true,
        termination_state = termination_state,
        structured_result = structured_result,
    }
end

---@param run agent.Run
---@param text string
---@return boolean, string?
function NativeKernel:steer(run, text)
    if type(run) ~= "table" or type(run.enqueue_steer) ~= "function" then
        return false, "当前任务不支持插话"
    end
    return run:enqueue_steer({
        id = "steer-" .. tostring(os.time()),
        text = text,
        created_at = os.time() * 1000,
        position = 0,
    })
end

---@param run agent.Run
function NativeKernel:cancel(run)
    if type(run) == "table" and type(run.cancel) == "function" then
        run:cancel()
    end
end

---@param err any
---@return { kind: string, retry_after_seconds?: integer, message: string }
function NativeKernel:classify_error(err)
    if Run.is_error(err) then
        if err.code == "llm_cancelled" then
            return { kind = "cancelled", message = err.message or "任务已取消" }
        end
        if err.provider_code == "rate_limit_exceeded" or err.code == "llm_http_429" then
            return { kind = "cli_rate_limited", message = err.message or "模型请求限流" }
        end
        if err.provider_code == "invalid_api_key" or err.provider_code == "authentication_error"
            or err.code == "llm_http_401" or err.code == "llm_http_403" then
            return { kind = "cli_auth_expired", message = err.message or "模型认证失败" }
        end
        if err.code == "llm_timeout" or err.code == "llm_connect_failed" or err.code == "llm_http_read_failed"
            or err.code == "llm_http_500" or err.code == "llm_http_502" or err.code == "llm_http_503"
            or err.code == "llm_http_504" then
            return { kind = "cli_transient", message = err.message or "模型服务暂时不可用" }
        end
        return { kind = "cli_failed", message = err.message or err.code }
    end
    return { kind = "cli_failed", message = tostring(err or "执行失败") }
end

function NativeKernel:close()
    if self.agent then
        self.agent:close()
    end
end

return NativeKernel
