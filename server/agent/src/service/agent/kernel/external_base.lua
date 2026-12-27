local class = require("class")
local skynet = require("skynet")
local Registry = require("agent.kernel.registry")
local CliAuth = require("agent.cli_auth")
local Limiter = require("agent.llm.limiter")
local Usage = require("agent.usage")
local Workspace = require("agent.workspace")
local Runtime = require("agent.tools.runtime")
local Run = require("agent.run")
local log = require("log")
local config = require("etc.cfg").agent

local DEFAULT_TURN_TIMEOUT_MS = 600000
local DEFAULT_CANCEL_GRACE_MS = 3000
local DEFAULT_EXIT_GRACE_MS = 3000

---@class agent.kernel.ExternalBase
---@field type "agy"|"codex"
---@field app agent.App
---@field session agent.session.AgentSession?
---@field binding table
---@field model_id string
---@field reasoning_effort string
---@field external_session_id string?
---@field active_ctx table?
---@field skip_auth_precheck boolean
---@field cancel_grace_ms integer
---@field exit_grace_ms integer
local ExternalBase = class()

---@param opts table
function ExternalBase:ctor(opts)
    assert(type(opts) == "table", "ExternalBase 缺少构造参数")
    assert(type(opts.type) == "string" and (opts.type == "agy" or opts.type == "codex"), "无效的外部内核类型")
    assert(type(opts.app) == "table", "ExternalBase 缺少 app 实例")
    assert(type(opts.binding) == "table" and type(opts.binding.directory) == "string", "ExternalBase 缺少项目绑定")
    self.type = opts.type
    self.app = opts.app
    self.session = opts.session
    self.binding = opts.binding
    self.model_id = type(opts.model_id) == "string" and opts.model_id or ""
    self.reasoning_effort = type(opts.reasoning_effort) == "string" and opts.reasoning_effort or ""
    self.fast_mode = opts.fast_mode == true
    self.external_session_id = type(opts.external_session_id) == "string" and opts.external_session_id ~= ""
        and opts.external_session_id or nil
    self.active_ctx = nil
    self.skip_auth_precheck = opts.skip_auth_precheck == true
    self.cancel_grace_ms = math.max(50, tonumber(opts.cancel_grace_ms) or DEFAULT_CANCEL_GRACE_MS)
    self.exit_grace_ms = math.max(50, tonumber(opts.exit_grace_ms) or DEFAULT_EXIT_GRACE_MS)
    self.tools_config = opts.tools_config or (config and config.tools) or {}
    self.cli_config = opts.cli_config or (config and config.cli) or {}
end

---@return table
function ExternalBase:capabilities()
    return Registry.capabilities(self.type)
end

---@param model_id string
---@param effort string?
---@param fast_mode boolean?
function ExternalBase:set_model(model_id, effort, fast_mode)
    if type(model_id) == "string" and model_id ~= "" then
        self.model_id = model_id
    end
    if type(effort) == "string" then
        self.reasoning_effort = effort
    end
    if fast_mode ~= nil then
        self.fast_mode = fast_mode == true
    end
end

---子类覆写：构造传给 `kernel_exec.lua` 的启动参数（`argv[1]` 必须为绝对路径）。
---@param _req table
---@param _mode "read_only"|"workspace_write"
---@return table
function ExternalBase:build_launch_spec(_req, _mode)
    error("子类必须实现 build_launch_spec")
end

---子类覆写：在流式通道上驱动协议直至本轮结束。
---@param _ctx table
---@return table
function ExternalBase:drive_protocol(_ctx)
    error("子类必须实现 drive_protocol")
end

---子类覆写：发送协议级优雅取消（如 `turn/interrupt` / `session/cancel`）。
---@param _ctx table
function ExternalBase:send_protocol_cancel(_ctx)
end

---子类覆写：向正在运行的轮次发送原生中途插话。
---@param _ctx table
---@param _text string
---@return boolean, string?
function ExternalBase:send_protocol_steer(_ctx, _text)
    return false, "当前内核不支持运行中原生插话"
end

---@param err any
---@return { kind: string, retry_after_seconds?: integer, message: string }
function ExternalBase:classify_error(err)
    return { kind = "cli_failed", message = tostring(err or "外部内核执行失败") }
end

---@param _run agent.Run
---@param text string
---@return boolean, string?, string?
function ExternalBase:steer(_run, text)
    if not self:capabilities().supports_steer then
        return false, "当前内核不支持运行中原生插话", "unsupported"
    end
    local ctx = self.active_ctx
    if not ctx or ctx.protocol_done or not ctx.handle or ctx.handle.done then
        return false, "当前没有正在进行的外部内核轮次", "not_ready"
    end
    return self:send_protocol_steer(ctx, text)
end

---@param run agent.Run
function ExternalBase:cancel(run)
    if type(run) == "table" and type(run.cancel) == "function" then
        run:cancel()
    end
end

function ExternalBase:close()
    local ctx = self.active_ctx
    if ctx and ctx.handle and not ctx.handle.done then
        pcall(self.send_protocol_cancel, self, ctx)
        ctx.handle:terminate()
    end
    self.active_ctx = nil
end

---统一执行一轮外部 CLI 调用：
---严格顺序 = 授权快速预检 -> 用户级槽位（Codex 单并发 WAL / Agy 信号量）-> 节点级 `.llm_limiter`（在线 high / 编排 workflow normal）
----> 预写 `starting` -> 两步屏障握手收 `KIND_META` -> 条件回写 `running` + `(pod_name, pod_uid)` -> 发载荷 -> 驱动协议 -> 四态退出确认。
---绝不对可写轮次（`mode == "workspace_write"`）做任何底层自动重试！
---@param req table
---@param run agent.Run
---@param cb table?
---@return table outcome
function ExternalBase:run_turn(req, run, cb)
    assert(type(req) == "table", "ExternalBase:run_turn 缺少 req")
    assert(type(run) == "table", "ExternalBase:run_turn 缺少 run")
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

    -- 1. 授权快速预检：避免 Agy 无头 `--json-schema` 未登录阻塞 60 秒，也避免浪费冷启动。
    if not self.skip_auth_precheck then
        local auth_map = self.app.cli_auth_status
        local entry = type(auth_map) == "table" and auth_map[self.type] or nil
        if not entry or entry.authorized ~= true then
            run:mark_terminated("not_started")
            return {
                ok = false,
                error = Run.error("cli_auth_expired", "请先在设置中完成该外部内核授权"),
                error_kind = "cli_auth_expired",
                dispatched_to_remote = false,
                termination_state = "not_started",
            }
        end
    end

    -- 2. 先拿用户级内核槽（Codex OAuth 走单并发 + DB active_exec；等待者取消绝不碰持有者锁）。
    local slot, slot_err = CliAuth.acquire_kernel_slot(self.app, self.type, {
        kind = "turn",
        blocking = true,
        run = run,
        exec_id = req.exec_id,
    })
    if not slot then
        local err_kind = slot_err and slot_err.error_kind or "cli_failed"
        local msg = slot_err and slot_err.message or "无法获取外部内核执行槽位"
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error(err_kind == "cancelled" and "llm_cancelled" or err_kind, msg),
            error_kind = err_kind,
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end
    local _slot_guard <close> = CliAuth.guard_slot(slot)
    local _ = _slot_guard

    -- 3. 再向节点单例 `.llm_limiter` 领全局并发槽（在线 main -> high，编排 workflow -> normal）。
    local llm_purpose = req.is_orchestrated == true and "workflow" or "main"
    local limiter_req = {
        cancelled = false,
        limiter_cancel = nil,
        cancel = function(req_self)
            req_self.cancelled = true
            local fn = req_self.limiter_cancel
            if type(fn) == "function" then
                req_self.limiter_cancel = nil
                pcall(fn)
            end
            return true
        end,
    }
    run.llm_request = limiter_req
    local limiter_lease, limiter_err = Limiter.acquire(llm_purpose, limiter_req, run)
    if run.llm_request == limiter_req then
        run.llm_request = nil
    end
    if not limiter_lease then
        slot:release_clean()
        local is_cancel = limiter_err and limiter_err.code == "llm_cancelled"
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = limiter_err or Run.error("llm_limiter_unavailable", "全局并发调度服务不可用"),
            error_kind = is_cancel and "cancelled" or "cli_transient",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end
    -- `<close>` 守卫确保任何退出（含 `unconfirmed`）都立刻释放节点级全局槽，绝不拖垮整节点。
    local _limiter_guard <close> = limiter_lease
    local _ = _limiter_guard

    -- 4. 解析模板、独立挂载路径与任务独占租约键。
    local mode = req.mode == "read_only" and "read_only" or "workspace_write"
    local template_name = self.type .. (mode == "read_only" and "-ro" or "-rw")
    local lease_key = (type(req.exclusive_lease_key) == "string" and req.exclusive_lease_key ~= "")
        and req.exclusive_lease_key or Runtime.project_lease_key(self.binding)
    local ws_root = self.tools_config.workspace_root or "/work"
    local user_id = self.app.identity.user_id

    local ok_mounts, mount_subpaths_or_err = pcall(function()
        local cli_dir = Workspace.ensure_cli_state(ws_root, user_id, self.type)
        local mounts = {
            workspace = self.binding.directory,
            ["cli-state"] = cli_dir.subpath,
        }
        if self.type == "codex" then
            assert(type(self.binding.storage_key) == "string" and #self.binding.storage_key == 32,
                "Codex 沙盒缺少合法项目 storage_key")
            local proj_dir = Workspace.ensure_project_cli_state(ws_root, user_id, self.binding.storage_key, "codex")
            mounts["proj-state"] = proj_dir.subpath
        end
        return mounts
    end)
    if not ok_mounts then
        slot:release_clean()
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error("workspace_unavailable", tostring(mount_subpaths_or_err)),
            error_kind = "cli_failed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end
    local mount_subpaths = mount_subpaths_or_err

    -- 5. 预写 `starting`（两步屏障前，载荷尚未发送）。
    local ok_pre, pre_err = slot:prewrite_starting({
        template_name = template_name,
        lease_key = lease_key,
    })
    if not ok_pre then
        slot:release_clean()
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error("db_unconfirmed", pre_err or "预写 Codex 执行锁失败"),
            error_kind = "db_unconfirmed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end

    -- 6. 构造驱动启动参数与两步屏障流式通道。
    local ok_spec, launch_spec = pcall(self.build_launch_spec, self, req, mode)
    if not ok_spec or type(launch_spec) ~= "table" then
        slot:release_clean()
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error("cli_failed", tostring(launch_spec or "外部内核启动参数无效")),
            error_kind = "cli_failed",
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end

    local line_queue = {}
    local line_waiter = nil
    local stdout_buf = ""
    local stream_closed = false
    local instance_meta = nil

    local function push_line(line)
        line_queue[#line_queue + 1] = line
        if line_waiter then
            local co = line_waiter
            line_waiter = nil
            skynet.wakeup(co)
        end
    end

    local timeout_ms = launch_spec.timeout_ms or self.cli_config.turn_timeout_ms or DEFAULT_TURN_TIMEOUT_MS
    local handle, open_err = Runtime.open_stream(self.tools_config, {
        template = template_name,
        channel = "kernel",
        lease_key = lease_key,
        mount_subpaths = mount_subpaths,
        display_name = self.binding.project_name or self.type,
        run = run,
        timeout_ms = timeout_ms,
        suppress_raw_stderr_log = true,
        two_step_barrier = true,
        on_instance_meta = function(meta)
            -- 必须先按 exec_id 条件持久化 Pod 坐标成功（且上层回调显式返回 true），才允许发送执行载荷！
            local ok_mark = slot:mark_running(meta)
            if ok_mark ~= true then
                return false, "持久化 Codex Pod 坐标失败"
            end
            if type(cb.on_instance_meta) == "function" then
                local ok_cb, cb_res, cb_err = pcall(cb.on_instance_meta, meta)
                if not ok_cb or cb_res ~= true then
                    return false, cb_err or (not ok_cb and cb_res) or "上层持久化 Pod 坐标未明确确认"
                end
            end
            instance_meta = meta
            return true
        end,
        on_stdout = function(chunk)
            stdout_buf = stdout_buf .. chunk
            while true do
                local nl = stdout_buf:find("\n", 1, true)
                if not nl then break end
                local line = stdout_buf:sub(1, nl - 1)
                stdout_buf = stdout_buf:sub(nl + 1)
                if line:match("%S") then
                    push_line(line)
                end
            end
        end,
        on_stderr = function(_chunk)
            -- 严禁记录原始 stderr，避免任何凭据或调试信息入日志。
        end,
        task = {
            kind = "external_kernel",
            argv = launch_spec.argv,
            cwd = launch_spec.cwd or "/workspace",
            env = launch_spec.env,
            mkdirs = launch_spec.mkdirs,
            initial_stdin = launch_spec.initial_stdin,
            close_stdin_immediately = launch_spec.close_stdin_immediately == true,
            timeout_ms = timeout_ms,
        },
    })

    if not handle then
        -- 明确执行前拒收（如 sandbox_capacity_full、meta_persist_failed、cancelled）：
        -- dispatched_to_remote = false, termination_state = "not_started"，立即安全清零预写锁！
        if type(slot.mark_stopped_clean) == "function" then slot:mark_stopped_clean() end
        slot:release_clean()
        local err_kind = (open_err and open_err.error_kind) or "runtime_unavailable"
        local msg = (open_err and open_err.message) or "无法启动外部内核沙盒"
        run:mark_terminated("not_started")
        return {
            ok = false,
            error = Run.error(err_kind == "cancelled" and "llm_cancelled" or err_kind, msg),
            error_kind = err_kind,
            dispatched_to_remote = false,
            termination_state = "not_started",
        }
    end

    instance_meta = instance_meta or handle.instance_meta

    -- 监控底层 handle 结束，立即唤醒正在读下一行的协议循环。
    skynet.fork(function()
        handle:wait()
        if stdout_buf:match("%S") then
            local tail = stdout_buf
            stdout_buf = ""
            push_line(tail)
        end
        stream_closed = true
        if line_waiter then
            local co = line_waiter
            line_waiter = nil
            skynet.wakeup(co)
        end
    end)

    local ctx = {
        kernel = self,
        handle = handle,
        req = req,
        run = run,
        cb = cb,
        mode = mode,
        llm_purpose = llm_purpose,
        instance_meta = instance_meta,
        cancel_requested = false,
        protocol_done = false,
        next_line = function()
            while #line_queue == 0 do
                if stream_closed or handle.done then
                    return nil
                end
                line_waiter = coroutine.running()
                skynet.wait(line_waiter)
            end
            return table.remove(line_queue, 1)
        end,
    }
    self.active_ctx = ctx

    -- 7. 注册协议级优雅取消回调（优先协议取消 + 3 秒宽限，超时才关 socket 强杀）。
    local cancel_timer_armed = false
    local function trigger_cancel()
        if ctx.cancel_requested then return end
        ctx.cancel_requested = true
        pcall(self.send_protocol_cancel, self, ctx)
        if not cancel_timer_armed and not handle.done then
            cancel_timer_armed = true
            skynet.timeout(math.max(1, math.ceil(self.cancel_grace_ms / 10)), function()
                if not handle.done then
                    handle:terminate()
                end
            end)
        end
    end
    run:set_kernel_canceller(trigger_cancel)
    if run.cancelled then
        trigger_cancel()
    end

    -- 8. 运行协议驱动（绝不对可写轮次做底层自动重试）。
    local ok_drive, drive_res = xpcall(function()
        return self:drive_protocol(ctx)
    end, debug.traceback)
    ctx.protocol_done = true
    self.active_ctx = nil
    run:set_kernel_canceller(nil)

    -- 协议阶段完成后关闭 stdin 让子进程正常收尾；超过宽限未退出再触发 terminate -> release_and_confirm。
    handle:close_stdin()
    if not handle.done then
        local exit_grace_ticks = math.max(1, math.ceil(self.exit_grace_ms / 10))
        skynet.timeout(exit_grace_ticks, function()
            if not handle.done then
                handle:terminate()
            end
        end)
        handle:wait()
    end

    -- 9. 严格四态终止确认：
    --    • require_destroy_on_exit == true（工作台 implement）：即便正常退出也必须确认独占可写 Pod 销毁；
    --    • 其余路径：仅同时收到匹配 exec_nonce 结束帧与 KIND_EXIT(0) 判 confirmed_exited（0 次 K8s 查询）；
    --    • 其余异常情况走精确实例 release_and_confirm 确认销毁或报 unconfirmed。
    local termination_state
    local destroy_err = nil
    local need_destroy = (req.require_destroy_on_exit == true) or (not handle:is_confirmed_exited())
    if not need_destroy then
        termination_state = "confirmed_exited"
    elseif type(instance_meta) == "table"
        and type(instance_meta.pod_name) == "string" and instance_meta.pod_name ~= ""
        and type(instance_meta.pod_uid) == "string" and instance_meta.pod_uid ~= "" then
        termination_state, destroy_err = Runtime.release_and_confirm({
            template = template_name,
            lease_key = lease_key,
            pod_name = instance_meta.pod_name,
            pod_uid = instance_meta.pod_uid,
            display_name = self.binding.project_name or self.type,
        }, self.tools_config)
    else
        termination_state = "unconfirmed"
        destroy_err = "缺少精确 Pod 实例坐标，无法确认销毁"
    end

    if termination_state == "unconfirmed" then
        slot:mark_unconfirmed()
    else
        if type(slot.mark_stopped_clean) == "function" then slot:mark_stopped_clean() end
        slot:release_clean()
    end
    run:mark_terminated(termination_state)

    -- 10. 汇总结果、触发授权过期落库（零 Pod 启动）与用量记录。
    local outcome
    if not ok_drive then
        log.failure("agent.kernel." .. self.type, "drive_protocol", "protocol loop failed")
        outcome = {
            ok = false,
            error = Run.error("cli_failed", "外部内核协议执行异常"),
            error_kind = "cli_failed",
            dispatched_to_remote = true,
            termination_state = termination_state,
        }
    else
        outcome = type(drive_res) == "table" and drive_res or { ok = false, error_kind = "cli_failed" }
        outcome.dispatched_to_remote = true
        outcome.termination_state = termination_state
    end

    if outcome.usage then
        pcall(Usage.record, self.app.identity, llm_purpose, self.model_id ~= "" and self.model_id or self.type,
            outcome.usage)
    end

    if outcome.error_kind == "cli_auth_expired" then
        CliAuth.mark_expired(self.app, self.type, outcome.message)
    end

    if termination_state == "unconfirmed" then
        outcome.ok = false
        outcome.error_kind = "remote_stop_unconfirmed"
        outcome.error = Run.error("remote_stop_unconfirmed", destroy_err or "远端沙盒退出状态未确认")
        return outcome
    end

    if not outcome.ok and not outcome.error then
        local code = outcome.error_kind == "cancelled" and "llm_cancelled" or (outcome.error_kind or "cli_failed")
        outcome.error = Run.error(code, outcome.message or "外部内核执行失败")
    end
    return outcome
end

return ExternalBase
