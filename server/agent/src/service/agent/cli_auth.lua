local skynet = require("skynet")
local json = require("cjson")
local lfs = require("lfs")
local crypto = require("helper.crypto")
local filesystem = require("agent_filesystem")
local Workspace = require("agent.workspace")
local error_code = require("error_code")
local log = require("log")
local config = require("etc.cfg").agent

local function runtime_mod()
    return require("agent.tools.runtime")
end

local CliAuth = {}

CliAuth.KERNELS = { "agy", "codex" }

local VALID_KERNELS = {
    agy = true,
    codex = true,
}

local VALID_MODES = {
    agy = { oauth = true, adc = true },
    codex = { oauth = true, api_key = true },
}

local AGY_BIN = "/usr/local/bin/agy"
local CODEX_BIN = "/usr/local/bin/codex"
local DEFAULT_TURN_TIMEOUT_MS = 600000
local DEFAULT_AUTH_TIMEOUT_MS = 900000
local FLOW_START_WAIT_MS = 8000
local SUBMIT_CODE_WAIT_TICKS = 1200
local CANCEL_WAIT_TICKS = 500
local PROBE_TIMEOUT_MS = 30000
local MAX_API_KEY_BYTES = 512
local MAX_ADC_JSON_BYTES = 65536
local MAX_CALLBACK_CODE_BYTES = 4096

---@param kernel_type any
---@return boolean
function CliAuth.is_external_kernel(kernel_type)
    return type(kernel_type) == "string" and VALID_KERNELS[kernel_type] == true
end

local function cli_cfg()
    local c = config and config.cli or nil
    return {
        turn_timeout_ms = (c and c.turn_timeout_ms) or DEFAULT_TURN_TIMEOUT_MS,
        auth_timeout_ms = (c and c.auth_timeout_ms) or DEFAULT_AUTH_TIMEOUT_MS,
        agy_max_concurrent = (c and c.agy_max_concurrent) or 4,
        codex_oauth_max_concurrent = (c and c.codex_oauth_max_concurrent) or 1,
        codex_apikey_max_concurrent = (c and c.codex_apikey_max_concurrent) or 4,
    }
end

local function tools_cfg()
    return config and config.tools or {}
end

local function workspace_root()
    local tools = tools_cfg()
    return tools.workspace_root or "/work"
end

local function clone_models(models)
    local out = {}
    if type(models) ~= "table" then return out end
    for _, item in ipairs(models) do
        if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
            local efforts = {}
            if type(item.reasoning_efforts) == "table" then
                for _, eff in ipairs(item.reasoning_efforts) do
                    if type(eff) == "string" and eff ~= "" then
                        efforts[#efforts + 1] = eff
                    end
                end
            end
            out[#out + 1] = {
                id = item.id,
                name = type(item.name) == "string" and item.name ~= "" and item.name or item.id,
                reasoning_efforts = efforts,
                image_input = item.image_input == true,
                context_window = math.max(0, math.tointeger(item.context_window) or 0),
                fast_mode_supported = item.fast_mode_supported == true,
            }
        end
    end
    return out
end

local function clone_active_exec(raw)
    if type(raw) ~= "table" or type(raw.exec_id) ~= "string" or raw.exec_id == "" then
        return nil
    end
    local state = raw.state
    if state ~= "starting" and state ~= "running" and state ~= "unconfirmed" then
        return nil
    end
    return {
        exec_id = raw.exec_id,
        state = state,
        template_name = type(raw.template_name) == "string" and raw.template_name or "",
        lease_key = type(raw.lease_key) == "string" and raw.lease_key or "",
        lease_hash = type(raw.lease_hash) == "string" and raw.lease_hash or "",
        pod_name = type(raw.pod_name) == "string" and raw.pod_name ~= "" and raw.pod_name or nil,
        pod_uid = type(raw.pod_uid) == "string" and raw.pod_uid ~= "" and raw.pod_uid or nil,
        started_at = math.max(0, math.floor(tonumber(raw.started_at) or 0)),
    }
end

---@param kernel_type "agy"|"codex"
---@return table
function CliAuth.default_kernel_status(kernel_type)
    return {
        kernel_type = kernel_type,
        authorized = false,
        auth_mode = "",
        account_label = "",
        status = "unauthorized",
        message = "",
        updated_at = 0,
        models = {},
        default_model_id = "",
        quota_summary = "",
        active_exec = nil,
    }
end

---@return { agy: table, codex: table }
function CliAuth.default_status()
    return {
        agy = CliAuth.default_kernel_status("agy"),
        codex = CliAuth.default_kernel_status("codex"),
    }
end

---@return table
function CliAuth.new_runtime_state()
    return {
        codex_owner = nil,
        codex_waiters = {},
        agy_active = 0,
        agy_waiters = {},
        flows = {},
    }
end

local function ensure_state(app)
    if type(app.cli_auth_status) ~= "table" then
        app.cli_auth_status = CliAuth.default_status()
    else
        for _, k in ipairs(CliAuth.KERNELS) do
            if type(app.cli_auth_status[k]) ~= "table" then
                app.cli_auth_status[k] = CliAuth.default_kernel_status(k)
            end
        end
    end
    if type(app.cli_auth_state) ~= "table" then
        app.cli_auth_state = CliAuth.new_runtime_state()
    end
    return app.cli_auth_status, app.cli_auth_state
end

local function normalize_kernel_doc(kernel_type, raw)
    local entry = CliAuth.default_kernel_status(kernel_type)
    if type(raw) ~= "table" then return entry end
    entry.authorized = raw.authorized == true
    if type(raw.auth_mode) == "string" then entry.auth_mode = raw.auth_mode end
    if type(raw.account_label) == "string" then entry.account_label = raw.account_label end
    if type(raw.status) == "string" and raw.status ~= "" then entry.status = raw.status end
    if type(raw.message) == "string" then entry.message = raw.message end
    entry.updated_at = math.max(0, math.floor(tonumber(raw.updated_at) or 0))
    entry.models = clone_models(raw.models)
    if type(raw.default_model_id) == "string" then entry.default_model_id = raw.default_model_id end
    if type(raw.quota_summary) == "string" then entry.quota_summary = raw.quota_summary end
    if kernel_type == "codex" then
        entry.active_exec = clone_active_exec(raw.active_exec)
    end
    return entry
end

---从 MongoDB `settings` 文档恢复内存缓存（零沙盒调用）。
---@param app agent.App
---@param doc table?
function CliAuth.restore_from_doc(app, doc)
    local status = ensure_state(app)
    if type(doc) ~= "table" then return end
    for _, k in ipairs(CliAuth.KERNELS) do
        if type(doc[k]) == "table" then
            status[k] = normalize_kernel_doc(k, doc[k])
        end
    end
end

---从持久化层同步最新 `cli_auth_status`（特别用于核对 `codex.active_exec` 权威锁状态）。
---@param app agent.App
---@return table
local function sync_from_db(app)
    local status = ensure_state(app)
    local doc = require("agent.persistence").get_cli_auth_doc(app)
    if type(doc) == "table" then
        for _, k in ipairs(CliAuth.KERNELS) do
            status[k] = normalize_kernel_doc(k, doc[k])
        end
    else
        status.codex.active_exec = nil
    end
    return status
end

---@param app agent.App
---@param kernel_type "agy"|"codex"
---@return table
function CliAuth.view_kernel(app, kernel_type)
    local status, state = ensure_state(app)
    local entry = status[kernel_type] or CliAuth.default_kernel_status(kernel_type)
    local active_exec = kernel_type == "codex" and clone_active_exec(entry.active_exec) or nil
    local has_live_owner = kernel_type == "codex" and state.codex_owner ~= nil
    local has_pending_flow = state.flows[kernel_type] ~= nil
    local view_status = entry.status
    local view_message = entry.message or ""
    if kernel_type == "codex" and not has_live_owner and active_exec
        and (active_exec.state == "running" or active_exec.state == "unconfirmed") then
        view_status = "locked_unconfirmed"
        view_message = "检测到上次 Codex 执行异常中断且旧沙盒状态未确认，请先执行「重新检查并销毁旧沙盒」确认释放"
    elseif has_pending_flow then
        view_status = "pending_login"
    end
    local proto_exec = nil
    if active_exec then
        proto_exec = {
            exec_id = active_exec.exec_id,
            state = active_exec.state,
            template_name = active_exec.template_name or "",
            lease_key = active_exec.lease_key or "",
            pod_name = active_exec.pod_name or "",
            pod_uid = active_exec.pod_uid or "",
            started_at = active_exec.started_at or 0,
        }
    end
    return {
        kernel_type = kernel_type,
        authorized = entry.authorized == true,
        auth_mode = entry.auth_mode or "",
        account_label = entry.account_label or "",
        status = view_status or "unauthorized",
        message = view_message,
        updated_at = entry.updated_at or 0,
        models = clone_models(entry.models),
        default_model_id = entry.default_model_id or "",
        busy = has_live_owner,
        active_exec = proto_exec,
        quota_summary = entry.quota_summary or "",
    }
end

---返回全部外部内核的持久化授权视图（零沙盒调用）。
---@param app agent.App
---@return table
function CliAuth.status(app)
    local kernels = {}
    for _, k in ipairs(CliAuth.KERNELS) do
        kernels[#kernels + 1] = CliAuth.view_kernel(app, k)
    end
    return { ret = error_code.succ, kernels = kernels }
end

local function publish_update(app, kernel_type, flow_opts)
    local payload = {
        status = CliAuth.view_kernel(app, kernel_type),
        flow_id = flow_opts and flow_opts.flow_id or "",
        flow_state = flow_opts and flow_opts.flow_state or "",
        verification_url = flow_opts and flow_opts.verification_url or "",
        user_code = flow_opts and flow_opts.user_code or "",
        needs_callback_code = flow_opts and flow_opts.needs_callback_code == true or false,
        message = flow_opts and flow_opts.message or "",
    }
    if type(app.publish) == "function" then
        pcall(app.publish, app, "AgentCliAuthUpdatedNtf", payload)
    end
end

local function persist_kernel_status(app, kernel_type, fields)
    local status = ensure_state(app)
    local current = status[kernel_type] or CliAuth.default_kernel_status(kernel_type)
    local authorized = current.authorized == true
    if fields.authorized ~= nil then
        authorized = (fields.authorized == true)
    end
    local next_fields = {
        authorized = authorized,
        auth_mode = fields.auth_mode ~= nil and fields.auth_mode or current.auth_mode,
        account_label = fields.account_label ~= nil and fields.account_label or current.account_label,
        status = fields.status ~= nil and fields.status or current.status,
        message = fields.message ~= nil and fields.message or current.message,
        updated_at = fields.updated_at or (os.time() * 1000),
        models = fields.models ~= nil and clone_models(fields.models) or clone_models(current.models),
        default_model_id = fields.default_model_id ~= nil and fields.default_model_id or current.default_model_id,
        quota_summary = fields.quota_summary ~= nil and fields.quota_summary or current.quota_summary,
    }
    require("agent.persistence").save_cli_auth_kernel(app, kernel_type, next_fields)
    for k, v in pairs(next_fields) do
        current[k] = v
    end
    status[kernel_type] = current
    return current
end

---运行期捕获到 `cli_auth_expired` 时直接落库标未授权，绝不额外启动 `cli-auth` Pod。
---@param app agent.App
---@param kernel_type "agy"|"codex"
---@param message string?
function CliAuth.mark_expired(app, kernel_type, message)
    if not VALID_KERNELS[kernel_type] then return end
    local ok, err = pcall(persist_kernel_status, app, kernel_type, {
        authorized = false,
        status = "expired",
        message = (type(message) == "string" and message ~= "") and message or "授权已过期，请重新登录",
    })
    if not ok then
        log.failure("agent.cli_auth", "mark_expired kernel=" .. kernel_type, err)
        return
    end
    log.info("agent.cli_auth", "mark_expired", "user=%s kernel=%s", tostring(app.identity.user_id), kernel_type)
    publish_update(app, kernel_type, { message = "授权已过期，请重新登录" })
end

---判断指定外部内核是否支持指定模型（仅查落库清单，不启动沙盒）。
---@param app agent.App
---@param kernel_type "agy"|"codex"
---@param model_id string
---@return table?
function CliAuth.find_model(app, kernel_type, model_id)
    if not VALID_KERNELS[kernel_type] or type(model_id) ~= "string" or model_id == "" then
        return nil
    end
    local status = ensure_state(app)
    local entry = status[kernel_type]
    if type(entry) ~= "table" or type(entry.models) ~= "table" then
        return nil
    end
    for _, m in ipairs(entry.models) do
        if m.id == model_id then
            return m
        end
    end
    return nil
end

---返回指定外部内核默认模型 ID。
---@param app agent.App
---@param kernel_type "agy"|"codex"
---@return string
function CliAuth.default_model_id(app, kernel_type)
    if not VALID_KERNELS[kernel_type] then return "" end
    local status = ensure_state(app)
    local entry = status[kernel_type]
    if type(entry) ~= "table" then return "" end
    if type(entry.default_model_id) == "string" and entry.default_model_id ~= "" then
        return entry.default_model_id
    end
    local first = type(entry.models) == "table" and entry.models[1] or nil
    return first and first.id or ""
end

local function remove_waiter(list, entry)
    for i = #list, 1, -1 do
        if list[i] == entry then
            table.remove(list, i)
            return
        end
    end
end

local function wake_next_waiter(list)
    while #list > 0 do
        local entry = table.remove(list, 1)
        if not entry.cancelled and entry.co then
            entry.woken = true
            skynet.wakeup(entry.co)
            return true
        end
    end
    return false
end

local function wake_all_waiters(list)
    while #list > 0 do
        local entry = table.remove(list, 1)
        if not entry.cancelled and entry.co then
            entry.woken = true
            skynet.wakeup(entry.co)
        end
    end
end

local function wait_on_queue(list, run)
    if run and run.cancelled then
        return false
    end
    local co = coroutine.running()
    local entry = { co = co, cancelled = false, woken = false }
    list[#list + 1] = entry

    local cancel_id = nil
    local cancel_adapter = nil
    if run and type(run.executions) == "table" then
        cancel_id = "cli_slot_wait:" .. crypto.random_hex(8)
        cancel_adapter = {
            terminate = function(_, id)
                if id == cancel_id and not entry.cancelled then
                    entry.cancelled = true
                    remove_waiter(list, entry)
                    skynet.wakeup(co)
                end
            end,
        }
        run.executions[cancel_id] = cancel_adapter
    end

    while not entry.woken and not entry.cancelled and not (run and run.cancelled) do
        skynet.wait(co)
    end

    if cancel_id and run and type(run.executions) == "table" and run.executions[cancel_id] == cancel_adapter then
        run.executions[cancel_id] = nil
    end
    remove_waiter(list, entry)
    if entry.cancelled or (run and run.cancelled) then
        return false
    end
    return true
end

local SLOT_GUARD_MT = {
    __close = function(g)
        local s = g.slot
        if not s or g.transferred or s.released then return end
        g.slot = nil
        if s.dispatched_running then
            pcall(s.mark_unconfirmed, s)
        else
            pcall(s.release_clean, s)
        end
    end,
}

---为已获取的并发槽创建 `<close>` 异常守卫：
---派发前异常自动 `release_clean()`，派发后未确认异常自动 `mark_unconfirmed()`，异步交接支持 `guard:transfer()`。
---@param slot table?
---@return table
function CliAuth.guard_slot(slot)
    local g = setmetatable({ slot = slot, transferred = false }, SLOT_GUARD_MT)
    function g:transfer()
        self.transferred = true
        local s = self.slot
        self.slot = nil
        return s
    end

    return g
end

---获取 Codex 单并发互斥槽（区分内存活跃持有者排队等待、等待者取消零副作用、以及重启后遗留 `active_exec` 锁）。
---@param app agent.App
---@param opts { kind: "turn"|"auth"|"refresh"|"logout", blocking?: boolean, run?: agent.Run, exec_id?: string }
---@return table? slot, table? err_info
function CliAuth.acquire_codex_single_slot(app, opts)
    opts = opts or {}
    local blocking = opts.blocking == true
    local run = opts.run
    local kind = opts.kind or "turn"
    local status, state = ensure_state(app)
    local Store = require("agent.persistence")

    while true do
        if app.closed then
            return nil, {
                error_kind = "runtime_closed",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "应用服务已下线",
            }
        end
        if run and run.cancelled then
            return nil, {
                error_kind = "cancelled",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "任务已取消",
            }
        end

        -- 同步数据库权威状态以识别重启遗留或外部锁变化。
        local ok_sync, sync_err = pcall(sync_from_db, app)
        if not ok_sync then
            log.failure("agent.cli_auth", "sync_codex_lock user=" .. tostring(app.identity.user_id), sync_err)
            return nil, {
                error_kind = "db_unconfirmed",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "无法确认 Codex 并发锁状态，请重试",
            }
        end
        local db_exec = status.codex and status.codex.active_exec or nil
        local owner = state.codex_owner

        if owner ~= nil then
            -- 当前进程存在合法内存持有者：设置页立即报忙；聊天/编排正常排队等待。
            if not blocking then
                return nil, {
                    error_kind = "codex_busy",
                    dispatched_to_remote = false,
                    termination_state = "not_started",
                    message = "Codex 正在使用中，请等待当前任务完成后再试",
                }
            end
            local ok_wait = wait_on_queue(state.codex_waiters, run)
            if not ok_wait then
                -- 等待者主动取消：绝不修改或清除持有者的 `active_exec` 或 `codex_owner`！
                return nil, {
                    error_kind = "cancelled",
                    dispatched_to_remote = false,
                    termination_state = "not_started",
                    message = "任务已取消",
                }
            end
        elseif db_exec ~= nil then
            -- 内存无持有者但库中遗留 `active_exec`（进程崩溃或重启后场景）。
            if db_exec.state == "starting" then
                -- 两步屏障保证了 `starting` 状态下执行载荷从未发出，可按 exec_id 条件安全 `$unset` 清零。
                local ok_clr, cleared = pcall(Store.clear_codex_active_exec_if, app, db_exec.exec_id)
                if not ok_clr or not cleared then
                    return nil, {
                        error_kind = "codex_locked_unconfirmed",
                        dispatched_to_remote = false,
                        termination_state = "not_started",
                        active_exec = db_exec,
                        message = "清理残留启动锁未确认，请稍后重试",
                    }
                end
                status.codex.active_exec = nil
                log.info("agent.cli_auth", "clear_stale_starting", "user=%s exec_id=%s",
                    tostring(app.identity.user_id), db_exec.exec_id)
                publish_update(app, "codex")
            else
                -- `running` 或 `unconfirmed` 均按 fail-closed 阻断全部 Codex 入口，禁止无证据绕过。
                return nil, {
                    error_kind = "codex_locked_unconfirmed",
                    dispatched_to_remote = false,
                    termination_state = "not_started",
                    active_exec = db_exec,
                    message = "检测到上次 Codex 执行异常中断且旧沙盒状态未确认，请先在设置中执行「重新检查并销毁旧沙盒」",
                }
            end
        else
            -- 槽位空闲且库中无遗留锁：登记本协程为唯一持有者。
            local exec_id = (type(opts.exec_id) == "string" and opts.exec_id ~= "")
                and opts.exec_id or ("exec-" .. crypto.random_hex(12))
            local started_at = os.time() * 1000
            state.codex_owner = {
                exec_id = exec_id,
                kind = kind,
                started_at = started_at,
            }

            local slot = {
                kernel_type = "codex",
                mode = "single_wal",
                exec_id = exec_id,
                started_at = started_at,
                prewritten = false,
                dispatched_running = false,
                released = false,
                instance_meta = nil,
            }

            ---标记当前步骤的远端沙盒已确认退出或未启动，后续异常可安全走 `release_clean()`。
            function slot:mark_stopped_clean()
                self.dispatched_running = false
            end

            ---第 1 步：发握手前按条件预写 `state = "starting"`。
            function slot:prewrite_starting(meta)
                assert(not self.released, "Codex 槽位已释放")
                assert(type(meta) == "table" and type(meta.template_name) == "string"
                    and type(meta.lease_key) == "string", "缺少沙盒预写参数")
                local record = {
                    exec_id = self.exec_id,
                    state = "starting",
                    template_name = meta.template_name,
                    lease_key = meta.lease_key,
                    lease_hash = type(meta.lease_hash) == "string" and meta.lease_hash or "",
                    started_at = self.started_at,
                }
                local ok_set, acquired = pcall(Store.set_codex_active_exec_if_absent, app, record)
                if not ok_set or not acquired then
                    return false, "预写 Codex 执行锁失败或存在并发冲突"
                end
                self.prewritten = true
                status.codex.active_exec = clone_active_exec(record)
                return true
            end

            ---第 2 步：收到 `KIND_META = 5` 后按 `exec_id` 条件回写 `state = "running"` + 精确 Pod 坐标。
            function slot:mark_running(instance_meta)
                if self.released or not self.prewritten then
                    return false, "Codex 锁状态无效"
                end
                if type(instance_meta) ~= "table"
                    or type(instance_meta.pod_name) ~= "string" or instance_meta.pod_name == ""
                    or type(instance_meta.pod_uid) ~= "string" or instance_meta.pod_uid == "" then
                    return false, "缺少精确 Pod 坐标"
                end
                local fields = {
                    state = "running",
                    lease_hash = type(instance_meta.lease_hash) == "string" and instance_meta.lease_hash or "",
                    pod_name = instance_meta.pod_name,
                    pod_uid = instance_meta.pod_uid,
                }
                local ok_upd, updated = pcall(Store.update_codex_active_exec_if, app, self.exec_id, fields)
                if not ok_upd or not updated then
                    return false, "持久化 Pod 坐标未确认"
                end
                self.instance_meta = {
                    lease_hash = fields.lease_hash,
                    pod_name = fields.pod_name,
                    pod_uid = fields.pod_uid,
                }
                self.dispatched_running = true
                if status.codex.active_exec and status.codex.active_exec.exec_id == self.exec_id then
                    status.codex.active_exec.state = "running"
                    status.codex.active_exec.lease_hash = fields.lease_hash
                    status.codex.active_exec.pod_name = fields.pod_name
                    status.codex.active_exec.pod_uid = fields.pod_uid
                end
                return true
            end

            ---异常终止无法确认销毁：保留精确 `(pod_name, pod_uid)` 并将库锁升为 `unconfirmed`，唤醒等待者立即失败。
            function slot:mark_unconfirmed()
                if self.released then return end
                self.released = true
                if self.prewritten then
                    local ok_u, err_u = pcall(Store.update_codex_active_exec_if, app, self.exec_id, {
                        state = "unconfirmed",
                    })
                    if not ok_u then
                        log.failure("agent.cli_auth", "mark_unconfirmed exec_id=" .. self.exec_id, err_u)
                    end
                    if status.codex.active_exec and status.codex.active_exec.exec_id == self.exec_id then
                        status.codex.active_exec.state = "unconfirmed"
                    end
                end
                if state.codex_owner and state.codex_owner.exec_id == self.exec_id then
                    state.codex_owner = nil
                end
                publish_update(app, "codex")
                -- 唤醒所有等待者，让它们立即读到 `unconfirmed` 并 fail-closed 退出而不死等。
                wake_all_waiters(state.codex_waiters)
            end

            ---在同一槽位连续执行多步沙盒命令时，安全清零上一段 `exec_id` 并切换新 `exec_id`（持续持有内存槽，防止竞态插入）。
            function slot:next_step()
                assert(not self.released, "Codex 槽位已释放")
                if self.prewritten then
                    local ok_c, cleared = pcall(Store.clear_codex_active_exec_if, app, self.exec_id)
                    if not ok_c or not cleared then
                        return false, "清理上一步 Codex 锁记录未确认"
                    end
                    if status.codex.active_exec and status.codex.active_exec.exec_id == self.exec_id then
                        status.codex.active_exec = nil
                    end
                    self.prewritten = false
                end
                self.dispatched_running = false
                self.exec_id = "exec-" .. crypto.random_hex(12)
                self.started_at = os.time() * 1000
                self.instance_meta = nil
                if state.codex_owner then
                    state.codex_owner.exec_id = self.exec_id
                end
                return true
            end

            ---安全退出（`not_started` / `confirmed_exited` / `confirmed_destroyed`）：按 `exec_id` 条件 `$unset` 清零。
            function slot:release_clean()
                if self.released then return true end
                local clear_ok = true
                if self.prewritten then
                    local ok_c, cleared = pcall(Store.clear_codex_active_exec_if, app, self.exec_id)
                    if not ok_c or not cleared then
                        clear_ok = false
                        log.failure("agent.cli_auth", "clear_codex_active_exec exec_id=" .. self.exec_id,
                            tostring(cleared))
                    else
                        if status.codex.active_exec and status.codex.active_exec.exec_id == self.exec_id then
                            status.codex.active_exec = nil
                        end
                    end
                end
                self.released = true
                if state.codex_owner and state.codex_owner.exec_id == self.exec_id then
                    state.codex_owner = nil
                end
                if clear_ok then
                    wake_next_waiter(state.codex_waiters)
                else
                    publish_update(app, "codex")
                    wake_all_waiters(state.codex_waiters)
                end
                return clear_ok
            end

            return slot, nil
        end
    end
end

local function acquire_counted_slot(app, state_field_active, state_field_waiters, max_concurrent, kernel_type, opts)
    opts = opts or {}
    local blocking = opts.blocking ~= false
    local run = opts.run
    local _, state = ensure_state(app)
    local waiters = state[state_field_waiters]

    while true do
        if app.closed then
            return nil, {
                error_kind = "runtime_closed",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "应用服务已下线",
            }
        end
        if run and run.cancelled then
            return nil, {
                error_kind = "cancelled",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "任务已取消",
            }
        end
        if state[state_field_active] < max_concurrent then
            state[state_field_active] = state[state_field_active] + 1
            local exec_id = (type(opts.exec_id) == "string" and opts.exec_id ~= "")
                and opts.exec_id or ("exec-" .. crypto.random_hex(12))
            local slot = {
                kernel_type = kernel_type,
                mode = "counted",
                exec_id = exec_id,
                released = false,
            }
            function slot:prewrite_starting() return true end

            function slot:mark_running() return true end

            function slot:mark_unconfirmed()
                if self.released then return end
                self.released = true
                state[state_field_active] = math.max(0, state[state_field_active] - 1)
                wake_next_waiter(waiters)
            end

            function slot:release_clean()
                if self.released then return true end
                self.released = true
                state[state_field_active] = math.max(0, state[state_field_active] - 1)
                wake_next_waiter(waiters)
                return true
            end

            return slot, nil
        end
        if not blocking then
            return nil, {
                error_kind = "kernel_busy",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "当前内核并发已满，请稍后再试",
            }
        end
        local ok_wait = wait_on_queue(waiters, run)
        if not ok_wait then
            return nil, {
                error_kind = "cancelled",
                dispatched_to_remote = false,
                termination_state = "not_started",
                message = "任务已取消",
            }
        end
    end
end

---为外部内核执行轮次获取用户级并发槽：
---阶段 1 统一对 Codex（含 OAuth 与 API Key）走严格单并发 + `codex.active_exec` 预写锁，确保任意轮次与登录/刷新/登出完全互斥；
---Agy 走计数信号量。
---@param app agent.App
---@param kernel_type "agy"|"codex"
---@param opts { kind?: string, blocking?: boolean, run?: agent.Run, exec_id?: string }?
---@return table? slot, table? err_info
function CliAuth.acquire_kernel_slot(app, kernel_type, opts)
    assert(VALID_KERNELS[kernel_type], "不支持的外部内核类型")
    opts = opts or {}
    local cfg = cli_cfg()
    if kernel_type == "agy" then
        return acquire_counted_slot(app, "agy_active", "agy_waiters", cfg.agy_max_concurrent, "agy", opts)
    end
    return CliAuth.acquire_codex_single_slot(app, {
        kind = opts.kind or "turn",
        blocking = opts.blocking ~= false,
        run = opts.run,
        exec_id = opts.exec_id,
    })
end

---确定性「重新检查并销毁旧沙盒」恢复协议：严禁无退出证据的强制解锁！
---@param app agent.App
---@param args table?
---@return table
function CliAuth.recover_lock(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or "codex"
    if kernel_type ~= "codex" then
        return { ret = error_code.invalid_param, error = { message = "仅 Codex 内核支持异常沙盒锁恢复" } }
    end
    local status, state = ensure_state(app)
    if state.codex_owner ~= nil then
        return {
            ret = error_code.server_busy,
            error = { message = "Codex 当前正在运行中，请先停止当前任务后再检查" },
            state = "busy",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    local ok_sync, sync_err = pcall(sync_from_db, app)
    if not ok_sync then
        log.failure("agent.cli_auth", "recover_lock_sync user=" .. tostring(app.identity.user_id), sync_err)
        return {
            ret = error_code.call_fail,
            error = { message = "读取锁状态失败，请重试", retryable = true },
            state = "unconfirmed",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    local db_exec = status.codex and status.codex.active_exec or nil
    if not db_exec then
        return {
            ret = error_code.succ,
            state = "cleared",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    local Store = require("agent.persistence")
    if db_exec.state == "starting" then
        local ok_clr, cleared = pcall(Store.clear_codex_active_exec_if, app, db_exec.exec_id)
        if not ok_clr or not cleared then
            return {
                ret = error_code.call_fail,
                error = { message = "清理启动锁未确认，请重试", retryable = true },
                state = "unconfirmed",
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        status.codex.active_exec = nil
        publish_update(app, "codex")
        return {
            ret = error_code.succ,
            state = "cleared",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    -- `running` 或 `unconfirmed`：必须经精确实例 `release_and_confirm` 拿到 `confirmed_destroyed` 才允许清零！
    if not db_exec.pod_name or not db_exec.pod_uid or db_exec.template_name == "" or db_exec.lease_key == "" then
        pcall(Store.update_codex_active_exec_if, app, db_exec.exec_id, { state = "unconfirmed" })
        db_exec.state = "unconfirmed"
        publish_update(app, "codex")
        return {
            ret = error_code.call_fail,
            error = { message = "旧沙盒实例坐标不完整，无法确认已销毁，已保持锁定保护凭据安全" },
            state = "unconfirmed",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    local confirm_state = runtime_mod().release_and_confirm({
        template = db_exec.template_name,
        lease_key = db_exec.lease_key,
        pod_name = db_exec.pod_name,
        pod_uid = db_exec.pod_uid,
        display_name = "codex-recover",
    }, tools_cfg())
    if confirm_state ~= "confirmed_destroyed" then
        if db_exec.state ~= "unconfirmed" then
            pcall(Store.update_codex_active_exec_if, app, db_exec.exec_id, { state = "unconfirmed" })
            db_exec.state = "unconfirmed"
        end
        log.info("agent.cli_auth", "recover_lock_unconfirmed", "user=%s exec_id=%s",
            tostring(app.identity.user_id), db_exec.exec_id)
        publish_update(app, "codex")
        return {
            ret = error_code.call_fail,
            error = { message = "旧沙盒仍未确认销毁，已保持锁定保护凭据安全，请稍后重试", retryable = true },
            state = "unconfirmed",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    local ok_clr, cleared = pcall(Store.clear_codex_active_exec_if, app, db_exec.exec_id)
    if not ok_clr or not cleared then
        return {
            ret = error_code.call_fail,
            error = { message = "旧沙盒已销毁但清除锁记录未确认，请重试", retryable = true },
            state = "unconfirmed",
            status = CliAuth.view_kernel(app, "codex"),
        }
    end
    status.codex.active_exec = nil
    log.info("agent.cli_auth", "recover_lock_destroyed", "user=%s exec_id=%s",
        tostring(app.identity.user_id), db_exec.exec_id)
    publish_update(app, "codex", { message = "已确认旧沙盒彻底销毁并解除 Codex 锁定" })
    return {
        ret = error_code.succ,
        state = "confirmed_destroyed",
        status = CliAuth.view_kernel(app, "codex"),
    }
end

local function strip_ansi(text)
    if type(text) ~= "string" then return "" end
    return (text:gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""))
end

local OAUTH_ALLOWED_HOSTS = {
    agy = {
        ["accounts.google.com"] = true,
    },
    codex = {
        ["auth.openai.com"] = true,
        ["chatgpt.com"] = true,
    },
}

---从单条完整无头 OAuth 输出行中提取官方域名白名单 URL（保留百分号编码）与设备码；
---严禁任意 HTTPS 兜底，严禁暴露原始 stdout/stderr。
local function extract_oauth_hint(kernel_type, line)
    local clean = strip_ansi(line)
    local allowed = OAUTH_ALLOWED_HOSTS[kernel_type]
    local url = nil
    if allowed then
        for raw_candidate in clean:gmatch("https://[A-Za-z0-9._~:/?#%[%]@!$&'()*+,;=%%-]+") do
            local candidate = raw_candidate:gsub("[.,;:)>%]]+$", "")
            local host = candidate:match("^https://([^/:?#]+)")
            if host and allowed[host:lower()] then
                url = candidate
                break
            end
        end
    end
    local user_code = nil
    if kernel_type == "codex" then
        user_code = clean:match(
            "%f[%w]([A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]%-[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]?)%f[%W]")
    end
    return url, user_code
end

local function ensure_codex_file_store(cli_state_path)
    local cfg_path = cli_state_path .. "/config.toml"
    local existing = nil
    local f = io.open(cfg_path, "rb")
    if f then
        existing = f:read("*a")
        f:close()
    end
    if type(existing) == "string" and existing:find("cli_auth_credentials_store", 1, true) then
        return
    end
    local prefix = (type(existing) == "string" and #existing > 0) and (existing .. "\n") or ""
    filesystem.atomic_write(cfg_path, prefix .. 'cli_auth_credentials_store = "file"\n', false)
end

local function auth_lease_key(user_id, kernel_type)
    return "cli-auth:" .. tostring(user_id) .. ":" .. tostring(kernel_type)
end

local function auth_env(kernel_type, extra)
    local env = {
        "PATH=/usr/local/bin:/usr/bin:/bin",
        "HOME=/cli-state",
        "TMPDIR=/tmp",
        "LANG=C.UTF-8",
    }
    if kernel_type == "codex" then
        env[#env + 1] = "CODEX_HOME=/cli-state"
    end
    if type(extra) == "table" then
        for _, item in ipairs(extra) do
            env[#env + 1] = item
        end
    end
    return env
end

---根据 handle 退出状态执行确认或实例销毁确认；若 Codex 无法确认销毁则锁死槽位。
local function finalize_auth_handle(handle, slot, template_name, lease_key)
    if handle:is_confirmed_exited() then
        if slot and type(slot.mark_stopped_clean) == "function" then
            slot:mark_stopped_clean()
        end
        return "confirmed_exited", handle.cli_exit_code
    end
    local meta = handle.instance_meta
    if type(meta) == "table" and type(meta.pod_name) == "string" and meta.pod_name ~= ""
        and type(meta.pod_uid) == "string" and meta.pod_uid ~= "" then
        local state = runtime_mod().release_and_confirm({
            template = template_name,
            lease_key = lease_key,
            pod_name = meta.pod_name,
            pod_uid = meta.pod_uid,
            display_name = "cli-auth",
        }, tools_cfg())
        if state == "confirmed_destroyed" then
            if slot and type(slot.mark_stopped_clean) == "function" then
                slot:mark_stopped_clean()
            end
            return "confirmed_destroyed", handle.cli_exit_code
        end
    end
    if slot and slot.mode == "single_wal" then
        slot:mark_unconfirmed()
    end
    return "unconfirmed", handle.cli_exit_code
end

---在 `cli-auth` 沙盒中运行一次性受控命令（支持 Codex 两步屏障，始终开启 `suppress_raw_stderr_log = true`）。
local function run_auth_command(app, kernel_type, slot, opts)
    local user_id = app.identity.user_id
    local cli_dir = Workspace.ensure_cli_state(workspace_root(), user_id, kernel_type)
    if kernel_type == "codex" then
        ensure_codex_file_store(cli_dir.path)
    end
    local template_name = "cli-auth"
    local lease_key = auth_lease_key(user_id, kernel_type)

    if slot and slot.mode == "single_wal" and not slot.prewritten then
        local ok_pre, pre_err = slot:prewrite_starting({
            template_name = template_name,
            lease_key = lease_key,
        })
        if not ok_pre then
            return {
                ok = false,
                termination_state = "not_started",
                error_kind = "db_unconfirmed",
                message = pre_err or "预写 Codex 执行锁失败",
            }
        end
    end

    local stdout_chunks = {}
    local handle, open_err = runtime_mod().open_stream(tools_cfg(), {
        template = template_name,
        channel = "auth",
        lease_key = lease_key,
        mount_subpaths = { ["cli-state"] = cli_dir.subpath },
        display_name = "cli-auth:" .. kernel_type,
        timeout_ms = opts.timeout_ms or PROBE_TIMEOUT_MS,
        suppress_raw_stderr_log = true,
        two_step_barrier = true,
        on_instance_meta = function(meta)
            if slot and slot.mode == "single_wal" then
                return slot:mark_running(meta)
            end
            return true
        end,
        on_stdout = function(chunk)
            if opts.on_stdout then
                opts.on_stdout(chunk, handle)
            end
            if opts.capture_stdout ~= false then
                stdout_chunks[#stdout_chunks + 1] = chunk
            end
        end,
        on_stderr = function(chunk)
            -- 严禁在此记录日志！仅在需要解析 OAuth URL/设备码时做白名单提取。
            if opts.on_stderr then
                opts.on_stderr(chunk)
            end
        end,
        task = {
            kind = "cli_auth",
            argv = opts.argv,
            cwd = "/cli-state",
            env = opts.env or auth_env(kernel_type),
            initial_stdin = opts.initial_stdin,
            close_stdin_immediately = opts.close_stdin_immediately == true,
            timeout_ms = opts.timeout_ms or PROBE_TIMEOUT_MS,
        },
    })

    if not handle then
        if slot and type(slot.mark_stopped_clean) == "function" then
            slot:mark_stopped_clean()
        end
        return {
            ok = false,
            termination_state = (open_err and open_err.termination_state) or "not_started",
            error_kind = (open_err and open_err.error_kind) or "runtime_unavailable",
            message = (open_err and open_err.capacity_full)
                and "沙盒容量已满，请稍后再试" or "无法启动 CLI 授权沙盒，请稍后重试",
        }
    end

    if opts.on_started then
        pcall(opts.on_started, handle)
    end
    handle:wait()
    local term_state, cli_exit_code = finalize_auth_handle(handle, slot, template_name, lease_key)
    return {
        ok = (term_state == "confirmed_exited" and cli_exit_code == 0),
        termination_state = term_state,
        cli_exit_code = cli_exit_code,
        stdout = table.concat(stdout_chunks),
    }
end

local AGY_EFFORT_ORDER = { "low", "medium", "high", "xhigh" }
local AGY_EFFORT_RANK = { low = 1, medium = 2, high = 3, xhigh = 4 }
local EXTERNAL_EFFORT_ORDER = {
    "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent",
}
local EXTERNAL_EFFORT_RANK = {}
for idx, eff in ipairs(EXTERNAL_EFFORT_ORDER) do
    EXTERNAL_EFFORT_RANK[eff] = idx
end

---@param effort any
---@return boolean
function CliAuth.is_valid_external_effort(effort)
    return type(effort) == "string" and #effort > 0 and #effort <= 32 and effort:match("^[a-z0-9_%-]+$") ~= nil
end

---为外部内核模型解析最终生效的思考深度：
---• 显式指定了合法且被支持的档位则原样返回；
---• 切换模型导致原档位不被支持时，按档位距离自动对齐到最接近的受支持档位；
---• 目标模型无思考深度档位时返回空串。
---@param model_entry table?
---@param preferred string?
---@return string
function CliAuth.resolve_external_effort(model_entry, preferred)
    local supported = type(model_entry) == "table" and type(model_entry.reasoning_efforts) == "table"
        and model_entry.reasoning_efforts or nil
    if not supported or #supported == 0 then
        return ""
    end
    local pref = type(preferred) == "string" and preferred or ""
    if pref ~= "" then
        for _, item in ipairs(supported) do
            if item == pref then return pref end
        end
    end
    local target_rank = EXTERNAL_EFFORT_RANK[pref] or EXTERNAL_EFFORT_RANK.medium
    local best = supported[1]
    local best_dist = math.abs((EXTERNAL_EFFORT_RANK[best] or target_rank) - target_rank)
    for i = 2, #supported do
        local cand = supported[i]
        local dist = math.abs((EXTERNAL_EFFORT_RANK[cand] or target_rank) - target_rank)
        if dist < best_dist then
            best = cand
            best_dist = dist
        end
    end
    return best
end

local function strip_agy_effort_display(name)
    if type(name) ~= "string" then return "" end
    local stripped = name:gsub("%s*%([Xx][Hh]igh%)%s*$", "")
        :gsub("%s*%([Mm]edium%)%s*$", "")
        :gsub("%s*%([Hh]igh%)%s*$", "")
        :gsub("%s*%([Ll]ow%)%s*$", "")
    return stripped:match("^%s*(.-)%s*$") or ""
end

---解析 `agy models` 输出（支持 JSON 与文本列表两种形态），按基础模型归并 `(Low/Medium/High/XHigh)` 变体，
---精确还原每个模型实际支持的 `thought_level` 档位（与 `agy acp` 的 `configOptions` 一一对应）。
local function parse_agy_models(stdout)
    local out = {}
    if type(stdout) ~= "string" or stdout == "" then return out end
    local ok_j, decoded = pcall(json.decode, stdout)
    if ok_j and type(decoded) == "table" then
        local list = type(decoded.models) == "table" and decoded.models or decoded
        for _, item in ipairs(list) do
            if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
                out[#out + 1] = {
                    id = item.id,
                    name = type(item.name) == "string" and item.name ~= "" and item.name or item.id,
                    reasoning_efforts = type(item.reasoning_efforts) == "table" and item.reasoning_efforts or {},
                    image_input = item.image_input ~= false,
                    context_window = math.max(0, math.tointeger(item.context_window) or 0),
                    fast_mode_supported = item.fast_mode_supported == true,
                }
            elseif type(item) == "string" and item ~= "" then
                out[#out + 1] = {
                    id = item,
                    name = item,
                    reasoning_efforts = {},
                    image_input = true,
                    context_window = 0,
                    fast_mode_supported = false,
                }
            end
        end
        return out
    end
    local by_base = {}
    local order = {}
    for line in strip_ansi(stdout):gmatch("[^\r\n]+") do
        local trimmed = line:match("^%s*(.-)%s*$") or ""
        if trimmed ~= "" and not trimmed:match("^[-=]+$") and not trimmed:lower():match("^model")
            and not trimmed:lower():match("^available") then
            local raw_id, rest = trimmed:match("^([A-Za-z0-9._/%-]+)%s*(.*)$")
            if raw_id and raw_id:find("[%a]") then
                local raw_name = rest and rest:match("^%s*(.-)%s*$") or ""
                if raw_name == "" or raw_name:sub(1, 1) == "(" then raw_name = raw_id end
                local base_id, suffix = raw_id:match("^(.-)%-([a-z]+)$")
                if not base_id or base_id == "" or not AGY_EFFORT_RANK[suffix] then
                    base_id = raw_id
                    suffix = nil
                end
                local entry = by_base[base_id]
                if not entry then
                    local display_name = suffix and strip_agy_effort_display(raw_name) or raw_name
                    if display_name == "" then display_name = base_id end
                    entry = {
                        id = base_id,
                        name = display_name,
                        effort_set = {},
                        image_input = true,
                        context_window = 0,
                        fast_mode_supported = false,
                    }
                    by_base[base_id] = entry
                    order[#order + 1] = entry
                end
                if suffix then
                    entry.effort_set[suffix] = true
                end
            end
        end
    end
    for _, entry in ipairs(order) do
        local efforts = {}
        for _, eff in ipairs(AGY_EFFORT_ORDER) do
            if entry.effort_set[eff] then
                efforts[#efforts + 1] = eff
            end
        end
        out[#out + 1] = {
            id = entry.id,
            name = entry.name,
            reasoning_efforts = efforts,
            image_input = entry.image_input,
            context_window = entry.context_window,
            fast_mode_supported = false,
        }
    end
    return out
end

local function parse_agy_usage(stdout)
    if type(stdout) ~= "string" or stdout == "" then return "" end
    local ok_j, decoded = pcall(json.decode, stdout)
    if not ok_j or type(decoded) ~= "table" then return "" end
    local parts = {}
    local buckets = type(decoded.buckets) == "table" and decoded.buckets or decoded
    for key, val in pairs(buckets) do
        if type(key) == "string" and type(val) == "table" then
            local rem = val.remainingPercent or val.remaining_percent or val.remaining
            if type(rem) == "number" then
                parts[#parts + 1] = string.format("%s: %.0f%%", key, rem)
            end
        end
    end
    table.sort(parts)
    return table.concat(parts, " · ")
end

local function parse_codex_models(result)
    local out = {}
    local default_id = ""
    if type(result) ~= "table" then return out, default_id end
    local list = type(result.data) == "table" and result.data
        or (type(result.models) == "table" and result.models or {})
    for _, item in ipairs(list) do
        if type(item) == "table" and item.hidden ~= true then
            local id = item.id or item.model
            if type(id) == "string" and id ~= "" then
                local efforts = {}
                local seen_eff = {}
                local raw_eff = item.supportedReasoningEfforts or item.reasoningEfforts
                if type(raw_eff) == "table" then
                    for _, e in ipairs(raw_eff) do
                        local val = nil
                        if type(e) == "string" and e ~= "" then
                            val = e
                        elseif type(e) == "table" and type(e.reasoningEffort) == "string" and e.reasoningEffort ~= "" then
                            val = e.reasoningEffort
                        end
                        if val and not seen_eff[val] then
                            seen_eff[val] = true
                            efforts[#efforts + 1] = val
                        end
                    end
                end
                local image_input = false
                if type(item.inputModalities) == "table" then
                    for _, m in ipairs(item.inputModalities) do
                        if m == "image" then
                            image_input = true
                            break
                        end
                    end
                elseif item.imageInput == true or item.image_input == true then
                    image_input = true
                end
                local fast_supported = false
                if type(item.serviceTiers) == "table" then
                    for _, tier in ipairs(item.serviceTiers) do
                        if type(tier) == "table" and (tier.id == "priority" or tier.id == "fast") then
                            fast_supported = true
                            break
                        end
                    end
                end
                if not fast_supported and type(item.additionalSpeedTiers) == "table" then
                    for _, tier in ipairs(item.additionalSpeedTiers) do
                        if tier == "fast" or tier == "priority" then
                            fast_supported = true
                            break
                        end
                    end
                end
                out[#out + 1] = {
                    id = id,
                    name = (type(item.displayName) == "string" and item.displayName ~= "" and item.displayName)
                        or (type(item.name) == "string" and item.name ~= "" and item.name)
                        or id,
                    reasoning_efforts = efforts,
                    image_input = image_input,
                    context_window = math.max(0, math.tointeger(item.contextWindow or item.context_window) or 0),
                    fast_mode_supported = fast_supported,
                }
                if item.isDefault == true and default_id == "" then
                    default_id = id
                end
            end
        end
    end
    if default_id == "" and out[1] then
        default_id = out[1].id
    end
    return out, default_id
end

local function parse_codex_quota(result)
    if type(result) ~= "table" then return "" end
    local rl = type(result.rateLimits) == "table" and result.rateLimits or result
    local parts = {}
    if type(rl.planType) == "string" and rl.planType ~= "" then
        parts[#parts + 1] = rl.planType
    end
    if type(rl.primary) == "table" and type(rl.primary.usedPercent) == "number" then
        parts[#parts + 1] = string.format("5h 已用 %.0f%%", rl.primary.usedPercent)
    end
    if type(rl.secondary) == "table" and type(rl.secondary.usedPercent) == "number" then
        parts[#parts + 1] = string.format("7d 已用 %.0f%%", rl.secondary.usedPercent)
    end
    return table.concat(parts, " · ")
end

---经 `codex app-server --listen stdio://` 一次会话探测账号状态、模型清单与配额（不泄密、不刷日志）。
local function probe_codex_in_slot(app, slot)
    local buf = ""
    local account_res = nil
    local models_res = nil
    local quota_res = nil
    local init_done = false
    local init_failed = false
    local sent_account_read = false
    local pending_account_read = false
    local sent_followups = false
    local pending_followups = false
    local closed_stdin = false
    local active_handle = nil

    local function json_present(v)
        return v ~= nil and v ~= json.null
    end

    local function flush_after_init(h)
        if not h or not pending_account_read or sent_account_read then return end
        sent_account_read = true
        pending_account_read = false
        h:write_stdin(
            json.encode({ jsonrpc = "2.0", method = "initialized" }) .. "\n"
            .. json.encode({ jsonrpc = "2.0", id = 2, method = "account/read", params = {} }) .. "\n"
        )
    end

    local function flush_followups(h)
        if not h or not pending_followups or sent_followups then return end
        sent_followups = true
        pending_followups = false
        h:write_stdin(
            json.encode({ jsonrpc = "2.0", id = 3, method = "model/list", params = {} }) .. "\n"
            .. json.encode({ jsonrpc = "2.0", id = 4, method = "account/rateLimits/read", params = {} })
            .. "\n"
        )
    end

    local function maybe_close(h)
        if not h or closed_stdin then return end
        if init_failed or (account_res ~= nil and ((not sent_followups and not pending_followups)
                or (models_res ~= nil and quota_res ~= nil))) then
            closed_stdin = true
            h:close_stdin()
        end
    end

    local function on_line(line)
        local ok_d, msg = pcall(json.decode, line)
        if not ok_d or type(msg) ~= "table" then return end
        local id = msg.id
        if id == 1 and not init_done then
            init_done = true
            if json_present(msg.error) then
                init_failed = true
                maybe_close(active_handle)
                return
            end
            pending_account_read = true
            flush_after_init(active_handle)
        elseif id == 2 then
            if json_present(msg.error) then
                init_failed = true
                maybe_close(active_handle)
                return
            end
            account_res = type(msg.result) == "table" and msg.result or {}
            local acct = type(account_res) == "table" and account_res.account or nil
            if type(acct) == "table" and next(acct) ~= nil then
                pending_followups = true
                flush_followups(active_handle)
            else
                maybe_close(active_handle)
            end
        elseif id == 3 then
            models_res = type(msg.result) == "table" and msg.result or {}
            maybe_close(active_handle)
        elseif id == 4 then
            quota_res = type(msg.result) == "table" and msg.result or {}
            maybe_close(active_handle)
        end
    end

    local init_payload = json.encode({
        jsonrpc = "2.0",
        id = 1,
        method = "initialize",
        params = { clientInfo = { name = "skynet-agent", version = "1.0.0" } },
    }) .. "\n"

    local res = run_auth_command(app, "codex", slot, {
        argv = {
            CODEX_BIN,
            "-c", 'cli_auth_credentials_store="file"',
            "-c", 'approval_policy="never"',
            "-c", 'history.persistence="none"',
            "app-server", "--listen", "stdio://",
        },
        initial_stdin = init_payload,
        close_stdin_immediately = false,
        capture_stdout = false,
        timeout_ms = PROBE_TIMEOUT_MS,
        on_started = function(h)
            active_handle = h
            flush_after_init(h)
            flush_followups(h)
            maybe_close(h)
        end,
        on_stdout = function(chunk, h)
            active_handle = active_handle or h
            buf = buf .. chunk
            while true do
                local nl = buf:find("\n", 1, true)
                if not nl then break end
                local line = buf:sub(1, nl - 1)
                buf = buf:sub(nl + 1)
                if line:match("%S") then on_line(line) end
            end
        end,
    })

    if res.termination_state == "unconfirmed" then
        return nil, "unconfirmed", "Codex 探测沙盒退出状态未确认，已保持锁定"
    end
    if not account_res then
        return nil, "probe_failed", "无法读取 Codex 授权状态，请稍后重试"
    end
    local acct = type(account_res) == "table" and account_res.account or nil
    if type(acct) ~= "table" or next(acct) == nil then
        return {
            authorized = false,
            auth_mode = "",
            account_label = "",
            status = "unauthorized",
            message = "",
            models = {},
            default_model_id = "",
            quota_summary = "",
        }, nil, nil
    end
    local acct_type = type(acct.type) == "string" and acct.type or ""
    local auth_mode = acct_type == "apiKey" and "api_key" or "oauth"
    local account_label = auth_mode == "api_key" and "OpenAI API Key" or "ChatGPT"
    local models, parsed_default = parse_codex_models(models_res)
    local default_model = (parsed_default ~= "" and parsed_default) or (models[1] and models[1].id) or ""
    local quota_summary = parse_codex_quota(quota_res)
    return {
        authorized = true,
        auth_mode = auth_mode,
        account_label = account_label,
        status = "authorized",
        message = "",
        models = models,
        default_model_id = default_model,
        quota_summary = quota_summary,
    }, nil, nil
end

---探测 Agy 授权、模型与配额状态（支持 OAuth 与 ADC 模式，可指定临时 ADC 路径用于原子替换前校验）。
local function probe_agy(app, auth_mode_hint, adc_container_path)
    local user_id = app.identity.user_id
    local cli_dir = Workspace.ensure_cli_state(workspace_root(), user_id, "agy")
    local adc_file = cli_dir.path .. "/adc.json"
    local use_adc = auth_mode_hint == "adc"
        or (auth_mode_hint == nil and lfs.attributes(adc_file, "mode") == "file"
            and app.cli_auth_status and app.cli_auth_status.agy and app.cli_auth_status.agy.auth_mode == "adc")
    local target_adc_path = (type(adc_container_path) == "string" and adc_container_path ~= "")
        and adc_container_path or "/cli-state/adc.json"
    local extra_env = use_adc and {
        "AGY_ADC_AUTH=1",
        "GOOGLE_APPLICATION_CREDENTIALS=" .. target_adc_path,
    } or nil

    if not use_adc then
        local status_res = run_auth_command(app, "agy", nil, {
            argv = { AGY_BIN, "login", "--status" },
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if status_res.termination_state == "not_started" or status_res.termination_state == "unconfirmed" then
            return nil, status_res.error_kind or "runtime_unavailable", status_res.message
        end
        if not status_res.ok then
            return {
                authorized = false,
                auth_mode = "",
                account_label = "",
                status = "unauthorized",
                message = "",
                models = {},
                default_model_id = "",
                quota_summary = "",
            }, nil, nil
        end
    end

    -- 并发执行 `agy models` 与 `agy usage --json`（此时 `cli-auth` Pod 已预热），避免三次串行探测逼近网关 15s RPC 超时。
    local models_res = nil
    local usage_res = nil
    local models_done = false
    local usage_done = false
    local caller_co = coroutine.running()
    local models_err = nil
    local function maybe_wake()
        if models_done and usage_done and caller_co then
            local co = caller_co
            caller_co = nil
            skynet.wakeup(co)
        end
    end
    skynet.fork(function()
        local ok_call, res = pcall(run_auth_command, app, "agy", nil, {
            argv = { AGY_BIN, "models" },
            env = auth_env("agy", extra_env),
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if ok_call then
            models_res = res
        else
            models_err = res
        end
        models_done = true
        maybe_wake()
    end)
    skynet.fork(function()
        local ok_call, res = pcall(run_auth_command, app, "agy", nil, {
            argv = { AGY_BIN, "usage", "--json" },
            env = auth_env("agy", extra_env),
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if ok_call then
            usage_res = res
        end
        usage_done = true
        maybe_wake()
    end)
    while not (models_done and usage_done) do
        skynet.wait(caller_co)
    end
    if models_err ~= nil then error(models_err) end
    if models_res.termination_state == "not_started" or models_res.termination_state == "unconfirmed" then
        return nil, models_res.error_kind or "runtime_unavailable", models_res.message
    end
    if not models_res.ok then
        if use_adc then
            return nil, "adc_invalid", "GCP ADC 凭据验证失败，请检查凭据文件内容与权限"
        end
        return {
            authorized = false,
            auth_mode = "",
            account_label = "",
            status = "unauthorized",
            message = "无法读取 Agy 模型列表，请重新登录",
            models = {},
            default_model_id = "",
            quota_summary = "",
        }, nil, nil
    end

    local models = parse_agy_models(models_res.stdout)
    local quota_summary = (usage_res and usage_res.ok) and parse_agy_usage(usage_res.stdout) or ""
    return {
        authorized = true,
        auth_mode = use_adc and "adc" or "oauth",
        account_label = use_adc and "GCP ADC" or "Google OAuth",
        status = "authorized",
        message = "",
        models = models,
        default_model_id = models[1] and models[1].id or "",
        quota_summary = quota_summary,
    }, nil, nil
end

local function close_flow_handle(flow)
    if not flow then return end
    flow.cancelled = true
    if flow.handle and not flow.handle.done then
        flow.handle:close_stdin()
        flow.handle:terminate()
    end
end

local function remove_waiter(list, co)
    for i = #list, 1, -1 do
        if list[i] == co then
            table.remove(list, i)
            return
        end
    end
end

local function wait_for_flow_done(flow, timeout_ticks)
    if flow.done then return true end
    local co = coroutine.running()
    flow.done_waiters[#flow.done_waiters + 1] = co
    local timed_out = false
    local waiting = true
    skynet.timeout(timeout_ticks, function()
        if waiting and not flow.done then
            timed_out = true
            skynet.wakeup(co)
        end
    end)
    while not flow.done and not timed_out do
        skynet.wait(co)
    end
    waiting = false
    remove_waiter(flow.done_waiters, co)
    return flow.done == true
end

---发起外部 CLI 授权（`agy` 支持 `oauth`/`adc`，`codex` 支持 `oauth`/`api_key`）。
---@param app agent.App
---@param args table?
---@return table
function CliAuth.start(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or ""
    local auth_mode = type(args) == "table" and args.auth_mode or ""
    if not VALID_KERNELS[kernel_type] then
        return { ret = error_code.invalid_param, error = { message = "不支持的外部内核类型" } }
    end
    if not VALID_MODES[kernel_type][auth_mode] then
        return { ret = error_code.invalid_param, error = { message = "该内核不支持所选授权方式" } }
    end

    local _, state = ensure_state(app)

    -- 1. Codex API Key（同步完成，严禁日志/历史/DB 记录明文 Key）
    if kernel_type == "codex" and auth_mode == "api_key" then
        local api_key = type(args.api_key) == "string" and (args.api_key:match("^%s*(.-)%s*$") or "") or ""
        if api_key == "" or #api_key > MAX_API_KEY_BYTES or api_key:find("[%c]") then
            return { ret = error_code.invalid_param, error = { message = "请输入有效的 OpenAI API Key" } }
        end
        local slot, slot_err = CliAuth.acquire_codex_single_slot(app, { kind = "auth", blocking = false })
        if not slot then
            return {
                ret = slot_err.error_kind == "codex_busy" and error_code.server_busy or error_code.fail,
                error = { message = slot_err.message },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local _slot_guard <close> = CliAuth.guard_slot(slot)
        local _ = _slot_guard
        local login_res = run_auth_command(app, "codex", slot, {
            argv = { CODEX_BIN, "-c", 'cli_auth_credentials_store="file"', "login", "--with-api-key" },
            initial_stdin = api_key .. "\n",
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if login_res.termination_state == "unconfirmed" then
            return {
                ret = error_code.call_fail,
                error = { message = "授权沙盒退出未确认，已保持锁定保护凭据安全" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        if not login_res.ok then
            slot:release_clean()
            return {
                ret = error_code.fail,
                error = { message = "API Key 授权未成功，请检查密钥是否正确" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local ok_step, step_err = slot:next_step()
        if not ok_step then
            slot:release_clean()
            return {
                ret = error_code.call_fail,
                error = { message = step_err or "探测模型列表失败" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local probed, probe_err_kind, probe_msg = probe_codex_in_slot(app, slot)
        if probe_err_kind == "unconfirmed" then
            return {
                ret = error_code.call_fail,
                error = { message = probe_msg },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        slot:release_clean()
        if not probed or not probed.authorized then
            pcall(persist_kernel_status, app, "codex", {
                authorized = false,
                status = "unauthorized",
                message = "API Key 未通过校验，请确认密钥有效",
            })
            publish_update(app, "codex")
            return {
                ret = error_code.fail,
                error = { message = "API Key 未通过校验，请确认密钥有效" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local ok_save, save_err = pcall(persist_kernel_status, app, "codex", probed)
        if not ok_save then
            log.failure("agent.cli_auth", "apikey_persist_failed user=" .. tostring(app.identity.user_id), save_err)
            return {
                ret = error_code.call_fail,
                error = { message = "API Key 已校验通过，但状态写入数据库未确认，请点击刷新重试", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        log.info("agent.cli_auth", "login_ok", "user=%s kernel=codex mode=api_key models=%d",
            tostring(app.identity.user_id), #probed.models)
        publish_update(app, "codex", { flow_state = "completed", message = "Codex API Key 已连接" })
        return { ret = error_code.succ, status = CliAuth.view_kernel(app, "codex") }
    end

    -- 2. Agy GCP ADC（先写临时文件验证，仅确认通过后再原子替换 adc.json，失败绝不破坏已有凭据）
    if kernel_type == "agy" and auth_mode == "adc" then
        local adc_json = type(args.adc_json) == "string" and args.adc_json or ""
        if adc_json == "" or #adc_json > MAX_ADC_JSON_BYTES then
            return { ret = error_code.invalid_param, error = { message = "请提供有效的 GCP ADC 凭据 JSON" } }
        end
        local ok_dec, decoded = pcall(json.decode, adc_json)
        if not ok_dec or type(decoded) ~= "table" or type(decoded.type) ~= "string" or decoded.type == "" then
            return { ret = error_code.invalid_param, error = { message = "GCP ADC 凭据格式无效（需合法 JSON 且含 type 字段）" } }
        end
        local cli_dir = Workspace.ensure_cli_state(workspace_root(), app.identity.user_id, "agy")
        local adc_path = cli_dir.path .. "/adc.json"
        local pending_name = "adc.json.pending." .. crypto.random_hex(8)
        local pending_path = cli_dir.path .. "/" .. pending_name
        filesystem.atomic_write(pending_path, adc_json, false)
        local probed, err_kind, err_msg = probe_agy(app, "adc", "/cli-state/" .. pending_name)
        if not probed or not probed.authorized then
            pcall(os.remove, pending_path)
            local ret_code = err_kind == "sandbox_capacity_full" and error_code.server_busy
                or (err_kind == "runtime_unavailable" and error_code.call_fail or error_code.fail)
            return {
                ret = ret_code,
                error = { message = err_msg or "GCP ADC 凭据验证失败" },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
        local ok_ren = os.rename(pending_path, adc_path)
        if not ok_ren then
            pcall(os.remove, pending_path)
            return {
                ret = error_code.call_fail,
                error = { message = "保存 GCP ADC 凭据失败，请重试" },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
        local ok_save, save_err = pcall(persist_kernel_status, app, "agy", probed)
        if not ok_save then
            log.failure("agent.cli_auth", "adc_persist_failed user=" .. tostring(app.identity.user_id), save_err)
            return {
                ret = error_code.call_fail,
                error = { message = "ADC 凭据已校验保存，但状态写入数据库未确认，请点击刷新重试", retryable = true },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
        log.info("agent.cli_auth", "login_ok", "user=%s kernel=agy mode=adc models=%d",
            tostring(app.identity.user_id), #probed.models)
        publish_update(app, "agy", { flow_state = "completed", message = "Agy ADC 凭据已连接" })
        return { ret = error_code.succ, status = CliAuth.view_kernel(app, "agy") }
    end

    -- 3. 交互式无头 OAuth（agy `--no-browser` / codex `--device-auth`）
    if state.flows[kernel_type] then
        return {
            ret = error_code.server_busy,
            error = { message = "当前已有进行中的登录流程，请完成或先取消后再重新发起" },
            status = CliAuth.view_kernel(app, kernel_type),
        }
    end

    local slot = nil
    if kernel_type == "codex" then
        local slot_err
        slot, slot_err = CliAuth.acquire_codex_single_slot(app, { kind = "auth", blocking = false })
        if not slot then
            return {
                ret = slot_err.error_kind == "codex_busy" and error_code.server_busy or error_code.fail,
                error = { message = slot_err.message },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
    end
    local slot_guard <close> = CliAuth.guard_slot(slot)

    local user_id = app.identity.user_id
    local cli_dir = Workspace.ensure_cli_state(workspace_root(), user_id, kernel_type)
    if kernel_type == "codex" then
        ensure_codex_file_store(cli_dir.path)
    end
    local template_name = "cli-auth"
    local lease_key = auth_lease_key(user_id, kernel_type)
    if slot and slot.mode == "single_wal" then
        local ok_pre, pre_err = slot:prewrite_starting({
            template_name = template_name,
            lease_key = lease_key,
        })
        if not ok_pre then
            slot:release_clean()
            return {
                ret = error_code.call_fail,
                error = { message = pre_err or "预写 Codex 执行锁失败" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
    end

    local flow_id = "auth-" .. crypto.random_hex(12)
    local flow = {
        flow_id = flow_id,
        kernel_type = kernel_type,
        slot = slot,
        handle = nil,
        verification_url = nil,
        user_code = nil,
        needs_callback_code = (kernel_type == "agy"),
        cancelled = false,
        done = false,
        flow_state = nil,
        notify_msg = nil,
        hint_waiter = nil,
        done_waiters = {},
    }
    local line_bufs = { stdout = "", stderr = "" }
    local function process_hint_line(line)
        if flow.verification_url and (kernel_type ~= "codex" or flow.user_code) then
            return
        end
        if type(line) ~= "string" or line == "" then return end
        local url, code = extract_oauth_hint(kernel_type, line)
        if url and not flow.verification_url then flow.verification_url = url end
        if code and not flow.user_code then flow.user_code = code end
        if flow.verification_url and (kernel_type ~= "codex" or flow.user_code) and flow.hint_waiter then
            local co = flow.hint_waiter
            flow.hint_waiter = nil
            skynet.wakeup(co)
        end
    end
    local function make_line_inspector(stream_name)
        return function(chunk)
            if type(chunk) ~= "string" or chunk == "" then return end
            if flow.verification_url and (kernel_type ~= "codex" or flow.user_code) then
                return
            end
            local combined = line_bufs[stream_name] .. chunk
            while true do
                local nl = combined:find("[\r\n]")
                if not nl then break end
                local line = combined:sub(1, nl - 1)
                combined = combined:sub(nl + 1)
                process_hint_line(line)
            end
            if #combined > 4096 then
                combined = combined:sub(-4096)
            end
            line_bufs[stream_name] = combined
        end
    end

    local argv = kernel_type == "agy"
        and { AGY_BIN, "login", "--no-browser" }
        or { CODEX_BIN, "-c", 'cli_auth_credentials_store="file"', "login", "--device-auth" }
    local auth_timeout = cli_cfg().auth_timeout_ms

    local handle, open_err = runtime_mod().open_stream(tools_cfg(), {
        template = template_name,
        channel = "auth",
        lease_key = lease_key,
        mount_subpaths = { ["cli-state"] = cli_dir.subpath },
        display_name = "cli-auth:" .. kernel_type,
        timeout_ms = auth_timeout,
        suppress_raw_stderr_log = true,
        two_step_barrier = true,
        on_instance_meta = function(meta)
            if slot and slot.mode == "single_wal" then
                return slot:mark_running(meta)
            end
            return true
        end,
        on_stdout = make_line_inspector("stdout"),
        on_stderr = make_line_inspector("stderr"),
        task = {
            kind = "cli_auth",
            argv = argv,
            cwd = "/cli-state",
            env = auth_env(kernel_type),
            close_stdin_immediately = (kernel_type == "codex"),
            timeout_ms = auth_timeout,
        },
    })

    if not handle then
        if slot then
            if type(slot.mark_stopped_clean) == "function" then slot:mark_stopped_clean() end
            slot:release_clean()
        end
        return {
            ret = error_code.call_fail,
            error = {
                message = (open_err and open_err.capacity_full)
                    and "沙盒容量已满，请稍后再试" or "无法启动 CLI 授权沙盒，请稍后重试",
                retryable = true,
            },
            status = CliAuth.view_kernel(app, kernel_type),
        }
    end

    flow.handle = handle
    state.flows[kernel_type] = flow

    -- 后台协程持续等待登录完成并探测模型清单，不占用用户串行锁；显式交接单槽 `<close>` 守卫责任。
    skynet.fork(function()
        local _bg_slot_guard <close> = CliAuth.guard_slot(slot)
        local _ = _bg_slot_guard
        handle:wait()
        process_hint_line(line_bufs.stdout)
        process_hint_line(line_bufs.stderr)
        line_bufs.stdout = ""
        line_bufs.stderr = ""
        local term_state, cli_exit_code = finalize_auth_handle(handle, slot, template_name, lease_key)
        if state.flows[kernel_type] == flow then
            state.flows[kernel_type] = nil
        end

        local flow_state = "failed"
        local notify_msg = "授权未完成，请重试"
        if term_state == "unconfirmed" then
            notify_msg = "授权沙盒退出状态未确认，已保持锁定保护凭据安全"
        elseif flow.cancelled then
            if slot then slot:release_clean() end
            flow_state = "cancelled"
            notify_msg = "已取消授权流程"
        elseif term_state == "confirmed_exited" and cli_exit_code == 0 then
            local probed, p_err_kind, p_msg = nil, nil, nil
            if kernel_type == "codex" then
                local ok_step, step_err = slot:next_step()
                if not ok_step then
                    slot:release_clean()
                    p_err_kind = "db_unconfirmed"
                    p_msg = step_err or "授权后校验状态失败，请稍后点击刷新重试"
                else
                    probed, p_err_kind, p_msg = probe_codex_in_slot(app, slot)
                    if p_err_kind ~= "unconfirmed" then
                        slot:release_clean()
                    end
                end
            else
                probed, p_err_kind, p_msg = probe_agy(app, "oauth")
            end
            if probed and probed.authorized then
                local ok_save, save_err = pcall(persist_kernel_status, app, kernel_type, probed)
                if ok_save then
                    flow_state = "completed"
                    notify_msg = kernel_type == "agy" and "Agy 授权成功" or "Codex 授权成功"
                    log.info("agent.cli_auth", "oauth_ok", "user=%s kernel=%s models=%d",
                        tostring(user_id), kernel_type, #probed.models)
                else
                    log.failure("agent.cli_auth", "oauth_persist_failed user=" .. tostring(user_id)
                        .. " kernel=" .. kernel_type, save_err)
                    flow_state = "failed"
                    notify_msg = "授权已通过验证，但状态写入数据库未确认，请点击刷新重试"
                end
            else
                -- 探测失败/未确认绝不伪报已授权，由用户刷新或重登核实。
                flow_state = "failed"
                notify_msg = (p_err_kind == "unconfirmed" and (p_msg or "授权后校验沙盒退出未确认，已保持锁定保护凭据安全"))
                    or (p_err_kind == "sandbox_capacity_full" and "沙盒容量已满，授权校验未完成，请稍后点击刷新重试")
                    or p_msg
                    or "授权后校验未通过，未确认登录状态，请稍后刷新或重新登录"
                log.info("agent.cli_auth", "oauth_probe_failed", "user=%s kernel=%s err=%s",
                    tostring(user_id), kernel_type, tostring(p_err_kind or "unauthorized"))
            end
        else
            if slot then slot:release_clean() end
            notify_msg = kernel_type == "codex"
                and "Codex 设备码授权未完成（可能超时或网络抖动），请重试"
                or "Agy OAuth 授权未完成，请重试"
            log.info("agent.cli_auth", "oauth_failed", "user=%s kernel=%s term=%s",
                tostring(user_id), kernel_type, tostring(term_state))
        end

        flow.flow_state = flow_state
        flow.notify_msg = notify_msg
        flow.done = true
        if flow.hint_waiter then
            local co = flow.hint_waiter
            flow.hint_waiter = nil
            skynet.wakeup(co)
        end
        for _, co in ipairs(flow.done_waiters) do
            skynet.wakeup(co)
        end
        flow.done_waiters = {}
        publish_update(app, kernel_type, {
            flow_id = flow_id,
            flow_state = flow_state,
            message = notify_msg,
        })
    end)
    slot_guard:transfer()

    -- 短暂等待首屏输出提取登录 URL 与设备码，避免前端空白。
    if not flow.done and not (flow.verification_url and (kernel_type ~= "codex" or flow.user_code)) then
        local co = coroutine.running()
        flow.hint_waiter = co
        local timed_out = false
        local waiting = true
        skynet.timeout(math.max(1, math.ceil(FLOW_START_WAIT_MS / 10)), function()
            if waiting then
                timed_out = true
                if flow.hint_waiter == co then flow.hint_waiter = nil end
                skynet.wakeup(co)
            end
        end)
        while not flow.done and not timed_out
            and not (flow.verification_url and (kernel_type ~= "codex" or flow.user_code)) do
            skynet.wait(co)
        end
        waiting = false
        if flow.hint_waiter == co then flow.hint_waiter = nil end
    end

    if flow.done and not (app.cli_auth_status[kernel_type] and app.cli_auth_status[kernel_type].authorized) then
        return {
            ret = error_code.call_fail,
            error = { message = flow.notify_msg or "发起授权流程失败，请稍后重试", retryable = true },
            status = CliAuth.view_kernel(app, kernel_type),
        }
    end

    return {
        ret = error_code.succ,
        flow_id = flow_id,
        verification_url = flow.verification_url or "",
        user_code = flow.user_code or "",
        needs_callback_code = flow.needs_callback_code,
        status = CliAuth.view_kernel(app, kernel_type),
    }
end

---提交无头 OAuth 回调授权码（仅 `agy` `--no-browser` 模式，严禁记录 `code` 原文）。
---@param app agent.App
---@param args table?
---@return table
function CliAuth.submit_code(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or ""
    local flow_id = type(args) == "table" and args.flow_id or ""
    local code = type(args) == "table" and type(args.code) == "string"
        and (args.code:match("^%s*(.-)%s*$") or "") or ""
    if kernel_type ~= "agy" then
        return { ret = error_code.invalid_param, error = { message = "仅 Agy OAuth 模式需要提交授权码" } }
    end
    if code == "" or #code > MAX_CALLBACK_CODE_BYTES or code:find("[%c]") then
        return { ret = error_code.invalid_param, error = { message = "请输入有效的授权回调码" } }
    end
    local _, state = ensure_state(app)
    local flow = state.flows.agy
    if not flow or flow.done or (flow_id ~= "" and flow.flow_id ~= flow_id) then
        return { ret = error_code.fail, error = { message = "当前没有等待提交授权码的登录流程，请重新发起" } }
    end
    if not flow.code_submitted then
        -- 严禁在此调用 close_stdin()：agy 读到换行符后会自行完成换取 token 并退出；
        -- 提前关闭父级 stdin 会触发 kernel_exec 的 3 秒孤儿强杀保护，导致跨网换 token 被中途 SIGKILL。
        local written = flow.handle:write_stdin(code .. "\n")
        if not written then
            return { ret = error_code.call_fail, error = { message = "授权通道已断开，请重新发起登录" } }
        end
        flow.code_submitted = true
    end
    -- 等待后台完成换票与模型探测（控制在网关 15s RPC 超时以内）；若仍在校验则返回 succ 由通知推送终态。
    wait_for_flow_done(flow, SUBMIT_CODE_WAIT_TICKS)
    local view = CliAuth.view_kernel(app, "agy")
    if not flow.done then
        return { ret = error_code.succ, status = view }
    end
    if flow.flow_state == "completed" and view.authorized then
        return { ret = error_code.succ, status = view }
    end
    return {
        ret = error_code.fail,
        error = { message = flow.notify_msg or "授权码验证未通过或已过期，请重新发起登录" },
        status = view,
    }
end

---主动取消进行中的 OAuth 登录流程。
---@param app agent.App
---@param args table?
---@return table
function CliAuth.cancel(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or ""
    local flow_id = type(args) == "table" and args.flow_id or ""
    if not VALID_KERNELS[kernel_type] then
        return { ret = error_code.invalid_param, error = { message = "不支持的外部内核类型" } }
    end
    local _, state = ensure_state(app)
    local flow = state.flows[kernel_type]
    if not flow or (flow_id ~= "" and flow.flow_id ~= flow_id) then
        return { ret = error_code.succ, status = CliAuth.view_kernel(app, kernel_type) }
    end
    close_flow_handle(flow)
    wait_for_flow_done(flow, CANCEL_WAIT_TICKS)
    return { ret = error_code.succ, status = CliAuth.view_kernel(app, kernel_type) }
end

---手动刷新指定外部内核的授权状态、模型清单与配额（Codex 被占用时立刻报错，不排队干等）。
---@param app agent.App
---@param args table?
---@return table
function CliAuth.refresh(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or ""
    if not VALID_KERNELS[kernel_type] then
        return { ret = error_code.invalid_param, error = { message = "不支持的外部内核类型" } }
    end
    if kernel_type == "codex" then
        local slot, slot_err = CliAuth.acquire_codex_single_slot(app, { kind = "refresh", blocking = false })
        if not slot then
            return {
                ret = slot_err.error_kind == "codex_busy" and error_code.server_busy or error_code.fail,
                error = { message = slot_err.message },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local _slot_guard <close> = CliAuth.guard_slot(slot)
        local _ = _slot_guard
        local probed, err_kind, err_msg = probe_codex_in_slot(app, slot)
        if err_kind == "unconfirmed" then
            return {
                ret = error_code.call_fail,
                error = { message = err_msg },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        slot:release_clean()
        if not probed then
            return {
                ret = error_code.call_fail,
                error = { message = err_msg or "刷新 Codex 授权状态失败", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local ok_save, save_err = pcall(persist_kernel_status, app, "codex", probed)
        if not ok_save then
            log.failure("agent.cli_auth", "refresh_persist_failed user=" .. tostring(app.identity.user_id)
                .. " kernel=codex", save_err)
            return {
                ret = error_code.call_fail,
                error = { message = "刷新状态写入数据库未确认，请重试", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        publish_update(app, "codex")
        return { ret = error_code.succ, status = CliAuth.view_kernel(app, "codex") }
    end

    local probed, err_kind, err_msg = probe_agy(app, nil)
    if not probed then
        return {
            ret = err_kind == "runtime_unavailable" and error_code.call_fail or error_code.fail,
            error = { message = err_msg or "刷新 Agy 授权状态失败", retryable = true },
            status = CliAuth.view_kernel(app, "agy"),
        }
    end
    local ok_save, save_err = pcall(persist_kernel_status, app, "agy", probed)
    if not ok_save then
        log.failure("agent.cli_auth", "refresh_persist_failed user=" .. tostring(app.identity.user_id)
            .. " kernel=agy", save_err)
        return {
            ret = error_code.call_fail,
            error = { message = "刷新状态写入数据库未确认，请重试", retryable = true },
            status = CliAuth.view_kernel(app, "agy"),
        }
    end
    publish_update(app, "agy")
    return { ret = error_code.succ, status = CliAuth.view_kernel(app, "agy") }
end

---登出指定外部内核并清理凭据（Codex 被占用或锁定时立刻报错，不排队干等）。
---@param app agent.App
---@param args table?
---@return table
function CliAuth.logout(app, args)
    local kernel_type = type(args) == "table" and args.kernel_type or ""
    if not VALID_KERNELS[kernel_type] then
        return { ret = error_code.invalid_param, error = { message = "不支持的外部内核类型" } }
    end
    if kernel_type == "codex" then
        local slot, slot_err = CliAuth.acquire_codex_single_slot(app, { kind = "logout", blocking = false })
        if not slot then
            return {
                ret = slot_err.error_kind == "codex_busy" and error_code.server_busy or error_code.fail,
                error = { message = slot_err.message },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local _slot_guard <close> = CliAuth.guard_slot(slot)
        local _ = _slot_guard
        local res = run_auth_command(app, "codex", slot, {
            argv = { CODEX_BIN, "-c", 'cli_auth_credentials_store="file"', "logout" },
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if res.termination_state == "unconfirmed" then
            return {
                ret = error_code.call_fail,
                error = { message = "登出沙盒退出未确认，已保持锁定保护凭据安全" },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        if res.termination_state == "not_started" then
            slot:release_clean()
            return {
                ret = res.error_kind == "sandbox_capacity_full" and error_code.server_busy or error_code.call_fail,
                error = { message = res.message or "无法启动 Codex 登出沙盒，请稍后重试", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        if not res.ok then
            slot:release_clean()
            return {
                ret = error_code.call_fail,
                error = { message = "Codex 登出未确认成功，请稍后重试", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        local cli_dir = Workspace.cli_state_dir(workspace_root(), app.identity.user_id, "codex")
        local auth_path = cli_dir.path .. "/auth.json"
        if lfs.attributes(auth_path) ~= nil then
            pcall(os.remove, auth_path)
            if lfs.attributes(auth_path) ~= nil then
                slot:release_clean()
                return {
                    ret = error_code.call_fail,
                    error = { message = "清理本地 Codex 凭据文件失败，请稍后重试", retryable = true },
                    status = CliAuth.view_kernel(app, "codex"),
                }
            end
        end
        slot:release_clean()
        local ok_save, save_err = pcall(persist_kernel_status, app, "codex", {
            authorized = false,
            auth_mode = "",
            account_label = "",
            status = "unauthorized",
            message = "",
            models = {},
            default_model_id = "",
            quota_summary = "",
        })
        if not ok_save then
            log.failure("agent.cli_auth", "logout_persist_failed user=" .. tostring(app.identity.user_id)
                .. " kernel=codex", save_err)
            return {
                ret = error_code.call_fail,
                error = { message = "登出已完成，但状态写入数据库未确认，请点击刷新重试", retryable = true },
                status = CliAuth.view_kernel(app, "codex"),
            }
        end
        log.info("agent.cli_auth", "logout", "user=%s kernel=codex", tostring(app.identity.user_id))
        publish_update(app, "codex")
        return { ret = error_code.succ, status = CliAuth.view_kernel(app, "codex") }
    end

    local status, state = ensure_state(app)
    if state.flows.agy then
        close_flow_handle(state.flows.agy)
        state.flows.agy = nil
    end
    local agy_mode = status.agy and status.agy.auth_mode or ""
    if agy_mode ~= "adc" then
        local res = run_auth_command(app, "agy", nil, {
            argv = { AGY_BIN, "logout" },
            close_stdin_immediately = true,
            timeout_ms = PROBE_TIMEOUT_MS,
        })
        if res.termination_state == "not_started" then
            return {
                ret = res.error_kind == "sandbox_capacity_full" and error_code.server_busy or error_code.call_fail,
                error = { message = res.message or "无法启动 Agy 登出沙盒，请稍后重试", retryable = true },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
        if res.termination_state == "unconfirmed" or not res.ok then
            return {
                ret = error_code.call_fail,
                error = { message = "Agy 登出未确认成功，请稍后重试", retryable = true },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
    end
    local cli_dir = Workspace.cli_state_dir(workspace_root(), app.identity.user_id, "agy")
    local adc_path = cli_dir.path .. "/adc.json"
    if lfs.attributes(adc_path) ~= nil then
        pcall(os.remove, adc_path)
        if lfs.attributes(adc_path) ~= nil then
            return {
                ret = error_code.call_fail,
                error = { message = "清理本地 Agy ADC 凭据文件失败，请稍后重试", retryable = true },
                status = CliAuth.view_kernel(app, "agy"),
            }
        end
    end
    local ok_save, save_err = pcall(persist_kernel_status, app, "agy", {
        authorized = false,
        auth_mode = "",
        account_label = "",
        status = "unauthorized",
        message = "",
        models = {},
        default_model_id = "",
        quota_summary = "",
    })
    if not ok_save then
        log.failure("agent.cli_auth", "logout_persist_failed user=" .. tostring(app.identity.user_id)
            .. " kernel=agy", save_err)
        return {
            ret = error_code.call_fail,
            error = { message = "登出已完成，但状态写入数据库未确认，请点击刷新重试", retryable = true },
            status = CliAuth.view_kernel(app, "agy"),
        }
    end
    log.info("agent.cli_auth", "logout", "user=%s kernel=agy", tostring(app.identity.user_id))
    publish_update(app, "agy")
    return { ret = error_code.succ, status = CliAuth.view_kernel(app, "agy") }
end

---应用实例关闭时中止进行中的交互登录并唤醒所有等待槽位的协程。
---@param app agent.App
function CliAuth.close(app)
    local _, state = ensure_state(app)
    for k, flow in pairs(state.flows) do
        close_flow_handle(flow)
        state.flows[k] = nil
    end
    wake_all_waiters(state.codex_waiters)
    wake_all_waiters(state.agy_waiters)
end

return CliAuth
