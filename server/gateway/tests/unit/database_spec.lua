local Scope = require("testkit.modules")

describe("gateway.database 索引、写关注与会话 TTL 范围校验", function()
    local scope, service, commands, next_reply

    before_each(function()
        commands = {}
        next_reply = nil

        local mock_db = {
            runCommand = function(_, ...)
                local args = { ... }
                commands[#commands + 1] = args
                if next_reply then
                    local reply = next_reply
                    next_reply = nil
                    return reply
                end
                return { ok = 1, n = 1 }
            end,
        }

        scope = Scope.new({
            database = false,
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                localname = function(name)
                    if name == ".gateway" then return 42 end
                    return nil
                end,
            },
            ["skynet.db.mongo"] = {
                client = function()
                    return {
                        getDB = function() return mock_db end,
                        disconnect = function() end,
                    }
                end,
            },
            bson = {
                encode = function(doc) return { encoded = doc } end,
                encode_order = function(...) return { order = { ... } } end,
                date = function(ts) return { bson_date = ts } end,
            },
            ["etc.cfg"] = {
                database = {
                    host = "127.0.0.1",
                    port = 27017,
                    name = "skynet_agent",
                    password = "secret",
                },
            },
            log = { info = function() end, warn = function() end, failure = function() end },
        })
        service = require("database"):new()
        service:init()
    end)

    after_each(function()
        scope:restore()
    end)

    it("init 通过 ensure_indexes 以 majority 写关注创建账号和会话索引", function()
        local create_index_cmds = {}
        for _, cmd in ipairs(commands) do
            if cmd[1] == "createIndexes" then
                create_index_cmds[#create_index_cmds + 1] = cmd
            end
        end
        assert.are.equal(2, #create_index_cmds)
        assert.are.equal("user_accounts", create_index_cmds[1][2])
        assert.same({ w = "majority", j = true, wtimeout = 10000 }, create_index_cmds[1][6])
        assert.are.equal("user_sessions", create_index_cmds[2][2])
        assert.same({ w = "majority", j = true, wtimeout = 10000 }, create_index_cmds[2][6])
    end)

    it("insert_user_account 使用 majority 写关注并在 E11000 冲突时正常返回 false", function()
        commands = {}
        assert.is_true(service:insert_user_account({ source = 42 }, { _id = "alice", user_id = "u-1" }))
        assert.are.equal("insert", commands[1][1])
        assert.same({ w = "majority", j = true, wtimeout = 10000 }, commands[1][6])

        next_reply = { ok = 1, n = 0, writeErrors = { { code = 11000, errmsg = "duplicate" } } }
        assert.is_false(service:insert_user_account({ source = 42 }, { _id = "alice", user_id = "u-1" }))
    end)

    it("insert_user_session 校验 32 位秒级 TTL 范围，拒绝负数、毫秒与非法类型", function()
        commands = {}
        assert.are.equal(1, service:insert_user_session({ source = 42 }, {
            _id = "sess-1",
            absolute_expires_at = 1700003600,
        }))
        assert.same({ bson_date = 1700003600 }, commands[1][4][1].encoded.expires_at_date)

        assert.has_error(function()
            service:insert_user_session({ source = 42 }, { _id = "sess-neg", absolute_expires_at = -1 })
        end)
        assert.has_error(function()
            service:insert_user_session({ source = 42 }, { _id = "sess-ms", absolute_expires_at = 1700000000000 })
        end)
        assert.has_error(function()
            service:insert_user_session({ source = 42 }, { _id = "sess-str", absolute_expires_at = "1700003600" })
        end)
        assert.has_error(function()
            service:insert_user_session({ source = 42 }, { _id = "sess-flt", absolute_expires_at = 1700003600.5 })
        end)
    end)

    it("touch_user_session 使用 majority 写关注并拒绝非法时间戳", function()
        commands = {}
        assert.are.equal(1, service:touch_user_session({ source = 42 }, "sess-1", 1700000000, 1700604800))
        assert.are.equal("update", commands[1][1])
        assert.same({ w = "majority", j = true, wtimeout = 10000 }, commands[1][6])

        assert.has_error(function()
            service:touch_user_session({ source = 42 }, "sess-1", -1, 1700604800)
        end)
        assert.has_error(function()
            service:touch_user_session({ source = 42 }, "sess-1", "1700000000", 1700604800)
        end)
    end)
end)
