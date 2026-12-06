local Scope = require("testkit.modules")
local error_code = require("error_code")
local credentials = require("user_credentials")

local function hex(raw)
    return (raw:gsub(".", function(byte) return string.format("%02x", byte:byte()) end))
end

local function unhex(text)
    return (text:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end))
end

describe("gateway.auth_store 认证、极简续期与离线清内存", function()
    local scope, store, accounts, sessions, settings, kicks, perm_pushes, touches
    local now_sec, now_ticks, original_time, mock_gateway, db_timeout

    before_each(function()
        accounts, sessions, settings, kicks, perm_pushes, touches = {}, {}, {}, {}, {}, {}
        now_sec, now_ticks, db_timeout = 1700000000, 100, false
        original_time = os.time
        os.time = function() return now_sec end

        mock_gateway = {
            users = {},
            user_permissions = function(self, username)
                local user = self.users[username]
                return user and user.permissions or nil
            end,
            apply_permissions = function(self, username, permissions)
                perm_pushes[#perm_pushes + 1] = { username = username, permissions = permissions }
                if self.users[username] then
                    self.users[username].permissions = permissions
                end
            end,
            close_session_connections = function(_, username, session_id, reason)
                kicks[#kicks + 1] = { username = username, session_id = session_id, reason = reason }
            end,
        }

        scope = Scope.new({
            ["gateway.auth_store"] = false,
            ["skynet.crypt"] = {
                hexencode = hex,
                hexdecode = unhex,
            },
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            skynet = {
                now = function() return now_ticks end,
            },
            log = { info = function() end, failure = function() end },
            rpc = {
                call_no_timeout = function(address, command, ...)
                    assert.are.equal(".scrypt", address)
                    assert.are.equal("derive", command)
                    local password, salt = ...
                    return error_code.succ, credentials.derive(password, salt)
                end,
                call = function(address, command, ...)
                    assert.are.equal(".database", address)
                    if db_timeout then return error_code.timeout end
                    if command == "find_one" then
                        local col, filter = ...
                        if col == "platform_settings" then
                            return error_code.succ, settings[filter._id]
                        end
                        if col == "user_accounts" then
                            if filter._id then
                                local doc = accounts[filter._id]
                                if doc and (not filter.user_id or doc.user_id == filter.user_id) then
                                    return error_code.succ, table.deep_copy(doc)
                                end
                                return error_code.succ, nil
                            end
                            for _, doc in pairs(accounts) do
                                local match = true
                                if filter.bootstrap and not doc.bootstrap then match = false end
                                if filter.user_id then
                                    if type(filter.user_id) == "table" and filter.user_id["$ne"] then
                                        if doc.user_id == filter.user_id["$ne"] then match = false end
                                    elseif doc.user_id ~= filter.user_id then
                                        match = false
                                    end
                                end
                                if filter.system_role and doc.system_role ~= filter.system_role then match = false end
                                if match then return error_code.succ, table.deep_copy(doc) end
                            end
                            return error_code.succ, nil
                        end
                        if col == "user_sessions" then
                            local doc = sessions[filter._id]
                            return error_code.succ, doc and table.deep_copy(doc) or nil
                        end
                    elseif command == "find" then
                        local col, filter = ...
                        assert.are.equal("user_sessions", col)
                        local rows = {}
                        for _, doc in pairs(sessions) do
                            local ok = doc.user_id == filter.user_id
                            if ok and filter._id and filter._id["$ne"] == doc._id then ok = false end
                            if ok then rows[#rows + 1] = table.deep_copy(doc) end
                        end
                        return error_code.succ, rows
                    elseif command == "insert_user_account" then
                        local doc = ...
                        if accounts[doc._id] then return error_code.succ, false end
                        if doc.bootstrap then
                            for _, existing in pairs(accounts) do
                                if existing.bootstrap then return error_code.succ, false end
                            end
                        end
                        accounts[doc._id] = table.deep_copy(doc)
                        return error_code.succ, true
                    elseif command == "insert_user_session" then
                        local doc = ...
                        sessions[doc._id] = table.deep_copy(doc)
                        return error_code.succ, 1
                    elseif command == "touch_user_session" then
                        local id, last_used_at, expires_at = ...
                        touches[#touches + 1] = { id = id, last_used_at = last_used_at, expires_at = expires_at }
                        local doc = sessions[id]
                        if doc and doc.absolute_expires_at > last_used_at then
                            doc.last_used_at = math.max(doc.last_used_at or 0, last_used_at)
                            doc.expires_at = math.max(doc.expires_at or 0, expires_at)
                            return error_code.succ, 1
                        end
                        return error_code.succ, 0
                    elseif command == "delete_user_session" then
                        local filter = ...
                        if filter._id then sessions[filter._id] = nil end
                        return error_code.succ, 1
                    elseif command == "store_fields" then
                        local _, filter, fields = ...
                        settings[filter._id] = table.deep_copy(fields)
                        return error_code.succ, 1
                    elseif command == "replace_one" then
                        local _, filter, doc = ...
                        if not accounts[filter._id] then return error_code.succ, 0 end
                        accounts[filter._id] = table.deep_copy(doc)
                        return error_code.succ, 1
                    end
                    error("unexpected db command: " .. tostring(command))
                end,
            },
        })
        store = require("gateway.auth_store"):new(mock_gateway)
        store:init()
    end)

    after_each(function()
        os.time = original_time
        scope:restore()
    end)

    local function register_first(name, remember_me)
        return store:http_auth("register", {
            username = name or "admin",
            password = "secret-password",
            bootstrap_key = store.bootstrap_key,
            remember_me = remember_me == true,
        })
    end

    it("完成首次超管注册、登录签发不透明令牌且离线不占内存", function()
        assert.same({ ret = error_code.succ, status = "setup_required" }, store:http_auth("status"))
        local reg = register_first("admin", true)
        assert.are.equal(error_code.succ, reg.ret)
        assert.are.equal(64, #reg.token)
        assert.is_nil(reg.ticket)
        assert.is_nil(store.bootstrap_key)
        assert.same({ ret = error_code.succ, status = "closed" }, store:http_auth("status"))
        -- 尚未建立 WS 连接，在线会话表为空。
        assert.is_nil(next(store.sessions))
        -- 库内只保存 SHA-256 摘要，不存原始令牌。
        local stored = sessions[reg.session]
        assert.are_not.equal(reg.token, stored.token_hash)
        assert.are.equal(hex(credentials.sha256(reg.token)), stored.token_hash)
    end)

    it("上线查库带 1 小时节流续期，最后一条连接下线写库并立刻从内存清除", function()
        local reg = register_first("alice", true)
        local first = store:open_connection(reg.token)
        assert.are.equal(error_code.succ, first.ret)
        assert.are.equal("super_admin", first.permissions.system_role)
        assert.are.equal(0, #touches)
        assert.are.equal(1, store.sessions[reg.session].count)

        -- 同会话第二条连接直接命中内存不查库。
        local second = store:open_connection(reg.token)
        assert.are.equal(error_code.succ, second.ret)
        assert.are.equal(2, store.sessions[reg.session].count)

        -- 连续在线 10 天（超过 7 天空闲窗口但未超 30 天上限），先断第一条不刷库。
        now_sec = now_sec + 10 * 86400
        store:close_connection(reg.session)
        assert.are.equal(1, store.sessions[reg.session].count)
        assert.are.equal(0, #touches)

        -- 最后一条连接断开：刷新数据库过期时间为 now + 7 天，并立刻从内存删除会话。
        store:close_connection(reg.session)
        assert.is_nil(store.sessions[reg.session])
        assert.are.equal(1, #touches)
        assert.are.equal(now_sec + 7 * 86400, sessions[reg.session].expires_at)

        -- 离线 5 天后上线仍有效，且因超过 1 小时节流顺手续期一次。
        now_sec = now_sec + 5 * 86400
        local reconnected = store:open_connection(reg.token)
        assert.are.equal(error_code.succ, reconnected.ret)
        assert.are.equal(2, #touches)
        assert.are.equal(now_sec + 7 * 86400, sessions[reg.session].expires_at)

        -- 立刻断开（不足 1 小时）不再重复写库，但仍清内存。
        now_sec = now_sec + 600
        store:close_connection(reg.session)
        assert.is_nil(store.sessions[reg.session])
        assert.are.equal(2, #touches)

        -- 离线超过 7 天后上线被判过期并从数据库清除。
        now_sec = now_sec + 8 * 86400
        local expired = store:open_connection(reg.token)
        assert.are_not.equal(error_code.succ, expired.ret)
        assert.is_nil(sessions[reg.session])
    end)

    it("统一 32 条会话配额池按创建时间淘汰最老会话，并同步踢出在线连接", function()
        local first = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(first.token).ret)
        for index = 1, 32 do
            now_sec = now_sec + 10
            local res = store:http_auth("login", {
                username = "alice",
                password = "secret-password",
                remember_me = (index % 2 == 0),
            })
            assert.are.equal(error_code.succ, res.ret)
        end
        local total = 0
        for _ in pairs(sessions) do total = total + 1 end
        assert.are.equal(32, total)
        assert.is_nil(sessions[first.session])
        assert.is_nil(store.sessions[first.session])
        assert.are.equal(1, #kicks)
        assert.are.equal(first.session, kicks[1].session_id)
    end)

    it("登出与修改权限在同一 VM 内同步生效，无跨服务竞态", function()
        local admin = register_first("admin", true)
        assert.are.equal(error_code.succ, store:open_connection(admin.token).ret)
        local created = store:platform_request(admin.session, "UserManagementCreateReq", {
            username = "bob",
            password = "bob-password",
        })
        assert.are.equal(error_code.succ, created.ret)
        local bob_login = store:http_auth("login", {
            username = "bob",
            password = "bob-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, store:open_connection(bob_login.token).ret)

        local granted = store:platform_request(admin.session, "UserManagementSetAppAdminReq", {
            user_id = created.account.user_id,
            app_id = "agent",
            enabled = true,
        })
        assert.are.equal(error_code.succ, granted.ret)
        assert.are.equal(1, #perm_pushes)
        assert.are.equal("bob", perm_pushes[1].username)
        assert.same({ "agent" }, store.sessions[bob_login.session].permissions.app_admin_ids)

        assert.are.equal(error_code.succ, store:http_auth("logout", { token = bob_login.token }).ret)
        assert.is_nil(sessions[bob_login.session])
        assert.is_nil(store.sessions[bob_login.session])
        assert.are.equal(1, #kicks)
        assert.are.equal(bob_login.session, kicks[1].session_id)
    end)

    it("正常关服通过 take_active_sessions + flush_sessions 刷回在线持久化会话", function()
        local reg = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(reg.token).ret)
        now_sec = now_sec + 3 * 86400
        local active = store:take_active_sessions()
        assert.is_nil(next(store.sessions))
        store:flush_sessions(active)
        assert.are.equal(1, #touches)
        assert.are.equal(now_sec + 7 * 86400, sessions[reg.session].expires_at)
    end)

    it("数据库超时时按有界 RPC 失败并保持认证队列深度归零", function()
        local reg = register_first("alice", true)
        db_timeout = true
        local ok = pcall(store.http_auth, store, "login", {
            username = "alice",
            password = "secret-password",
        })
        assert.is_false(ok)
        assert.are.equal(0, store.queue_depth)
        local opened = store:open_connection(reg.token)
        assert.are.equal(error_code.call_fail, opened.ret)
        assert.is_true(opened.error.retryable)
        assert.are.equal(0, store.queue_depth)
    end)
end)
