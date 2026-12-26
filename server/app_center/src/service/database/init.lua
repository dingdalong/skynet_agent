local skynet = require("skynet")
local class = require("class")
local mongo = require("skynet.db.mongo")
local crypto = require("helper.crypto")
local config = require("etc.cfg")
local Base = require("database.base")
local AppDatabase = require("database.app")

---@class app_center.Database: database.Base
---@field new fun(self: app_center.Database): app_center.Database
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "app_center"

Database.commands = setmetatable({
    provision = true,
    revoke = true,
    drop_database = true,
    ping = true,
}, { __index = Base.commands })

local function user_info(db, username)
    local reply = db:runCommand("usersInfo", username)
    assert(reply.ok == 1 and reply.users, "无法读取数据库账号")
    return reply.users[1]
end

local function check_role(user, database)
    local roles = user.roles
    assert(#roles == 1 and roles[1].db == database and roles[1].role == "readWrite", "数据库账号授权不符")
end

local function app_users(self, context, name)
    assert(context.source == skynet.localname(".app_center"), "仅本机应用中心可管理数据库账号")
    local valid_prod = type(name) == "string" and #name == 36 and name:match("^app_%x+$") ~= nil
    local valid_test = type(name) == "string" and #name == 41 and name:match("^app_test_%x+$") ~= nil
    assert(valid_prod or valid_test, "应用数据库标识无效")
    return self.client:getDB(config.app_center.user_authdb)
end

function Database:provision(context, request_id, slot)
    assert(type(request_id) == "string" and request_id:match("^%x+$") and #request_id == 32, "审批请求标识无效")
    assert(slot == nil or slot == "prod" or slot == "test", "应用数据库槽位无效")
    local prefix = slot == "test" and "app_test_" or "app_"
    local name = prefix .. request_id
    local account = { name = name, username = name, password = crypto.random_hex(32) }
    local users = app_users(self, context, name)
    local user = user_info(users, account.username)
    if not user then
        local result = users:runCommand("createUser", account.username, "pwd", account.password,
            "roles", { { role = "readWrite", db = account.name } }, "writeConcern", { w = 1, j = true })
        assert(result.ok == 1 and not result.writeConcernError, "创建应用数据库账号失败")
        user = assert(user_info(users, account.username), "应用数据库账号未就绪")
        check_role(user, account.name)
    else
        check_role(user, account.name)
        local result = users:runCommand("updateUser", account.username, "pwd", account.password,
            "writeConcern", { w = 1, j = true })
        assert(result.ok == 1 and not result.writeConcernError, "更新应用数据库账号失败")
    end
    local connection = mongo.client({
        host = config.database.host,
        port = config.database.port,
        username = account.username,
        password = account.password,
        authdb = config.app_center.user_authdb,
    })
    local _conn_guard <close> = setmetatable({}, {
        __close = function() pcall(connection.disconnect, connection) end,
    })
    local _ = _conn_guard
    local ok = pcall(self.ensure_collection, self, connection:getDB(account.name), AppDatabase.initial_collection)
    assert(ok, "未能创建应用数据库")
    return account
end

function Database:revoke(context, name)
    local users = app_users(self, context, name)
    local user = user_info(users, name)
    if user then
        check_role(user, name)
        local result = users:runCommand("dropUser", name, "writeConcern", { w = 1, j = true })
        assert(result.ok == 1 and not result.writeConcernError, "撤销数据库账号失败")
    end
    return true
end

function Database:drop_database(context, name)
    app_users(self, context, name)
    local result = self.client:getDB(name):runCommand("dropDatabase", 1, "writeConcern", { w = 1, j = true })
    assert(result.ok == 1 and not result.writeConcernError, "删除应用数据库失败")
    return true
end

function Database:ping()
    local started = skynet.now()
    local reply = self.db:runCommand("ping", 1)
    local elapsed_ms = math.max(0, math.floor((skynet.now() - started) * 10))
    assert(type(reply) == "table" and reply.ok == 1, "MongoDB ping 失败")
    return { ok = true, latency_ms = elapsed_ms }
end

return Database
