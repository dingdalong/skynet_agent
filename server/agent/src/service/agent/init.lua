local class = require("class")
local skynet = require("skynet")
local Prompts = require("agent.prompts")
local Skills = require("agent.skills")
local App = require("agent.app")
local log = require("log")
local error_code = require("error_code")

---@class agent.Service
---@field users table<string, agent.App>
---@field locks table<string, function>
---@field http_streams table<string, table>
---@field tool_registry agent.ToolRegistry?
---@field templates agent.PromptTemplates?
---@field skills agent.SkillRegistry?
---@field available boolean
local AgentService = class()
local Store = require("agent.persistence")
local queue = require("skynet.queue")

AgentService.commands = {
    handle_request = true,
    handle_http_open = true,
    handle_http_write = true,
    handle_http_finish = true,
    handle_http_read = true,
    handle_http_abort = true,
    recover_workflows = true,
    drain = true,
}
AgentService.closing_commands = {
    handle_request = true,
    handle_http_open = true,
    handle_http_write = true,
    handle_http_finish = true,
    handle_http_read = true,
    handle_http_abort = true,
}

function AgentService:ctor()
    self.users = {}
    self.locks = {}
    self.http_streams = {}
    self.tool_registry = nil
    self.templates = nil
    self.skills = nil
    self.available = true
end

function AgentService:init()
    self.templates = Prompts.load_templates()
    self.skills = Skills.load()
end

---@return agent.App?
function AgentService:_user(identity, source)
    local app = self.users[identity.username]
    if app then
        assert(source == app.router and identity.user_id == app.identity.user_id, "Agent 用户身份或来源无效")
    else
        assert(source == skynet.localname(".app_endpoint"), "Agent 请求来源无效")
    end
    return app
end

---@param user_id string
---@param fn function
---@return ...
function AgentService:_run_locked(user_id, fn, ...)
    self.locks[user_id] = self.locks[user_id] or queue()
    return self.locks[user_id](fn, ...)
end

---在用户串行锁内确保用户 App 实例已加载且挂起的项目清理已完成。
---@param context base.CommandContext
---@param identity table
---@return agent.App? app
---@return integer? http_status
---@return string? err_message
---@return error_code? rpc_ret
function AgentService:_ensure_app(context, identity)
    local app = self:_user(identity, context.source)
    if not self.available then
        return nil, 503, "应用服务已下线", error_code.server_busy
    end
    if not app then
        self.tool_registry = self.tool_registry or require("agent.tools").discover()
        app = App:new(identity, context.source, self.templates, self.tool_registry, self.skills)
        if not pcall(Store.restore, app) then
            return nil, 503, "历史读取失败，请重试", error_code.call_fail
        end
        if not self.available then
            return nil, 503, "应用服务已下线", error_code.server_busy
        end
        self.users[identity.username] = app
    end
    if app.project_catalog.pending then
        local finish_ok, finish_err = pcall(require("agent.projects").finish, app)
        if not finish_ok then
            log.failure("agent", "projects.finish user=" .. tostring(identity.user_id), finish_err)
            return nil, 503, "项目清理未确认，请重试", error_code.call_fail
        end
        if not self.available then
            return nil, 503, "应用服务已下线", error_code.server_busy
        end
    end
    if app.workflow and not app.workflow.recovered then
        local rec_ok, rec_err = pcall(app.workflow.ensure_recovered, app.workflow)
        if not rec_ok then
            log.failure("agent", "workflow.ensure_recovered user=" .. tostring(identity.user_id), rec_err)
            return nil, 503, "工作台状态恢复未确认，请重试", error_code.call_fail
        end
        if not self.available then
            return nil, 503, "应用服务已下线", error_code.server_busy
        end
    end
    return app
end

---由 main.lua 开机分批扫描后调用，强校验 `.app_endpoint` 地址并在用户串行锁内复用 `_ensure_app` 恢复工作台。
---@param _context base.CommandContext
---@param endpoint integer
---@param users { user_id: string, username: string }[]
---@return { recovered: integer, failed: integer, stopped: boolean }
function AgentService:recover_workflows(_context, endpoint, users)
    local expected = skynet.localname(".app_endpoint")
    assert(expected ~= nil and endpoint == expected, "recover_workflows 必须传入当前 .app_endpoint 地址")
    local recovered, failed, stopped = 0, 0, false
    if type(users) ~= "table" then
        return { recovered = 0, failed = 0, stopped = not self.available }
    end
    for _, item in ipairs(users) do
        if not self.available then
            stopped = true
            break
        end
        if type(item) == "table" and type(item.user_id) == "string" and item.user_id ~= ""
            and type(item.username) == "string" and item.username ~= "" then
            local identity = { user_id = item.user_id, username = item.username }
            local ok_user, app_or_err = pcall(self._run_locked, self, identity.user_id, function()
                if not self.available then return nil end
                return self:_ensure_app({ source = endpoint }, identity)
            end)
            if ok_user and app_or_err then
                recovered = recovered + 1
            elseif not self.available then
                stopped = true
                break
            else
                failed = failed + 1
                log.failure("agent", "recover_workflows user=" .. identity.user_id, app_or_err)
            end
        end
    end
    return { recovered = recovered, failed = failed, stopped = stopped }
end

function AgentService:handle_request(context, identity, name, args)
    self:_user(identity, context.source)
    if name == "AgentSessionSearchReq" then
        return self:_handle_search(identity, args)
    end
    if name == "AgentUsageSummaryReq" then
        return self:_handle_usage_summary(identity, args)
    end
    return self:_run_locked(identity.user_id, self._handle, self, context, identity, name, args)
end

---在用户串行锁外查询 Token 用量汇总，不阻塞同一用户的聊天或停止任务请求。
---@param identity table
---@param args table?
---@return table
function AgentService:_handle_usage_summary(identity, args)
    if not self.available then
        return { ret = error_code.server_busy, error = { message = "应用服务已下线", retryable = true } }
    end
    return require("agent.usage").query(identity, args)
end

---在用户串行锁外直接查询 MongoDB 检索历史正文，避免数据库慢查询阻塞同一用户的停止任务请求。
---@param identity table
---@param args table?
---@return table
function AgentService:_handle_search(identity, args)
    if not self.available then
        return { ret = error_code.server_busy, error = { message = "应用服务已下线", retryable = true } }
    end
    local query = type(args) == "table" and type(args.query) == "string" and args.query:match("^%s*(.-)%s*$") or ""
    if query == "" then
        return { ret = error_code.succ, hits = {} }
    end
    if #query > 256 or not utf8.len(query) then
        return { ret = error_code.invalid_param, error = { message = "搜索关键词无效或过长" } }
    end
    local limit = type(args) == "table" and math.tointeger(args.limit) or 20
    local raw_scope = type(args) == "table" and type(args.scope) == "string" and args.scope or ""
    if raw_scope ~= "" and raw_scope ~= "chat" and raw_scope ~= "workbench" then
        return { ret = error_code.invalid_param, error = { message = "无效的搜索范围 scope" } }
    end
    local scope = raw_scope ~= "" and raw_scope or "chat"
    local hits, err = Store.search_history(identity.user_id, query, limit, scope)
    if not hits then
        return { ret = error_code.call_fail, error = { message = err or "搜索失败，请重试", retryable = true } }
    end
    return { ret = error_code.succ, hits = hits }
end

function AgentService:_handle(context, identity, name, args)
    local app, _, err_msg, rpc_ret = self:_ensure_app(context, identity)
    if not app then
        return { ret = rpc_ret or error_code.call_fail, error = { message = err_msg or "应用服务暂不可用", retryable = true } }
    end
    local skip_reload = name == "AgentSessionDeleteReq" or name == "AgentSessionUpdateReq"
    local session = (not skip_reload) and app.sessions[args.session_id] or nil
    if session and (session.unloaded or session.storage_failed and not session.run) then
        if not pcall(Store.reload, app, session) then
            return { ret = error_code.call_fail, error = { message = "会话读取失败，请重试", retryable = true } }
        end
        if not self.available then
            return { ret = error_code.server_busy, error = { message = "应用服务已下线", retryable = true } }
        end
    end
    local ok, result = pcall(app.handle_request, app, name, args, identity.administrator)
    if ok then return result end
    log.info("agent", "request", "请求未确认 name=%s", name)
    return {
        ret = error_code.call_fail,
        error = { message = "操作未确认，请重新同步并重试", retryable = true }
    }
end

function AgentService:handle_http_open(context, identity, stream_id, meta)
    self:_user(identity, context.source)
    return require("agent.files_http").open(self, context, identity, stream_id, meta)
end

function AgentService:handle_http_write(context, stream_id, chunk)
    assert(context.source == skynet.localname(".app_endpoint"), "Agent HTTP 请求来源无效")
    return require("agent.files_http").write(self, stream_id, chunk)
end

function AgentService:handle_http_finish(context, stream_id)
    assert(context.source == skynet.localname(".app_endpoint"), "Agent HTTP 请求来源无效")
    return require("agent.files_http").finish(self, stream_id)
end

function AgentService:handle_http_read(context, stream_id)
    assert(context.source == skynet.localname(".app_endpoint"), "Agent HTTP 请求来源无效")
    return require("agent.files_http").read(self, stream_id)
end

function AgentService:handle_http_abort(context, stream_id)
    assert(context.source == skynet.localname(".app_endpoint"), "Agent HTTP 请求来源无效")
    return require("agent.files_http").abort(self, stream_id)
end

function AgentService:close()
    self.available = false
    if next(self.http_streams) then
        require("agent.files_http").abort_all_streams(self)
    end
    local runs = {}
    for _, app in pairs(self.users) do
        if app.workflow then
            pcall(app.workflow.begin_drain, app.workflow)
        end
        app.closed = true
        for run in pairs(app.pending_runs) do runs[#runs + 1] = run end
    end
    local succeeded = true
    for _, run in ipairs(runs) do
        local ok, cancelled = pcall(run.cancel, run)
        if not ok then log.failure("agent", "cancel run=" .. run.id, cancelled) end
        if not ok or not cancelled then succeeded = false end
    end
    for _, app in pairs(self.users) do
        while next(app.pending_runs) do skynet.sleep(1) end
        if app.workflow then
            local ok_dr, dr_err = pcall(app.workflow.await_drained, app.workflow)
            if not ok_dr then
                succeeded = false
                log.failure("agent", "workflow.await_drained", dr_err)
            end
        end
        if not app:close() then succeeded = false end
    end
    for _, run in ipairs(runs) do
        if run.close_error then
            succeeded = false
            log.failure("agent", "close", run.close_error)
        end
    end
    return succeeded
end

function AgentService:drain(context)
    assert(context.source == skynet.localname(".app_endpoint"), "应用节点来源无效")
    return self:close()
end

return AgentService
