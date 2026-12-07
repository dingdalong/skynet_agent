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
local TOUCH_MIN_INTERVAL_SECONDS = 60 * 60
local MAX_SESSIONS_PER_USER = 32
local MAX_AUTH_QUEUE_DEPTH = 64
local RESUME_RATE_LIMIT = 1200
local FAILURE_TICKS = 60 * 100
local ROLES = { user = true, admin = true, super_admin = true }
local APPS = { ["app-center"] = true, agent = true }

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

local function random(length)
    return crypt.hexencode(credentials.random_bytes(length))
end

local function sha256_hex(value)
    return crypt.hexencode(credentials.sha256(value))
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
        count = 0,
    }
end

local function session_document(session)
    return {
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
    self.session_seq = 0
    self.queue_depth = 0
    self.attempts = {}
    self.rate_after, self.rate_remaining = 0, 0
    self.resume_rate_after, self.resume_rate_remaining = 0, 0
    self.dummy_salt = ""
end

function AuthStore:init()
    self.dummy_salt = credentials.random_bytes(16)
    self.initialized = load_initialized()
    self.registration_open = load_registration_open()
    if not self.initialized then
        self.bootstrap_key = random(32)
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

-- 按来源 IP 的细粒度限流由前置反代（Nginx）承担；此处保留宽松全局兜底，防止海量冷连接/假令牌打满认证队列。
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

function AuthStore:_revoke_session(session_id, username)
    db("delete_user_session", { _id = session_id })
    local online = self.sessions[session_id]
    self.sessions[session_id] = nil
    local name = username or (online and online.identity.username)
    if name then
        self.gateway:close_session_connections(name, session_id, "登录会话已过期，请重新登录")
    end
end

---单账号统一一个 32 条会话配额池，先清已过期项，再优先淘汰离线会话、按最近活跃时间最老淘汰。
function AuthStore:_evict_excess_sessions(user_id, created_id)
    local rows = db("find", SESSIONS, {
        user_id = user_id,
        _id = { ["$ne"] = created_id },
    })
    local now = os.time()
    local active = {}
    for _, row in ipairs(rows) do
        local online = self.sessions[row._id]
        local expired = not online and ((row.expires_at or 0) <= now or (row.absolute_expires_at or 0) <= now)
        if expired then
            self:_revoke_session(row._id, row.username)
        else
            active[#active + 1] = row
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
    local salt = credentials.random_bytes(16)
    local derived = derive_password(password, salt)
    local doc = {
        _id = name,
        user_id = "user-" .. random(16),
        system_role = first and "super_admin" or "user",
        password_salt = crypt.hexencode(salt),
        password_hash = crypt.hexencode(derived),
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
        if not self.bootstrap_key or type(key) ~= "string" or not credentials.equals(self.bootstrap_key, key) then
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
    local salt = doc and crypt.hexdecode(doc.password_salt) or self.dummy_salt
    local hash = derive_password(password, salt)
    if not doc or not credentials.equals(hash, crypt.hexdecode(doc.password_hash)) then
        self:_password_failure(name)
        return nil, failure("用户名或密码不正确")
    end
    self.attempts[name] = nil
    return doc
end

function AuthStore:_issue_session(doc, persistent)
    local now = os.time()
    local raw_token = random(32)
    local token_hash = sha256_hex(raw_token)
    local session_id = token_session_id(token_hash)
    local bound = identity(doc)
    local expires_at = persistent and (now + PERSISTENT_SLIDING_SECONDS) or (now + EPHEMERAL_SESSION_SECONDS)
    local absolute_expires_at = persistent and (now + PERSISTENT_MAX_SECONDS) or expires_at
    self.session_seq = (self.session_seq or 0) + 1
    local session = {
        id = session_id,
        identity = bound,
        persistent = persistent,
        token_hash = token_hash,
        created_at = now,
        created_seq = self.session_seq,
        last_used_at = now,
        last_persisted_at = now,
        expires_at = expires_at,
        absolute_expires_at = absolute_expires_at,
    }
    assert(db("insert_user_session", session_document(session)) == 1, "登录会话写入未确认")
    local ok, evict_err = pcall(self._evict_excess_sessions, self, bound.user_id, session_id)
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
        persistent = persistent,
        max_age = persistent and (absolute_expires_at - now) or nil,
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

function AuthStore:_resume_token(raw_token)
    if not valid_token(raw_token) then
        return failure("登录会话已过期，请重新登录")
    end
    if not self:_admit_resume() then
        return failure("尝试过于频繁，请稍后重试", error_code.server_busy, true)
    end
    local hash = sha256_hex(raw_token)
    local session, is_online = self:_find_session_doc(hash)
    if not session or not credentials.equals(session.token_hash, hash) then
        return failure("登录会话已过期，请重新登录")
    end
    local now = os.time()
    if now >= session.absolute_expires_at or (not is_online and now >= session.expires_at) then
        self:_revoke_session(session.id, session.identity.username)
        return failure("登录会话已过期，请重新登录")
    end
    local doc = db("find_one", ACCOUNT, { _id = session.identity.username, user_id = session.identity.user_id })
    if not doc or not ROLES[doc.system_role] then
        self:_revoke_session(session.id, session.identity.username)
        return failure("账号不存在或状态无效")
    end
    return {
        ret = error_code.succ,
        identity = session.identity,
        session = session.id,
        persistent = session.persistent,
    }
end

function AuthStore:_logout_token(raw_token)
    if valid_token(raw_token) then
        local hash = sha256_hex(raw_token)
        local session = self:_find_session_doc(hash)
        if session and credentials.equals(session.token_hash, hash) then
            self:_revoke_session(session.id, session.identity.username)
        end
    end
    return { ret = error_code.succ }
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
---@return table
function AuthStore:open_connection(raw_token)
    if not valid_token(raw_token) then
        return failure("登录会话已过期，请重新登录")
    end
    local hash = sha256_hex(raw_token)
    local session_id = token_session_id(hash)
    local online = self.sessions[session_id]
    if online and credentials.equals(online.token_hash, hash)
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
    local ok, result = pcall(self._enqueue_auth, self, self._open_connection, raw_token)
    if not ok then
        log.failure("gateway.auth", "open_connection", result)
        return failure("暂时无法确认用户身份", error_code.call_fail, true)
    end
    return result
end

function AuthStore:_open_connection(raw_token)
    local hash = sha256_hex(raw_token)
    local session_id = token_session_id(hash)
    local now = os.time()
    local online = self.sessions[session_id]
    if online then
        if not credentials.equals(online.token_hash, hash) then
            return failure("登录会话已过期，请重新登录")
        end
        if now >= online.absolute_expires_at then
            return failure("登录会话已过期，请重新登录")
        end
        self:_reconcile_permissions_locked(online.identity.username)
        online.count = online.count + 1
        return {
            ret = error_code.succ,
            session = online,
            identity = online.identity,
            permissions = self.gateway:user_permissions(online.identity.username) or online.permissions,
        }
    end
    local doc = db("find_one", SESSIONS, { _id = session_id })
    if not doc or not credentials.equals(doc.token_hash, hash) then
        return failure("登录会话已过期，请重新登录")
    end
    local session = hydrate_session(doc)
    if now >= session.expires_at or now >= session.absolute_expires_at then
        self:_revoke_session(session.id, session.identity.username)
        return failure("登录会话已过期，请重新登录")
    end
    local account_doc = db("find_one", ACCOUNT, { _id = session.identity.username, user_id = session.identity.user_id })
    if not account_doc or not ROLES[account_doc.system_role] then
        self:_revoke_session(session.id, session.identity.username)
        return failure("账号不存在或状态无效")
    end
    self.dirty_permissions[session.identity.username] = nil
    if session.persistent and now - session.last_persisted_at >= TOUCH_MIN_INTERVAL_SECONDS then
        local next_expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
        db("touch_user_session", session.id, now, next_expires)
        session.last_used_at = now
        session.last_persisted_at = now
        session.expires_at = math.max(session.expires_at, next_expires)
    end
    session.permissions = permission_snapshot(account_doc)
    session.count = 1
    self.sessions[session_id] = session
    return {
        ret = error_code.succ,
        session = session,
        identity = session.identity,
        permissions = session.permissions,
    }
end

---连接断开时扣减会话引用；最后一条连接下线时刷新持久化会话过期时间（带 1 小时节流）并立刻从内存删除。
---@param session_id string
---@param skip_touch boolean?
function AuthStore:close_connection(session_id, skip_touch)
    local session = self.sessions[session_id]
    if not session then return end
    session.count = session.count - 1
    if session.count > 0 then return end
    self.sessions[session_id] = nil
    if skip_touch or not session.persistent then return end
    local now = os.time()
    if now >= session.absolute_expires_at or now - session.last_persisted_at < TOUCH_MIN_INTERVAL_SECONDS then
        return
    end
    local next_expires = math.min(now + PERSISTENT_SLIDING_SECONDS, session.absolute_expires_at)
    local ok, err = pcall(db, "touch_user_session", session.id, now, next_expires)
    if not ok then
        log.failure("gateway.auth", "disconnect_touch session=" .. session.id, err)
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
            return failure("登录会话已过期，请重新登录")
        end
        return self:_enqueue_auth(self._resume_token, args.token)
    end
    if action == "logout" then
        if not valid_token(args.token) then
            return { ret = error_code.succ }
        end
        return self:_enqueue_auth(self._logout_token, args.token)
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

function AuthStore:_sync_permissions(doc)
    local updated = permission_snapshot(doc)
    for _, online in pairs(self.sessions) do
        if online.identity.username == doc._id then
            online.permissions = updated
        end
    end
    self.gateway:apply_permissions(doc._id, updated)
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
        self.dirty_permissions[target._id] = true
        local read_ok, fresh = pcall(db, "find_one", ACCOUNT, { _id = target._id })
        if read_ok and fresh then
            self:_sync_permissions(fresh)
            self.dirty_permissions[target._id] = nil
        end
        return failure("权限修改结果未确认，请刷新后重试", error_code.call_fail, true)
    end
    self.dirty_permissions[target._id] = nil
    self:_sync_permissions(target)
    log.info("gateway.auth", "permission", "actor=%s user_id=%s request=%s", actor.user_id, target.user_id, name)
    return { ret = error_code.succ }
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
