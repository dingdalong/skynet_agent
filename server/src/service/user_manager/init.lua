local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local crypt = require("skynet.crypt")
local credentials = require("user_credentials")
local rpc = require("rpc")
local log = require("log")
local usernames = require("helper.username")
local Pool = require("helper.service_pool")
local pools = require("etc.cfg").agent_gateway.instance
local error_code = require("error_code")

local ACCOUNT = "user_accounts"
local REGISTRATION = { _id = "user_registration" }
local SESSION_TICKS = 24 * 60 * 60 * 100
local TICKET_TICKS = 60 * 100
local FAILURE_TICKS = 60 * 100
local ROLES = { user = true, admin = true, super_admin = true }
local APPS = { ["app-center"] = true, agent = true }

---@class user_manager.Service
---@field write_queue function 串行确认账号、授权和注册配置的修改
---@field bootstrap_key string? 未完成初始化时，本次启动生成的注册凭据
---@field sessions table<string, table> 仅在当前网关有效的登录会话
---@field tickets table<string, table> 仅供 Agent 连接使用的一次性票据
---@field permissions table<string, { system_role: string, app_admin_ids: string[]? }> 已登录账号的授权
---@field attempts table<string, table> 用户名对应的失败次数和到期时间
---@field rate_after integer
---@field rate_remaining integer
---@field dummy_salt string
---@field closed boolean
local Manager = class()
Manager.commands = {
    registration_status = "registration_status",
    login = "login",
    session = "session",
    platform_request = "platform_request",
}

local function db(command, ...)
    local code, result = rpc.call_no_timeout(".database", command, ...)
    assert(code == error_code.succ, "用户数据操作未确认")
    return result
end

local function random(length)
    return crypt.hexencode(credentials.random_bytes(length))
end

local function failure(message, code, retryable)
    return { ret = code or error_code.fail, error = { message = message, retryable = retryable == true } }
end

local function source_is(context, pool)
    for index = 1, pools[pool] do
        if context.source == skynet.localname("." .. pool .. "_" .. index) then return true end
    end
    return false
end

local function owner_client(username)
    return skynet.localname(".client_" .. Pool.slot(username, pools.client))
end

local function registration_open()
    local settings = db("find_one", "platform_settings", REGISTRATION)
    return settings ~= nil and settings.enabled == true
end

local function initialized()
    return db("find_one", ACCOUNT, { bootstrap = true }) ~= nil
end

local function identity(doc)
    return { username = doc._id, user_id = doc.user_id }
end

local function account(doc)
    return {
        username = doc._id,
        user_id = doc.user_id,
        system_role = doc.system_role,
        app_admin_ids = doc.app_admin_ids,
    }
end

function Manager:ctor()
    self.write_queue = queue()
    self.bootstrap_key = nil
    self.sessions = {}
    self.tickets = {}
    self.permissions = {}
    self.attempts = {}
    self.rate_after, self.rate_remaining = 0, 0
    self.dummy_salt = ""
    self.closed = false
end

function Manager:init()
    self.dummy_salt = credentials.random_bytes(16)
    if not initialized() then
        self.bootstrap_key = random(32)
        log.info("user_manager", "bootstrap", "首次超管注册 key=%s", self.bootstrap_key)
    end
    log.info("user_manager", "init", "用户管理已就绪 bootstrap=%s", tostring(self.bootstrap_key ~= nil))
    skynet.fork(function()
        while not self.closed do
            skynet.sleep(6000)
            local now = skynet.now()
            for token, session in pairs(self.sessions) do
                if session.expires <= now then
                    self.sessions[token] = nil
                    local client = owner_client(session.identity.username)
                    if client then rpc.send(client, "session_expired", session.identity.username, token) end
                end
            end
            for _, entries in ipairs({ self.tickets, self.attempts }) do
                for token, entry in pairs(entries) do
                    if entry.expires <= now then entries[token] = nil end
                end
            end
        end
    end)
end

function Manager:close()
    self.closed = true
    self.bootstrap_key = nil
    self.sessions, self.tickets, self.attempts, self.permissions = {}, {}, {}, {}
end

function Manager:registration_status(context)
    assert(source_is(context, "logind"), "注册状态请求来源无效")
    if not initialized() then return { ret = error_code.succ, status = "setup_required" } end
    return { ret = error_code.succ, status = registration_open() and "open" or "closed" }
end

---密码校验在这一 VM 中同步执行，最多一个 scrypt 同时运行。
function Manager:_admit_password(username)
    local now = skynet.now()
    local entry = self.attempts[username]
    if entry and entry.expires > now and entry.failures >= 8 then return false end
    if now >= self.rate_after then
        self.rate_after, self.rate_remaining = now + 1000, 48
    end
    if self.rate_remaining == 0 then return false end
    self.rate_remaining = self.rate_remaining - 1
    return true
end

function Manager:_password_failure(username)
    local now = skynet.now()
    local entry = self.attempts[username]
    if not entry or entry.expires <= now then
        entry = { expires = now + FAILURE_TICKS, failures = 0 }
        self.attempts[username] = entry
    end
    entry.failures = entry.failures + 1
end

local function valid_password(password)
    return type(password) == "string" and #password >= 6 and #password <= 256
end

function Manager:_create(name, password, first)
    if not valid_password(password) then return nil, failure("密码长度须为 6–256 字节", error_code.invalid_param) end
    if not self:_admit_password(name) then return nil, failure("尝试过于频繁，请稍后重试", error_code.server_busy, true) end
    if db("find_one", ACCOUNT, { _id = name }) then
        return nil, failure("用户名已存在，请登录或选择其他用户名")
    end
    local salt = credentials.random_bytes(16)
    local doc = {
        _id = name,
        user_id = "user-" .. random(16),
        system_role = first and "super_admin" or "user",
        password_salt = crypt.hexencode(salt),
        password_hash = crypt.hexencode(credentials.derive(password, salt)),
    }
    if first then doc.bootstrap = true end
    if not db("insert_user_account", doc) then
        return nil, failure("账号已存在或首次注册已完成，请刷新注册状态")
    end
    return doc
end

function Manager:_register(name, args)
    local first = not initialized()
    local key = args.bootstrap_key
    if first then
        if not self.bootstrap_key or type(key) ~= "string" or not credentials.equals(self.bootstrap_key, key) then
            return nil, failure("请输入当前启动日志中的首次注册 key")
        end
    elseif (type(key) == "string" and key ~= "") or not registration_open() then
        return nil, failure("首次注册已完成或公开注册未开放，请刷新注册状态")
    end
    local doc, err = self:_create(name, args.password, first)
    if doc then
        if first then self.bootstrap_key = nil end
        log.info("user_manager", "register", "user_id=%s first=%s", doc.user_id, tostring(first))
    end
    return doc, err
end

function Manager:_authenticate(name, password)
    if not self:_admit_password(name) then return nil, failure("尝试过于频繁，请稍后重试", error_code.server_busy, true) end
    local doc = db("find_one", ACCOUNT, { _id = name })
    local salt = doc and crypt.hexdecode(doc.password_salt) or self.dummy_salt
    local hash = credentials.derive(password, salt)
    if not doc or not credentials.equals(hash, crypt.hexdecode(doc.password_hash)) then
        self:_password_failure(name)
        return nil, failure("用户名或密码不正确")
    end
    self.attempts[name] = nil
    return doc
end

function Manager:_session(token)
    local session = self.sessions[token]
    if session and session.expires > skynet.now() then return session end
end

function Manager:_resume(name, token, ticket)
    if ticket then
        local entry = self.tickets[token]
        self.tickets[token] = nil
        if not entry or entry.expires <= skynet.now() then return end
        token = entry.session
    end
    local session = self:_session(token)
    if session and session.identity.username == name then
        return { ret = error_code.succ, identity = session.identity, session = token, agent = ticket }
    end
end

function Manager:_remember_permissions(doc)
    self.permissions[doc.user_id] = { system_role = doc.system_role, app_admin_ids = doc.app_admin_ids }
end

function Manager:_password_login(name, args)
    local doc, err
    if args.registration then
        doc, err = self:_register(name, args.registration)
    elseif valid_password(args.password) then
        doc, err = self:_authenticate(name, args.password)
    else
        return failure("用户名或密码不正确")
    end
    if not doc then return err end
    local token = random(32)
    local bound = identity(doc)
    self:_remember_permissions(doc)
    self.sessions[token] = { identity = bound, expires = skynet.now() + SESSION_TICKS }
    return { ret = error_code.succ, identity = bound, session = token, resume_token = token }
end

function Manager:login(context, name, args)
    assert(source_is(context, "logind"), "登录请求来源无效")
    if args.resume_token or args.agent_ticket then
        local token = args.resume_token or args.agent_ticket
        if #token == 64 then
            local resumed = self:_resume(name, token, args.agent_ticket ~= nil)
            if resumed then return resumed end
        end
        return failure("登录会话已过期，请重新登录")
    end
    return self.write_queue(self._password_login, self, name, args)
end

function Manager:session(context, token, app_id)
    assert(source_is(context, "client"), "会话请求来源无效")
    local session = self:_session(token)
    if not session then return false end
    if not app_id then return true end
    -- 授权与写入在同一 VM 中更新，已登录的普通业务无需等待平台库。
    local doc = self.permissions[session.identity.user_id]
    if not doc then return true, false end
    if doc.system_role == "super_admin" then return true, true end
    for _, granted in ipairs(doc.app_admin_ids or {}) do
        if granted == app_id then return true, true end
    end
    return true, false
end

function Manager:_notify(target)
    local client = owner_client(target._id)
    if client then rpc.send(client, "user_management_changed", target._id) end
end

local function apply_role(target, role)
    if not ROLES[role] then return failure("系统角色无效", error_code.invalid_param) end
    if target.system_role == "super_admin" and role ~= "super_admin" then
        local other = db("find_one", ACCOUNT, { system_role = "super_admin", user_id = { ["$ne"] = target.user_id } })
        if not other then return failure("不能降级最后一位超级管理员") end
    end
    target.system_role = role
end

local function apply_app(target, app_id, enabled)
    if not APPS[app_id] then return failure("此应用未开放管理员授权", error_code.invalid_param) end
    if type(enabled) ~= "boolean" then return failure("请选择授予或收回权限", error_code.invalid_param) end
    local grants = {}
    for _, id in ipairs(target.app_admin_ids or {}) do
        if id ~= app_id then grants[#grants + 1] = id end
    end
    if enabled then grants[#grants + 1] = app_id end
    table.sort(grants)
    target.app_admin_ids = #grants > 0 and grants or nil
end

function Manager:_manage(actor, name, args)
    local super = actor.system_role == "super_admin"
    if name == "UserManagementCreateReq" then
        local username = usernames.normalize(args.username)
        if not username then return failure("用户名须为 1–32 个字符", error_code.invalid_param) end
        local doc, err = self:_create(username, args.password, false)
        if not doc then return err end
        log.info("user_manager", "create", "actor=%s user_id=%s", actor.user_id, doc.user_id)
        return { ret = error_code.succ, account = account(doc) }
    end
    if name == "UserManagementSetRegistrationReq" and super then
        if type(args.enabled) ~= "boolean" then
            return failure("请选择是否开放注册", error_code.invalid_param)
        end
        assert(db("store_fields", "platform_settings", REGISTRATION, { enabled = args.enabled == true }) == 1,
            "注册设置写入未确认")
        log.info("user_manager", "registration", "actor=%s enabled=%s", actor.user_id, tostring(args.enabled == true))
        return { ret = error_code.succ }
    end
    if name ~= "UserManagementSetSystemRoleReq" and name ~= "UserManagementSetAppAdminReq" then
        return failure("需要超级管理员权限")
    end
    if name == "UserManagementSetSystemRoleReq" and not super then return failure("需要超级管理员权限") end
    local target = db("find_one", ACCOUNT, { user_id = args.user_id })
    if not target or (not super and target.system_role ~= "user") then return failure("账号不可管理") end
    local err
    if name == "UserManagementSetSystemRoleReq" then
        err = apply_role(target, args.system_role)
    else
        err = apply_app(target, args.app_id, args.enabled)
    end
    if err then return err end
    local ok, written = pcall(db, "replace_one", ACCOUNT, { _id = target._id }, target)
    if not ok or written ~= 1 then
        self.permissions[target.user_id] = nil
        self:_notify(target)
        error("权限写入未确认")
    end
    self:_remember_permissions(target)
    self:_notify(target)
    log.info("user_manager", "permission", "actor=%s user_id=%s request=%s", actor.user_id, target.user_id, name)
    return { ret = error_code.succ }
end

function Manager:_platform(token, name, args)
    local session = self:_session(token)
    if not session then return failure("登录会话已过期，请重新登录") end
    local actor = db("find_one", ACCOUNT, { user_id = session.identity.user_id })
    if not actor or not ROLES[actor.system_role] then return failure("账号不存在或状态无效") end
    if name == "UserManagementSelfReq" then return { ret = error_code.succ, system_role = actor.system_role } end
    if actor.system_role == "user" then return failure("需要系统管理员权限") end
    if name == "UserManagementListReq" then
        local filter = actor.system_role == "super_admin" and {} or { system_role = "user" }
        local after = args.after
        if after and after ~= "" and usernames.normalize(after) ~= after then
            return failure("分页位置无效", error_code.invalid_param)
        end
        local page = db("find_page", ACCOUNT, filter, after ~= "" and after or nil)
        local accounts = {}
        for index, doc in ipairs(page.rows) do accounts[index] = account(doc) end
        return { ret = error_code.succ, accounts = accounts, after = page.after }
    end
    if name == "UserManagementRegistrationReq" and actor.system_role == "super_admin" then
        return { ret = error_code.succ, enabled = registration_open() }
    end
    return self:_manage(actor, name, args)
end

function Manager:platform_request(context, token, name, args)
    assert(source_is(context, "client"), "用户管理请求来源无效")
    if not self:_session(token) then return failure("登录会话已过期，请重新登录") end
    if name == "LoginAgentTicketReq" then
        local ticket = random(32)
        self.tickets[ticket] = { session = token, expires = skynet.now() + TICKET_TICKS }
        return { ret = error_code.succ, ticket = ticket }
    end
    if name == "LoginLogoutReq" then
        self.sessions[token] = nil
        return { ret = error_code.succ }
    end
    return self.write_queue(self._platform, self, token, name, args)
end

return Manager
