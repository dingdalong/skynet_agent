local Scope = require("tests.support.modules")
local error_code = require("error_code")
local credentials = require("user_credentials")

local function hex(raw)
    return (raw:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
end

local function unhex(text)
    return (text:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end))
end

describe("user_manager 持久化免登录会话", function()
    local scope, manager, accounts, sessions, sent, now_ticks, now_sec, original_time, token_seq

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
        accounts, sessions, sent = {}, {}, {}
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

        scope = Scope.new({
            ["user_manager"] = false,
            ["log"] = { info = function() end, failure = function() end },
            ["etc.cfg"] = { agent_gateway = { instance = { client = 1, logind = 1, websocket = 1 } } },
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
                localname = function(name)
                    return ({
                        [".logind_1"] = 20,
                        [".websocket_1"] = 30,
                        [".client_1"] = 40,
                    })[name]
                end,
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
                        local collection, filter = args[1], args[2]
                        local store = collection == "user_accounts" and accounts
                            or collection == "user_sessions" and sessions or {}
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
                    if command == "insert_user_session" then
                        local doc = args[1]
                        sessions[doc._id] = table.deep_copy(doc)
                        return error_code.succ, 1
                    end
                    if command == "touch_user_session" then
                        local doc = sessions[args[1]]
                        if not doc or doc.expires_at <= args[2] then return error_code.succ, 0 end
                        doc.last_used_at, doc.expires_at = args[2], args[3]
                        return error_code.succ, 1
                    end
                    if command == "replace_user_session" then
                        local filter, doc = args[1], args[2]
                        local existing = sessions[filter._id]
                        if existing and matches(existing, filter) then
                            sessions[doc._id] = table.deep_copy(doc)
                            return error_code.succ, 1
                        end
                        return error_code.succ, 0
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

    it("保持登录只存令牌摘要，Gateway 重启后可恢复并轮换令牌", function()
        local first = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = true,
        })
        assert.are.equal(error_code.succ, first.ret)
        assert.are.equal(64, #first.resume_token)
        local stored = sessions[first.session]
        assert.is_table(stored)
        assert.are_not.equal(first.resume_token, stored.token_hash)
        assert.are.equal(hex(credentials.sha256(first.resume_token)), stored.token_hash)
        assert.are.equal(now_sec + 7 * 86400, stored.expires_at)
        assert.are.equal(now_sec + 30 * 86400, stored.absolute_expires_at)

        -- 模拟 Gateway 重启（清空内存，只留 MongoDB 持久化文档）和权限变化。
        accounts.alice.system_role = "user"
        accounts.alice.app_admin_ids = { "agent" }
        now_sec = now_sec + 3 * 86400
        local restarted = new_manager()
        local resumed = restarted:login({ source = 20 }, "alice", { resume_token = first.resume_token })
        assert.are.equal(error_code.succ, resumed.ret)
        assert.are.equal(first.session, resumed.session)
        assert.are_not.equal(first.resume_token, resumed.resume_token)
        assert.are.equal(now_sec + 7 * 86400, sessions[first.session].expires_at)
        local active, is_agent_admin = restarted:session({ source = 40 }, resumed.session, "agent")
        local _, is_center_admin = restarted:session({ source = 40 }, resumed.session, "app-center")
        assert.is_true(active)
        assert.is_true(is_agent_admin)
        assert.is_false(is_center_admin)
    end)

    it("不勾选保持登录时只存内存不写库，重启后拒绝恢复", function()
        local login = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, login.ret)
        assert.is_nil(next(sessions))

        local restarted = new_manager()
        local refused = restarted:login({ source = 20 }, "alice", { resume_token = login.resume_token })
        assert.are_not.equal(error_code.succ, refused.ret)
        assert.is_false(refused.error.retryable)
    end)

    it("旧令牌在宽限期内允许一次网络重试，再次重放或超时重放直接吊销会话", function()
        local initial = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = true,
        })
        local rotated = manager:login({ source = 20 }, "alice", { resume_token = initial.resume_token })
        assert.are.equal(error_code.succ, rotated.ret)

        -- 10 秒内模拟握手丢包，用旧令牌允许一次宽限恢复。
        now_sec = now_sec + 10
        local recovered = manager:login({ source = 20 }, "alice", { resume_token = initial.resume_token })
        assert.are.equal(error_code.succ, recovered.ret)
        assert.are_not.equal(rotated.resume_token, recovered.resume_token)

        -- 同一旧令牌再次出现 -> 立即判定重放盗用，吊销整个会话并通知踢线。
        local stolen = manager:login({ source = 20 }, "alice", { resume_token = initial.resume_token })
        assert.are_not.equal(error_code.succ, stolen.ret)
        assert.is_nil(sessions[initial.session])
        assert.is_false(manager:session({ source = 40 }, initial.session))
        assert.same({ 40, "session_expired", "alice", initial.session }, sent[#sent])

        -- 超过 30 秒宽限期重放旧令牌同样直接吊销。
        local second = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = true,
        })
        local second_next = manager:login({ source = 20 }, "alice", { resume_token = second.resume_token })
        assert.are.equal(error_code.succ, second_next.ret)
        now_sec = now_sec + 31
        local replay = manager:login({ source = 20 }, "alice", { resume_token = second.resume_token })
        assert.are_not.equal(error_code.succ, replay.ret)
        assert.is_nil(sessions[second.session])
    end)

    it("超过 7 天不活跃或 30 天绝对上限自动失效并清理数据库记录", function()
        local idle = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = true,
        })
        now_sec = now_sec + 7 * 86400 + 1
        local expired = manager:login({ source = 20 }, "alice", { resume_token = idle.resume_token })
        assert.are_not.equal(error_code.succ, expired.ret)
        assert.is_nil(sessions[idle.session])

        -- 即使每 5 天持续活跃，满 30 天仍必须重新输入密码。
        local active = manager:login({ source = 20 }, "alice", {
            password = "secret-password",
            remember_me = true,
        })
        local current_token = active.resume_token
        for _ = 1, 5 do
            now_sec = now_sec + 5 * 86400
            local step = manager:login({ source = 20 }, "alice", { resume_token = current_token })
            assert.are.equal(error_code.succ, step.ret)
            current_token = step.resume_token
        end
        now_sec = now_sec + 6 * 86400
        local capped = manager:login({ source = 20 }, "alice", { resume_token = current_token })
        assert.are_not.equal(error_code.succ, capped.ret)
        assert.is_nil(sessions[active.session])
    end)

    it("HTTP 认证签发一次性宿主票据，不能跨类型使用且退出时彻底吊销", function()
        local web = manager:http_auth({ source = 30 }, "login", {
            username = "alice",
            password = "secret-password",
            remember_me = true,
        })
        assert.are.equal(error_code.succ, web.ret)
        assert.is_true(web.persistent)
        assert.are.equal(30 * 86400, web.max_age)
        assert.are.equal(64, #web.cookie_token)
        assert.are.equal(64, #web.ticket)

        -- 宿主票据不能当作 agent_ticket 使用。
        local wrong_kind = manager:login({ source = 20 }, "alice", { agent_ticket = web.ticket })
        assert.are_not.equal(error_code.succ, wrong_kind.ret)

        -- 重新通过 cookie 恢复拿到新票据，消费一次后不能复用。
        local resumed = manager:http_auth({ source = 30 }, "resume", { token = web.cookie_token })
        assert.are.equal(error_code.succ, resumed.ret)
        assert.are_not.equal(web.cookie_token, resumed.cookie_token)
        local ws = manager:login({ source = 20 }, "alice", { session_ticket = resumed.ticket })
        assert.are.equal(error_code.succ, ws.ret)
        assert.is_nil(ws.resume_token)
        assert.is_false(ws.agent)
        local reused_ticket = manager:login({ source = 20 }, "alice", { session_ticket = resumed.ticket })
        assert.are_not.equal(error_code.succ, reused_ticket.ret)

        -- 退出登录删除持久化记录，旧 cookie 无法再恢复。
        local out = manager:http_auth({ source = 30 }, "logout", { token = resumed.cookie_token })
        assert.are.equal(error_code.succ, out.ret)
        assert.is_nil(sessions[web.session])
        local after_logout = manager:http_auth({ source = 30 }, "resume", { token = resumed.cookie_token })
        assert.are_not.equal(error_code.succ, after_logout.ret)
    end)

    it("单账号持久化会话超过 32 条时自动淘汰最久未使用的会话", function()
        local oldest
        for index = 1, 33 do
            now_sec = now_sec + 1
            if index == 33 then
                local rpc = require("rpc")
                local original = rpc.call_no_timeout
                rpc.call_no_timeout = function(address, command, ...)
                    if command == "insert_user_session" then return error_code.call_fail end
                    return original(address, command, ...)
                end
                assert.is_false(pcall(manager.login, manager, { source = 20 }, "alice", {
                    password = "secret-password", remember_me = true,
                }))
                assert.is_table(sessions[oldest])
                rpc.call_no_timeout = original
            end
            local created = manager:login({ source = 20 }, "alice", {
                password = "secret-password",
                remember_me = true,
            })
            assert.are.equal(error_code.succ, created.ret)
            if index == 1 then oldest = created.session end
        end
        assert.is_nil(sessions[oldest])
        local count = 0
        for _ in pairs(sessions) do count = count + 1 end
        assert.are.equal(32, count)
    end)

    it("跨多次轮换仍识别旧令牌，拒绝并关闭绑定的会话", function()
        local first = manager:login({ source = 20 }, "alice", { password = "secret-password", remember_me = true })
        local function resume(token)
            return manager:login({ source = 20 }, "alice", { resume_token = token })
        end
        local second = resume(first.resume_token)
        assert.are.equal(error_code.succ, resume(second.resume_token).ret)
        assert.are_not.equal(error_code.succ, resume(first.resume_token).ret)
        assert.is_nil(sessions[first.session])
    end)

    it("轮换确认丢失后从持久记录恢复，删除失败保留退出重试能力", function()
        local first = manager:login({ source = 20 }, "alice", { password = "secret-password", remember_me = true })
        local rpc = require("rpc")
        local original = rpc.call_no_timeout
        rpc.call_no_timeout = function(address, command, ...)
            local code, value = original(address, command, ...)
            if command == "replace_user_session" then return error_code.call_fail end
            return code, value
        end
        local function resume()
            return manager:login({ source = 20 }, "alice", { resume_token = first.resume_token })
        end
        assert.is_false(pcall(resume))
        rpc.call_no_timeout = original
        assert.are.equal(error_code.succ, resume().ret)
        local function logout()
            return manager:platform_request({ source = 40 }, first.session, "LoginLogoutReq", {})
        end
        rpc.call_no_timeout = function(address, command, ...)
            if command == "delete_user_session" then return error_code.call_fail end
            return original(address, command, ...)
        end
        assert.is_false(pcall(logout))
        rpc.call_no_timeout = original
        assert.are.equal(error_code.succ, logout().ret)
        assert.is_nil(sessions[first.session])
    end)

    it("业务请求延长空闲期且保留绝对上限", function()
        local first = manager:login({ source = 20 }, "alice", { password = "secret-password", remember_me = true })
        for _ = 1, 29 do
            now_sec = now_sec + 86400
            assert.is_true(manager:session({ source = 40 }, first.session, "agent"))
            assert.are.equal(now_sec, sessions[first.session].last_used_at)
        end
        now_sec = now_sec + 86400
        assert.is_false(manager:session({ source = 40 }, first.session, "agent"))
    end)
end)
