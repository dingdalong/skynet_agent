local Scope = require("testkit.modules")
local error_code = require("error_code")
local crypto = require("helper.crypto")

describe("gateway.auth_store 认证、极简续期与离线清内存", function()
    local scope, store, accounts, sessions, settings, kicks, perm_pushes, touches, failure_logs
    local now_sec, now_ticks, original_time, mock_gateway, db_timeout

    before_each(function()
        accounts, sessions, settings, kicks, perm_pushes, touches, failure_logs = {}, {}, {}, {}, {}, {}, {}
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
            ["skynet.queue"] = function()
                return function(fn, ...) return fn(...) end
            end,
            skynet = {
                now = function() return now_ticks end,
            },
            log = {
                info = function() end,
                failure = function(tag, action, detail)
                    failure_logs[#failure_logs + 1] = { tag = tag, action = action, detail = detail }
                end,
            },
            rpc = {
                call_no_timeout = function(address, command, ...)
                    assert.are.equal(".scrypt", address)
                    assert.are.equal("derive", command)
                    local password, salt = ...
                    assert.is_true(type(password) == "string" and #password <= 256)
                    assert.is_true(type(salt) == "string" and #salt == 16)
                    return error_code.succ, crypto.sha256(password .. "\0" .. salt)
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
                        if col == "user_accounts" then
                            local rows = {}
                            for _, doc in pairs(accounts) do
                                local ok = true
                                if filter.app_admin_ids then
                                    ok = false
                                    for _, app_id in ipairs(doc.app_admin_ids or {}) do
                                        if app_id == filter.app_admin_ids then
                                            ok = true
                                            break
                                        end
                                    end
                                end
                                if ok then rows[#rows + 1] = table.deep_copy(doc) end
                            end
                            return error_code.succ, rows
                        end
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
                        if filter._id then
                            sessions[filter._id] = nil
                        elseif filter["test_scope.app_id"] then
                            local target_app = filter["test_scope.app_id"]
                            for sid, doc in pairs(sessions) do
                                if doc.test_scope and doc.test_scope.app_id == target_app then
                                    sessions[sid] = nil
                                end
                            end
                        end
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
        assert.is_nil(store.bootstrap_key)
        assert.same({ ret = error_code.succ, status = "closed" }, store:http_auth("status"))
        -- 尚未建立 WS 连接，在线会话表为空。
        assert.is_nil(next(store.sessions))
        -- 库内只保存 SHA-256 摘要，不存原始令牌。
        local stored = sessions[reg.session]
        assert.are_not.equal(reg.token, stored.token_hash)
        assert.are.equal(crypto.sha256_hex(reg.token), stored.token_hash)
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

    it("统一 32 条会话配额池优先淘汰离线会话，再按最近活跃时间最老淘汰", function()
        -- 1. 第 1 条保持在线；随后新增 32 条离线会话，应优先淘汰最老的离线会话而非踢掉在线设备。
        local online_first = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(online_first.token).ret)
        local offline_tokens = {}
        for index = 1, 32 do
            now_sec = now_sec + 10
            local res = store:http_auth("login", {
                username = "alice",
                password = "secret-password",
                remember_me = (index % 2 == 0),
            })
            assert.are.equal(error_code.succ, res.ret)
            offline_tokens[index] = res
        end
        local total = 0
        for _ in pairs(sessions) do total = total + 1 end
        assert.are.equal(32, total)
        assert.is_not_nil(sessions[online_first.session])
        assert.is_not_nil(store.sessions[online_first.session])
        assert.is_nil(sessions[offline_tokens[1].session])
        assert.are.equal(1, #kicks)
        assert.are.equal(offline_tokens[1].session, kicks[1].session_id)

        -- 2. 把剩余 31 条离线会话全部上线后再登录 1 条，全部在线时淘汰最近活跃最老的 online_first。
        for index = 2, 32 do
            assert.are.equal(error_code.succ, store:open_connection(offline_tokens[index].token).ret)
        end
        now_sec = now_sec + 10
        local overflow = store:http_auth("login", {
            username = "alice",
            password = "secret-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, overflow.ret)
        assert.is_nil(sessions[online_first.session])
        assert.is_nil(store.sessions[online_first.session])
        assert.are.equal(2, #kicks)
        assert.are.equal(online_first.session, kicks[2].session_id)
    end)

    it("伪造令牌 WS Upgrade 受 resume 限流保护，在线会话复用不消耗查库额度", function()
        local reg = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(reg.token).ret)
        -- 首次冷建连已消耗 1 次额度；再连续 1199 次伪造令牌耗尽 10 秒窗口内 1200 次全局兜底额度后，第 1201 次直接返回 server_busy（可重试）。
        for index = 1, 1199 do
            local fake = string.format("%064x", index)
            local res = store:open_connection(fake)
            assert.are.equal(error_code.fail, res.ret)
        end
        local throttled = store:open_connection(string.format("%064x", 999))
        assert.are.equal(error_code.server_busy, throttled.ret)
        assert.is_true(throttled.error.retryable)

        -- 已在线的合法会话开第二条连接直接命中内存，不受假令牌限流影响。
        local multi_tab = store:open_connection(reg.token)
        assert.are.equal(error_code.succ, multi_tab.ret)
        assert.are.equal(2, store.sessions[reg.session].count)
    end)

    it("超过 30 天上限不踢已在线连接，仅在重新建连或续期时要求重新认证", function()
        local reg = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(reg.token).ret)
        now_sec = now_sec + 31 * 86400
        -- 活跃连接继续发起用户管理请求仍成功，不强行中断。
        local self_res = store:platform_request(reg.session, "UserManagementSelfReq", {})
        assert.are.equal(error_code.succ, self_res.ret)
        -- 再次建连时被拒绝要求重新认证，且不踢掉已有活跃连接。
        local reconnect = store:open_connection(reg.token)
        assert.are.equal(error_code.fail, reconnect.ret)
        assert.is_not_nil(store.sessions[reg.session])
        assert.are.equal(0, #kicks)
    end)

    it("写库超时结果未知时，通过脏标记在数据库恢复后自动回读对账", function()
        -- 1. 首次超管注册写库超时（假设底层其实落盘），恢复后查 status 自动对账关闭引导。
        local boot_key = store.bootstrap_key
        local orig_call = package.loaded.rpc.call
        package.loaded.rpc.call = function(address, command, ...)
            if command == "insert_user_account" then
                -- 模拟 MongoDB 实际已写入，但回执超时。
                orig_call(address, command, ...)
                return error_code.timeout
            end
            return orig_call(address, command, ...)
        end
        local uncertain = store:http_auth("register", {
            username = "admin",
            password = "secret-password",
            bootstrap_key = boot_key,
            remember_me = true,
        })
        assert.are.equal(error_code.call_fail, uncertain.ret)
        assert.is_true(uncertain.error.retryable)
        assert.is_true(store.uncertain_bootstrap)
        package.loaded.rpc.call = orig_call
        local status = store:http_auth("status")
        assert.same({ ret = error_code.succ, status = "closed" }, status)
        assert.is_true(store.initialized)
        assert.is_nil(store.bootstrap_key)
        assert.is_false(store.uncertain_bootstrap)

        -- 2. 登录超管后测试公开注册开关与权限修改写库超时对账。
        local admin = store:http_auth("login", {
            username = "admin",
            password = "secret-password",
            remember_me = true,
        })
        assert.are.equal(error_code.succ, store:open_connection(admin.token).ret)
        local bob = store:platform_request(admin.session, "UserManagementCreateReq", {
            username = "bob",
            password = "bob-password",
        })
        assert.are.equal(error_code.succ, bob.ret)
        local bob_login = store:http_auth("login", {
            username = "bob",
            password = "bob-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, store:open_connection(bob_login.token).ret)

        -- 注册开关写库 + 立即回读都超时（模拟暂停），但实际写入生效；恢复后自动对账。
        package.loaded.rpc.call = function(address, command, ...)
            if command == "store_fields" then
                orig_call(address, command, ...)
                return error_code.timeout
            end
            if command == "find_one" and select(1, ...) == "platform_settings" then
                return error_code.timeout
            end
            return orig_call(address, command, ...)
        end
        local reg_set = store:platform_request(admin.session, "UserManagementSetRegistrationReq", { enabled = true })
        assert.are.equal(error_code.call_fail, reg_set.ret)
        assert.is_true(reg_set.error.retryable)
        assert.is_true(store.uncertain_registration)
        package.loaded.rpc.call = orig_call
        assert.same({ ret = error_code.succ, status = "open" }, store:http_auth("status"))
        assert.is_true(store.registration_open)
        assert.is_false(store.uncertain_registration)

        -- 权限写入 + 立即回读都超时（模拟暂停），恢复后 reconcile_permissions 自动同步最新权限。
        package.loaded.rpc.call = function(address, command, ...)
            if command == "replace_one" then
                orig_call(address, command, ...)
                return error_code.timeout
            end
            if command == "find_one" and select(1, ...) == "user_accounts" and select(2, ...)._id == "bob" then
                return error_code.timeout
            end
            return orig_call(address, command, ...)
        end
        local perm_set = store:platform_request(admin.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.call_fail, perm_set.ret)
        assert.is_true(perm_set.error.retryable)
        assert.is_true(store:has_dirty_permissions("bob"))
        package.loaded.rpc.call = orig_call
        assert.is_true(store:reconcile_permissions("bob"))
        assert.is_false(store:has_dirty_permissions("bob"))
        assert.same({ "agent" }, store.sessions[bob_login.session].permissions.app_admin_ids)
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

        local granted = store:platform_request(admin.session, "UserManagementSetPermissionsReq", {
            user_id = created.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.succ, granted.ret)
        assert.same({ "agent" }, granted.account.app_admin_ids)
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

    it("撤回应用管理员权限与下架应用均立即吊销在线/离线测试会话与待兑换测试票据", function()
        local names = require("k8s.names")
        local admin = register_first("admin", true)
        assert.are.equal(error_code.succ, store:open_connection(admin.token).ret)
        local bob = store:platform_request(admin.session, "UserManagementCreateReq", {
            username = "bob",
            password = "bob-password",
        })
        assert.are.equal(error_code.succ, bob.ret)
        assert.is_true(store:grant_app_admin(bob.account.user_id, "notes"))

        local app_hash = names.app_hash("notes")
        local t1 = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = true })
        assert.is_true(t1.ok)
        local redeemed = store:http_auth("test_ticket", { ticket = t1.ticket, test_app_hash = app_hash })
        assert.are.equal(error_code.succ, redeemed.ret)
        assert.are.equal(error_code.succ, store:open_connection(redeemed.token, app_hash).ret)

        local t2 = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = true })
        assert.is_true(t2.ok)

        -- 收回 bob 的 notes 管理员权限：立即踢掉在线测试会话、删除库内会话并作废未兑换票据
        local revoked = store:platform_request(admin.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = { "notes" },
            app_admin_changes = { { app_id = "notes", enabled = false } },
        })
        assert.are.equal(error_code.succ, revoked.ret)
        assert.is_nil(store.sessions[redeemed.session])
        assert.is_nil(sessions[redeemed.session])
        assert.are.equal(1, #kicks)
        assert.are.equal(redeemed.session, kicks[1].session_id)
        assert.are_not.equal(error_code.succ,
            store:http_auth("resume", { token = redeemed.token, test_app_hash = app_hash }).ret)
        assert.are_not.equal(error_code.succ,
            store:http_auth("test_ticket", { ticket = t2.ticket, test_app_hash = app_hash }).ret)

        -- 重新授予并建连，再调用 revoke_all_app_admins（彻底下架）：权限清空、测试会话全部踢下线并删库
        assert.is_true(store:grant_app_admin(bob.account.user_id, "notes"))
        local t3 = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = true })
        local r3 = store:http_auth("test_ticket", { ticket = t3.ticket, test_app_hash = app_hash })
        assert.are.equal(error_code.succ, store:open_connection(r3.token, app_hash).ret)
        local t4 = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = true })
        local r4 = store:http_auth("test_ticket", { ticket = t4.ticket, test_app_hash = app_hash })
        assert.is_truthy(sessions[r4.session]) -- 离线测试会话

        assert.is_true(store:revoke_all_app_admins("notes"))
        assert.is_nil(accounts.bob.app_admin_ids)
        assert.is_nil(store.sessions[r3.session])
        assert.is_nil(sessions[r3.session])
        assert.is_nil(sessions[r4.session])
    end)

    it("一次保存权限支持角色与多应用原子提交、基线冲突拦截、越权拒绝与上限校验", function()
        local super = register_first("super", true)
        assert.are.equal(error_code.succ, store:open_connection(super.token).ret)
        local bob = store:platform_request(super.session, "UserManagementCreateReq", {
            username = "bob",
            password = "bob-password",
        })
        assert.are.equal(error_code.succ, bob.ret)
        local ops = store:platform_request(super.session, "UserManagementCreateReq", {
            username = "ops",
            password = "ops-password",
        })
        assert.are.equal(error_code.succ, ops.ret)

        -- 1. 单次请求同时修改系统角色与多个应用授权，仅写入一次数据库且返回最新账号
        local replace_calls = 0
        local orig_call = package.loaded.rpc.call
        package.loaded.rpc.call = function(address, command, ...)
            if command == "replace_one" then replace_calls = replace_calls + 1 end
            return orig_call(address, command, ...)
        end
        local updated = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = ops.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            system_role = "admin",
            app_admin_changes = {
                { app_id = "app-center", enabled = true },
                { app_id = "agent",      enabled = true },
            },
        })
        assert.are.equal(error_code.succ, updated.ret)
        assert.are.equal(1, replace_calls)
        assert.are.equal("admin", updated.account.system_role)
        assert.same({ "agent", "app-center" }, updated.account.app_admin_ids)

        -- 2. 并发基线冲突：旧基线被拒绝且绝不写库；集合比较忽略数组顺序
        local conflict = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = ops.account.user_id,
            expected_system_role = "admin",
            expected_app_admin_ids = { "agent" },
            app_admin_changes = { { app_id = "notes", enabled = true } },
        })
        assert.are.equal(error_code.fail, conflict.ret)
        assert.is_truthy(conflict.error.message:find("权限已被他人更新", 1, true))
        assert.are.equal(1, replace_calls)

        -- 3. 末项无效 / 缺 enabled / 重复 app_id / 超出 128 上限：整批原子拒绝，零部分写入
        local bad_last = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = {
                { app_id = "agent",           enabled = true },
                { app_id = "user-management", enabled = true },
            },
        })
        assert.are.equal(error_code.invalid_param, bad_last.ret)
        assert.is_nil(accounts.bob.app_admin_ids)
        assert.are.equal(1, replace_calls)

        local missing_enabled = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent" } },
        })
        assert.are.equal(error_code.invalid_param, missing_enabled.ret)

        local dup = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = {
                { app_id = "agent", enabled = true },
                { app_id = "agent", enabled = false },
            },
        })
        assert.are.equal(error_code.invalid_param, dup.ret)

        local too_many = {}
        for i = 1, 129 do
            too_many[i] = { app_id = "app-" .. i, enabled = true }
        end
        local over_limit = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = too_many,
        })
        assert.are.equal(error_code.invalid_param, over_limit.ret)
        assert.are.equal(1, replace_calls)

        -- 4. 边界数量 128 项成功一次写入；非目标变更（未展示的授权）不丢失
        local exact_changes = {}
        for i = 1, 128 do
            exact_changes[i] = { app_id = string.format("app-%03d", i), enabled = true }
        end
        local max_ok = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = exact_changes,
        })
        assert.are.equal(error_code.succ, max_ok.ret)
        assert.are.equal(128, #max_ok.account.app_admin_ids)
        assert.are.equal(2, replace_calls)

        -- 仅收回其中一个，其余 127 项显式授权完整保留
        local revoke_one = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = max_ok.account.app_admin_ids,
            app_admin_changes = { { app_id = "app-001", enabled = false } },
        })
        assert.are.equal(error_code.succ, revoke_one.ret)
        assert.are.equal(127, #revoke_one.account.app_admin_ids)
        assert.are.equal(3, replace_calls)

        -- 5. 升为超管时拒绝夹带应用变更且保留原显式授权；降级时完整保留并允许调整
        local super_with_apps = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = ops.account.user_id,
            expected_system_role = "admin",
            expected_app_admin_ids = { "app-center", "agent" },
            system_role = "super_admin",
            app_admin_changes = { { app_id = "agent", enabled = false } },
        })
        assert.are.equal(error_code.invalid_param, super_with_apps.ret)
        assert.are.equal("admin", accounts.ops.system_role)

        local promoted = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = ops.account.user_id,
            expected_system_role = "admin",
            expected_app_admin_ids = { "app-center", "agent" },
            system_role = "super_admin",
        })
        assert.are.equal(error_code.succ, promoted.ret)
        assert.are.equal("super_admin", promoted.account.system_role)
        assert.same({ "agent", "app-center" }, promoted.account.app_admin_ids)

        -- 6. 降级最后一位超级管理员被拒（先把 ops 降回 admin，再试图降级 super）
        local demoted_ops = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = ops.account.user_id,
            expected_system_role = "super_admin",
            expected_app_admin_ids = { "agent", "app-center" },
            system_role = "admin",
        })
        assert.are.equal(error_code.succ, demoted_ops.ret)

        local last_super = store:platform_request(super.session, "UserManagementSetPermissionsReq", {
            user_id = super.identity.user_id,
            expected_system_role = "super_admin",
            expected_app_admin_ids = {},
            system_role = "admin",
        })
        assert.are.equal(error_code.fail, last_super.ret)
        assert.are.equal("不能降级最后一位超级管理员", last_super.error.message)

        -- 7. 越权边界：系统管理员不能提交 system_role、不能改非普通用户；普通用户无权访问
        local ops_login = store:http_auth("login", {
            username = "ops",
            password = "ops-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, store:open_connection(ops_login.token).ret)
        local admin_role_denied = store:platform_request(ops_login.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = revoke_one.account.app_admin_ids,
            system_role = "admin",
        })
        assert.are.equal(error_code.fail, admin_role_denied.ret)
        assert.are.equal("需要超级管理员权限", admin_role_denied.error.message)

        local admin_target_super = store:platform_request(ops_login.session, "UserManagementSetPermissionsReq", {
            user_id = super.identity.user_id,
            expected_system_role = "super_admin",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.fail, admin_target_super.ret)
        assert.are.equal("账号不可管理", admin_target_super.error.message)

        local bob_login = store:http_auth("login", {
            username = "bob",
            password = "bob-password",
            remember_me = false,
        })
        assert.are.equal(error_code.succ, store:open_connection(bob_login.token).ret)
        local user_denied = store:platform_request(bob_login.session, "UserManagementSetPermissionsReq", {
            user_id = bob.account.user_id,
            expected_system_role = "user",
            expected_app_admin_ids = revoke_one.account.app_admin_ids,
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.fail, user_denied.ret)
        assert.are.equal("需要系统管理员权限", user_denied.error.message)

        -- 8. 旧双入口已移除，调用直接被拒绝
        local legacy_role = store:platform_request(super.session, "UserManagementSetSystemRoleReq", {
            user_id = bob.account.user_id,
            system_role = "admin",
        })
        assert.are_not.equal(error_code.succ, legacy_role.ret)
        local legacy_app = store:platform_request(super.session, "UserManagementSetAppAdminReq", {
            user_id = bob.account.user_id,
            app_id = "agent",
            enabled = true,
        })
        assert.are_not.equal(error_code.succ, legacy_app.ret)
        package.loaded.rpc.call = orig_call
    end)

    it("连续在线超 7 天闪断重连不误删会话，且断连写库失败计数归零仍清理内存不残留", function()
        local reg = register_first("alice", true)
        assert.are.equal(error_code.succ, store:open_connection(reg.token).ret)
        now_sec = now_sec + 10 * 86400

        -- 场景 1：断连触库期间让出，同时客户端闪断重连 -> 直接复用内存会话且库内会话不被误删
        local orig_call = package.loaded.rpc.call
        local yield_touch = true
        package.loaded.rpc.call = function(address, command, ...)
            if command == "touch_user_session" and yield_touch then
                yield_touch = false
                coroutine.yield("touching")
                return orig_call(address, command, ...)
            end
            return orig_call(address, command, ...)
        end
        local close_co = coroutine.create(function()
            store:close_connection(reg.session)
        end)
        local ok_c, y_c = coroutine.resume(close_co)
        assert.is_true(ok_c)
        assert.are.equal("touching", y_c)
        -- 写库在途期间，会话以 count == 0 保留在内存中
        assert.is_not_nil(store.sessions[reg.session])
        assert.are.equal(0, store.sessions[reg.session].count)
        -- 闪断重连命中内存会话，不会去查库内旧 expires_at 而误删会话
        local reconnected = store:open_connection(reg.token)
        assert.are.equal(error_code.succ, reconnected.ret)
        assert.are.equal(1, store.sessions[reg.session].count)
        -- touch 完成返回后因 count == 1 保留在内存中，且更新了 last_persisted_at/expires_at
        assert.is_true(coroutine.resume(close_co))
        assert.are.equal("dead", coroutine.status(close_co))
        assert.is_not_nil(store.sessions[reg.session])
        assert.are.equal(now_sec + 7 * 86400, store.sessions[reg.session].expires_at)

        -- 场景 2：再次超 1 小时断连，写库失败且期间无重连（count == 0）-> 记 log.failure 且释放内存不残留
        now_sec = now_sec + 2 * 3600
        failure_logs = {}
        package.loaded.rpc.call = function(address, command, ...)
            if command == "touch_user_session" then
                return error_code.timeout
            end
            return orig_call(address, command, ...)
        end
        store:close_connection(reg.session)
        assert.is_nil(store.sessions[reg.session])
        assert.are.equal(1, #failure_logs)
        assert.matches("disconnect_touch", failure_logs[1].action)
        package.loaded.rpc.call = orig_call
    end)

    it("issue_test_ticket 拒绝非布尔 as_admin，_set_permissions 拒绝非法 user_id，revoke 删库失败记日志", function()
        local admin = register_first("admin", true)
        assert.are.equal(error_code.succ, store:open_connection(admin.token).ret)
        local bob = store:platform_request(admin.session, "UserManagementCreateReq", {
            username = "bob",
            password = "bob-password",
        })
        assert.are.equal(error_code.succ, bob.ret)

        -- 1. issue_test_ticket 非布尔 as_admin 必须拒绝；nil 默认 true；false 保持 false
        local bad_str = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = "false" })
        assert.is_false(bad_str.ok)
        local bad_num = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = 1 })
        assert.is_false(bad_num.ok)
        local ok_default = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes" })
        assert.is_true(ok_default.ok)
        local ok_false = store:issue_test_ticket({ user_id = bob.account.user_id, app_id = "notes", as_admin = false })
        assert.is_true(ok_false.ok)

        -- 2. _set_permissions 拒绝含 NUL 或非法 UTF-8 的 user_id
        local nul_res = store:platform_request(admin.session, "UserManagementSetPermissionsReq", {
            user_id = "\0user-bad",
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.invalid_param, nul_res.ret)
        local bad_utf8 = store:platform_request(admin.session, "UserManagementSetPermissionsReq", {
            user_id = "user-\255\254",
            expected_system_role = "user",
            expected_app_admin_ids = {},
            app_admin_changes = { { app_id = "agent", enabled = true } },
        })
        assert.are.equal(error_code.invalid_param, bad_utf8.ret)

        -- 3. revoke_all_app_admins 删除测试会话失败时记录 log.failure
        failure_logs = {}
        local orig_call = package.loaded.rpc.call
        package.loaded.rpc.call = function(address, command, ...)
            if command == "delete_user_session" then
                return error_code.timeout
            end
            return orig_call(address, command, ...)
        end
        assert.is_true(store:revoke_all_app_admins("notes"))
        assert.are.equal(1, #failure_logs)
        assert.matches("delete_sessions", failure_logs[1].action)
        package.loaded.rpc.call = orig_call
    end)
end)
