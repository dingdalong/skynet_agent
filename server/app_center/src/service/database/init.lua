local skynet = require("skynet")
local class = require("class")
local mongo = require("skynet.db.mongo")
local crypt = require("skynet.crypt")
local config = require("etc.cfg")
local Base = require("database.base")

---@class app_center.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "app_center"

Database.commands = setmetatable({
    provision = true,
    revoke = true,
    drop_database = true,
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

local function random_password()
    local file <close> = assert(io.open("/dev/urandom", "rb"))
    local value = assert(file:read(32))
    assert(#value == 32, "读取数据库随机密码失败")
    return crypt.hexencode(value)
end

local function app_users(self, context, name)
    assert(context.source == skynet.localname(".app_center"), "仅本机应用中心可管理数据库账号")
    assert(type(name) == "string" and name:match("^app_%x+$") and #name == 36, "应用数据库标识无效")
    return self.client:getDB(config.app_center.user_authdb)
end

function Database:provision(context, request_id)
    assert(type(request_id) == "string" and request_id:match("^%x+$") and #request_id == 32, "审批请求标识无效")
    local name = "app_" .. request_id
    local account = { name = name, username = name, password = random_password() }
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
    local ok = pcall(self.ensure_collection, self, connection:getDB(account.name), Base.initial_collection)
    connection:disconnect()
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

return Database
