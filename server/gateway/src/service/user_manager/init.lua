local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local crypt = require("skynet.crypt")
local credentials = require("user_credentials")
local rpc = require("rpc")
local log = require("log")
local usernames = require("username")
local error_code = require("error_code")

local ACCOUNT = "user_accounts"
local SESSIONS = "user_sessions"
local REGISTRATION = { _id = "user_registration" }
local EPHEMERAL_SESSION_SECONDS = 24 * 60 * 60
local PERSISTENT_SLIDING_SECONDS = 7 * 24 * 60 * 60
local PERSISTENT_MAX_SECONDS = 30 * 24 * 60 * 60
local ROTATION_GRACE_SECONDS = 30
local MAX_PERSISTENT_SESSIONS = 32
local TICKET_TICKS = 60 * 100
local FAILURE_TICKS = 60 * 100
local ROLES = { user = true, admin = true, super_admin = true }
local APPS = { ["app-center"] = true, agent = true }

---@class user_manager.Session
---@field id string 会话标识（不作为外部密钥传递）
---@field identity { username: string, user_id: string }
---@field persistent boolean 是否为持久化免登录会话
---@field token_hash string 当前有效恢复令牌的 SHA-256 十六进制摘要
---@field previous_token_hash string? 上一次轮换前的令牌摘要（用于短暂宽限与重放检测）
---@field rotated_at integer? 最近一次轮换时间戳（Unix 秒）
---@field grace_used boolean? 宽限期内是否已经使用过旧令牌
---@field created_at integer 创建时间戳（Unix 秒）
---@field last_used_at integer 最近使用时间戳（Unix 秒）
---@field expires_at integer 当前滑动过期时间戳（Unix 秒）
---@field absolute_expires_at integer 绝对过期上限时间戳（Unix 秒）

---@class user_manager.Service
---@field write_queue function 串行确认账号、会话、授权和注册配置的修改
---@field bootstrap_key string? 未完成初始化时，本次启动生成的注册凭据
---@field initialized boolean 平台是否已完成首次超管初始化（内存缓存）
---@field registration_open boolean 公开注册是否开放（内存缓存）
---@field sessions table<string, user_manager.Session> 按 session_id 索引的活跃登录会话
---@field tickets table<string, { session: string, kind: string, expires: integer }> 一次性连接票据
---@field permissions table<string, { system_role: string, app_admin_ids: string[]? }> 已登录账号的授权
---@field attempts table<string, table> 用户名对应的失败次数和到期时间
---@field rate_after integer
---@field rate_remaining integer
---@field resume_rate_after integer
---@field resume_rate_remaining integer
---@field dummy_salt string
---@field closed boolean
local Manager = class()
Manager.commands = {
    registration_status = true,
    login = true,
    http_auth = true,
    touch_sessions = true,
    platform_request = true,
}

local function db(command, ...)
    local code, result = rpc.call_no_timeout(".database", command, ...)
    assert(code == error_code.succ, "用户数据操作未确认")
    return result
end

local function random(length)
    return crypt.hexencode(credentials.random_bytes(length))
end

local function sha256_hex(value)
    return crypt.hexencode(credentials.sha256(value))
end

local function valid_token(value)
    return type(value) == "string" and #value == 64 and value:match("^%x+$") ~= nil
end

local function failure(message, code, retryable)
    return { ret = code or error_code.fail, error = { message = message, retryable = retryable == true } }
end

local function load_registration_open()
    local settings = db("find_one", "platform_settings", REGISTRATION)
    return settings ~= nil and settings.enabled == true
end

local function load_initialized()
    return db("find_one", ACCOUNT, { bootstrap = true }) ~= nil
end

local function permission_snapshot(doc)
    if not doc then return nil end
    return {
        system_role = doc.system_role,
        app_admin_ids = doc.app_admin_ids and table.copy(doc.app_admin_ids) or nil,
    }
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

local function hydrate_session(doc)
    return {
        id = doc._id,
        identity = { username = doc.username, user_id = doc.user_id },
        persistent = true,
        token_hash = doc.token_hash,
        previous_token_hash = doc.previous_token_hash,
        rotated_at = doc.rotated_at,
        grace_used = doc.grace_used == true,
        created_at = doc.created_at,
        last_used_at = doc.last_used_at,
        expires_at = doc.expires_at,
        absolute_expires_at = doc.absolute_expires_at,
    }
end

local function session_document(session)
    local doc = {
        _id = session.id,
        user_id = session.identity.user_id,
        username = session.identity.username,
        token_hash = session.token_hash,
        created_at = session.created_at,
        last_used_at = session.last_used_at,
        expires_at = session.expires_at,
        absolute_expires_at = session.absolute_expires_at,
    }
    if session.previous_token_hash then
        doc.previous_token_hash = session.previous_token_hash
        doc.rotated_at = session.rotated_at
        doc.grace_used = session.grace_used == true
    end
    return doc
end

function Manager:ctor()
    self.write_queue = queue()
    self.bootstrap_key = nil
    self.initialized = false
    self.registration_open = false
    self.sessions = {}
    self.tickets = {}
    self.permissions = {}
    self.attempts = {}
    self.rate_after, self.rate_remaining = 0, 0
    self.resume_rate_after, self.resume_rate_remaining = 0, 0
    self.dummy_salt = ""
    self.closed = false
end

function Manager:_sweep()
    local now_sec = os.time()
    local now_ticks = skynet.now()
    for id, session in pairs(self.sessions) do
        if session.expires_at <= now_sec or session.absolute_expires_at <= now_sec then
            self:_drop_session(id)
            rpc.send(".router", "session_expired", session.identity.username, id)
        end
    end
    for _, entries in ipairs({ self.tickets, self.attempts }) do
        for token, entry in pairs(entries) do
            if entry.expires <= now_ticks then entries[token] = nil end
        end
    end
end

function Manager:init()
    self.dummy_salt = credentials.random_bytes(16)
    self.initialized = load_initialized()
    self.registration_open = load_registration_open()
    if not self.initialized then
        self.bootstrap_key = random(32)
        log.info("user_manager", "bootstrap", "首次超管注册 key=%s", self.bootstrap_key)
    end
    log.info("user_manager", "init", "用户管理已就绪 bootstrap=%s", tostring(self.bootstrap_key ~= nil))
    skynet.fork(function()
        while not self.closed do
            skynet.sleep(6000)
            if self.closed then break end
            self.write_queue(self._sweep, self)
        end
    end)
end

function Manager:close()
    self.closed = true
    self.bootstrap_key = nil
    self.sessions, self.tickets, self.attempts, self.permissions = {}, {}, {}, {}
end

function Manager:registration_status()
    if not self.initialized then return { ret = error_code.succ, status = "setup_required" } end
    return { ret = error_code.succ, status = self.registration_open and "open" or "closed" }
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

function Manager:_admit_resume()
    local now = skynet.now()
    if now >= self.resume_rate_after then
        self.resume_rate_after, self.resume_rate_remaining = now + 1000, 120
    end
    if self.resume_rate_remaining == 0 then return false end
    self.resume_rate_remaining = self.resume_rate_remaining - 1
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

function Manager:_drop_session(session_id)
    self.sessions[session_id] = nil
    for ticket, entry in pairs(self.tickets) do
        if entry.session == session_id then self.tickets[ticket] = nil end
    end
end

function Manager:_revoke_session(session_id, username, notify_router, persistent)
    if persistent then db("delete_user_session", { _id = session_id }) end
    self:_drop_session(session_id)
    if notify_router then
        rpc.send(".router", "session_expired", username, session_id)
    end
end

function Manager:_evict_excess_sessions(user_id, created_id)
    local rows = db("find", SESSIONS, { user_id = user_id, _id = { ["$ne"] = created_id } })
    if #rows < MAX_PERSISTENT_SESSIONS then return end
    table.sort(rows, function(left, right)
        local left_time = left.last_used_at or left.created_at or 0
        local right_time = right.last_used_at or right.created_at or 0
        if left_time ~= right_time then return left_time < right_time end
        return tostring(left._id) < tostring(right._id)
    end)
    local remove_count = #rows - MAX_PERSISTENT_SESSIONS + 1
    for index = 1, remove_count do
        local row = rows[index]
        self:_revoke_session(row._id, row.username, true, true)
    end
end

function Manager:_issue_ticket(session_id, kind)
    local ticket = random(32)
    self.tickets[ticket] = { session = session_id, kind = kind, expires = skynet.now() + TICKET_TICKS }
    return ticket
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
    local first = not self.initialized
    local key = args.bootstrap_key
    if first then
        if not self.bootstrap_key or type(key) ~= "string" or not credentials.equals(self.bootstrap_key, key) then
            return nil, failure("请输入当前启动日志中的首次注册 key")
        end
    elseif (type(key) == "string" and key ~= "") or not self.registration_open then
        return nil, failure("首次注册已完成或公开注册未开放，请刷新注册状态")
    end
    local doc, err = self:_create(name, args.password, first)
    if doc then
        if first then
            self.initialized = true
            self.bootstrap_key = nil
        end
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

function Manager:_session(session_id)
    local session = self.sessions[session_id]
    local now = os.time()
    if session and session.expires_at > now and session.absolute_expires_at > now then return session end
end

function Manager:_consume_ticket(name, token, expected_kind)
    if not valid_token(token) then return end
    local entry = self.tickets[token]
    self.tickets[token] = nil
    if not entry or entry.kind ~= expected_kind or entry.expires <= skynet.now() then return end
    local session = self:_session(entry.session)
    if session and session.identity.username == name then
        return {
            ret = error_code.succ,
            identity = session.identity,
            session = session.id,
            permissions = permission_snapshot(self.permissions[session.identity.user_id]),
            expires_at = session.expires_at,
            absolute_expires_at = session.absolute_expires_at,
            persistent = session.persistent,
            agent = expected_kind == "agent",
        }
    end
end

function Manager:_remember_permissions(doc)
    self.permissions[doc.user_id] = permission_snapshot(doc)
end

-- 令牌前半段是会话独有的随机秘密，后半段每次恢复重新生成。
-- 只存前半段的摘要作主键，即可识别历次旧令牌，无需保存增长的历史列表。
local function token_session_id(token)
    return "sess-" .. sha256_hex(token:sub(1, 32))
end

function Manager:_find_token_session(token)
    local id = token_session_id(token)
    local session = self.sessions[id]
    if session and not session.persistent then return session end
    -- 轮换写入可能已提交但返回失败，恢复时以持久记录为准。
    local doc = db("find_one", SESSIONS, { _id = id })
    return doc and hydrate_session(doc)
end

function Manager:_resume_token(expected_username, raw_token, issue_host_ticket)
    if not self:_admit_resume() then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
    end
    if not valid_token(raw_token) then
        return failure("登录会话已过期，请重新登录")
    end
    local hash = sha256_hex(raw_token)
    local session = self:_find_token_session(raw_token)
    if not session then
        return failure("登录会话已过期，请重新登录")
    end
    if expected_username ~= nil and session.identity.username ~= expected_username then
        return failure("登录会话已过期，请重新登录")
    end
    local now = os.time()
    if now >= session.expires_at or now >= session.absolute_expires_at then
        self:_revoke_session(session.id, session.identity.username, true, session.persistent)
        return failure("登录会话已过期，请重新登录")
    end
    local matched_previous = session.token_hash ~= hash
    if matched_previous then
        local in_grace = session.previous_token_hash == hash and session.rotated_at ~= nil
            and (now - session.rotated_at) <= ROTATION_GRACE_SECONDS
            and not session.grace_used
        if not in_grace then
            log.info("user_manager", "session_reuse",
                "检测到已轮换令牌重放，吊销会话 user_id=%s session_id=%s",
                session.identity.user_id, session.id)
            self:_revoke_session(session.id, session.identity.username, true, session.persistent)
            return failure("登录状态异常，请重新登录")
        end
    end
    local doc = db("find_one", ACCOUNT, { _id = session.identity.username, user_id = session.identity.user_id })
    if not doc or not ROLES[doc.system_role] then
        self:_revoke_session(session.id, session.identity.username, true, session.persistent)
        return failure("账号不存在或状态无效")
    end
    self:_remember_permissions(doc)
    local new_token = raw_token:sub(1, 32) .. random(16)
    local new_hash = sha256_hex(new_token)
    local next_expires = session.persistent
        and math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
        or session.expires_at
    local updated = {
        id = session.id,
        identity = session.identity,
        persistent = session.persistent,
        token_hash = new_hash,
        previous_token_hash = hash,
        rotated_at = matched_previous and session.rotated_at or now,
        grace_used = matched_previous,
        created_at = session.created_at,
        last_used_at = now,
        expires_at = next_expires,
        absolute_expires_at = session.absolute_expires_at,
    }
    if session.persistent then
        local written = db("replace_user_session",
            { _id = session.id, token_hash = session.token_hash },
            session_document(updated))
        if written ~= 1 then
            return failure("登录会话正在更新，请重试", error_code.call_fail, true)
        end
    end
    self.sessions[updated.id] = updated
    if issue_host_ticket then
        return {
            ret = error_code.succ,
            identity = updated.identity,
            session = updated.id,
            ticket = self:_issue_ticket(updated.id, "host"),
            cookie_token = new_token,
            persistent = updated.persistent,
            max_age = updated.persistent and updated.absolute_expires_at - now or nil,
        }
    end
    return {
        ret = error_code.succ,
        identity = updated.identity,
        session = updated.id,
        permissions = permission_snapshot(doc),
        expires_at = updated.expires_at,
        absolute_expires_at = updated.absolute_expires_at,
        persistent = updated.persistent,
        resume_token = new_token,
    }
end

function Manager:_password_login(name, args, issue_host_ticket)
    local doc, err
    if args.registration then
        doc, err = self:_register(name, args.registration)
    elseif valid_password(args.password) then
        doc, err = self:_authenticate(name, args.password)
    else
        return failure("用户名或密码不正确")
    end
    if not doc then return err end
    local now = os.time()
    local persistent = args.remember_me == true
    local raw_token = random(32)
    local session_id = token_session_id(raw_token)
    local bound = identity(doc)
    local expires_at = persistent and (now + PERSISTENT_SLIDING_SECONDS) or (now + EPHEMERAL_SESSION_SECONDS)
    local absolute_expires_at = persistent and (now + PERSISTENT_MAX_SECONDS) or expires_at
    local session = {
        id = session_id,
        identity = bound,
        persistent = persistent,
        token_hash = sha256_hex(raw_token),
        previous_token_hash = nil,
        rotated_at = nil,
        grace_used = false,
        created_at = now,
        last_used_at = now,
        expires_at = expires_at,
        absolute_expires_at = absolute_expires_at,
    }
    if persistent then
        assert(db("insert_user_session", session_document(session)) == 1, "登录会话写入未确认")
        local ok, err = pcall(self._evict_excess_sessions, self, bound.user_id, session_id)
        if not ok then
            db("delete_user_session", { _id = session_id })
            error(err)
        end
    end
    self:_remember_permissions(doc)
    self.sessions[session_id] = session
    if issue_host_ticket then
        return {
            ret = error_code.succ,
            identity = bound,
            session = session_id,
            ticket = self:_issue_ticket(session_id, "host"),
            cookie_token = raw_token,
            persistent = persistent,
            max_age = persistent and (absolute_expires_at - now) or nil,
        }
    end
    return {
        ret = error_code.succ,
        identity = bound,
        session = session_id,
        permissions = permission_snapshot(doc),
        expires_at = expires_at,
        absolute_expires_at = absolute_expires_at,
        persistent = persistent,
        resume_token = raw_token,
    }
end

function Manager:_logout_session(session_id)
    local existing = self.sessions[session_id]
    if existing then
        self:_revoke_session(session_id, existing.identity.username, false, existing.persistent)
    else
        db("delete_user_session", { _id = session_id })
    end
    return { ret = error_code.succ }
end

function Manager:_logout_token(raw_token)
    if valid_token(raw_token) then
        local session = self.sessions[token_session_id(raw_token)] or self:_find_token_session(raw_token)
        if session then
            self:_revoke_session(session.id, session.identity.username, true, session.persistent)
        end
    end
    return { ret = error_code.succ }
end

function Manager:login(_, name, args)
    if args.agent_ticket then
        local resumed = self:_consume_ticket(name, args.agent_ticket, "agent")
        if resumed then return resumed end
        return failure("登录会话已过期，请重新登录")
    end
    if args.session_ticket then
        local resumed = self:_consume_ticket(name, args.session_ticket, "host")
        if resumed then return resumed end
        return failure("登录会话已过期，请重新登录")
    end
    if args.resume_token then
        return self.write_queue(self._resume_token, self, name, args.resume_token, false)
    end
    return self.write_queue(self._password_login, self, name, args, false)
end

function Manager:http_auth(_, action, args)
    args = type(args) == "table" and args or {}
    if action == "resume" then
        return self.write_queue(self._resume_token, self, nil, args.token, true)
    end
    if action == "logout" then
        return self.write_queue(self._logout_token, self, args.token)
    end
    if action ~= "login" and action ~= "register" then
        return failure("不支持的认证操作", error_code.invalid_param)
    end
    local name = usernames.normalize(args.username)
    if not name then
        return failure("用户名须为 1–32 个字符", error_code.invalid_param)
    end
    local payload = { remember_me = args.remember_me == true }
    if action == "register" then
        payload.registration = {
            password = args.password,
            bootstrap_key = args.bootstrap_key,
        }
    else
        payload.password = args.password
    end
    return self.write_queue(self._password_login, self, name, payload, true)
end

function Manager:_touch_sessions(touches)
    local updates = {}
    for _, item in ipairs(touches) do
        local session = self.sessions[item.id]
        local now = item.last_used_at
        if session and session.persistent and type(now) == "number"
            and now < session.absolute_expires_at and now < session.expires_at
            and now > session.last_used_at
        then
            local expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
            updates[#updates + 1] = { id = session.id, last_used_at = now, expires_at = expires }
        end
    end
    if #updates == 0 then return 0 end
    local ok, count = pcall(db, "touch_user_sessions", updates)
    if not ok then
        log.failure("user_manager", "touch_sessions", count)
        return 0
    end
    for _, item in ipairs(updates) do
        local session = self.sessions[item.id]
        if session then
            session.last_used_at = math.max(session.last_used_at, item.last_used_at)
            session.expires_at = math.max(session.expires_at, item.expires_at)
        end
    end
    return count
end

function Manager:touch_sessions(_, touches)
    if type(touches) ~= "table" or #touches == 0 then return 0 end
    return self.write_queue(self._touch_sessions, self, touches)
end

function Manager:_notify(target)
    rpc.send(".router", "user_permissions_changed", target._id, permission_snapshot(target))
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
        self.registration_open = args.enabled == true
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
        -- 写入结果不确定时尝试重读库内真实权限并同步，不清空缓存导致永久失权。
        local read_ok, fresh = pcall(db, "find_one", ACCOUNT, { _id = target._id })
        if read_ok and fresh then
            self:_remember_permissions(fresh)
            self:_notify(fresh)
        end
        error("权限写入未确认")
    end
    self:_remember_permissions(target)
    self:_notify(target)
    log.info("user_manager", "permission", "actor=%s user_id=%s request=%s", actor.user_id, target.user_id, name)
    return { ret = error_code.succ }
end

function Manager:_platform(session_id, name, args)
    local session = self:_session(session_id)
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
        return { ret = error_code.succ, enabled = self.registration_open }
    end
    return self:_manage(actor, name, args)
end

function Manager:platform_request(_, session_id, name, args)
    if name == "LoginLogoutReq" then
        return self.write_queue(self._logout_session, self, session_id)
    end
    if not self:_session(session_id) then return failure("登录会话已过期，请重新登录") end
    if name == "LoginAgentTicketReq" then
        return { ret = error_code.succ, ticket = self:_issue_ticket(session_id, "agent") }
    end
    return self.write_queue(self._platform, self, session_id, name, args)
end

return Manager
