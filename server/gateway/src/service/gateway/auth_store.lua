local class = require("class")
local skynet = require("skynet")
local queue = require("skynet.queue")
local crypto = require("helper.crypto")
local rpc = require("rpc")
local log = require("log")
local usernames = require("username")
local error_code = require("error_code")
local Frame = require("network.frame")
local names = require("k8s.names")
local Permissions = require("gateway.permissions")

local ACCOUNT = "user_accounts"
local SESSIONS = "user_sessions"
local REGISTRATION = { _id = "user_registration" }
local EPHEMERAL_SESSION_SECONDS = 24 * 60 * 60
local PERSISTENT_SLIDING_SECONDS = 7 * 24 * 60 * 60
local PERSISTENT_MAX_SECONDS = 30 * 24 * 60 * 60
local TEST_TICKET_TTL_SECONDS = 15 * 60
local TEST_SESSION_SECONDS = 2 * 60 * 60
local MAX_PENDING_TEST_TICKETS = 512
local TOUCH_MIN_INTERVAL_SECONDS = 60 * 60
local MAX_SESSIONS_PER_USER = 32
local MAX_AUTH_QUEUE_DEPTH = 64
local RESUME_RATE_LIMIT = 1200
local FAILURE_TICKS = 60 * 100
local ROLES = { user = true, admin = true, super_admin = true }
local APPS = { ["app-center"] = true }
local MAX_PERMISSION_APPS = 128

---@class gateway.OnlineSession
---@field id string 会话标识（不作为外部密钥传递）
---@field identity { username: string, user_id: string }
---@field persistent boolean 是否为持久化免登录会话
---@field token_hash string 有效不透明令牌的 SHA-256 十六进制摘要
---@field created_at integer 创建时间戳（Unix 秒）
---@field created_seq integer? 同秒创建单调序号
---@field last_used_at integer 最近活跃时间戳（Unix 秒）
---@field last_persisted_at integer 上次确认写库的时间戳（Unix 秒）
---@field expires_at integer 当前过期时间戳（Unix 秒）
---@field absolute_expires_at integer 绝对过期上限时间戳（Unix 秒）
---@field permissions { system_role: string, app_admin_ids: string[]? }? 缓存的用户权限快照
---@field test_scope { app_id: string, as_admin: boolean }? 限时单应用测试作用域（常规会话为 nil）
---@field count integer 绑定到此会话的活跃连接数

---@class gateway.AuthStore
---@field new fun(self: gateway.AuthStore, gateway: gateway.Gateway): gateway.AuthStore
---@field gateway gateway.Gateway
---@field write_queue function 串行确认账号、会话、授权和注册配置的修改
---@field bootstrap_key string? 未完成初始化时，本次启动生成的注册凭据
---@field initialized boolean 平台是否已完成首次超管初始化
---@field registration_open boolean 公开注册是否开放
---@field uncertain_bootstrap boolean 首次超管写入超时后待对账标记
---@field uncertain_registration boolean 公开注册开关写入超时后待对账标记
---@field dirty_permissions table<string, boolean> 权限写入超时后待回读对账的用户名集合
---@field sessions table<string, gateway.OnlineSession> 仅保存在线活跃会话，最后一条连接下线即移除
---@field test_tickets table<string, { user_id: string, username: string, app_id: string, as_admin: boolean, expires_at: integer, created_at: integer }> 15 分钟一次性测试会话票据
---@field session_seq integer 同秒创建会话的单调递增序号
---@field queue_depth integer 当前排队等待认证处理的请求数
---@field attempts table<string, { expires: integer, failures: integer }> 用户名对应的失败次数和到期时间（惰性清理）
---@field rate_after integer
---@field rate_remaining integer
---@field resume_rate_after integer
---@field resume_rate_remaining integer
---@field dummy_salt string
local AuthStore = class()

local function db(command, ...)
    local code, result = rpc.call(".database", command, ...)
    assert(code == error_code.succ, "用户数据操作未确认")
    return result
end

local function derive_password(password, salt)
    local code, derived = rpc.call_no_timeout(".scrypt", "derive", password, salt)
    assert(code == error_code.succ and type(derived) == "string", "密码校验服务不可用")
    return derived
end

local function valid_token(value)
    return type(value) == "string" and #value == 64 and value:match("^%x+$") ~= nil
end

local function valid_password(password)
    return type(password) == "string" and #password >= 6 and #password <= 256
end

local function failure(message, code, retryable)
    return { ret = code or error_code.fail, error = { message = message, retryable = retryable == true } }
end

local function token_session_id(hash)
    return "sess-" .. hash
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

local function normalize_test_scope(scope)
    if type(scope) ~= "table" or not Frame.valid_app(scope.app_id) then
        return nil
    end
    return {
        app_id = scope.app_id,
        as_admin = scope.as_admin == true,
    }
end

local function session_matches_scope(session, test_app_hash)
    if type(test_app_hash) == "string" and test_app_hash ~= "" then
        return type(session.test_scope) == "table"
            and names.app_hash(session.test_scope.app_id) == test_app_hash
    end
    return session.test_scope == nil
end

local function hydrate_session(doc)
    local persisted = doc.last_used_at or doc.created_at or 0
    return {
        id = doc._id,
        identity = { username = doc.username, user_id = doc.user_id },
        persistent = doc.persistent == true,
        token_hash = doc.token_hash,
        created_at = doc.created_at,
        last_used_at = persisted,
        last_persisted_at = persisted,
        expires_at = doc.expires_at,
        absolute_expires_at = doc.absolute_expires_at,
        test_scope = normalize_test_scope(doc.test_scope),
        count = 0,
    }
end

local function session_document(session)
    local doc = {
        _id = session.id,
        user_id = session.identity.user_id,
        username = session.identity.username,
        persistent = session.persistent == true,
        token_hash = session.token_hash,
        created_at = session.created_at,
        created_seq = session.created_seq,
        last_used_at = session.last_used_at,
        expires_at = session.expires_at,
        absolute_expires_at = session.absolute_expires_at,
    }
    if session.test_scope then
        doc.test_scope = {
            app_id = session.test_scope.app_id,
            as_admin = session.test_scope.as_admin == true,
        }
    end
    return doc
end

function AuthStore:ctor(gateway)
    self.gateway = gateway
    self.write_queue = queue()
    self.bootstrap_key = nil
    self.initialized = false
    self.registration_open = false
    self.uncertain_bootstrap = false
    self.uncertain_registration = false
    self.dirty_permissions = {}
    self.sessions = {}
    self.test_tickets = {}
    self.session_seq = 0
    self.queue_depth = 0
    self.attempts = {}
    self.rate_after, self.rate_remaining = 0, 0
    self.resume_rate_after, self.resume_rate_remaining = 0, 0
    self.dummy_salt = ""
end

function AuthStore:init()
    self.dummy_salt = crypto.random_bytes(16)
    self.initialized = load_initialized()
    self.registration_open = load_registration_open()
    if not self.initialized then
        self.bootstrap_key = crypto.random_hex(32)
        log.info("gateway.auth", "bootstrap", "首次超管注册 key=%s", self.bootstrap_key)
    end
    log.info("gateway.auth", "init", "用户认证模块已就绪 bootstrap=%s", tostring(self.bootstrap_key ~= nil))
end

---正常关服前原子取走在线会话集合（同步无让出），随后统一刷新持久化会话离线时间。
function AuthStore:flush_sessions(sessions)
    self.bootstrap_key = nil
    local now = os.time()
    for id, session in pairs(sessions) do
        if session.persistent and now < session.absolute_expires_at then
            local next_expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
            local ok, err = pcall(db, "touch_user_session", session.id, now, next_expires)
            if not ok then
                log.failure("gateway.auth", "close_touch session=" .. id, err)
            end
        end
    end
end

function AuthStore:take_active_sessions()
    local snapshot = self.sessions
    self.sessions = {}
    return snapshot
end

function AuthStore:_reconcile_bootstrap()
    if not self.uncertain_bootstrap then return end
    if load_initialized() then
        self.initialized = true
        self.bootstrap_key = nil
    end
    self.uncertain_bootstrap = false
end

function AuthStore:_reconcile_registration()
    if not self.uncertain_registration then return end
    self.registration_open = load_registration_open()
    self.uncertain_registration = false
end

function AuthStore:_reconcile_permissions_locked(username)
    if not self.dirty_permissions[username] then return true end
    local fresh = db("find_one", ACCOUNT, { _id = username })
    if fresh then
        self:_sync_permissions(fresh)
    end
    self.dirty_permissions[username] = nil
    return true
end

---@param username string
---@return boolean
function AuthStore:has_dirty_permissions(username)
    return self.dirty_permissions[username] == true
end

---@param username string
---@return boolean
function AuthStore:reconcile_permissions(username)
    if not self.dirty_permissions[username] then return true end
    local ok, err = pcall(self.write_queue, function()
        return self:_reconcile_permissions_locked(username)
    end)
    if not ok then
        log.failure("gateway.auth", "reconcile_permissions user=" .. tostring(username), err)
        return false
    end
    return true
end

function AuthStore:_registration_status()
    self:_reconcile_bootstrap()
    self:_reconcile_registration()
    if not self.initialized then return { ret = error_code.succ, status = "setup_required" } end
    return { ret = error_code.succ, status = self.registration_open and "open" or "closed" }
end

function AuthStore:_can_attempt_password(username)
    local now = skynet.now()
    local entry = self.attempts[username]
    if entry and entry.expires <= now then
        self.attempts[username] = nil
        return true
    end
    return not (entry and entry.failures >= 8)
end

function AuthStore:_admit_password(username)
    if not self:_can_attempt_password(username) then return false end
    local now = skynet.now()
    if now >= self.rate_after then
        self.rate_after, self.rate_remaining = now + 1000, 48
    end
    if self.rate_remaining == 0 then return false end
    self.rate_remaining = self.rate_remaining - 1
    return true
end

-- 按来源 IP 的细粒度限流由部署前方的外部反向代理承担；此处保留宽松全局兜底，防止海量冷连接/假令牌打满认证队列。
function AuthStore:_admit_resume()
    local now = skynet.now()
    if now >= self.resume_rate_after then
        self.resume_rate_after, self.resume_rate_remaining = now + 1000, RESUME_RATE_LIMIT
    end
    if self.resume_rate_remaining == 0 then return false end
    self.resume_rate_remaining = self.resume_rate_remaining - 1
    return true
end

function AuthStore:_password_failure(username)
    local now = skynet.now()
    for name, item in pairs(self.attempts) do
        if item.expires <= now then self.attempts[name] = nil end
    end
    local entry = self.attempts[username]
    if not entry then
        entry = { expires = now + FAILURE_TICKS, failures = 0 }
        self.attempts[username] = entry
    end
    entry.failures = entry.failures + 1
end

---@param session_id string
---@return boolean
function AuthStore:is_session_active(session_id)
    return self.sessions[session_id] ~= nil
end

---@param session_id string
---@return gateway.OnlineSession?
function AuthStore:get_online_session(session_id)
    return self.sessions[session_id]
end

---为通用应用 HTTP 通道解析当前已通过 WebSocket 在线的会话（纯内存直查，零 DB 查询、零限流消耗、不改引用计数）。
---仅当该用户存在脏权限标记时按需回读对账；测试会话撤权后立刻返回 403。
---@param raw_token string
---@param test_app_hash string?
---@return table? resolved
---@return integer? status
---@return string? message
function AuthStore:resolve_http_session(raw_token, test_app_hash)
    local expired_msg = test_app_hash and "测试会话已失效，请回应用中心重新打开测试版" or "登录会话已过期，请重新登录"
    if not valid_token(raw_token) then
        return nil, 401, expired_msg
    end
    local hash = crypto.sha256_hex(raw_token)
    local session_id = token_session_id(hash)
    local online = self.sessions[session_id]
    if not online or not crypto.equals(online.token_hash, hash)
        or not session_matches_scope(online, test_app_hash)
        or os.time() >= online.absolute_expires_at then
        return nil, 401, expired_msg
    end
    local username = online.identity.username
    local user = self.gateway.users[username]
    if not user then
        return nil, 401, expired_msg
    end
    local has_active_ws = false
    for _, connection in pairs(user.connections) do
        if connection.session_id == session_id and not connection.detached then
            has_active_ws = true
            break
        end
    end
    if not has_active_ws then
        return nil, 401, expired_msg
    end
    if self.dirty_permissions[username] then
        if not self:reconcile_permissions(username) then
            return nil, 503, "用户权限尚未同步，请稍后重试"
        end
        if self.sessions[session_id] ~= online or not self.gateway.users[username] then
            return nil, 401, expired_msg
        end
    end
    local permissions = self.gateway:user_permissions(username) or online.permissions
    if type(online.test_scope) == "table"
        and not Permissions.can_access_test_slot(permissions, online.test_scope.app_id) then
        return nil, 403, "当前用户已失去该应用管理权限，测试会话已失效"
    end
    return {
        session = online,
        identity = online.identity,
        permissions = permissions,
        test_scope = online.test_scope,
    }
end

function AuthStore:_revoke_session(session_id, username)
    db("delete_user_session", { _id = session_id })
    local online = self.sessions[session_id]
    self.sessions[session_id] = nil
    local name = username or (online and online.identity.username)
    if name then
        self.gateway:close_session_connections(name, session_id, "登录会话已过期，请重新登录")
    end
end

---单账号按常规会话与测试会话分开维护 32 条会话配额，避免打开测试子域挤掉主域正式登录。
function AuthStore:_evict_excess_sessions(user_id, created_id, is_test)
    local rows = db("find", SESSIONS, {
        user_id = user_id,
        _id = { ["$ne"] = created_id },
    })
    local now = os.time()
    local active = {}
    local target_test = is_test == true
    for _, row in ipairs(rows) do
        local row_test = type(row.test_scope) == "table"
        if row_test == target_test then
            local online = self.sessions[row._id]
            local expired = not online and ((row.expires_at or 0) <= now or (row.absolute_expires_at or 0) <= now)
            if expired then
                self:_revoke_session(row._id, row.username)
            else
                active[#active + 1] = row
            end
        end
    end
    if #active < MAX_SESSIONS_PER_USER then return end
    table.sort(active, function(left, right)
        local left_online = self.sessions[left._id] ~= nil
        local right_online = self.sessions[right._id] ~= nil
        if left_online ~= right_online then return not left_online end
        local left_used = left.last_used_at or left.created_at or 0
        local right_used = right.last_used_at or right.created_at or 0
        if left_used ~= right_used then return left_used < right_used end
        local left_time = left.created_at or 0
        local right_time = right.created_at or 0
        if left_time ~= right_time then return left_time < right_time end
        local left_seq = left.created_seq or 0
        local right_seq = right.created_seq or 0
        if left_seq ~= right_seq then return left_seq < right_seq end
        return tostring(left._id) < tostring(right._id)
    end)
    local remove_count = #active - MAX_SESSIONS_PER_USER + 1
    for index = 1, remove_count do
        local row = active[index]
        self:_revoke_session(row._id, row.username)
    end
end

function AuthStore:_create_account(name, password, first)
    if not valid_password(password) then return nil, failure("密码长度须为 6–256 字节", error_code.invalid_param) end
    if not self:_admit_password(name) then return nil, failure("尝试过于频繁，请稍后重试", error_code.server_busy, true) end
    if db("find_one", ACCOUNT, { _id = name }) then
        return nil, failure("用户名已存在，请登录或选择其他用户名")
    end
    local salt = crypto.random_bytes(16)
    local derived = derive_password(password, salt)
    local doc = {
        _id = name,
        user_id = "user-" .. crypto.random_hex(16),
        system_role = first and "super_admin" or "user",
        password_salt = crypto.hex_encode(salt),
        password_hash = crypto.hex_encode(derived),
    }
    if first then doc.bootstrap = true end
    local ok, inserted = pcall(db, "insert_user_account", doc)
    if not ok then
        if first then
            self.uncertain_bootstrap = true
        end
        log.failure("gateway.auth", "create_account user=" .. name, inserted)
        return nil, failure("账号创建结果未确认，请刷新状态或稍后尝试登录", error_code.call_fail, true)
    end
    if not inserted then
        if first then
            self.uncertain_bootstrap = true
            pcall(self._reconcile_bootstrap, self)
        end
        return nil, failure("账号已存在或首次注册已完成，请刷新注册状态")
    end
    return doc
end

function AuthStore:_register(name, args)
    self:_reconcile_bootstrap()
    self:_reconcile_registration()
    local first = not self.initialized
    local key = args.bootstrap_key
    if first then
        if not self.bootstrap_key or type(key) ~= "string" or not crypto.equals(self.bootstrap_key, key) then
            return nil, failure("请输入当前启动日志中的首次注册 key")
        end
    elseif (type(key) == "string" and key ~= "") or not self.registration_open then
        return nil, failure("首次注册已完成或公开注册未开放，请刷新注册状态")
    end
    local doc, err = self:_create_account(name, args.password, first)
    if doc then
        if first then
            self.initialized = true
            self.bootstrap_key = nil
        end
        log.info("gateway.auth", "register", "user_id=%s first=%s", doc.user_id, tostring(first))
    end
    return doc, err
end

function AuthStore:_authenticate(name, password)
    if not self:_admit_password(name) then return nil, failure("尝试过于频繁，请稍后重试", error_code.server_busy, true) end
    local doc = db("find_one", ACCOUNT, { _id = name })
    local salt = doc and crypto.hex_decode(doc.password_salt) or self.dummy_salt
    local hash = derive_password(password, salt)
    if not doc or not crypto.equals(hash, crypto.hex_decode(doc.password_hash)) then
        self:_password_failure(name)
        return nil, failure("用户名或密码不正确")
    end
    self.attempts[name] = nil
    return doc
end

function AuthStore:_issue_session(doc, persistent, test_scope)
    local now = os.time()
    local raw_token = crypto.random_hex(32)
    local token_hash = crypto.sha256_hex(raw_token)
    local session_id = token_session_id(token_hash)
    local bound = identity(doc)
    local normalized_scope = normalize_test_scope(test_scope)
    local is_test = normalized_scope ~= nil
    local effective_persistent = not is_test and persistent == true
    local expires_at = is_test and (now + TEST_SESSION_SECONDS)
        or (effective_persistent and (now + PERSISTENT_SLIDING_SECONDS) or (now + EPHEMERAL_SESSION_SECONDS))
    local absolute_expires_at = is_test and expires_at
        or (effective_persistent and (now + PERSISTENT_MAX_SECONDS) or expires_at)
    self.session_seq = (self.session_seq or 0) + 1
    local session = {
        id = session_id,
        identity = bound,
        persistent = effective_persistent,
        token_hash = token_hash,
        created_at = now,
        created_seq = self.session_seq,
        last_used_at = now,
        last_persisted_at = now,
        expires_at = expires_at,
        absolute_expires_at = absolute_expires_at,
        test_scope = normalized_scope,
    }
    assert(db("insert_user_session", session_document(session)) == 1, "登录会话写入未确认")
    local ok, evict_err = pcall(self._evict_excess_sessions, self, bound.user_id, session_id, is_test)
    if not ok then
        local del_ok, del_err = pcall(db, "delete_user_session", { _id = session_id })
        if not del_ok then
            log.failure("gateway.auth", "rollback session=" .. session_id, del_err)
        end
        error(evict_err)
    end
    return {
        ret = error_code.succ,
        identity = bound,
        session = session_id,
        token = raw_token,
        persistent = effective_persistent,
        max_age = (is_test or effective_persistent) and (absolute_expires_at - now) or nil,
        test_scope = normalized_scope,
    }
end

function AuthStore:_password_login(name, args)
    local doc, err
    if args.registration then
        doc, err = self:_register(name, args.registration)
    elseif valid_password(args.password) then
        doc, err = self:_authenticate(name, args.password)
    else
        return failure("用户名或密码不正确")
    end
    if not doc then return err end
    return self:_issue_session(doc, args.remember_me == true)
end

function AuthStore:_find_session_doc(hash)
    local id = token_session_id(hash)
    local online = self.sessions[id]
    if online then return online, true end
    local doc = db("find_one", SESSIONS, { _id = id })
    return doc and hydrate_session(doc) or nil, false
end

function AuthStore:_resume_token(raw_token, test_app_hash)
    local expired_msg = test_app_hash and "测试会话已失效，请回应用中心重新打开测试版" or "登录会话已过期，请重新登录"
    if not valid_token(raw_token) then
        return failure(expired_msg)
    end
    if not self:_admit_resume() then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
    end
    local hash = crypto.sha256_hex(raw_token)
    local session, is_online = self:_find_session_doc(hash)
    if not session or not crypto.equals(session.token_hash, hash) then
        return failure(expired_msg)
    end
    if not session_matches_scope(session, test_app_hash) then
        return failure(expired_msg)
    end
    local now = os.time()
    if now >= session.absolute_expires_at or (not is_online and now >= session.expires_at) then
        self:_revoke_session(session.id, session.identity.username)
        return failure(expired_msg)
    end
    local doc = db("find_one", ACCOUNT, { _id = session.identity.username, user_id = session.identity.user_id })
    if not doc or not ROLES[doc.system_role] then
        self:_revoke_session(session.id, session.identity.username)
        return failure("账号不存在或状态无效")
    end
    if type(session.test_scope) == "table"
        and not Permissions.can_access_test_slot(permission_snapshot(doc), session.test_scope.app_id) then
        self:_revoke_session(session.id, session.identity.username)
        return failure(expired_msg)
    end
    return {
        ret = error_code.succ,
        identity = session.identity,
        session = session.id,
        persistent = session.persistent,
        test_scope = session.test_scope,
    }
end

function AuthStore:_logout_token(raw_token, test_app_hash)
    if valid_token(raw_token) then
        local hash = crypto.sha256_hex(raw_token)
        local session = self:_find_session_doc(hash)
        if session and crypto.equals(session.token_hash, hash)
            and session_matches_scope(session, test_app_hash) then
            self:_revoke_session(session.id, session.identity.username)
        end
    end
    return { ret = error_code.succ }
end

function AuthStore:_redeem_test_ticket(raw_ticket, test_app_hash)
    if not valid_token(raw_ticket) or type(test_app_hash) ~= "string" or #test_app_hash ~= 12 then
        return failure("测试链接无效或已失效，请回应用中心重新打开测试版")
    end
    if not self:_admit_resume() then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
    end
    local ticket_hash = crypto.sha256_hex(raw_ticket)
    local entry = self.test_tickets[ticket_hash]
    -- 严格一次性消费：只要命中立即作废，防止重放。
    self.test_tickets[ticket_hash] = nil
    local now = os.time()
    if not entry or now >= entry.expires_at then
        return failure("测试链接已过期或已使用，请回应用中心重新打开测试版")
    end
    if names.app_hash(entry.app_id) ~= test_app_hash then
        return failure("测试票据与当前测试子域不匹配")
    end
    local doc = db("find_one", ACCOUNT, { _id = entry.username, user_id = entry.user_id })
    if not doc or not ROLES[doc.system_role] then
        return failure("账号不存在或状态无效")
    end
    if not Permissions.can_access_test_slot(permission_snapshot(doc), entry.app_id) then
        return failure("应用管理权限已收回，测试链接已失效")
    end
    return self:_issue_session(doc, false, {
        app_id = entry.app_id,
        as_admin = entry.as_admin == true,
    })
end

function AuthStore:_enqueue_auth(fn, ...)
    if self.queue_depth >= MAX_AUTH_QUEUE_DEPTH then
        return failure("认证服务繁忙，请稍后重试", error_code.server_busy, true)
    end
    self.queue_depth = self.queue_depth + 1
    local args = table.pack(...)
    local ok, result = pcall(self.write_queue, function()
        return fn(self, table.unpack(args, 1, args.n))
    end)
    self.queue_depth = self.queue_depth - 1
    if not ok then error(result, 0) end
    return result
end

---WebSocket Upgrade 阶段按令牌鉴权并登记在线会话；上线时若距上次续期超过 1 小时顺手刷新库内过期时间。
---未命中在线内存会话的冷连接和伪造令牌先经过 _admit_resume 限流，防止占满认证队列。
---@param raw_token string
---@param test_app_hash string?
---@return table
function AuthStore:open_connection(raw_token, test_app_hash)
    local expired_msg = test_app_hash and "测试会话已失效，请回应用中心重新打开测试版" or "登录会话已过期，请重新登录"
    if not valid_token(raw_token) then
        return failure(expired_msg)
    end
    local hash = crypto.sha256_hex(raw_token)
    local session_id = token_session_id(hash)
    local online = self.sessions[session_id]
    if online and crypto.equals(online.token_hash, hash)
        and session_matches_scope(online, test_app_hash)
        and os.time() < online.absolute_expires_at
        and not self.dirty_permissions[online.identity.username] then
        online.count = online.count + 1
        return {
            ret = error_code.succ,
            session = online,
            identity = online.identity,
            permissions = self.gateway:user_permissions(online.identity.username) or online.permissions,
        }
    end
    if not self:_admit_resume() then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
    end
    local ok, result = pcall(self._enqueue_auth, self, self._open_connection, raw_token, test_app_hash)
    if not ok then
        log.failure("gateway.auth", "open_connection", result)
        return failure("暂时无法确认用户身份", error_code.call_fail, true)
    end
    return result
end

function AuthStore:_open_connection(raw_token, test_app_hash)
    local expired_msg = test_app_hash and "测试会话已失效，请回应用中心重新打开测试版" or "登录会话已过期，请重新登录"
    local hash = crypto.sha256_hex(raw_token)
    local session_id = token_session_id(hash)
    local now = os.time()
    local online = self.sessions[session_id]
    if online then
        if not crypto.equals(online.token_hash, hash) or not session_matches_scope(online, test_app_hash) then
            return failure(expired_msg)
        end
        if now >= online.absolute_expires_at then
            return failure(expired_msg)
        end
        self:_reconcile_permissions_locked(online.identity.username)
        if self.sessions[session_id] ~= online then
            return failure(expired_msg)
        end
        online.count = online.count + 1
        return {
            ret = error_code.succ,
            session = online,
            identity = online.identity,
            permissions = self.gateway:user_permissions(online.identity.username) or online.permissions,
        }
    end
    local doc = db("find_one", SESSIONS, { _id = session_id })
    if not doc or not crypto.equals(doc.token_hash, hash) then
        return failure(expired_msg)
    end
    local session = hydrate_session(doc)
    if not session_matches_scope(session, test_app_hash) then
        return failure(expired_msg)
    end
    if now >= session.expires_at or now >= session.absolute_expires_at then
        self:_revoke_session(session.id, session.identity.username)
        return failure(expired_msg)
    end
    local account_doc = db("find_one", ACCOUNT, { _id = session.identity.username, user_id = session.identity.user_id })
    if not account_doc or not ROLES[account_doc.system_role] then
        self:_revoke_session(session.id, session.identity.username)
        return failure("账号不存在或状态无效")
    end
    local permissions = permission_snapshot(account_doc)
    if type(session.test_scope) == "table"
        and not Permissions.can_access_test_slot(permissions, session.test_scope.app_id) then
        self:_revoke_session(session.id, session.identity.username)
        return failure(expired_msg)
    end
    self.dirty_permissions[session.identity.username] = nil
    if session.persistent and now - session.last_persisted_at >= TOUCH_MIN_INTERVAL_SECONDS then
        local next_expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
        db("touch_user_session", session.id, now, next_expires)
        session.last_used_at = now
        session.last_persisted_at = now
        session.expires_at = math.max(session.expires_at, next_expires)
    end
    session.permissions = permissions
    session.count = 1
    self.sessions[session_id] = session
    return {
        ret = error_code.succ,
        session = session,
        identity = session.identity,
        permissions = session.permissions,
    }
end

---连接断开时扣减会话引用；最后一条连接下线如需刷新库内过期时间，先在内存中保留计数为 0 的会话直至写库返回再删除，
---防止连续在线超过 7 天时闪断重连读到旧过期时间误删合法会话，同时避免阻塞全局 write_queue。
---@param session_id string
---@param skip_touch boolean?
function AuthStore:close_connection(session_id, skip_touch)
    local session = self.sessions[session_id]
    if not session then return end
    if session.count > 0 then
        session.count = session.count - 1
    end
    if session.count > 0 then return end
    local now = os.time()
    local should_touch = not skip_touch
        and session.persistent
        and now < session.absolute_expires_at
        and now - session.last_persisted_at >= TOUCH_MIN_INTERVAL_SECONDS
    if not should_touch then
        if self.sessions[session_id] == session and session.count == 0 then
            self.sessions[session_id] = nil
        end
        return
    end
    local next_expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
    local ok, err = pcall(db, "touch_user_session", session.id, now, next_expires)
    if ok then
        session.last_used_at = math.max(session.last_used_at or 0, now)
        session.last_persisted_at = math.max(session.last_persisted_at or 0, now)
        session.expires_at = math.max(session.expires_at or 0, next_expires)
    else
        log.failure("gateway.auth", "disconnect_touch session=" .. session.id, err)
    end
    if self.sessions[session_id] == session and session.count == 0 then
        self.sessions[session_id] = nil
    end
end

---@param action string
---@param args table?
---@return table
function AuthStore:http_auth(action, args)
    args = type(args) == "table" and args or {}
    if action == "status" then
        if self.uncertain_bootstrap or self.uncertain_registration then
            return self:_enqueue_auth(self._registration_status)
        end
        return self:_registration_status()
    end
    if action == "resume" then
        if not valid_token(args.token) then
            return failure(args.test_app_hash and "测试会话已失效，请回应用中心重新打开测试版" or "登录会话已过期，请重新登录")
        end
        return self:_enqueue_auth(self._resume_token, args.token, args.test_app_hash)
    end
    if action == "logout" then
        if not valid_token(args.token) then
            return { ret = error_code.succ }
        end
        return self:_enqueue_auth(self._logout_token, args.token, args.test_app_hash)
    end
    if action == "test_ticket" then
        return self:_enqueue_auth(self._redeem_test_ticket, args.ticket, args.test_app_hash)
    end
    if action ~= "login" and action ~= "register" then
        return failure("不支持的认证操作", error_code.invalid_param)
    end
    local name = usernames.normalize(args.username)
    if not name then
        return failure("用户名须为 1–32 个字符", error_code.invalid_param)
    end
    if not valid_password(args.password) then
        if action == "register" then
            return failure("密码长度须为 6–256 字节", error_code.invalid_param)
        end
        return failure("用户名或密码不正确")
    end
    if not self:_can_attempt_password(name) then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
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
    return self:_enqueue_auth(self._password_login, name, payload)
end

local function valid_manageable_app(app_id)
    return type(app_id) == "string"
        and (APPS[app_id] or (Frame.valid_app(app_id) and not Frame.is_reserved_app(app_id)))
end

local function normalize_app_set(list, label)
    if list == nil then return {} end
    if type(list) ~= "table" then
        return nil, failure(label .. "格式无效", error_code.invalid_param)
    end
    if #list > MAX_PERMISSION_APPS then
        return nil, failure(label .. "数量超过单次上限（" .. MAX_PERMISSION_APPS .. "）", error_code.invalid_param)
    end
    local seen = {}
    local sorted = {}
    for index, app_id in ipairs(list) do
        if not valid_manageable_app(app_id) then
            return nil, failure("应用权限项无效：" .. tostring(app_id), error_code.invalid_param)
        end
        if seen[app_id] then
            return nil, failure("应用权限项重复：" .. app_id, error_code.invalid_param)
        end
        seen[app_id] = true
        sorted[index] = app_id
    end
    table.sort(sorted)
    return sorted
end

local function same_string_list(left, right)
    if #left ~= #right then return false end
    for index = 1, #left do
        if left[index] ~= right[index] then return false end
    end
    return true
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
    if not valid_manageable_app(app_id) then
        return failure("此应用未开放管理员授权", error_code.invalid_param)
    end
    if type(enabled) ~= "boolean" then return failure("请选择授予或收回权限", error_code.invalid_param) end
    local grants = {}
    for _, id in ipairs(target.app_admin_ids or {}) do
        if id ~= app_id then grants[#grants + 1] = id end
    end
    if enabled then grants[#grants + 1] = app_id end
    table.sort(grants)
    target.app_admin_ids = #grants > 0 and grants or nil
end

---内部集群 RPC：立项批准后由 App Center 授予申请者该应用的初始管理员权限（不经客户端协议）。
---@param user_id string
---@param app_id string
---@return boolean ok, string? err
function AuthStore:grant_app_admin(user_id, app_id)
    if type(user_id) ~= "string" or user_id == "" then
        return false, "缺少用户标识"
    end
    if not Frame.valid_app(app_id) or Frame.is_reserved_app(app_id) then
        return false, "应用 ID 无效"
    end
    local ok, result, detail = pcall(self.write_queue, function()
        local target = db("find_one", ACCOUNT, { user_id = user_id })
        if not target or not ROLES[target.system_role] then
            return false, "目标用户账号不存在或状态无效"
        end
        for _, granted in ipairs(target.app_admin_ids or {}) do
            if granted == app_id then
                return true
            end
        end
        local err = apply_app(target, app_id, true)
        if err then
            return false, err.error and err.error.message or "授予应用管理员失败"
        end
        local written_ok, written = pcall(db, "replace_one", ACCOUNT, { _id = target._id }, target)
        if not written_ok or written ~= 1 then
            self.dirty_permissions[target._id] = true
            return false, "应用管理员权限写入未确认，请重试"
        end
        self.dirty_permissions[target._id] = nil
        self:_sync_permissions(target)
        log.info("gateway.auth", "grant_app_admin", "user_id=%s app_id=%s", target.user_id, app_id)
        return true
    end)
    if not ok then
        log.failure("gateway.auth", "grant_app_admin user_id=" .. tostring(user_id), result)
        return false, "授予应用管理员失败"
    end
    return result, detail
end

---内部集群 RPC：应用彻底下架时收回全部用户的该应用管理员权限，并关闭对应测试会话。
---@param app_id string
---@return boolean ok, string? err
function AuthStore:revoke_all_app_admins(app_id)
    if not Frame.valid_app(app_id) or Frame.is_reserved_app(app_id) then
        return false, "应用 ID 无效"
    end
    local ok, result, detail = pcall(self.write_queue, function()
        local affected = db("find", ACCOUNT, { app_admin_ids = app_id })
        for _, target in ipairs(affected or {}) do
            local err = apply_app(target, app_id, false)
            if not err then
                local written_ok, written = pcall(db, "replace_one", ACCOUNT, { _id = target._id }, target)
                if not written_ok or written ~= 1 then
                    self.dirty_permissions[target._id] = true
                    return false, "应用管理员权限回收未确认，请重试"
                end
                self.dirty_permissions[target._id] = nil
                self:_sync_permissions(target)
            end
        end
        -- 即使已下架应用的测试会话属于超管，也一并吊销对应测试票据与测试会话。
        for ticket_hash, item in pairs(self.test_tickets) do
            if item.app_id == app_id then
                self.test_tickets[ticket_hash] = nil
            end
        end
        local doomed = {}
        for sid, online in pairs(self.sessions) do
            if type(online.test_scope) == "table" and online.test_scope.app_id == app_id then
                doomed[#doomed + 1] = online
            end
        end
        for _, online in ipairs(doomed) do
            self.sessions[online.id] = nil
            self.gateway:close_session_connections(online.identity.username, online.id, "应用已下架，测试会话已关闭")
        end
        local del_ok, del_err = pcall(db, "delete_user_session", { ["test_scope.app_id"] = app_id })
        if not del_ok then
            log.failure("gateway.auth", "revoke_all_app_admins delete_sessions app_id=" .. tostring(app_id), del_err)
        end
        log.info("gateway.auth", "revoke_all_app_admins", "app_id=%s count=%d", app_id, #(affected or {}))
        return true
    end)
    if not ok then
        log.failure("gateway.auth", "revoke_all_app_admins app_id=" .. tostring(app_id), result)
        return false, "回收应用管理员权限失败"
    end
    return result, detail
end

---内部集群 RPC：查询指定用户的系统角色与目标应用管理员权限。
---@param user_id string
---@param app_id string?
---@return table
function AuthStore:check_app_admin(user_id, app_id)
    if type(user_id) ~= "string" or user_id == "" then
        return { ok = false, is_app_admin = false, is_center_admin = false }
    end
    local ok, doc = pcall(db, "find_one", ACCOUNT, { user_id = user_id })
    if not ok or not doc or not ROLES[doc.system_role] then
        return { ok = false, is_app_admin = false, is_center_admin = false }
    end
    local is_super = doc.system_role == "super_admin"
    local is_center_admin = is_super
    local is_app_admin = is_super
    for _, granted in ipairs(doc.app_admin_ids or {}) do
        if granted == "app-center" then is_center_admin = true end
        if app_id and granted == app_id then is_app_admin = true end
    end
    return {
        ok = true,
        username = doc._id,
        user_id = doc.user_id,
        system_role = doc.system_role,
        is_app_admin = is_app_admin,
        is_center_admin = is_center_admin,
    }
end

---内部集群 RPC：签发 15 分钟一次性测试会话票据（仅绑定单应用与指定视角）。
---@param opts { user_id: string, username: string?, app_id: string, as_admin?: boolean }
---@return table
function AuthStore:issue_test_ticket(opts)
    if type(opts) ~= "table" or type(opts.user_id) ~= "string" or opts.user_id == ""
        or opts.user_id:find("%z") or not utf8.len(opts.user_id)
        or not Frame.valid_app(opts.app_id) or Frame.is_reserved_app(opts.app_id)
        or (opts.as_admin ~= nil and type(opts.as_admin) ~= "boolean") then
        return { ok = false, error = "签发测试会话票据参数无效" }
    end
    local as_admin = true
    if opts.as_admin ~= nil then
        as_admin = opts.as_admin
    end
    local ok, res = pcall(self.write_queue, function()
        local doc = db("find_one", ACCOUNT, { user_id = opts.user_id })
        if not doc or not ROLES[doc.system_role] then
            return { ok = false, error = "账号不存在或状态无效" }
        end
        local now = os.time()
        local count = 0
        local oldest_key, oldest_at = nil, nil
        for key, item in pairs(self.test_tickets) do
            if now >= item.expires_at then
                self.test_tickets[key] = nil
            else
                count = count + 1
                if not oldest_at or item.created_at < oldest_at then
                    oldest_key, oldest_at = key, item.created_at
                end
            end
        end
        if count >= MAX_PENDING_TEST_TICKETS and oldest_key then
            self.test_tickets[oldest_key] = nil
        end
        local raw_ticket = crypto.random_hex(32)
        local ticket_hash = crypto.sha256_hex(raw_ticket)
        self.test_tickets[ticket_hash] = {
            user_id = doc.user_id,
            username = doc._id,
            app_id = opts.app_id,
            as_admin = as_admin,
            created_at = now,
            expires_at = now + TEST_TICKET_TTL_SECONDS,
        }
        return { ok = true, ticket = raw_ticket, expires_in = TEST_TICKET_TTL_SECONDS }
    end)
    if not ok then
        log.failure("gateway.auth", "issue_test_ticket app=" .. tostring(opts.app_id), res)
        return { ok = false, error = "签发测试会话票据失败" }
    end
    return res
end

function AuthStore:_sync_permissions(doc)
    local updated = permission_snapshot(doc)
    local revoked_test_sessions = {}
    for _, online in pairs(self.sessions) do
        if online.identity.username == doc._id then
            online.permissions = updated
            if type(online.test_scope) == "table"
                and not Permissions.can_access_test_slot(updated, online.test_scope.app_id) then
                revoked_test_sessions[#revoked_test_sessions + 1] = online
            end
        end
    end
    for ticket_hash, item in pairs(self.test_tickets) do
        if item.user_id == doc.user_id and not Permissions.can_access_test_slot(updated, item.app_id) then
            self.test_tickets[ticket_hash] = nil
        end
    end
    for _, online in ipairs(revoked_test_sessions) do
        self.sessions[online.id] = nil
        local del_ok, del_err = pcall(db, "delete_user_session", { _id = online.id })
        if not del_ok then
            log.failure("gateway.auth", "sync_permissions delete_session session=" .. online.id, del_err)
        end
        self.gateway:close_session_connections(doc._id, online.id, "应用管理权限已收回，测试会话已失效")
    end
    self.gateway:apply_permissions(doc._id, updated)
end

function AuthStore:_set_permissions(actor, args)
    local super = actor.system_role == "super_admin"
    if type(args) ~= "table" or type(args.user_id) ~= "string" or args.user_id == "" then
        return failure("缺少目标用户标识", error_code.invalid_param)
    end
    if args.user_id:find("%z") or not utf8.len(args.user_id) then
        return failure("目标用户标识无效", error_code.invalid_param)
    end
    if not ROLES[args.expected_system_role] then
        return failure("缺少或无效的原系统角色基线", error_code.invalid_param)
    end
    local expected_apps, baseline_err = normalize_app_set(args.expected_app_admin_ids, "原应用授权基线")
    if baseline_err then return baseline_err end

    local has_role_change = args.system_role ~= nil
    if has_role_change then
        if not super then return failure("需要超级管理员权限") end
        if not ROLES[args.system_role] then return failure("系统角色无效", error_code.invalid_param) end
    end

    local raw_changes = args.app_admin_changes
    if raw_changes ~= nil and type(raw_changes) ~= "table" then
        return failure("应用授权变更格式无效", error_code.invalid_param)
    end
    raw_changes = raw_changes or {}
    if #raw_changes > MAX_PERMISSION_APPS then
        return failure("应用授权变更数量超过单次上限（" .. MAX_PERMISSION_APPS .. "）", error_code.invalid_param)
    end
    local seen_changes = {}
    for _, item in ipairs(raw_changes) do
        if type(item) ~= "table" or not valid_manageable_app(item.app_id) then
            return failure("此应用未开放管理员授权", error_code.invalid_param)
        end
        if seen_changes[item.app_id] then
            return failure("应用授权变更包含重复项：" .. item.app_id, error_code.invalid_param)
        end
        if type(item.enabled) ~= "boolean" then
            return failure("请选择授予或收回权限", error_code.invalid_param)
        end
        seen_changes[item.app_id] = true
    end
    if not has_role_change and #raw_changes == 0 then
        return failure("未提交任何权限变更", error_code.invalid_param)
    end

    local target = db("find_one", ACCOUNT, { user_id = args.user_id })
    if not target or not ROLES[target.system_role] or (not super and target.system_role ~= "user") then
        return failure("账号不可管理")
    end

    local current_apps = target.app_admin_ids and table.copy(target.app_admin_ids) or {}
    table.sort(current_apps)
    if target.system_role ~= args.expected_system_role or not same_string_list(current_apps, expected_apps) then
        log.info("gateway.auth", "set_permissions", "actor=%s user_id=%s result=conflict", actor.user_id, target.user_id)
        return failure("权限已被他人更新，请先加载最新权限后再核对保存")
    end

    local candidate = table.deep_copy(target)
    if has_role_change then
        local err = apply_role(candidate, args.system_role)
        if err then return err end
    end
    if #raw_changes > 0 then
        if candidate.system_role == "super_admin" then
            return failure("超级管理员默认拥有全部应用管理权限，无需单独调整应用授权", error_code.invalid_param)
        end
        for _, item in ipairs(raw_changes) do
            local err = apply_app(candidate, item.app_id, item.enabled)
            if err then return err end
        end
    end
    local next_apps = candidate.app_admin_ids or {}
    if candidate.system_role == target.system_role and same_string_list(current_apps, next_apps) then
        return failure("权限未发生变化", error_code.invalid_param)
    end

    local ok, written = pcall(db, "replace_one", ACCOUNT, { _id = candidate._id }, candidate)
    if not ok or written ~= 1 then
        self.dirty_permissions[candidate._id] = true
        local read_ok, fresh = pcall(db, "find_one", ACCOUNT, { _id = candidate._id })
        if read_ok and fresh then
            self:_sync_permissions(fresh)
            self.dirty_permissions[candidate._id] = nil
        end
        log.info("gateway.auth", "set_permissions", "actor=%s user_id=%s result=uncertain", actor.user_id,
            candidate.user_id)
        return failure("权限保存结果待确认，请刷新核对最新权限后再试", error_code.call_fail, true)
    end
    self.dirty_permissions[candidate._id] = nil
    self:_sync_permissions(candidate)
    log.info("gateway.auth", "set_permissions", "actor=%s user_id=%s role=%s->%s app_changes=%d result=ok",
        actor.user_id, candidate.user_id, target.system_role, candidate.system_role, #raw_changes)
    return { ret = error_code.succ, account = account(candidate) }
end

function AuthStore:_manage(actor, name, args)
    local super = actor.system_role == "super_admin"
    if name == "UserManagementCreateReq" then
        local username = usernames.normalize(args.username)
        if not username then return failure("用户名须为 1–32 个字符", error_code.invalid_param) end
        local doc, err = self:_create_account(username, args.password, false)
        if not doc then return err end
        log.info("gateway.auth", "create", "actor=%s user_id=%s", actor.user_id, doc.user_id)
        return { ret = error_code.succ, account = account(doc) }
    end
    if name == "UserManagementSetRegistrationReq" and super then
        if type(args.enabled) ~= "boolean" then
            return failure("请选择是否开放注册", error_code.invalid_param)
        end
        local ok, written = pcall(db, "store_fields", "platform_settings", REGISTRATION,
            { enabled = args.enabled == true })
        if not ok or written ~= 1 then
            self.uncertain_registration = true
            pcall(self._reconcile_registration, self)
            return failure("注册设置结果未确认，请刷新后重试", error_code.call_fail, true)
        end
        self.registration_open = args.enabled == true
        self.uncertain_registration = false
        log.info("gateway.auth", "registration", "actor=%s enabled=%s", actor.user_id, tostring(args.enabled == true))
        return { ret = error_code.succ }
    end
    if name == "UserManagementSetPermissionsReq" then
        return self:_set_permissions(actor, args)
    end
    return failure("需要超级管理员权限")
end

function AuthStore:_platform(session_id, name, args)
    local session = self.sessions[session_id]
    if not session then
        return failure("登录会话已过期，请重新登录")
    end
    local actor = db("find_one", ACCOUNT, { user_id = session.identity.user_id })
    if not actor or not ROLES[actor.system_role] then return failure("账号不存在或状态无效") end
    if self.dirty_permissions[actor._id] then
        self:_sync_permissions(actor)
        self.dirty_permissions[actor._id] = nil
    end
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
        self:_reconcile_registration()
        return { ret = error_code.succ, enabled = self.registration_open }
    end
    return self:_manage(actor, name, args)
end

---@param session_id string
---@param name string
---@param args table
---@return table
function AuthStore:platform_request(session_id, name, args)
    local session = self.sessions[session_id]
    if not session then
        return failure("登录会话已过期，请重新登录")
    end
    local ok, result = pcall(self.write_queue, function()
        return self:_platform(session_id, name, args)
    end)
    if not ok then
        log.failure("gateway.auth", "platform_request name=" .. tostring(name), result)
        return failure("用户管理操作未确认，请刷新后重试", error_code.call_fail, true)
    end
    return result
end

return AuthStore
