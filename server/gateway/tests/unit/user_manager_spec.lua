local Scope = require("testkit.modules")
local error_code = require("error_code")
local credentials = require("user_credentials")

local function hex(raw)
    return (raw:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
end

local function unhex(text)
    return (text:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end))
end

describe("user_manager 统一会话存储、不透明令牌与分类淘汰", function()
    local scope, manager, accounts, sessions, settings, sent, db_reads, now_ticks, now_sec, original_time, token_seq

    local function new_manager()
        local instance = require("user_manager"):new()
        instance:init()
        return instance
    end

    local function matches(doc, filter)
        for key, expected in pairs(filter) do
            if type(expected) == "table" and expected["$ne"] ~= nil then
                if doc[key] == expected["$ne"] then return false end
            elseif doc[key] ~= expected then
                return false
            end
        end
        return true
    end

    before_each(function()
        accounts, sessions, settings, sent, db_reads = {}, {}, {}, {}, 0
        now_ticks, now_sec, token_seq = 1000, 1700000000, 0
        original_time = os.time
        os.time = function() return now_sec end

        local salt = string.rep("\1", 16)
        accounts.alice = {
            _id = "alice",
            user_id = "user-alice",
            system_role = "super_admin",
            bootstrap = true,
            password_salt = hex(salt),
            password_hash = hex(credentials.derive("secret-password", salt)),
        }
        accounts.bob = {
            _id = "bob",
            user_id = "user-bob",
            system_role = "user",
            app_admin_ids = { "agent" },
            password_salt = hex(salt),
            password_hash = hex(credentials.derive("secret-password", salt)),
        }

        scope = Scope.new({
            ["user_manager"] = false,
            ["log"] = { info = function() end, failure = function() end },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = { hexencode = hex, hexdecode = unhex },
            ["user_credentials"] = {
                random_bytes = function(length)
                    token_seq = token_seq + 1
                    local seed = string.format("%08x", token_seq)
                    return string.rep(seed, math.ceil(length / #seed)):sub(1, length)
                end,
                derive = credentials.derive,
                sha256 = credentials.sha256,
                equals = credentials.equals,
            },
            skynet = {
                now = function() return now_ticks end,
                fork = function() end,
                sleep = function() end,
                error = function() end,
            },
            rpc = {
                call_no_timeout = function(address, command, ...)
                    assert.are.equal(".database", address)
                    local args = table.pack(...)
                    if command == "find_one" then
                        db_reads = db_reads + 1
                        local collection, filter = args[1], args[2]
                        local store = collection == "user_accounts" and accounts
                            or collection == "user_sessions" and sessions
                            or collection == "platform_settings" and settings or {}
                        for _, doc in pairs(store) do
                            if matches(doc, filter) then return error_code.succ, table.deep_copy(doc) end
                        end
                        return error_code.succ, nil
                    end
                    if command == "find" then
                        local collection, filter = args[1], args[2]
                        local store = collection == "user_sessions" and sessions or {}
                        local result = {}
                        for _, doc in pairs(store) do
                            if matches(doc, filter) then result[#result + 1] = table.deep_copy(doc) end
                        end
                        return error_code.succ, result
                    end
                    if command == "store_fields" then
                        local collection, key, fields = args[1], args[2], args[3]
                        if collection == "platform_settings" then
                            local doc = settings[key._id] or { _id = key._id }
                            for k, v in pairs(fields) do doc[k] = v end
                            settings[key._id] = doc
                            return error_code.succ, 1
                        end
                        return error_code.succ, 0
                    end
                    if command == "replace_one" then
                        local collection, filter, doc = args[1], args[2], args[3]
                        if collection == "user_accounts" and accounts[filter._id] then
                            accounts[filter._id] = table.deep_copy(doc)
                            return error_code.succ, 1
                        end
                        return error_code.succ, 0
                    end
                    if command == "insert_user_session" then
                        local doc = args[1]
                        sessions[doc._id] = table.deep_copy(doc)
                        return error_code.succ, 1
                    end
                    if command == "touch_user_sessions" then
                        local count = 0
                        for _, item in ipairs(args[1]) do
                            local doc = sessions[item.id]
                            if doc and doc.expires_at > item.last_used_at then
                                doc.last_used_at, doc.expires_at = item.last_used_at, item.expires_at
                                count = count + 1
                            end
                        end
                        return error_code.succ, count
                    end
                    if command == "delete_user_session" then
                        local filter = args[1]
                        local removed = 0
                        for id, doc in pairs(sessions) do
                            if matches(doc, filter) then
                                sessions[id] = nil
                                removed = removed + 1
                            end
                        end
                        return error_code.succ, removed
                    end
                    error("unexpected db command: " .. tostring(command))
                end,
                send = function(address, command, ...)
                    sent[#sent + 1] = { address, command, ... }
                    return error_code.succ
                end,
            },
        })
        manager = new_manager()
    end)

    after_each(function()
        os.time = original_time
        scope:restore()
    end)

    local function http_login(username, remember_me)
        return manager:http_auth({}, "login", {
            username = username,
            password = "secret-password",
            remember_me = remember_me == true,
        })
    end

    it("缓存 initialized 与 registration_open，经 http_auth status 查询不重复读库", function()
        assert.is_nil(manager.commands.registration_status)
        local before = db_reads
        assert.same({ ret = error_code.succ, status = "closed" }, manager:http_auth({}, "status"))
        assert.are.equal(before, db_reads)

        local admin = http_login("alice", false)
        local updated = manager:platform_request({}, admin.session, "UserManagementSetRegistrationReq",
            { enabled = true })
        assert.are.equal(error_code.succ, updated.ret)
        local after_update = db_reads
        assert.same({ ret = error_code.succ, status = "open" }, manager:http_auth({}, "status"))
        assert.are.equal(after_update, db_reads)
    end)

    it("权限写库失败时重读库内真实权限并保持缓存，不清空为 nil 导致永久失权", function()
        local admin = http_login("alice", false)
        local bob_auth = http_login("bob", false)
        local bob_ws = manager:login({}, bob_auth.ticket)
        assert.same({ system_role = "user", app_admin_ids = { "agent" } }, bob_ws.permissions)

        local rpc = require("rpc")
        local original = rpc.call_no_timeout
        rpc.call_no_timeout = function(address, command, ...)
            if command == "replace_one" then return error_code.call_fail end
            return original(address, command, ...)
        end
        assert.has_error(function()
            manager:platform_request({}, admin.session, "UserManagementSetAppAdminReq", {
                user_id = "user-bob",
                app_id = "app-center",
                enabled = true,
            })
        end)
        rpc.call_no_timeout = original
        assert.same({ system_role = "user", app_admin_ids = { "agent" } }, manager.permissions["user-bob"])
        assert.same({
            ".router",
            "user_permissions_changed",
            "bob",
            { system_role = "user", app_admin_ids = { "agent" } },
            manager.perm_version,
        }, sent[#sent])
        assert.is_true(manager.perm_version > bob_ws.perm_version)
    end)

    it("持久与临时会话统一落库且只存 SHA-256 摘要，Gateway 重启后均可恢复且不轮换令牌", function()
        local persistent = http_login("alice", true)
        assert.are.equal(error_code.succ, persistent.ret)
        assert.is_true(persistent.persistent)
        assert.are.equal(64, #persistent.token)
        assert.are.equal(30 * 86400, persistent.max_age)
        local stored_p = sessions[persistent.session]
        assert.is_table(stored_p)
        assert.is_true(stored_p.persistent)
        assert.are_not.equal(persistent.token, stored_p.token_hash)
        assert.are.equal(hex(credentials.sha256(persistent.token)), stored_p.token_hash)
        assert.are.equal(now_sec + 7 * 86400, stored_p.expires_at)
        assert.are.equal(now_sec + 30 * 86400, stored_p.absolute_expires_at)

        local ephemeral = http_login("bob", false)
        assert.are.equal(error_code.succ, ephemeral.ret)
        assert.is_false(ephemeral.persistent)
        assert.is_nil(ephemeral.max_age)
        local stored_e = sessions[ephemeral.session]
        assert.is_table(stored_e)
        assert.is_false(stored_e.persistent)
        assert.are.equal(now_sec + 86400, stored_e.expires_at)
        assert.are.equal(now_sec + 86400, stored_e.absolute_expires_at)

        -- 模拟 Gateway 重启后恢复两者。
        accounts.alice.system_role = "user"
        accounts.alice.app_admin_ids = { "agent" }
        now_sec = now_sec + 3600
        local restarted = new_manager()

        local resumed_p = restarted:http_auth({}, "resume", { token = persistent.token })
        assert.are.equal(error_code.succ, resumed_p.ret)
        assert.are.equal(persistent.session, resumed_p.session)
        assert.is_nil(resumed_p.token)
        assert.are.equal(now_sec + 7 * 86400, sessions[persistent.session].expires_at)
        local ws_p = restarted:login({}, resumed_p.ticket)
        assert.are.equal(error_code.succ, ws_p.ret)
        assert.is_false(ws_p.agent)
        assert.same({ system_role = "user", app_admin_ids = { "agent" } }, ws_p.permissions)

        local resumed_e = restarted:http_auth({}, "resume", { token = ephemeral.token })
        assert.are.equal(error_code.succ, resumed_e.ret)
        assert.are.equal(ephemeral.session, resumed_e.session)
        -- 临时会话不滑动延长过期时间。
        assert.are.equal(stored_e.expires_at, sessions[ephemeral.session].expires_at)
        local ws_e = restarted:login({}, resumed_e.ticket)
        assert.are.equal(error_code.succ, ws_e.ret)
        assert.is_false(ws_e.persistent)
    end)

    it("WS 一次性票据保留宿主与 Agent 类型区分，且只能消费一次", function()
        local web = http_login("alice", true)
        local ws_host = manager:login({}, web.ticket)
        assert.are.equal(error_code.succ, ws_host.ret)
        assert.is_false(ws_host.agent)
        assert.are_not.equal(error_code.succ, manager:login({}, web.ticket).ret)

        local agent_ticket = manager:platform_request({}, web.session, "LoginAgentTicketReq", {})
        assert.are.equal(error_code.succ, agent_ticket.ret)
        assert.are.equal(64, #agent_ticket.ticket)
        local ws_agent = manager:login({}, agent_ticket.ticket)
        assert.are.equal(error_code.succ, ws_agent.ret)
        assert.is_true(ws_agent.agent)
        assert.are_not.equal(error_code.succ, manager:login({}, agent_ticket.ticket).ret)

        -- 登出后原令牌立即失效并通知 .router。
        local out = manager:http_auth({}, "logout", { token = web.token })
        assert.are.equal(error_code.succ, out.ret)
        assert.is_nil(sessions[web.session])
        assert.same({ ".router", "session_expired", "alice", web.session }, sent[#sent])
        assert.are_not.equal(error_code.succ, manager:http_auth({}, "resume", { token = web.token }).ret)
    end)

    it("持久与临时会话分别按 32 条上限分类淘汰，33 次临时登录不会挤掉持久会话", function()
        local keeper = http_login("alice", true)
        assert.are.equal(error_code.succ, keeper.ret)

        local oldest_ephemeral
        for index = 1, 33 do
            now_sec = now_sec + 1
            now_ticks = now_ticks + 100
            local temp = http_login("alice", false)
            assert.are.equal(error_code.succ, temp.ret)
            if index == 1 then oldest_ephemeral = temp.session end
        end
        assert.is_nil(sessions[oldest_ephemeral])
        assert.is_table(sessions[keeper.session])
        assert.are.equal(error_code.succ, manager:http_auth({}, "resume", { token = keeper.token }).ret)

        local ephemeral_count, persistent_count = 0, 0
        for _, doc in pairs(sessions) do
            if doc.persistent then
                persistent_count = persistent_count + 1
            else
                ephemeral_count = ephemeral_count + 1
            end
        end
        assert.are.equal(1, persistent_count)
        assert.are.equal(32, ephemeral_count)

        -- 再创建 32 条持久会话时仅淘汰最旧持久会话（keeper），不影响 32 条临时会话。
        for _ = 1, 32 do
            now_sec = now_sec + 1
            now_ticks = now_ticks + 100
            assert.are.equal(error_code.succ, http_login("alice", true).ret)
        end
        assert.is_nil(sessions[keeper.session])
        ephemeral_count, persistent_count = 0, 0
        for _, doc in pairs(sessions) do
            if doc.persistent then
                persistent_count = persistent_count + 1
            else
                ephemeral_count = ephemeral_count + 1
            end
        end
        assert.are.equal(32, persistent_count)
        assert.are.equal(32, ephemeral_count)
    end)

    it("超过 7 天不活跃、30 天绝对上限或 24 小时临时期限自动失效并清理数据库记录", function()
        local temp = http_login("bob", false)
        now_sec = now_sec + 86400 + 1
        assert.are_not.equal(error_code.succ, manager:http_auth({}, "resume", { token = temp.token }).ret)
        assert.is_nil(sessions[temp.session])

        local idle = http_login("alice", true)
        now_sec = now_sec + 7 * 86400 + 1
        assert.are_not.equal(error_code.succ, manager:http_auth({}, "resume", { token = idle.token }).ret)
        assert.is_nil(sessions[idle.session])

        local active = http_login("alice", true)
        for _ = 1, 5 do
            now_sec = now_sec + 5 * 86400
            assert.are.equal(error_code.succ, manager:http_auth({}, "resume", { token = active.token }).ret)
        end
        now_sec = now_sec + 6 * 86400
        assert.are_not.equal(error_code.succ, manager:http_auth({}, "resume", { token = active.token }).ret)
        assert.is_nil(sessions[active.session])
    end)

    it("批量 touch_sessions 延长持久会话空闲期并遵守 30 天绝对上限", function()
        local first = http_login("alice", true)
        for _ = 1, 29 do
            now_sec = now_sec + 86400
            assert.are.equal(1, manager:touch_sessions({}, { { id = first.session, last_used_at = now_sec } }))
            assert.are.equal(now_sec, sessions[first.session].last_used_at)
        end
        now_sec = now_sec + 86400
        local count, confirmed = manager:touch_sessions({}, { { id = first.session, last_used_at = now_sec } })
        assert.are.equal(0, count)
        assert.is_true(confirmed)
    end)

    it("限制单会话并发票据上限、登出回收权限缓存，且非法 resume 不消耗限流", function()
        local login = http_login("bob", false)
        assert.are.equal(error_code.succ, login.ret)
        assert.is_table(manager.permissions["user-bob"])
        -- 已有 1 张 host 票据，再签 7 张达到 8 张上限，第 9 张触发限流。
        for _ = 1, 7 do
            assert.are.equal(error_code.succ,
                manager:platform_request({}, login.session, "LoginAgentTicketReq", {}).ret)
        end
        local overflow = manager:platform_request({}, login.session, "LoginAgentTicketReq", {})
        assert.are.equal(error_code.server_busy, overflow.ret)
        assert.is_true(overflow.error.retryable)

        -- 大量格式错误的 resume 不得消耗全局续期配额。
        for _ = 1, 150 do
            local bad = manager:http_auth({}, "resume", { token = "invalid" })
            assert.are.equal(error_code.fail, bad.ret)
        end
        local still_ok = manager:http_auth({}, "logout", { token = login.token })
        assert.are.equal(error_code.succ, still_ok.ret)
        assert.is_nil(manager.permissions["user-bob"])
        assert.is_nil(manager.session_tickets[login.session])
    end)

    it("会话淘汰先清理已过期记录，不误踢仍在有效期内的会话", function()
        local active = {}
        for _ = 1, 5 do
            now_sec = now_sec + 1
            local s = http_login("alice", false)
            assert.are.equal(error_code.succ, s.ret)
            active[#active + 1] = s.session
        end
        -- 写入 30 条已过期记录（总计 35 条 >= 32 上限）。
        for index = 1, 30 do
            local expired_id = "sess-expired-" .. index
            sessions[expired_id] = {
                _id = expired_id,
                user_id = "user-alice",
                username = "alice",
                persistent = false,
                token_hash = string.rep("0", 64),
                created_at = now_sec - 100000,
                last_used_at = now_sec - 100000,
                expires_at = now_sec - 10,
                absolute_expires_at = now_sec - 10,
            }
        end
        now_sec = now_sec + 1
        local latest = http_login("alice", false)
        assert.are.equal(error_code.succ, latest.ret)
        for _, id in ipairs(active) do
            assert.is_table(sessions[id])
        end
        assert.is_table(sessions[latest.session])
        assert.is_nil(sessions["sess-expired-1"])
    end)
end)
